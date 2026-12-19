#!/usr/bin/env python3
"""Self-tests for check_portable_core, run_swift_tests, report_build_size and generate_windows_audio_fixtures."""

from __future__ import annotations

import io
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

SCRIPTS_DIR = pathlib.Path(__file__).resolve().parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import check_portable_core
import generate_windows_audio_fixtures
import report_build_size
import run_swift_tests


def _symlink(link: pathlib.Path, target: pathlib.Path, *, directory: bool = False) -> None:
    try:
        link.symlink_to(target, target_is_directory=directory)
    except OSError as error:
        raise unittest.SkipTest(f"cannot create symlinks here: {error}")


class RunSwiftTestsTests(unittest.TestCase):
    def test_posix_killpg_race_after_exit_is_not_a_cleanup_failure(self) -> None:
        if os.name != "posix":
            self.skipTest("POSIX-only")

        class FakeProcess:
            pid = 999999
            returncode = 0

            def __init__(self) -> None:
                self.poll_calls = 0

            def wait(self) -> int:
                return 0

            def poll(self):
                # The first poll() sees the child still running; it exits before killpg().
                self.poll_calls += 1
                return None if self.poll_calls == 1 else 0

        with tempfile.TemporaryDirectory() as tmp:
            with (
                mock.patch.object(run_swift_tests.subprocess, "Popen", return_value=FakeProcess()),
                mock.patch.object(run_swift_tests.os, "killpg", side_effect=ProcessLookupError("No such process")),
                mock.patch.object(run_swift_tests, "report", return_value=0),
            ):
                status = run_swift_tests._run_test_process(
                    ["swift", "test"], pathlib.Path(tmp) / "events.jsonl", enforce_budget=False
                )
        self.assertEqual(status, 0)

    def test_posix_killpg_failure_with_running_process_is_a_cleanup_failure(self) -> None:
        if os.name != "posix":
            self.skipTest("POSIX-only")

        process = mock.Mock(pid=999999, returncode=None)
        process.poll.return_value = None
        with mock.patch.object(run_swift_tests.os, "killpg", side_effect=ProcessLookupError("No such process")):
            with self.assertRaises(ProcessLookupError):
                run_swift_tests._terminate_and_reap(process, "posix")


class ReportBuildSizeTests(unittest.TestCase):
    def _run(self, argument: str) -> tuple[int, str, str]:
        stdout, stderr = io.StringIO(), io.StringIO()
        with mock.patch.object(sys, "stdout", stdout), mock.patch.object(sys, "stderr", stderr):
            status = report_build_size.main([argument])
        return status, stdout.getvalue(), stderr.getvalue()

    def test_root_symlink_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            real = root / "real"
            real.mkdir()
            (real / "payload.bin").write_bytes(b"0123456789")
            link = root / "link"
            _symlink(link, real, directory=True)
            status, stdout, stderr = self._run(str(link))
        self.assertEqual(status, 1)
        self.assertEqual(stdout, "")
        self.assertIn("symlink", stderr)

    def test_real_directory_is_measured_without_following_inner_links(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            tree = root / "tree"
            tree.mkdir()
            (tree / "a.bin").write_bytes(b"01234")
            outside = root / "outside.bin"
            outside.write_bytes(b"x" * 100)
            _symlink(tree / "link.bin", outside)
            status, stdout, _ = self._run(str(tree))
        self.assertEqual((status, stdout), (0, "5\n"))


class GenerateWindowsAudioFixturesTests(unittest.TestCase):
    def test_dangling_symlink_output_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            target = root / "outside-target.flac"
            dangling = root / "dangling.flac"
            _symlink(dangling, target)

            def fake_run(cmd, **kwargs):
                pathlib.Path(cmd[-1]).write_bytes(b"fLaC" + b"\x00" * 64)
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            with (
                mock.patch.object(generate_windows_audio_fixtures, "_find_ffmpeg", return_value="/usr/bin/ffmpeg"),
                mock.patch.object(generate_windows_audio_fixtures.subprocess, "run", side_effect=fake_run),
            ):
                with self.assertRaises(generate_windows_audio_fixtures.FixtureGenerationError):
                    generate_windows_audio_fixtures.generate("flac", dangling)
            self.assertFalse(target.exists())


class CheckPortableCoreTests(unittest.TestCase):
    def _write(self, directory: pathlib.Path, source: str) -> pathlib.Path:
        directory.mkdir(parents=True, exist_ok=True)
        path = directory / "Sample.swift"
        path.write_text(source, encoding="utf-8")
        return path

    def test_atomic_write_after_url_literal_is_detected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            sources = pathlib.Path(tmp) / "Sources"
            self._write(
                sources / "MacAmbientJevCore",
                'let doc = "https://example.com"; try data.write(to: url, options: .atomic)\n',
            )
            violations = check_portable_core.scan_atomic_writes(sources)
        self.assertEqual([number for _, number in violations], [1])

    def test_atomic_inside_comments_and_strings_is_ignored(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            sources = pathlib.Path(tmp) / "Sources"
            self._write(
                sources / "MacAmbientJevCore",
                "// options: .atomic\n"
                "/* options: .atomic\n   atomically: true */\n"
                'let s = "options: .atomic"\n'
                'let t = """\n.atomic\n"""\n',
            )
            self.assertEqual(check_portable_core.scan_atomic_writes(sources), [])

    def test_block_comment_cannot_fake_platform_guard(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            core = pathlib.Path(tmp) / "MacAmbientJevCore"
            self._write(core, "/*\n#if os(macOS)\n*/\nimport Darwin\n")
            violations = check_portable_core.scan(core)
        self.assertEqual([module for _, module in violations], ["Darwin"])

    def test_commented_out_import_and_endif_are_ignored(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            core = pathlib.Path(tmp) / "MacAmbientJevCore"
            self._write(
                core,
                "#if os(macOS)\n/*\n#endif\nimport AppKit\n*/\nimport Darwin\n#endif\n",
            )
            self.assertEqual(check_portable_core.scan(core), [])

    def test_guarded_import_after_url_literal_is_accepted(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            core = pathlib.Path(tmp) / "MacAmbientJevCore"
            self._write(core, '#if os(Linux)\nlet u = "https://example.com"\nimport Glibc\n#endif\n')
            self.assertEqual(check_portable_core.scan(core), [])

    def test_string_interpolation_and_raw_strings(self) -> None:
        lines = check_portable_core.swift_code_lines(
            'let a = "x \\(f("//", .atomic)) y"; foo(.atomic)\n'
            'let b = #"quote " and \\#(g(.atomic)) "#; bar(.atomic)\n'
        )
        self.assertEqual(len(lines), 2)
        self.assertEqual([line.count(".atomic") for line in lines], [2, 2])

    def test_line_numbers_are_preserved(self) -> None:
        source = 'a\n/* x\n y */ b\n"""\nm\n"""\nc // d\n'
        self.assertEqual(len(check_portable_core.swift_code_lines(source)), source.count("\n"))


if __name__ == "__main__":
    unittest.main()
