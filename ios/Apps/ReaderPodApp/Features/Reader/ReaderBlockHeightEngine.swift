import Foundation
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Fast, deterministic `@MainActor` pre-measurement & height-reservation engine for `ArticleReaderView`.
///
/// Eliminates the #1 SwiftUI `LazyVStack` reopen-scroll bug ("Exit -> Reopen -> First Swipe Jumps"):
/// when reopening an article mid-way (`savedLocator` at `savedIdx`), `LazyVStack` normally leaves
/// `blocks[0 ..< savedIdx]` unrealized with coarse estimates. By pre-measuring the above-viewport
/// prefix synchronously through the canonical `TextKit2ParagraphView.measureHeight` offscreen
/// TextKit 2 entrypoint (sharing `TextKit2LayoutCache.shared`) + `ImageAspectRatioCache`, every block row reserves its exact
/// deterministic height on Frame 0 and warms `TextKit2LayoutCache` in O(1) for subsequent layout.
@MainActor
final class ReaderBlockHeightEngine {
    static let shared = ReaderBlockHeightEngine()

    struct SnapshotKey: Hashable {
        let articleID: String
        let widthTenths: Int
        let appearanceLayoutKey: String
        let languageModeRaw: String
        let targetLanguageRaw: String
        let contentSizeCategory: String
    }

    private struct CachedSnapshot {
        var heightsByLocatorID: [String: CGFloat]
        var lastAccessedAt: TimeInterval
    }

    private static let maxCachedSnapshots = 32
    private var snapshots: [SnapshotKey: CachedSnapshot] = [:]

    init() {}

    static func activeContentSizeCategory() -> String {
        #if canImport(UIKit)
        let traitCategory = UITraitCollection.current.preferredContentSizeCategory
        return traitCategory != .unspecified
            ? traitCategory.rawValue
            : UIApplication.shared.preferredContentSizeCategory.rawValue
        #else
        return "default"
        #endif
    }

    static func columnWidth(
        forContainerWidth containerWidth: CGFloat,
        marginWidth: ReaderMarginWidth
    ) -> CGFloat {
        guard containerWidth.isFinite, containerWidth > 0 else {
            return defaultColumnWidth(marginWidth: marginWidth)
        }
        return max(200, min(740, containerWidth) - (marginWidth.horizontalPadding * 2))
    }

    static func defaultColumnWidth(marginWidth: ReaderMarginWidth) -> CGFloat {
        #if canImport(UIKit)
        let activeWidth: CGFloat = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?
            .screen.bounds.width
            ?? UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first?
                .screen.bounds.width
            ?? 393
        return max(200, min(740, activeWidth) - (marginWidth.horizontalPadding * 2))
        #else
        return max(200, 393 - (marginWidth.horizontalPadding * 2))
        #endif
    }

    static func makeSnapshotKey(
        articleID: String,
        contentWidth: CGFloat,
        appearance: ReaderAppearanceSettings,
        languageMode: ReaderLanguageMode,
        targetLanguage: SupportedLanguage
    ) -> SnapshotKey {
        let layoutKey = "\(appearance.fontFamily.rawValue)-\(appearance.chineseFontFamily.rawValue)-\(appearance.fontSize)-\(appearance.lineSpacing)-\(appearance.marginWidth.rawValue)"
        let safeWidth = contentWidth.isFinite ? max(1, contentWidth) : 350
        return SnapshotKey(
            articleID: articleID,
            widthTenths: Int((safeWidth * 10).rounded()),
            appearanceLayoutKey: layoutKey,
            languageModeRaw: languageMode.rawValue,
            targetLanguageRaw: targetLanguage.rawValue,
            contentSizeCategory: activeContentSizeCategory()
        )
    }

    func reservedHeights(for key: SnapshotKey) -> [String: CGFloat] {
        snapshots[key]?.heightsByLocatorID ?? [:]
    }

    func reservedHeight(for locatorID: String, key: SnapshotKey) -> CGFloat? {
        snapshots[key]?.heightsByLocatorID[locatorID]
    }

    func clearAll() {
        snapshots.removeAll()
    }

