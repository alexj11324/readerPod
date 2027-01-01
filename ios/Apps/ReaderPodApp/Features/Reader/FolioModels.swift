import Foundation
import ReaderPodCore
import SwiftUI

// MARK: - 005 Folio AI Models & Citation Grounding Gate

public enum FolioEvidenceKind: String, Sendable {
    case inArticle = "in_article"
    case externalRetrieval = "external_retrieval"
    case generalContext = "general_context"

    public var badgeLabel: String {
        switch self {
        case .inArticle: return String(localized: "In-Article Evidence")
        case .externalRetrieval: return String(localized: "External Context")
        case .generalContext: return String(localized: "General Context")
        }
    }

    public var iconName: String {
        switch self {
        case .inArticle: return "doc.text.magnifyingglass"
        case .externalRetrieval: return "globe"
        case .generalContext: return "lightbulb"
        }
    }
}

public struct FolioCitation: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { "\(index)-\(locatorID)" }
    public let index: Int
    public let locatorID: String
    public let quotedSnippet: String
    public let verified: Bool
}

public struct FolioExternalSource: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let domain: String
    public let url: String
    public let disclaimer: String

    public init(
        id: String = UUID().uuidString,
        title: String,
        domain: String,
        url: String,
        disclaimer: String = String(localized: "External background — not stated in the article.")
    ) {
        self.id = id
        self.title = title
        self.domain = domain
        self.url = url
        self.disclaimer = disclaimer
    }
}

public struct FolioMessage: Identifiable, Equatable, Sendable {
    public let id: String
    public let isUser: Bool
    public let text: String
    public let selectedQuote: String?
    public let evidenceKind: FolioEvidenceKind
    public let citations: [FolioCitation]
    public let externalSources: [FolioExternalSource]
    public let suggestedFollowUps: [String]
    public let strippedCitationCount: Int
    public let isOnDeviceFallback: Bool
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString,
        isUser: Bool,
        text: String,
        selectedQuote: String? = nil,
        evidenceKind: FolioEvidenceKind = .inArticle,
        citations: [FolioCitation] = [],
        externalSources: [FolioExternalSource] = [],
        suggestedFollowUps: [String] = [],
        strippedCitationCount: Int = 0,
        isOnDeviceFallback: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.isUser = isUser
        self.text = text
        self.selectedQuote = selectedQuote
        self.evidenceKind = evidenceKind
        self.citations = citations
        self.externalSources = externalSources
        self.suggestedFollowUps = suggestedFollowUps
        self.strippedCitationCount = strippedCitationCount
        self.isOnDeviceFallback = isOnDeviceFallback
        self.createdAt = createdAt
    }
}

public enum FolioGroundingGate {
    /// Defensive client-side Citation Grounding Gate: strips any citation whose `locatorID`
    /// does not exist in the article's canonical `ContentBlock` list.
    public static func verifyCitations(
        _ rawCitations: [FolioCitation],
        validBlocks: [ContentBlock]
    ) -> (verified: [FolioCitation], strippedCount: Int) {
        let validIDs = Set(validBlocks.map(\.locatorID))
        var verified: [FolioCitation] = []
        var stripped = 0
        for citation in rawCitations {
            if validIDs.contains(citation.locatorID) {
                verified.append(citation)
            } else {
                stripped += 1
            }
        }
        return (verified, stripped)
    }

    public static func generateGroundedResponse(
        prompt: String,
        item: LibraryItemViewModel,
        selectedBlock: ContentBlock?,
        allowExternalContext: Bool,
        responseLanguage: SupportedLanguage
    ) -> FolioMessage {
        let blocks = ArticleEditorialMetadata.enrichedBlocks(for: item)
        let candidateBlocks: [ContentBlock] = {
            if let selectedBlock {
                let others = blocks.filter { $0.locatorID != selectedBlock.locatorID && $0.blockType != "heading" }
                return [selectedBlock] + Array(others.prefix(1))
            }
            return Array(blocks.filter { $0.blockType != "heading" }.prefix(2))
        }()

        let rawCitations = candidateBlocks.enumerated().map { idx, block in
            FolioCitation(
                index: idx + 1,
                locatorID: block.locatorID,
                quotedSnippet: String(block.plainText.prefix(110)),
                verified: true
            )
        }
        let (verified, stripped) = verifyCitations(rawCitations, validBlocks: blocks)

        let lowerPrompt = prompt.lowercased()
        let asksExternal = lowerPrompt.contains("background") || lowerPrompt.contains("context") || lowerPrompt.contains("external") || lowerPrompt.contains("背景")

        if asksExternal && !allowExternalContext {
            let reply = responseLanguage == .zhHans
                ? "当前处于“仅限本文”模式。本文并未直接讨论外部历史背景，但文章中与你的问题最相关的表述见引用 [1]。如需补充外部背景，请开启“允许外部背景”。"
                : "Article-Only mode is enabled. The article itself does not provide external background beyond what is stated in citation [1]. Toggle \"Allow External Context\" if you want clearly labeled outside background."
            return FolioMessage(
                isUser: false,
                text: reply,
                evidenceKind: .inArticle,
                citations: verified,
                externalSources: [],
                strippedCitationCount: stripped,
                isOnDeviceFallback: true
            )
        }

        let focusExcerpt = candidateBlocks.first?.plainText ?? item.summary
        let inArticleAnswer: String
        if responseLanguage == .zhHans {
            inArticleAnswer = "根据本文内容 [1]，作者的核心观点围绕「\(String(focusExcerpt.prefix(70)))…」展开。\(verified.count > 1 ? "同时在后文 [2] 中进一步补充了这一论点的实践意义。" : "")点击下方引用标签可直接跳转回原文对应段落进行核验。"
        } else {
            inArticleAnswer = "Based on the article [1], the author centers this point on \"\(String(focusExcerpt.prefix(90)))…\".\(verified.count > 1 ? " A follow-up passage [2] reinforces how this applies in practice." : "") Tap any citation pill below to jump directly to the exact paragraph in the reader."
        }

        return FolioMessage(
            isUser: false,
            text: inArticleAnswer,
            evidenceKind: .inArticle,
            citations: verified,
            externalSources: [],
            strippedCitationCount: stripped,
            isOnDeviceFallback: true
        )
    }
}

