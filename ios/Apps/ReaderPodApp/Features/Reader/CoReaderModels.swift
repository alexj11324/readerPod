import Foundation
import ReaderPodCore
import SwiftUI

// MARK: - 005 AI Co-Reader Models & Citation Grounding Gate

public enum CoReaderEvidenceKind: String, Sendable {
    case inArticle = "in_article"
    case externalRetrieval = "external_retrieval"
    case generalContext = "general_context"

    public var badgeLabel: String {
        switch self {
        case .inArticle: return "In-Article Evidence"
        case .externalRetrieval: return "External Context"
        case .generalContext: return "General Context"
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

public struct CoReaderCitation: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { "\(index)-\(locatorID)" }
    public let index: Int
    public let locatorID: String
    public let quotedSnippet: String
    public let verified: Bool
}

public struct CoReaderExternalSource: Identifiable, Equatable, Hashable, Sendable {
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
        disclaimer: String = "External background — not stated in the article."
    ) {
        self.id = id
        self.title = title
        self.domain = domain
        self.url = url
        self.disclaimer = disclaimer
    }
}

public struct CoReaderMessage: Identifiable, Equatable, Sendable {
    public let id: String
    public let isUser: Bool
    public let text: String
    public let selectedQuote: String?
    public let evidenceKind: CoReaderEvidenceKind
    public let citations: [CoReaderCitation]
    public let externalSources: [CoReaderExternalSource]
    public let strippedCitationCount: Int
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString,
        isUser: Bool,
        text: String,
        selectedQuote: String? = nil,
        evidenceKind: CoReaderEvidenceKind = .inArticle,
        citations: [CoReaderCitation] = [],
        externalSources: [CoReaderExternalSource] = [],
        strippedCitationCount: Int = 0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.isUser = isUser
        self.text = text
        self.selectedQuote = selectedQuote
        self.evidenceKind = evidenceKind
        self.citations = citations
        self.externalSources = externalSources
        self.strippedCitationCount = strippedCitationCount
        self.createdAt = createdAt
    }
}

public enum CoReaderGroundingGate {
    /// Defensive client-side Citation Grounding Gate: strips any citation whose `locatorID`
    /// does not exist in the article's canonical `ContentBlock` list.
    public static func verifyCitations(
        _ rawCitations: [CoReaderCitation],
        validBlocks: [ContentBlock]
    ) -> (verified: [CoReaderCitation], strippedCount: Int) {
        let validIDs = Set(validBlocks.map(\.locatorID))
        var verified: [CoReaderCitation] = []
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
    ) -> CoReaderMessage {
        let blocks = ArticleEditorialMetadata.enrichedBlocks(for: item)
        let candidateBlocks: [ContentBlock] = {
            if let selectedBlock {
                let others = blocks.filter { $0.locatorID != selectedBlock.locatorID && $0.blockType != "heading" }
                return [selectedBlock] + Array(others.prefix(1))
            }
            return Array(blocks.filter { $0.blockType != "heading" }.prefix(2))
        }()

        let rawCitations = candidateBlocks.enumerated().map { idx, block in
            CoReaderCitation(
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
            return CoReaderMessage(
                isUser: false,
                text: reply,
                evidenceKind: .inArticle,
                citations: verified,
                externalSources: [],
                strippedCitationCount: stripped
            )
        }

        let focusExcerpt = candidateBlocks.first?.plainText ?? item.summary
        let inArticleAnswer: String
        if responseLanguage == .zhHans {
            inArticleAnswer = "根据本文内容 [1]，作者的核心观点围绕「\(String(focusExcerpt.prefix(70)))…」展开。\(verified.count > 1 ? "同时在后文 [2] 中进一步补充了这一论点的实践意义。" : "")点击下方引用标签可直接跳转回原文对应段落进行核验。"
        } else {
            inArticleAnswer = "Based on the article [1], the author centers this point on \"\(String(focusExcerpt.prefix(90)))…\".\(verified.count > 1 ? " A follow-up passage [2] reinforces how this applies in practice." : "") Tap any citation pill below to jump directly to the exact paragraph in the reader."
        }

        if asksExternal && allowExternalContext {
            let external = [
                CoReaderExternalSource(
                    title: "Broader Editorial & Technical Context",
                    domain: "external-reference",
                    url: item.canonicalURL,
                    disclaimer: "External Context — clearly separated from what the author wrote in this article."
                )
            ]
            return CoReaderMessage(
                isUser: false,
                text: inArticleAnswer,
                evidenceKind: .externalRetrieval,
                citations: verified,
                externalSources: external,
                strippedCitationCount: stripped
            )
        }

        return CoReaderMessage(
            isUser: false,
            text: inArticleAnswer,
            evidenceKind: .inArticle,
            citations: verified,
            externalSources: [],
            strippedCitationCount: stripped
        )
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
        case .epub: return "DRM-free EPUB 2/3 with TOC & CFI locator bridge"
        case .pdf: return "DRM-free PDF with PDFKit + reflowable text mode"
        }
    }
}

