"""Exercise the same Git comparisons that run before the macOS jobs."""

import os
import runpy
import subprocess
import tempfile
import unittest
from pathlib import Path

policy = runpy.run_path(str(Path(__file__).resolve().parents[1] / "reader-test-impact.py"))
inspect = policy["inspect_changes"]
evidence = policy["review_evidence"]

VIEW = "ios/Apps/ReaderPodApp/ReaderModels.swift"
TESTS = "ios/Tests/AppearanceTests.swift"
CORE = "ios/Packages/ReaderPodCore/Tests/ReaderPodCoreTests/TypesettingTests.swift"
TARGET = "AppearanceTests/testMixedScript"
SLIDER = "XCTAssertGreaterThan(settings.opticalChineseLineSpacing, CGFloat(settings.lineSpacing))"
BEHAVIOR = "XCTAssertGreaterThanOrEqual(metrics.targetLineHeight, intrinsic)"
VIEW_SOURCE = """struct ReaderAppearanceSettings {
    var opticalChineseLineSpacing: Double {
        lineSpacing + 2
    }
    static let zero = 0
}
"""
APP_TESTS = """final class AppearanceTests: XCTestCase {
    func testOtherFeature() {
        XCTAssertEqual(value, .zero)
    }
}
extension AppearanceTests {
    func testMixedScript() {
        %s
    }
}
"""


class ReaderImpactTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.git("init", "--quiet")
        self.write(VIEW, VIEW_SOURCE)
        self.write(TESTS, APP_TESTS % SLIDER)
        self.write(
            CORE,
            """struct TypesettingTests {
    @Test("Scroll to playing text")
    func sliderChange() {
        #expect(settings.opticalChineseLineSpacing > 0)
    }
}
""",
        )
        self.commit()

    def git(self, *args):
        # Run in a disposable repository even if called from a local pre-commit hook.
        env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        return subprocess.check_output(
            ["git", *args], cwd=self.root, env=env, text=True, stderr=subprocess.PIPE
        ).strip()

    def commit(self):
        self.git("add", ".")
        self.git("-c", "user.name=Test", "-c", "user.email=fixture@example.org", "commit", "-m", "fixture")

    def write(self, path, data):
        target = self.root / path
        target.parent.mkdir(exist_ok=True, parents=True)
        target.write_text(data)

    def test_service_tests_follow_ios_paths_across_test_names(self):
        worker = "workers/__tests__/"
        sources = [
            'readText("ios/Apps/ReaderPodApp/Features/Reader/ArticleReaderView.swift")',
            'new URL("../../../ios/Tests/DiscoverReadingTime.json", import.meta.url)',
            "path.join(root, 'ios', 'Packages', 'ReaderPodCore')",
        ]
        expected = []
        for n, source in enumerate(sources):
            name = f"{worker}new-{n}.test.mjs"
            self.write("infra/" + name, source)
            expected.append(name)
        self.write("infra/" + worker + "other.test.mjs", 'const request = {platform: "ios"}')
        self.write("infra/" + worker + "helper.mjs", sources[0])
        self.assertEqual(policy["ios_service_tests"](self.root), expected)

    def test_review_only_covers_the_topic_when_another_pr_lands_during_review(self):
        earlier = self.git("rev-parse", "HEAD")
        self.git("branch", "-m", "trunk")
        self.git("checkout", "-b", "topic")
        self.write(TESTS, APP_TESTS % BEHAVIOR)
        self.commit()
        head = self.git("rev-parse", "HEAD")

        self.git("checkout", "trunk")
        self.write(CORE, (self.root / CORE).read_text().replace(" > 0", " >= 1"))
        self.commit()
        current = self.git("rev-parse", "HEAD")
        self.git(
            "-c",
            "user.name=Test",
            "-c",
            "user.email=fixture@example.org",
            "merge",
            "--no-ff",
            "-m",
            "trial",
            "topic",
        )

        self.assertEqual(inspect(earlier, root=self.root)[2], {TARGET, "TypesettingTests/sliderChange"})
        base = policy["pr_base"](head, root=self.root)
        self.assertEqual(base, current)
        self.assertEqual(inspect(base, root=self.root)[2], {TARGET})
        with self.assertRaises(ValueError):
            policy["pr_base"](earlier, root=self.root)

    def test_old_check_is_found_even_when_only_the_computed_body_changed(self):
        for amount in [0, 1, 4]:
            self.write(VIEW, VIEW_SOURCE.replace("+ 2", f"+ {amount}").replace("zero = 0", "zero = 1"))
            app, core, *_, errors = inspect("HEAD", root=self.root)
            self.assertEqual(app, [TARGET])
            self.assertEqual(core, ["TypesettingTests/sliderChange"])
            self.assertIn(TARGET, errors[0])

    def test_initializer_edits_select_the_constructed_type_instead_of_the_preceding_field(self):
        source = """struct SavedNote {
    let updatedAt: Int
    public init(day: Int) { updatedAt = day }
}

extension MarkedText {
    var isEmpty: Bool { count == 0 }
    init?(from value: String) { self.init(value) }
}
"""
        self.write(VIEW, source)
        self.write(
            TESTS,
            """final class RestoreTests: XCTestCase {
    func testArticle() {
        XCTAssertEqual(article.updatedAt, 1)
        XCTAssertFalse(items.isEmpty)
    }
    func testNote() {
        XCTAssertNotNil(SavedNote(day: 3))
    }
    func testMarkedText() {
        XCTAssertNotNil(MarkedText(from: "河"))
    }
}
""",
        )
        self.commit()
        self.write(VIEW, source.replace("= day }", "= max(0, day) }"))
        self.assertEqual(inspect("HEAD", root=self.root)[0], ["RestoreTests/testNote"])
        self.write(VIEW, source.replace("self.init(value)", "self.init(value.lowercased())"))
        self.assertEqual(inspect("HEAD", root=self.root)[0], ["RestoreTests/testMarkedText"])

    def test_verified_replacement_and_changed_limits_need_a_reader_outcome(self):
        self.write(VIEW, VIEW_SOURCE.replace("+ 2", "+ 1"))
        self.write(
            TESTS,
            APP_TESTS % (BEHAVIOR + "\n        XCTAssertGreaterThan(settings.opticalChineseLineSpacing, 0)"),
        )
        self.commit()
        app, _, removed, added, images, errors = inspect("HEAD^", "HEAD", self.root)
        self.assertFalse(errors)
        self.assertEqual(app, [TARGET])
        self.assertEqual(removed, {TARGET})
        self.assertIn(TARGET, added)
        self.assertTrue(evidence("<!-- Reader impact — placeholder -->", removed, added, images))
        self.assertFalse(
            evidence(
                "Reader impact — Tall fonts keep the final line visible.\nRegression check — " + TARGET,
                removed,
                added,
                images,
            )
        )

    def test_each_lost_check_needs_its_own_replacement_or_explicit_move(self):
        other = "AppearanceTests/testOtherFeature"
        renamed = "NewTests/testBaselines"
        removed, added = {TARGET, other}, {TARGET, renamed}
        note = f"Reader impact — Tall fonts keep the final line visible.\nRegression check — {TARGET}\n"
        for extra in ["", renamed, f"Regression check — {renamed}", f"Regression check — {other} -> Missing"]:
            self.assertTrue(evidence(note + extra, removed, added, []), extra)
        for move in [f"{other} -> {renamed}", f"`{other}` → `{renamed}`"]:
            self.assertFalse(evidence(note + "Regression check — " + move + "\r\n", removed, added, []))

    def test_global_multiline_and_main_actor_tests_are_found_and_cannot_disappear(self):
        self.write(
            CORE,
            """struct TypesettingTests {
    @Test(
        "Layout with } and @Test in its title",
        arguments: [1, 4]
    )
    @MainActor
    func layout(_ factor: Int) {
        let example = #"{"line":"unfinished"#
        if factor > 0 { #expect(settings.opticalChineseLineSpacing > 0) }
    }
}
@Test func legibility() { #expect(settings.opticalChineseLineSpacing > 0) }
@Test("standalone")
func paragraph() {
    // } is not the end of the test
    #expect(settings.opticalChineseLineSpacing > 0)
}
// @Test func comment() {}
""",
        )
        self.commit()
        self.write(VIEW, VIEW_SOURCE.replace("+ 2", "+ 3"))
        _, core, *_ = inspect("HEAD", root=self.root)
        self.assertEqual(core, ["TypesettingTests/layout", "legibility", "paragraph"])
        (self.root / CORE).unlink()
        self.assertEqual(inspect("HEAD", root=self.root)[2], set(core))

    def test_bare_deletion_skipping_and_empty_checks_do_not_count_as_replacements(self):
        for change in ["", "// " + BEHAVIOR, "XCTAssertTrue(true)", "throw XCTSkip()", "XCTAssert(true)"]:
            self.write(TESTS, APP_TESTS % change)
            self.assertTrue(inspect("HEAD", root=self.root)[-1], change)
        (self.root / TESTS).unlink()
        self.assertTrue(inspect("HEAD", root=self.root)[-1])

    def test_layout_comments_are_ignored_but_the_space_in_reader_text_matters(self):
        expected = 'XCTAssertEqual(content.text, "两 个字")'
        self.write(TESTS, APP_TESTS % expected)
        self.commit()
        for reformatted in [
            'XCTAssertEqual(content.text, /* editorial choice */ "两 个字")',
            'XCTAssertEqual(\n        content.text, // original paragraph\n        "两 个字"\n    )',
        ]:
            with self.subTest(reformatted=reformatted):
                self.write(TESTS, APP_TESTS % reformatted)
                self.assertEqual(inspect("HEAD", root=self.root)[2:4], (set(), set()))
        for value in ["两个字", "两  个字"]:
            with self.subTest(value=value):
                self.write(TESTS, APP_TESTS % expected.replace("两 个字", value))
                self.assertEqual(inspect("HEAD", root=self.root)[2:4], ({TARGET}, {TARGET}))

    def test_failure_messages_cannot_supply_or_remove_a_reader_expectation(self):
        cases = [
            "#expect(page.fits(width: 22, height: 40))",
            "#require(items.first)",
            "XCTAssertTrue(lines.allSatisfy { line in line.height > 0 })",
            'XCTAssertEqual(words, ["a, b", "文"])',
            'XCTAssertEqual(content.text, "两 个字")',
            "XCTAssertEqual(size, 12, accuracy: 0.1)",
            "XCTAssertGreaterThanOrEqual(metrics.height, minimum)",
            'XCTUnwrap(view.find(id: "a,b", index: 2))',
        ]
        checks = policy["checks"]
        for original in cases:
            for message in ['"last line, clipped)"', '#"检查 (换行)"#', '"width: \\(width)"']:
                with self.subTest(original=original, message=message):
                    self.assertTrue(checks(original))
                    self.assertEqual(checks(original), checks(original[:-1] + ", " + message + ")"))

        before = 'XCTAssertEqual(content.text, "两 个字", "old hint")'
        self.write(TESTS, APP_TESTS % before)
        self.commit()
        after = before.replace("old hint", "new hint")
        self.write(TESTS, APP_TESTS % after)
        app, _, removed, added, _, errors = inspect("HEAD", root=self.root)
        self.assertEqual((app, removed, added, errors), ([TARGET], set(), set(), []))
        self.write(TESTS, APP_TESTS.replace("XCTAssertEqual(value, .zero)", "") % after)
        self.assertTrue(inspect("HEAD", root=self.root)[-1])

    def test_expected_content_and_precision_remain_part_of_the_check(self):
        checks = policy["checks"]
        for template in (
            'XCTAssertEqual(content.text, "%s", "same hint")',
            'XCTAssertEqual(Pair<String, Int>.label, "%s")',
            'XCTAssertEqual(render(a, b), "%s")',
            '#expect(text == "%s", "hint")',
            'XCTAssertEqual(view.text, #"%s"#)',
        ):
            self.assertNotEqual(checks(template % "a b"), checks(template % "ab"), template)
        for value in ("accuracy: 1", "accuracy: 0.01"):
            original = 'XCTAssertEqual(size, 12, accuracy: 0.1, "hint")'
            self.assertNotEqual(checks(original), checks(original.replace("accuracy: 0.1", value)))

    def test_an_unconditional_pass_with_a_message_is_still_not_a_replacement(self):
        for call in [
            "XCTAssert(true",
            "XCTAssertTrue(true",
            "XCTAssertFalse(false",
            "#expect(true",
            "#require(true",
        ]:
            location = "sourceLocation: location" if call.startswith("#") else "file: file, line: line"
            for message in ['"passed"', "note", '/* detail */ "hint", ' + location]:
                self.assertFalse(policy["checks"](call + ", " + message + ")"), call)
        self.write(TESTS, APP_TESTS % 'XCTAssertTrue(true, "last line visible")')
        self.assertTrue(inspect("HEAD", root=self.root)[-1])

    def test_whitespace_casts_and_swift_testing(self):
        for expr in [
            "XCTAssertLessThan(\n    settings.lineSpacing,\n    Double(settings.opticalChineseLineSpacing))",
            "#expect(settings.opticalChineseLineSpacing > CGFloat(settings.lineSpacing))",
            "XCTAssertTrue(settings.lineSpacing < settings.opticalChineseLineSpacing)",
            "XCTAssertGreaterThan(settings.opticalChineseLineSpacing, /* raw */ CGFloat(settings.lineSpacing))",
        ]:
            self.write(TESTS, APP_TESTS % expr)
            self.assertTrue(any("slider" in message for message in inspect("HEAD", root=self.root)[-1]))
        self.write(CORE, (self.root / CORE).read_text().replace("@Test(", "@Test(.disabled(), "))
        self.assertTrue(any("skipped" in message for message in inspect("HEAD", root=self.root)[-1]))

    def test_file_readers_follow_only_their_input_even_without_a_symbol_change(self):
        path = "Apps/ReaderPodApp/Features/Reader/Paragraph.swift"
        self.write("ios/" + path, "import UIKit\n")
        self.write(
            CORE,
            r"""struct PerformanceTests {
    private static let paragraphPath: String = "Apps/ReaderPodApp/Features/Reader/Paragraph.swift"
    private static let otherPath = "Apps/ReaderPodApp/Elsewhere/Paragraph.swift"

    @Test func fileConstant() throws {
        let source = try loadAppSource(relativePath: Self.paragraphPath)
        #expect(!source.isEmpty)
    }
    @Test func inline() throws {
        let source = try loadAppSource(
            relativePath: "Apps/ReaderPodApp/Features/Reader/Paragraph.swift"
        )
        #expect(!source.isEmpty)
    }
    @Test func url() throws {
        let file = ios.appendingPathComponent("Apps/ReaderPodApp/Features/Reader/Paragraph.swift")
        #expect(try !String(contentsOf: file).isEmpty)
    }
    @Test func local() throws {
        let path = "Apps/ReaderPodApp/Features/Reader/Paragraph.swift"
        let source = try loadAppSource(relativePath: path)
        #expect(!source.isEmpty)
    }
    @Test func otherLocal() throws {
        let path = "Apps/ReaderPodApp/Elsewhere/Paragraph.swift"
        let source = try loadAppSource(relativePath: path)
        #expect(!source.isEmpty)
    }
    @Test func unrelated() throws {
        // try loadAppSource(relativePath: Self.paragraphPath)
        let text = "Apps/ReaderPodApp/Features/Reader/Paragraph.swift"
        let source = try loadAppSource(relativePath: Self.otherPath)
        #expect(source != text)
    }
}""",
        )
        self.commit()
        expected = ["PerformanceTests/" + name for name in ("fileConstant", "inline", "local", "url")]
        self.assertEqual(inspect("HEAD", root=self.root)[1], [])
        for edit in ("\n", "// Unrelated formatting\n", "import Foundation\n"):
            self.write("ios/" + path, "import UIKit\n" + edit)
            self.assertEqual(inspect("HEAD", root=self.root)[1], expected)
        self.git("mv", "ios/" + path, "ios/Apps/ReaderPodApp/NewParagraph.swift")
        self.commit()
        self.assertEqual(inspect("HEAD^", "HEAD", self.root)[1], expected)

    def test_direct_existing_case_stays_ahead_of_a_large_batch_of_new_cases(self):
        self.write(
            TESTS,
            APP_TESTS % BEHAVIOR.replace("metrics.targetLineHeight", "settings.opticalChineseLineSpacing"),
        )
        self.commit()
        self.write(VIEW, VIEW_SOURCE.replace("+ 2", "+ 3"))
        for count in (1, 8, 12):
            additions = "".join(
                f"    func testAdded{i}() {{ XCTAssertGreaterThan(settings.opticalChineseLineSpacing, 0) }}\n"
                for i in range(count)
            )
            self.write(
                "ios/Tests/AddedTests.swift", "final class AddedTests: XCTestCase {\n" + additions + "}\n"
            )
            app, _, removed, *_ = inspect("HEAD", root=self.root)
            self.assertEqual(app[0], TARGET)
            self.assertEqual(len(app), count + 1)
            self.assertFalse(removed)

    def test_review_reports_only_edited_source_readers_without_blocking_structural_rules(self):
        source = """struct ContractTests {
    @Test func architecture() throws {
        let input = try loadAppSource(relativePath: "Apps/ReaderPodApp/ReaderModels.swift")
        #expect(!input.isEmpty)
    }
    @Test func example() {
        let path = "Apps/ReaderPodApp/ReaderModels.swift"
        #expect(path.hasSuffix(".swift"))
    }
}"""
        path = "ios/Packages/ReaderPodCore/Tests/ReaderPodCoreTests/ContractTests.swift"
        self.write(path, source)
        notices = []
        *_, errors = inspect("HEAD", root=self.root, on_source_check=notices.append)
        self.assertEqual(notices, ["ContractTests/architecture"])
        self.assertFalse(errors)
        self.commit()
        self.write(path, source.replace("path.hasSuffix", "path.contains"))
        notices.clear()
        inspect("HEAD", root=self.root, on_source_check=notices.append)
        self.assertEqual(notices, [])

    def test_optional_ui_actions_without_a_check_prompt_review_only_on_edit(self):
        path = "ios/UITests/DiscoverUITests.swift"
        source = """final class DiscoverUITests: XCTestCase {
    func testMenu() {
        let available = menu.waitForExistence(timeout: 5)
        if available { menu.tap() }
        // XCTAssertTrue(available)
    }

    func testOther() {
        print(".waitForExistence(timeout: 5)")
    }
}
"""

        def review(text):
            self.write(path, text)
            notices = []
            *_, errors = inspect("HEAD", root=self.root, on_ui_wait=notices.append)
            self.assertFalse(errors)
            return notices

        self.assertEqual(review(source), ["DiscoverUITests/testMenu"])
        self.commit()
        self.assertEqual(review(source.replace("print(", "debugPrint(")), [])
        self.assertEqual(
            review(source.replace("// XCTAssertTrue(available)", "XCTAssertTrue(true)")),
            ["DiscoverUITests/testMenu"],
        )
        branch = source.replace("menu.tap()", "menu.tap(); XCTAssertTrue(result.exists)")
        self.assertEqual(review(branch), ["DiscoverUITests/testMenu"])
        self.assertEqual(
            review(branch.replace("// XCTAssertTrue(available)", "XCTAssertTrue(available)")), []
        )

    def test_an_unrelated_check_cannot_hide_a_conditional_action_from_review(self):
        path = "ios/UITests/ImportUITests.swift"
        source = """final class ImportUITests: XCTestCase {
    func testImport() {
        XCTAssertTrue(menu.waitForExistence(timeout: 4))
        %s
    }
}
"""
        for body, warn in [
            ("let found = entry.waitForExistence(timeout: 4)\n        if found { entry.tap() }", True),
            ("let found: Bool = entry.waitForExistence(timeout: 4)\n        if found { entry.tap() }", True),
            ("if listen.waitForExistence(timeout: 4) { listen.tap() }", True),
            ("_ = answer.waitForExistence(timeout: 4)", True),
            ("XCTAssertTrue(entry.waitForExistence(timeout: 4))\n        entry.tap()", False),
            ("let ready = entry.waitForExistence(timeout: 4)\n        XCTAssertTrue(ready)", False),
            ('print("if entry.waitForExistence(timeout: 4)")', False),
            ("// _ = answer.waitForExistence(timeout: 4)", False),
        ]:
            with self.subTest(body=body):
                self.write(path, source % body)
                hints = []
                *_, errors = inspect("HEAD", root=self.root, on_ui_wait=hints.append)
                self.assertFalse(errors)
                self.assertEqual(hints, ["ImportUITests/testImport"] if warn else [])

    def test_updated_cases_run_even_when_no_product_symbol_changed(self):
        self.write(TESTS, APP_TESTS % BEHAVIOR)
        self.write(CORE, (self.root / CORE).read_text().replace(" > 0", " >= 1"))
        app, package, removed, added, _, errors = inspect("HEAD", root=self.root)
        self.assertEqual(app, [TARGET])
        self.assertEqual(package, ["TypesettingTests/sliderChange"])
        self.assertEqual(removed, set(app + package))
        self.assertEqual(added, removed)
        self.assertFalse(errors)

    def test_screenshots_require_distinct_before_and_after_evidence(self):
        self.write("ios/Tests/__Snapshots__/Reader.png", "fixture")
        *_, images, errors = inspect("HEAD", root=self.root)
        self.assertFalse(errors)
        self.assertEqual(len(images), 1)
        note = "Reader impact — More room for the final line.\nBefore — old.png\n"
        self.assertTrue(evidence(note, set(), set(), images))
        self.assertTrue(evidence(note + "After — old.png", set(), set(), images))
        self.assertFalse(evidence(note + "After — updated.png", set(), set(), images))
        for path in ["old.png", "https://example.test/files/example"]:
            note = f"Reader impact — More room.\nBefore — ![previous]({path})\r\n"
            self.assertTrue(evidence(note + f"After — ![new]({path})", set(), set(), images))
            self.assertFalse(evidence(note + "After — ![new](replacement.png)", set(), set(), images))


if __name__ == "__main__":
    unittest.main()
