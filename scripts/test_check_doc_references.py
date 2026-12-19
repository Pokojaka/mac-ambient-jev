from __future__ import annotations

import tempfile
import unittest
from pathlib import Path

import check_doc_references


class AnchorTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        (self.root / "docs").mkdir()

    def write(self, name: str, text: str) -> None:
        (self.root / name).write_text(text, encoding="utf-8")

    def problems(self) -> list[str]:
        return [str(problem) for problem in check_doc_references.check(self.root)]

    def test_heading_anchors_follow_github_rules(self) -> None:
        self.write("docs/a.md", "\n".join([
            "# 全量評価と ASR / CER",
            "### Envelope、ID、line framing",
            "## `Code` と [link](x.md) の見出し",
            "## 同じ見出し",
            "## 同じ見出し",
            "```",
            "# fenced",
            "```",
        ]))
        self.assertEqual(
            check_doc_references.heading_anchors(self.root / "docs/a.md"),
            {"全量評価と-asr--cer", "envelopeidline-framing", "code-と-link-の見出し", "同じ見出し", "同じ見出し-1"},
        )

    def test_valid_anchors_pass(self) -> None:
        self.write("docs/a.md", "# Top\n\n[self](#top) [other](b.md#全量評価と-asr--cer)\n")
        self.write("docs/b.md", "## 全量評価と ASR / CER\n")
        self.assertEqual(self.problems(), [])

    def test_missing_anchor_in_other_file_is_reported(self) -> None:
        self.write("docs/a.md", "[other](b.md#asr-実行と-cer)\n")
        self.write("docs/b.md", "## 全量評価と ASR / CER\n")
        self.assertEqual(self.problems(), ["docs/a.md:1: missing anchor: b.md#asr-実行と-cer"])

    def test_missing_anchor_in_same_file_is_reported(self) -> None:
        self.write("docs/a.md", "# Top\n\n[self](#nowhere)\n")
        self.assertEqual(self.problems(), ["docs/a.md:3: missing anchor: #nowhere"])

    def test_external_links_are_not_checked(self) -> None:
        self.write("docs/a.md", "[web](https://example.com/page#nowhere)\n")
        self.assertEqual(self.problems(), [])


if __name__ == "__main__":
    unittest.main()
