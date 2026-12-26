#!/usr/bin/env python3
# /// script
# requires-python = "==3.12.*"
# dependencies = [
#   "onnxruntime==1.31.0",
#   "numpy==1.26.4",
#   "soundfile==0.13.1",
# ]
# ///

import argparse
import hashlib
import importlib.metadata
import json
import random
import subprocess
import sys
from pathlib import Path

import pins
import soundfile as sf

REQUIRED_PACKAGES = {
    "onnxruntime": pins.load()["onnxruntime"]["version"],
    "numpy": "1.26.4",
    "soundfile": "0.13.1",
}
REFERENCE_COMMIT = "e8764a8b01a3db66b1260eb43b424c3a3536828a"
# The files of the model directory that the app does not download.
REFERENCE_FILES_SHA256 = {
    "config.json": "e3ccbbed7eb0e69088bfe80bf33a5daa1784875af8fda99095614c22bcd5c7b9",
    "mel_filterbank.f32": "eb5cf9eb93b8038062ebc849b14ec85098abe1c915bc22262be8ad336bcf563a",
    "mel_window.f32": "6a66c2c694505b41b8987c4885a618e1a32612b43a4935a208a3c9c956b22d02",
    "vocab.json": "156c91933e9297a962ace483cf6a82af744e973c68ed6087b9b283ea0ed5c0d0",
}
REPOSITORY_ROOT = Path(__file__).resolve().parent.parent
MANIFEST = REPOSITORY_ROOT / "app/MacAmbientJev/Sources/MacAmbientJevHaasASR/Resources/haas_asr_model.json"
SPEECH = REPOSITORY_ROOT / "app/MacAmbientJev/Tests/MacAmbientJevSpeechFixtures/Resources"
OUTPUT = REPOSITORY_ROOT / "app/MacAmbientJev/Tests/MacAmbientJevHaasASRTests/Resources"
MAX_SAMPLES = 30 * 16000


def verify_reference(reference_repository: Path) -> None:
    def git(*arguments: str) -> str:
        return subprocess.run(
            ["git", "-C", str(reference_repository), *arguments],
            check=True, capture_output=True, text=True,
        ).stdout.strip()

    commit = git("rev-parse", "HEAD")
    if commit != REFERENCE_COMMIT:
        raise ValueError(f"Haas-ASR must be at {REFERENCE_COMMIT}; found {commit}.")
    changes = git("status", "--porcelain")
    if changes:
        raise ValueError(f"The Haas-ASR checkout has local changes:\n{changes}")


def verify_model(model_dir: Path) -> None:
    expected = dict(REFERENCE_FILES_SHA256)
    for file in json.loads(MANIFEST.read_text(encoding="utf-8"))["files"]:
        expected[Path(file["name"]).name] = file["sha256"]
    for name, sha256 in expected.items():
        with (model_dir / name).open("rb") as stream:
            actual = hashlib.file_digest(stream, "sha256").hexdigest()
        if actual != sha256:
            raise ValueError(f"Unexpected {name} SHA-256: expected {sha256}, found {actual}.")


def load_speech(name: str):
    audio, sample_rate = sf.read(SPEECH / f"{name}.wav", dtype="float32")
    if sample_rate != 16000 or audio.ndim != 1:
        raise ValueError(f"{name}.wav must be mono and 16000 Hz.")
    return audio[:MAX_SAMPLES]


def advance_blanks_one_frame(session_type) -> None:
    """Give the reference decoder the app's rule: a blank advances one frame, whatever duration the
    model predicts."""
    pick = session_type._pick

    def pick_with_app_rule(self, *outputs):
        token, duration = pick(self, *outputs)
        return token, 1 if token == self.blank_id else duration

    session_type._pick = pick_with_app_rule


def write(name: str, value: dict) -> None:
    path = OUTPUT / name
    path.write_text(
        json.dumps(value, separators=(",", ":"), allow_nan=False) + "\n", encoding="utf-8"
    )
    print(path)


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Generate the Haas log-mel, tokenizer, and end-to-end parity golden fixtures."
    )
    parser.add_argument("--reference-repository", type=Path, required=True)
    parser.add_argument("--model-dir", type=Path, required=True)
    args = parser.parse_args()

    for package, required_version in REQUIRED_PACKAGES.items():
        actual_version = importlib.metadata.version(package)
        if actual_version != required_version:
            raise ValueError(f"{package} must be {required_version}; found {actual_version}.")
    verify_reference(args.reference_repository)
    verify_model(args.model_dir)

    sys.dont_write_bytecode = True
    sys.path.insert(0, str(args.reference_repository.resolve()))
    from ondevice.onnx.decoder import OrtDecoderSession
    from ondevice.onnx.run import OnnxTranscriber

    advance_blanks_one_frame(OrtDecoderSession)

    reference = OnnxTranscriber(
        args.model_dir, provider="cpu", threads=4, decoder_backend="onnx"
    )

    mel = reference.frontend(load_speech("voicevox_short")[:16000])
    write("haas_mel_golden.json", {"shape": list(mel.shape), "values": mel.reshape(-1).tolist()})

    tokenizer = reference.tokenizer
    cases = [[token_id] for token_id in range(3072)]
    cases += [[], [0], [33, 66], [227, 151, 130], [587, 587], [33, 587], [0, 587], [587, 590]]
    # Python 3.12 random.Random uses the Mersenne Twister generator.
    rng = random.Random(146005)
    cases += [[rng.randrange(3072) for _ in range(rng.randint(1, 40))] for _ in range(500)]
    write(
        "haas_tokenizer_golden.json",
        {"cases": [{"ids": ids, "expected": tokenizer.text(ids)} for ids in cases]},
    )

    clips = []
    for name in ("voicevox_short", "voicevox_long"):
        audio = load_speech(name)
        projected, _ = reference._run_encoder(reference.frontend(audio), None)
        token_ids: list[int] = []
        reference._make_decoder_session(0, None).decode_chunk(projected, token_ids)
        clips.append(
            {
                "resourceName": name,
                "sampleCount": len(audio),
                "tokenIDs": token_ids,
                "text": tokenizer.text(token_ids),
            }
        )
    write("haas_parity_golden.json", {"clips": clips})


if __name__ == "__main__":
    main()
