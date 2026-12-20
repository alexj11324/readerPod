import Foundation
@testable import ReaderPod
import XCTest

final class AppLocalizationTests: XCTestCase {
    private static let requiredLocales = ["en", "zh-Hans", "zh-Hant", "fr", "ja", "es", "ko"]
    private static let nonEnglishLocales = ["zh-Hans", "zh-Hant", "fr", "ja", "es", "ko"]

    private func lprojBundle(for locale: String, in parent: Bundle = .main) throws -> Bundle {
        let path = try XCTUnwrap(
            parent.path(forResource: locale, ofType: "lproj"),
            "Missing compiled \(locale).lproj inside \(parent.bundleURL.lastPathComponent)"
        )
        return try XCTUnwrap(Bundle(path: path), "Could not load bundle for \(locale).lproj")
    }

    private func localized(_ key: String.LocalizationValue, locale identifier: String) -> String {
        var resource = LocalizedStringResource(key, bundle: .main)
        resource.locale = Locale(identifier: identifier)
        return String(localized: resource)
    }

    func testMainAppShipsAllSevenCompiledLocalizationBundles() throws {
        let bundled = Set(Bundle.main.localizations)
        for locale in Self.requiredLocales {
            XCTAssertTrue(bundled.contains(locale), "ReaderPodApp missing \(locale) in Bundle.main.localizations")
            _ = try lprojBundle(for: locale)
        }
    }

    func testCoreAppKeysResolveToDistinctNativeStringsAcrossAllLocales() throws {
        let probeKeys = [
            "Discover",
            "Feeds",
            "Queue",
            "Search",
            "Settings",
            "Restore Purchases",
            "Listen to article",
            "Jump to Playing",
            "Ask Folio",
            "Save to Queue",
        ]

        let enBundle = try lprojBundle(for: "en")
        for locale in Self.nonEnglishLocales {
            let bundle = try lprojBundle(for: locale)
            var translatedCount = 0
            for key in probeKeys {
                let enValue = enBundle.localizedString(forKey: key, value: nil, table: "Localizable")
                let localized = bundle.localizedString(forKey: key, value: nil, table: "Localizable")
                XCTAssertFalse(localized.isEmpty, "Empty localization for \(key) in \(locale)")
                if localized != enValue {
                    translatedCount += 1
                }
            }
            XCTAssertGreaterThanOrEqual(
                translatedCount,
                probeKeys.count - 1,
                "Expected native translations for core keys in \(locale), only got \(translatedCount)/\(probeKeys.count)"
            )
        }
    }

    func testSimplifiedAndTraditionalChineseUseAuthenticRegionalTerminology() throws {
        let zhHans = try lprojBundle(for: "zh-Hans")
        let zhHant = try lprojBundle(for: "zh-Hant")

        for key in ["Settings", "Queue", "Archive", "Restore Purchases", "Search"] {
            let hans = zhHans.localizedString(forKey: key, value: nil, table: "Localizable")
            let hant = zhHant.localizedString(forKey: key, value: nil, table: "Localizable")
            XCTAssertNotEqual(hans, key, "zh-Hans should translate \(key)")
            XCTAssertNotEqual(hant, key, "zh-Hant should translate \(key)")
            XCTAssertNotEqual(
                hans,
                hant,
                "Expected distinct mainland zh-Hans vs Taiwan/HK zh-Hant terminology for '\(key)' (both were '\(hans)')"
            )
        }
    }

    func testCLDRPluralsResolveCleanlyAcrossLanguages() throws {
        let enOne = localized("Delete \(1) items?", locale: "en")
        let enMany = localized("Delete \(3) items?", locale: "en")
        XCTAssertEqual(enOne, "Delete 1 item?")
        XCTAssertEqual(enMany, "Delete 3 items?")

        let frOne = localized("Delete \(1) items?", locale: "fr")
        let frMany = localized("Delete \(3) items?", locale: "fr")
        XCTAssertNotEqual(frOne, frMany, "French CLDR singular and plural should differ")
        XCTAssertNotEqual(frOne, enOne)

        let esOne = localized("Delete \(1) items?", locale: "es")
        let esMany = localized("Delete \(3) items?", locale: "es")
        XCTAssertNotEqual(esOne, esMany, "Spanish CLDR singular and plural should differ")
        XCTAssertNotEqual(esOne, enOne)

        for locale in ["zh-Hans", "zh-Hant", "ja", "ko"] {
            let val = localized("Delete \(3) items?", locale: locale)
            XCTAssertTrue(val.contains("3"), "Expected count 3 in \(locale): \(val)")
            XCTAssertNotEqual(val, enMany, "Expected localized plural in \(locale)")
        }
    }

    func testEmbeddedShareExtensionShipsAllSevenLocalesAndLocalizedDisplayName() throws {
        let pluginsURL = try XCTUnwrap(Bundle.main.builtInPlugInsURL)
        let shareURL = pluginsURL.appendingPathComponent("ShareExtension.appex")
        let shareBundle = try XCTUnwrap(Bundle(url: shareURL), "ShareExtension.appex not embedded in ReaderPod.app")

        let enLproj = try lprojBundle(for: "en", in: shareBundle)
        let enDisplayName = enLproj.localizedString(forKey: "CFBundleDisplayName", value: "", table: "InfoPlist")
        XCTAssertFalse(enDisplayName.isEmpty, "ShareExtension missing CFBundleDisplayName in en")

        for locale in Self.requiredLocales {
            let lproj = try lprojBundle(for: locale, in: shareBundle)
            let displayName = lproj.localizedString(forKey: "CFBundleDisplayName", value: "", table: "InfoPlist")
            XCTAssertFalse(displayName.isEmpty, "ShareExtension missing CFBundleDisplayName in \(locale)")
            if locale != "en" {
                XCTAssertNotEqual(
                    displayName,
                    enDisplayName,
                    "ShareExtension CFBundleDisplayName should be localized in \(locale) (matched English '\(enDisplayName)')"
                )
            }
        }
    }
}
