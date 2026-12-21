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
            self.problems(MANIFEST, rules=MANIFEST_RULES),
            [f"{MANIFEST}:9: clause_tagger.tokenizer_sha256 is {other}, expected {TOKENIZER}"],
        )

    def test_tokenizer_member_sha_is_checked_in_any_key_order(self) -> None:
        other = "e" * 64
        self.write(MANIFEST, "\n".join([
            "{",
            f'  "source": {{"commit": "{COMMIT}"}},',
            f'  "model": {{"revision": "{REVISION}", "tokenizerSHA256": "{TOKENIZER}"}},',
            '  "members": [',
            f'    {{"sha256": "{other}", "role": "tokenizer", "name": "tokenizer.json"}}',
            '  ],',
            '  "coremlMembers": [',
            f'    {{"role": "tokenizer", "name": "tokenizer.json", "sha256": "{TOKENIZER}"}},',
            f'    {{"name": "tokenizer.json", "sha256": "{other}", "role": "tokenizer"}}',
            '  ]',
            "}",
        ]) + "\n")
        self.assertEqual(self.problems(MANIFEST, rules=MANIFEST_RULES), [
            f"{MANIFEST}:5: clause_tagger.tokenizer_sha256 is {other}, expected {TOKENIZER}",
            f"{MANIFEST}:9: clause_tagger.tokenizer_sha256 is {other}, expected {TOKENIZER}",
        ])

    def test_silero_commit_rule_does_not_read_another_pins_commit_on_the_same_line(self) -> None:
        tagger = "d" * 40
        self.write("a.md", f"Silero VAD と utterance-tagger の commit `{tagger}` を使う\n")
        self.write("b.md", f"Silero VAD を使う。utterance-tagger の source commit `{tagger}` に固定\n")
        self.assertEqual(self.problems("a.md", "b.md"), [
            f"a.md:1: clause_tagger.source_commit is {tagger}, expected {COMMIT}",
            f"b.md:1: clause_tagger.source_commit is {tagger}, expected {COMMIT}",
        ])

    def test_value_with_a_v_prefix_or_in_uppercase_hex_is_reported_as_unmatched(self) -> None:
        self.write("a.md", f"release/v{ORT} に固定\nuppercase commit: {COMMIT.upper()}\nONNX Runtime V{ORT}\n")
        found = [str(problem) for problem in check_pins.unmatched_occurrences(self.root, ["a.md"])]
        self.assertEqual(found, [
            f"a.md:1: onnxruntime.version value {ORT} is not matched by any rule; add a rule to check_pins.py",
            f"a.md:2: clause_tagger.source_commit value {COMMIT} is not matched by any rule; add a rule to check_pins.py",
            f"a.md:2: silero_vad.commit value {COMMIT} is not matched by any rule; add a rule to check_pins.py",
            f"a.md:3: onnxruntime.version value {ORT} is not matched by any rule; add a rule to check_pins.py",
        ])

    def test_prose_phrasings_are_checked(self) -> None:
        stale_commit, stale_revision = "0" * 40, "1" * 64
        cases = {
            "Microsoft ONNX Runtime の固定版 1.9.9 を使います": "onnxruntime.version is 1.9.9",
            "公開 `ONNXEnvironment.runtimeVersion` は `1.9.9` です": "onnxruntime.version is 1.9.9",
            "[package](https://www.nuget.org/packages/Microsoft.ML.OnnxRuntime/1.9.9) から version `1.9.9` に固定": "onnxruntime.version is 1.9.9",
            f"https://github.com/snakers4/silero-vad/blob/{stale_commit}/LICENSE": f"silero_vad.commit is {stale_commit}",
            f"https://raw.githubusercontent.com/snakers4/silero-vad/{stale_commit}/a.onnx": f"silero_vad.commit is {stale_commit}",
            f"固定 ONNX model は upstream v6.2.3 release の commit `{stale_commit}` にある": f"silero_vad.commit is {stale_commit}",
            f"Silero VAD は固定版（commit `{stale_commit}`）": f"silero_vad.commit is {stale_commit}",
            f"[Pokojaka/modernbert-ja-30m-utterance-tagger](https://huggingface.co/x) の commit `{stale_commit}` から": f"clause_tagger.source_commit is {stale_commit}",
            f"utterance-tagger の source commit `{stale_commit}` に pin します": f"clause_tagger.source_commit is {stale_commit}",
            f"utterance-tagger, pinned to commit `{stale_commit}`": f"clause_tagger.source_commit is {stale_commit}",
            f"utterance-tagger の model revision は `{stale_revision}` です": f"clause_tagger.model_revision is {stale_revision}",
        }
        for text, expected in cases.items():
            with self.subTest(text=text):
                self.write("a.md", text + "\n")
                self.assertEqual(self.problems("a.md"), [f"a.md:1: {expected}, expected " + (
                    ORT if "onnxruntime" in expected else REVISION if "model_revision" in expected else COMMIT
                )])

    def test_wire_fixture_revision_is_checked(self) -> None:
        other = "e" * 64
        rules = tuple(rule for rule in check_pins.RULES if rule.files == (check_pins.WIRE_FIXTURE,))
        self.write(check_pins.WIRE_FIXTURE, f'{{"identity":{{"revision":"{other}"}}}}\n')
        self.assertEqual(
            self.problems(check_pins.WIRE_FIXTURE, rules=rules),
            [f"{check_pins.WIRE_FIXTURE}:1: clause_tagger.model_revision is {other}, expected {REVISION}"],
        )

    def test_value_outside_every_rule_is_reported(self) -> None:
        self.write("a.md", f"独自の書き方で {ORT} を指定\nok ONNX Runtime {ORT}\nignored {ORT} check_pins: ignore\n")
        self.write("b.md", f"版 1.31.01 と {ORT}.1 は別の値\n")
        found = [str(problem) for problem in check_pins.unmatched_occurrences(self.root, ["a.md", "b.md"])]
        self.assertEqual(found, [f"a.md:1: onnxruntime.version value {ORT} is not matched by any rule; add a rule to check_pins.py"])

    def test_every_pin_value_in_the_repository_is_matched_by_a_rule(self) -> None:
        repository = Path(__file__).resolve().parent.parent
        paths = check_pins.tracked_files(repository)
        self.assertEqual([str(problem) for problem in check_pins.unmatched_occurrences(repository, paths)], [])
        self.assertEqual([str(problem) for problem in check_pins.check(repository, paths)], [])

    def test_records_and_ignored_lines_are_skipped(self) -> None:
        self.write("docs/records/old.md", "ONNX Runtime 1.0.0\n")
        self.write("a.py", 'old = "onnxruntime.1.0.0"  # check_pins: ignore\n')
        self.assertEqual(self.problems("docs/records/old.md", "a.py"), [])

    def test_missing_pin_fails(self) -> None:
        self.write(check_pins.PINS_RELATIVE_PATH, json.dumps({"onnxruntime": {"version": ORT}}))
        with self.assertRaises(KeyError):
            self.problems()

    def assert_tokenizer_member_problem(self, problems: list[str], detail: str) -> None:
        self.assertEqual(len(problems), 1, problems)
        self.assertIn(MANIFEST, problems[0])
        self.assertIn("tokenizer member members[0]", problems[0])
        self.assertIn(detail, problems[0])

    def test_nested_tokenizer_sha_uses_the_outer_digest_span(self) -> None:
        nested = "e" * 64
        wrong = "f" * 64

        def manifest(outer: str) -> str:
            return "\n".join([
                "{",
                f'  "source": {{"commit": "{COMMIT}"}},',
                f'  "model": {{"revision": "{REVISION}", "tokenizerSHA256": "{TOKENIZER}"}},',
                '  "members": [',
                '    {',
                '      "role": "tokenizer",',
                f'      "nested": {{"role": "other", "sha256": "{nested}"}},',
                f'      "sha256": "{outer}"',
                '    }',
                '  ]',
                "}",
            ]) + "\n"

        self.write(MANIFEST, manifest(TOKENIZER))
        self.assertEqual(self.problems(MANIFEST, rules=MANIFEST_RULES), [])
        self.assertEqual(
            [str(problem) for problem in check_pins.unmatched_occurrences(self.root, [MANIFEST], MANIFEST_RULES)],
            [],
        )

        self.write(MANIFEST, manifest(wrong))
        self.assertEqual(
            self.problems(MANIFEST, rules=MANIFEST_RULES),
            [f"{MANIFEST}:8: clause_tagger.tokenizer_sha256 is {wrong}, expected {TOKENIZER}"],
        )

    def test_tokenizer_member_null_sha_is_reported(self) -> None:
        self.write(MANIFEST, "\n".join([
            "{",
            f'  "source": {{"commit": "{COMMIT}"}},',
            f'  "model": {{"revision": "{REVISION}", "tokenizerSHA256": "{TOKENIZER}"}},',
            '  "members": [{"role": "tokenizer", "sha256": null}]',
            "}",
        ]) + "\n")
        self.assert_tokenizer_member_problem(
            self.problems(MANIFEST, rules=MANIFEST_RULES), "sha256 must be a string"
        )

    def test_tokenizer_member_missing_sha_is_reported_despite_coreml_member(self) -> None:
        self.write(MANIFEST, "\n".join([
            "{",
            f'  "source": {{"commit": "{COMMIT}"}},',
            f'  "model": {{"revision": "{REVISION}", "tokenizerSHA256": "{TOKENIZER}"}},',
            '  "members": [{"role": "tokenizer", "name": "tokenizer.json"}],',
            '  "coremlMembers": [',
            f'    {{"role": "tokenizer", "name": "tokenizer.json", "sha256": "{TOKENIZER}"}}',
            '  ]',
            "}",
        ]) + "\n")
        self.assert_tokenizer_member_problem(
            self.problems(MANIFEST, rules=MANIFEST_RULES), "is missing sha256"
        )

    def test_v_prefix_after_underscore_is_reported_as_unmatched(self) -> None:
        self.write("a.md", f"onnxruntime_v{ORT}\n")
        self.assertEqual(
            [str(problem) for problem in check_pins.unmatched_occurrences(self.root, ["a.md"], GENERIC_RULES)],
            [f"a.md:1: onnxruntime.version value {ORT} is not matched by any rule; add a rule to check_pins.py"],
        )

    def test_v_prefix_after_non_ascii_is_reported_as_unmatched(self) -> None:
        self.write("a.md", f"版V{ORT}\n")
        self.assertEqual(
            [str(problem) for problem in check_pins.unmatched_occurrences(self.root, ["a.md"], GENERIC_RULES)],
            [f"a.md:1: onnxruntime.version value {ORT} is not matched by any rule; add a rule to check_pins.py"],
        )

    def test_silero_prose_does_not_cross_clause_tagger_barrier(self) -> None:
        other = "f" * 40
        self.write("a.md", f"Silero VAD と clause_tagger の commit `{other}` を使う\n")
        self.assertEqual(self.problems("a.md"), [])

    def test_silero_prose_does_not_cross_parenthesized_period_barrier(self) -> None:
        other = "f" * 40
        self.write("a.md", f"Silero VAD (pinned earlier.) Another repo commit `{other}`\n")
        self.assertEqual(self.problems("a.md"), [])

    def test_utterance_tagger_prose_does_not_claim_silero_commit(self) -> None:
        other = "f" * 40
        self.write("a.md", f"utterance-tagger を使う。Silero VAD の commit `{other}` に固定\n")
        self.assertEqual(
            self.problems("a.md"),
            [f"a.md:1: silero_vad.commit is {other}, expected {COMMIT}"],
        )


if __name__ == "__main__":
    unittest.main()
