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

    func dismissFindAndKeyboardForNavigation() {
        findController.requestDismissFindNavigator()
        #if canImport(UIKit)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }

    func handleReaderSheetDismiss() {
        if store.audioPlayer.isExpandedPlayerPresented {
            store.audioPlayer.isExpandedPlayerPresented = false
        }
        if let nextSheet = pendingSheetAfterDismiss {
            pendingSheetAfterDismiss = nil
            activeSheet = nextSheet
        } else if let nextArticle = pendingPushArticleAfterDismiss {
            pendingPushArticleAfterDismiss = nil
            dismissFindAndKeyboardForNavigation()
            pushedReaderArticle = nextArticle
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
                    pendingPushArticleAfterDismiss = store.openDiscoverCardPreview(card, section: "related")
                    activeSheet = nil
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

    // MARK: - Top-Right Liquid Glass Toolbar Group & Article Actions

    @ViewBuilder
    func readerPlayButton(currentItem: LibraryItemViewModel, blocks: [ContentBlock]) -> some View {
        let isActiveOnArticle = isAudioActiveOnThisArticle
        let isOverDarkMasthead = !isScrolledPastMasthead && effectiveMastheadIsDarkSurface(for: currentItem)
        ReaderListenToolbarButton(
            isPlaying: isActiveOnArticle && store.audioPlayer.isPlaying,
            isBuffering: isActiveOnArticle && store.audioPlayer.isBuffering,
            isSessionActiveOnArticle: isActiveOnArticle,
            isDarkSurface: isOverDarkMasthead || effectiveThemeColorScheme == .dark
        ) {
            if isActiveOnArticle {
                store.audioPlayer.togglePlayPause()
            } else {
                let startLocator = currentItem.progressRatio >= 0.95
                    ? blocks.first?.locatorID
                    : (scrollMetrics.activeLocatorID ?? scrollMetrics.centeredLocatorID)
                startAudio(startingAt: startLocator, expandPlayer: false, blocks: blocks)
            }
        }
    }

    var isActivelyTranslatingThisArticle: Bool {
        languageMode != .original
            && LanguagePreferences.needsTranslation(from: detectedArticleLanguage, to: targetLanguage)
            && LiveTranslationCache.shared.isTranslating(articleID: liveItem.articleID, targetLanguage: targetLanguage)
    }

    func effectiveMastheadIsDarkSurface(for currentItem: LibraryItemViewModel) -> Bool {
        if let resolvedMastheadIsDarkSurface {
            return resolvedMastheadIsDarkSurface
        }
        return ArticlePublicationMastheadView.predictedIsDarkSurface(
            domain: currentItem.effectivePublisherDomain,
            sourceType: currentItem.sourceType,
            theme: theme,
            colorScheme: systemColorScheme
        )
    }

    var readerBookmarkButton: some View {
        Button {
            let wasAlreadyInLibrary = store.items.contains(where: { $0.id == liveItem.id })
            let saved = withAnimation(.snappy(duration: 0.2)) {
                let item = store.savePreviewItemToQueue(liveItem, suppressBanner: true)
                previewItem = item
                if matchesAudioArticle(store.audioPlayer.activeItem) { store.audioPlayer.activeItem = item }
                return item
            }
            showToast(
                icon: "bookmark.fill",
                message: String(localized: "Saved to Queue"),
                undoActionTitle: String(localized: "Undo"),
                undoKind: wasAlreadyInLibrary ? .restoreState : .removeSavedItem(saved.id)
            )
        } label: {
            Image(systemName: "bookmark")
                .font(.subheadline.weight(.medium))
        }
        .accessibilityLabel("Save to Queue")
    }

    func readerMoreMenuButton(
        currentItem: LibraryItemViewModel,
        blocks: [ContentBlock],
        isArticleMode: Bool
    ) -> some View {
        ReaderMoreOptionsMenu(
            canonicalURL: currentItem.canonicalURL,
            title: currentItem.title,
            isFavorite: currentItem.isFavorite,
            isPersistedInLibrary: store.items.contains(where: { $0.id == currentItem.id }),
            isArchived: currentItem.state == .archive,
            onAppearance: { activeSheet = .appearance },
            onFindInArticle: isArticleMode ? { refreshFindSnapshot(blocks: blocks); findController.requestPresentFindNavigator() } : nil,
            onNotebook: { activeSheet = .notebook },
            onViewOriginal: { presentWebView() },
            onToggleFavorite: {
                let targetItem = ensurePersistedLibraryItem()
                let willFavorite = !targetItem.isFavorite
                store.toggleFavorite(targetItem.id)
                showToast(icon: willFavorite ? "star.fill" : "star.slash", message: willFavorite ? String(localized: "Favorited") : String(localized: "Removed from Favorites"))
            },
            onEditTags: { activeSheet = .editTags },
            onToggleArchive: { archiveCurrentArticle() },
            onDelete: { isConfirmingDelete = true }
        )
    }

    var resolvedAuthorProfile: AuthorEntityProfile? { cachedAuthorProfile }
    var resolvedAuthorID: String? { liveItem.authorID ?? cachedAuthorProfile?.authorID }
    var resolvedAuthorAvatarURL: URL? {
        _ = authorAvatarRefreshToken
        return cachedAuthorAvatarURL
            ?? liveItem.authorAvatarURL.flatMap(URL.init(string:))
            ?? cachedAuthorProfile?.avatarURL.flatMap(URL.init(string:))
    }

    func refreshAuthorIdentityState() {
        let current = liveItem
        let effectiveDomain = current.effectivePublisherDomain
        let nextProfile = AuthorDirectory.profile(forAuthorID: current.authorID, authorName: current.effectiveBylineDisplay, domain: effectiveDomain)
        let rawName = current.effectiveBylineDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName: String = {
            if let profile = nextProfile, rawName.isEmpty || rawName.contains(".") || rawName.caseInsensitiveCompare(effectiveDomain) == .orderedSame { return profile.displayName }
            return rawName.isEmpty ? current.effectivePublisherDisplayName : rawName
        }()
        let nextID = current.authorID ?? nextProfile?.authorID
        let nextAvatar = [
            current.authorAvatarURL.flatMap(URL.init(string:)),
            nextProfile?.avatarURL.flatMap(URL.init(string:)),
            AuthorAvatarCache.url(authorID: nextID, itemID: current.id, authorName: displayName, domain: effectiveDomain)
        ].compactMap { $0 }.first { !LiveWebArticleExtractor.isWrapperAppIconURL($0) }
        if cachedAuthorProfile != nextProfile { cachedAuthorProfile = nextProfile }
        if let nextAvatar, cachedAuthorAvatarURL != nextAvatar {
            cachedAuthorAvatarURL = nextAvatar
            authorAvatarRefreshToken += 1
        }
    }

    func articleHeader(
        currentItem: LibraryItemViewModel,
        isPaywallHandoff: Bool,
        showsPublicationMasthead: Bool,
        mastheadTitle: String,
        isLoading: Bool = false
    ) -> some View {
        ArticleReaderHeaderView(
            item: currentItem, languageMode: languageMode, targetLanguage: targetLanguage,
            detectedArticleLanguage: detectedArticleLanguage, appearance: store.appearance,
            authorProfile: resolvedAuthorProfile, authorID: resolvedAuthorID,
            preResolvedAvatarURL: resolvedAuthorAvatarURL, formattedPublishDate: formattedPublishDate,
            showReadingTime: !isPaywallHandoff && currentItem.shouldDisplayReadingTime,
            showsPublicationMasthead: showsPublicationMasthead, mastheadPublicationTitle: mastheadTitle,
            isSummaryExpanded: isSummaryExpanded, isTranslating: isActivelyTranslatingThisArticle,
            isLoading: isLoading, onTapAuthor: { dismissFindAndKeyboardForNavigation(); isShowingAuthorDetail = true },
            onTapSummary: isPaywallHandoff ? nil : { withAnimation(.snappy(duration: 0.25)) { isSummaryExpanded.toggle() } },
            onToggleTranslate: isPaywallHandoff ? nil : { toggleOrStopTranslation() }
        )
    }

    func presentWebView() {
        guard let url = URL(string: liveItem.canonicalURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            showToast(icon: "exclamationmark.triangle", message: String(localized: "Original link unavailable"))
            return
        }
        activeSheet = .safari(url)
    }

    func ensurePersistedLibraryItem() -> LibraryItemViewModel {
        if store.items.contains(where: { $0.id == liveItem.id }) { return liveItem }
        let previousID = liveItem.id
        let saved = store.savePreviewItemToQueue(liveItem, suppressBanner: true)
        previewItem = saved
        if store.audioPlayer.activeItem?.id == previousID { store.audioPlayer.activeItem = saved }
        return saved
    }

    func archiveCurrentArticle() {
        let targetItem = ensurePersistedLibraryItem()
        let targetState: LibraryState = targetItem.state == .archive ? .queue : .archive
        store.moveItem(targetItem.id, to: targetState)
        showToast(
            icon: "archivebox.fill",
            message: targetState == .archive ? String(localized: "Archived") : String(localized: "Moved to Queue"),
            undoActionTitle: String(localized: "Undo"),
            undoKind: .restoreState
        )
    }

    func deleteCurrentArticle() {
        store.deleteItem(liveItem.id)
        dismiss()
    }

    func showToast(icon: String, message: String, undoActionTitle: String? = nil, undoKind: ReaderToastState.UndoKind? = nil) {
        let next = ReaderToastState(icon: icon, message: message, undoActionTitle: undoActionTitle, undoKind: undoKind)
        withAnimation(.snappy) { toastState = next }
        let dwellSeconds: Double = undoActionTitle != nil ? 5.0 : 2.4
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(dwellSeconds))
            if toastState == next { withAnimation(.snappy) { toastState = nil } }
        }
    }

    func removeHighlightWithUndo(_ annotation: ReaderAnnotation) {
        store.deleteAnnotation(id: annotation.id)
        showToast(icon: "trash", message: String(localized: "Highlight removed"), undoActionTitle: String(localized: "Undo"), undoKind: .restoreAnnotation(annotation))
    }

    func startAudio(startingAt locatorID: String?, expandPlayer: Bool, blocks precomputedBlocks: [ContentBlock]? = nil) {
        guard canRunProseFeature else { return }
        let blocks = precomputedBlocks ?? displayBlocks
        let effectiveLocator = (locatorID == nil && liveItem.progressRatio >= 0.95) ? blocks.first?.locatorID : locatorID
        let mode: AudioTrackMode = store.languagePreferences.ttsFollowsReadingLanguage
            ? (languageMode == .original ? .original : .translated) : store.audioPlayer.audioMode
        store.audioPlayer.startListening(item: liveItem, mode: mode, targetLanguage: targetLanguage, startingAtLocatorID: effectiveLocator)
        if expandPlayer {
            store.audioPlayer.isExpandedPlayerPresented = true
            activeSheet = .audioPlayer
        }
    }

    func jumpAndFlash(locatorID: String, proxy: ScrollViewProxy) {
        let blocks = displayBlocks
        if let targetIdx = blocks.firstIndex(where: { $0.locatorID == locatorID }), targetIdx >= 4 {
            scrollMetrics.scrollOffsetY = 64
            premeasurePrefixForAnchor(blocks: blocks, anchorIndex: targetIdx)
        }
        scrollMetrics.activeLocatorID = locatorID
        scrollMetrics.firstVisibleLocatorID = locatorID
        if isActivelyTranslatingThisArticle { firstVisibleBlockLocatorID = locatorID }
        if hasCompletedExtractionCheck, languageMode == .bilingual || languageMode == .fullTranslation {
            Task { await requestLiveTranslationsIfNeeded(blocks: blocks) }
        }
        citationFlashLocatorID = locatorID
        withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(locatorID, anchor: .center) }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(2000))
            if citationFlashLocatorID == locatorID { citationFlashLocatorID = nil }
        }
    }
}
