#!/usr/bin/env python3
"""日本語の現行 docs の参照を検査する（stdlib のみ）。

使い方: python3 scripts/check_doc_references.py [repository-root]
対象: README.md / AGENTS.md / docs/**/*.md（docs/records は除外）。
inline code と Markdown link のパス、全行の scripts/、既知 CLI の長い
オプション、inline code の Swift 型名を検査する。Markdown link の `#anchor` は、対象の .md の見出し
（GitHub の規則: 小文字化し、英数字・日本語・`-`・`_` と空白以外を捨て、
空白を `-` にする。重複は `-1` から連番）に存在することを検査する。完全な
Markdown / shell / Swift parser ではなく、外部 URL・絶対パス・変数・placeholder は除外。
生成物は下の basename 集合だけ除外し、repo 相対パスには適用しない。
"""
from __future__ import annotations

import argparse
import ast
import os
import pathlib
import re
import sys
from dataclasses import dataclass
from urllib.parse import unquote


SWIFT_SOURCES = "app/MacAmbientJev/Sources"
# Package.swift の executable products と tools の argparse entry points。
CLI_SOURCES = {
    name: (f"{SWIFT_SOURCES}/{name}/main.swift",)
    for name in (
        "MacAmbientJevCaptureSystemAudio", "MacAmbientJevProcessRecording",
        "MacAmbientJevEvaluateSession",
        "MacAmbientJevEvaluateASR",
    )
}
CLI_SOURCES.update({
    "MacAmbientJevReadSessions": (f"{SWIFT_SOURCES}/MacAmbientJevReadSessions/ReadSessionsCommand.swift",),
    'MacAmbientJevTranscribeFile': (f'{SWIFT_SOURCES}/MacAmbientJevTranscribeFile/TranscribeFileCommand.swift',),
    "MacAmbientJevMeasureLiveLatency": (
        f"{SWIFT_SOURCES}/MacAmbientJevMeasureLiveLatency/MeasureLiveLatencyCommand.swift",
    ),
    "tools/linux-audio/run_suite.py": ("tools/linux-audio/run_suite.py",),
    "tools/linux-audio/synthesize_script.py": ("tools/linux-audio/synthesize_script.py",),
    "tools/linux-audio/promote_baseline.py": ("tools/linux-audio/promote_baseline.py",),
    "common.voicevox_cli": ("tools/linux-audio/common/voicevox_cli.py",),
    "scripts/verify_linux_audio.sh": ("tools/linux-audio/run_suite.py",),
    "scripts/measure_live_latency.sh": (
        f"{SWIFT_SOURCES}/MacAmbientJevMeasureLiveLatency/MeasureLiveLatencyCommand.swift",
    ),
})
CLI_SOURCES[CLI_SOURCES["common.voicevox_cli"][0]] = CLI_SOURCES["common.voicevox_cli"]

# SessionLayout / DurableAudioWriter / SessionExport / ProcessRecording、
# measure_v1_run.sh、run_suite の出力。
RUNTIME_BASENAMES = frozenset({
    "session.json", "events.jsonl", "processing_metadata.json", "checkpoint.json",
    "audio-chunks.jsonl", "audio-gaps.jsonl", "transcript.txt", "segments.json",
    "audio.wav", "audio.m4a", "audio.flac", "storage.json", "recording.flac", "run.json", "engine-metrics.json",
    "memory.jsonl", "thermal.jsonl", "reference.txt",
    "haas-asr.json", "haas-segments.json", "asr-evaluation.json", "record.json", "failure.json",
    "stdout.log", "stderr.log", "source-snapshot.tar.gz", "disk-usage.json",
})
# Apple SDK の型・property wrapper・framework。repo 型は追加しない。
APPLE_IDENTIFIERS = frozenset({
    "AppKit", "AppStorage", "AVFoundation", "CoreAudio", "CoreML", "Foundation",
    "IOKit", "ProcessInfo", "Security", "SwiftUI", "UserDefaults",
})
EXTENSIONS = frozenset({
    ".md", ".swift", ".py", ".sh", ".json", ".jsonl", ".yaml", ".yml",
    ".toml", ".txt", ".plist", ".entitlements", ".resolved", ".wav", ".m4a",
    ".flac", ".mp3", ".app", ".caf", ".f32le", ".log", ".gz",
})
IGNORED_DIRS = {".git", ".build", ".venv", "venv", ".claude", "__pycache__"}
INLINE = re.compile(r"(?<!`)(`+)(?!`)(.+?)\1(?!`)")
LINK = re.compile(r"\]\(\s*(<[^>]+>|[^\s)]+)|^\s*\[[^]]+\]:\s*(<[^>]+>|\S+)")
SCRIPT = re.compile(r"(?<![\w.-])(?:\./)?scripts/[\w.-]+")
FLAG = re.compile(r"(?<![\w-])--[a-z][a-z0-9-]*")
URL = re.compile(r"[a-zA-Z][\w+.-]*://[^\s`<>]+")
DECLARATION = re.compile(r"\b(?:struct|enum|class|actor|protocol|typealias|case)\s+([A-Za-z_]\w*)")
SWIFT_NOISE = re.compile(r'//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\])*"', re.DOTALL)
HEADING = re.compile(r"^ {0,3}#{1,6}[ \t]+(.*?)(?:[ \t]+#+)?[ \t]*$")
MARKDOWN_LINK = re.compile(r"\[([^\]]*)\]\([^)]*\)")