public enum FolioError: Error, Equatable, Sendable {
    case networkUnavailable
    case offline
    case connectivityRestored
    case timedOut
    case rateLimited
    case serverError(Int)
    case emptyArticle
    case cancelled
    case signInRequired(sessionExpired: Bool)
    case requestDeclined
    case planChanged
    case accountVerificationUnavailable
    case quotaVerificationUnavailable
    case admission(EdgeQuotaError, retryAt: Date?)

    // Shared by Folio Q&A/summary and the two HN AI tools.
    public var userFacingMessage: String {
        switch self {
        case .networkUnavailable:
            return String(localized: "Can’t reach ReaderPod")
        case .offline:
            return String(localized: "You’re offline")
        case .connectivityRestored:
            return String(localized: "You’re back online")
        case .timedOut:
            return String(localized: "Request Timed Out")
        case .rateLimited:
            return String(localized: "Too many requests")
        case .serverError:
            return String(localized: "Folio unavailable")
        case .emptyArticle:
            return String(localized: "This article has no extracted text for Folio to analyze.")
        case .cancelled:
            return String(localized: "Request cancelled.")
        case .signInRequired(true):
            return String(localized: "Session expired")
        case .signInRequired(false):
            return String(localized: "Sign-in required")
        case .requestDeclined:
            return String(localized: "Request declined")
        case .planChanged:
            return String(localized: "Your plan changed")
        case .accountVerificationUnavailable:
            return String(localized: "Can’t verify your account")
        case .quotaVerificationUnavailable:
            return String(localized: "Can’t check your remaining allowance")
        case .admission(let quota, _):
            switch quota {
            case .quotaExceeded:
                switch quota.errorCode {
                case "FOLIO_LIMIT_EXCEEDED": return String(localized: "Monthly Folio limit reached")
                case "TRANSLATION_LIMIT_EXCEEDED": return String(localized: "Monthly translation limit reached")
                case "MONTHLY_QUOTA_EXCEEDED": return String(localized: "Not enough AI allowance this month")
                case "DAILY_QUOTA_EXCEEDED": return String(localized: "Not enough AI allowance today")
                default: return String(localized: "Usage limit reached")
                }
            case .tierRequired(.pro, _, _, _): return String(localized: "Pro required")
            case .tierRequired(.plus, _, _, _): return String(localized: "Plus or Pro required")
            case .tierRequired: return String(localized: "Request declined")
            case .membershipUnavailable: return String(localized: "Can’t verify your membership")
            case .rateLimited: return String(localized: "Too many requests")
            }
        }
    }

    var noticeText: String {
        guard let deadline = retryAt, deadline > Date() else { return userFacingMessage }
        let date = deadline.formatted(date: .abbreviated, time: .shortened)
        let cue = confirmedResetAt != nil
            ? String(localized: "Resets \(date)")
            : String(localized: "Retry after \(date)")
        return userFacingMessage + " · " + cue
    }

    var retryAt: Date? {
        if case .admission(_, let date) = self { return date }
        return nil
    }

    var confirmedResetAt: Date? {
        if case .admission(let quota, let date) = self, quota.resetAt == date { return date }
        return nil
    }

    var allowsAlternateThread: Bool {
        if case .serverError = self { return true }
        return false
    }

