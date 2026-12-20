#!/usr/bin/env python3
"""Self-tests for repository scripts and embedded measurement tooling."""

from __future__ import annotations

import hashlib
import io
import json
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
import fetch_haas_asr_model
import fetch_onnxruntime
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

    def test_root_symlink_with_trailing_separator_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            real = root / "real"
            real.mkdir()
            link = root / "link"
            _symlink(link, real, directory=True)
            status, stdout, stderr = self._run(str(link) + os.sep)
        self.assertEqual((status, stdout), (1, ""))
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


class MeasureV1RunTests(unittest.TestCase):
    VALID_ASR = {"modelLoadSeconds": 0.1, "asrCallSeconds": 1.0,
                 "processedAudioSeconds": 2.0, "pacingWaitSeconds": 0.0,
                 "pacingWaitCount": 0, "initialPendingCount": 0,
                 "maximumPendingCount": 0, "oldestPendingAgeSeconds": 0.0}

    def _run_report(self, asr, events: str) -> str:
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            repository, folder, sessions = (root / "repo", root / "run", root / "sessions")
            (repository / "app/MacAmbientJev").mkdir(parents=True)
            (repository / "app/MacAmbientJev/Package.resolved").write_bytes(b"resolved")
            folder.mkdir()
            (folder / "source-snapshot.tar.gz").write_bytes(b"snapshot")
            (folder / "stderr.log").write_bytes(b"")
            session_id, run_id = "01234567-89ab-cdef-0123-456789abcdef", "run-1"
            session = sessions / "2025-01-02_03-04-05_テスト_01234567"
            session.mkdir(parents=True)
            manifest = {
                "session_id": session_id, "source_kind": "imported",
                "original_filename": "テスト.wav"}
            (session / "session.json").write_text(json.dumps(manifest), encoding="utf-8")
            (session / "events.jsonl").write_text(events, encoding="utf-8")
            metric = {"runID": run_id, "disposition": "completed", "asr": asr}
            (folder / "engine-metrics.json").write_text(json.dumps(metric), encoding="utf-8")
            for name in ("memory.jsonl", "thermal.jsonl"):
                sample = json.dumps({"run_id": run_id}) + "\n"
                (folder / name).write_text(sample, encoding="utf-8")
            shell = (SCRIPTS_DIR / "measure_v1_run.sh").read_text(encoding="utf-8")
            body = shell.partition("<<'PY'\n")[2].partition("\nPY\n")[0]
            self.assertTrue(body)
            arguments = [str(repository), str(folder), "recording", run_id, "", session_id,
                        str(sessions), str(root / "output.wav"), "2025-01-01T00:00:00Z",
                        "2025-01-01T00:00:00Z", "0", "4096"]
            outputs = {
                ("sysctl", "-n", "hw.model"): b"test-model",
                ("sysctl", "-n", "hw.memsize"): b"17179869184",
                ("git", "rev-parse", "HEAD"): b"deadbeef\n",
                ("git", "diff", "--binary"): b"", ("git", "status", "--porcelain"): b"",
            }
            stdout, stderr = io.StringIO(), io.StringIO()
            with (
                mock.patch.object(sys, "argv", ["measure_v1_run.sh", *arguments]),
                mock.patch.object(sys, "stdout", stdout),
                mock.patch.object(sys, "stderr", stderr),
                mock.patch.object(subprocess, "check_output",
                                  side_effect=lambda argv, **_: outputs[tuple(argv)]),
                mock.patch("platform.platform", return_value="test-os"),
                mock.patch("platform.machine", return_value="test-machine"),
                mock.patch.dict(
                    sys.modules,
                    {"regex": mock.Mock(findall=lambda _pattern, text: list(text))},
                ),
            ):
                with self.assertRaises(SystemExit) as failure:
                    exec(compile(body, "measure_v1_run.sh", "exec"), {})
            self.assertEqual(failure.exception.code, 1)
            self.assertFalse((folder / "run.json").exists())
            return stderr.getvalue()

    def test_corrupt_event_line_is_rejected(self) -> None:
        cases = (
            ("malformed", "not json\n"),
            ("NaN", '{"schema_version":4,"value":NaN}\n'),
        )
        for label, events in cases:
            with self.subTest(line=label):
                diagnostic = self._run_report(self.VALID_ASR, events)
                self.assertIn("events.jsonl is unreadable", diagnostic)

    def test_invalid_asr_metrics_are_rejected(self) -> None:
        cases = (
            ("True", True), ("NaN", float("nan")),
            ("Inf", float("inf")), ("-Inf", -float("inf")),
            ("null asr", None),
        )
        for label, value in cases:
            with self.subTest(value=label):
                asr = None if value is None else {**self.VALID_ASR, "asrCallSeconds": value}
                diagnostic = self._run_report(asr, '{"schema_version":4}\n')
                self.assertIn("engine-metrics.json asr", diagnostic)
                if asr is not None:
                    self.assertIn("asrCallSeconds", diagnostic)


