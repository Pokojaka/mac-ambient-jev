from __future__ import annotations

import copy
import math

import pytest

from common.artifact import validate_asr_artifact


def valid_artifact() -> dict:
    return {
        "schema_version": 2,
        "engine": {
            "name": "onnxruntime-haas-tdt",
            "model": "third-intelligence/Haas-ja-v1.5-ONNX/Haas-ja-v1.5-int8",
            "revision": "haas-ja-v1.5@c456bae7792f550169e40c6141ce311f112795c7+onnxruntime@1.31.0",
            "backend": "onnxruntime",
            "device": "cpu",
            "package_versions": {"onnxruntime": "1.31.0"},
            "inference_config": {
                "language": "ja",
                "minimum_input_seconds": 0.02,
                "maximum_input_seconds": 30.0,
                "decoding": "tdt-greedy",
                "output_style": "verbatim",
                "max_symbols_per_frame": 10,
                "intra_op_threads": 2,
                "segmentation": "silero-final-transcript",
            },
        },
        "segments": [{"start_ms": 0, "end_ms": 10_000, "text": "公開鍵暗号", "language": "ja"}],
        "runtime": {"audio_seconds": 10.0, "model_load_seconds": 30.0, "inference_seconds": 2.0, "rtf": 0.2},
    }


def test_valid_haas_artifact():
    validate_asr_artifact(valid_artifact())


@pytest.mark.parametrize(
    ("mutate", "message"),
    [
        (lambda a: a["engine"].update(name="unsupported-asr"), "engine.name"),
        (lambda a: a["engine"].update(device="cuda:0"), "device"),
        (lambda a: a["engine"]["inference_config"].update(decoding="greedy"), "decoding"),
        (lambda a: a["engine"]["inference_config"].update(output_style="intended"), "output_style"),
        (lambda a: a["engine"]["inference_config"].update(intra_op_threads=True), "intra_op_threads"),
        (lambda a: a["engine"]["inference_config"].update(extra=True), "inference_config keys"),
        (lambda a: a["engine"].update(revision=f"haas-ja-v1.5@{'0' * 40}+onnxruntime@1.31.0"), r"engine\.revision must be"),
        (lambda a: a["runtime"].update(rtf=math.inf), "finite"),
        (lambda a: a["runtime"].update(rtf=0.5), "rtf"),
        (lambda a: a["segments"][0].update(end_ms=9_000), "end_ms"),
        (lambda a: a["segments"][0].update(language="Japanese"), "language"),
    ],
)
def test_haas_artifact_rejects_invalid_contract(mutate, message: str):
    artifact = copy.deepcopy(valid_artifact())
    mutate(artifact)
    with pytest.raises(ValueError, match=message):
        validate_asr_artifact(artifact)


@pytest.mark.parametrize("version", [2.0, True, "2"])
def test_haas_artifact_rejects_non_int_schema_version(version):
    artifact = valid_artifact()
    artifact["schema_version"] = version
    with pytest.raises(ValueError, match="schema_version"):
        validate_asr_artifact(artifact)