    func recoveryAction(at now: Date, isOffline: Bool) -> ReaderTranslationFailureNotice.Action? {
        guard !isOffline else { return nil }
        switch self {
        case .timedOut, .networkUnavailable, .connectivityRestored, .rateLimited, .serverError,
             .accountVerificationUnavailable, .quotaVerificationUnavailable, .planChanged:
            return .retry
        case .signInRequired(let expired): return .signIn(again: expired)
        case .admission(let quota, let deadline):
            switch quota {
            case .tierRequired(let required, _, _, _) where required.isPaid: return .viewPlans(required)
            case .quotaExceeded: return deadline.map { now >= $0 } == true ? .retry : nil
            case .membershipUnavailable, .rateLimited: return deadline.map { now >= $0 } != false ? .retry : nil
            default: return nil
            }
        case .requestDeclined, .emptyArticle, .offline, .cancelled: return nil
        }
    }

    var requiresExplicitRecovery: Bool {
        switch self {
        case .admission, .signInRequired, .requestDeclined, .accountVerificationUnavailable, .quotaVerificationUnavailable,
             .planChanged, .offline, .connectivityRestored: true
        default: false
        }
    }

    static func fromQuota(_ quota: EdgeQuotaError, now: Date = Date()) -> Self {
        let reset = quota.resetAt.flatMap {
            let delay = $0.timeIntervalSince(now)
            return abs(delay) <= 366 * 86_400 ? $0 : nil
        }
        let cooldown = quota.retryAfterSeconds.map { now.addingTimeInterval(TimeInterval($0)) }
        // A valid server reset at/past the boundary permits explicit retry; a
        // contemporaneous Retry-After must still be respected.
        let deadline = [reset, cooldown].compactMap { $0 }.max()
        return .admission(quota, retryAt: deadline)
    }

    static func fromHTTP(response: HTTPURLResponse, data: Data?, now: Date = Date()) -> Self {
        if let quota = EdgeQuotaError.parseReaderAIAdmission(response: response, data: data) {
            return fromQuota(quota, now: now)
        }
        return fromHTTPStatus(response.statusCode, code: EdgeQuotaError.responseCode(from: data))
    }

    static func fromHTTPStatus(_ status: Int, code: String? = nil) -> Self {
        switch status {
        case 401: return .signInRequired(sessionExpired: code == "TOKEN_EXPIRED")
        case 402, 403: return .requestDeclined
        case 408: return .timedOut
        case 429: return .rateLimited
        case 400..<500 where status != 404: return .requestDeclined
        case 503 where code == "ACCOUNT_ACCESS_UNAVAILABLE": return .accountVerificationUnavailable
        case 503 where code == "QUOTA_LEDGER_UNAVAILABLE": return .quotaVerificationUnavailable
        default: return .serverError(status)
        }
    }
}

public enum FolioLiveClient {
    public struct LiveResponse: Sendable {
        public let message: FolioMessage
        public let threadID: String
    }

    static func mapError(_ error: Error) -> FolioError {
        if error is CancellationError {
            return .cancelled
        }
        if let quota = error as? EdgeQuotaError { return .fromQuota(quota) }
        if let apiError = error as? ReaderPodAPIError {
            switch apiError {
            case .missingAuthToken: return .signInRequired(sessionExpired: false)
            case .serverError(let status, let envelope): return .fromHTTPStatus(status, code: envelope.code.uppercased())
            case .unexpectedStatusCode(let status, let body):
                let data = Data(body.utf8)
                if let quota = EdgeQuotaError.parseReaderAIAdmission(statusCode: status, data: data) { return .fromQuota(quota) }
                return .fromHTTPStatus(status, code: EdgeQuotaError.responseCode(from: data))
            default: return .serverError(0)
            }
        }
        if let clientError = error as? ResilientHTTPClientError {
            switch clientError {
            case .circuitBreakerOpen:
                return .rateLimited
            case .httpStatus(let code, let body):
                let data = Data(body.utf8)
                if let quota = EdgeQuotaError.parseReaderAIAdmission(statusCode: code, data: data) { return .fromQuota(quota) }
                return .fromHTTPStatus(code, code: EdgeQuotaError.responseCode(from: data))
            case .invalidHTTPResponse, .decodingFailed:
                return .serverError(0)
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return .cancelled
            case .timedOut:
                return .timedOut
            case .userAuthenticationRequired:
                return .signInRequired(sessionExpired: false)
            case .notConnectedToInternet, .dataNotAllowed:
                return .offline
            case .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return .networkUnavailable
            default:
                return .networkUnavailable
            }
        }
        return .serverError(0)
    }

    private struct ThreadDetailResponse: Decodable {
        struct ThreadSummary: Decodable {
            let id: String
        }
        let thread: ThreadSummary
    }

