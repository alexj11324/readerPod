import Foundation

// MARK: - Canonical Body Completeness & Atomic Reader Publication Contract (Issue #49)

/// Explicitly separates document body completeness from access entitlement (`AccessState`)
/// and import lifecycle (`ImportStatus`).
public enum BodyCompleteness: String, Codable, CaseIterable, Sendable, Hashable {
    case full
    case summaryOnly = "summary_only"
    case partial
    case empty
    case unknown

    /// True ONLY when the body has been verified complete and safe for completion tracking,
    /// full reading-time estimates, and full-article search.
    public var isVerifiedFull: Bool {
        self == .full
    }
}

/// Deterministic action when opening an item in `ArticleReaderView`.
public enum ReaderOpenAction: String, Equatable, Sendable {
    /// Verified authorized/public full local cache — render immediately (zero refetch).
    case renderCachedFull
    /// Verified full feed body — render immediately (zero refetch).
    case renderVerifiedFullFeed
    /// Summary-only, partial, empty, or unknown body — show title + stable skeleton (`Loading article…`)
    /// and perform single-flight foreground full extraction -> quality gate -> atomic publish.
    case showSkeletonAndFetchFull
    /// Legitimate paywall preview handoff (never bypasses publisher access controls).
    case showPaywallHandoff
    /// Honest failure / unsupported format state with explicit retry & open-original options.
    case showHonestError
}

/// Result of validating an incoming document update against an existing cached/displayed document.
public struct BodyUpdateDecision: Equatable, Sendable {
    public let shouldPublish: Bool
    public let blockedShorterOverwrite: Bool
    public let isUnexpectedReplacement: Bool
    public let nextCompleteness: BodyCompleteness
    public let nextContentVersion: Int

    public init(
        shouldPublish: Bool,
        blockedShorterOverwrite: Bool,
        isUnexpectedReplacement: Bool,
        nextCompleteness: BodyCompleteness,
        nextContentVersion: Int
    ) {
        self.shouldPublish = shouldPublish
        self.blockedShorterOverwrite = blockedShorterOverwrite
        self.isUnexpectedReplacement = isUnexpectedReplacement
        self.nextCompleteness = nextCompleteness
        self.nextContentVersion = nextContentVersion
    }
}

/// Pure, signal-driven policy engine enforcing Issue #49 body completeness invariants
/// across Edge feeds, Django sync, GRDB persistence, `ReaderPodAppStore`, and `ArticleReaderView`.
public enum BodyCompletenessPolicy {
    /// Detects explicit truncation markers (ellipsis, `查看全文`, `阅读全文`, `Read more`, `Continue reading`)
    /// matching Edge `infra/workers/feed-parser.ts` and Django `backend/apps/ingestion/service.py`.
    public static func hasTruncationSignal(rawHTML: String?, plainText: String) -> Bool {
        let trimmedText = plainText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return false }

        let suffixRegex = #/(?:\.\.\.|…|\[\.\.\.\]|\[…\]|\s*(?:查看全文|阅读全文|阅读原文|继续阅读|read\s+more|continue\s+reading|view\s+full\s+(?:post|article)|keep\s+reading)\s*[»›→]*)\s*$/#.ignoresCase()
        if trimmedText.firstMatch(of: suffixRegex) != nil {
            return true
        }

