"""Run the fix check against real before/after trees, including a merged base."""

import os
import runpy
import subprocess
import tempfile
import unittest
from pathlib import Path

check = runpy.run_path(str(Path(__file__).parents[1] / "verify-fix-guard.py"))["check"]
APP = "ios/Apps/ReaderPodApp/Reader.swift"
TEST = "ios/Tests/ReaderTests.swift"
NOTE = f"Existing guard — {TEST}#testLastLine"


class FixGuardTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.git("init", "-q", "-b", "main")
        self.write(APP, "let width = 12\n")
        self.write(TEST, "func testLastLine() { XCTAssertTrue(lastLineFits) }\n")
        self.commit()

    def git(self, *args):
        env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        return subprocess.check_output(
            ["git", "-c", "user.name=Test", "-c", "user.email=test@example.org", *args],
            cwd=self.root,
            env=env,
            text=True,
        ).strip()

    def write(self, path, content):
        dest = self.root / path
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_text(content)

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-qm", "fixture")

    def problem(self, title="fix(ios): last line", body="", base="HEAD^"):
        return check(self.root, base, "HEAD", title, body)

    def test_new_service_source_reads_prompt_review_without_rejecting_structural_checks(self):
        api = "backend/apps/discovery/tests/test_feed.py"
        worker = "infra/workers/__tests__/feed.test.mjs"
        self.write(
            api,
            'EDGE = Path(__file__).parents[4] / "infra" / "workers" / "discover.ts"\n'
            'def test_parity():\n    assert "floor" in EDGE.read_text(encoding="utf-8")\n',
        )
        self.write(
            worker, 'const text = readFileSync(\n  new URL("../discover.ts", import.meta.url), "utf8");'
        )
        self.write(APP, "different")
        self.commit()
        for title in ("fix: scoring", "test: ranking", "feat: improve Discover"):
            seen = []
            self.assertIsNone(check(self.root, "HEAD^", "HEAD", title, "", on_source_read=seen.append))
            self.assertCountEqual(seen, [api, worker])

        # Edits elsewhere, including reads of fixtures in the same test, do not repeat the warning.
        self.write(api, (self.root / api).read_text() + 'data = Path("discover.json").read_text()\n')
        self.write(worker, (self.root / worker).read_text() + '\nconst fixture = readFileSync("data.json");')
        self.commit()
        seen = []
        self.assertIsNone(check(self.root, "HEAD^", "HEAD", "test: edits", "", on_source_read=seen.append))
        self.assertEqual(seen, [])

    def test_source_read_review_uses_committed_tests_and_ignores_data_and_comments(self):
        api = "backend/tests/test_author.py"
        worker = "infra/workers/__tests__/author.test.mjs"
        self.write(api, '# Path("fake.ts").read_text()\nfixture = Path("credits.json").read_text()\n')
        self.write(worker, '// readFileSync("fake.ts")\nconst x = readFileSync("works.html");')
        self.write("backend/apps/author.py", 'text = Path("product.ts").read_text()\n')
        self.commit()
        self.write(api, 'src = (root / "authors.py").read_text()\n')
        self.write(worker, 'const src = fs.readFileSync(path.join(ROOT, "apps/author.py"), "utf8");')
        seen = []
        check(self.root, "HEAD^", "HEAD", "fix: bylines", "", on_source_read=seen.append)
        self.assertEqual(seen, [])
        self.commit()
        check(self.root, "HEAD^", "HEAD", "test: bylines", "", on_source_read=seen.append)
        self.assertCountEqual(seen, [api, worker])
        (self.root / worker).unlink()
        self.write(
            api, 'src = (root / "authors.py").read_text()\nanother = (root / "authors.py").read_text()\n'
        )
        self.commit()
        seen.clear()
        check(self.root, "HEAD^", "HEAD", "test: reuse", "", on_source_read=seen.append)
        self.assertEqual(seen, [api])

    def test_only_source_reads_in_regular_files_trigger_the_review_hint(self):
        api = "backend/tests/test_paths.py"
        self.write(api, 'open("rendered.py", mode="w")\nopen("other.py", "wb")\n')
        self.write("backend/scripts/fixture.py", 'Path("code.ts").read_text()')
        (self.root / "backend/tests/test_link.py").symlink_to("../scripts/fixture.py")
        self.commit()
        seen = []
        check(self.root, "HEAD^", "HEAD", "test: files", "", on_source_read=seen.append)
        self.assertEqual(seen, [])
        self.write(api, 'with open("rendered.py", "rb") as stream:\n    data = stream.read()\n')
        self.commit()
        check(self.root, "HEAD^", "HEAD", "test: files", "", on_source_read=seen.append)
        self.assertEqual(seen, [api])

    def test_fix_on_each_surface_needs_a_check_but_other_changes_keep_their_existing_rules(self):
        for change in (
            APP,
            "ios/Packages/Core/Sources/Core/Layout.swift",
            "ios/Apps/Share/preprocess.js",
            "backend/apps/articles/service.py",
            "infra/workers/feeds.ts",
        ):
            with self.subTest(change=change):
                self.write(change, "updated")
                self.commit()
                for title in ("fix: issue", "Fix(reader)!: layout", "bugfix: feed", "修复换行", "修正格式"):
                    self.assertTrue(self.problem(title))
                for title in ("fixtures: sample", "test: coverage", "feat: feature"):
                    self.assertFalse(self.problem(title))

    def test_deleting_production_code_is_still_a_fix_but_docs_and_test_maintenance_are_exempt(self):
        self.write("docs/testing/sample.md", "notes")
        self.write("backend/apps/media/migrations/0001_init.py", "migration")
        self.write("infra/workers/__tests__/old.test.mjs", "test('article', () => {});")
        self.commit()
        self.assertFalse(self.problem())
        (self.root / APP).unlink()
        self.commit()
        self.assertTrue(self.problem())

    def test_tests_fixtures_and_permanent_rules_are_all_accepted(self):
        for path, addition in (
            (TEST, "    XCTAssertEqual(value, expected)"),
            ("ios/Packages/Core/Tests/CoreTests/Test.swift", "    #expect(keepsLastLine)"),
            ("ios/UITests/ReadingTests.swift", "    checkReader()"),
            ("backend/apps/library/tests.py", "    assert saved == original"),
            ("backend/tests/test_reader.py", "    assert article"),
            ("infra/workers/__tests__/reader.test.mjs", "assert.equal(last, line);"),
            ("infra/workers/__tests__/fixtures/news.html", "<p>End</p>"),
            ("evals/markdown-v1-conformance.json", '[{"paragraphs": 12}]'),
            ("scripts/ios-architecture-guard.sh", "check_layout_rule"),
        ):
            with self.subTest(path=path):
                self.write(APP, path)
                self.write(path, addition)
                self.commit()
                self.assertFalse(self.problem())

    def test_removal_comment_docs_and_uncommitted_edits_cannot_supply_missing_evidence(self):
        for index, content in enumerate(("", "// no test\n", "   \n", "/* removed */\n")):
            self.write(APP, str(index))
            self.write(TEST, content)
            self.write("ios/Tests/notes.md", NOTE)
            self.write("docs/Tests/ReaderTests.swift", "func testLastLine() {}")
            self.write("scripts/publish.py", "do_work()")
            self.commit()
            self.write(TEST, "func testLastLine() {}")
            self.assertTrue(self.problem())
            self.assertTrue(self.problem(body=NOTE))
        (self.root / TEST).unlink()
        self.write(APP, "deleted test")
        self.commit()
        self.assertTrue(self.problem(body=NOTE))

    def test_reusing_an_existing_check_requires_real_source_and_searchable_evidence(self):
        self.write(APP, "testLastLine")
        self.write("docs/review.md", "testLastLine")
        self.commit()
        for body in (NOTE, f"- {NOTE}", NOTE.replace("—", ":")):
            self.assertFalse(self.problem(body=body))
        for body in (
            "",
            "Lightweight Track",
            "<!--\n" + NOTE + "\n-->",
            NOTE.replace(TEST, APP),
            NOTE.replace(TEST, "docs/review.md"),
            NOTE.replace("testLastLine", "gone"),
            NOTE.replace(TEST, "../" + TEST),
            NOTE.replace("testLastLine", "testLast"),
            NOTE.replace(TEST, "docs/Tests/ReaderTests.swift"),
        ):
            self.assertTrue(self.problem(body=body), body)

    def test_neighboring_pr_cannot_supply_the_missing_check(self):
        self.git("checkout", "-qb", "fix")
        self.write(APP, "broken")
        self.commit()
        self.git("checkout", "-q", "main")
        self.write(TEST, "func testAnotherChange() { XCTAssertTrue(works) }")
        self.commit()
        self.git("merge", "--no-ff", "-qm", "trial", "fix")
        self.assertTrue(self.problem(base="HEAD^1"))
        self.assertFalse(
            self.problem(base="HEAD^1", body=NOTE.replace("testLastLine", "testAnotherChange"))
        )

    def test_reference_resolves_a_named_check_in_each_project_language(self):
        cases = (
            ("backend/tests/test_author.py", "test_guests", "async def test_guests(client): pass"),
            (
                "infra/workers/__tests__/reader.test.mjs",
                "A + B (all)",
                'it(\n    "A + B (all)", async () => {}\n);',
            ),
            (
                "ios/Packages/Core/Tests/CoreTests/Text.swift",
                "keep text",
                '@Test("keep text")\nfunc preservesText() {}',
            ),
            ("scripts/ios-architecture-guard.sh", "check_layout", "check_layout() { run_rules; }"),
        )
        for path, _, source in cases:
            self.write(path, source)
        self.write(TEST, "// func testLastLine() {}\nfunc testNew() { testLastLine() }")
        self.commit()
        self.write(APP, "fix")
        self.commit()
        for path, name, _ in cases:
            with self.subTest(path=path):
                note = f"Existing guard — {path}#{name}"
                self.assertFalse(self.problem(body=note))
                self.assertTrue(self.problem(body=note + "Renamed"))
        self.assertTrue(self.problem(body=NOTE))
        self.assertTrue(self.problem(body=NOTE.replace("testLastLine", "func")))

    def test_test_link_and_blank_snapshot_cannot_replace_a_check(self):
        self.write(APP, "fix")
        self.write("ios/Tests/__Snapshots__/empty.png", "")
        (self.root / "ios/Tests/NotATest.swift").symlink_to("ReaderTests.swift")
        self.commit()
        self.assertTrue(self.problem(body=NOTE.replace("ReaderTests.swift", "NotATest.swift")))


if __name__ == "__main__":
    unittest.main()
