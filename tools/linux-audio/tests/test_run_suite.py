import json
import pathlib
import sys

import pytest

import promote_baseline
import run_suite
from common import full_evaluation
from common.checks import CheckResult, Status, summarize
from common.full_evaluation import Measured
from evaluation_helpers import ENGINE, recording, write_set


HAAS_COMMIT = "354baedfd9612b00e74cc1ae87dff7f2c558db6f"


class FakeTools:
    """Stands in for the fetch scripts, swift, and the two evaluation CLIs."""

    def __init__(self):
        self.commands = []
        self.failing = None
        self.edits = 10
        self.engine = ENGINE

    def run(self, command):
        self.commands.append(command)
        if self.failing and any(self.failing in part for part in command):
            return Measured(1, "simulated failure", 1)
        program = pathlib.Path(command[0]).name
        if program == "MacAmbientJevTranscribeFile":
            self.write(command, "--output", {})
            self.write(command, "--artifact-output", {
                "schema_version": 2,
                "engine": self.engine,
                "segments": [
                    {"start_ms": 0, "end_ms": 1_000, "text": "参照文", "language": "ja"}
                ],
                "runtime": {
                    "audio_seconds": 1.0, "model_load_seconds": 5.0,
                    "inference_seconds": 0.5, "rtf": 0.5,
                },
            })
        elif program == "MacAmbientJevEvaluateASR":
            self.write(command, "--output", {
                "normalizer_version": "1",
                "cer": {
                    "substitutions": self.edits, "deletions": 0, "insertions": 0,
                    "required_reference_characters": 100,
                },
            })
        return Measured(0, "building...\n/printed/path", 1_000_000)

    @staticmethod
    def write(command, option, payload):
        path = pathlib.Path(command[command.index(option) + 1])
        path.write_text(json.dumps(payload), encoding="utf-8")

    def ran(self, name):
        return [command for command in self.commands if any(name in part for part in command)]


class Suite:
    def __init__(self, tmp_path, tools, capsys):
        self.root = tmp_path
        self.tools = tools
        self.capsys = capsys
        self.work = tmp_path / "work"
        self.baselines = tmp_path / "baselines"
        self.manifest = write_set(
            tmp_path / "set.json",
            [recording(tmp_path, "one"), recording(tmp_path, "two", frames=1_600)],
        )

    def run(self):
        code = run_suite.main(
            ["--full", "--evaluation-set", str(self.manifest), "--work-root", str(self.work),
             "--threads", "2"],
            baseline_root=self.baselines,
        )
        return code, json.loads(self.capsys.readouterr().out)

    def promote(self):
        assert promote_baseline.main(
            [str(self.work / "results/record.json")], baseline_root=self.baselines
        ) == 0
        self.capsys.readouterr()

    def failures(self):
        return json.loads((self.work / "failure.json").read_text(encoding="utf-8"))["failures"]


@pytest.fixture
def suite(tmp_path, monkeypatch, capsys):
    tools = FakeTools()
    monkeypatch.setattr(full_evaluation, "run_measured", tools.run)
    monkeypatch.setattr(
        full_evaluation, "executable_check", lambda name: CheckResult(name, Status.PASS)
    )
    monkeypatch.setattr(full_evaluation.sys, "platform", "linux")
    return Suite(tmp_path, tools, capsys)


def test_every_item_is_scored_but_an_unaccepted_run_is_not_a_pass(suite):
    code, summary = suite.run()

    assert (code, summary["overall"]) == (2, "SKIPPED_MISSING_DEPENDENCY")
    assert set(summary["evaluation"]["items"]) == {"one", "two"}
    assert summary["evaluation"]["total"]["cer"] == 0.1
    assert summary["evaluation"]["total"]["rtf"] == 0.5
    assert summary["evaluation"]["total"]["peak_memory_mib"] == 1
    assert (suite.work / "results/record.json").is_file()
    assert not suite.baselines.exists()
    assert not (suite.work / "failure.json").exists()


