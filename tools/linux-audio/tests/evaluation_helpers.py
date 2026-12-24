import hashlib
import json
import wave


ENGINE = {
    "name": "onnxruntime-haas-tdt",
    "model": "Sanami/haas-ja-onnx/int8dyn",
    "revision": "haas-ja-v1.0@354baedfd9612b00e74cc1ae87dff7f2c558db6f+onnxruntime@1.31.0",
    "backend": "onnxruntime",
    "device": "cpu",
    "package_versions": {"onnxruntime": "1.31.0"},
    "inference_config": {
        "language": "ja",
        "minimum_input_seconds": 0.02,
        "maximum_input_seconds": 30.0,
        "decoding": "tdt-greedy",
        "max_symbols_per_frame": 10,
        "intra_op_threads": 2,
        "segmentation": "silero-final-transcript",
    },
}


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def make_wav(path, *, frames=800):
    with wave.open(str(path), "wb") as wav:
        wav.setnchannels(2)
        wav.setsampwidth(2)
        wav.setframerate(8_000)
        wav.writeframes(b"\x00\x00\x00\x00" * frames)
    return path


def write_set(path, items, **overrides):
    payload = {"schema_version": 1, "id": "test-set", "items": items}
    path.write_text(json.dumps({**payload, **overrides}), encoding="utf-8")
    return path


def recording(directory, item_id, *, frames=800):
    audio = make_wav(directory / f"{item_id}.wav", frames=frames)
    reference = directory / f"{item_id}.txt"
    reference.write_text("参照文\n", encoding="utf-8")
    return {
        "id": item_id,
        "source": "recording",
        "audio": {"path": audio.name, "sha256": sha256(audio)},
        "reference": {"path": reference.name, "sha256": sha256(reference)},
        "reference_method": "hand-checked",
    }
