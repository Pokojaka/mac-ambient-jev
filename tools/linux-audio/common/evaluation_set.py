"""The evaluation set: which recordings are scored, and how each reference is obtained.

Every file is locked by SHA-256. Relative paths are resolved against the manifest's directory,
so a private set can live next to its own recordings.
"""

from __future__ import annotations

import json
import pathlib
from collections.abc import Callable
from dataclasses import dataclass
from typing import Any

from common.audio import normalize_to_wav
from common.corpus import prepare_resource, require_path_element, require_sha256
from common.csj import csj_reference_text, parse_csj_transcript
from common.files import require_object_keys, sha256_file
from common.voicevox_script import load_script, script_reference_text


SCHEMA_VERSION = 1


@dataclass(frozen=True)
class LockedFile:
    path: pathlib.Path
    sha256: str

    def verified(self) -> pathlib.Path:
        if not self.path.is_file():
            raise FileNotFoundError(f"{self.path} does not exist")
        actual = sha256_file(self.path)
        if actual != self.sha256:
            raise ValueError(f"{self.path} has SHA-256 {actual}, expected {self.sha256}")
        return self.path


@dataclass(frozen=True)
class SourceFiles:
    audio: pathlib.Path
    reference_text: str


@dataclass(frozen=True)
class CSJSource:
    """A public CSJ sample, downloaded on demand and never redistributed."""

    audio: dict[str, Any]
    transcript: dict[str, Any]

    def fetch(self, cache_root: pathlib.Path) -> SourceFiles:
        audio = prepare_resource(self.audio, cache_root=cache_root)
        transcript = prepare_resource(self.transcript, cache_root=cache_root)
        utterances = parse_csj_transcript(transcript.read_text(encoding="utf-8"))
        return SourceFiles(audio, csj_reference_text(utterances))


@dataclass(frozen=True)
class VoicevoxSource:
    """Audio synthesized from a script. The script is the reference."""

    audio: LockedFile
    script: pathlib.Path

    def fetch(self, cache_root: pathlib.Path) -> SourceFiles:
        return SourceFiles(
            self.audio.verified(), script_reference_text(load_script(self.script))
        )


@dataclass(frozen=True)
class RecordingSource:
    """A local recording with a hand-checked reference. `reference_method` says how it was made."""

    audio: LockedFile
    reference: LockedFile
    reference_method: str

    def fetch(self, cache_root: pathlib.Path) -> SourceFiles:
        return SourceFiles(
            self.audio.verified(),
            self.reference.verified().read_text(encoding="utf-8").strip(),
        )


Source = CSJSource | VoicevoxSource | RecordingSource


@dataclass(frozen=True)
class EvaluationItem:
    id: str
    source: Source


@dataclass(frozen=True)
class EvaluationSet:
    id: str
    items: tuple[EvaluationItem, ...]


@dataclass(frozen=True)
class PreparedItem:
    id: str
    audio: pathlib.Path
    reference: pathlib.Path
    corpus: dict[str, str]


def _locked_file(value: object, label: str, base: pathlib.Path) -> LockedFile:
    data = require_object_keys(value, {"path", "sha256"}, label)
    return LockedFile(
        base / _nonempty_string(data["path"], f"{label}.path"),
        require_sha256(data["sha256"], f"{label}.sha256"),
    )


def _nonempty_string(value: object, label: str) -> str:
    if not isinstance(value, str) or not value:
        raise ValueError(f"{label} must be a nonempty string")
    return value


def _download(value: object, label: str) -> dict[str, Any]:
    data = require_object_keys(value, {"url", "filename", "sha256"}, label)
    _nonempty_string(data["url"], f"{label}.url")
    require_path_element(data["filename"], f"{label}.filename")
    require_sha256(data["sha256"], f"{label}.sha256")
    return data


def _csj(item: dict[str, Any], base: pathlib.Path) -> CSJSource:
    return CSJSource(
        _download(item["audio"], "audio"), _download(item["transcript"], "transcript")
    )


def _voicevox(item: dict[str, Any], base: pathlib.Path) -> VoicevoxSource:
    return VoicevoxSource(
        _locked_file(item["audio"], "audio", base),
        base / _nonempty_string(item["script"], "script"),
    )


def _recording(item: dict[str, Any], base: pathlib.Path) -> RecordingSource:
    return RecordingSource(
        _locked_file(item["audio"], "audio", base),
        _locked_file(item["reference"], "reference", base),
        _nonempty_string(item["reference_method"], "reference_method"),
    )


SOURCES: dict[str, tuple[set[str], Callable[[dict[str, Any], pathlib.Path], Source]]] = {
    "csj": ({"audio", "transcript"}, _csj),
    "voicevox": ({"audio", "script"}, _voicevox),
    "recording": ({"audio", "reference", "reference_method"}, _recording),
}


def load_evaluation_set(path: pathlib.Path) -> EvaluationSet:
    data = require_object_keys(
        json.loads(path.read_text(encoding="utf-8")),
        {"schema_version", "id", "items"},
        "evaluation set",
    )
    if type(data["schema_version"]) is not int or data["schema_version"] != SCHEMA_VERSION:
        raise ValueError("unsupported evaluation set schema_version")
    if not isinstance(data["items"], list) or not data["items"]:
        raise ValueError("evaluation set items must be a nonempty list")
    items: list[EvaluationItem] = []
    for value in data["items"]:
        source = value.get("source") if isinstance(value, dict) else None
        if source not in SOURCES:
            raise ValueError(f"item source must be one of {sorted(SOURCES)}, got {source!r}")
        keys, parse = SOURCES[source]
        item = require_object_keys(value, {"id", "source"} | keys, "item")
        items.append(
            EvaluationItem(require_path_element(item["id"], "item id"), parse(item, path.parent))
        )
    if len({item.id for item in items}) != len(items):
        raise ValueError("evaluation set item ids must be unique")
    return EvaluationSet(require_path_element(data["id"], "evaluation set id"), tuple(items))


def prepare_item(
    item: EvaluationItem, *, cache_root: pathlib.Path, output_root: pathlib.Path
) -> PreparedItem:
    files = item.source.fetch(cache_root / item.id)
    directory = output_root / item.id
    audio = normalize_to_wav(files.audio, directory / "audio.wav")
    reference = directory / "reference.txt"
    reference.write_text(files.reference_text + "\n", encoding="utf-8")
    return PreparedItem(
        item.id,
        audio,
        reference,
        {"audio": sha256_file(files.audio), "reference": sha256_file(reference)},
    )