@dataclass(frozen=True, order=True)
class Problem:
    file: str
    line: int
    message: str

    def __str__(self) -> str:
        return f"{self.file}:{self.line}: {self.message}"


def repo_files(root: pathlib.Path) -> list[pathlib.Path]:
    files = []
    for folder, directories, names in os.walk(root):
        directories[:] = sorted(set(directories) - IGNORED_DIRS)
        files.extend(pathlib.Path(folder) / name for name in sorted(names))
    return files


def documents(root: pathlib.Path) -> list[pathlib.Path]:
    paths = [root / name for name in ("README.md", "AGENTS.md")]
    paths.extend(path for path in (root / "docs").rglob("*.md")
                 if path.relative_to(root / "docs").parts[0] != "records")
    return sorted(path for path in paths if path.is_file())


def heading_anchors(path: pathlib.Path) -> set[str]:
    """GitHub が `path` の見出しに付ける anchor の集合。"""
    anchors: set[str] = set()
    seen: dict[str, int] = {}
    fenced = False
    for line in path.read_text(encoding="utf-8").splitlines():
        if re.match(r"^\s*(`{3,}|~{3,})", line):
            fenced = not fenced
            continue
        match = None if fenced else HEADING.match(line)
        if not match:
            continue
        text = re.sub(r"<[^>]+>", "", MARKDOWN_LINK.sub(r"\1", match.group(1)))
        slug = re.sub(r"[^\w\- ]", "", text.lower()).replace(" ", "-")
        count = seen.get(slug, 0)
        seen[slug] = count + 1
        anchors.add(slug if count == 0 else f"{slug}-{count}")
    return anchors


def declared_flags(path: pathlib.Path) -> set[str]:
    source = path.read_text(encoding="utf-8")
    if path.suffix == ".sh":
        options = re.findall(r"(?:^\s*|\bin\s+|;;\s*)(--[\w|*-]+)\)", source, re.MULTILINE)
        options.extend(re.findall(r'==\s*"(--[\w-]+)"', source))
        return set(FLAG.findall(" ".join(options)))
    if path.suffix != ".py":
        return set(FLAG.findall(source))
    # argparse supplies --help unless explicitly disabled.
    flags = set()
    for node in ast.walk(ast.parse(source)):
        if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute):
            if node.func.attr == "ArgumentParser":
                if not any(keyword.arg == "add_help" and isinstance(keyword.value, ast.Constant)
                           and keyword.value.value is False for keyword in node.keywords):
                    flags.add("--help")
            if node.func.attr == "add_argument":
                flags.update(arg.value for arg in node.args
                             if isinstance(arg, ast.Constant)
                             and isinstance(arg.value, str) and arg.value.startswith("--"))
    return flags


def swift_identifiers(root: pathlib.Path, files: list[pathlib.Path]) -> set[str]:
    names = set(APPLE_IDENTIFIERS)
    for path in files:
        relative = path.relative_to(root).as_posix()
        if path.suffix == ".swift" and (
            relative.startswith(SWIFT_SOURCES + "/") or relative.startswith("tools/")
        ):
            source = SWIFT_NOISE.sub(" ", path.read_text(encoding="utf-8"))
            names.update(DECLARATION.findall(source))
    package = root / "app/MacAmbientJev/Package.swift"
    if package.is_file():
        # CLI product / module names are not Swift types.
        names.update(re.findall(r'\bname:\s*"([A-Za-z_]\w*)"', package.read_text(encoding="utf-8")))
    return names


def path_candidate(value: str) -> str | None:
    value = unquote(value.strip())
    if not value or value.startswith(("#", "/", "~")) or re.match(r"[\w+.-]+:", value):
        return None
    if any(character in value for character in "$<>*{}|"):
        return None
    value = value.split("#", 1)[0].split("?", 1)[0]
    if not value or re.search(r"\s", value):
        return None
    if "/" in value or pathlib.PurePosixPath(value).suffix.lower() in EXTENSIONS:
        return value
    return None


def command_lines(lines: list[str]):
    """Join only explicit shell continuations, retaining each flag's source line."""
    group = []
    for number, line in enumerate(lines, 1):
        group.append((number, URL.sub("", line)))
        if not line.rstrip().endswith("\\"):
            yield group
            group = []
    if group:
        yield group


