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

規則は「ピンの名前の近くにある値」を読むので、書き方が規則から外れた記述は見逃される。そこで
`unmatched_occurrences` が、対象のファイルすべてからピンの値そのものを探し、どの規則にも拾われない
出現を失敗として報告する。新しい書き方が増えたら、規則を足して拾う。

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

PINS_RELATIVE_PATH = "scripts/pins.json"
EXCLUDED_PREFIXES = ("docs/records/",)
EXCLUDED_NAMES = frozenset({"uv.lock", "Package.resolved", "packages.lock.json"})
EXCLUDED_PATHS = frozenset({PINS_RELATIVE_PATH, "scripts/check_pins.py", "scripts/test_check_pins.py"})

# この印のある行は、意図的に別の値を置いている（例: 無関係な古い版のテスト入力）として読み飛ばす。
IGNORE_MARKER = "check_pins: ignore"

SEMVER = r"(\d+\.\d+\.\d+)"
COMMIT = r"([0-9a-f]{40})"
SHA256 = r"([0-9a-f]{64})"

WIRE_FIXTURE = "app/MacAmbientJev/Tests/MacAmbientJevEngineProtocolTests/Fixtures/wire-v1.ndjson"
CLAUSE_TAGGER_MODEL = "app/MacAmbientJev/Sources/MacAmbientJevPortableRuntime/Resources/clause_tagger_model.json"


@dataclass(frozen=True)
class Found:
    """規則が拾った値と、その値の文字位置。"""

    value: str
    start: int
    end: int


@dataclass(frozen=True)
class InvalidMember:
    start: int
    message: str


@dataclass(frozen=True)
class Rule:
    pin: str
    # 正規表現の第 1 グループが値。`member_role` を持つ規則では使わない。
    pattern: re.Pattern[str] | None
    # None なら全ファイルを走査する。タプルなら、そのファイルだけを走査し、各ファイルに 1 件以上を要求する。
    files: tuple[str, ...] | None = None
    # JSON の中で `role` がこの値のメンバー全ての `sha256` を、キーの順序によらず読む。
    member_role: str | None = None

    @property
    def description(self) -> str:
        return f"pattern {self.pattern.pattern!r}" if self.pattern is not None else f"members with role {self.member_role!r}"

    def occurrences(self, text: str) -> list[Found | InvalidMember]:
        if self.pattern is not None:
            return [Found(match.group(1), *match.span(1)) for match in self.pattern.finditer(text)]
        return self._member_occurrences(text)

    def _member_occurrences(self, text: str) -> list[Found | InvalidMember]:
        decoder = json.JSONDecoder()
        document = decoder.decode(text)
        if not isinstance(document, dict):
            return []

        def skip_space(index: int) -> int:
            while index < len(text) and text[index] in " \t\r\n":
                index += 1
            return index

        # The full decode above validated every delimiter traversed here.
        def children(start: int, *, object_keys: bool):
            index = skip_space(start + 1)
            child_index = 0
            closing = "}" if object_keys else "]"
            while text[index] != closing:
                if object_keys:
                    key, index = decoder.raw_decode(text, index)
                    index = skip_space(index) + 1
                    index = skip_space(index)
                else:
                    key = child_index
                value_start = index
                value, index = decoder.raw_decode(text, index)
                yield key, value, value_start, index
                index = skip_space(index)
                if text[index] != ",":
                    break
                index = skip_space(index + 1)
                child_index += 1

        def fields(start: int) -> dict[object, tuple[object, int, int]]:
            return {
                key: (value, value_start, value_end)
                for key, value, value_start, value_end in children(start, object_keys=True)
            }

        root_fields = fields(skip_space(0))
        occurrences: list[Found | InvalidMember] = []
        for array_name in ("members", "coremlMembers"):
            array_field = root_fields.get(array_name)
            if array_field is None or not isinstance(array_field[0], list):
                continue
            for index, member, member_start, _ in children(array_field[1], object_keys=False):
                if not isinstance(member, dict) or member.get("role") != self.member_role:
                    continue
                label = f"tokenizer member {array_name}[{index}]"
                name = member.get("name")
                if isinstance(name, str):
                    label += f" ({name})"
                sha256 = fields(member_start).get("sha256")
                if sha256 is None:
                    occurrences.append(InvalidMember(member_start, f"{label} is missing sha256"))
                elif not isinstance(sha256[0], str):
                    occurrences.append(InvalidMember(sha256[1], f"{label} sha256 must be a string"))
                else:
                    occurrences.append(Found(sha256[0], sha256[1] + 1, sha256[2] - 1))
        return occurrences


