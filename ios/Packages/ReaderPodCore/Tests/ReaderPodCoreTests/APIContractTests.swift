import Foundation
import Testing
@testable import ReaderPodCore

// MARK: - Golden Edge API Contract DTOs
// Mirror the exact wire JSON contracts emitted by `infra/workers/extract.ts`,
// `infra/workers/authors.ts`, and `infra/workers/index.ts`.

private struct EdgeExtractionQualitySignalsDTO: Decodable, Equatable, Sendable {
    let rawImgCount: Int
    let extractedImageCount: Int
    let hasCoverImage: Bool
    let wordCount: Int
    let imageRetentionRatio: Double

    enum CodingKeys: String, CodingKey {
        case rawImgCount = "raw_img_count"
        case extractedImageCount = "extracted_image_count"
        case hasCoverImage = "has_cover_image"
        case wordCount = "word_count"
        case imageRetentionRatio = "image_retention_ratio"
    }
}

private struct EdgeExtractResponseDTO: Decodable, Equatable, Sendable {
    let title: String
    let authors: [String]
    let authorID: String?
    let authorAvatarURL: String?
    let authorProfileURL: String?
    let summary: String
    let heroImageURL: String?
    let publishedAt: String?
    let estimatedReadingMinutes: Int
    let blocks: [ContentBlock]
    let qualitySignals: EdgeExtractionQualitySignalsDTO
    let extractorProvider: String?
    let skippedProviders: [String]?
    let accessState: String
    let paywallPolicy: String
    let isPaywallAllowlisted: Bool?
    let canonicalURL: String?

    enum CodingKeys: String, CodingKey {
        case title
        case authors
        case authorID = "author_id"
        case authorAvatarURL = "author_avatar_url"
        case authorProfileURL = "author_profile_url"
        case summary
        case heroImageURL = "hero_image_url"
        case publishedAt = "published_at"
        case estimatedReadingMinutes = "estimated_reading_minutes"
        case blocks
        case qualitySignals = "quality_signals"
        case extractorProvider = "extractor_provider"
        case skippedProviders = "skipped_providers"
        case accessState = "access_state"
        case paywallPolicy = "paywall_policy"
        case isPaywallAllowlisted = "is_paywall_allowlisted"
        case canonicalURL = "canonical_url"
    }
}

private struct EdgeAuthorResolvedArticleDTO: Decodable, Equatable, Sendable {
    let title: String
    let url: String
    let publishedAt: String?
    let summary: String?
    let sourceName: String?

    enum CodingKeys: String, CodingKey {
        case title
        case url
        case publishedAt = "published_at"
        case summary
        case sourceName = "source_name"
    }
}

private struct EdgeAuthorResolveResponseDTO: Decodable, Equatable, Sendable {
    let domain: String
    let displayName: String
    let isPersonalSite: Bool
    let avatarURL: String?
    let feedURL: String?
    let articles: [EdgeAuthorResolvedArticleDTO]
    let source: String
    let avatarSource: String
    let avatarLicense: String?
    let avatarAttribution: String?
    let sameAs: [String]
    let bio: String?

    enum CodingKeys: String, CodingKey {
        case domain
        case displayName = "display_name"
        case isPersonalSite = "is_personal_site"
        case avatarURL = "avatar_url"
        case feedURL = "feed_url"
        case articles
        case source
        case avatarSource = "avatar_source"
        case avatarLicense = "avatar_license"
        case avatarAttribution = "avatar_attribution"
        case sameAs = "same_as"
        case bio
    }
}

private struct EdgeBlockTranslationDTO: Decodable, Equatable, Sendable {
    let locatorID: String
    let translatedText: String

    enum CodingKeys: String, CodingKey {
        case locatorID = "locator_id"
        case translatedText = "translated_text"
    }
}

private struct EdgeBlockTranslationResponseDTO: Decodable, Equatable, Sendable {
    let targetLang: String
    let providerModel: String
    let validatedCount: Int
    let retriedCount: Int
    let blocks: [EdgeBlockTranslationDTO]

    enum CodingKeys: String, CodingKey {
        case targetLang = "target_lang"
        case providerModel = "provider_model"
        case validatedCount = "validated_count"
        case retriedCount = "retried_count"
        case blocks
    }
}