    private struct MessageTurnResponse: Decodable {
        struct CitationDTO: Decodable {
            let citation_index: Int
            let locator_id: String
            let quoted_snippet: String
            let verified: Bool?
        }
        struct ExternalSourceDTO: Decodable {
            let title: String
            let domain: String?
            let url: String?
            let disclaimer: String
        }
        struct AnswerSectionDTO: Decodable {
            let evidence_kind: String
        }
        struct AssistantMessageDTO: Decodable {
            let id: String
            let content_markdown: String
            let answer_sections: [AnswerSectionDTO]?
            let citations: [CitationDTO]?
            let external_sources: [ExternalSourceDTO]?
            let suggested_follow_ups: [String]?
            let stripped_citation_count: Int?
        }
        let assistant_message: AssistantMessageDTO
    }

    @MainActor
    public static func sendPrompt(
        prompt: String,
        item: LibraryItemViewModel,
        selectedBlock: ContentBlock?,
        allowExternalContext: Bool,
        responseLanguage: SupportedLanguage,
        existingThreadID: String?,
        history: [FolioMessage] = [],
        mode: String? = nil,
        transport: ResilientHTTPClient = .shared,
        tokenProvider: (any AuthTokenProvider)? = nil,
        baseURL: URL? = nil,
        onDelta: (@MainActor @Sendable (String) -> Void)? = nil
    ) async -> Result<LiveResponse, FolioError> {
        let tokenProvider = tokenProvider ?? ClerkAuthTokenProvider()
        let baseURL = baseURL ?? LiveServicesManager.apiBaseURL
        // Direct Cloudflare Edge -> Vertex AI grounded Folio (works for ANY local or synced article)
        let edgeResult = await sendEdgeAsk(
            prompt: prompt,
            item: item,
            selectedBlock: selectedBlock,
            allowExternalContext: allowExternalContext,
            responseLanguage: responseLanguage,
            history: history,
            mode: mode,
            transport: transport, tokenProvider: tokenProvider, baseURL: baseURL,
            onDelta: onDelta
        )
        let edgeError: FolioError
        switch edgeResult {
        case .success(let edgeResponse):
            return .success(edgeResponse)
        case .failure(let error):
            guard error.allowsAlternateThread else { return .failure(error) }
            edgeError = error
        }

        if Task.isCancelled { return .failure(.cancelled) }
        if mode == "summary" {
            return .failure(edgeError)
        }
        guard UUID(uuidString: item.id) != nil else {
            return .failure(edgeError)
        }
        guard let token = try? await tokenProvider.bearerToken(),
              !token.isEmpty else {
            return .failure(edgeError)
        }

        let threadID: String
        if let existingThreadID, !existingThreadID.isEmpty, !existingThreadID.hasPrefix("edge-") {
            threadID = existingThreadID
        } else {
            switch await createThread(
                baseURL: baseURL, bearerToken: token, libraryItemID: item.id,
                title: item.title, allowExternalContext: allowExternalContext, transport: transport
            ) {
            case .success(let createdID): threadID = createdID
            case .failure(let error):
                return .failure(Task.isCancelled ? .cancelled : (error.requiresExplicitRecovery ? error : edgeError))
            }
        }

        let messagesURL = baseURL
            .appendingPathComponent("co-reader")
            .appendingPathComponent("co-reader")
            .appendingPathComponent("threads")
            .appendingPathComponent(threadID)
            .appendingPathComponent("messages")
        var request = URLRequest(url: messagesURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(UUID().uuidString.lowercased(), forHTTPHeaderField: "Idempotency-Key")

        let payload: [String: Any] = [
            "action_kind": "qa",
            "prompt": String(prompt.prefix(4000)),
            "response_language": responseLanguage.rawValue,
            "selected_locator_ids": selectedBlock.map { [$0.locatorID] } ?? [],
            "selected_quote": selectedBlock.map { String($0.plainText.prefix(4000)) } ?? "",
            "allow_external_context": allowExternalContext
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: payload) else {
            return .failure(.serverError(0))
        }
        request.httpBody = bodyData

        do {
            let (data, response) = try await transport.data(for: request, handlingTranslationAdmission: true)
            guard let http = response as? HTTPURLResponse else {
                return .failure(.serverError(0))
            }
            guard (200...299).contains(http.statusCode) else {
                return .failure(.fromHTTP(response: http, data: data))
            }
            let decoded = try JSONDecoder().decode(MessageTurnResponse.self, from: data)
            let assistant = decoded.assistant_message
            let blocks = ArticleEditorialMetadata.enrichedBlocks(for: item)
            let rawCitations = (assistant.citations ?? []).map { cit in
                FolioCitation(
                    index: cit.citation_index,
                    locatorID: cit.locator_id,
                    quotedSnippet: cit.quoted_snippet,
                    verified: cit.verified ?? true
                )
            }
            let (verifiedCitations, localStripped) = FolioGroundingGate.verifyCitations(rawCitations, validBlocks: blocks)

            let normalizedArticleURL = item.canonicalURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let sanitizedExternalSources: [FolioExternalSource] = (assistant.external_sources ?? []).compactMap { ext in
                guard let rawURL = ext.url?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawURL.isEmpty,
                      rawURL.lowercased() != normalizedArticleURL,
                      let parsed = URL(string: rawURL),
                      let scheme = parsed.scheme?.lowercased(),
                      scheme == "http" || scheme == "https" else {
                    return nil
                }
                return FolioExternalSource(
                    title: ext.title,
                    domain: ext.domain ?? (parsed.host ?? ""),
                    url: rawURL,
                    disclaimer: ext.disclaimer
                )
            }

            let resolvedKind: FolioEvidenceKind = {
                if let firstKind = assistant.answer_sections?.first?.evidence_kind,
                   let parsed = FolioEvidenceKind(rawValue: firstKind) {
                    return parsed
                }
                return sanitizedExternalSources.isEmpty ? .inArticle : .externalRetrieval
            }()

            let sanitizedFollowUps = sanitizeSuggestedFollowUps(assistant.suggested_follow_ups)

            let message = FolioMessage(
                id: assistant.id,
                isUser: false,
                text: assistant.content_markdown,
                evidenceKind: resolvedKind,
                citations: verifiedCitations,
                externalSources: sanitizedExternalSources,
                suggestedFollowUps: sanitizedFollowUps,
                strippedCitationCount: (assistant.stripped_citation_count ?? 0) + localStripped,
                isOnDeviceFallback: false
            )
            return .success(LiveResponse(message: message, threadID: threadID))
        } catch {
            return .failure(mapError(error))
        }
    }

    private struct EdgeGroundingSourceDTO: Decodable {
        let title: String?
        let url: String?
    }

    private struct EdgeAskResponse: Decodable {
        struct EdgeCitation: Decodable {
            let locator_id: String
            let quoted_text: String?
        }
        let provider_model: String?
        let answer_markdown: String
        let citations: [EdgeCitation]?
        let grounding_sources: [EdgeGroundingSourceDTO]?
        let suggested_follow_ups: [String]?
    }

    private struct EdgeStreamEventDTO: Decodable {
        let type: String
        let delta: String?
        let markdown: String?
        let provider_model: String?
        let mode: String?
        let answer_markdown: String?
        let citations: [EdgeAskResponse.EdgeCitation]?
        let grounding_used: Bool?
        let grounding_queries: [String]?
        let grounding_sources: [EdgeGroundingSourceDTO]?
        let suggested_follow_ups: [String]?
        let cached: Bool?
        let message: String?
    }

    private static func sanitizeExternalSources(
        _ raw: [EdgeGroundingSourceDTO]?,
        articleCanonicalURL: String
    ) -> [FolioExternalSource] {
        guard let raw, !raw.isEmpty else { return [] }
        let normalizedArticleURL = articleCanonicalURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        var seen: Set<String> = []
        return raw.compactMap { src in
            guard let rawURL = src.url?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawURL.isEmpty,
                  rawURL.lowercased() != normalizedArticleURL,
                  let parsed = URL(string: rawURL),
                  let scheme = parsed.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                return nil
            }
            let dedupeKey = rawURL.lowercased()
            guard seen.insert(dedupeKey).inserted else { return nil }
            let host = parsed.host ?? ""
            let trimmedTitle = src.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTitle = (trimmedTitle?.isEmpty == false)
                ? trimmedTitle!
                : (host.isEmpty ? rawURL : host)
            return FolioExternalSource(
                title: resolvedTitle,
                domain: host,
                url: rawURL
            )
        }
    }

