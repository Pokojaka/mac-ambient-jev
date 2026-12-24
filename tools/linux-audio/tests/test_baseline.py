import dataclasses
import json

import pytest

from common.baseline import (
    EvaluationRecord,
    ItemMetrics,
    ItemRecord,
    load_record,
    regressions,
)
from evaluation_helpers import ENGINE


def item(*, edits=10, required=1_000, peak=1_000_000, audio="a" * 64):
    return ItemRecord(
        {"audio": audio, "reference": "b" * 64},
        ItemMetrics(
            edits=edits, required_characters=required, audio_seconds=10.0,
            model_load_seconds=2.0, inference_seconds=1.0, peak_memory_bytes=peak,
        ),
    )


def record(**overrides):
    fields = {
        "evaluation_set": "set", "platform": "linux-x86_64", "engine": ENGINE,
        "normalizer_version": "1", "items": {"short": item(required=100, edits=1), "long": item()},
    }
    return EvaluationRecord(**{**fields, **overrides})


def test_record_round_trip(tmp_path):
    record().write(tmp_path / "record.json")
    assert load_record(tmp_path / "record.json") == record()


def test_total_weights_cer_by_characters_and_takes_the_largest_peak():
    total = record(items={
        "short": item(edits=5, required=10, peak=7), "long": item(edits=0, required=90, peak=9),
    }).total
    assert total.cer == pytest.approx(0.05)
    assert total.rtf == pytest.approx(0.1)
    assert total.peak_memory_bytes == 9


def test_identical_record_has_no_regression():
    assert regressions(record(), record()) == []


def test_small_changes_and_improvements_are_accepted():
    current = record(items={
        "short": item(required=100, edits=2), "long": item(edits=9, peak=1_050_000),
    })
    assert regressions(record(), current) == []


def test_total_cer_regression_is_reported():
    current = record(items={"short": item(required=100, edits=1), "long": item(edits=17)})
    (found,) = regressions(record(), current)
    assert found.startswith("total: CER")


def test_one_bad_item_is_reported_even_when_the_total_hides_it():
    current = record(items={"short": item(required=100, edits=5), "long": item(edits=6)})
    (found,) = regressions(record(), current)
    assert found.startswith("short: CER")


def test_peak_memory_regression_is_reported():
    current = record(items={"short": item(required=100, edits=1), "long": item(peak=1_200_000)})
    (found,) = regressions(record(), current)
    assert "peak memory" in found


def test_slower_run_is_not_a_regression():
    slow = {
        name: dataclasses.replace(
            value, metrics=dataclasses.replace(value.metrics, inference_seconds=9.0)
        )
        for name, value in record().items.items()
    }
    assert regressions(record(), record(items=slow)) == []


@pytest.mark.parametrize("overrides, name", [
    ({"engine": {**ENGINE, "revision": "other"}}, "engine"),
    ({"platform": "linux-aarch64"}, "platform"),
    ({"normalizer_version": "2"}, "normalizer_version"),
    ({"items": {"short": item(required=100, edits=1)}}, "corpus"),
    ({"items": {"short": item(required=100, edits=1), "long": item(audio="c" * 64)}}, "corpus"),
])
def test_different_conditions_are_refused(overrides, name):
    with pytest.raises(ValueError, match=f"{name} does not match"):
        regressions(record(), record(**overrides))


@pytest.mark.parametrize("change", [
    {"schema_version": 2}, {"schema_version": 3.0}, {"extra": 1}, {"items": {}},
])
def test_invalid_record_files_are_refused(tmp_path, change):
    path = tmp_path / "record.json"
    record().write(path)
    path.write_text(json.dumps({**json.loads(path.read_text()), **change}))
    with pytest.raises(ValueError):
        load_record(path)


@pytest.mark.parametrize("change", [
    {"edits": -1}, {"required_characters": 0}, {"audio_seconds": 0},
    {"inference_seconds": float("nan")}, {"peak_memory_bytes": 1.5},
])
def test_invalid_metrics_are_refused(change):
    with pytest.raises(ValueError, match="metric"):
        dataclasses.replace(item().metrics, **change)