private struct EdgeFolioCitationDTO: Decodable, Equatable, Sendable {
    let locatorID: String
    let quotedText: String?

    enum CodingKeys: String, CodingKey {
        case locatorID = "locator_id"
        case quotedText = "quoted_text"
    }
}

private struct EdgeFolioGroundingSourceDTO: Decodable, Equatable, Sendable {
    let title: String
    let url: String
}

private struct EdgeFolioAskResponseDTO: Decodable, Equatable, Sendable {
    let providerModel: String
    let mode: String
    let answerMarkdown: String
    let citations: [EdgeFolioCitationDTO]
    let groundingUsed: Bool
    let groundingQueries: [String]?
    let groundingSources: [EdgeFolioGroundingSourceDTO]

    enum CodingKeys: String, CodingKey {
        case providerModel = "provider_model"
        case mode
        case answerMarkdown = "answer_markdown"
        case citations
        case groundingUsed = "grounding_used"
        case groundingQueries = "grounding_queries"
        case groundingSources = "grounding_sources"
    }
}

@Suite("Client–Server API Golden Contract Tests")
struct APIContractTests {

    // MARK: - POST /v1/extract

    @Test("Decodes golden /v1/extract public_full payload with quality_signals and paywall_policy")
    func decodesExtractPublicFullGoldenPayload() throws {
        let json = """
        {
          "title": "How to Do Great Work",
          "authors": ["Paul Graham"],
          "author_avatar_url": "https://unavatar.io/x/paulg",
          "summary": "Practical principles for choosing and pursuing ambitious work.",
          "hero_image_url": "https://paulgraham.com/images/greatwork-cover.jpg",
          "published_at": "2023-07-01T00:00:00Z",
          "estimated_reading_minutes": 28,
          "blocks": [
            {
              "locator_id": "blk_v1_0000_a591a6d4",
              "position": 0,
              "block_type": "heading",
              "level": 1,
              "plain_text": "How to Do Great Work",
              "media_ref": null
            },
            {
              "locator_id": "blk_v1_0001_f91e3a20",
              "position": 1,
              "block_type": "paragraph",
              "level": null,
              "plain_text": "Curiosity is the best guide. Your curiosity never lies.",
              "media_ref": null
            },
            {
              "locator_id": "blk_v1_0002_11aa22bb",
              "position": 2,
              "block_type": "image",
              "level": null,
              "plain_text": "Diagram of curiosity paths",
              "media_ref": "https://paulgraham.com/images/diagram.png"
            }
          ],
          "quality_signals": {
            "raw_img_count": 2,
            "extracted_image_count": 2,
            "has_cover_image": true,
            "word_count": 10240,
            "image_retention_ratio": 1.0
          },
          "extractor_provider": "readability",
          "skipped_providers": [],
          "access_state": "public_full",
          "paywall_policy": "open_web",
          "is_paywall_allowlisted": false,
          "canonical_url": "https://paulgraham.com/greatwork.html"
        }
        """

        let decoded = try ReaderPodAPIClient.makeDecoder().decode(
            EdgeExtractResponseDTO.self,
            from: Data(json.utf8)
        )

        #expect(decoded.title == "How to Do Great Work")
        #expect(decoded.authors == ["Paul Graham"])
        #expect(decoded.accessState == "public_full")
        #expect(decoded.paywallPolicy == "open_web")
        #expect(decoded.qualitySignals.rawImgCount == 2)
        #expect(decoded.qualitySignals.extractedImageCount == 2)
        #expect(decoded.qualitySignals.hasCoverImage == true)
        #expect(decoded.qualitySignals.wordCount == 10_240)
        #expect(decoded.qualitySignals.imageRetentionRatio == 1.0)
        #expect(decoded.blocks.count == 3)
        #expect(decoded.blocks[2].mediaRef == "https://paulgraham.com/images/diagram.png")
    }

