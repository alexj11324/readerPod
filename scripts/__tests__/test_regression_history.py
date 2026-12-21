"""Exercise missing, duplicate and superseded links without a live checkout."""

import runpy
import tempfile
import unittest
from pathlib import Path

history = runpy.run_path(str(Path(__file__).resolve().parents[1] / "verify-regression-history.py"))
SHA = "abcd123" + "0" * 33
COMMIT = f"[`abcd123`](https://github.com/alexj11324/readerPod/commit/{SHA})"
CHECK = "[`keep the last line`](../../ios/Tests/ReaderTests.swift)"


class RegressionHistoryTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        docs = self.root / "docs/testing"
        docs.mkdir(parents=True)
        self.files = [docs / name for name in history["TABLES"]]
        self.test_file = self.root / "ios/Tests/ReaderTests.swift"
        self.test_file.parent.mkdir(parents=True)
        self.test_file.write_text("keep the last line")
        self.files[0].write_text(
            f"| P | 1 | Count |\n| P | `abcd123` | Check | {CHECK} |\n"
            "| [First](author-history.md) | 3 | 0 | 0 | 0 | 3 |\n"
            "| [Second](discovery-history.md) | 2 | 0 | 0 | 0 | 2 |\n"
            "| [Third](app-history.md) | 1 | 0 | 0 | 0 | 1 |\n"
            "| **Total** | **6** | **0** | **0** | **0** | **6** |\n"
        )
        for i, group in enumerate(["1–3", "4, 6", "5"], 1):
            self.files[i].write_text(f"| P | {COMMIT} {group} | Check | {CHECK} |\n")

    def audit(self):
        return history["audit"](self.root, {"abcd123": (SHA, 6)})

    def test_ranges_and_numbered_groups_cover_the_source_once(self):
        self.assertEqual(self.audit(), ([], []))
        for prefix in ["Fix: ", "  * fix(reader): ", "- 修复", "修正", "修補"]:
            self.assertTrue(history["FIX"].match(prefix + "text"))
        self.assertFalse(history["FIX"].match("Fixtures and tests"))

    def test_missing_or_repeated_commits_and_notes(self):
        for path in self.files:
            text = path.read_text()
            for changed in ["", text * 2]:
                path.write_text(changed)
                self.assertTrue(self.audit()[0], path)
            path.write_text(text)

    def test_wrong_target_overlapping_or_invalid_range(self):
        path = self.files[1]
        for field in ["0–3", "1–7", "3–1", "1, 1–3", "1, 3", "1–3, z"]:
            path.write_text(f"| P | {COMMIT} {field} | Check | {CHECK} |")
            self.assertTrue(self.audit()[0], field)
        path.write_text(f"| P | {COMMIT.replace(SHA, '1' * 40)} 1–3 | Check | {CHECK} |")
        self.assertTrue(self.audit()[0])

    def test_reclassification_requires_honest_counts_and_numbered_notes_always_need_checks(self):
        index, authors = self.files[:2]
        summary = index.read_text()
        row = authors.read_text()
        authors.write_text(row.replace("| P |", "| G |"))
        self.assertTrue(self.audit()[0])
        summary = summary.replace("| 3 | 0 | 0 | 0 | 3 |", "| 0 | 0 | 3 | 0 | 3 |")
        index.write_text(summary)
        self.assertTrue(self.audit()[0])
        summary = summary.replace("**6** | **0** | **0**", "**3** | **0** | **3**")
        index.write_text(summary)
        self.assertEqual(self.audit(), ([], []))
        index.write_text(summary.replace(" P | 1 ", " P | 5 "))
        self.assertTrue(self.audit()[0])
        index.write_text(summary)
        authors.write_text(row.replace("| P |", "| D |").replace(CHECK, ""))
        self.assertTrue(self.audit()[0])

    def test_missing_or_duplicated_summary_cannot_hide_a_bad_total(self):
        index = self.files[0]
        original = index.read_text()
        for line in original.splitlines(keepends=True):
            if "abcd123" in line:
                continue
            for changed in ["", line * 2]:
                with self.subTest(line=line, changed=changed):
                    index.write_text(original.replace(line, changed))
                    self.assertTrue(self.audit()[0])

    def test_later_review_entries_match_their_pr_and_include_evidence(self):
        index = self.files[0]
        summary = index.read_text()
        entry = f"| [#99](https://github.com/alexj11324/readerPod/pull/99) | A later check | {CHECK} |\n"
        audit = history["audit"]
        commits = {"abcd123": (SHA, 6)}
        self.assertTrue(audit(self.root, commits, {"99"})[0])
        index.write_text(summary + entry)
        self.assertEqual(audit(self.root, commits, {"99"}), ([], []))
        self.assertTrue(audit(self.root, commits, {"99", "100"})[0])
        for broken in [entry.replace(CHECK, ""), entry.replace("#99", "#100"), entry * 2]:
            index.write_text(summary + broken)
            self.assertTrue(self.audit()[0])

    def test_deleted_files_or_evidence_fail_but_changed_wording_only_warns(self):
        self.test_file.write_text("all lines fit")
        errors, warnings = self.audit()
        self.assertFalse(errors)
        self.assertTrue(warnings)
        self.test_file.write_text("  \n")
        self.assertTrue(self.audit()[0])
        self.test_file.unlink()
        self.assertTrue(self.audit()[0])
        self.test_file.write_text("keep the last line")
        for path in self.files:
            text = path.read_text()
            path.write_text(text.replace(CHECK, ""))
            self.assertTrue(self.audit()[0])
            path.write_text(text)

    def test_only_code_in_a_check_location_counts_as_test_evidence(self):
        path = self.files[1]
        original = path.read_text()
        for relative, valid in (
            ("docs/testing/example.md", False),
            ("ios/Tests/README.md", False),
            ("ios/Apps/Reader.swift", False),
            ("backend/app/tests/test_article.py", True),
            ("infra/workers/__tests__/article.test.mjs", True),
            ("ios/UITests/ReadingTests.swift", True),
            ("scripts/verify-article.sh", True),
            (".github/workflows/test.yml", True),
        ):
            with self.subTest(target=relative):
                target = self.root / relative
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text("keep the last line")
                path.write_text(original.replace("ios/Tests/ReaderTests.swift", relative))
                errors, warnings = self.audit()
                self.assertEqual(not errors, valid, errors)
                self.assertFalse(warnings)


if __name__ == "__main__":
    unittest.main()
