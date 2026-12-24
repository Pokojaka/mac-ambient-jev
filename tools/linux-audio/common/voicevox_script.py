"""The fixed VOICEVOX script: what is synthesized is also the ASR reference."""

from __future__ import annotations

import json
import pathlib
from dataclasses import dataclass


SCHEMA_VERSION = 1


@dataclass(frozen=True)
class ScriptUtterance:
    id: str
    text: str


def load_script(path: pathlib.Path) -> tuple[ScriptUtterance, ...]:
    data = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(data, dict) or data.get("schema_version") != SCHEMA_VERSION:
        raise ValueError(f"{path}: unsupported VOICEVOX script")
    utterances = tuple(
        ScriptUtterance(id=item["id"], text=item["text"])
        for item in data["utterances"]
    )
    if not utterances or any(not utterance.text for utterance in utterances):
        raise ValueError(f"{path}: every utterance needs text")
    return utterances


def script_reference_text(utterances: tuple[ScriptUtterance, ...]) -> str:
    return "".join(utterance.text for utterance in utterances)