class DownloadPublicationTests(unittest.TestCase):
    def test_haas_download_with_wrong_size_is_never_published(self) -> None:
        payload = b"matching digest, wrong size"
        metadata = {
            "repository": "test/model", "commit": "revision",
            "files": [{"name": "model.onnx", "byteCount": len(payload) + 1,
                       "sha256": hashlib.sha256(payload).hexdigest()}],
        }
        with tempfile.TemporaryDirectory() as temporary:
            destination = pathlib.Path(temporary) / "model"
            with (
                mock.patch.object(fetch_haas_asr_model, "MODEL_METADATA", metadata),
                mock.patch.object(
                    fetch_haas_asr_model.pinned_download.urllib.request,
                    "urlopen",
                    return_value=io.BytesIO(payload),
                ),
                mock.patch.object(os, "replace", wraps=os.replace) as replace,
            ):
                with self.assertRaisesRegex(ValueError, "サイズが一致しません"):
                    fetch_haas_asr_model.fetch(destination)
            replace.assert_not_called()
            self.assertFalse((destination / "model.onnx").exists())
            self.assertEqual(list(destination.glob(".model.onnx.*.download")), [])

    def test_onnxruntime_download_with_wrong_size_is_never_published(self) -> None:
        payload = b"matching digest, wrong size"
        with tempfile.TemporaryDirectory() as temporary:
            repository = pathlib.Path(temporary) / "repo"
            (repository / "scripts").mkdir(parents=True)
            script_path = str(repository / "scripts/fetch_onnxruntime.py")
            with (
                mock.patch.object(fetch_onnxruntime, "__file__", script_path),
                mock.patch.object(fetch_onnxruntime.platform, "system", return_value="Windows"),
                mock.patch.object(fetch_onnxruntime.platform, "machine", return_value="AMD64"),
                mock.patch.object(
                    fetch_onnxruntime, "PACKAGE_SHA256",
                    hashlib.sha256(payload).hexdigest(),
                ),
                mock.patch.object(fetch_onnxruntime, "PACKAGE_BYTES", len(payload) + 1),
                mock.patch.object(
                    fetch_onnxruntime.pinned_download.urllib.request,
                    "urlopen",
                    return_value=io.BytesIO(payload),
                ),
                mock.patch.object(fetch_onnxruntime, "_extract") as extract,
                mock.patch.object(os, "replace", wraps=os.replace) as replace,
            ):
                with self.assertRaisesRegex(ValueError, "サイズが一致しません"):
                    fetch_onnxruntime.fetch()
            cache = repository / ".build/onnxruntime" / fetch_onnxruntime.VERSION
            replace.assert_not_called()
            extract.assert_not_called()
            self.assertFalse((cache / "win-x64").exists())
            self.assertFalse((cache / fetch_onnxruntime.PACKAGE_NAME).exists())
            self.assertEqual(list(cache.glob(".extract-*")), [])
            self.assertEqual(list(cache.glob(f".{fetch_onnxruntime.PACKAGE_NAME}.*.download")), [])


if __name__ == "__main__":
    unittest.main()
