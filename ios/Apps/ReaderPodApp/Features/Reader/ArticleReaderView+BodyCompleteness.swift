import ReaderPodCore
import SwiftUI

extension ArticleReaderView {
    func resolvedBodyCompleteness(for item: LibraryItemViewModel, blocks: [ContentBlock]) -> BodyCompleteness {
        BodyCompletenessPolicy.resolveEffectiveCompleteness(
            stored: item.bodyCompleteness,
            accessState: item.accessState,
            importStatus: item.importStatus,
            blocks: blocks,
            savedVia: item.savedVia.rawValue
        )
    }

    var isAudioActiveOnThisArticle: Bool {
        store.audioPlayer.hasActiveSession && matchesAudioArticle(store.audioPlayer.activeItem)
    }

    var activeAudioLocatorID: String? {
        guard isAudioActiveOnThisArticle else { return nil }
        return resolvedAudioLocatorID(
            in: displayBlocks,
            aliases: ArticleDocumentProjectionCache.shared.locatorAliases(for: liveItem.articleID)
        )
    }

    func syncAudioFollowOverlayState(blocks precomputedBlocks: [ContentBlock]? = nil) {
        let blocks = precomputedBlocks ?? displayBlocks
        let aliases = ArticleDocumentProjectionCache.shared.locatorAliases(for: liveItem.articleID)
        let resolvedID = resolvedAudioLocatorID(in: blocks, aliases: aliases)
        let snapshot = ReaderAudioFollowPolicy.evaluate(
            isAudioActiveOnArticle: isAudioActiveOnThisArticle,
            activeLocatorID: resolvedID,
            orderedLocatorIDs: blocks.map(\.locatorID),
            visibleLocatorIDs: scrollMetrics.visibleLocatorIDs,
            hasReportedVisibility: scrollMetrics.hasReportedVisibility,
            centeredLocatorID: centeredBlockLocatorID ?? scrollMetrics.centeredLocatorID,
            followsAudioPlayback: followsAudioPlayback
        )
        audioFollowOverlayState.apply(snapshot)
    }

    func jumpToPlayingBlock(_ activeID: String, proxy: ScrollViewProxy) {
        followsAudioPlayback = true
        let isLongBlock = (displayBlocks.first(where: { $0.locatorID == activeID })?.plainText.count ?? 0) > 600
        withAnimation(.easeInOut(duration: 0.3)) {
            proxy.scrollTo(activeID, anchor: isLongBlock ? .top : .center)
        }
        syncAudioFollowOverlayState()
    }

    func prefetchUpcomingArticleImages(blocks precomputedBlocks: [ContentBlock]? = nil) {
        guard !store.isOfflineMode else { return }
        let blocks = precomputedBlocks ?? displayBlocks
        let currentItem = liveItem
        let heroVideo = ArticleHeroVideoDescriptor.resolve(for: currentItem)
        let heroBannerURL = heroVideo == nil ? ArticleEditorialMetadata.heroBannerURL(for: currentItem) : nil
        let requests = ImagePrefetchPlanner.articleLookaheadRequests(
            blocks: blocks,
            heroBannerURL: heroBannerURL,
            heroVideoPosterURL: heroVideo?.posterURL,
            canonicalURL: currentItem.canonicalURL,
            visibleLocatorIDs: scrollMetrics.visibleLocatorIDs
        )
        imagePrefetchCoordinator.schedule(requests: requests)
    }

    func handleHeadphoneHighlightNotification(_ notification: Notification) {
        guard isAudioActiveOnThisArticle,
              let locatorID = (notification.userInfo?["locatorID"] as? String) ?? activeAudioLocatorID else { return }
        if notification.userInfo?["alreadySaved"] as? Bool == true {
            showToast(icon: "highlighter", message: String(localized: "Highlighted spoken passage"))
            return
        }
        guard let block = displayBlocks.first(where: { $0.locatorID == locatorID }) else { return }
        let track: HighlightTrack = languageMode == .fullTranslation ? .translation : .original
        let trackText = track == .translation
            ? (LiveTranslationCache.shared.translatedText(for: block, targetLanguage: targetLanguage)
                ?? ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage))
            : block.plainText
        let quote = trackText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !quote.isEmpty else { return }
        let targetItem = ensurePersistedLibraryItem()
        let existing = store.annotation(for: targetItem.id, locatorID: block.locatorID)
        let anchor = HighlightAnchorResolver.makeAnchor(
            locatorID: block.locatorID,
            in: trackText,
            selectedUTF16Range: UTF16TextRange(location: 0, length: trackText.utf16.count),
            track: track,
            viewLanguage: track == .translation ? targetLanguage.rawValue : detectedArticleLanguage,
            contentVersion: ArticleDocumentProjectionCache.shared.contentVersion(for: targetItem.articleID)
        )
        if let anchor {
            _ = store.upsertAnchoredAnnotation(
                item: targetItem,
                anchor: anchor,
                noteBody: existing?.noteBody ?? "",
                color: existing?.color ?? .yellow,
                presentationStyle: existing?.presentationStyle ?? .highlight
            )
        }
        showToast(icon: "highlighter", message: String(localized: "Highlighted spoken passage"))
    }
}
