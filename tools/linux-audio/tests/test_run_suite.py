import json

import pytest

import run_suite
from common.baseline import load_baseline
from run_suite import CheckResult, Status


MODEL_REVISION = "haas-ja-v1.0@354baedfd9612b00e74cc1ae87dff7f2c558db6f+onnxruntime@1.31.0"


def test_optional_command_check_skips_missing_executable(monkeypatch, tmp_path):
    calls = []
    monkeypatch.setattr(run_suite.shutil, "which", lambda _: None)
    monkeypatch.setattr(run_suite, "run_command", lambda *args: calls.append(args))

    result = run_suite.optional_command_check(
        "haas", ["swift", "run"], tmp_path, executables=("swift",)
    )

    assert result.status is Status.SKIPPED_MISSING_DEPENDENCY
    assert calls == []


def test_asr_checks_use_swift_haas_cli_and_clear_stale_outputs(monkeypatch, tmp_path):
    audio = tmp_path / "fixture.wav"
    reference = tmp_path / "reference.txt"
    work = tmp_path / "work"
    work.mkdir()
    silero = tmp_path / "silero.onnx"
    silero.write_bytes(b"model")
    haas = tmp_path / "haas"
    haas.mkdir()
    outputs = [
        work / "haas-asr.json",
        work / "haas-segments.json",
        work / "asr-evaluation.json",
        work / "haas-asr-current.json",
    ]
    for output in outputs:
        output.write_text("stale")
    calls = []

    def optional(name, command, cwd, **kwargs):
        calls.append((name, command, cwd, kwargs))
        assert all(not output.exists() for output in kwargs.get("outputs", ()))
        return CheckResult(name, Status.PASS)

    baseline = []
    monkeypatch.setattr(run_suite, "optional_command_check", optional)
    monkeypatch.setattr(
        run_suite,
        "asr_baseline_check",
        lambda **kwargs: baseline.append(kwargs) or CheckResult("asr-baseline", Status.PASS),
    )
    checks = run_suite.asr_model_checks(
        here=tmp_path / "tools" / "linux-audio",
        audio_path=audio,
        reference_path=reference,
        work_root=work,
        threads=2,
        environment={
            "MAC_AMBIENT_JEV_SILERO_MODEL": str(silero),
            "HAAS_ASR_ONNX_MODEL_DIRECTORY": str(haas),
        },
    )

    assert [check.name for check in checks] == ["haas-asr-runner", "asr-evaluator", "asr-baseline"]
    assert [call[0] for call in calls] == ["haas-asr-runner", "asr-evaluator"]
    command = calls[0][1]
    assert command[0:2] == ["swift", "run"]
    assert "MacAmbientJevTranscribeFile" in command
    assert "--asr-model-directory" in command and str(haas) in command
    assert "--threads" in command and command[command.index("--threads") + 1] == "2"
    assert str(outputs[0]) in command and str(outputs[1]) in command
    assert calls[1][1].count(str(reference)) == 1
    assert baseline[0]["artifact_path"] == outputs[0]
    assert baseline[0]["output_path"] == outputs[3]


def test_asr_checks_fail_fast_without_required_model_paths(monkeypatch, tmp_path):
    monkeypatch.setattr(run_suite, "optional_command_check", lambda *args, **kwargs: pytest.fail("ran command"))
    checks = run_suite.asr_model_checks(
        here=tmp_path / "tools" / "linux-audio",
        audio_path=tmp_path / "audio.wav",
        reference_path=tmp_path / "reference.txt",
        work_root=tmp_path / "work",
        threads=2,
        environment={},
    )
    assert checks == [CheckResult("haas-asr-runner", Status.FAIL, "MAC_AMBIENT_JEV_SILERO_MODEL is required for --full")]


def artifact_payload():
    return {
        "schema_version": 2,
        "engine": {
            "name": "onnxruntime-haas-tdt",
            "model": "Sanami/haas-ja-onnx/int8dyn",
            "revision": MODEL_REVISION,
            "backend": "onnxruntime",
            "device": "cpu",
            "package_versions": {"onnxruntime": "1.31.0"},
            "inference_config": {
                "language": "ja", "minimum_input_seconds": 0.02,
                "maximum_input_seconds": 30.0, "decoding": "tdt-greedy",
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
    assert not output.exists()


def test_full_mode_requires_threads_and_rejects_smoke_options(monkeypatch, capsys):
    monkeypatch.setattr(run_suite, "run_command", lambda name, *args: CheckResult(name, Status.PASS))
    monkeypatch.setattr(run_suite, "optional_executable_check", lambda name, _: CheckResult(name, Status.PASS))
    monkeypatch.setattr(run_suite, "asr_model_checks", lambda **kwargs: [CheckResult("haas", Status.PASS)])
    result = run_suite.main([
        "--full", "--full-audio", "fixture.wav", "--full-asr-reference", "reference.txt",
        "--work-root", "work", "--threads", "2",
    ])
    assert result == 0
    json.loads(capsys.readouterr().out)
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
