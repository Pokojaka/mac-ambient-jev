from __future__ import annotations

import argparse
import json
import pathlib
import subprocess
import sys

from common.baseline import BASELINE_ROOT
from common.checks import CheckResult, Status, executable_check, summarize
from common.evaluation_set import load_evaluation_set
from common.files import write_json_atomic
from common.full_evaluation import ROOT, report, run_full_evaluation


HERE = pathlib.Path(__file__).resolve().parent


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


def smoke_checks() -> list[CheckResult]:
    return [
        run_command("portable-core", ["bash", "scripts/verify_portable.sh"], ROOT),
        run_command(
            "python-unit-tests", [sys.executable, "-m", "pytest", "-q", "tests"], HERE
        ),
        executable_check("ffmpeg"),
        executable_check("swift"),
    ]


def positive_int(value: str) -> int:
    number = int(value)
    if number < 1:
        raise argparse.ArgumentTypeError("must be a positive integer")
    return number


def main(argv: list[str] | None = None, *, baseline_root: pathlib.Path = BASELINE_ROOT) -> int:
    parser = argparse.ArgumentParser()
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--smoke", action="store_true")
    mode.add_argument("--full", action="store_true")
    parser.add_argument("--json", type=pathlib.Path)
    parser.add_argument("--evaluation-set", type=pathlib.Path)
    parser.add_argument("--work-root", type=pathlib.Path)
    parser.add_argument("--threads", type=positive_int)
    args = parser.parse_args(argv)
    full_options = {
        "--evaluation-set": args.evaluation_set,
        "--work-root": args.work_root,
        "--threads": args.threads,
    }
    if args.full:
        missing = [name for name, value in full_options.items() if value is None]
        if missing:
            parser.error(f"--full requires {', '.join(missing)}")
        checks, record = run_full_evaluation(
            load_evaluation_set(args.evaluation_set.absolute()),
            work_root=args.work_root.absolute(),
            threads=args.threads,
            baseline_root=baseline_root,
        )
    else:
        given = [name for name, value in full_options.items() if value is not None]
        if given:
            parser.error(f"{', '.join(given)} requires --full")
        checks, record = smoke_checks(), None

    overall, exit_code = summarize(checks)
    payload = {
        "overall": overall.value,
        "exit_code": exit_code,
        "checks": [check.to_dict() for check in checks],
    }
    if record is not None:
        payload["evaluation"] = report(record)
    print(json.dumps(payload, ensure_ascii=False, indent=2))
    if args.json:
        write_json_atomic(args.json, payload)
    return exit_code


if __name__ == "__main__":
    raise SystemExit(main())