def check(root: pathlib.Path) -> list[Problem]:
    root = root.resolve()
    files = repo_files(root)
    basenames = {path.name for path in files if path.exists()}
    identifiers = swift_identifiers(root, files)
    cli_sources = dict(CLI_SOURCES)
    # Every real script is a known command, even scripts without long options.
    for path in sorted((root / "scripts").glob("*")):
        if path.suffix in {".sh", ".py"}:
            name = path.relative_to(root).as_posix()
            cli_sources.setdefault(name, (name,))
    allowed_flags = {
        name: set().union(*(declared_flags(root / source) for source in sources
                           if (root / source).is_file()))
        for name, sources in cli_sources.items()
    }
    anchors_by_file: dict[pathlib.Path, set[str]] = {}

    def anchors_of(path: pathlib.Path) -> set[str]:
        if path not in anchors_by_file:
            anchors_by_file[path] = heading_anchors(path)
        return anchors_by_file[path]

    problems = set()
    for document in documents(root):
        filename = document.relative_to(root).as_posix()
        lines = document.read_text(encoding="utf-8").splitlines()

        def report(number: int, message: str) -> None:
            problems.add(Problem(filename, number, message))

        def check_path(value: str, number: int, *, link: bool = False) -> None:
            candidate = path_candidate(value.strip("<>") if link else value)
            if candidate is None:
                return
            basename = "/" not in candidate
            if not link and basename and candidate in RUNTIME_BASENAMES:
                return
            # Fetcher and build outputs in any .build directory never exist in a fresh checkout.
            if not link and ".build" in candidate.split("/"):
                return
            if (document.parent / candidate).exists() or (root / candidate).exists():
                return
            if not link and basename and candidate in basenames:
                return
            report(number, f"missing path: {candidate}")

        def check_anchor(value: str, number: int) -> None:
            value = unquote(value.strip().strip("<>"))
            if "#" not in value or re.match(r"[\w+.-]+:", value) or value.startswith(("/", "~")):
                return
            target, fragment = value.split("#", 1)
            if not fragment or any(character in target for character in "$<>*{}|"):
                return
            path = (document.parent / target.split("?", 1)[0]) if target else document
            if path.suffix.lower() == ".md" and path.is_file() and fragment not in anchors_of(path):
                report(number, f"missing anchor: {value}")

        fenced = False
        for number, line in enumerate(lines, 1):
            if re.match(r"^\s*(`{3,}|~{3,})", line):
                fenced = not fenced
                continue
            for match in SCRIPT.finditer(URL.sub("", line)):
                candidate = match.group().removeprefix("./")
                if not (root / candidate).is_file():
                    report(number, f"missing script: {candidate}")
            if fenced:
                continue
            for match in LINK.finditer(line):
                check_path(match.group(1) or match.group(2), number, link=True)
                check_anchor(match.group(1) or match.group(2), number)
            for match in INLINE.finditer(line):
                code = match.group(2).strip()
                if not code.startswith(("/", "~", "$")):
                    for token in code.split():
                        check_path(token.strip("\"'(),;"), number)
                # A type, qualified member, or signature; not a shell command.
                if path_candidate(code) is None and re.fullmatch(
                    r"[A-Z]\w*(?:\.[\w.]+|\([^\n]*\))?", code
                ):
                    name = re.split(r"[.(]", code, maxsplit=1)[0]
                    if len(name) >= 3 and any(letter.islower() for letter in name):
                        if name not in identifiers:
                            report(number, f"unknown Swift identifier: {name}")

        for group in command_lines(lines):
            text = " ".join(line for _, line in group)
            commands = []
            for name in cli_sources:
                # Allow basename Python invocation and ./script invocation.
                aliases = {name}
                if "/" in name:
                    aliases.add(pathlib.PurePosixPath(name).name)
                for alias in sorted(aliases):
                    match = re.search(r"(?<![\w./-])(?:\./)?" + re.escape(alias)
                                      + r"(?![\w./-])", text)
                    if match:
                        commands.append((match.start(), match.end(), name))
                        break
            commands.sort()
            for index, (_, end, name) in enumerate(commands):
                stop = commands[index + 1][0] if index + 1 < len(commands) else len(text)
                section = text[end:stop]
                # Another shell command must not donate its options to this CLI.
                section = re.split(r"&&|\|\||[;|]", section, maxsplit=1)[0]
                for match in FLAG.finditer(section):
                    flag = match.group()
                    if flag not in allowed_flags[name]:
                        offset = end + match.start()
                        for number, line in group:
                            if offset <= len(line):
                                report(number, f"unknown flag for {name}: {flag}")
                                break
                            offset -= len(line) + 1
    return sorted(problems)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", nargs="?", type=pathlib.Path,
                        default=pathlib.Path(__file__).resolve().parents[1])
    args = parser.parse_args()
    if not args.root.is_dir():
        parser.error(f"repository root not found: {args.root}")
    problems = check(args.root)
    for problem in problems:
        print(problem, file=sys.stderr)
    if problems:
        return 1
    print("Documentation reference check passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