    @Test("Decodes golden /v1/extract paywall allowlist_handoff payload")
    func decodesExtractPaywallHandoffGoldenPayload() throws {
        let json = """
        {
          "title": "Inside the Global Chip Supply Chain",
          "authors": ["WSJ Staff"],
          "author_avatar_url": null,
          "summary": "Only the public preview excerpt is available without publisher authorization.",
          "hero_image_url": null,
          "published_at": "2026-11-15T14:30:00Z",
          "estimated_reading_minutes": 1,
          "blocks": [
            {
              "locator_id": "blk_v1_0000_00112233",
              "position": 0,
              "block_type": "paragraph",
              "level": null,
              "plain_text": "Only the public preview excerpt is available without publisher authorization.",
              "media_ref": null
            }
          ],
          "quality_signals": {
            "raw_img_count": 0,
            "extracted_image_count": 0,
            "has_cover_image": false,
            "word_count": 12,
            "image_retention_ratio": 1.0
          },
          "extractor_provider": "readability",
          "skipped_providers": ["firecrawl", "exa"],
          "access_state": "paywall_preview",
          "paywall_policy": "allowlist_handoff",
          "is_paywall_allowlisted": false,
          "canonical_url": "https://www.wsj.com/tech/chips"
        }
        """

        let decoded = try ReaderPodAPIClient.makeDecoder().decode(
            EdgeExtractResponseDTO.self,
            from: Data(json.utf8)
        )

        #expect(decoded.accessState == "paywall_preview")
        #expect(decoded.paywallPolicy == "allowlist_handoff")
        #expect(decoded.isPaywallAllowlisted == false)
        #expect(decoded.skippedProviders == ["firecrawl", "exa"])
        #expect(decoded.blocks.count == 1)
    }

    // MARK: - GET /v1/authors/resolve

    @Test("Decodes golden /v1/authors/resolve payload with articles and portrait metadata")
    func decodesAuthorsResolveGoldenPayload() throws {
        let json = """
        {
          "domain": "oliverburkeman.com",
          "display_name": "Oliver Burkeman",
          "is_personal_site": true,
          "avatar_url": "https://www.oliverburkeman.com/avatar.jpg",
          "feed_url": "https://www.oliverburkeman.com/feed.xml",
          "articles": [
            {
              "title": "Treat your to-read pile like a river",
              "url": "https://www.oliverburkeman.com/river",
              "published_at": "2024-09-10T08:00:00Z",
              "summary": "A calmer mental model for reading queues.",
              "source_name": "Oliver Burkeman"
            }
          ],
          "source": "json_ld_author_image",
          "avatar_source": "json_ld_author_image",
          "avatar_license": "first_party",
          "avatar_attribution": null,
          "same_as": ["https://x.com/oliverburkeman"],
          "bio": "Author of Four Thousand Weeks."
        }
        """

        let decoded = try ReaderPodAPIClient.makeDecoder().decode(
            EdgeAuthorResolveResponseDTO.self,
            from: Data(json.utf8)
        )

        #expect(decoded.domain == "oliverburkeman.com")
        #expect(decoded.displayName == "Oliver Burkeman")
        #expect(decoded.isPersonalSite == true)
        #expect(decoded.avatarSource == "json_ld_author_image")
        #expect(decoded.avatarLicense == "first_party")
        #expect(decoded.articles.count == 1)
        #expect(decoded.articles.first?.url == "https://www.oliverburkeman.com/river")
        #expect(decoded.sameAs == ["https://x.com/oliverburkeman"])
    }

