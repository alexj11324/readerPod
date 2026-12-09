import Foundation

public enum FolioRole: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case user
    case assistant
}

public enum FolioActionKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case qa
    case explainTerm = "explain_term"
    case background
    case followup
}

public enum FolioEvidenceKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case inArticle = "in_article"
    case externalKnowledge = "external_knowledge"
    case externalRetrieval = "external_retrieval"
    case generalContext = "general_context"

    public var isInArticle: Bool {
        self == .inArticle
    }

    public var isExternal: Bool {
        !isInArticle
    }
}

public enum FolioMessageStatus: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case streaming
    case completed
    case cancelled
    case failed
}

public enum FolioVerificationStatus: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case allVerified = "all_verified"
    case strippedInvalid = "stripped_invalid"
    case noCitations = "no_citations"
    case notApplicable = "not_applicable"
}

public struct FolioCitation: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String {
        let anchor = locatorID ?? url ?? title ?? "unknown"
        return "\(citationIndex)_\(evidenceKind.rawValue)_\(anchor)"
    }

    public let citationIndex: Int
    public let locatorID: String?
    public let evidenceKind: FolioEvidenceKind
    public let quotedSnippet: String
    public let title: String?
    public let url: String?
    public let verified: Bool

    enum CodingKeys: String, CodingKey {
        case citationIndex = "citation_index"
        case locatorID = "locator_id"
        case evidenceKind = "evidence_kind"
        case quotedSnippet = "quoted_snippet"
        case title
        case url
        case verified
    }

    public init(
        citationIndex: Int,
        locatorID: String? = nil,
        evidenceKind: FolioEvidenceKind = .inArticle,
        quotedSnippet: String = "",
        title: String? = nil,
        url: String? = nil,
        verified: Bool = true
    ) {
        self.citationIndex = citationIndex
        self.locatorID = locatorID
        self.evidenceKind = evidenceKind
        self.quotedSnippet = quotedSnippet
        self.title = title
        self.url = url
        self.verified = verified
    }
}

public struct FolioAnswerSection: Codable, Equatable, Sendable {
    public let evidenceKind: FolioEvidenceKind
    public let bodyMarkdown: String
    public let citationIndices: [Int]
    public let unverifiedFlag: Bool

    enum CodingKeys: String, CodingKey {
        case evidenceKind = "evidence_kind"
        case bodyMarkdown = "body_markdown"
        case citationIndices = "citation_indices"
        case unverifiedFlag = "unverified_flag"
    }

    public init(
        evidenceKind: FolioEvidenceKind,
        bodyMarkdown: String,
        citationIndices: [Int] = [],
        unverifiedFlag: Bool = false
    ) {
        self.evidenceKind = evidenceKind
        self.bodyMarkdown = bodyMarkdown
        self.citationIndices = citationIndices
        self.unverifiedFlag = unverifiedFlag
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.evidenceKind = try container.decode(FolioEvidenceKind.self, forKey: .evidenceKind)
        self.bodyMarkdown = try container.decode(String.self, forKey: .bodyMarkdown)
        self.citationIndices = try container.decodeIfPresent([Int].self, forKey: .citationIndices) ?? []
        self.unverifiedFlag = try container.decodeIfPresent(Bool.self, forKey: .unverifiedFlag) ?? false
    }
}

public struct FolioMessage: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let threadID: String
    public let role: FolioRole
    public let actionKind: FolioActionKind
    public let responseLanguage: String
    public let selectedLocatorIDs: [String]
    public let selectedQuote: String
    public let contentMarkdown: String
    public let answerSections: [FolioAnswerSection]
    public let citations: [FolioCitation]
    public let status: FolioMessageStatus
    public let verificationStatus: FolioVerificationStatus
    public let strippedCitationCount: Int
    public let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case threadID = "thread_id"
        case role
        case actionKind = "action_kind"
        case responseLanguage = "response_language"
        case selectedLocatorIDs = "selected_locator_ids"
        case selectedQuote = "selected_quote"
        case contentMarkdown = "content_markdown"
        case answerSections = "answer_sections"
        case citations
        case status
        case verificationStatus = "verification_status"
        case strippedCitationCount = "stripped_citation_count"
        case createdAt = "created_at"
    }

    public init(
        id: String = UUID().uuidString.lowercased(),
        threadID: String,
        role: FolioRole,
        actionKind: FolioActionKind = .qa,
        responseLanguage: String = "zh-Hans",
        selectedLocatorIDs: [String] = [],
        selectedQuote: String = "",
        contentMarkdown: String,
        answerSections: [FolioAnswerSection] = [],
        citations: [FolioCitation] = [],
        status: FolioMessageStatus = .completed,
        verificationStatus: FolioVerificationStatus = .allVerified,
        strippedCitationCount: Int = 0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.threadID = threadID
        self.role = role
        self.actionKind = actionKind
        self.responseLanguage = responseLanguage
        self.selectedLocatorIDs = selectedLocatorIDs
        self.selectedQuote = selectedQuote
        self.contentMarkdown = contentMarkdown
        self.answerSections = answerSections
        self.citations = citations
        self.status = status
        self.verificationStatus = verificationStatus
        self.strippedCitationCount = strippedCitationCount
        self.createdAt = createdAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.threadID = try container.decode(String.self, forKey: .threadID)
        self.role = try container.decode(FolioRole.self, forKey: .role)
        self.actionKind = try container.decode(FolioActionKind.self, forKey: .actionKind)
        self.responseLanguage = try container.decode(String.self, forKey: .responseLanguage)
        self.selectedLocatorIDs = try container.decodeIfPresent([String].self, forKey: .selectedLocatorIDs) ?? []
        self.selectedQuote = try container.decodeIfPresent(String.self, forKey: .selectedQuote) ?? ""
        self.contentMarkdown = try container.decode(String.self, forKey: .contentMarkdown)
        self.answerSections = try container.decodeIfPresent([FolioAnswerSection].self, forKey: .answerSections) ?? []
        self.citations = try container.decodeIfPresent([FolioCitation].self, forKey: .citations) ?? []
        self.status = try container.decode(FolioMessageStatus.self, forKey: .status)
        self.verificationStatus = try container.decode(FolioVerificationStatus.self, forKey: .verificationStatus)
        self.strippedCitationCount = try container.decodeIfPresent(Int.self, forKey: .strippedCitationCount) ?? 0
        self.createdAt = try container.decode(Date.self, forKey: .createdAt)
    }
}

