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

    func isCJKDominantArticle(blocks: [ContentBlock]) -> Bool {
        if languageMode != .original && ReaderTypographyMetrics.isCJKLanguageCode(targetLanguage.rawValue) {
            return true
        }
        if ReaderTypographyMetrics.isCJKLanguageCode(detectedArticleLanguage) {
            return true
        }
        let sampleProse = blocks.lazy
            .filter { $0.blockType == "paragraph" || $0.blockType == "blockquote" || $0.blockType == "list_item" }
            .prefix(4)
            .map(\.plainText)
            .joined(separator: " ")
        return ReaderTypographyMetrics.isCJKDominant(sampleProse)
    }

    func readerStackBaseSpacing() -> CGFloat {
        CGFloat(ReaderTypographyMetrics.listItemSpacing(fontSize: store.appearance.fontSize))
    }

    func readerBlockSpacingMap(for blocks: [ContentBlock], stackBaseSpacing: CGFloat) -> [String: ReaderBlockSpacing] {
        ReaderTypographyMetrics.blockSpacingMap(
            blocks: blocks.map { ($0.locatorID, $0.blockType) },
            fontSize: store.appearance.fontSize,
            userLineSpacing: store.appearance.lineSpacing,
            isCJKDominant: isCJKDominantArticle(blocks: blocks),
            isBilingual: languageMode == .bilingual,
            stackBaseSpacing: Double(stackBaseSpacing)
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

    func handleReaderSheetDismiss() {
        if store.audioPlayer.isExpandedPlayerPresented {
            store.audioPlayer.isExpandedPlayerPresented = false
        }
        if let nextSheet = pendingSheetAfterDismiss {
            pendingSheetAfterDismiss = nil
            activeSheet = nextSheet
        }
    }

    var resolvedAuthorDisplayName: String {
        let mastheadTitle = ArticlePublicationMastheadView.resolvedTitle(for: liveItem)
        let publisher = mastheadTitle.isEmpty ? liveItem.effectivePublisherDisplayName : mastheadTitle
        if case .author(let name) = ReaderHeaderBylinePolicy.decide(
            rawAuthors: liveItem.authors,
            resolvedProfileDisplayName: cachedAuthorProfile?.displayName,
            isPersonalSiteProfile: cachedAuthorProfile?.isPersonalSite ?? false,
            publisherDisplayName: publisher,
            publisherDomain: liveItem.effectivePublisherDomain,
            showsPublicationMasthead: false
        ) {
            return name
        }
        return publisher
    }

    @ViewBuilder
    func readerAuthorDetailDestination() -> some View {
        AuthorDetailView(
            authorName: resolvedAuthorDisplayName,
            sourceDomain: liveItem.effectivePublisherDomain,
            sourceArticleURL: liveItem.canonicalURL,
            authorID: resolvedAuthorID,
            authorAvatarURL: resolvedAuthorAvatarURL?.absoluteString,
            store: store,
            onAvatarResolved: { resolvedURL in
                if cachedAuthorAvatarURL != resolvedURL {
                    cachedAuthorAvatarURL = resolvedURL
                    authorAvatarRefreshToken += 1
                }
                openTracker.recordAvatarResolution(
                    hasAvatarURL: true,
                    isCached: false,
                    isPersonalSite: cachedAuthorProfile?.isPersonalSite == true,
                    isOffline: store.isOfflineMode
                )
                refreshAuthorIdentityState()
            }
        )
    }

    @ViewBuilder
    func readerSheetContent(for sheet: ReaderActiveSheet, proxy: ScrollViewProxy) -> some View {
        switch sheet {
        case .folio(let selectedBlock, let selectedQuote, let initialPrompt):
            let effectiveFolioBlock = selectedBlock.map { block in
                (selectedQuote?.isEmpty == false)
                    ? ContentBlock(locatorID: block.locatorID, position: block.position, blockType: block.blockType, plainText: selectedQuote!, mediaRef: block.mediaRef)
                    : block
            }
            FolioSheetView(item: liveItem, store: store, selectedBlock: effectiveFolioBlock, initialPrompt: initialPrompt, onJumpToLocator: { jumpAndFlash(locatorID: $0, proxy: proxy) })
        case .audioPlayer:
            audioPlayerSheet(in: proxy)
        case .notebook:
            ArticleNotebookSheetView(item: liveItem, store: store, onJumpToLocator: { jumpAndFlash(locatorID: $0, proxy: proxy) })
        case .similar:
            SimilarArticlesSheet(
                seedTitle: liveItem.title,
                seedURL: liveItem.canonicalURL,
                candidates: similarCandidates,
                store: store,
                onOpen: { card in
                    activeSheet = nil
                    pushedReaderArticle = store.openDiscoverCardPreview(card, section: "related")
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        case .editTags:
            AddTagsSheetView(itemTitle: liveItem.title, existingTags: liveItem.tags, suggestedTags: store.allTags, onSave: { store.setTags($0, for: liveItem.id) })
        case .appearance:
            AppearanceSheetView(
                settings: $store.appearance,
                includesChineseScript: detectedArticleLanguage.hasPrefix("zh") || (languageMode != .original && targetLanguage == .zhHans),
                onActivateSearch: {
                    activeSheet = nil
                    Task { @MainActor in await Task.yield(); refreshFindSnapshot(); findController.requestPresentFindNavigator() }
                }
            )
        case .relatedNotes:
            relatedNotesSheetContent()
        case .annotationEditor(let block, let anchor, let selectedQuote):
            let existingAnnotation = ReaderAnnotationMatcher.matchingAnnotation(in: annotationsForBlock(itemID: liveItem.id, locatorID: block.locatorID), anchor: anchor, selectedQuote: selectedQuote)
            let activeText = selectedQuote.flatMap { $0.isEmpty ? nil : $0 }
                ?? existingAnnotation.flatMap { $0.quotedText.isEmpty ? nil : $0.quotedText }
                ?? activeDisplayText(for: block)
            let effectiveLanguage = anchor?.viewLanguage ?? (languageMode == .original ? detectedArticleLanguage : targetLanguage.rawValue)
            let effectiveTrack = anchor?.track ?? (languageMode == .fullTranslation ? .translation : .original)
            let effectiveVersion = anchor?.contentVersion ?? ArticleDocumentProjectionCache.shared.contentVersion(for: liveItem.articleID)
            BlockAnnotationEditorSheet(
                item: liveItem,
                block: block,
                quotedText: activeText,
                existing: existingAnnotation,
                viewLanguage: effectiveLanguage,
                onSave: { color, note in
                    let targetItem = ensurePersistedLibraryItem()
                    if let existing = existingAnnotation, existing.itemID == targetItem.id {
                        store.updateAnnotationNote(id: existing.id, noteBody: note); store.updateAnnotationColor(id: existing.id, color: color)
                    } else {
                        _ = store.upsertAnnotation(
                            item: targetItem,
                            locatorID: block.locatorID,
                            quotedText: activeText,
                            noteBody: note,
                            color: color,
                            viewLanguage: effectiveLanguage,
                            utf16Start: anchor?.utf16Start,
                            utf16Length: anchor?.utf16Length,
                            prefixContext: anchor?.prefixContext,
                            suffixContext: anchor?.suffixContext,
                            track: effectiveTrack,
                            contentVersion: effectiveVersion
                        )
                    }
                },
                onDelete: { if let existing = existingAnnotation { removeHighlightWithUndo(existing) } }
            )
        case .safari(let url):
            SafariFallbackView(url: url).ignoresSafeArea()
        }
    }

    @ViewBuilder
    func readerFullScreenMediaContent(for media: ReaderFullScreenMedia) -> some View {
        switch media {
        case .image(let imageURL, let refererURL):
            FullScreenImageViewer(url: imageURL, refererURL: refererURL, enableCustomSwipeToDismiss: false)
                .navigationTransition(.zoom(sourceID: "reader-img-\(imageURL.absoluteString)", in: mediaZoomNamespace))
        case .video:
            ReaderFullScreenMediaView(media: media)
        }
    }
}