    private static func buildEdgeMessage(
        answerMarkdown: String,
        rawCitations: [EdgeAskResponse.EdgeCitation]?,
        rawGroundingSources: [EdgeGroundingSourceDTO]?,
        rawFollowUps: [String]?,
        validBlocks: [ContentBlock],
        articleCanonicalURL: String
    ) -> FolioMessage {
        let mappedCitations: [FolioCitation] = (rawCitations ?? []).enumerated().map { idx, cit in
            let fallbackText = validBlocks.first(where: { $0.locatorID == cit.locator_id })?.plainText ?? ""
            let snippet = (cit.quoted_text?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? String(fallbackText.prefix(140))
            return FolioCitation(
                index: idx + 1,
                locatorID: cit.locator_id,
                quotedSnippet: snippet,
                verified: true
            )
        }
        let (verifiedCitations, localStripped) = FolioGroundingGate.verifyCitations(
            mappedCitations,
            validBlocks: validBlocks
        )
        let externalSources = sanitizeExternalSources(
            rawGroundingSources,
            articleCanonicalURL: articleCanonicalURL
        )
        let sanitizedFollowUps = sanitizeSuggestedFollowUps(rawFollowUps)
        return FolioMessage(
            id: UUID().uuidString.lowercased(),
            isUser: false,
            text: answerMarkdown,
            evidenceKind: externalSources.isEmpty ? .inArticle : .externalRetrieval,
            citations: verifiedCitations,
            externalSources: externalSources,
            suggestedFollowUps: sanitizedFollowUps,
            strippedCitationCount: localStripped,
            isOnDeviceFallback: false
        )
    }

    private static func sanitizeSuggestedFollowUps(_ raw: [String]?) -> [String] {
        guard let raw, !raw.isEmpty else { return [] }
        var seen: Set<String> = []
        var cleaned: [String] = []
        for entry in raw {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 4 else { continue }
            let dedupeKey = trimmed.lowercased()
            if seen.insert(dedupeKey).inserted {
                cleaned.append(trimmed)
                if cleaned.count >= 3 { break }
            }
        }
        return cleaned
    }

    @MainActor
    private static func sendEdgeAsk(
        prompt: String,
        item: LibraryItemViewModel,
        selectedBlock: ContentBlock?,
        allowExternalContext: Bool,
        responseLanguage: SupportedLanguage,
        history: [FolioMessage],
        mode: String? = nil,
        transport: ResilientHTTPClient,
        tokenProvider: any AuthTokenProvider,
        baseURL: URL,
        onDelta: (@MainActor @Sendable (String) -> Void)? = nil
    ) async -> Result<LiveResponse, FolioError> {
        let blocks = ArticleEditorialMetadata.enrichedBlocks(for: item).filter {
            $0.blockType != "image" && $0.blockType != "video" && $0.blockType != "divider"
                && !$0.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !blocks.isEmpty else { return .failure(.emptyArticle) }

        let endpointName = (mode == "summary") ? "summary" : "ask"
        let url = baseURL
            .appendingPathComponent("co-reader")
            .appendingPathComponent("co-reader")
            .appendingPathComponent(endpointName)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if mode != "summary" {
            request.setValue("vercel-ui-v1", forHTTPHeaderField: "X-ReaderPod-AI-Protocol")
        }
        if let token = try? await tokenProvider.bearerToken(), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if Task.isCancelled { return .failure(.cancelled) }

        let questionText: String
        if let selectedBlock {
            questionText = "\(prompt)\n\nSelected passage [\(selectedBlock.locatorID)]: \(String(selectedBlock.plainText.prefix(800)))"
        } else {
            questionText = prompt
        }

        let contextBlocks: [ContentBlock] = {
            let maxBlocks = 28
            guard blocks.count > maxBlocks else {
                if let selectedBlock, !blocks.contains(where: { $0.locatorID == selectedBlock.locatorID }) {
                    return blocks + [selectedBlock]
                }
                return blocks
            }
            guard let selectedBlock else {
                // Sample across beginning (14), middle (8), and end (6) so long-form articles are
                // summarized and answered holistically instead of silently dropping the second half.
                let headCount = 14
                let tailCount = 6
                let midCount = maxBlocks - headCount - tailCount
                let head = Array(blocks.prefix(headCount))
                let tail = Array(blocks.suffix(tailCount))
                let midStart = headCount
                let midEnd = blocks.count - tailCount
                let span = max(1, midEnd - midStart)
                let step = max(1, span / max(1, midCount))
                var mid: [ContentBlock] = []
                var idx = midStart
                while idx < midEnd && mid.count < midCount {
                    mid.append(blocks[idx])
                    idx += step
                }
                return head + mid + tail
            }
            var chosenIndices = Set<Int>()
            for i in 0..<min(12, blocks.count) { chosenIndices.insert(i) }
            if let idx = blocks.firstIndex(where: { $0.locatorID == selectedBlock.locatorID }) {
                let start = max(0, idx - 13)
                let end = min(blocks.count - 1, idx + 14)
                for i in start...end { chosenIndices.insert(i) }
                let ordered = chosenIndices.sorted().map { blocks[$0] }
                return ordered.count > maxBlocks ? Array(ordered.suffix(maxBlocks)) : ordered
            }
            return Array(blocks.prefix(maxBlocks - 1)) + [selectedBlock]
        }()

        let recentHistory: [[String: String]] = history.suffix(8).map { msg in
            [
                "role": msg.isUser ? "user" : "assistant",
                "content": String(msg.text.prefix(1200))
            ]
        }

        var payload: [String: Any] = [
            "article_title": item.title,
            "question": String(questionText.prefix(4000)),
            "response_language": responseLanguage.rawValue,
            "allow_external_context": allowExternalContext,
            "history": recentHistory,
            "blocks": contextBlocks.map { block in
                [
                    "locator_id": block.locatorID,
                    "plain_text": String(block.plainText.prefix(700))
                ]
            }
        ]
        if let mode, !mode.isEmpty {
            payload["mode"] = mode
        }
        guard let bodyData = try? JSONSerialization.data(withJSONObject: payload) else {
            return .failure(.serverError(0))
        }
        request.httpBody = bodyData

        do {
            let (bytes, response) = try await transport.bytes(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failure(.serverError(0))
            }
            guard (200...299).contains(http.statusCode) else {
                // A verified membership header already settles the refusal; do not
                // wait for an optional diagnostic response body.
                if http.statusCode == 503, EdgeQuotaError.hasMembershipUnavailableHeader(http) {
                    return .failure(.fromHTTP(response: http, data: nil))
                }
                // Preserve a known status even if reading the diagnostic body fails.
                let data = try? await boundedAdmissionBody(bytes)
                if Task.isCancelled { return .failure(.cancelled) }
                let failure = FolioError.fromHTTP(response: http, data: data)
                // Same existing breaker repair as article translation after confirmed body-only verification.
                if http.statusCode == 503, failure.requiresExplicitRecovery,
                   !EdgeQuotaError.hasMembershipUnavailableHeader(http) {
                    transport.revertCircuitBreakerFailure(for: request.url)
                }
                return .failure(failure)
            }

            let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
            if contentType.contains("text/event-stream") {
                let isUIMessageStream = http.value(forHTTPHeaderField: "x-vercel-ai-ui-message-stream")?.lowercased() == "v1"
                if isUIMessageStream {
                    var parser = VercelUIMessageStreamDecoder()
                    var accumulatedText = ""
                    var receivedCitations: [EdgeAskResponse.EdgeCitation] = []
                    var receivedGroundingSources: [EdgeGroundingSourceDTO] = []
                    var receivedFollowUps: [String] = []
                    var streamErrorMessage: String?
                    var finishReceived = false

                    func handleUIStreamEvents(_ events: [VercelUIMessageStreamEvent]) {
                        for event in events {
                            switch event {
                            case .textDelta(_, let delta):
                                accumulatedText += delta
                                if !accumulatedText.isEmpty {
                                    onDelta?(accumulatedText)
                                }
                            case .dataCitations(let citations):
                                receivedCitations = citations.map {
                                    EdgeAskResponse.EdgeCitation(locator_id: $0.locatorID, quoted_text: $0.quotedText)
                                }
                            case .dataFollowUps(let followUps):
                                receivedFollowUps = followUps
                            case .sourceURL(_, let url, let title):
                                receivedGroundingSources.append(EdgeGroundingSourceDTO(title: title, url: url))
                            case .error(let message):
                                streamErrorMessage = message
                                finishReceived = true
                            case .finish:
                                finishReceived = true
                            case .abort(let reason):
                                streamErrorMessage = reason ?? "Stream aborted"
                                finishReceived = true
                            case .start, .textStart, .textEnd, .done, .unsupported:
                                break
                            }
                        }
                    }

                    for try await byte in bytes {
                        if Task.isCancelled {
                            return .failure(.cancelled)
                        }
                        handleUIStreamEvents(parser.feed(byte))
                        if finishReceived { break }
                    }
                    if !finishReceived {
                        if Task.isCancelled {
                            return .failure(.cancelled)
                        }
                        handleUIStreamEvents(parser.finish())
                    }

                    if Task.isCancelled {
                        return .failure(.cancelled)
                    }
                    if streamErrorMessage != nil {
                        return .failure(.serverError(502))
                    }
                    guard finishReceived else {
                        return .failure(.serverError(204))
                    }
                    let trimmedAnswer = accumulatedText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmedAnswer.isEmpty else {
                        return .failure(.serverError(204))
                    }
                    let message = buildEdgeMessage(
                        answerMarkdown: trimmedAnswer,
                        rawCitations: receivedCitations,
                        rawGroundingSources: receivedGroundingSources,
                        rawFollowUps: receivedFollowUps,
                        validBlocks: blocks,
                        articleCanonicalURL: item.canonicalURL
                    )
                    return .success(LiveResponse(message: message, threadID: "edge-\(item.id)"))
                }

                var parser = SSEEventParser()
                var accumulatedText = ""
                var doneEvent: EdgeStreamEventDTO?
                var streamErrorMessage: String?
                var finished = false
                let decoder = JSONDecoder()

                func handleSSEEvent(_ sseEvent: SSEEvent) {
                    guard let eventData = sseEvent.data.data(using: .utf8),
                          let event = try? decoder.decode(EdgeStreamEventDTO.self, from: eventData) else {
                        return
                    }
                    switch event.type {
                    case "delta":
                        if let cumulative = event.markdown, !cumulative.isEmpty {
                            accumulatedText = cumulative
                        } else if let chunk = event.delta, !chunk.isEmpty {
                            accumulatedText += chunk
                        }
                        if !accumulatedText.isEmpty {
                            onDelta?(accumulatedText)
                        }
                    case "done":
                        doneEvent = event
                        finished = true
                    case "error":
                        streamErrorMessage = event.message ?? "Upstream stream error"
                        finished = true
                    default:
                        break
                    }
                }

                for try await byte in bytes {
                    if Task.isCancelled {
                        return .failure(.cancelled)
                    }
                    if let sseEvent = parser.feed(byte) {
                        handleSSEEvent(sseEvent)
                        if finished { break }
                    }
                }
                if !finished {
                    if Task.isCancelled {
                        return .failure(.cancelled)
                    }
                    for sseEvent in parser.finish() {
                        handleSSEEvent(sseEvent)
                        if finished { break }
                    }
                }

                if Task.isCancelled {
                    return .failure(.cancelled)
                }

                if let done = doneEvent {
                    let doneAnswer = done.answer_markdown?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let trimmedAnswer = (doneAnswer?.isEmpty == false)
                        ? doneAnswer!
                        : accumulatedText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmedAnswer.isEmpty else {
                        return .failure(.serverError(204))
                    }
                    let message = buildEdgeMessage(
                        answerMarkdown: trimmedAnswer,
                        rawCitations: done.citations,
                        rawGroundingSources: done.grounding_sources,
                        rawFollowUps: done.suggested_follow_ups,
                        validBlocks: blocks,
                        articleCanonicalURL: item.canonicalURL
                    )
                    return .success(LiveResponse(message: message, threadID: "edge-\(item.id)"))
                }

                if mode == "summary" {
                    return .failure(.serverError(streamErrorMessage != nil ? 502 : 204))
                }

                let fallbackAnswer = accumulatedText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !fallbackAnswer.isEmpty {
                    let message = buildEdgeMessage(
                        answerMarkdown: fallbackAnswer,
                        rawCitations: nil,
                        rawGroundingSources: nil,
                        rawFollowUps: nil,
                        validBlocks: blocks,
                        articleCanonicalURL: item.canonicalURL
                    )
                    return .success(LiveResponse(message: message, threadID: "edge-\(item.id)"))
                }

                return .failure(.serverError(streamErrorMessage != nil ? 502 : 204))
            } else {
                var rawBytes: [UInt8] = []
                rawBytes.reserveCapacity(4096)
                for try await byte in bytes {
                    if Task.isCancelled {
                        return .failure(.cancelled)
                    }
                    rawBytes.append(byte)
                }
                let data = Data(rawBytes)
                let decoded = try JSONDecoder().decode(EdgeAskResponse.self, from: data)
                let trimmedAnswer = decoded.answer_markdown.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedAnswer.isEmpty else { return .failure(.serverError(204)) }

                let message = buildEdgeMessage(
                    answerMarkdown: trimmedAnswer,
                    rawCitations: decoded.citations,
                    rawGroundingSources: decoded.grounding_sources,
                    rawFollowUps: decoded.suggested_follow_ups,
                    validBlocks: blocks,
                    articleCanonicalURL: item.canonicalURL
                )
                return .success(LiveResponse(message: message, threadID: "edge-\(item.id)"))
            }
        } catch {
            return .failure(mapError(error))
        }
    }

    private static func boundedAdmissionBody(_ bytes: URLSession.AsyncBytes) async throws -> Data? {
        var body = Data()
        for try await byte in bytes.prefix(64_001) {
            try Task.checkCancellation()
            body.append(byte)
        }
        return body
    }

    private static func createThread(
        baseURL: URL,
        bearerToken: String,
        libraryItemID: String,
        title: String,
        allowExternalContext: Bool,
        transport: ResilientHTTPClient
    ) async -> Result<String, FolioError> {
        let url = baseURL
            .appendingPathComponent("co-reader")
            .appendingPathComponent("co-reader")
            .appendingPathComponent("threads")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        request.setValue(UUID().uuidString.lowercased(), forHTTPHeaderField: "Idempotency-Key")

        let body: [String: Any] = [
            "library_item_id": libraryItemID,
            "allow_external_context": allowExternalContext,
            "title": String(title.prefix(255))
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            return .failure(.serverError(0))
        }
        request.httpBody = bodyData

        do {
            let (data, response) = try await transport.data(for: request, handlingTranslationAdmission: true)
            guard let http = response as? HTTPURLResponse else { return .failure(.serverError(0)) }
            guard (200...299).contains(http.statusCode) else {
                return .failure(.fromHTTP(response: http, data: data))
            }
            let decoded = try JSONDecoder().decode(ThreadDetailResponse.self, from: data)
            return .success(decoded.thread.id)
        } catch {
            return .failure(mapError(error))
        }
    }
}

// MARK: - 007 P1 Extended Sources Models

public enum P1DocumentKind: String, CaseIterable, Identifiable, Sendable {
    case epub = "EPUB"
    case pdf = "PDF"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .epub: return "book.closed"
        case .pdf: return "doc.richtext"
        }
    }

    public var subtitle: String {
        switch self {
        case .epub: return String(localized: "DRM-free EPUB 2/3 with TOC & CFI locator bridge")
        case .pdf: return String(localized: "DRM-free PDF with PDFKit + reflowable text mode")
        }
    }
}