/// Client-side defensive Citation Grounding Validator.
/// Verifies every `inArticle` citation `locatorID` exists in the article's canonical blocks/transcript
/// before SwiftUI rendering, strips hallucinated citations, and separates `inArticle` vs `externalKnowledge`.
public enum CitationGroundingValidator: Sendable {
    public struct ValidationResult: Equatable, Sendable {
        public let sanitizedMessage: FolioMessage
        public let inArticleCitations: [FolioCitation]
        public let externalKnowledgeCitations: [FolioCitation]
        public let strippedCitations: [FolioCitation]
        public let verificationStatus: FolioVerificationStatus

        public init(
            sanitizedMessage: FolioMessage,
            inArticleCitations: [FolioCitation],
            externalKnowledgeCitations: [FolioCitation],
            strippedCitations: [FolioCitation],
            verificationStatus: FolioVerificationStatus
        ) {
            self.sanitizedMessage = sanitizedMessage
            self.inArticleCitations = inArticleCitations
            self.externalKnowledgeCitations = externalKnowledgeCitations
            self.strippedCitations = strippedCitations
            self.verificationStatus = verificationStatus
        }
    }

    public static func validate(
        message: FolioMessage,
        blocks: [ContentBlock],
        transcriptSegments: [TranscriptSegment] = []
    ) -> ValidationResult {
        var validLocators = Set(blocks.map(\.locatorID))
        for segment in transcriptSegments {
            validLocators.insert(segment.locatorID)
        }
        return validate(message: message, validLocatorIDs: validLocators)
    }

    public static func validate(
        message: FolioMessage,
        validLocatorIDs: Set<String>
    ) -> ValidationResult {
        guard message.role == .assistant else {
            return ValidationResult(
                sanitizedMessage: message,
                inArticleCitations: [],
                externalKnowledgeCitations: [],
                strippedCitations: [],
                verificationStatus: .notApplicable
            )
        }

        var verifiedInArticle: [FolioCitation] = []
        var externalCitations: [FolioCitation] = []
        var stripped: [FolioCitation] = []
        var strippedIndices = Set<Int>()

        for citation in message.citations {
            if citation.evidenceKind.isExternal {
                externalCitations.append(citation)
                continue
            }

            if let locatorID = citation.locatorID,
               !locatorID.isEmpty,
               validLocatorIDs.contains(locatorID)
            {
                let grounded = FolioCitation(
                    citationIndex: citation.citationIndex,
                    locatorID: locatorID,
                    evidenceKind: .inArticle,
                    quotedSnippet: citation.quotedSnippet,
                    title: citation.title,
                    url: citation.url,
                    verified: true
                )
                verifiedInArticle.append(grounded)
            } else {
                stripped.append(citation)
                strippedIndices.insert(citation.citationIndex)
            }
        }

        let sanitizedMarkdown = stripCitationMarkers(from: message.contentMarkdown, indices: strippedIndices)
        let sanitizedSections = message.answerSections.map { section -> FolioAnswerSection in
            let removedFromSection = section.citationIndices.contains(where: { strippedIndices.contains($0) })
            let filteredIndices = section.citationIndices.filter { !strippedIndices.contains($0) }
            let cleanedBody = stripCitationMarkers(from: section.bodyMarkdown, indices: strippedIndices)
            return FolioAnswerSection(
                evidenceKind: section.evidenceKind,
                bodyMarkdown: cleanedBody,
                citationIndices: filteredIndices,
                unverifiedFlag: section.unverifiedFlag || removedFromSection
            )
        }

        let totalStripped = message.strippedCitationCount + stripped.count
        let resolvedStatus: FolioVerificationStatus
        if totalStripped > 0 {
            resolvedStatus = .strippedInvalid
        } else if !verifiedInArticle.isEmpty {
            resolvedStatus = .allVerified
        } else {
            resolvedStatus = .noCitations
        }

        let sanitizedMessage = FolioMessage(
            id: message.id,
            threadID: message.threadID,
            role: message.role,
            actionKind: message.actionKind,
            responseLanguage: message.responseLanguage,
            selectedLocatorIDs: message.selectedLocatorIDs,
            selectedQuote: message.selectedQuote,
            contentMarkdown: sanitizedMarkdown,
            answerSections: sanitizedSections,
            citations: verifiedInArticle + externalCitations,
            status: message.status,
            verificationStatus: resolvedStatus,
            strippedCitationCount: totalStripped,
            createdAt: message.createdAt
        )

        return ValidationResult(
            sanitizedMessage: sanitizedMessage,
            inArticleCitations: verifiedInArticle,
            externalKnowledgeCitations: externalCitations,
            strippedCitations: stripped,
            verificationStatus: resolvedStatus
        )
    }

    private static func stripCitationMarkers(from text: String, indices: Set<Int>) -> String {
        guard !indices.isEmpty else { return text }
        var output = text
        for idx in indices.sorted(by: >) {
            output = output.replacingOccurrences(of: " [\(idx)]", with: "")
            output = output.replacingOccurrences(of: "[\(idx)]", with: "")
        }
        return output
    }
}
