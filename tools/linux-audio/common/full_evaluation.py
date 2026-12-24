"""Scores every item of an evaluation set with the real ASR model."""

from __future__ import annotations

import json
import os
import pathlib
import platform
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass

from common.baseline import (
    EvaluationRecord,
    ItemRecord,
    item_metrics,
    load_record,
    regressions,
)
from common.checks import CheckResult, Status, executable_check
from common.evaluation_set import EvaluationSet, PreparedItem, prepare_item
from common.files import write_json_atomic


ROOT = pathlib.Path(__file__).resolve().parents[3]
PACKAGE = ROOT / "app/MacAmbientJev"
HAAS_MANIFEST = PACKAGE / "Sources/MacAmbientJevHaasASR/Resources/haas_asr_model.json"
HAAS_DIRECTORY = ROOT / ".build/haas-asr-model"
FAILURE_SCHEMA_VERSION = 1


@dataclass(frozen=True)
class Asset:
    """A pinned download: its fetch script prints the local path on the last line of stdout."""

    stage: str
    model: str
    revision: str
    command: tuple[str, ...]


def pinned_assets() -> tuple[Asset, Asset, Asset]:
    pins = json.loads((ROOT / "scripts/pins.json").read_text(encoding="utf-8"))
    haas = json.loads(HAAS_MANIFEST.read_text(encoding="utf-8"))
    return (
        Asset("onnxruntime", "Microsoft.ML.OnnxRuntime", pins["onnxruntime"]["version"],
              ("scripts/fetch_onnxruntime.py",)),
        Asset("silero-vad", "snakers4/silero-vad", pins["silero_vad"]["commit"],
              ("scripts/fetch_silero_vad.py",)),
        Asset("haas-asr", haas["repository"], haas["commit"],
              ("scripts/fetch_haas_asr_model.py", "--destination", str(HAAS_DIRECTORY))),
    )


class StageFailure(Exception):
    def __init__(self, checks: list[CheckResult]) -> None:
        self.checks = checks


@dataclass(frozen=True)
class Measured:
    returncode: int
    output: str
    peak_memory_bytes: int


def run_measured(command: list[str]) -> Measured:
    """Runs a command and reads its own peak resident memory, which Linux reports in KiB."""
    with tempfile.TemporaryFile() as log:
        process = subprocess.Popen(command, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT)
        _, status, usage = os.wait4(process.pid, 0)
        process.returncode = os.waitstatus_to_exitcode(status)
        log.seek(0)
        output = log.read().decode("utf-8", errors="replace").strip()
    return Measured(process.returncode, output, usage.ru_maxrss * 1024)


def run_stage(
    command: list[str], stage: str, *, item: str | None = None, asset: Asset | None = None
) -> tuple[CheckResult, Measured]:
    measured = run_measured(command)
    failed = measured.returncode != 0
    check = CheckResult(
        stage,
        Status.FAIL if failed else Status.PASS,
        f"exit code {measured.returncode}: {measured.output}" if failed else None,
        item=item,
        model=asset.model if asset else None,
        revision=asset.revision if asset else None,
    )
    if failed:
        raise StageFailure([check])
    return check, measured


def prepare_materials(
    evaluation_set: EvaluationSet, cache_root: pathlib.Path, output_root: pathlib.Path
) -> tuple[list[CheckResult], list[PreparedItem]]:
    """Prepares every item, so one run names every material that is missing."""
    checks: list[CheckResult] = []
    prepared: list[PreparedItem] = []
    for item in evaluation_set.items:
        try:
            prepared.append(
                prepare_item(item, cache_root=cache_root, output_root=output_root)
            )
        except Exception as error:
            checks.append(CheckResult(
                "material", Status.FAIL, f"{type(error).__name__}: {error}", item=item.id
            ))
        else:
            checks.append(CheckResult("material", Status.PASS, item=item.id))
    if len(prepared) != len(evaluation_set.items):
        raise StageFailure(checks)
    return checks, prepared


def build_tools() -> tuple[CheckResult, pathlib.Path]:
    # On Linux, SwiftPM deletes the committed Package.resolved unless resolution is disabled.
    build = [
        "swift", "build", "--package-path", str(PACKAGE), "-c", "release",
        "--disable-automatic-resolution",
    ]
    for product in ("MacAmbientJevTranscribeFile", "MacAmbientJevEvaluateASR"):
        check, _ = run_stage([*build, "--product", product], "build")
    _, shown = run_stage([*build, "--show-bin-path"], "build")
    return check, pathlib.Path(shown.output.splitlines()[-1])


def score_item(
    item: PreparedItem,
    output: pathlib.Path,
    *,
    bin_path: pathlib.Path,
    silero_model: str,
    haas: Asset,
    threads: int,
) -> tuple[list[CheckResult], dict, str, ItemRecord]:
    output.mkdir(parents=True)
    artifact = output / "haas-asr.json"
    evaluation = output / "asr-evaluation.json"
    transcribed, measured = run_stage(
        [
            str(bin_path / "MacAmbientJevTranscribeFile"), str(item.audio),
            "--silero-model", silero_model,
            "--asr-model-directory", str(HAAS_DIRECTORY),
            "--threads", str(threads),
            "--output", str(output / "haas-segments.json"),
            "--artifact-output", str(artifact),
        ],
        "transcribe", item=item.id, asset=haas,
    )
    evaluated, _ = run_stage(
        [
            str(bin_path / "MacAmbientJevEvaluateASR"), str(item.reference), str(artifact),
            "--output", str(evaluation),
        ],
        "evaluate", item=item.id,
    )
    engine, normalizer_version, metrics = item_metrics(
        artifact, evaluation, peak_memory_bytes=measured.peak_memory_bytes
    )
    shutil.copyfile(item.reference, output / "reference.txt")
    return [transcribed, evaluated], engine, normalizer_version, ItemRecord(item.corpus, metrics)


