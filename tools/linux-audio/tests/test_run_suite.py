import json
from pathlib import Path

import pytest

import run_suite
from common.baseline import load_baseline
from run_suite import CheckResult, Status


MODEL_REVISION = "haas-ja-v1.5@c456bae7792f550169e40c6141ce311f112795c7+onnxruntime@1.31.0"


def test_optional_command_check_skips_missing_executable(monkeypatch, tmp_path):
    calls = []
    monkeypatch.setattr(run_suite.shutil, "which", lambda _: None)
    monkeypatch.setattr(run_suite, "run_command", lambda *args: calls.append(args))

    result = run_suite.optional_command_check(
        "haas", ["swift", "run"], tmp_path, executables=("swift",)
    )

    assert result.status is Status.SKIPPED_MISSING_DEPENDENCY
    assert calls == []


@pytest.fixture
def full_cli_run(tmp_path, monkeypatch):
    monkeypatch.chdir(tmp_path)
    Path("fixture.wav").write_bytes(b"audio")
    Path("reference.txt").write_text("参照文\n", encoding="utf-8")
    silero = tmp_path / "silero.onnx"
    silero.write_text("readable test model", encoding="utf-8")
    haas = tmp_path / "haas"
    manifest = Path(__file__).resolve().parents[3] / "app/MacAmbientJev/Sources/MacAmbientJevHaasASR/Resources/haas_asr_model.json"
    for model_file in json.loads(manifest.read_text(encoding="utf-8"))["files"]:
        path = haas / model_file["name"]
        path.parent.mkdir(parents=True, exist_ok=True)
        path.touch()
    monkeypatch.setenv("MAC_AMBIENT_JEV_SILERO_MODEL", str(silero))
    monkeypatch.setenv("HAAS_ASR_ONNX_MODEL_DIRECTORY", str(haas))
    work = Path("work")
    work.mkdir()
    previous = {work / name: f"prior {name}" for name in (
        "haas-asr.json", "haas-segments.json", "asr-evaluation.json", "haas-asr-current.json"
    )}
    previous[work / "summary.json"] = "prior summary"
    for path, content in previous.items():
        path.write_text(content, encoding="utf-8")
    argv = [
        "--full", "--full-audio", "fixture.wav", "--full-asr-reference", "reference.txt",
        "--work-root", "work", "--threads", "2", "--json", "work/summary.json",
    ]
    return argv, previous


def test_full_missing_input_preserves_outputs_and_runs_no_commands(full_cli_run, monkeypatch, capsys):
    argv, previous = full_cli_run
    monkeypatch.delenv("HAAS_ASR_ONNX_MODEL_DIRECTORY")
    calls = []
    monkeypatch.setattr(run_suite.shutil, "which", lambda _: "available")
    monkeypatch.setattr(run_suite, "run_command", lambda name, *args: calls.append(name) or CheckResult(name, Status.PASS))

    assert run_suite.main(argv) == 2
    summary = json.loads(capsys.readouterr().out)
    assert summary["overall"] == Status.SKIPPED_MISSING_DEPENDENCY.value
    assert any(
        check["status"] == Status.SKIPPED_MISSING_DEPENDENCY.value
        and "HAAS_ASR_ONNX_MODEL_DIRECTORY" in check.get("detail", "")
        for check in summary["checks"]
    )
    assert calls == []
    assert all(path.read_text(encoding="utf-8") == content for path, content in previous.items())


def test_full_evaluation_failure_preserves_outputs(full_cli_run, monkeypatch, capsys):
    argv, previous = full_cli_run
    monkeypatch.setattr(run_suite.shutil, "which", lambda _: "available")

    def run_command(name, command, cwd):
        if name == "haas-asr-runner":
            Path(command[command.index("--output") + 1]).write_text("new segments")
            Path(command[command.index("--artifact-output") + 1]).write_text("new artifact")
            return CheckResult(name, Status.PASS)
        if name == "asr-evaluator":
            Path(command[command.index("--output") + 1]).write_text("partial evaluation")
            return CheckResult(name, Status.FAIL, "evaluation failed")
        return CheckResult(name, Status.PASS)

    monkeypatch.setattr(run_suite, "run_command", run_command)
    assert run_suite.main(argv) == 1
    summary = json.loads(capsys.readouterr().out)
    assert summary["overall"] == Status.FAIL.value
    assert any(check["name"] == "asr-evaluator" and check["status"] == "FAIL" for check in summary["checks"])
    assert all(path.read_bytes() == content.encode() for path, content in previous.items() if path.name != "summary.json")
    assert set(Path("work").iterdir()) == set(previous)


