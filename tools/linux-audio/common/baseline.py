"""Evaluation records, and the comparison of a record with the accepted baseline."""

from __future__ import annotations

import json
import math
import pathlib
from dataclasses import asdict, dataclass
from typing import Any

from common.artifact import validate_asr_artifact
from common.corpus import require_path_element, require_sha256
from common.files import require_object_keys, write_json_atomic


SCHEMA_VERSION = 3
BASELINE_ROOT = pathlib.Path(__file__).resolve().parents[3] / "baselines"

# docs/linux.md「baseline との比較」に、値の根拠になる実測値がある。
TOTAL_CER_TOLERANCE = 0.005
ITEM_CER_TOLERANCE = 0.02
PEAK_MEMORY_TOLERANCE_RATIO = 0.10


@dataclass(frozen=True)
class ItemMetrics:
    edits: int
    required_characters: int
    audio_seconds: float
    model_load_seconds: float
    inference_seconds: float
    peak_memory_bytes: int

    def __post_init__(self) -> None:
        for name in ("edits", "required_characters", "peak_memory_bytes"):
            value = getattr(self, name)
            if type(value) is not int or value < (0 if name == "edits" else 1):
                raise ValueError(f"metric {name} must be a positive integer (edits may be 0)")
        for name in ("audio_seconds", "model_load_seconds", "inference_seconds"):
            value = getattr(self, name)
            if type(value) not in (int, float) or not math.isfinite(value) or value < 0:
                raise ValueError(f"metric {name} must be a finite nonnegative number")
        if self.audio_seconds == 0:
            raise ValueError("metric audio_seconds must be positive")

    @property
    def cer(self) -> float:
        return self.edits / self.required_characters

    @property
    def rtf(self) -> float:
        return self.inference_seconds / self.audio_seconds


@dataclass(frozen=True)
class ItemRecord:
    corpus: dict[str, str]
    metrics: ItemMetrics

    def __post_init__(self) -> None:
        require_object_keys(self.corpus, {"audio", "reference"}, "corpus")
        for name, digest in self.corpus.items():
            require_sha256(digest, f"corpus.{name}")


@dataclass(frozen=True)
class EvaluationRecord:
    """One run over a whole evaluation set, with every condition the numbers depend on."""

    evaluation_set: str
    platform: str
    engine: dict[str, Any]
    normalizer_version: str
    items: dict[str, ItemRecord]

    def __post_init__(self) -> None:
        require_path_element(self.evaluation_set, "evaluation_set")
        require_path_element(self.platform, "platform")
        if not isinstance(self.engine, dict) or not self.engine:
            raise ValueError("engine must be a nonempty object")
        if not isinstance(self.normalizer_version, str) or not self.normalizer_version:
            raise ValueError("normalizer_version is required")
        if not self.items:
            raise ValueError("items must not be empty")

    @property
    def total(self) -> ItemMetrics:
        """Sums over the set. The peak is the largest one, since each item runs in its own process."""
        metrics = [item.metrics for item in self.items.values()]
        return ItemMetrics(
            edits=sum(metric.edits for metric in metrics),
            required_characters=sum(metric.required_characters for metric in metrics),
            audio_seconds=sum(metric.audio_seconds for metric in metrics),
            model_load_seconds=sum(metric.model_load_seconds for metric in metrics),
            inference_seconds=sum(metric.inference_seconds for metric in metrics),
            peak_memory_bytes=max(metric.peak_memory_bytes for metric in metrics),
        )

    def baseline_path(self, root: pathlib.Path) -> pathlib.Path:
        return root / self.evaluation_set / f"{self.platform}.json"

    def write(self, path: pathlib.Path) -> None:
        write_json_atomic(path, {"schema_version": SCHEMA_VERSION, **asdict(self)})


def load_record(path: pathlib.Path) -> EvaluationRecord:
    data = require_object_keys(
        json.loads(path.read_text(encoding="utf-8")),
        {"schema_version", "evaluation_set", "platform", "engine", "normalizer_version", "items"},
        "evaluation record",
    )
    if type(data["schema_version"]) is not int or data["schema_version"] != SCHEMA_VERSION:
        raise ValueError("unsupported evaluation record schema_version")
    if not isinstance(data["items"], dict):
        raise ValueError("items must be a JSON object")
    items = {}
    for item_id, value in data["items"].items():
        item = require_object_keys(value, {"corpus", "metrics"}, f"items.{item_id}")
        metrics = require_object_keys(
            item["metrics"], set(ItemMetrics.__dataclass_fields__), f"items.{item_id}.metrics"
        )
        items[item_id] = ItemRecord(item["corpus"], ItemMetrics(**metrics))
    return EvaluationRecord(
        evaluation_set=data["evaluation_set"],
        platform=data["platform"],
        engine=data["engine"],
        normalizer_version=data["normalizer_version"],
        items=items,
    )


def item_metrics(
    artifact_path: pathlib.Path, evaluation_path: pathlib.Path, *, peak_memory_bytes: int
) -> tuple[dict[str, Any], str, ItemMetrics]:
    """Returns the engine identity, the normalizer version, and the metrics of one item."""
    artifact = json.loads(artifact_path.read_text(encoding="utf-8"))
    validate_asr_artifact(artifact)
    evaluation = json.loads(evaluation_path.read_text(encoding="utf-8"))
    cer = evaluation["cer"]
    runtime = artifact["runtime"]
    return artifact["engine"], evaluation["normalizer_version"], ItemMetrics(
        edits=cer["substitutions"] + cer["deletions"] + cer["insertions"],
        required_characters=cer["required_reference_characters"],
        audio_seconds=runtime["audio_seconds"],
        model_load_seconds=runtime["model_load_seconds"],
        inference_seconds=runtime["inference_seconds"],
        peak_memory_bytes=peak_memory_bytes,
    )


def require_same_conditions(baseline: EvaluationRecord, current: EvaluationRecord) -> None:
    def corpus(record: EvaluationRecord) -> dict[str, dict[str, str]]:
        return {item_id: item.corpus for item_id, item in record.items.items()}

    mismatched = [
        name
        for name in ("evaluation_set", "platform", "engine", "normalizer_version")
        if getattr(baseline, name) != getattr(current, name)
    ]
    if corpus(baseline) != corpus(current):
        mismatched.append("corpus")
    if mismatched:
        raise ValueError(f"{', '.join(mismatched)} does not match the accepted baseline")


def regressions(baseline: EvaluationRecord, current: EvaluationRecord) -> list[str]:
    """Regressions of CER and peak memory. Time varies between runs, so it is only reported."""
    require_same_conditions(baseline, current)
    found = []

    def check_cer(name: str, before: float, after: float, tolerance: float) -> None:
        if after - before > tolerance:
            found.append(f"{name}: CER {before:.4f} -> {after:.4f} (tolerance +{tolerance})")

    check_cer("total", baseline.total.cer, current.total.cer, TOTAL_CER_TOLERANCE)
    for item_id, item in baseline.items.items():
        check_cer(
            item_id, item.metrics.cer, current.items[item_id].metrics.cer, ITEM_CER_TOLERANCE
        )
    before, after = baseline.total.peak_memory_bytes, current.total.peak_memory_bytes
    if after > before * (1 + PEAK_MEMORY_TOLERANCE_RATIO):
        found.append(
            f"total: peak memory {before} -> {after} bytes "
            f"(tolerance +{PEAK_MEMORY_TOLERANCE_RATIO:.0%})"
        )
    return found
