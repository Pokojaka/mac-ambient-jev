"""Synthesizes a VOICEVOX script into the one WAV that the evaluation set locks by SHA-256."""

from __future__ import annotations

import argparse
import pathlib
import tempfile
import wave

from common.audio import SAMPLE_RATE, normalize_to_wav
from common.files import sha256_file
from common.voicevox_cli import engine_version, synthesize
from common.voicevox_script import load_script


SILENCE_SECONDS = 1


def synthesize_script(
    script_path: pathlib.Path,
    *,
    base_url: str,
    style_id: int,
    output: pathlib.Path,
) -> None:
    silence = b"\x00\x00" * (SAMPLE_RATE * SILENCE_SECONDS)
    parts: list[bytes] = []
    with tempfile.TemporaryDirectory() as directory:
        raw = pathlib.Path(directory) / "raw.wav"
        normalized = pathlib.Path(directory) / "normalized.wav"
        for utterance in load_script(script_path):
            synthesize(
                base_url=base_url,
                text=utterance.text,
                style_id=style_id,
                output=raw,
            )
            normalize_to_wav(raw, normalized)
            with wave.open(str(normalized), "rb") as wav:
                parts.append(wav.readframes(wav.getnframes()))
    output.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(output), "wb") as wav:
        wav.setnchannels(1)
        wav.setsampwidth(2)
        wav.setframerate(SAMPLE_RATE)
        wav.writeframes(silence.join(parts))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("script", type=pathlib.Path)
    parser.add_argument("--base-url", required=True)
    parser.add_argument("--style-id", type=int, required=True)
    parser.add_argument("--output", type=pathlib.Path, required=True)
    args = parser.parse_args()
    synthesize_script(
        args.script,
        base_url=args.base_url,
        style_id=args.style_id,
        output=args.output,
    )
    print(f"VOICEVOX ENGINE {engine_version(args.base_url)}")
    print(f"{sha256_file(args.output)}  {args.output}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