    /// Pre-measures `blocks[0 ..< min(blocks.count, prefixEndExclusive)]`, populates both the
    /// engine's per-article height cache and `TextKit2LayoutCache.shared`, and returns the
    /// deterministic `locatorID -> reservedHeight` map.
    @discardableResult
    func premeasurePrefix(
        articleID: String,
        blocks: [ContentBlock],
        prefixEndExclusive: Int,
        contentWidth: CGFloat,
        appearance: ReaderAppearanceSettings,
        languageMode: ReaderLanguageMode,
        targetLanguage: SupportedLanguage,
        systemColorScheme: ColorScheme,
        spacingByID: [String: ReaderBlockSpacing],
        translatedTextProvider: ((ContentBlock) -> String)? = nil,
        imageHeightProvider: ((URL, CGFloat, CGFloat) -> CGFloat?)? = nil
    ) -> [String: CGFloat] {
        guard !blocks.isEmpty, contentWidth.isFinite, contentWidth > 0 else { return [:] }
        let key = Self.makeSnapshotKey(
            articleID: articleID,
            contentWidth: contentWidth,
            appearance: appearance,
            languageMode: languageMode,
            targetLanguage: targetLanguage
        )
        let now = ProcessInfo.processInfo.systemUptime
        var existing = snapshots[key]?.heightsByLocatorID ?? [:]
        let limit = min(blocks.count, max(0, prefixEndExclusive))
        guard limit > 0 else {
            return existing
        }

        #if canImport(UIKit)
        let styleContext = ReaderParagraphStyleContext(appearance: appearance, systemColorScheme: systemColorScheme)
        let intraBilingualSpacing = CGFloat(
            ReaderTypographyMetrics.bilingualIntraBlockSpacing(fontSize: appearance.fontSize)
        )
        let fontSize = CGFloat(appearance.fontSize)
        let userLineSpacing = CGFloat(appearance.lineSpacing)

        for idx in 0..<limit {
            let block = blocks[idx]
            let spacing = spacingByID[block.locatorID] ?? .zero
            let extraVertical = CGFloat(spacing.top + spacing.bottom)
            let resolvedTranslation: String = {
                if let translatedTextProvider {
                    return translatedTextProvider(block)
                }
                if let live = LiveTranslationCache.shared.translatedText(for: block, targetLanguage: targetLanguage) {
                    return live
                }
                return ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage)
            }()

            if let measured = measureSingleBlock(
                block: block,
                translatedText: resolvedTranslation,
                contentWidth: contentWidth,
                appearance: appearance,
                languageMode: languageMode,
                fontSize: fontSize,
                userLineSpacing: userLineSpacing,
                intraBilingualSpacing: intraBilingualSpacing,
                styleContext: styleContext,
                imageHeightProvider: imageHeightProvider
            ), measured > 0 {
                existing[block.locatorID] = measured + extraVertical
            }
        }
        #endif

