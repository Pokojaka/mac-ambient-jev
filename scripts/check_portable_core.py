#!/usr/bin/env python3
from __future__ import annotations

import argparse
import pathlib
import re
import sys

FORBIDDEN_IMPORTS = {
    "AVFoundation",
    "AppKit",
    "CoreAudio",
    "CoreML",
    "Security",
    "SwiftUI",
    "AudioToolbox",
    "CryptoKit",
    "IOKit",
    "CoreMedia",
    "Combine",
    "ScreenCaptureKit",
    "FluidAudio",
    "MacAmbientJevRuntime",
    "MacAmbientJevAppleSupport",
    "MacAmbientJevCapture",
    "MacAmbientJevEngine",
}

IMPORT_RE = re.compile(
    r"^\s*(?:@\w+\s+)*(?:(?:public|internal|private|package)\s+)?import\s+"
    r"(?:(?:struct|class|enum|protocol|func|var|let|typealias)\s+)?([A-Za-z_][A-Za-z0-9_]*)\b"
)
PLATFORM_GUARDS = {
    "Darwin": {"canImport(Darwin)", "os(macOS)", "os(iOS)", "os(tvOS)", "os(watchOS)", "os(visionOS)"},
    "Glibc": {"canImport(Glibc)", "os(Linux)"},
    "WinSDK": {"canImport(WinSDK)", "os(Windows)"},
    "MacAmbientJevWindowsSupport": {"os(Windows)"},
}


def swift_code_lines(source: str) -> list[str]:
    """Returns the source lines with comments and string literal contents blanked out.

    Handles `//` comments, nested `/* */` comments, single-line, multi-line and
    raw (`#"..."#`) strings, and `\\(...)` interpolation. Line numbers are preserved.
    """
    out: list[str] = []
    # Stack of open interpolations: (hashes, multiline, paren depth).
    interpolations: list[list[int]] = []
    i = 0
    n = len(source)

    def blank(char: str) -> str:
        return char if char == "\n" else " "

    def skip_string(start: int, hashes: int, multiline: bool) -> int:
        """Blanks string content from `start` until the closing delimiter or an interpolation."""
        quote = '"""' if multiline else '"'
        closing = quote + "#" * hashes
        escape = "\\" + "#" * hashes
        j = start
        while j < n:
            if source.startswith(escape + "(", j):
                interpolations.append([hashes, int(multiline), 1])
                out.append(" " * (len(escape) + 1))
                return j + len(escape) + 1
            if source.startswith(escape, j) and j + len(escape) < n:
                out.append(" " * len(escape) + blank(source[j + len(escape)]))
                j += len(escape) + 1
                continue
            if source.startswith(closing, j):
                out.append(" " * len(closing))
                return j + len(closing)
            if source[j] == "\n" and not multiline:
                out.append("\n")
                return j + 1
            out.append(blank(source[j]))
            j += 1
        return j

    while i < n:
        c = source[i]
        if source.startswith("//", i):
            while i < n and source[i] != "\n":
                out.append(" ")
                i += 1
            continue
        if source.startswith("/*", i):
            depth = 0
            while i < n:
                if source.startswith("/*", i):
                    depth += 1
                    out.append("  ")
                    i += 2
                elif source.startswith("*/", i):
                    depth -= 1
                    out.append("  ")
                    i += 2
                    if depth == 0:
                        break
                else:
                    out.append(blank(source[i]))
                    i += 1
            continue
        hashes = 0
        while source.startswith("#", i + hashes):
            hashes += 1
        if source.startswith('"', i + hashes):
            multiline = source.startswith('"""', i + hashes)
            opening = hashes + (3 if multiline else 1)
            out.append(" " * opening)
            i = skip_string(i + opening, hashes, multiline)
            continue
        if interpolations:
            if c == "(":
                interpolations[-1][2] += 1
            elif c == ")":
                interpolations[-1][2] -= 1
                if interpolations[-1][2] == 0:
                    string_hashes, multiline, _ = interpolations.pop()
                    out.append(" ")
                    i = skip_string(i + 1, string_hashes, bool(multiline))
                    continue
        out.append(c)
        i += 1
    return "".join(out).splitlines()


