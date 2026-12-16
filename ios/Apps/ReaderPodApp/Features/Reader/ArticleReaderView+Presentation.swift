import ReaderPodCore
import SwiftUI

/// Read-only presentation shared by the reader, Find, and the audio controls.
extension ArticleReaderView {
    var canRunFullArticleFeatures: Bool { liveItem.accessState != .paywallPreview && canRunProseFeature }
    var canRunProseFeature: Bool {
        liveItem.accessState != .metadataOnly && liveItem.accessState != .fetchFailed && liveItem.accessState != .unsupportedFormat && displayBlocks.contains { !["image", "cover", "video", "divider"].contains($0.blockType) && !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate($0.plainText) }
    }

    var isAudioActiveOnThisArticle: Bool { store.audioPlayer.hasActiveSession && store.audioPlayer.activeItem?.id == liveItem.id }
    var activeAudioLocatorID: String? { isAudioActiveOnThisArticle ? store.audioPlayer.activeLocatorID : nil }
    var isScrolledAwayFromAudio: Bool {
        guard isAudioActiveOnThisArticle,
              let activeID = activeAudioLocatorID,
              scrollMetrics.viewportHeight > 0,
              displayBlocks.contains(where: { $0.locatorID == activeID }) else { return false }
        guard let midY = scrollMetrics.blockFrames[activeID]?.midY else { return true }
        return !(0..<Double(scrollMetrics.viewportHeight)).contains(midY)
    }
    var isActiveAudioAboveViewportCenter: Bool {
        guard let activeID = activeAudioLocatorID, let centeredID = centeredBlockLocatorID,
              let activeIdx = displayBlocks.firstIndex(where: { $0.locatorID == activeID }),
              let centeredIdx = displayBlocks.firstIndex(where: { $0.locatorID == centeredID }) else { return true }
        return activeIdx < centeredIdx
    }

    var hasQueuedPlaceholderBlock: Bool { liveItem.importStatus == "queued" || liveItem.blocks.contains { $0.plainText.hasPrefix("Queued for extraction") } }
    var hasFailedPlaceholderBlock: Bool { liveItem.importStatus == "failed" || liveItem.blocks.contains { $0.plainText.hasPrefix("Extraction failed") } }
    var hasPlaceholderOnlyBlocks: Bool { hasQueuedPlaceholderBlock || hasFailedPlaceholderBlock || (displayBlocks.count == 1 && displayBlocks.first?.locatorID == "blk_0001_summary") }

    var displayBlocks: [ContentBlock] {
        guard liveItem.accessState != .metadataOnly else { return [] }
        var enriched = ArticleEditorialMetadata.enrichedBlocks(for: liveItem)
            .filter { !$0.plainText.hasPrefix("Queued for extraction") }
        if let first = enriched.first,
           first.blockType == "heading",
           first.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(liveItem.title.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame {
            enriched.removeFirst()
        }
        if let heroVideoID = ArticleHeroVideoDescriptor.resolve(for: liveItem)?.locatorID {
            enriched.removeAll { $0.locatorID == heroVideoID }
        }
        // Avoid rendering the cover/hero image twice (only deduplicate against the actually rendered hero banner)
        if let heroURL = ArticleEditorialMetadata.heroBannerURL(for: liveItem)?.absoluteString,
           let dupIndex = enriched.firstIndex(where: { $0.blockType == "image" && $0.mediaRef == heroURL }) {
            enriched.remove(at: dupIndex)
        }
        return enriched
    }

    func activeDisplayText(for block: ContentBlock) -> String {
        let translated = LiveTranslationCache.shared.translatedText(for: block, targetLanguage: targetLanguage, scope: liveItem.textScope)
            ?? ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage)
        switch languageMode {
        case .original: return block.plainText
        case .fullTranslation: return translated
        case .bilingual:
            guard translated != block.plainText else { return block.plainText }
            return "\(block.plainText)\n\(translated)"
        }
    }
    var findSnapshotKey: String {
        let aid = liveItem.articleID.isEmpty ? liveItem.id : liveItem.articleID
        let ver = readerProjection.contentVersion(for: aid)
        let tCount = languageMode == .original ? 0 : LiveTranslationCache.shared.translations.count
        return "\(liveItem.textScope.namespace)|v\(ver)|b\(displayBlocks.count)|\(languageMode.rawValue)|\(targetLanguage.rawValue)|t\(tCount)"
    }

    var resolvedAuthorProfile: AuthorEntityProfile? { cachedAuthorProfile }
    var resolvedAuthorID: String? { liveItem.authorID ?? cachedAuthorProfile?.authorID }
    var resolvedAuthorAvatarURL: URL? {
        _ = authorAvatarRefreshToken
        return cachedAuthorAvatarURL
            ?? liveItem.authorAvatarURL.flatMap(URL.init(string:))
            ?? cachedAuthorProfile?.avatarURL.flatMap(URL.init(string:))
    }
    var resolvedAuthorDisplayName: String {
        let raw = liveItem.effectiveBylineDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
        let domain = liveItem.effectivePublisherDomain
        if let profile = cachedAuthorProfile, raw.isEmpty || raw.contains(".") || raw.caseInsensitiveCompare(domain) == .orderedSame { return profile.displayName }
        return raw.isEmpty ? liveItem.effectivePublisherDisplayName : raw
    }
}

extension ReaderScrollMetrics {
    func updateVisibleBlocks(_ blocks: [ContentBlock], visible visibleSet: Set<String>) -> Bool {
        let orderedVisible = blocks.filter { visibleSet.contains($0.locatorID) }
        guard !orderedVisible.isEmpty else { return false }
        let proseVisible = orderedVisible.filter {
            $0.blockType != "image" && $0.blockType != "video" && $0.blockType != "cover"
                && !$0.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let tracked = proseVisible.isEmpty ? orderedVisible : proseVisible
        let viewportH = Double(max(viewportHeight, 600))
        let step = viewportH / Double(tracked.count)
        var nextFrames: [String: ReaderBlockVerticalFrame] = Dictionary(minimumCapacity: tracked.count)
        for (idx, block) in tracked.enumerated() {
            let minY = Double(idx) * step + 1.0
            let maxY = min(viewportH - 1.0, minY + max(28.0, step - 2.0))
            nextFrames[block.locatorID] = ReaderBlockVerticalFrame(locatorID: block.locatorID, minY: minY, maxY: maxY)
        }
        guard nextFrames != blockFrames else { return false }
        blockFrames = nextFrames
        return true
    }
}

extension ArticleReaderView {
    /// A restored metadata-only item can resolve an anchor only once its body exists.
    func restoreAfterHydration(proxy: ScrollViewProxy) {
        guard !displayBlocks.isEmpty else { return }
        if let pending = store.pendingJumpLocatorID {
            store.pendingJumpLocatorID = nil
            if displayBlocks.contains(where: { $0.locatorID == pending }) {
                jumpAndFlash(locatorID: pending, proxy: proxy)
            }
        } else if let target = liveItem.progressLocatorID,
                  displayBlocks.contains(where: { $0.locatorID == target }) {
            proxy.scrollTo(target, anchor: .top)
        }
    }
}