def test_promoted_baseline_passes_and_then_catches_a_regression(suite):
    suite.run()
    suite.promote()
    assert suite.run()[0] == 0

    suite.tools.edits = 11
    code, summary = suite.run()

    assert code == 1
    assert "total: CER 0.1000 -> 0.1100" in summary["checks"][-1]["detail"]
    record = json.loads((suite.work / "results/record.json").read_text())
    assert record["items"]["one"]["metrics"]["edits"] == 11


def test_comparison_with_another_engine_is_refused(suite):
    suite.run()
    suite.promote()
    suite.tools.engine = {
        **ENGINE, "inference_config": {**ENGINE["inference_config"], "intra_op_threads": 1},
    }
    code, summary = suite.run()
    assert code == 1
    assert "Comparison refused: engine does not match" in summary["checks"][-1]["detail"]


def test_every_missing_material_is_named_and_nothing_is_inferred(suite):
    suite.run()
    previous = (suite.work / "results/record.json").read_bytes()
    suite.tools.commands.clear()
    (suite.root / "one.wav").unlink()
    (suite.root / "two.txt").write_text("changed", encoding="utf-8")

    code, summary = suite.run()

    assert (code, "evaluation" in summary) == (1, False)
    assert [failure["item"] for failure in suite.failures()] == ["one", "two"]
    assert "one.wav" in suite.failures()[0]["reason"]
    assert suite.tools.commands == []
    assert (suite.work / "results/record.json").read_bytes() == previous


@pytest.mark.parametrize("failing, stage, model, revision", [
    ("fetch_haas_asr_model", "haas-asr", "Sanami/haas-ja-onnx", HAAS_COMMIT),
    ("fetch_onnxruntime", "onnxruntime", "Microsoft.ML.OnnxRuntime", "1.31.0"),
    ("TranscribeFile", "build", None, None),
])
def test_setup_failure_is_recorded_apart_from_results(suite, failing, stage, model, revision):
    suite.tools.failing = failing
    code, _ = suite.run()
    assert code == 1
    assert suite.failures() == [{
        "stage": stage, "item": None, "model": model, "revision": revision,
        "reason": "exit code 1: simulated failure",
    }]
    assert not (suite.work / "results").exists()


def test_transcription_failure_names_the_item_and_a_later_success_clears_it(suite):
    suite.tools.failing = "--artifact-output"
    suite.run()
    (failure,) = suite.failures()
    assert (failure["stage"], failure["item"], failure["revision"]) == (
        "transcribe", "one", HAAS_COMMIT
    )
    assert len(suite.tools.ran("--artifact-output")) == 1

    suite.tools.failing = None
    assert suite.run()[0] == 2
    assert not (suite.work / "failure.json").exists()


@pytest.mark.parametrize("argv", [
    ["--full", "--threads", "2"],
    ["--full", "--evaluation-set", "x", "--work-root", "y", "--threads", "0"],
    ["--smoke", "--threads", "2"],
])
def test_invalid_arguments_are_refused(argv):
    with pytest.raises(SystemExit) as exit_info:
        run_suite.main(argv)
    assert exit_info.value.code == 2


def test_failure_outranks_a_missing_dependency():
    skipped = CheckResult("swift", Status.SKIPPED_MISSING_DEPENDENCY)
    assert summarize([skipped]) == (Status.SKIPPED_MISSING_DEPENDENCY, 2)
    assert summarize([skipped, CheckResult("haas", Status.FAIL)]) == (Status.FAIL, 1)


@pytest.mark.skipif(sys.platform != "linux", reason="ru_maxrss is in KiB only on Linux")
def test_run_measured_reports_the_peak_of_its_own_process():
    size = 200 * 2**20
    large = full_evaluation.run_measured([sys.executable, "-c", f"print(len(b'x' * {size}))"])
    small = full_evaluation.run_measured([sys.executable, "-c", "raise SystemExit(3)"])
    assert (large.returncode, large.output) == (0, str(size))
    assert size < large.peak_memory_bytes < size * 2
    assert small.returncode == 3
    assert small.peak_memory_bytes < size