        snapshots[key] = CachedSnapshot(heightsByLocatorID: existing, lastAccessedAt: now)
        pruneIfNeeded()
        return existing
    }

    #if canImport(UIKit)
    private func measureSingleBlock(
        block: ContentBlock,
        translatedText: String,
        contentWidth: CGFloat,
        appearance: ReaderAppearanceSettings,
        languageMode: ReaderLanguageMode,
        fontSize: CGFloat,
        userLineSpacing: CGFloat,
        intraBilingualSpacing: CGFloat,
        styleContext: ReaderParagraphStyleContext,
        imageHeightProvider: ((URL, CGFloat, CGFloat) -> CGFloat?)?
    ) -> CGFloat? {
        let displayText = languageMode == .fullTranslation ? translatedText : block.plainText
        let showsTranslationAsPrimary = languageMode == .fullTranslation && displayText != block.plainText
        let primarySpans: [RichSpan] = showsTranslationAsPrimary ? [] : (block.richSpans ?? [])
        let hasBilingualTrack = languageMode == .bilingual
            && block.blockType != "code"
            && block.blockType != "formula"
            && block.blockType != "divider"
            && block.blockType != "cover"
            && block.blockType != "image"
            && block.blockType != "video"
            && block.blockType != "tweet"
            && translatedText != block.plainText

        switch block.blockType {
        case "cover":
            return 0
        case "divider":
            return 13
        case "video":
            return 220
        case "image":
            guard let mediaRef = block.mediaRef,
                  let url = URL(string: mediaRef),
                  let imageHeight = imageHeightProvider?(url, contentWidth, 460),
                  imageHeight > 0 else {
                return nil
            }
            let captionExtra: CGFloat = displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0 : 22
            return imageHeight + captionExtra

        case "blockquote", "quote":
            let primaryWidth = max(1, contentWidth - 15)
            let primaryHeight = measureProseTrack(
                text: displayText,
                width: primaryWidth,
                font: styleContext.italicFont,
                isTranslationScale: showsTranslationAsPrimary,
                role: .blockquote,
                richSpans: primarySpans,
                appearance: appearance,
                fontSize: fontSize,
                userLineSpacing: userLineSpacing,
                styleContext: styleContext
            )
            var total = primaryHeight + 8
            if hasBilingualTrack {
                let secondaryWidth = max(1, contentWidth - 10)
                let secondaryHeight = measureProseTrack(
                    text: translatedText,
                    width: secondaryWidth,
                    font: styleContext.italicFont,
                    isTranslationScale: true,
                    isBilingualSecondaryTrack: true,
                    role: .blockquote,
                    richSpans: [],
                    appearance: appearance,
                    fontSize: fontSize,
                    userLineSpacing: userLineSpacing,
                    styleContext: styleContext
                )
                total += intraBilingualSpacing + secondaryHeight
            }
            return total

        case "list_item":
            let indentLevel = min(max(0, (block.level ?? 1) - 1), 4)
            let leadingIndent = CGFloat(indentLevel) * DesignTokens.Spacing.lg
            let primaryWidth = max(1, contentWidth - leadingIndent - 16)
            let primaryHeight = measureProseTrack(
                text: displayText,
                width: primaryWidth,
                font: styleContext.bodyFont,
                isTranslationScale: showsTranslationAsPrimary,
                role: .listItem,
                richSpans: primarySpans,
                appearance: appearance,
                fontSize: fontSize,
                userLineSpacing: userLineSpacing,
                styleContext: styleContext
            )
            var total = primaryHeight
            if hasBilingualTrack {
                let bilingualLeading = DesignTokens.Spacing.lg * CGFloat(indentLevel + 1)
                let secondaryWidth = max(1, contentWidth - bilingualLeading - 10)
                let secondaryHeight = measureProseTrack(
                    text: translatedText,
                    width: secondaryWidth,
                    font: styleContext.bodyFont,
                    isTranslationScale: true,
                    isBilingualSecondaryTrack: true,
                    role: .listItem,
                    richSpans: [],
                    appearance: appearance,
                    fontSize: fontSize,
                    userLineSpacing: userLineSpacing,
                    styleContext: styleContext
                )
                total += intraBilingualSpacing + secondaryHeight
            }
            return total

        case "paragraph":
            let primaryHeight = measureProseTrack(
                text: displayText,
                width: contentWidth,
                font: styleContext.bodyFont,
                isTranslationScale: showsTranslationAsPrimary,
                role: .prose,
                richSpans: primarySpans,
                appearance: appearance,
                fontSize: fontSize,
                userLineSpacing: userLineSpacing,
                styleContext: styleContext
            )
            var total = primaryHeight
            if hasBilingualTrack {
                let secondaryWidth = max(1, contentWidth - 10)
                let secondaryHeight = measureProseTrack(
                    text: translatedText,
                    width: secondaryWidth,
                    font: styleContext.bodyFont,
                    isTranslationScale: true,
                    isBilingualSecondaryTrack: true,
                    role: .prose,
                    richSpans: [],
                    appearance: appearance,
                    fontSize: fontSize,
                    userLineSpacing: userLineSpacing,
                    styleContext: styleContext
                )
                total += intraBilingualSpacing + secondaryHeight
            }
            return total

        case "heading", "code", "table", "formula", "tweet":
            // Complex / SwiftUI-native blocks: avoid over-reserving height that could create whitespace.
            return nil

        default:
            let primaryHeight = measureProseTrack(
                text: displayText,
                width: contentWidth,
                font: styleContext.bodyFont,
                isTranslationScale: showsTranslationAsPrimary,
                role: .prose,
                richSpans: primarySpans,
                appearance: appearance,
                fontSize: fontSize,
                userLineSpacing: userLineSpacing,
                styleContext: styleContext
            )
            var total = primaryHeight
            if hasBilingualTrack {
                let secondaryWidth = max(1, contentWidth - 10)
                let secondaryHeight = measureProseTrack(
                    text: translatedText,
                    width: secondaryWidth,
                    font: styleContext.bodyFont,
                    isTranslationScale: true,
                    isBilingualSecondaryTrack: true,
                    role: .prose,
                    richSpans: [],
                    appearance: appearance,
                    fontSize: fontSize,
                    userLineSpacing: userLineSpacing,
                    styleContext: styleContext
                )
                total += intraBilingualSpacing + secondaryHeight
            }
            return total
        }
    }

    /// Delegates to the canonical `TextKit2ParagraphView.measureHeight(...)` entrypoint so the
    /// pre-measured height is byte-for-byte the same metrics key, attributed string, and pure
    /// TextKit 2 measurement the live `UITextView` uses in `sizeThatFits` (single source of truth).
    private func measureProseTrack(
        text: String,
        width: CGFloat,
        font: UIFont,
        isTranslationScale: Bool,
        isBilingualSecondaryTrack: Bool = false,
        role: ReaderParagraphRole,
        richSpans: [RichSpan],
        appearance: ReaderAppearanceSettings,
        fontSize: CGFloat,
        userLineSpacing: CGFloat,
        styleContext: ReaderParagraphStyleContext
    ) -> CGFloat {
        guard !text.isEmpty, width.isFinite, width > 0 else { return 0 }
        let hasCJK = ScriptFontRunDetector.containsCJK(text)
        let cjkFont: UIFont? = {
            guard appearance.fontFamily.isLatinScript && hasCJK else { return nil }
            return isTranslationScale ? styleContext.cjkTranslationFont : styleContext.cjkBodyFont
        }()
        return TextKit2ParagraphView.measureHeight(
            text: text,
            font: font,
            cjkFont: cjkFont,
            lineSpacing: userLineSpacing,
            primaryColor: isBilingualSecondaryTrack ? styleContext.translationUIColor : styleContext.primaryUIColor,
            paragraphRole: role,
            richSpans: richSpans,
            width: width
        )
    }
    #endif

    private func pruneIfNeeded() {
        guard snapshots.count > Self.maxCachedSnapshots else { return }
        let kept = snapshots.sorted { $0.value.lastAccessedAt > $1.value.lastAccessedAt }
            .prefix(Self.maxCachedSnapshots)
        snapshots = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }
}

