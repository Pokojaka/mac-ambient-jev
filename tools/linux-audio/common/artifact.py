from __future__ import annotations

import json
import math
import re
from pathlib import Path
from typing import Any


SCHEMA_VERSION = 2
ASR_ENGINE_NAME = "onnxruntime-haas-tdt"
ASR_BACKEND = "onnxruntime"
ASR_MODEL = "third-intelligence/Haas-ja-v1.5-ONNX/Haas-ja-v1.5-int8"
_PINS = Path(__file__).resolve().parents[3] / "scripts/pins.json"
_HAAS_MANIFEST = Path(__file__).resolve().parents[3] / "app/MacAmbientJev/Sources/MacAmbientJevHaasASR/Resources/haas_asr_model.json"
ENGINE_KEYS = {
    "name",
    "model",
    "revision",
    "backend",
    "device",
    "package_versions",
    "inference_config",
}
INFERENCE_CONFIG_KEYS = {
    "language",
    "minimum_input_seconds",
    "maximum_input_seconds",
    "decoding",
    "output_style",
    "max_symbols_per_frame",
    "intra_op_threads",
    "segmentation",
}
RUNTIME_KEYS = {
    "audio_seconds",
    "model_load_seconds",
    "inference_seconds",
    "rtf",
}
SEGMENT_KEYS = {"start_ms", "end_ms", "text", "language"}


def _require_keys(value: dict, expected: set[str], name: str) -> None:
    if set(value) != expected:
        raise ValueError(f"{name} keys must be {sorted(expected)}, got {sorted(value)}")


def _require_object(value: object, name: str) -> dict:
    if not isinstance(value, dict):
        raise ValueError(f"{name} must be an object")
    return value


def _is_number(value: object) -> bool:
    return (
        isinstance(value, (int, float))
        and not isinstance(value, bool)
        and math.isfinite(value)
    )


def _is_int(value: object) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def validate_engine(engine: object) -> dict[str, Any]:
    engine = _require_object(engine, "engine")
    _require_keys(engine, ENGINE_KEYS, "engine")
    if engine["name"] != ASR_ENGINE_NAME:
        raise ValueError(f"engine.name must be {ASR_ENGINE_NAME!r}")
    if engine["backend"] != ASR_BACKEND:
        raise ValueError(f"engine.backend must be {ASR_BACKEND!r}")
    if engine["model"] != ASR_MODEL:
        raise ValueError(f"engine.model must be {ASR_MODEL!r}")
    commit = json.loads(_HAAS_MANIFEST.read_text(encoding="utf-8"))["commit"]
    if not isinstance(commit, str) or re.fullmatch(r"[0-9a-f]{40}", commit) is None:
        raise ValueError(f"{_HAAS_MANIFEST}: commit must be a 40-character lowercase hexadecimal string")
    onnxruntime_version = json.loads(_PINS.read_text(encoding="utf-8"))["onnxruntime"]["version"]
    expected_revision = f"haas-ja-v1.5@{commit}+onnxruntime@{onnxruntime_version}"
    if engine["revision"] != expected_revision:
        raise ValueError(f"engine.revision must be {expected_revision!r}")
    if engine["device"] != "cpu":
        raise ValueError("engine.device must be 'cpu'")

    package_versions = _require_object(engine["package_versions"], "engine.package_versions")
    if package_versions != {"onnxruntime": onnxruntime_version}:
        raise ValueError(f"engine.package_versions must identify ONNX Runtime {onnxruntime_version}")

    configuration = _require_object(engine["inference_config"], "engine.inference_config")
    _require_keys(configuration, INFERENCE_CONFIG_KEYS, "engine.inference_config")
    for key, expected in {
        "language": "ja",
        "decoding": "tdt-greedy",
        "output_style": "verbatim",
        "segmentation": "silero-final-transcript",
    }.items():
        if configuration[key] != expected:
            raise ValueError(f"engine.inference_config.{key} must be {expected!r}")
    for key, expected in {
        "minimum_input_seconds": 0.02,
        "maximum_input_seconds": 30.0,
    }.items():
        if not _is_number(configuration[key]) or configuration[key] != expected:
            raise ValueError(f"engine.inference_config.{key} must be {expected}")
    if not _is_int(configuration["max_symbols_per_frame"]) or configuration["max_symbols_per_frame"] != 10:
        raise ValueError("engine.inference_config.max_symbols_per_frame must be 10")
    threads = configuration["intra_op_threads"]
    if not _is_int(threads) or not 1 <= threads <= 2**31 - 1:
        raise ValueError("engine.inference_config.intra_op_threads must be a positive Int32 integer")
    return engine


def _validate_runtime(runtime: object) -> dict[str, Any]:
    runtime = _require_object(runtime, "runtime")
    _require_keys(runtime, RUNTIME_KEYS, "runtime")
    for key, value in runtime.items():
        if not _is_number(value) or value < 0:
            raise ValueError(f"runtime.{key} must be finite and non-negative")
    if runtime["audio_seconds"] == 0:
        raise ValueError("runtime.audio_seconds must be positive")
    expected_rtf = runtime["inference_seconds"] / runtime["audio_seconds"]
    if not math.isclose(runtime["rtf"], expected_rtf, rel_tol=1e-9):
        raise ValueError("runtime.rtf must equal inference_seconds / audio_seconds")
    return runtime


def validate_asr_artifact(artifact: object) -> None:
    """Validate the Haas TranscribeFile artifact contract."""
    artifact = _require_object(artifact, "ASR artifact")
    version = artifact.get("schema_version")
    if type(version) is not int or version != SCHEMA_VERSION:
        raise ValueError("unsupported schema_version")
    _require_keys(artifact, {"schema_version", "engine", "segments", "runtime"}, "ASR artifact")
    engine = validate_engine(artifact["engine"])
    runtime = _validate_runtime(artifact["runtime"])

    segments = artifact["segments"]
    if not isinstance(segments, list) or len(segments) != 1:
        raise ValueError("segments must hold exactly one whole-audio segment")
    segment = _require_object(segments[0], "segment")
    _require_keys(segment, SEGMENT_KEYS, "segment")
    if not _is_int(segment["start_ms"]) or segment["start_ms"] != 0:
        raise ValueError("segment.start_ms must be 0")
    expected_end = round(runtime["audio_seconds"] * 1000)
    if not _is_int(segment["end_ms"]) or segment["end_ms"] != expected_end:
        raise ValueError("segment.end_ms must equal the audio duration in ms")
    if not isinstance(segment["text"], str):
        raise ValueError("segment.text must be a string")
    if segment["language"] != "ja":
        raise ValueError("segment.language must be 'ja'")