def artifact_payload():
    return {
        "schema_version": 2,
        "engine": {
            "name": "onnxruntime-haas-tdt",
            "model": "third-intelligence/Haas-ja-v1.5-ONNX/Haas-ja-v1.5-int8",
            "revision": MODEL_REVISION,
            "backend": "onnxruntime",
            "device": "cpu",
            "package_versions": {"onnxruntime": "1.31.0"},
            "inference_config": {
                "language": "ja", "minimum_input_seconds": 0.02,
                "maximum_input_seconds": 30.0, "decoding": "tdt-greedy", "output_style": "verbatim",
                "max_symbols_per_frame": 10, "intra_op_threads": 2,
                "segmentation": "silero-final-transcript",
            },
        },
        "segments": [{"start_ms": 0, "end_ms": 1_000, "text": "参照文", "language": "ja"}],
        "runtime": {"audio_seconds": 1.0, "model_load_seconds": 5.0, "inference_seconds": 0.5, "rtf": 0.5},
    }


def write_baseline_inputs(tmp_path):
    audio = tmp_path / "audio.wav"
    audio.write_bytes(b"audio")
    reference = tmp_path / "reference.txt"
    reference.write_text("参照文\n", encoding="utf-8")
    artifact = tmp_path / "haas-asr.json"
    artifact.write_text(json.dumps(artifact_payload()), encoding="utf-8")
    evaluation = tmp_path / "asr-evaluation.json"
    evaluation.write_text(json.dumps({"cer": {"rate": 0.25}, "normalizer_version": "1"}))
    return audio, reference, artifact, evaluation


def test_asr_baseline_check_writes_valid_record(tmp_path):
    audio, reference, artifact, evaluation = write_baseline_inputs(tmp_path)
    output = tmp_path / "current.json"
    result = run_suite.asr_baseline_check(
        name="baseline", audio_path=audio, reference_path=reference,
        artifact_path=artifact, evaluation_path=evaluation, output_path=output,
    )
    assert result.status is Status.PASS
    assert load_baseline(output).metrics["cer"] == 0.25


def test_asr_baseline_check_rejects_invalid_artifact(tmp_path):
    audio, reference, artifact, evaluation = write_baseline_inputs(tmp_path)
    artifact.write_text('{"schema_version": 1}')
    output = tmp_path / "current.json"
    output.write_text("stale")
    result = run_suite.asr_baseline_check(
        name="baseline", audio_path=audio, reference_path=reference,
        artifact_path=artifact, evaluation_path=evaluation, output_path=output,
    )
    assert result.status is Status.FAIL
    assert "schema_version" in (result.detail or "")
    assert output.read_text() == "stale"


def test_full_mode_requires_threads_and_rejects_smoke_options(full_cli_run, monkeypatch, capsys):
    argv, _ = full_cli_run
    argv.remove("--threads")
    argv.remove("2")
    monkeypatch.setattr(run_suite, "run_command", lambda *args: pytest.fail("ran command"))
    result = run_suite.main(argv)
    assert result == 2
    summary = json.loads(capsys.readouterr().out)
    assert summary["overall"] == Status.SKIPPED_MISSING_DEPENDENCY.value
    assert any("--threads" in check.get("detail", "") for check in summary["checks"])
    with pytest.raises(SystemExit) as exit_info:
        run_suite.main(["--smoke", "--threads", "2"])
    assert exit_info.value.code == 2


def test_summary_fails_before_skip_and_reports_missing_dependencies():
    summary = run_suite.summarize([
        CheckResult("swift", Status.SKIPPED_MISSING_DEPENDENCY),
        CheckResult("haas", Status.FAIL, "model missing"),
    ])
    assert summary.overall is Status.FAIL and summary.exit_code == 1
    skipped = run_suite.summarize([CheckResult("swift", Status.SKIPPED_MISSING_DEPENDENCY)])
    assert skipped.overall is Status.SKIPPED_MISSING_DEPENDENCY and skipped.exit_code == 2