def scan(root: pathlib.Path) -> list[tuple[pathlib.Path, str]]:
    violations: list[tuple[pathlib.Path, str]] = []
    for path in sorted(root.rglob("*.swift")):
        guards: list[str] = []
        for line in swift_code_lines(path.read_text(encoding="utf-8")):
            line = line.strip()
            if line.startswith("#if "):
                guards.append(line[4:].strip())
            elif line.startswith("#elseif "):
                if guards:
                    guards[-1] = line[8:].strip()
            elif line == "#else":
                if guards:
                    guards[-1] = ""
            elif line == "#endif":
                if guards:
                    guards.pop()
            match = IMPORT_RE.match(line)
            if match:
                module = match.group(1)
                if module in FORBIDDEN_IMPORTS or (
                    module in PLATFORM_GUARDS
                    and not any(guard in PLATFORM_GUARDS[module] for guard in guards)
                ):
                    violations.append((path, module))
    return violations


def scan_test_imports(root: pathlib.Path) -> list[tuple[pathlib.Path, str]]:
    violations: list[tuple[pathlib.Path, str]] = []
    for path in sorted(root.rglob("*.swift")):
        for line in swift_code_lines(path.read_text(encoding="utf-8")):
            match = IMPORT_RE.match(line.strip())
            if match and match.group(1) == "XCTest":
                violations.append((path, "XCTest"))
    return violations


FOUNDATION_ATOMIC_RE = re.compile(r"\.atomic\b|\batomically\s*:\s*true\b")
MAC_ONLY_SOURCES = {"MacAmbientJevCaptureSystemAudio"}


def scan_atomic_writes(sources_root: pathlib.Path) -> list[tuple[pathlib.Path, int]]:
    violations: list[tuple[pathlib.Path, int]] = []
    for path in sorted(sources_root.rglob("*.swift")):
        if path.relative_to(sources_root).parts[0] in MAC_ONLY_SOURCES:
            continue
        for number, line in enumerate(swift_code_lines(path.read_text(encoding="utf-8")), 1):
            if FOUNDATION_ATOMIC_RE.search(line):
                violations.append((path, number))
    return violations


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "roots",
        nargs="*",
        default=[
            "app/MacAmbientJev/Sources/MacAmbientJevCore",
            "app/MacAmbientJev/Sources/MacAmbientJevPipeline",
            "app/MacAmbientJev/Sources/MacAmbientJevEngineProtocol",
            "app/MacAmbientJev/Sources/MacAmbientJevEngineHost",
            "app/MacAmbientJev/Sources/MacAmbientJevONNX",
            "app/MacAmbientJev/Sources/MacAmbientJevPortableRuntime",
            "app/MacAmbientJev/Sources/MacAmbientJevReadSessions",
        ],
    )
    args = parser.parse_args()
    roots = [pathlib.Path(root) for root in args.roots]
    tests_root = pathlib.Path("app/MacAmbientJev/Tests")
    sources_root = pathlib.Path("app/MacAmbientJev/Sources")
    missing_roots = [root for root in [*roots, tests_root, sources_root] if not root.is_dir()]
    if missing_roots:
        for root in missing_roots:
            print(f"portable Core/Pipeline/EngineProtocol/EngineHost/ONNX/PortableRuntime directory not found: {root}", file=sys.stderr)
        return 2

    violations = [violation for root in roots for violation in scan(root)]
    test_violations = scan_test_imports(tests_root)
    atomic_violations = scan_atomic_writes(sources_root)
    if violations or test_violations or atomic_violations:
        for path, number in atomic_violations:
            print(
                f"{path}:{number}: Foundation atomic write is forbidden in Windows-reachable sources; "
                "use SessionFileAccess.writeAtomically (Foundation's .atomic temp file is inheritable on Windows "
                "and the final rename fails with Win32 error 32 when a child process starts)",
                file=sys.stderr,
            )
        for path, module in violations:
            print(f"{path}: forbidden or unguarded platform import: {module}", file=sys.stderr)
        for path, module in test_violations:
            print(
                f"{path}: import XCTest is forbidden; use swift-testing (import Testing) "
                "because XCTest's async setUp deadlocks on Linux",
                file=sys.stderr,
            )
        return 1

    print(f"Portable Core / Pipeline / EngineProtocol / EngineHost / ONNX / PortableRuntime import check passed ({', '.join(args.roots)})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
