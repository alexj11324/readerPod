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

    func testReaderAIRefusalAndRecoveryCopyInAllSevenCompiledBundles() throws {
        // Keep new refusal copy and shared recovery labels honest in every shipped language.
        let expected: [String: [String]] = [
            "You’re back online": ["You’re back online", "网络已恢复", "網路已恢復", "Connexion rétablie", "接続が回復しました", "Conexión restablecida", "연결이 복구되었습니다"],
            "Too many requests": ["Too many requests", "请求过于频繁", "要求過於頻繁", "Trop de requêtes", "リクエストが多すぎます", "Demasiadas solicitudes", "요청이 너무 많습니다"],
            "Folio unavailable": ["Folio unavailable", "Folio 暂不可用", "Folio 暫時無法使用", "Folio indisponible", "Folio を利用できません", "Folio no disponible", "Folio를 사용할 수 없습니다"],
            "Digest unavailable": ["Digest unavailable", "讨论摘要暂不可用", "討論摘要暫時無法使用", "Synthèse indisponible", "要約を利用できません", "Resumen no disponible", "토론 요약을 사용할 수 없습니다"],
            "Monthly Folio limit reached": ["Monthly Folio limit reached", "本月 Folio 额度已用完", "本月 Folio 額度已用完", "Limite mensuelle de Folio atteinte", "今月のFolio利用上限に達しました", "Límite mensual de Folio alcanzado", "이번 달 Folio 한도 도달"],
            "Sign-in required": ["Sign-in required", "请登录", "請登入", "Connexion requise", "ログインが必要です", "Inicia sesión", "로그인이 필요합니다"],
            "Request declined": ["Request declined", "请求被拒绝", "要求遭拒", "Demande refusée", "リクエストが拒否されました", "Solicitud rechazada", "요청이 거부되었습니다"],
            "Usage limit reached": ["Usage limit reached", "额度已用完", "額度已用完", "Limite d’utilisation atteinte", "利用上限に達しました", "Límite de uso alcanzado", "이용 한도 도달"],
            "Pro required": ["Pro required", "需要 Pro", "需要 Pro", "Pro requis", "Pro が必要です", "Se requiere Pro", "Pro가 필요합니다"],
            "Plus or Pro required": ["Plus or Pro required", "需要 Plus 或 Pro", "需要 Plus 或 Pro", "Plus ou Pro requis", "Plus または Pro が必要です", "Se requiere Plus o Pro", "Plus 또는 Pro가 필요합니다"],
            "Monthly translation limit reached": ["Monthly translation limit reached", "本月翻译额度已用完", "本月翻譯額度已用完", "Limite mensuelle de traductions atteinte", "今月の翻訳上限に達しました", "Límite mensual de traducciones alcanzado", "이번 달 번역 한도 도달"],
            "You’re offline": ["You’re offline", "当前离线", "目前離線", "Vous êtes hors ligne", "オフラインです", "Sin conexión", "오프라인 상태"],
            "Can’t verify your membership": ["Can’t verify your membership", "暂时无法验证会员状态", "暫時無法確認會員資格", "Impossible de vérifier votre abonnement", "会員資格を確認できません", "No se pudo verificar tu suscripción", "구독 상태를 확인할 수 없음"],
            "Retry": ["Retry", "重试", "重試", "Réessayer", "再試行", "Reintentar", "다시 시도"],
            "View Plans": ["View Plans", "查看方案", "檢視方案", "Voir les forfaits", "プランを見る", "Ver planes", "요금제 보기"],
            "Sign In Again": ["Sign In Again", "重新登录", "重新登入", "Se reconnecter", "再度サインイン", "Volver a iniciar sesión", "다시 로그인"],
            "Sign In": ["Sign In", "登录", "登入", "Se connecter", "サインイン", "Iniciar sesión", "로그인"],
        ]
        for (index, locale) in Self.requiredLocales.enumerated() {
            let bundle = try lprojBundle(for: locale)
            for (key, values) in expected {
                XCTAssertEqual(bundle.localizedString(forKey: key, value: "<missing>", table: "Localizable"),
                               values[index], "Reader AI copy for \(locale): \(key)")
            }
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
