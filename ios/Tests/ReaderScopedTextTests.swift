#if DEBUG
import Foundation
import ReaderPodCore
import Testing
import XCTest
@testable import ReaderPod

final class ReaderCodeCopyBodyXCTests: XCTestCase {
    @MainActor
    func testCopyRequiresTheSameCurrentlyVisibleCodeBody() {
        let rendered = ContentBlock(locatorID: "copy-fence", position: 0, blockType: "code",
                                    plainText: "\te\u{0301}  \n")
        var article = ReaderScopedTextTests().work("copy")
        article.blocks = [rendered]
        let unavailable = article.withoutPublishedBody()
        XCTAssertEqual(unavailable.id, article.id)
        XCTAssertEqual(unavailable.articleID, article.articleID)
        XCTAssertEqual(unavailable.contentVersion, article.contentVersion)
        XCTAssertEqual(unavailable.readOwnerKey, article.readOwnerKey)
        XCTAssertEqual(unavailable.accessState, .metadataOnly)

        let resolve = ArticleReaderView.currentCodeCopyText
        XCTAssertEqual(resolve(rendered, article.blocks).map { Array($0.utf8) }, Array(rendered.plainText.utf8))
        XCTAssertNil(resolve(rendered, unavailable.blocks))
        XCTAssertNil(resolve(rendered, [ContentBlock(locatorID: rendered.locatorID, position: 0,
                          blockType: "code", plainText: "\t\u{00E9}  \n")]))
        XCTAssertNil(resolve(rendered, [ContentBlock(locatorID: rendered.locatorID, position: 0,
                          blockType: "paragraph", plainText: rendered.plainText)]))
    }
}

final class ReaderQAIsolatedPreferencesXCTests: XCTestCase {
    @MainActor
    func testCopyScrollFixturePreferencesNeverReadOrWriteItsControlDomain() throws {
        let firstName = "app.readerpod.qa.prefs-test." + UUID().uuidString
        let secondName = "app.readerpod.qa.prefs-test." + UUID().uuidString
        let first = try XCTUnwrap(UserDefaults(suiteName: firstName))
        let second = try XCTUnwrap(UserDefaults(suiteName: secondName))
        defer {
            first.removePersistentDomain(forName: firstName)
            second.removePersistentDomain(forName: secondName)
        }
        let fontKey = "readerpod.reader.fontSize"
        let introKey = "readerpod.getStartedDismissed"
        let languageKey = "readerpod.persisted.languagePreferences.v1"
        first.set(22.0, forKey: fontKey)
        second.set(15.0, forKey: fontKey)
        let store = ReaderPodAppStore(
            database: try ReaderPodDatabase.inMemory(),
            apiBaseURL: nil,
            overrideOnboardingCompleted: true,
            spotlightAccountIDProvider: { nil },
            isolatedPreferenceDefaults: first
        )
        XCTAssertTrue(store.preferenceDefaults === first)
        XCTAssertEqual(store.appearance.fontSize, 22)
        store.appearance.fontSize = 23
        store.isGetStartedDismissed = true
        store.languagePreferences.preferredReadLanguage = .zhHans
        XCTAssertEqual(store.readerLanguagePreferences.preferredReadingLanguage, .zhHans)
        XCTAssertEqual(first.double(forKey: fontKey), 23)
        XCTAssertTrue(first.bool(forKey: introKey))
        XCTAssertNotNil(first.data(forKey: languageKey))
        XCTAssertEqual(second.double(forKey: fontKey), 15)
        XCTAssertFalse(second.bool(forKey: introKey))
        XCTAssertNil(second.data(forKey: languageKey))
    }
}

@Suite("Private reader text and delivery")
@MainActor
struct ReaderScopedTextTests {
    private let paragraph = ContentBlock(
        locatorID: "p-1", position: 0, blockType: "paragraph", plainText: "A deep, snow-lined ravine."
    )
    fileprivate func work(_ id: String) -> LibraryItemViewModel {
        LibraryItemViewModel(
            id: id, articleID: "article-\(id)", sourceType: .web,
            canonicalURL: "https://readerpod.invalid/common", sourceDomain: "fixture",
            title: "Ravine", authors: [], summary: "", state: .queue, queueOrder: 1,
            isPinned: false, isFavorite: false, tags: [], note: "", accessState: .publicFull,
            fallbackReason: nil, importStatus: "ready", estimatedMinutes: 1, publishedAt: nil,
            savedAt: Date(timeIntervalSince1970: 1000), progressLocatorID: nil, progressRatio: 0,
            blocks: [paragraph], transcriptMetadata: nil, transcriptSegments: []
        )
    }

