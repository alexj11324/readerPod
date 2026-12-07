import Foundation

public enum CoReaderRole: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case user
    case assistant
}

public enum CoReaderActionKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case qa
    case explainTerm = "explain_term"
    case background
    case followup
}

public enum CoReaderEvidenceKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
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

public enum CoReaderMessageStatus: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case streaming
    case completed
    case cancelled
    case failed
}

public enum CoReaderVerificationStatus: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case allVerified = "all_verified"
    case strippedInvalid = "stripped_invalid"
    case noCitations = "no_citations"
    case notApplicable = "not_applicable"
}

public struct CoReaderCitation: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String {
        let anchor = locatorID ?? url ?? title ?? "unknown"
        return "\(citationIndex)_\(evidenceKind.rawValue)_\(anchor)"
    }

    public let citationIndex: Int
    public let locatorID: String?
    public let evidenceKind: CoReaderEvidenceKind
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
        evidenceKind: CoReaderEvidenceKind = .inArticle,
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

public struct CoReaderAnswerSection: Codable, Equatable, Sendable {
    public let evidenceKind: CoReaderEvidenceKind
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
        evidenceKind: CoReaderEvidenceKind,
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
        self.evidenceKind = try container.decode(CoReaderEvidenceKind.self, forKey: .evidenceKind)
        self.bodyMarkdown = try container.decode(String.self, forKey: .bodyMarkdown)
        self.citationIndices = try container.decodeIfPresent([Int].self, forKey: .citationIndices) ?? []
        self.unverifiedFlag = try container.decodeIfPresent(Bool.self, forKey: .unverifiedFlag) ?? false
    }
}

public struct CoReaderMessage: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let threadID: String
    public let role: CoReaderRole
    public let actionKind: CoReaderActionKind
    public let responseLanguage: String
    public let selectedLocatorIDs: [String]
    public let selectedQuote: String
    public let contentMarkdown: String
    public let answerSections: [CoReaderAnswerSection]
    public let citations: [CoReaderCitation]
    public let status: CoReaderMessageStatus
    public let verificationStatus: CoReaderVerificationStatus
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
        role: CoReaderRole,
        actionKind: CoReaderActionKind = .qa,
        responseLanguage: String = "zh-Hans",
        selectedLocatorIDs: [String] = [],
        selectedQuote: String = "",
        contentMarkdown: String,
        answerSections: [CoReaderAnswerSection] = [],
        citations: [CoReaderCitation] = [],
        status: CoReaderMessageStatus = .completed,
        verificationStatus: CoReaderVerificationStatus = .allVerified,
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
        self.role = try container.decode(CoReaderRole.self, forKey: .role)
        self.actionKind = try container.decode(CoReaderActionKind.self, forKey: .actionKind)
        self.responseLanguage = try container.decode(String.self, forKey: .responseLanguage)
        self.selectedLocatorIDs = try container.decodeIfPresent([String].self, forKey: .selectedLocatorIDs) ?? []
        self.selectedQuote = try container.decodeIfPresent(String.self, forKey: .selectedQuote) ?? ""
        self.contentMarkdown = try container.decode(String.self, forKey: .contentMarkdown)
        self.answerSections = try container.decodeIfPresent([CoReaderAnswerSection].self, forKey: .answerSections) ?? []
        self.citations = try container.decodeIfPresent([CoReaderCitation].self, forKey: .citations) ?? []
        self.status = try container.decode(CoReaderMessageStatus.self, forKey: .status)
        self.verificationStatus = try container.decode(CoReaderVerificationStatus.self, forKey: .verificationStatus)
        self.strippedCitationCount = try container.decodeIfPresent(Int.self, forKey: .strippedCitationCount) ?? 0
        self.createdAt = try container.decode(Date.self, forKey: .createdAt)
    }
}

/// Client-side defensive Citation Grounding Validator.
/// Verifies every `inArticle` citation `locatorID` exists in the article's canonical blocks/transcript
/// before SwiftUI rendering, strips hallucinated citations, and separates `inArticle` vs `externalKnowledge`.
public enum CitationGroundingValidator: Sendable {
    public struct ValidationResult: Equatable, Sendable {
        public let sanitizedMessage: CoReaderMessage
        public let inArticleCitations: [CoReaderCitation]
        public let externalKnowledgeCitations: [CoReaderCitation]
        public let strippedCitations: [CoReaderCitation]
        public let verificationStatus: CoReaderVerificationStatus

        public init(
            sanitizedMessage: CoReaderMessage,
            inArticleCitations: [CoReaderCitation],
            externalKnowledgeCitations: [CoReaderCitation],
            strippedCitations: [CoReaderCitation],
            verificationStatus: CoReaderVerificationStatus
        ) {
            self.sanitizedMessage = sanitizedMessage
            self.inArticleCitations = inArticleCitations
            self.externalKnowledgeCitations = externalKnowledgeCitations
            self.strippedCitations = strippedCitations
            self.verificationStatus = verificationStatus
        }
    }

    public static func validate(
        message: CoReaderMessage,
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
        message: CoReaderMessage,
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

        var verifiedInArticle: [CoReaderCitation] = []
        var externalCitations: [CoReaderCitation] = []
        var stripped: [CoReaderCitation] = []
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
                let grounded = CoReaderCitation(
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
        let sanitizedSections = message.answerSections.map { section -> CoReaderAnswerSection in
            let removedFromSection = section.citationIndices.contains(where: { strippedIndices.contains($0) })
            let filteredIndices = section.citationIndices.filter { !strippedIndices.contains($0) }
            let cleanedBody = stripCitationMarkers(from: section.bodyMarkdown, indices: strippedIndices)
            return CoReaderAnswerSection(
                evidenceKind: section.evidenceKind,
                bodyMarkdown: cleanedBody,
                citationIndices: filteredIndices,
                unverifiedFlag: section.unverifiedFlag || removedFromSection
            )
        }

        let totalStripped = message.strippedCitationCount + stripped.count
        let resolvedStatus: CoReaderVerificationStatus
        if totalStripped > 0 {
            resolvedStatus = .strippedInvalid
        } else if !verifiedInArticle.isEmpty {
            resolvedStatus = .allVerified
        } else {
            resolvedStatus = .noCitations
        }

        let sanitizedMessage = CoReaderMessage(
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