    @Test("Decodes Author Registry V2 /v1/authors/{author_id} contract via ReaderPodCore AuthorResolveResponseDTO")
    func decodesAuthorRegistryV2GoldenPayload() throws {
        let json = """
        {
          "author_id": "auth_oliver_burkeman",
          "domain": "oliverburkeman.com",
          "display_name": "Oliver Burkeman",
          "is_personal_site": true,
          "avatar_url": "https://api.readerpod.app/v1/authors/avatar/ob.webp",
          "avatar_source": "r2_mirror",
          "avatar_license": "first_party",
          "avatar_attribution": null,
          "feed_url": "https://www.oliverburkeman.com/feed.xml",
          "bio": "Author of Four Thousand Weeks.",
          "same_as": ["https://x.com/oliverburkeman"],
          "articles": [
            {
              "title": "Treat your to-read pile like a river",
              "url": "https://www.oliverburkeman.com/river",
              "published_at": "2024-09-10T08:00:00Z",
              "summary": "A calmer mental model for reading queues.",
              "source_name": "Oliver Burkeman",
              "cover_image_url": "https://www.oliverburkeman.com/river.jpg"
            }
          ],
          "article_count": 12,
          "source": "registry_cache",
          "enrichment_layer": "registry_cache",
          "enrichment_status": "completed",
          "stale_while_revalidate": false,
          "cached_at": "2026-12-09T08:00:00Z",
          "identity_conflict": false
        }
        """

        let decoded = try ReaderPodAPIClient.makeDecoder().decode(
            AuthorResolveResponseDTO.self,
            from: Data(json.utf8)
        )
        #expect(decoded.authorID == "auth_oliver_burkeman")
        #expect(decoded.articleCount == 12)
        #expect(decoded.enrichmentLayer == "registry_cache")
        #expect(decoded.enrichmentStatus == "completed")
        #expect(decoded.staleWhileRevalidate == false)
        #expect(decoded.identityConflict == false)
    }

    // MARK: - POST /v1/translations/blocks

    @Test("Decodes golden /v1/translations/blocks payload and ReaderPodCore ArticleTranslationPayload")
    func decodesTranslationsBlocksGoldenPayload() throws {
        let edgeJSON = """
        {
          "target_lang": "zh-Hans",
          "provider_model": "google-vertex-ai/gemini-3.8-flash",
          "validated_count": 2,
          "retried_count": 1,
          "blocks": [
            {
              "locator_id": "blk_v1_0000_a591a6d4",
              "translated_text": "如何做出伟大的工作"
            },
            {
              "locator_id": "blk_v1_0001_f91e3a20",
              "translated_text": "好奇心是最好的向导。你的好奇心从不说谎。"
            }
          ]
        }
        """

        let edgeDecoded = try ReaderPodAPIClient.makeDecoder().decode(
            EdgeBlockTranslationResponseDTO.self,
            from: Data(edgeJSON.utf8)
        )
        #expect(edgeDecoded.targetLang == "zh-Hans")
        #expect(edgeDecoded.validatedCount == 2)
        #expect(edgeDecoded.retriedCount == 1)
        #expect(edgeDecoded.blocks.count == 2)
        #expect(edgeDecoded.blocks[0].locatorID == "blk_v1_0000_a591a6d4")

        // Also validate Django full ArticleTranslationPayload contract in ReaderPodCore
        let backendJSON = """
        {
          "article_id": "art-pg-greatwork",
          "content_version": 2,
          "source_lang": "en",
          "target_lang": "zh-Hans",
          "status": "completed",
          "completed_segments": 2,
          "total_segments": 2,
          "failed_segment_indices": [],
          "disclosure_label": "Machine translated from en",
          "blocks": [
            {
              "locator_id": "blk_v1_0000_a591a6d4",
              "segment_index": 0,
              "status": "completed",
              "is_passthrough": false,
              "translated_text": "如何做出伟大的工作",
              "translated_rich_spans": [
                { "start": 0, "end": 4, "kind": "bold", "href": null }
              ]
            },
            {
              "locator_id": "blk_v1_0001_code0001",
              "segment_index": 1,
              "status": "skipped_passthrough",
              "is_passthrough": true,
              "translated_text": null,
              "translated_rich_spans": []
            }
          ]
        }
        """

        let backendDecoded = try ReaderPodAPIClient.makeDecoder().decode(
            ArticleTranslationPayload.self,
            from: Data(backendJSON.utf8)
        )
        #expect(backendDecoded.status == .completed)
        #expect(backendDecoded.blocks.count == 2)
        #expect(backendDecoded.blocks[1].status == .skippedPassthrough)
        #expect(backendDecoded.blocks[1].isPassthrough == true)
    }

    // MARK: - POST /v1/co-reader/co-reader/ask