def compare_with_baseline(
    record: EvaluationRecord, baseline_root: pathlib.Path
) -> CheckResult:
    name = "baseline-comparison"
    path = record.baseline_path(baseline_root)
    if not path.is_file():
        return CheckResult(
            name, Status.SKIPPED_MISSING_DEPENDENCY,
            f"No accepted baseline at {path}. "
            "Accept a record with tools/linux-audio/promote_baseline.py",
        )
    try:
        found = regressions(load_record(path), record)
    except ValueError as error:
        return CheckResult(name, Status.FAIL, f"Comparison refused: {error}")
    return CheckResult(name, Status.FAIL if found else Status.PASS, "\n".join(found) or None)


def publish_results(staged: pathlib.Path, results: pathlib.Path, scratch: pathlib.Path) -> None:
    if results.is_symlink() or (results.exists() and not results.is_dir()):
        raise ValueError(f"{results} must be a real directory")
    if results.exists():
        results.rename(scratch / "previous-results")
    staged.rename(results)


def measure(
    evaluation_set: EvaluationSet,
    checks: list[CheckResult],
    *,
    work_root: pathlib.Path,
    scratch: pathlib.Path,
    threads: int,
) -> EvaluationRecord:
    if sys.platform != "linux":
        raise StageFailure([CheckResult(
            "platform", Status.SKIPPED_MISSING_DEPENDENCY,
            f"--full runs on Linux, not {sys.platform}; use the container in docs/linux.md",
        )])
    executables = [executable_check(name) for name in ("ffmpeg", "swift")]
    if any(check.status is not Status.PASS for check in executables):
        raise StageFailure(executables)
    checks += executables

    material_checks, prepared = prepare_materials(
        evaluation_set, work_root / "cache", scratch / "materials"
    )
    checks += material_checks

    paths: dict[str, str] = {}
    assets = pinned_assets()
    for asset in assets:
        check, fetched = run_stage(
            [sys.executable, *asset.command], asset.stage, asset=asset
        )
        checks.append(check)
        paths[asset.stage] = fetched.output.splitlines()[-1]
    haas = assets[-1]

    build_check, bin_path = build_tools()
    checks.append(build_check)

    staged = scratch / "results"
    items: dict[str, ItemRecord] = {}
    identities: list[tuple[dict, str]] = []
    for item in prepared:
        item_checks, engine, normalizer_version, items[item.id] = score_item(
            item, staged / item.id, bin_path=bin_path,
            silero_model=paths["silero-vad"], haas=haas, threads=threads,
        )
        checks += item_checks
        identities.append((engine, normalizer_version))
    if any(identity != identities[0] for identity in identities):
        raise ValueError("the engine changed during the run")
    record = EvaluationRecord(
        evaluation_set=evaluation_set.id,
        platform=f"{sys.platform}-{platform.machine()}",
        engine=identities[0][0],
        normalizer_version=identities[0][1],
        items=items,
    )
    record.write(staged / "record.json")
    publish_results(staged, work_root / "results", scratch)
    return record


def run_full_evaluation(
    evaluation_set: EvaluationSet,
    *,
    work_root: pathlib.Path,
    threads: int,
    baseline_root: pathlib.Path,
) -> tuple[list[CheckResult], EvaluationRecord | None]:
    """Either publishes work_root/results or writes work_root/failure.json, never both from one run."""
    work_root.mkdir(parents=True, exist_ok=True)
    failure_path = work_root / "failure.json"
    failure_path.unlink(missing_ok=True)
    checks: list[CheckResult] = []
    with tempfile.TemporaryDirectory(prefix=".run-suite-", dir=work_root) as scratch:
        try:
            record = measure(
                evaluation_set, checks,
                work_root=work_root, scratch=pathlib.Path(scratch), threads=threads,
            )
        except StageFailure as failure:
            checks += failure.checks
            write_json_atomic(failure_path, {
                "schema_version": FAILURE_SCHEMA_VERSION,
                "evaluation_set": evaluation_set.id,
                "failures": [
                    {
                        "stage": check.name, "item": check.item, "model": check.model,
                        "revision": check.revision, "reason": check.detail,
                    }
                    for check in failure.checks if check.status is not Status.PASS
                ],
            })
            return checks, None
    checks.append(compare_with_baseline(record, baseline_root))
    return checks, record


def report(record: EvaluationRecord) -> dict:
    def row(metrics) -> dict:
        return {
            "cer": round(metrics.cer, 4),
            "rtf": round(metrics.rtf, 4),
            "audio_seconds": round(metrics.audio_seconds, 1),
            "inference_seconds": round(metrics.inference_seconds, 2),
            "model_load_seconds": round(metrics.model_load_seconds, 2),
            "peak_memory_mib": round(metrics.peak_memory_bytes / 2**20),
        }

    return {
        "evaluation_set": record.evaluation_set,
        "platform": record.platform,
        "total": row(record.total),
        "items": {item_id: row(item.metrics) for item_id, item in record.items.items()},
    }