        if let rawHTML {
            let trimmedHTML = rawHTML.trimmingCharacters(in: .whitespacesAndNewlines)
            let linkRegex = #/<a\b[^>]*>\s*(?:查看全文|阅读全文|阅读原文|继续阅读|read\s+more|continue\s+reading|view\s+full\s+(?:post|article)|keep\s+reading)\s*[»›→]*\s*<\/a>\s*(?:<\/(?:p|div|span)>\s*)*$/#.ignoresCase()
            if trimmedHTML.firstMatch(of: linkRegex) != nil {
                return true
            }
        }
        return false
    }

    /// Determines whether an RSS 2.0 `<description>` carries a full, non-truncated HTML body
    /// when `<content:encoded>` is absent (exact 3-stack parity with Edge `feed-parser.ts`
    /// and Django `backend/apps/ingestion/service.py`).
    public static func shouldPromoteRSSDescription(
        summaryHTML: String?,
        summaryText: String?
    ) -> Bool {
        guard let summaryHTML else { return false }
        let trimmedHTML = summaryHTML.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedText = (summaryText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHTML.isEmpty, !trimmedText.isEmpty else { return false }
        guard !hasTruncationSignal(rawHTML: trimmedHTML, plainText: trimmedText) else { return false }
        if trimmedText.count >= 240 {
            return true
        }
        if trimmedText.count >= 120 {
            let richBlockTagRegex = #/<(?:p|img|h[1-6]|figure|blockquote|ul|ol|pre)\b/#.ignoresCase()
            if trimmedHTML.matches(of: richBlockTagRegex).count >= 2 {
                return true
            }
        }
        return false
    }

    /// Classifies an RSS/Atom/JSON Feed entry's body completeness without trusting non-empty blocks
    /// or truncated `content:encoded` fields as full articles.
    public static func classifyFeedEntry(
        contentHTML: String?,
        contentText: String?,
        summaryText: String?
    ) -> BodyCompleteness {
        let cText = (contentText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let sText = (summaryText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        if !cText.isEmpty && hasTruncationSignal(rawHTML: contentHTML, plainText: cText) {
            return cText.count >= 240 ? .partial : .summaryOnly
        }
        if cText.count >= 120 && cText.count >= sText.count {
            return .full
        }
        if !cText.isEmpty && sText.isEmpty {
            return cText.count >= 60 ? .partial : .summaryOnly
        }
        if !sText.isEmpty {
            return .summaryOnly
        }
        return .empty
    }

    /// Decides what `ArticleReaderView` should render on open (Issue #49 & Issue #7 Reader Open Contract).
    public static func decideReaderOpenAction(
        accessState: AccessState,
        bodyCompleteness: BodyCompleteness,
        importStatus: String,
        proseBlockCount: Int,
        isTranscriptOrMedia: Bool,
        isFromVerifiedFullFeed: Bool = false,
        transcriptSegmentCount: Int = 0
    ) -> ReaderOpenAction {
        if isTranscriptOrMedia {
            let hasReusableContent =
                TranscriptReusePolicy.hasCompletedTranscript(segmentCount: transcriptSegmentCount)
                || proseBlockCount > 0
            return hasReusableContent ? .renderCachedFull : .showSkeletonAndFetchFull
        }
        if accessState == .paywallPreview {
            return .showPaywallHandoff
        }
        if accessState == .unsupportedFormat || (accessState == .fetchFailed && proseBlockCount == 0) {
            return .showHonestError
        }
        if bodyCompleteness == .full && proseBlockCount > 0 {
            return isFromVerifiedFullFeed ? .renderVerifiedFullFeed : .renderCachedFull
        }
        if importStatus == "failed" && proseBlockCount == 0 {
            return .showHonestError
        }
        return .showSkeletonAndFetchFull
    }

    /// Evaluates whether an incoming extraction/feed result may replace the currently stored/displayed body.
    ///
    /// Guarantees:
    /// 1. NEVER overwrites an existing verified `.full` cache with a shorter or lower-completeness payload.
    /// 2. Flags `isUnexpectedReplacement` if an already-rendered non-placeholder body is swapped mid-read.
    /// 3. Monotonically increments `contentVersion` when publishing new content.
    public static func evaluateUpdate(
        currentCompleteness: BodyCompleteness,
        currentBlockCount: Int,
        currentCharCount: Int,
        currentContentVersion: Int,
        hasRenderedNonPlaceholderBody: Bool,
        incomingCompleteness: BodyCompleteness,
        incomingBlockCount: Int,
        incomingCharCount: Int,
        incomingIsPaywall: Bool
    ) -> BodyUpdateDecision {
        let baseVersion = max(1, currentContentVersion)

        // Never allow a shorter/incomplete fetch to overwrite an existing verified full cache
        if currentCompleteness == .full && currentCharCount >= 200 && !incomingIsPaywall {
            let isDowngrade = incomingCompleteness != .full
            let isSignificantlyShorter = incomingCharCount < Int(Double(currentCharCount) * 0.70)
            if isDowngrade || isSignificantlyShorter || incomingBlockCount == 0 {
                return BodyUpdateDecision(
                    shouldPublish: false,
                    blockedShorterOverwrite: true,
                    isUnexpectedReplacement: false,
                    nextCompleteness: currentCompleteness,
                    nextContentVersion: baseVersion
                )
            }
        }

        guard incomingBlockCount > 0 || incomingIsPaywall else {
            return BodyUpdateDecision(
                shouldPublish: false,
                blockedShorterOverwrite: false,
                isUnexpectedReplacement: false,
                nextCompleteness: currentCompleteness,
                nextContentVersion: baseVersion
            )
        }

        let unexpectedSwap = hasRenderedNonPlaceholderBody
            && currentBlockCount > 0
            && (currentCompleteness != incomingCompleteness || abs(incomingBlockCount - currentBlockCount) >= 3)

        let resolvedCompleteness: BodyCompleteness = incomingIsPaywall ? .partial : incomingCompleteness
        return BodyUpdateDecision(
            shouldPublish: true,
            blockedShorterOverwrite: false,
            isUnexpectedReplacement: unexpectedSwap,
            nextCompleteness: resolvedCompleteness,
            nextContentVersion: baseVersion + 1
        )
    }

    /// Completion (`progressRatio >= 0.95`), auto-archive, and full reading-time estimates
    /// MUST remain disabled until `bodyCompleteness == .full` (or verified transcript media).
    public static func canRecordCompletionOrAutoArchive(
        bodyCompleteness: BodyCompleteness,
        accessState: AccessState,
        isTranscriptItem: Bool
    ) -> Bool {
        if isTranscriptItem {
            return true
        }
        guard accessState == .publicFull || accessState == .authorizedFull else {
            return false
        }
        return bodyCompleteness == .full
    }

    /// Resolves a stored completeness value, applying the conservative legacy-row migration
    /// only when older persisted data did not yet record an explicit completeness state.
    public static func resolveEffectiveCompleteness(
        stored: BodyCompleteness,
        accessState: AccessState,
        importStatus: String,
        blocks: [ContentBlock],
        savedVia: String = ""
    ) -> BodyCompleteness {
        guard stored == .unknown else { return stored }
        return inferLegacyCompleteness(
            accessState: accessState,
            importStatus: importStatus,
            blocks: blocks,
            savedVia: savedVia
        )
    }

    /// Conservative forward-migration helper for legacy GRDB rows persisted before `v7_body_completeness`.
    public static func inferLegacyCompleteness(
        accessState: AccessState,
        importStatus: String,
        blocks: [ContentBlock],
        savedVia: String = ""
    ) -> BodyCompleteness {
        if accessState == .fetchFailed || accessState == .unsupportedFormat {
            return .empty
        }
        if accessState == .paywallPreview || accessState == .partialExtraction {
            return .partial
        }
        let nonMediaBlocks = blocks.filter {
            $0.blockType != "image" && $0.blockType != "video" && $0.blockType != "cover"
                && !$0.plainText.hasPrefix("Queued for extraction")
                && !$0.plainText.hasPrefix("Extraction failed")
        }
        guard !nonMediaBlocks.isEmpty else {
            return (importStatus == "queued" || importStatus == "failed") ? .empty : .unknown
        }
        if nonMediaBlocks.count == 1 && nonMediaBlocks[0].locatorID == "blk_0001_summary" {
            return .summaryOnly
        }
        let combinedText = nonMediaBlocks.map(\.plainText).joined(separator: "\n")
        if hasTruncationSignal(rawHTML: nil, plainText: combinedText) {
            return combinedText.count >= 240 ? .partial : .summaryOnly
        }
        // Legacy RSS items stored with only 1-2 short summary blocks must be re-verified as summary_only
        if savedVia == SavedVia.rss.rawValue && (nonMediaBlocks.count <= 2 || combinedText.count < 320) {
            return .summaryOnly
        }
        if importStatus == "ready" && (nonMediaBlocks.count >= 3 || combinedText.count >= 400) {
            return .full
        }
        if nonMediaBlocks.count == 1 && combinedText.count < 240 {
            return .summaryOnly
        }
        return importStatus == "ready" ? .full : .unknown
    }
}

// MARK: - Access State Banner Fail-Closed Policy

/// Fail-closed visual classification for `AccessStateBannerView`.
/// By omitting `.publicFull` / `.authorizedFull` from this enum, it is compile-time impossible
/// for an error or incomplete-extraction banner to render a green `"Full Text Available"` shield.
public enum AccessStateBannerKind: String, Equatable, Sendable, CaseIterable {
    case paywallPreview
    case partialExtraction
    case fetchFailed
    case unsupportedFormat
}

public enum AccessStateBannerPolicy {
    public static func resolvedKind(
        accessState: AccessState,
        importStatus: String
    ) -> AccessStateBannerKind {
        switch accessState {
        case .paywallPreview:
            return .paywallPreview
        case .partialExtraction:
            return .partialExtraction
        case .fetchFailed:
            return .fetchFailed
        case .unsupportedFormat:
            return .unsupportedFormat
        case .publicFull, .authorizedFull:
            return importStatus == "failed" ? .fetchFailed : .partialExtraction
        }
    }

    /// Surfaces localized human-readable failure reasons inside the banner while suppressing
    /// internal machine codes (e.g. `"fetch_failed"`, `"http200_incomplete"`).
    public static func displayableFallbackReason(_ rawReason: String?) -> String? {
        guard let trimmed = rawReason?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        let isMachineCode = !trimmed.contains(where: \.isWhitespace)
            && trimmed.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-" || $0 == "."
            }
        return isMachineCode ? nil : trimmed
    }
}