#if DEBUG
@MainActor
enum ReaderContinuityAcceptanceSeed {
    static let itemID = "item-acceptance-continuity-reopen"
    static let articleID = "art-acceptance-continuity-reopen"
    static let title = "Long-Form Zero-Jump Continuity Field Study"
    static let blockCount = 40

    static func makeSeedItem(state: LibraryState = .queue) -> LibraryItemViewModel {
        let blocks: [ContentBlock] = (0..<blockCount).map { idx in
            let tag = String(format: "[P%02d]", idx)
            let text = "\(tag) Careful reading software must preserve your exact place when you leave mid-essay and return later. "
                + "Every unrendered paragraph above the viewport carries real typographic height across Latin and Chinese runs, "
                + "and deterministic TextKit 2 pre-measurement prevents SwiftUI LazyVStack from lurching on the first touch."
            return ContentBlock(
                locatorID: String(format: "blk_cont_%02d", idx),
                position: idx,
                blockType: "paragraph",
                plainText: text
            )
        }
        return LibraryItemViewModel(
            id: itemID,
            articleID: articleID,
            sourceType: .web,
            canonicalURL: "https://readerpod.app/articles/continuity-reopen-acceptance",
            sourceDomain: "readerpod.app",
            title: title,
            authors: ["ReaderPod Engineering"],
            summary: "Multi-screen deterministic continuity acceptance article for exit-reopen-first-swipe testing.",
            state: state,
            queueOrder: 1,
            isPinned: false,
            isFavorite: false,
            tags: ["reading"],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 16,
            publishedAt: Date(timeIntervalSince1970: 1_760_000_000),
            savedAt: Date(timeIntervalSince1970: 1_760_000_000),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: blocks,
            transcriptMetadata: nil,
            transcriptSegments: [],
            bodyCompleteness: .full
        )
    }