@dataclass(frozen=True)
class Problem:
    path: str
    line: int
    message: str

    def __str__(self) -> str:
        return f"{self.path}:{self.line}: {self.message}"


def _rule(pin: str, pattern: str, files: tuple[str, ...] | None = None, *, flags: int = 0) -> Rule:
    return Rule(pin, re.compile(pattern, flags), files)


# 別のピンの名前や文の区切りを跨がない、1 文の範囲の文字。
SAME_SENTENCE = r"(?:(?!silero[-_ ]vad|utterance[-_ ]tagger|clause[-_ ]tagger|onnx[-_ ]?runtime|[。！？]|\.\)?(?:\s|$))[^\n])"


RULES: tuple[Rule, ...] = (
    # ONNX Runtime
    _rule("onnxruntime.version", rf"onnx ?runtime(?:version)?\W{{1,6}}{SEMVER}", flags=re.IGNORECASE),
    _rule("onnxruntime.version", rf"\bORT {SEMVER}"),
    _rule("onnxruntime.version", rf"onnx ?runtime の固定版 {SEMVER}", flags=re.IGNORECASE),
    _rule("onnxruntime.version", rf"Microsoft\.ML\.OnnxRuntime/{SEMVER}"),
    _rule("onnxruntime.version", rf"runtimeVersion`[^`\n]{{1,8}}`{SEMVER}`"),
    _rule("onnxruntime.version", rf"onnxruntime[^\n]{{0,200}}?\bversion `{SEMVER}`", flags=re.IGNORECASE),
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
    _rule("silero_vad.commit", rf"silero[-_ ]vad[@/](?:tree/|blob/|raw/|resolve/)?{COMMIT}", flags=re.IGNORECASE),
    _rule("silero_vad.commit", rf"silero{SAME_SENTENCE}{{0,400}}?\bcommit `{COMMIT}`", flags=re.IGNORECASE),
    _rule("silero_vad.commit", rf"upstream v\d+\.\d+\.\d+ release の commit `{COMMIT}`"),
    _rule("silero_vad.commit", rf'static let revision = "{COMMIT}"',
          ("app/MacAmbientJev/Sources/MacAmbientJevPortableRuntime/SileroVADModel.swift",)),
    _rule("silero_vad.commit", rf'"modelCommit": "{COMMIT}"',
          ("app/MacAmbientJev/Tests/MacAmbientJevONNXTests/Resources/silero_reference.json",)),
    # 発話文タガー
    _rule("clause_tagger.model_revision", rf"model_revision\W{{1,6}}{SHA256}", flags=re.IGNORECASE),
    _rule("clause_tagger.model_revision", rf"state revision[^0-9a-f\n]{{1,8}}{SHA256}", flags=re.IGNORECASE),
    _rule("clause_tagger.model_revision", rf"model revision[^`\n]{{1,8}}`{SHA256}`", flags=re.IGNORECASE),
    _rule("clause_tagger.model_revision", rf'"revision":"{SHA256}"', (WIRE_FIXTURE,)),
    _rule("clause_tagger.model_revision", rf'"revision": "{SHA256}"', (CLAUSE_TAGGER_MODEL,)),
    _rule("clause_tagger.tokenizer_sha256", rf"(?:tokenizer_sha256|[Tt]okenizerSHA256)\W{{1,6}}{SHA256}"),
    _rule("clause_tagger.tokenizer_sha256", rf"tokenizer(?:\.json)?[^`\n]{{0,60}}`{SHA256}`", flags=re.IGNORECASE),
    _rule("clause_tagger.tokenizer_sha256", rf'"tokenizerSHA256": "{SHA256}"', (CLAUSE_TAGGER_MODEL,)),
    Rule("clause_tagger.tokenizer_sha256", None, (CLAUSE_TAGGER_MODEL,), member_role="tokenizer"),
    _rule("clause_tagger.source_commit", rf"(?:clause-tagger|utterance-tagger)(?:-onnx)?/(?:tree/|resolve/|blob/)?{COMMIT}"),
    _rule("clause_tagger.source_commit", rf"utterance-tagger{SAME_SENTENCE}{{0,300}}?commit \[?`{COMMIT}`", flags=re.IGNORECASE),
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
            for occurrence in rule.occurrences(text):
                found += 1
                line = text.count("\n", 0, occurrence.start) + 1
                if isinstance(occurrence, InvalidMember):
                    problems.append(Problem(path, line, f"{rule.pin}: {occurrence.message}"))
                elif occurrence.value != expected and IGNORE_MARKER not in text.split("\n")[line - 1]:
                    problems.append(Problem(path, line, f"{rule.pin} is {occurrence.value}, expected {expected}"))
            if rule.files is not None and found == 0:
                problems.append(Problem(path, 1, f"{rule.pin}: {rule.description} found no match; update check_pins.py with the file"))
    return sorted(set(problems), key=lambda problem: (problem.path, problem.line, problem.message))


def value_pattern(value: str) -> re.Pattern[str]:
    """ピンの値そのもの。前後が英数字や版数の一部（`1.31.0.1`、`x1.31.0`）である出現は別の値として除く。
    版数は `v` / `V` を前に付けた書き方（`v1.31.0`）も、hex は大文字（`ABCD…`）も同じ値として拾う。"""
    if "." in value:
        return re.compile(rf"(?:(?<![0-9A-Za-z])|(?<=(?<![0-9A-Za-z])[vV]))(?<![0-9]\.){re.escape(value)}(?![0-9A-Za-z])(?!\.[0-9])")
    return re.compile(rf"(?<![0-9A-Za-z]){re.escape(value)}(?![0-9A-Za-z])", re.IGNORECASE)


def unmatched_occurrences(root: Path, paths: list[str], rules: tuple[Rule, ...] = RULES) -> list[Problem]:
    """どの規則にも拾われないピンの値の出現。規則の書き方から外れた記述を見つける。"""
    pins = load_pins(root, rules)
    problems: list[Problem] = []
    for path in paths:
        if not is_scanned(path):
            continue
        text = read_text(root, path)
        if text is None:
            continue
        lines = text.split("\n")
        for pin, value in pins.items():
            covered = {
                (occurrence.start, occurrence.end)
                for rule in rules
                if rule.pin == pin and (rule.files is None or path in rule.files)
                for occurrence in rule.occurrences(text)
                if isinstance(occurrence, Found)
            }
            for match in value_pattern(value).finditer(text):
                line = text.count("\n", 0, match.start()) + 1
                if match.span() not in covered and IGNORE_MARKER not in lines[line - 1]:
                    problems.append(Problem(path, line, f"{pin} value {value} is not matched by any rule; add a rule to check_pins.py"))
    return sorted(set(problems), key=lambda problem: (problem.path, problem.line, problem.message))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("root", nargs="?", type=Path, default=Path(__file__).resolve().parent.parent)
    arguments = parser.parse_args(argv)
    root = arguments.root.resolve()
    paths = tracked_files(root)
    problems = check(root, paths) + unmatched_occurrences(root, paths)
    for problem in problems:
        print(problem, file=sys.stderr)
    if problems:
        print(f"check_pins: {len(problems)} mismatch(es) against {PINS_RELATIVE_PATH}", file=sys.stderr)
        return 1
    print(f"check_pins: every pin matches {PINS_RELATIVE_PATH}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