    @Test("Decodes golden /v1/co-reader/co-reader/ask payload with citations and grounding_sources")
    func decodesFolioAskGoldenPayload() throws {
        let edgeJSON = """
        {
          "provider_model": "google-vertex-ai/gemini-3.8-flash",
          "mode": "qa",
          "answer_markdown": "Paul Graham argues that curiosity is the most reliable compass for picking ambitious work.",
          "citations": [
            {
              "locator_id": "blk_v1_0001_f91e3a20",
              "quoted_text": "Curiosity is the best guide. Your curiosity never lies."
            }
          ],
          "grounding_used": true,
          "grounding_queries": ["Paul Graham How to Do Great Work essay date"],
          "grounding_sources": [
            {
              "title": "How to Do Great Work — paulgraham.com",
              "url": "https://paulgraham.com/greatwork.html"
            }
          ]
        }
        """

        let decoded = try ReaderPodAPIClient.makeDecoder().decode(
            EdgeFolioAskResponseDTO.self,
            from: Data(edgeJSON.utf8)
        )
        #expect(decoded.mode == "qa")
        #expect(decoded.groundingUsed == true)
        #expect(decoded.groundingQueries == ["Paul Graham How to Do Great Work essay date"])
        #expect(decoded.groundingSources.count == 1)
        #expect(decoded.groundingSources.first?.url == "https://paulgraham.com/greatwork.html")
        #expect(decoded.citations.first?.locatorID == "blk_v1_0001_f91e3a20")

        // Also validate ReaderPodCore FolioMessage + CitationGroundingValidator contract
        let coreMessageJSON = """
        {
          "id": "msg-001",
          "thread_id": "thr-001",
          "role": "assistant",
          "action_kind": "qa",
          "response_language": "zh-Hans",
          "selected_locator_ids": ["blk_v1_0001_f91e3a20"],
          "selected_quote": "Curiosity is the best guide.",
          "content_markdown": "文章指出好奇心是最好的向导 [1]。外部背景见 [2]。",
          "answer_sections": [
            {
              "evidence_kind": "in_article",
              "body_markdown": "文章指出好奇心是最好的向导 [1]。",
              "citation_indices": [1],
              "unverified_flag": false
            },
            {
              "evidence_kind": "external_retrieval",
              "body_markdown": "外部背景见 [2]。",
              "citation_indices": [2],
              "unverified_flag": false
            }
          ],
          "citations": [
            {
              "citation_index": 1,
              "locator_id": "blk_v1_0001_f91e3a20",
              "evidence_kind": "in_article",
              "quoted_snippet": "Curiosity is the best guide.",
              "title": null,
              "url": null,
              "verified": true
            },
            {
              "citation_index": 2,
              "locator_id": null,
              "evidence_kind": "external_retrieval",
              "quoted_snippet": "Published July 2023",
              "title": "paulgraham.com",
              "url": "https://paulgraham.com/greatwork.html",
              "verified": true
            }
          ],
          "status": "completed",
          "verification_status": "all_verified",
          "stripped_citation_count": 0,
          "created_at": "2026-12-08T12:00:00Z"
        }
        """

        let message = try ReaderPodAPIClient.makeDecoder().decode(
            FolioMessage.self,
            from: Data(coreMessageJSON.utf8)
        )
        let validation = CitationGroundingValidator.validate(
            message: message,
            validLocatorIDs: ["blk_v1_0001_f91e3a20"]
        )
        #expect(validation.verificationStatus == .allVerified)
        #expect(validation.inArticleCitations.count == 1)
        #expect(validation.externalKnowledgeCitations.count == 1)
        #expect(validation.strippedCitations.isEmpty)
    }

    // MARK: - Breaking Schema Drift Detection

    @Test("Rejects breaking field renames on /v1/extract contract immediately")
    func rejectsBreakingSchemaDrift() {
        let brokenJSON = """
        {
          "title": "Broken Payload",
          "authors": [],
          "summary": "Missing quality_signals and paywall_policy",
          "estimated_reading_minutes": 3,
          "blocks": [],
          "access_state": "public_full"
        }
        """

        #expect(throws: DecodingError.self) {
            _ = try ReaderPodAPIClient.makeDecoder().decode(
                EdgeExtractResponseDTO.self,
                from: Data(brokenJSON.utf8)
            )
        }
    }
}
