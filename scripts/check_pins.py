#!/usr/bin/env python3
"""版数・commit・SHA-256 のピンが scripts/pins.json と全箇所で一致することを検査する（stdlib のみ）。

使い方: python3 -B scripts/check_pins.py [repository-root]
対象: git が追跡する UTF-8 のテキストファイル。docs/records（日付付きの測定記録）、生成される lock
ファイル、この検査自身と pins.json は除く。次の二種類の規則で、見つけた値を pins.json の値と比べる。

- 全ファイルを走査する規則: 「ONNX Runtime 1.31.0」「silero-vad@<commit>」のように、ピンの名前の
  すぐ後ろに値が続く書き方。
- 特定のファイルに必須の規則: コードが名前の無い literal で再掲している場所（`Package.swift` の
  `onnxRuntimeVersion = "..."` など）。そのファイルで 1 件も見つからなければ、書き方が変わって
  検査が空振りしているとして失敗する。

意図的に別の値を置く行（無関係な古い版のテスト入力など）には `check_pins: ignore` を書く。

不一致は `path:line: ...` で報告し、1 件でもあれば終了コード 1 で終わる。
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Iterable

PINS_RELATIVE_PATH = "scripts/pins.json"
EXCLUDED_PREFIXES = ("docs/records/",)
EXCLUDED_NAMES = frozenset({"uv.lock", "Package.resolved", "packages.lock.json"})
EXCLUDED_PATHS = frozenset({PINS_RELATIVE_PATH, "scripts/check_pins.py", "scripts/test_check_pins.py"})

# この印のある行は、意図的に別の値を置いている（例: 無関係な古い版のテスト入力）として読み飛ばす。
IGNORE_MARKER = "check_pins: ignore"

SEMVER = r"(\d+\.\d+\.\d+)"
COMMIT = r"([0-9a-f]{40})"
SHA256 = r"([0-9a-f]{64})"

CLAUSE_TAGGER_MODEL = "app/MacAmbientJev/Sources/MacAmbientJevPortableRuntime/Resources/clause_tagger_model.json"


@dataclass(frozen=True)
class Rule:
    pin: str
    pattern: re.Pattern[str]
    # None なら全ファイルを走査する。タプルなら、そのファイルだけを走査し、各ファイルに 1 件以上を要求する。
    files: tuple[str, ...] | None = None


@dataclass(frozen=True)
class Problem:
    path: str
    line: int
    message: str

    def __str__(self) -> str:
        return f"{self.path}:{self.line}: {self.message}"


def _rule(pin: str, pattern: str, files: tuple[str, ...] | None = None, *, flags: int = 0) -> Rule:
    return Rule(pin, re.compile(pattern, flags), files)


RULES: tuple[Rule, ...] = (
    # ONNX Runtime
    _rule("onnxruntime.version", rf"onnx ?runtime(?:version)?\W{{1,6}}{SEMVER}", flags=re.IGNORECASE),
    _rule("onnxruntime.version", rf"\bORT {SEMVER}"),
    _rule("onnxruntime.version", rf'static let runtimeVersion = "{SEMVER}"',
          ("app/MacAmbientJev/Sources/MacAmbientJevONNX/ONNXSession.swift",)),
    _rule("onnxruntime.version", rf'let onnxRuntimeVersion = "{SEMVER}"', ("app/MacAmbientJev/Package.swift",)),
    _rule("onnxruntime.version", rf"\.build/onnxruntime/{SEMVER}/",
          ("scripts/build_app.sh", "scripts/verify_v1_app.sh")),
    _rule("onnxruntime.version", rf"\.build\\onnxruntime\\{SEMVER}\"", ("scripts/stage-windows-engine.ps1",)),
    _rule("onnxruntime.version", rf'"onnxruntimeVersion": "{SEMVER}"',
          ("app/MacAmbientJev/Tests/MacAmbientJevONNXTests/Resources/silero_reference.json",)),
    _rule("onnxruntime.version", rf"onnxruntime=={SEMVER}", ("tools/clause-tagger-export/pyproject.toml",)),
    _rule("onnxruntime.version", rf"onnxruntime=={SEMVER}", ("scripts/generate_haas_asr_fixtures.py",)),
    # Silero VAD
    _rule("silero_vad.commit", rf"silero[-_ ]vad[@/](?:tree/)?{COMMIT}", flags=re.IGNORECASE),
    _rule("silero_vad.commit", rf'static let revision = "{COMMIT}"',
          ("app/MacAmbientJev/Sources/MacAmbientJevPortableRuntime/SileroVADModel.swift",)),
    _rule("silero_vad.commit", rf'"modelCommit": "{COMMIT}"',
          ("app/MacAmbientJev/Tests/MacAmbientJevONNXTests/Resources/silero_reference.json",)),
    # 発話文タガー
    _rule("clause_tagger.model_revision", rf"model_revision\W{{1,6}}{SHA256}", flags=re.IGNORECASE),
    _rule("clause_tagger.model_revision", rf"state revision[^0-9a-f\n]{{1,8}}{SHA256}", flags=re.IGNORECASE),
    _rule("clause_tagger.model_revision", rf'"revision": "{SHA256}"', (CLAUSE_TAGGER_MODEL,)),
    _rule("clause_tagger.tokenizer_sha256", rf"(?:tokenizer_sha256|[Tt]okenizerSHA256)\W{{1,6}}{SHA256}"),
    _rule("clause_tagger.tokenizer_sha256", rf"tokenizer(?:\.json)?[^`\n]{{0,60}}`{SHA256}`", flags=re.IGNORECASE),
    _rule("clause_tagger.tokenizer_sha256", rf'"tokenizerSHA256": "{SHA256}"', (CLAUSE_TAGGER_MODEL,)),
    _rule("clause_tagger.source_commit", rf"(?:clause-tagger|utterance-tagger)(?:-onnx)?/(?:tree/|resolve/|blob/)?{COMMIT}"),
    _rule("clause_tagger.source_commit", rf'"commit": "{COMMIT}"', (CLAUSE_TAGGER_MODEL,)),
    _rule("clause_tagger.source_commit", rf'PINNED_COMMIT = "{COMMIT}"', ("scripts/test_fetch_clause_tagger.py",)),
    _rule("clause_tagger.source_commit", rf'source\.commit == "{COMMIT}"',
          ("app/MacAmbientJev/Tests/MacAmbientJevPortableRuntimeTests/PortableModelPreparationTests.swift",)),
)


def load_pins(root: Path, rules: tuple[Rule, ...] = RULES) -> dict[str, str]:
    """`pins.json` を読み、`<section>.<key>` から値への平らな辞書にする。形が違えば失敗する。"""
    data = json.loads((root / PINS_RELATIVE_PATH).read_text(encoding="utf-8"))
    flat: dict[str, str] = {}
    for rule in rules:
        section, key = rule.pin.split(".")
        value = data[section][key]
        if not isinstance(value, str) or not value:
            raise ValueError(f"{PINS_RELATIVE_PATH}: {rule.pin} must be a nonempty string")
        flat[rule.pin] = value
    return flat


def tracked_files(root: Path) -> list[str]:
    output = subprocess.run(
        ["git", "-C", str(root), "ls-files", "-z"], check=True, capture_output=True
    ).stdout
    return [name for name in output.decode("utf-8").split("\0") if name]


def is_scanned(path: str) -> bool:
    return (
        path not in EXCLUDED_PATHS
        and not path.startswith(EXCLUDED_PREFIXES)
        and path.rsplit("/", 1)[-1] not in EXCLUDED_NAMES
    )


def read_text(root: Path, path: str) -> str | None:
    try:
        return (root / path).read_text(encoding="utf-8")
    except UnicodeDecodeError:
        return None


def check_tokenizer_members(path: str, text: str, expected: str) -> Iterable[Problem]:
    """clause_tagger_model.json の role が tokenizer のメンバーの sha256 を検査する。"""
    lines = text.split("\n")
    sha_line = re.compile(rf'"sha256": "{SHA256}"')
    members = 0
    for index, line in enumerate(lines):
        if '"role": "tokenizer"' not in line:
            continue
        members += 1
        for offset in range(index, min(index + 8, len(lines))):
            match = sha_line.search(lines[offset])
            if match:
                if match.group(1) != expected:
                    yield Problem(path, offset + 1, f"tokenizer member sha256 is {match.group(1)}, expected {expected} (clause_tagger.tokenizer_sha256)")
                break
        else:
            yield Problem(path, index + 1, "tokenizer member has no sha256 within 8 lines")
    if members == 0:
        yield Problem(path, 1, 'no member with "role": "tokenizer" found')


def check(root: Path, paths: list[str], rules: tuple[Rule, ...] = RULES) -> list[Problem]:
    pins = load_pins(root, rules)
    problems: list[Problem] = []
    texts: dict[str, str] = {}
    for path in paths:
        if is_scanned(path):
            text = read_text(root, path)
            if text is not None:
                texts[path] = text

    for rule in rules:
        expected = pins[rule.pin]
        targets = texts if rule.files is None else {}
        if rule.files is not None:
            for path in rule.files:
                if path not in texts:
                    problems.append(Problem(path, 1, f"{rule.pin}: required file is missing or not scanned"))
                else:
                    targets[path] = texts[path]
        for path, text in targets.items():
            found = 0
            for match in rule.pattern.finditer(text):
                found += 1
                actual = match.group(1)
                line = text.count("\n", 0, match.start(1)) + 1
                if actual != expected and IGNORE_MARKER not in text.split("\n")[line - 1]:
                    problems.append(Problem(path, line, f"{rule.pin} is {actual}, expected {expected}"))
            if rule.files is not None and found == 0:
                problems.append(Problem(path, 1, f"{rule.pin}: pattern {rule.pattern.pattern!r} found no match; update check_pins.py with the file"))

    manifest = texts.get(CLAUSE_TAGGER_MODEL)
    if manifest is not None:
        problems.extend(check_tokenizer_members(CLAUSE_TAGGER_MODEL, manifest, pins["clause_tagger.tokenizer_sha256"]))
    return sorted(set(problems), key=lambda problem: (problem.path, problem.line, problem.message))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("root", nargs="?", type=Path, default=Path(__file__).resolve().parent.parent)
    arguments = parser.parse_args(argv)
    root = arguments.root.resolve()
    problems = check(root, tracked_files(root))
    for problem in problems:
        print(problem, file=sys.stderr)
    if problems:
        print(f"check_pins: {len(problems)} mismatch(es) against {PINS_RELATIVE_PATH}", file=sys.stderr)
        return 1
    print(f"check_pins: every pin matches {PINS_RELATIVE_PATH}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
