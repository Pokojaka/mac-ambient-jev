from __future__ import annotations

import json
import tempfile
import unittest
from pathlib import Path

import check_pins

ORT = "1.31.0"
COMMIT = "a" * 40
REVISION = "b" * 64
TOKENIZER = "c" * 64
MANIFEST = check_pins.CLAUSE_TAGGER_MODEL
GENERIC_RULES = tuple(rule for rule in check_pins.RULES if rule.files is None)
MANIFEST_RULES = tuple(rule for rule in check_pins.RULES if rule.files == (MANIFEST,))


class CheckPinsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.write(check_pins.PINS_RELATIVE_PATH, json.dumps({
            "clause_tagger": {"model_revision": REVISION, "source_commit": COMMIT, "tokenizer_sha256": TOKENIZER},
            "onnxruntime": {"version": ORT},
            "silero_vad": {"commit": COMMIT},
        }))

    def write(self, name: str, text: str) -> None:
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def problems(self, *names: str, rules: tuple[check_pins.Rule, ...] = GENERIC_RULES) -> list[str]:
        return [str(problem) for problem in check_pins.check(self.root, list(names), rules)]

    def test_matching_values_pass(self) -> None:
        self.write("a.md", f"ONNX Runtime {ORT} と silero-vad@{COMMIT}\n")
        self.assertEqual(self.problems("a.md"), [])

    def test_onnxruntime_mismatch_reports_file_and_line(self) -> None:
        self.write("a.sh", f'ok="onnxruntime=={ORT}"\nSDK=".build/onnxruntime/1.30.0/osx"\n')
        self.assertEqual(
            self.problems("a.sh"),
            [f"a.sh:2: onnxruntime.version is 1.30.0, expected {ORT}"],
        )

    def test_onnxruntime_spellings_are_all_checked(self) -> None:
        for text in (
            "Microsoft.ML.OnnxRuntime 1.9.9", "onnxruntime@1.9.9", "microsoft.ml.onnxruntime.1.9.9.nupkg",
            'onnxRuntimeVersion = "1.9.9"', '"onnxruntime": "1.9.9"', "ORT 1.9.9 CPU",
        ):
            with self.subTest(text=text):
                self.write("a.txt", text + "\n")
                self.assertEqual(self.problems("a.txt"), [f"a.txt:1: onnxruntime.version is 1.9.9, expected {ORT}"])

    def test_silero_commit_mismatch(self) -> None:
        other = "d" * 40
        self.write("a.md", f"https://github.com/snakers4/silero-vad/tree/{other} と silero-vad@{other}+onnxruntime@{ORT}\n")
        self.assertEqual(
            self.problems("a.md"),
            [f"a.md:1: silero_vad.commit is {other}, expected {COMMIT}"],
        )

    def test_clause_tagger_revision_and_tokenizer_mismatch(self) -> None:
        other = "e" * 64
        self.write("a.json", f'{{"model_revision": "{other}", "tokenizer_sha256": "{other}"}}\n')
        self.write("b.md", f"state revision が `{other}`、tokenizer SHA-256 が `{other}`\n")
        self.assertEqual(self.problems("a.json", "b.md"), [
            f"a.json:1: clause_tagger.model_revision is {other}, expected {REVISION}",
            f"a.json:1: clause_tagger.tokenizer_sha256 is {other}, expected {TOKENIZER}",
            f"b.md:1: clause_tagger.model_revision is {other}, expected {REVISION}",
            f"b.md:1: clause_tagger.tokenizer_sha256 is {other}, expected {TOKENIZER}",
        ])

    def test_clause_tagger_source_commit_mismatch(self) -> None:
        other = "f" * 40
        self.write("a.md", f".build/clause-tagger/{other}/clause-tagger\n")
        self.assertEqual(self.problems("a.md"), [f"a.md:1: clause_tagger.source_commit is {other}, expected {COMMIT}"])

    def test_required_file_without_a_match_fails(self) -> None:
        self.write(MANIFEST, "{}\n")
        problems = self.problems(MANIFEST, rules=MANIFEST_RULES)
        self.assertTrue(any("found no match" in problem for problem in problems), problems)
        self.assertTrue(any("no member" in problem for problem in problems), problems)

    def test_required_file_missing_fails(self) -> None:
        self.assertTrue(any("required file is missing" in problem for problem in self.problems(rules=MANIFEST_RULES)))

    def test_tokenizer_member_sha_is_checked(self) -> None:
        other = "e" * 64
        self.write(MANIFEST, "\n".join([
            "{",
            f'  "source": {{"commit": "{COMMIT}"}},',
            f'  "model": {{"revision": "{REVISION}", "tokenizerSHA256": "{TOKENIZER}"}},',
            '  "members": [',
            '    {"role": "model", "sha256": "' + "0" * 64 + '"},',
            '    {',
            '      "role": "tokenizer",',
            '      "name": "tokenizer.json",',
            f'      "sha256": "{other}"',
            '    }',
            '  ]',
            "}",
        ]) + "\n")
        self.assertEqual(
            [problem for problem in self.problems(MANIFEST, rules=MANIFEST_RULES) if "member" in problem],
            [f"{MANIFEST}:9: tokenizer member sha256 is {other}, expected {TOKENIZER} (clause_tagger.tokenizer_sha256)"],
        )

    def test_records_and_ignored_lines_are_skipped(self) -> None:
        self.write("docs/records/old.md", "ONNX Runtime 1.0.0\n")
        self.write("a.py", 'old = "onnxruntime.1.0.0"  # check_pins: ignore\n')
        self.assertEqual(self.problems("docs/records/old.md", "a.py"), [])

    def test_missing_pin_fails(self) -> None:
        self.write(check_pins.PINS_RELATIVE_PATH, json.dumps({"onnxruntime": {"version": ORT}}))
        with self.assertRaises(KeyError):
            self.problems()


if __name__ == "__main__":
    unittest.main()
