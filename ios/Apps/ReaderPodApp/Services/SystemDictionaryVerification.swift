import Foundation
#if canImport(UIKit)
import UIKit

/// Unit-testable verification helper confirming ReaderPod preserves Apple's native system
/// Look Up / `UIReferenceLibraryViewController` dictionary integration and ships ZERO custom
/// dictionary service or extra word-selection translation popup (ADR-0051 / Issue #51 & ADR-0047 / Issue #47).
@MainActor
public enum SystemDictionaryVerification {
    public struct SelectionMenuAuditResult: Equatable, Sendable {
        public let preservesNativeLookup: Bool
        public let preservesSystemShare: Bool
        public let filteredStandardEdit: Bool
        public let prohibitedActionTitles: [String]
        public let actionTitles: [String]

        public var isCompliant: Bool {
            preservesNativeLookup && prohibitedActionTitles.isEmpty
        }

        public init(
            preservesNativeLookup: Bool,
            preservesSystemShare: Bool,
            filteredStandardEdit: Bool,
            prohibitedActionTitles: [String],
            actionTitles: [String]
        ) {
            self.preservesNativeLookup = preservesNativeLookup
            self.preservesSystemShare = preservesSystemShare
            self.filteredStandardEdit = filteredStandardEdit
            self.prohibitedActionTitles = prohibitedActionTitles
            self.actionTitles = actionTitles
        }
    }

    /// Prohibited custom dictionary or instant word-selection translation menu phrases
    /// explicitly banned by Issue #51 and Issue #47.
    public static let prohibitedActionSubstrings: [String] = [
        "custom dictionary",
        "define with readerpod",
        "readerpod dictionary",
        "dictionary",
        "translate selection",
        "instant translate"
    ]

    /// Recursively checks whether a `UIMenu` preserves a child or self with `identifier`.
    public static func containsMenu(withIdentifier identifier: UIMenu.Identifier, in menu: UIMenu) -> Bool {
        if menu.identifier == identifier {
            return true
        }
        return menu.children.contains { child in
            guard let submenu = child as? UIMenu else { return false }
            return containsMenu(withIdentifier: identifier, in: submenu)
        }
    }

    /// Checks whether a built `UIMenu` preserves Apple's native `.lookup` menu identifier
    /// (aligned with ADR-0047 `TextKit2SelectionMenuBuilder.containsNativeLookupMenu(in:)`).
    public static func containsNativeLookupMenu(in menu: UIMenu) -> Bool {
        containsMenu(withIdentifier: .lookup, in: menu)
    }

    /// Flattens all `UIAction` titles within a `UIMenu` hierarchy.
    public static func collectActionTitles(in menu: UIMenu) -> [String] {
        var titles: [String] = []
        for child in menu.children {
            if let action = child as? UIAction {
                titles.append(action.title)
            } else if let submenu = child as? UIMenu {
                titles.append(contentsOf: collectActionTitles(in: submenu))
            }
        }
        return titles
    }

    /// Audits a built `UITextView` selection menu against ADR-0051 & ADR-0047 system dictionary invariants.
    public static func auditSelectionMenu(_ menu: UIMenu) -> SelectionMenuAuditResult {
        let titles = collectActionTitles(in: menu)
        let prohibited = titles.filter { title in
            prohibitedActionSubstrings.contains { banned in
                title.localizedCaseInsensitiveContains(banned)
            }
        }
        return SelectionMenuAuditResult(
            preservesNativeLookup: containsMenu(withIdentifier: .lookup, in: menu),
            preservesSystemShare: containsMenu(withIdentifier: .share, in: menu),
            filteredStandardEdit: !containsMenu(withIdentifier: .standardEdit, in: menu),
            prohibitedActionTitles: prohibited,
            actionTitles: titles
        )
    }

    /// Queries Apple's native `UIReferenceLibraryViewController` directly (zero custom dictionary service).
    public static func dictionaryHasNativeDefinition(for term: String) -> Bool {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return UIReferenceLibraryViewController.dictionaryHasDefinition(forTerm: trimmed)
    }

    /// Builds canonical UIKit suggested system menus (`.standardEdit`, `.lookup`, `.share`) for tests.
    public static func makeStandardSuggestedSystemMenus() -> [UIMenuElement] {
        let standardEdit = UIMenu(
            title: "",
            identifier: .standardEdit,
            options: .displayInline,
            children: [UIAction(title: "Copy") { _ in }]
        )
        let lookup = UIMenu(
            title: "",
            identifier: .lookup,
            options: .displayInline,
            children: [UIAction(title: "Look Up") { _ in }]
        )
        let share = UIMenu(
            title: "",
            identifier: .share,
            options: .displayInline,
            children: [UIAction(title: "Share...") { _ in }]
        )
        return [standardEdit, lookup, share]
    }
}
#endif
