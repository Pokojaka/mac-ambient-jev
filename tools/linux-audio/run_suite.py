from __future__ import annotations

import argparse
import json
import os
import pathlib
import shutil
import subprocess
import sys
from dataclasses import dataclass
from enum import Enum
from typing import Mapping

from common.baseline import build_asr_baseline_record
from common.files import write_json_atomic


class Status(str, Enum):
    PASS = "PASS"
    FAIL = "FAIL"
    SKIPPED_MISSING_DEPENDENCY = "SKIPPED_MISSING_DEPENDENCY"


@dataclass(frozen=True)
class CheckResult:
    name: str
    status: Status
    detail: str | None = None

    def to_dict(self) -> dict:
        payload = {
            "name": self.name,
            "status": self.status.value,
        }
        if self.detail:
            payload["detail"] = self.detail
        return payload


@dataclass(frozen=True)
class SuiteSummary:
    overall: Status
    exit_code: int
    checks: tuple[CheckResult, ...]

    def to_dict(self) -> dict:
        return {
            "overall": self.overall.value,
            "exit_code": self.exit_code,
            "checks": [check.to_dict() for check in self.checks],
        }


def summarize(checks: list[CheckResult]) -> SuiteSummary:
    if any(check.status is Status.FAIL for check in checks):
        overall, code = Status.FAIL, 1
    elif any(check.status is Status.SKIPPED_MISSING_DEPENDENCY for check in checks):
        overall, code = Status.SKIPPED_MISSING_DEPENDENCY, 2
    else:
        overall, code = Status.PASS, 0
    return SuiteSummary(overall, code, tuple(checks))