    @discardableResult
    static func prepareFreshLaunch(in store: ReaderPodAppStore, state: LibraryState = .queue) -> LibraryItemViewModel {
        let seed = makeSeedItem(state: state)
        store.items.removeAll { $0.id == itemID }
        store.items.insert(seed, at: 0)
        store.persistImportedItem(seed, includeContent: true)
        store.setReadStatus(itemID: itemID, isRead: false)
        store.languagePreferences.preferredReadLanguage = .zhHans
        store.saveArticleLanguageMode(.original, targetLanguage: .zhHans, for: seed)
        for idx in 0..<blockCount {
            let locatorID = String(format: "blk_cont_%02d", idx)
            let tag = String(format: "[Z%02d]", idx)
            let zh = "\(tag) 优秀的阅读器应当在你离开文章再重新打开时精准保持当前位置，并在首次滑动时避免视口上方的未测量段落导致剧烈跳动。通过预先测量文本高度并锁定初始滚动位置，双语长文阅读体验可以始终保持平滑稳定。"
            LiveTranslationCache.shared.commitTranslationForTesting(
                locatorID: locatorID,
                text: zh,
                targetLanguage: .zhHans,
                articleID: articleID
            )
        }
        return store.items.first(where: { $0.id == itemID }) ?? seed
    }
}

struct ReaderContinuityAcceptanceHostView: View {
    @Bindable var store: ReaderPodAppStore
    @State private var isArticleOpen: Bool = false
    @State private var hasPrepared: Bool = false

    var body: some View {
        NavigationStack {
            VStack(spacing: DesignTokens.Spacing.lg) {
                Text(verbatim: "Continuity Harness")
                    .font(.headline)
                Button {
                    isArticleOpen = true
                } label: {
                    Text(verbatim: "Open Continuity Article")
                        .font(.body.weight(.semibold))
                        .frame(minWidth: 220, minHeight: 48)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("continuity.openArticle")
            }
            .navigationTitle("Queue")
            .navigationDestination(isPresented: $isArticleOpen) {
                if let item = store.items.first(where: { $0.id == ReaderContinuityAcceptanceSeed.itemID }) {
                    ArticleReaderView(item: item, store: store)
                }
            }
        }
        .onAppear {
            guard !hasPrepared else { return }
            hasPrepared = true
            _ = ReaderContinuityAcceptanceSeed.prepareFreshLaunch(in: store)
        }
    }
}

struct ReaderToolbarTranslateAcceptanceHostView: View {
    @Bindable var store: ReaderPodAppStore
    let mode: String
    @State private var isArticleOpen: Bool = false
    @State private var hasPrepared: Bool = false

    private var initialLibraryState: LibraryState {
        mode == "saved_pushed" ? .queue : .inbox
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: DesignTokens.Spacing.lg) {
                Text(verbatim: "Reader Toolbar Translate Acceptance (\(mode))")
                    .font(.headline)
                Button {
                    isArticleOpen = true
                } label: {
                    Text(verbatim: "Open Article")
                        .font(.body.weight(.semibold))
                        .frame(minWidth: 220, minHeight: 48)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("reader.translateAcceptance.openArticle")
            }
            .navigationTitle("Discover")
            .navigationDestination(isPresented: $isArticleOpen) {
                if let item = store.items.first(where: { $0.id == ReaderContinuityAcceptanceSeed.itemID }) {
                    ArticleReaderView(item: item, store: store)
                        .task {
                            guard mode == "bookmark_then_translate" else { return }
                            try? await Task.sleep(for: .milliseconds(350))
                            let full = ReaderContinuityAcceptanceSeed.makeSeedItem(state: .inbox)
                            if let idx = store.items.firstIndex(where: { $0.id == ReaderContinuityAcceptanceSeed.itemID }) {
                                store.items[idx] = full
                            }
                        }
                }
            }
        }
        .onAppear {
            guard !hasPrepared else { return }
            hasPrepared = true
            _ = ReaderContinuityAcceptanceSeed.prepareFreshLaunch(in: store, state: initialLibraryState)
            if mode == "bookmark_then_translate" {
                // Simulate an unsaved article where Save-to-Queue mounts first (`isAwaitingExtraction == false`,
                // `canRunFull == false`) before prose finishes loading and Translate inserts ahead of Bookmark.
                if let idx = store.items.firstIndex(where: { $0.id == ReaderContinuityAcceptanceSeed.itemID }) {
                    var pendingProse = store.items[idx]
                    pendingProse.importStatus = "ready"
                    pendingProse.bodyCompleteness = .full
                    pendingProse.blocks = [
                        ContentBlock(
                            locatorID: "blk_div_0",
                            position: 0,
                            blockType: "divider",
                            plainText: ""
                        )
                    ]
                    store.items[idx] = pendingProse
                }
            }
        }
    }
}
#endif
