"""Accepts an evaluation record as the baseline of its evaluation set and platform."""

from __future__ import annotations

import argparse
import pathlib

from common.baseline import BASELINE_ROOT, load_record


def main(argv: list[str] | None = None, *, baseline_root: pathlib.Path = BASELINE_ROOT) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("record", type=pathlib.Path, help="results/record.json of a --full run")
    args = parser.parse_args(argv)
    record = load_record(args.record)
    path = record.baseline_path(baseline_root)
    if path.exists():
        print(f"replaces CER {load_record(path).total.cer:.4f}")
    record.write(path)
    print(f"accepted CER {record.total.cer:.4f}: {path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