def run_command(name: str, command: list[str], cwd: pathlib.Path) -> CheckResult:
    completed = subprocess.run(
        command,
        cwd=cwd,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    return CheckResult(
        name,
        Status.PASS if completed.returncode == 0 else Status.FAIL,
        completed.stdout.strip() or None,
    )


def optional_executable_check(name: str, executable: str) -> CheckResult:
    if shutil.which(executable) is None:
        return CheckResult(
            name,
            Status.SKIPPED_MISSING_DEPENDENCY,
            f"Executable {executable!r} is not installed",
        )
    return CheckResult(name, Status.PASS)


def optional_command_check(
    name: str,
    command: list[str],
    cwd: pathlib.Path,
    *,
    executables: tuple[str, ...] = (),
    paths: tuple[pathlib.Path, ...] = (),
    outputs: tuple[pathlib.Path, ...] = (),
) -> CheckResult:
    for executable in executables:
        if shutil.which(executable) is None:
            return CheckResult(
                name,
                Status.SKIPPED_MISSING_DEPENDENCY,
                f"Executable {executable!r} is not installed",
            )
    for path in paths:
        if not path.is_file():
            return CheckResult(
                name,
                Status.SKIPPED_MISSING_DEPENDENCY,
                f"Required file {str(path)!r} is missing",
            )
    result = run_command(name, command, cwd)
    if result.status is not Status.PASS:
        return result
    for output in outputs:
        if not output.is_file():
            return CheckResult(
                name,
                Status.FAIL,
                f"Expected output {str(output)!r} was not produced",
            )
    return result


def asr_baseline_check(
    *,
    name: str,
    audio_path: pathlib.Path,
    reference_path: pathlib.Path,
    artifact_path: pathlib.Path,
    evaluation_path: pathlib.Path,
    output_path: pathlib.Path,
) -> CheckResult:
    output_path.unlink(missing_ok=True)
    for path in (audio_path, reference_path, artifact_path, evaluation_path):
        if not path.is_file():
            return CheckResult(
                name,
                Status.SKIPPED_MISSING_DEPENDENCY,
                f"Required artifact {str(path)!r} is missing",
            )
    try:
        record = build_asr_baseline_record(
            artifact_path=artifact_path,
            evaluation_path=evaluation_path,
            audio_path=audio_path,
            reference_path=reference_path,
        )
        record.write(output_path)
    except Exception as exc:
        return CheckResult(name, Status.FAIL, f"{type(exc).__name__}: {exc}")
    return CheckResult(name, Status.PASS, str(output_path))


def required_model_path(
    environment: Mapping[str, str], name: str, *, directory: bool
) -> pathlib.Path:
    value = environment.get(name)
    if value is None or value == "":
        raise ValueError(f"{name} is required for --full")
    path = pathlib.Path(value)
    if not path.is_absolute():
        raise ValueError(f"{name} must be an absolute path")
    valid = path.is_dir() if directory else path.is_file()
    if not valid or not os.access(path, os.R_OK):
        kind = "readable directory" if directory else "readable file"
        raise ValueError(f"{name} must name an existing {kind}")
    return path


def asr_model_checks(
    *,
    here: pathlib.Path,
    audio_path: pathlib.Path,
    reference_path: pathlib.Path,
    work_root: pathlib.Path,
    threads: int,
    environment: Mapping[str, str],
) -> list[CheckResult]:
    work_root.mkdir(parents=True, exist_ok=True)
    asr_output = work_root / "haas-asr.json"
    segments_output = work_root / "haas-segments.json"
    evaluation_output = work_root / "asr-evaluation.json"
    baseline_output = work_root / "haas-asr-current.json"
    for output in (asr_output, segments_output, evaluation_output, baseline_output):
        output.unlink(missing_ok=True)

    try:
        silero_model = required_model_path(
            environment, "MAC_AMBIENT_JEV_SILERO_MODEL", directory=False
        )
        haas_directory = required_model_path(
            environment, "HAAS_ASR_ONNX_MODEL_DIRECTORY", directory=True
        )
    except ValueError as error:
        return [CheckResult("haas-asr-runner", Status.FAIL, str(error))]

    root = here.parents[1]
    package_path = root / "app" / "MacAmbientJev"
    checks = [
        optional_command_check(
            "haas-asr-runner",
            [
                "swift",
                "run",
                "--package-path",
                str(package_path),
                "-c",
                "release",
                "MacAmbientJevTranscribeFile",
                str(audio_path),
                "--silero-model",
                str(silero_model),
                "--asr-model-directory",
                str(haas_directory),
                "--threads",
                str(threads),
                "--output",
                str(segments_output),
                "--artifact-output",
                str(asr_output),
            ],
            root,
            executables=("swift",),
            paths=(audio_path,),
            outputs=(segments_output, asr_output),
        )
    ]
    checks.append(
        optional_command_check(
            "asr-evaluator",
            [
                "swift",
                "run",
                "--package-path",
                str(package_path),
                "-c",
                "release",
                "MacAmbientJevEvaluateASR",
                str(reference_path),
                str(asr_output),
                "--output",
                str(evaluation_output),
            ],
            root,
            executables=("swift",),
            paths=(reference_path, asr_output),
            outputs=(evaluation_output,),
        )
    )
    checks.append(
        asr_baseline_check(
            name="asr-baseline",
            audio_path=audio_path,
            reference_path=reference_path,
            artifact_path=asr_output,
            evaluation_path=evaluation_output,
            output_path=baseline_output,
        )
    )
    return checks


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser()
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--smoke", action="store_true")
    mode.add_argument("--full", action="store_true")
    parser.add_argument("--json", type=pathlib.Path)
    parser.add_argument("--full-audio", type=pathlib.Path)
    parser.add_argument("--full-asr-reference", type=pathlib.Path)
    parser.add_argument("--work-root", type=pathlib.Path)
    parser.add_argument("--threads", type=int)
    args = parser.parse_args(argv)
    full_options = {
        "--full-audio": args.full_audio,
        "--full-asr-reference": args.full_asr_reference,
        "--work-root": args.work_root,
        "--threads": args.threads,
    }
    if args.full:
        missing = [name for name, value in full_options.items() if value is None]
        if missing:
            parser.error(f"--full requires {', '.join(missing)}")
    else:
        given = [name for name, value in full_options.items() if value is not None]
        if given:
            parser.error(f"{', '.join(given)} requires --full")

    here = pathlib.Path(__file__).resolve().parent
    root = here.parents[1]
    checks = [
        run_command("portable-core", ["bash", "scripts/verify_portable.sh"], root),
        run_command(
            "python-unit-tests",
            [sys.executable, "-m", "pytest", "-q", "tests"],
            here,
        ),
        optional_executable_check("ffmpeg", "ffmpeg"),
        optional_executable_check("swift", "swift"),
    ]

    if args.full:
        checks.extend(
            asr_model_checks(
                here=here,
                audio_path=args.full_audio,
                reference_path=args.full_asr_reference,
                work_root=args.work_root,
                threads=args.threads,
                environment=os.environ,
            )
        )
    summary = summarize(checks)
    payload = summary.to_dict()
    print(json.dumps(payload, ensure_ascii=False, indent=2))
    if args.json:
        write_json_atomic(args.json, payload)
    return summary.exit_code


if __name__ == "__main__":
    raise SystemExit(main())