    @Test func translationTargetUsesCurrentThenDistinctRecentThenSupportedLocale() throws {
        let suite = "offline-reader-target-" + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let preferences = LanguagePreferences(defaults: settings)
        #expect(preferences.translationTarget(for: "en", preferred: .en, locales: ["en-US"]) == nil)
        #expect(preferences.translationTarget(for: "en", preferred: .en, locales: ["en", "zh-CN"]) == .zhHans)
        preferences.selectReadingLanguage(.zhHans)
        preferences.selectReadingLanguage(.en)
        let restored = LanguagePreferences(defaults: settings)
        #expect(restored.translationTarget(for: "en", preferred: .en, locales: ["fr"]) == .zhHans)
        #expect(restored.translationTarget(for: "ja", preferred: .en, locales: ["fr"]) == .en)
        #expect(restored.translationTarget(for: "und", preferred: .en, locales: ["fr"]) == nil)
    }

    @Test func identicalLocatorsAndURLsCannotSubstituteAnotherWorkEditionAccountOrSource() {
        let a = work("a"), b = work("b")
        var revision = a, former = a, changed = a
        revision.contentVersion += 1
        former.readOwnerKey = ReadingProjection.ownerKey("a-different-owner")
        changed.blocks = [ContentBlock(locatorID: "p-1", position: 0, blockType: "paragraph",
                                       plainText: "Another body.")]
        let aKey = a.textScope.key(block: paragraph, targetLanguage: .zhHans)
        let bKey = b.textScope.key(block: paragraph, targetLanguage: .zhHans)
        let hidden = former.textScope.key(block: paragraph, targetLanguage: .zhHans)
        #expect(Set([aKey, bKey, hidden]).count == 3)
        let cache = LiveTranslationCache(memoryOnly: [aKey: "山谷", bKey: "峡谷", hidden: "former"])
        #expect(cache.translatedText(for: paragraph, targetLanguage: .zhHans, scope: a.textScope) == "山谷")
        #expect(cache.translatedText(for: paragraph, targetLanguage: .zhHans, scope: b.textScope) == "峡谷")
        #expect(cache.translatedText(for: paragraph, targetLanguage: .ja, scope: a.textScope) == nil)
        let baseline = ArticleAISummaryCache.cacheKey(for: a, language: .zhHans)
        for item in [revision, former, changed] {
            let block = item.blocks[0]
            #expect(cache.translatedText(for: block, targetLanguage: .zhHans, scope: item.textScope) == nil)
            #expect(cache.committedTranslatedText(for: block, targetLanguage: .zhHans, scope: item.textScope) == nil)
            #expect(ArticleAISummaryCache.cacheKey(for: item, language: .zhHans) != baseline)
        }
        #expect(ArticleAISummaryCache.cacheKey(for: b, language: .zhHans) != baseline)
        #expect(cache.viewportDescriptors(for: [paragraph], targetLanguage: .zhHans, scope: revision.textScope)
            .first?.isTranslated == false)
    }

    @Test func spokenTranslationUsesCurrentCommittedEditionOnly() {
        var a = work("a")
        let cache = LiveTranslationCache(memoryOnly: [a.textScope.key(block: paragraph, targetLanguage: .zhHans): "山谷"])
        let player = AudioPlayerController()
        player.audioMode = .translated
        player.targetLanguage = .zhHans
        player.activeItem = a
        #expect(player.textToSpeak(for: paragraph, cache: cache) == "山谷")
        player.activeItem = work("b")
        #expect(player.textToSpeak(for: paragraph, cache: cache) != "山谷")
        a.contentVersion += 1
        player.activeItem = a
        #expect(player.textToSpeak(for: paragraph, cache: cache) != "山谷")
        a.readOwnerKey = ReadingProjection.ownerKey("different-owner")
        player.activeItem = a
        #expect(player.textToSpeak(for: paragraph, cache: cache).isEmpty)
    }

    @Test func oldCallbackCannotUseReissuedGrantAfterAccountRoundTrip() async {
        let actor = CloudSharingTests.Probe()
        let sharing = ReaderCloudSharing(owner: { actor.owner }, present: { _ in true })
        let permission = ReaderCloudSharing.Request(.translate, documentID: "article-a", revision: 2)
        func scope(_ revision: Int = 2) -> ReaderTextScope {
            .init(articleID: "article-a", contentVersion: revision, ownerKey: ReadingProjection.ownerKey(actor.owner))
        }
        let old = ReaderTextLease(scope: scope(), permission: permission, sharing: sharing)
        #expect(await sharing.authorize(permission))
        #expect(old.isValid(for: scope(), sharing: sharing))
        #expect(!old.isValid(for: scope(3), sharing: sharing))
        actor.owner = "account-2"
        #expect(await sharing.authorize(permission))
        #expect(!old.isValid(for: scope(), sharing: sharing))
        actor.owner = "account-1"
        #expect(await sharing.authorize(permission))
        let renewed = ReaderTextLease(scope: scope(), permission: permission, sharing: sharing)
        #expect(renewed.isValid(for: scope(), sharing: sharing))
        let staleCallback = Task { @MainActor in old.isValid(for: scope(), sharing: sharing) }
        #expect(await staleCallback.value == false)
        sharing.reset()
        #expect(!renewed.isValid(for: scope(), sharing: sharing))
    }
}
#endif
