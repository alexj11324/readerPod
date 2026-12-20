import Foundation
import Testing
@testable import ReaderPodCore

@Suite("ReaderPodCore 7-Language Localization Tests")
struct LocalizationTests {
    private static let requiredTargetLocales = [
        "zh-Hans",
        "zh-Hant",
        "fr",
        "ja",
        "es",
        "ko"
    ]

    private static let allLocales = ["en"] + requiredTargetLocales

    private func localized(
        _ key: String.LocalizationValue,
        locale identifier: String
    ) -> String {
        var resource = LocalizedStringResource(
            key,
            bundle: .atURL(Bundle.module.bundleURL)
        )
        resource.locale = Locale(identifier: identifier)
        return String(localized: resource)
    }

    @Test("Bundle.module ships compiled localizations for en and all 6 target locales")
    func bundleContainsAllSevenCompiledLocalizations() {
        let bundled = Set(Bundle.module.localizations)
        for locale in Self.allLocales {
            #expect(bundled.contains(locale), "Missing compiled \(locale).lproj in ReaderPodCore Bundle.module")
        }
    }

    @Test("Core user-facing keys resolve to distinct, native translations across all 6 target locales")
    func resolvesDistinctNonEnglishTranslationsAcrossAllTargetLocales() {
        let probeKeys: [(key: String.LocalizationValue, english: String)] = [
            ("Free", "Free"),
            ("Editorial Pick", "Editorial Pick"),
            ("ReaderPod Pro Required", "ReaderPod Pro Required"),
            ("Usage Limit Reached", "Usage Limit Reached"),
            ("Daily allowance reached", "Daily allowance reached"),
            ("Image unavailable offline", "Image unavailable offline"),
            ("Transcribing audio…", "Transcribing audio…"),
            ("Feeds", "Feeds"),
            ("This EPUB archive is empty.", "This EPUB archive is empty."),
            ("You're Offline", "You're Offline"),
            ("Request Timed Out", "Request Timed Out"),
            ("Connection Interrupted", "Connection Interrupted"),
            ("Membership Verification Unavailable", "Membership Verification Unavailable"),
            ("Directory unavailable · Showing saved sources", "Directory unavailable · Showing saved sources"),
            ("Discover unavailable — showing cached feed.", "Discover unavailable — showing cached feed.")
        ]

        for probe in probeKeys {
            let enValue = localized(probe.key, locale: "en")
            #expect(enValue == probe.english)

            for locale in Self.requiredTargetLocales {
                let value = localized(probe.key, locale: locale)
                #expect(!value.isEmpty, "Empty translation for \(probe.english) in \(locale)")
                #expect(
                    value != probe.english,
                    "Expected localized non-English translation for '\(probe.english)' in \(locale), got '\(value)'"
                )
            }
        }
    }

    @Test("zh-Hans and zh-Hant use distinct regional Apple iOS terminology")
    func simplifiedAndTraditionalChineseUseAuthenticRegionalTerminology() {
        #expect(localized("Feeds", locale: "zh-Hans") == "订阅源")
        #expect(localized("Feeds", locale: "zh-Hant") == "訂閱來源")
        #expect(localized("This EPUB file exceeds the maximum supported size (\(50) MB).", locale: "zh-Hans").contains("文件"))
        #expect(localized("This EPUB file exceeds the maximum supported size (\(50) MB).", locale: "zh-Hant").contains("檔案"))
        #expect(localized("Free", locale: "zh-Hans") == "免费")
        #expect(localized("Free", locale: "zh-Hant") == "免費")
        #expect(localized("Free", locale: "ja") == "無料")
        #expect(localized("Free", locale: "ko") == "무료")
        #expect(localized("Free", locale: "fr") == "Gratuit")
        #expect(localized("Free", locale: "es") == "Gratis")
    }

    @Test("CLDR plural variations and multi-argument substitutions resolve accurately across all 7 locales")
    func cldrPluralsAndSubstitutionsResolveAccurately() {
        // Single-argument CLDR pluralization: en, fr, es distinguish 1 vs 2+; CJK uses other
        #expect(localized("\(1) seconds", locale: "en") == "1 second")
        #expect(localized("\(5) seconds", locale: "en") == "5 seconds")
        #expect(localized("\(1) seconds", locale: "fr") == "1 seconde")
        #expect(localized("\(5) seconds", locale: "fr") == "5 secondes")
        #expect(localized("\(1) seconds", locale: "es") == "1 segundo")
        #expect(localized("\(5) seconds", locale: "es") == "5 segundos")
        #expect(localized("\(5) seconds", locale: "zh-Hans") == "5 秒")
        #expect(localized("\(5) seconds", locale: "zh-Hant") == "5 秒")
        #expect(localized("\(5) seconds", locale: "ja") == "5秒")
        #expect(localized("\(5) seconds", locale: "ko") == "5초")

        // Rate-limit message pluralization (1 second vs 42 seconds)
        let enRateOne = localized("You're making requests a little too quickly. Please try again in \(1) seconds.", locale: "en")
        let enRateMany = localized("You're making requests a little too quickly. Please try again in \(42) seconds.", locale: "en")
        #expect(enRateOne.contains("1 second."))
        #expect(!enRateOne.contains("1 seconds"))
        #expect(enRateMany.contains("42 seconds."))

        for locale in Self.requiredTargetLocales {
            let translated = localized("You're making requests a little too quickly. Please try again in \(42) seconds.", locale: locale)
            #expect(translated.contains("42"), "Expected count 42 in \(locale) rate-limit message: \(translated)")
            #expect(translated != enRateMany, "Expected non-English rate-limit message for \(locale)")
        }

        // Multi-argument substitution (filename + plural page count)
        let enPdfOne = localized("Imported PDF \"\("paper.pdf")\" (\(1) pages). No selectable or recognizable text was detected.", locale: "en")
        let enPdfFive = localized("Imported PDF \"\("paper.pdf")\" (\(5) pages). No selectable or recognizable text was detected.", locale: "en")
        #expect(enPdfOne == "Imported PDF \"paper.pdf\" (1 page). No selectable or recognizable text was detected.")
        #expect(enPdfFive == "Imported PDF \"paper.pdf\" (5 pages). No selectable or recognizable text was detected.")

        let frPdfOne = localized("Imported PDF \"\("paper.pdf")\" (\(1) pages). No selectable or recognizable text was detected.", locale: "fr")
        let frPdfFive = localized("Imported PDF \"\("paper.pdf")\" (\(5) pages). No selectable or recognizable text was detected.", locale: "fr")
        #expect(frPdfOne.contains("(1 page)"))
        #expect(frPdfFive.contains("(5 pages)"))

        for locale in Self.requiredTargetLocales {
            let localizedNotice = localized(
                "Imported PDF \"\("paper.pdf")\" (\(3) pages). No selectable or recognizable text was detected.",
                locale: locale
            )
            #expect(localizedNotice.contains("paper.pdf"))
            #expect(localizedNotice.contains("3"))
            #expect(localizedNotice != enPdfFive)
        }
    }

    @Test("Escaped percent format specifiers and argument reordering resolve cleanly")
    func escapedPercentAndReorderedArgumentsResolveCleanly() {
        #expect(localized("Save \(33)%", locale: "en") == "Save 33%")
        #expect(localized("Save \(33)%", locale: "zh-Hans") == "立省 33%")
        #expect(localized("Save \(33)%", locale: "zh-Hant") == "現省 33%")
        #expect(localized("Save \(33)%", locale: "ja") == "33%オフ")
        #expect(localized("Save \(33)%", locale: "ko") == "33% 할인")
        #expect(localized("Save \(33)%", locale: "es") == "Ahorra un 33%")
        #expect(localized("Save \(33)%", locale: "fr").contains("33"))

        // Argument reordering in multi-arg promotional terms
        let zhTerm = localized("\("$39.99") for \("1 year"), then \("$59.99/yr")", locale: "zh-Hans")
        #expect(zhTerm.contains("1 year"))
        #expect(zhTerm.contains("$39.99"))
        #expect(zhTerm.contains("$59.99/yr"))
    }
}
