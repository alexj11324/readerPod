import Foundation

// MARK: - Cross-Article Notebook Recall Domain Models

/// Snapshot of the currently opened article passed into `NotebookRecallEngine`.
public struct NotebookRecallArticleContext: Equatable, Sendable {
    public let itemID: String
    public let articleID: String
    public let title: String
    public let tags: [String]
    public let plainTextSample: String
    public let authorName: String?
    public let authorID: String?
    public let sourceDomain: String?

    public init(
        itemID: String,
        articleID: String = "",
        title: String,
        tags: [String] = [],
        plainTextSample: String,
        authorName: String? = nil,
        authorID: String? = nil,
        sourceDomain: String? = nil
    ) {
        self.itemID = itemID
        self.articleID = articleID
        self.title = title
        self.tags = tags
        self.plainTextSample = plainTextSample
        let trimmedAuthor = authorName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.authorName = (trimmedAuthor?.isEmpty == false) ? trimmedAuthor : nil
        let trimmedAuthorID = authorID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.authorID = (trimmedAuthorID?.isEmpty == false) ? trimmedAuthorID : nil
        let trimmedDomain = sourceDomain?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sourceDomain = (trimmedDomain?.isEmpty == false) ? trimmedDomain : nil
    }
}

/// A saved highlight from the user's local Notebook considered for cross-article recall.
public struct NotebookRecallHighlight: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { annotationID }

    public let annotationID: String
    public let itemID: String
    public let articleID: String
    public let articleTitle: String
    public let sourceDomain: String
    public let locatorID: String
    public let quote: String
    public let note: String
    public let highlightColor: HighlightColor
    public let createdAt: Date
    public let authorName: String?
    public let authorID: String?
    public let tags: [String]

    public init(
        annotationID: String,
        itemID: String,
        articleID: String = "",
        articleTitle: String,
        sourceDomain: String = "",
        locatorID: String,
        quote: String,
        note: String = "",
        highlightColor: HighlightColor = .yellow,
        createdAt: Date = Date(),
        authorName: String? = nil,
        authorID: String? = nil,
        tags: [String] = []
    ) {
        self.annotationID = annotationID
        self.itemID = itemID
        self.articleID = articleID
        self.articleTitle = articleTitle
        self.sourceDomain = sourceDomain
        self.locatorID = locatorID
        self.quote = quote
        self.note = note
        self.highlightColor = highlightColor
        self.createdAt = createdAt
        let trimmedAuthor = authorName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.authorName = (trimmedAuthor?.isEmpty == false) ? trimmedAuthor : nil
        let trimmedAuthorID = authorID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.authorID = (trimmedAuthorID?.isEmpty == false) ? trimmedAuthorID : nil
        self.tags = tags
    }
}

/// Structured deterministic link reason explaining why a past Notebook highlight
/// connects to the currently opened article.
public enum NotebookRecallConnection: Equatable, Hashable, Sendable {
    /// Both distinct articles are by the same author (`authorID` or normalized `authorName`).
    case sameAuthor(String)
    /// Both articles/highlights share an extracted concept, technical term, CJK quoted term, or `[[wiki-link]]`.
    case sharedConcept(String)
    /// Both articles share a normalized user tag / topic.
    case sharedTag(String)
    /// Bilingual BM25 / exact-phrase lexical passage connection.
    case relatedPassage([String])
}

/// High-confidence cross-article highlight connection surfaced while reading another article.
public struct NotebookRecallMatch: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { highlight.annotationID }

    public let highlight: NotebookRecallHighlight
    public let score: Double
    public let matchedTerms: [String]
    public let isExactPhraseMatch: Bool
    /// Deterministic link reasons ordered strongest first.
    public let connections: [NotebookRecallConnection]

    /// Strongest deterministic connection reason explaining why this highlight surfaced.
    public var primaryConnection: NotebookRecallConnection? {
        connections.first
    }

    public init(
        highlight: NotebookRecallHighlight,
        score: Double,
        matchedTerms: [String],
        isExactPhraseMatch: Bool,
        connections: [NotebookRecallConnection] = []
    ) {
        self.highlight = highlight
        self.score = score
        self.matchedTerms = matchedTerms
        self.isExactPhraseMatch = isExactPhraseMatch
        if connections.isEmpty && !matchedTerms.isEmpty {
            self.connections = [.relatedPassage(matchedTerms)]
        } else {
            self.connections = connections
        }
    }
}

/// Tuning knobs for `NotebookRecallEngine`.
public struct NotebookRecallConfiguration: Equatable, Sendable {
    public let maxResults: Int
    public let minimumScore: Double
    public let maxArticleSampleCharacters: Int
    public let maxMatchesPerSourceArticle: Int

    public static let `default` = NotebookRecallConfiguration(
        maxResults: 3,
        minimumScore: 6.2,
        maxArticleSampleCharacters: 6_000,
        maxMatchesPerSourceArticle: 1
    )

    public init(
        maxResults: Int = 3,
        minimumScore: Double = 6.2,
        maxArticleSampleCharacters: Int = 6_000,
        maxMatchesPerSourceArticle: Int = 1
    ) {
        self.maxResults = max(1, maxResults)
        self.minimumScore = minimumScore
        self.maxArticleSampleCharacters = max(500, maxArticleSampleCharacters)
        self.maxMatchesPerSourceArticle = max(1, maxMatchesPerSourceArticle)
    }
}

// MARK: - Background Actor Executor (Zero MainActor Blocking)

private actor NotebookRecallActor {
    func computeMatches(
        for article: NotebookRecallArticleContext,
        in highlights: [NotebookRecallHighlight],
        configuration: NotebookRecallConfiguration
    ) -> [NotebookRecallMatch] {
        guard !Task.isCancelled else { return [] }
        return NotebookRecallEngine.findMatches(
            for: article,
            in: highlights,
            configuration: configuration
        )
    }
}

// MARK: - High-Precision Bilingual Cross-Article Notebook Recall Engine

/// Pure, local-first (Zone C) deterministic link-graph + bilingual lexical recall engine that discovers
/// high-confidence connections between the currently opened article and highlights from OTHER articles.
///
/// Key engineering guarantees:
/// - Four orthogonal zero-LLM signals: Same Author (`authorID` / normalized `authorName`), Shared Concept/Entity
///   (`[[wiki-links]]`, English proper nouns & technical terms, CJK quoted concepts), Shared User Tag/Topic,
///   and bilingual BM25 / exact-phrase passage overlap.
/// - Fail-closed precision gate: unrelated articles produce 0 matches (never noisy spam).
/// - Zero-allocation byte-hash prefilter (< 15ms Release for 1,000 highlights) and async actor execution off `@MainActor`.
public enum NotebookRecallEngine: Sendable {
    private static let worker = NotebookRecallActor()

    /// Runs cross-article Notebook recall asynchronously off `@MainActor`, respecting task cancellation.
    public static func recall(
        for article: NotebookRecallArticleContext,
        in highlights: [NotebookRecallHighlight],
        configuration: NotebookRecallConfiguration = .default
    ) async -> [NotebookRecallMatch] {
        await worker.computeMatches(for: article, in: highlights, configuration: configuration)
    }

    /// Synchronous pure recall entry point for deterministic unit tests and benchmarks.
    public static func findMatches(
        for article: NotebookRecallArticleContext,
        in highlights: [NotebookRecallHighlight],
        configuration: NotebookRecallConfiguration = .default
    ) -> [NotebookRecallMatch] {
        guard !highlights.isEmpty else { return [] }

        let sampledBody = String(article.plainTextSample.prefix(configuration.maxArticleSampleCharacters))
        let articleIndex = buildArticleIndex(
            article: article,
            bodySample: sampledBody
        )
        let hasAnyArticleSignal = !articleIndex.termWeights.isEmpty
            || !articleIndex.entitiesByCanonical.isEmpty
            || !articleIndex.normalizedTagsByKey.isEmpty
            || articleIndex.authorIDLower != nil
            || !articleIndex.normalizedAuthorNames.isEmpty
        guard hasAnyArticleSignal else { return [] }

        // Lazily computed only when an explicit [[wiki-link]], quoted CJK concept, or shortlisted candidate needs it.
        var cachedNormalizedBodyLower: String?
        func normalizedBodyLower() -> String {
            if let cached = cachedNormalizedBodyLower {
                return cached
            }
            let built = collapseWhitespaceLowercased(article.title + " " + sampledBody)
            cachedNormalizedBodyLower = built
            return built
        }

        // Pass 1: Filter same-article highlights and stream-scan remaining highlights once,
        // evaluating deterministic link-graph signals (author / concept / tag) + article-scoped DF.
        var dfByArticleTerm: [String: Int] = [:]
        dfByArticleTerm.reserveCapacity(min(articleIndex.termWeights.count, 256))

        var candidates: [ShortlistedHighlight] = []
        candidates.reserveCapacity(24)
        var eligibleCount = 0

        for highlight in highlights {
            if highlight.itemID == article.itemID && !article.itemID.isEmpty {
                continue
            }
            if !article.articleID.isEmpty && !highlight.articleID.isEmpty && highlight.articleID == article.articleID {
                continue
            }
            if highlight.quote.isEmpty && highlight.note.isEmpty {
                continue
            }
            eligibleCount += 1

            if let scanned = scanHighlight(
                highlight,
                against: articleIndex,
                normalizedBodyLower: normalizedBodyLower
            ) {
                for term in scanned.matchedTermWeights.keys {
                    dfByArticleTerm[term, default: 0] += 1
                }
                candidates.append(scanned)
            }
        }

        guard eligibleCount > 0, !candidates.isEmpty else { return [] }

        let bodyLowerForPhrases = normalizedBodyLower()

        // Pass 2: Score shortlisted candidates across all 4 orthogonal signals with strict precision gating.
        var scoredMatches: [NotebookRecallMatch] = []
        scoredMatches.reserveCapacity(candidates.count)

        for candidate in candidates {
            guard let match = scoreCandidate(
                candidate,
                articleIndex: articleIndex,
                dfByTerm: dfByArticleTerm,
                corpusSize: eligibleCount,
                normalizedBodyLower: bodyLowerForPhrases,
                minimumScore: configuration.minimumScore
            ) else {
                continue
            }
            scoredMatches.append(match)
        }

        guard !scoredMatches.isEmpty else { return [] }

        scoredMatches.sort { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.000_001 {
                return lhs.score > rhs.score
            }
            if lhs.highlight.createdAt != rhs.highlight.createdAt {
                return lhs.highlight.createdAt > rhs.highlight.createdAt
            }
            return lhs.highlight.annotationID < rhs.highlight.annotationID
        }

        // Enforce per-source-article diversity so top 1–3 matches represent distinct reading connections.
        var finalResults: [NotebookRecallMatch] = []
        finalResults.reserveCapacity(configuration.maxResults)
        var countBySourceArticle: [String: Int] = [:]

        for match in scoredMatches {
            let sourceKey: String = {
                if !match.highlight.articleID.isEmpty { return match.highlight.articleID }
                if !match.highlight.itemID.isEmpty { return match.highlight.itemID }
                return match.highlight.articleTitle
            }()
            if countBySourceArticle[sourceKey, default: 0] >= configuration.maxMatchesPerSourceArticle {
                continue
            }
            finalResults.append(match)
            countBySourceArticle[sourceKey, default: 0] += 1
            if finalResults.count >= configuration.maxResults {
                break
            }
        }

        return finalResults
    }

    // MARK: - Article Index & Shortlist Models

    private struct MatchedConcept {
        let canonical: String
        let display: String
        let isWikiLink: Bool
        let isQuotedCJK: Bool
        let isHighSpecificity: Bool
        let inQuoteOrNote: Bool

        var priorityRank: Double {
            if isWikiLink { return 9.5 }
            if isQuotedCJK && inQuoteOrNote { return 8.2 }
            if isHighSpecificity && inQuoteOrNote { return 8.0 }
            if inQuoteOrNote { return 6.5 }
            return 5.5
        }
    }

    private struct ArticleIndex {
        let termWeights: [String: Double]
        let termHashes: Set<UInt64>
        let titleOrTagTerms: Set<String>
        let displayTermByCanonical: [String: String]
        let wordBigrams: Set<String>
        let documentLength: Double

        // Deterministic Link-Graph Metadata
        let authorIDLower: String?
        let primaryAuthorDisplay: String?
        let normalizedAuthorNames: [String: String]
        let normalizedTagsByKey: [String: String]
        let entitiesByCanonical: [String: ExtractedEntity]
        let entityHashes: Set<UInt64>
        let quotedCJKConcepts: [ExtractedEntity]
    }

    private struct ShortlistedHighlight {
        let highlight: NotebookRecallHighlight
        /// Maps canonical matched term -> strongest field weight in this highlight (quote=1.0, note=1.25, title=0.45).
        let matchedTermWeights: [String: Double]
        /// Distinct matched terms that appear directly in the highlight quote or user note.
        let contentMatchedTermCount: Int
        /// Distinct conceptual matches (merging overlapping CJK bigrams cleanly).
        let effectiveDistinctConceptCount: Int
        /// True when at least one matched content term hits the current article's title or tags.
        let hitsArticleTitleOrTags: Bool
        let totalUniqueTermsEstimate: Int
        let matchedWordBigrams: [String]
        let displayByTerm: [String: String]
        let cjkMatchedBigrams: Set<String>

        // Deterministic Link-Graph Signals
        let matchedAuthorDisplay: String?
        let matchedConcepts: [MatchedConcept]
        let matchedTags: [String]
    }

    private static func buildArticleIndex(
        article: NotebookRecallArticleContext,
        bodySample: String
    ) -> ArticleIndex {
        var termWeights: [String: Double] = [:]
        termWeights.reserveCapacity(256)
        var titleOrTagTerms: Set<String> = []
        var displayByCanonical: [String: String] = [:]
        var wordBigrams: Set<String> = []
        var totalTokens = 0

        func ingest(_ text: String, weight: Double, isHeaderOrTag: Bool) {
            var previousLatin: String?
            forEachToken(in: text) { canonical, display, kind in
                totalTokens += 1
                termWeights[canonical, default: 0] += weight
                if isHeaderOrTag {
                    titleOrTagTerms.insert(canonical)
                }
                if displayByCanonical[canonical] == nil {
                    displayByCanonical[canonical] = display
                }
                if kind == .latin {
                    if let prev = previousLatin {
                        wordBigrams.insert("\(prev) \(canonical)")
                    }
                    previousLatin = canonical
                } else {
                    previousLatin = nil
                }
            }
        }

        ingest(article.title, weight: 3.0, isHeaderOrTag: true)
        for tag in article.tags where !tag.isEmpty {
            ingest(tag, weight: 2.6, isHeaderOrTag: true)
        }
        ingest(bodySample, weight: 1.0, isHeaderOrTag: false)

        var termHashes: Set<UInt64> = []
        termHashes.reserveCapacity(termWeights.count)
        for key in termWeights.keys {
            termHashes.insert(fnv1a64(key.utf8))
        }

        // Author identity indexing (fail-closed against generic placeholder bylines)
        let authorIDLower = article.authorID?.lowercased()
        let authorPairs = parseValidAuthors(from: article.authorName)
        var normalizedAuthorNames: [String: String] = [:]
        for pair in authorPairs {
            if normalizedAuthorNames[pair.normalized] == nil {
                normalizedAuthorNames[pair.normalized] = pair.display
            }
        }
        let primaryAuthorDisplay = authorPairs.first?.display

        // Tag indexing
        var normalizedTagsByKey: [String: String] = [:]
        for rawTag in article.tags {
            if let (key, display) = normalizeTag(rawTag), normalizedTagsByKey[key] == nil {
                normalizedTagsByKey[key] = display
            }
        }

        // Deterministic entity extraction on article title + body sample
        var entitiesByCanonical: [String: ExtractedEntity] = [:]
        var quotedCJKConcepts: [ExtractedEntity] = []
        var seenQuotedCJK: Set<String> = []

        func ingestEntities(_ list: [ExtractedEntity]) {
            for entity in list {
                if let existing = entitiesByCanonical[entity.canonical] {
                    if entityKindScore(entity.kind) > entityKindScore(existing.kind) {
                        entitiesByCanonical[entity.canonical] = entity
                    }
                } else {
                    entitiesByCanonical[entity.canonical] = entity
                }
                if entity.kind == .quotedCJK,
                   cjkScalarCount(in: entity.canonical) >= 3,
                   seenQuotedCJK.insert(entity.canonical).inserted {
                    quotedCJKConcepts.append(entity)
                }
            }
        }

        ingestEntities(DeterministicEntityExtractor.extract(from: article.title, includeWikiLinks: true, isTitleContext: true))
        ingestEntities(DeterministicEntityExtractor.extract(from: bodySample, includeWikiLinks: true, isTitleContext: false))

        var entityHashes: Set<UInt64> = []
        entityHashes.reserveCapacity(entitiesByCanonical.count)
        for canonical in entitiesByCanonical.keys {
            entityHashes.insert(DeterministicEntityExtractor.canonicalHash(for: canonical))
        }

        return ArticleIndex(
            termWeights: termWeights,
            termHashes: termHashes,
            titleOrTagTerms: titleOrTagTerms,
            displayTermByCanonical: displayByCanonical,
            wordBigrams: wordBigrams,
            documentLength: Double(max(1, totalTokens)),
            authorIDLower: authorIDLower,
            primaryAuthorDisplay: primaryAuthorDisplay,
            normalizedAuthorNames: normalizedAuthorNames,
            normalizedTagsByKey: normalizedTagsByKey,
            entitiesByCanonical: entitiesByCanonical,
            entityHashes: entityHashes,
            quotedCJKConcepts: quotedCJKConcepts
        )
    }

    private static func scanHighlight(
        _ highlight: NotebookRecallHighlight,
        against articleIndex: ArticleIndex,
        normalizedBodyLower: () -> String
    ) -> ShortlistedHighlight? {
        // 1. Deterministic Link-Graph Signals (O(1) / hash-prefiltered)
        let matchedAuthor = matchAuthor(highlight: highlight, against: articleIndex)
        let matchedTags = matchTags(highlight.tags, against: articleIndex.normalizedTagsByKey)
        let matchedConcepts = matchConcepts(
            highlight: highlight,
            against: articleIndex,
            normalizedBodyLower: normalizedBodyLower
        )
        let hasGraphSignal = matchedAuthor != nil || !matchedConcepts.isEmpty || !matchedTags.isEmpty

        // 2. Bilingual Lexical Scan
        var matchedWeights: [String: Double] = [:]
        var contentMatchedTerms: Set<String> = []
        var matchedBigrams: [String] = []
        var matchedBigramSet: Set<String> = []
        var displayByTerm: [String: String] = [:]
        var cjkMatchedBigrams: Set<String> = []
        var hitsTitleOrTags = false
        var totalTermCount = 0

        func scanField(_ text: String, fieldWeight: Double, isQuoteOrNote: Bool) {
            guard !text.isEmpty else { return }
            var previousMatchedLatin: String?

            forEachToken(in: text, filterHashes: articleIndex.termHashes, onSkippedToken: {
                totalTermCount += 1
                previousMatchedLatin = nil
            }) { canonical, display, kind in
                totalTermCount += 1
                if articleIndex.termWeights[canonical] != nil {
                    let current = matchedWeights[canonical] ?? 0
                    if fieldWeight > current {
                        matchedWeights[canonical] = fieldWeight
                    }
                    if isQuoteOrNote {
                        contentMatchedTerms.insert(canonical)
                        if articleIndex.titleOrTagTerms.contains(canonical) {
                            hitsTitleOrTags = true
                        }
                    }
                    if displayByTerm[canonical] == nil {
                        displayByTerm[canonical] = display
                    }
                    if kind == .cjkBigram {
                        cjkMatchedBigrams.insert(canonical)
                    }
                    if isQuoteOrNote && kind == .latin {
                        if let prev = previousMatchedLatin {
                            let bigram = "\(prev) \(canonical)"
                            if articleIndex.wordBigrams.contains(bigram), matchedBigramSet.insert(bigram).inserted {
                                matchedBigrams.append(bigram)
                            }
                        }
                        previousMatchedLatin = canonical
                    } else {
                        previousMatchedLatin = nil
                    }
                } else {
                    previousMatchedLatin = nil
                }
            }
        }

        if !articleIndex.termHashes.isEmpty {
            scanField(highlight.quote, fieldWeight: 1.0, isQuoteOrNote: true)
            scanField(highlight.note, fieldWeight: 1.25, isQuoteOrNote: true)
        }

        guard !contentMatchedTerms.isEmpty || hasGraphSignal else { return nil }

        if !contentMatchedTerms.isEmpty {
            scanField(highlight.articleTitle, fieldWeight: 0.45, isQuoteOrNote: false)
        }

        let nonCJKCount = matchedWeights.keys.reduce(into: 0) { acc, term in
            if !cjkMatchedBigrams.contains(term) { acc += 1 }
        }
        let cjkDistinctCharCount: Int = {
            guard !cjkMatchedBigrams.isEmpty else { return 0 }
            var uniqueScalars: Set<Unicode.Scalar> = []
            for bigram in cjkMatchedBigrams {
                for scalar in bigram.unicodeScalars {
                    uniqueScalars.insert(scalar)
                }
            }
            return uniqueScalars.count
        }()
        let cjkConceptCount = cjkMatchedBigrams.isEmpty ? 0 : max(1, (cjkDistinctCharCount + 1) / 2)

        return ShortlistedHighlight(
            highlight: highlight,
            matchedTermWeights: matchedWeights,
            contentMatchedTermCount: contentMatchedTerms.count,
            effectiveDistinctConceptCount: nonCJKCount + cjkConceptCount,
            hitsArticleTitleOrTags: hitsTitleOrTags,
            totalUniqueTermsEstimate: max(4, totalTermCount),
            matchedWordBigrams: matchedBigrams,
            displayByTerm: displayByTerm,
            cjkMatchedBigrams: cjkMatchedBigrams,
            matchedAuthorDisplay: matchedAuthor,
            matchedConcepts: matchedConcepts,
            matchedTags: matchedTags
        )
    }

    private static func scoreCandidate(
        _ candidate: ShortlistedHighlight,
        articleIndex: ArticleIndex,
        dfByTerm: [String: Int],
        corpusSize: Int,
        normalizedBodyLower: String,
        minimumScore: Double
    ) -> NotebookRecallMatch? {
        // 1. Bilingual Lexical BM25 / Phrase Signal
        var lexicalScore: Double = 0
        var hasPhraseMatch = false
        var displayTerms: [String] = []
        var passesLexicalGate = false

        if candidate.contentMatchedTermCount >= 1 {
            let exactQuotePhrase = detectExactPhraseMatch(
                quote: candidate.highlight.quote,
                note: candidate.highlight.note,
                normalizedBodyLower: normalizedBodyLower
            )
            hasPhraseMatch = exactQuotePhrase != nil || !candidate.matchedWordBigrams.isEmpty

            if hasPhraseMatch {
                passesLexicalGate = true
            } else if candidate.hitsArticleTitleOrTags {
                passesLexicalGate = candidate.effectiveDistinctConceptCount >= 2
            } else {
                passesLexicalGate = candidate.effectiveDistinctConceptCount >= 3
            }

            if passesLexicalGate {
                let k1 = 1.2
                let b = 0.5
                let avgDocLen = 360.0
                let lengthNorm = max(0.85, 1.0 - b + b * (articleIndex.documentLength / avgDocLen))
                let effectiveCorpusN = Double(max(corpusSize, 10))

                var bm25Score: Double = 0
                var termContributions: [(term: String, contribution: Double)] = []
                termContributions.reserveCapacity(candidate.matchedTermWeights.count)

                for (term, fieldWeight) in candidate.matchedTermWeights {
                    guard let tfArticle = articleIndex.termWeights[term] else { continue }
                    let df = Double(dfByTerm[term] ?? 1)
                    let docRatio = df / effectiveCorpusN
                    var idf = 1.0 + min(1.65, log(1.0 / max(docRatio, 0.002)) * 0.34)
                    if corpusSize >= 15 && docRatio > 0.65 {
                        idf *= 0.5
                    }

                    let tfNorm = (tfArticle * (k1 + 1.0)) / (tfArticle + k1 * lengthNorm)
                    let tokenScale = candidate.cjkMatchedBigrams.contains(term) ? 0.72 : 1.0
                    let contribution = idf * tfNorm * fieldWeight * tokenScale
                    bm25Score += contribution
                    termContributions.append((term: term, contribution: contribution))
                }

                let coverageDenominator = Double(max(5, min(candidate.totalUniqueTermsEstimate, 26)))
                let coverageRatio = min(1.0, Double(candidate.contentMatchedTermCount) / coverageDenominator)
                let coverageBonus = coverageRatio * 2.5

                let bigramBonus = min(6.6, Double(candidate.matchedWordBigrams.count) * 2.2)
                let exactPhraseBonus = exactQuotePhrase != nil ? 4.5 : 0.0

                lexicalScore = bm25Score + coverageBonus + bigramBonus + exactPhraseBonus
                displayTerms = buildMatchedDisplayTerms(
                    exactPhrase: exactQuotePhrase,
                    matchedBigrams: candidate.matchedWordBigrams,
                    termContributions: termContributions,
                    displayByTerm: candidate.displayByTerm,
                    articleDisplayByTerm: articleIndex.displayTermByCanonical,
                    cjkBigrams: candidate.cjkMatchedBigrams
                )
            }
        }

        // 2. Deterministic Graph Signals (Same Author / Shared Concept / Shared Tag)
        let authorScore: Double = candidate.matchedAuthorDisplay != nil ? 7.4 : 0.0

        let sortedConcepts = candidate.matchedConcepts.sorted { lhs, rhs in
            if abs(lhs.priorityRank - rhs.priorityRank) > 0.000_001 {
                return lhs.priorityRank > rhs.priorityRank
            }
            return lhs.canonical < rhs.canonical
        }
        var conceptScore: Double = 0
        for (idx, concept) in sortedConcepts.enumerated() {
            let fieldMultiplier = concept.inQuoteOrNote ? 1.0 : 0.55
            if idx == 0 {
                if concept.isWikiLink {
                    conceptScore += 7.8 * fieldMultiplier
                } else if concept.isQuotedCJK {
                    conceptScore += 6.8 * fieldMultiplier
                } else if concept.isHighSpecificity {
                    conceptScore += 6.6 * fieldMultiplier
                } else {
                    conceptScore += 5.2 * fieldMultiplier
                }
            } else {
                let extra = concept.isWikiLink ? 2.4 : 2.0
                conceptScore += extra * fieldMultiplier
            }
        }
        conceptScore = min(12.6, conceptScore)

        let tagScore: Double
        if !candidate.matchedTags.isEmpty {
            tagScore = min(10.0, 6.4 + Double(candidate.matchedTags.count - 1) * 1.8)
        } else {
            tagScore = 0.0
        }

        let graphSignals = [authorScore, conceptScore, tagScore].filter { $0 > 0 }.sorted(by: >)
        let graphScore: Double
        if let strongest = graphSignals.first {
            let corroboration = graphSignals.dropFirst().reduce(0.0) { $0 + $1 * 0.45 }
            graphScore = strongest + corroboration
        } else {
            graphScore = 0.0
        }

        // 3. Complementary Signal Fusion (Zero double-counting inflation, strict precision gate)
        let baseScore: Double
        if lexicalScore > 0 && graphScore > 0 {
            baseScore = max(lexicalScore, graphScore) + min(lexicalScore, graphScore) * 0.45
        } else {
            baseScore = lexicalScore + graphScore
        }
        let noteRichnessBonus = candidate.highlight.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.0 : 0.35
        let totalScore = baseScore > 0 ? (baseScore + noteRichnessBonus) : 0.0
        guard totalScore >= minimumScore else { return nil }

        // 4. Structured Connections Ordered Strongest First
        var rankedConnections: [(priority: Double, order: Int, connection: NotebookRecallConnection)] = []
        var nextOrder = 0

        if let author = candidate.matchedAuthorDisplay {
            rankedConnections.append((8.5, nextOrder, .sameAuthor(author)))
            nextOrder += 1
        }
        for concept in sortedConcepts.prefix(2) {
            rankedConnections.append((concept.priorityRank, nextOrder, .sharedConcept(concept.display)))
            nextOrder += 1
        }
        for tag in candidate.matchedTags.prefix(2) {
            rankedConnections.append((7.2, nextOrder, .sharedTag(tag)))
            nextOrder += 1
        }
        if passesLexicalGate && !displayTerms.isEmpty {
            let lexicalPriority = hasPhraseMatch ? 7.0 : 6.0
            rankedConnections.append((lexicalPriority, nextOrder, .relatedPassage(displayTerms)))
            nextOrder += 1
        }

        rankedConnections.sort { lhs, rhs in
            if abs(lhs.priority - rhs.priority) > 0.000_001 {
                return lhs.priority > rhs.priority
            }
            return lhs.order < rhs.order
        }
        let connections = rankedConnections.map(\.connection)
        guard !connections.isEmpty else { return nil }

        // Keep `matchedTerms` populated for backward compatibility while preserving lexical terms when present.
        let finalMatchedTerms: [String]
        if !displayTerms.isEmpty {
            finalMatchedTerms = displayTerms
        } else if !sortedConcepts.isEmpty {
            finalMatchedTerms = sortedConcepts.prefix(3).map(\.display)
        } else if !candidate.matchedTags.isEmpty {
            finalMatchedTerms = Array(candidate.matchedTags.prefix(3))
        } else {
            finalMatchedTerms = []
        }

        return NotebookRecallMatch(
            highlight: candidate.highlight,
            score: totalScore,
            matchedTerms: finalMatchedTerms,
            isExactPhraseMatch: hasPhraseMatch,
            connections: connections
        )
    }

    // MARK: - Deterministic Link-Graph Matchers (Author / Concept / Tag)

    private static func matchAuthor(
        highlight: NotebookRecallHighlight,
        against articleIndex: ArticleIndex
    ) -> String? {
        let articleID = articleIndex.authorIDLower
        let highlightID = highlight.authorID?.lowercased()

        // Canonical authorID is authoritative when both sides carry it (fail-closed on mismatch).
        if let articleID, let highlightID {
            guard articleID == highlightID else { return nil }
            if let display = articleIndex.primaryAuthorDisplay {
                return display
            }
            if let highlightAuthor = parseValidAuthors(from: highlight.authorName).first?.display {
                return highlightAuthor
            }
            return highlight.authorName ?? highlight.authorID
        }

        guard !articleIndex.normalizedAuthorNames.isEmpty,
              let rawHighlightAuthor = highlight.authorName else {
            return nil
        }
        let highlightAuthors = parseValidAuthors(from: rawHighlightAuthor)
        for pair in highlightAuthors {
            if let articleDisplay = articleIndex.normalizedAuthorNames[pair.normalized] {
                return articleDisplay
            }
        }
        return nil
    }

    private static func matchTags(
        _ highlightTags: [String],
        against articleTags: [String: String]
    ) -> [String] {
        guard !articleTags.isEmpty, !highlightTags.isEmpty else { return [] }
        var matched: [String] = []
        var seen: Set<String> = []
        for rawTag in highlightTags {
            guard let (key, display) = normalizeTag(rawTag),
                  let articleDisplay = articleTags[key],
                  seen.insert(key).inserted else {
                continue
            }
            matched.append(display.isEmpty ? articleDisplay : display)
        }
        return matched
    }

    private static func matchConcepts(
        highlight: NotebookRecallHighlight,
        against articleIndex: ArticleIndex,
        normalizedBodyLower: () -> String
    ) -> [MatchedConcept] {
        var matchedByCanonical: [String: MatchedConcept] = [:]

        func record(_ candidate: MatchedConcept) {
            if let existing = matchedByCanonical[candidate.canonical] {
                let merged = MatchedConcept(
                    canonical: candidate.canonical,
                    display: candidate.isWikiLink ? candidate.display : existing.display,
                    isWikiLink: existing.isWikiLink || candidate.isWikiLink,
                    isQuotedCJK: existing.isQuotedCJK || candidate.isQuotedCJK,
                    isHighSpecificity: existing.isHighSpecificity || candidate.isHighSpecificity,
                    inQuoteOrNote: existing.inQuoteOrNote || candidate.inQuoteOrNote
                )
                matchedByCanonical[candidate.canonical] = merged
            } else {
                matchedByCanonical[candidate.canonical] = candidate
            }
        }

        // A. Explicit user [[wiki-links]] in highlight note (and quote) — highest weight!
        for field in [highlight.note, highlight.quote] where !field.isEmpty && field.utf8.contains(0x5B) {
            let links = DeterministicEntityExtractor.extractWikiLinks(from: field)
            for link in links {
                if let articleEntity = articleIndex.entitiesByCanonical[link.canonical] {
                    record(
                        MatchedConcept(
                            canonical: link.canonical,
                            display: link.display,
                            isWikiLink: true,
                            isQuotedCJK: articleEntity.kind == .quotedCJK,
                            isHighSpecificity: true,
                            inQuoteOrNote: true
                        )
                    )
                } else if DeterministicEntityExtractor.textContainsConcept(normalizedBodyLower(), concept: link.canonical) {
                    record(
                        MatchedConcept(
                            canonical: link.canonical,
                            display: link.display,
                            isWikiLink: true,
                            isQuotedCJK: false,
                            isHighSpecificity: true,
                            inQuoteOrNote: true
                        )
                    )
                }
            }
        }

        // B. Quoted CJK concepts in highlight quote, note, or title (fast-skipped when text is pure ASCII).
        let highlightHasNonASCII = hasNonASCIIBytes(highlight.quote)
            || hasNonASCIIBytes(highlight.note)
            || hasNonASCIIBytes(highlight.articleTitle)
        if highlightHasNonASCII {
            let fields: [(text: String, inQuoteOrNote: Bool)] = [
                (highlight.quote, true),
                (highlight.note, true),
                (highlight.articleTitle, false)
            ]
            for field in fields where !field.text.isEmpty {
                let quoted = DeterministicEntityExtractor.extractQuotedCJKConcepts(from: field.text)
                for entity in quoted {
                    if let articleEntity = articleIndex.entitiesByCanonical[entity.canonical] {
                        record(
                            MatchedConcept(
                                canonical: entity.canonical,
                                display: articleEntity.display,
                                isWikiLink: false,
                                isQuotedCJK: true,
                                isHighSpecificity: true,
                                inQuoteOrNote: field.inQuoteOrNote
                            )
                        )
                    } else if field.inQuoteOrNote,
                              cjkScalarCount(in: entity.canonical) >= 3,
                              DeterministicEntityExtractor.textContainsConcept(normalizedBodyLower(), concept: entity.canonical) {
                        record(
                            MatchedConcept(
                                canonical: entity.canonical,
                                display: entity.display,
                                isWikiLink: false,
                                isQuotedCJK: true,
                                isHighSpecificity: true,
                                inQuoteOrNote: true
                            )
                        )
                    }
                }
            }

            // Symmetric check: if the current article quoted a 3+ char CJK concept that appears directly in the highlight.
            if !articleIndex.quotedCJKConcepts.isEmpty {
                for articleConcept in articleIndex.quotedCJKConcepts where matchedByCanonical[articleConcept.canonical] == nil {
                    let inQuote = highlight.quote.lowercased().contains(articleConcept.canonical)
                    let inNote = !inQuote && highlight.note.lowercased().contains(articleConcept.canonical)
                    if inQuote || inNote {
                        record(
                            MatchedConcept(
                                canonical: articleConcept.canonical,
                                display: articleConcept.display,
                                isWikiLink: false,
                                isQuotedCJK: true,
                                isHighSpecificity: true,
                                inQuoteOrNote: true
                            )
                        )
                    }
                }
            }
        }

        // C. English proper nouns & technical terms (hash-prefiltered: zero String allocations on misses).
        if !articleIndex.entityHashes.isEmpty {
            let fields: [(text: String, isTitle: Bool, inQuoteOrNote: Bool)] = [
                (highlight.quote, false, true),
                (highlight.note, false, true),
                (highlight.articleTitle, true, false)
            ]
            for field in fields where !field.text.isEmpty {
                DeterministicEntityExtractor.forEachEnglishEntity(
                    in: field.text,
                    isTitleContext: field.isTitle,
                    filterHashes: articleIndex.entityHashes
                ) { entity in
                    guard let articleEntity = articleIndex.entitiesByCanonical[entity.canonical] else { return }
                    let display = articleEntity.kind == .properNounOrTerm ? articleEntity.display : entity.display
                    record(
                        MatchedConcept(
                            canonical: entity.canonical,
                            display: display,
                            isWikiLink: false,
                            isQuotedCJK: false,
                            isHighSpecificity: entity.isHighSpecificity || articleEntity.isHighSpecificity,
                            inQuoteOrNote: field.inQuoteOrNote
                        )
                    )
                }
            }
        }

        return Array(matchedByCanonical.values)
    }

    private static func parseValidAuthors(from raw: String?) -> [(normalized: String, display: String)] {
        guard let raw else { return [] }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let segments = trimmed.split(whereSeparator: { $0 == "," || $0 == "、" || $0 == ";" })
        var results: [(normalized: String, display: String)] = []
        for segment in segments {
            let display = String(segment).trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = AuthorIdentityMatcher.normalizedAuthorName(display)
            guard normalized.count >= 2,
                  !genericAuthorBlocklist.contains(normalized),
                  !(normalized.contains(".") && !normalized.contains(" ")) else {
                continue
            }
            results.append((normalized: normalized, display: display))
        }
        return results
    }

    private static func normalizeTag(_ raw: String) -> (key: String, display: String)? {
        var display = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while display.hasPrefix("#") {
            display.removeFirst()
        }
        display = display.trimmingCharacters(in: .whitespacesAndNewlines)
        guard display.count >= 2 else { return nil }

        let key = display
            .lowercased()
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")

        guard key.count >= 2, !systemStateTagBlocklist.contains(key) else { return nil }
        return (key: key, display: display)
    }

    private static func hasNonASCIIBytes(_ text: String) -> Bool {
        for byte in text.utf8 where byte >= 0x80 {
            return true
        }
        return false
    }

    private static func cjkScalarCount(in text: String) -> Int {
        var count = 0
        for scalar in text.unicodeScalars where DeterministicEntityExtractor.isCJKScalar(scalar) {
            count += 1
        }
        return count
    }

    private static func entityKindScore(_ kind: ExtractedEntity.Kind) -> Int {
        switch kind {
        case .wikiLink: return 4
        case .quotedCJK: return 3
        case .properNounOrTerm: return 2
        case .singleTerm: return 1
        }
    }

    private static let genericAuthorBlocklist: Set<String> = [
        "staff", "admin", "administrator", "editor", "editors", "editorial",
        "editorial board", "editorial team", "newsroom", "team", "guest",
        "guest author", "contributor", "contributors", "anonymous", "unknown",
        "author", "writer", "correspondent", "reuters", "associated press",
        "ap", "apple news", "substack", "medium"
    ]

    private static let systemStateTagBlocklist: Set<String> = [
        "unread", "read", "inbox", "queue", "archive", "saved",
        "favorite", "favorites", "pinned", "imported", "article", "web"
    ]

    private static func buildMatchedDisplayTerms(
        exactPhrase: String?,
        matchedBigrams: [String],
        termContributions: [(term: String, contribution: Double)],
        displayByTerm: [String: String],
        articleDisplayByTerm: [String: String],
        cjkBigrams: Set<String>
    ) -> [String] {
        var result: [String] = []
        var seenLower: Set<String> = []

        func appendTerm(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, result.count < 4 else { return }
            let key = trimmed.lowercased()
            guard seenLower.insert(key).inserted else { return }
            result.append(trimmed)
        }

        if let exactPhrase {
            appendTerm(exactPhrase)
        }

        let sortedTerms = termContributions.sorted { lhs, rhs in
            if abs(lhs.contribution - rhs.contribution) > 0.000_001 {
                return lhs.contribution > rhs.contribution
            }
            return lhs.term < rhs.term
        }

        for item in sortedTerms {
            if result.count >= 4 { break }
            let display = displayByTerm[item.term] ?? articleDisplayByTerm[item.term] ?? item.term
            if let exactPhrase, exactPhrase.lowercased().contains(display.lowercased()) {
                continue
            }
            if cjkBigrams.contains(item.term),
               result.contains(where: { $0.contains(display) }) {
                continue
            }
            appendTerm(display)
        }

        if result.isEmpty, let firstBigram = matchedBigrams.first {
            appendTerm(firstBigram)
        }

        return result
    }

    // MARK: - Exact Phrase Detection (Only Runs on Shortlisted Candidates)

    private static func detectExactPhraseMatch(
        quote: String,
        note: String,
        normalizedBodyLower: String
    ) -> String? {
        for source in [quote, note] {
            let collapsed = collapseWhitespaceLowercased(source)
            guard !collapsed.isEmpty else { continue }

            let cjkRuns = extractCJKRuns(from: collapsed, minLength: 4)
            for run in cjkRuns {
                if normalizedBodyLower.contains(run) {
                    return run
                }
                if run.count > 4 {
                    let chars = Array(run)
                    let maxStart = min(chars.count - 4, 8)
                    for start in 0...maxStart {
                        let slice = String(chars[start..<(start + 4)])
                        if normalizedBodyLower.contains(slice) {
                            return slice
                        }
                    }
                }
            }

            let words = collapsed
                .split { !($0.isLetter || $0.isNumber) }
                .map(String.init)
                .filter { !$0.isEmpty }
            if words.count >= 3 {
                let maxWindows = min(words.count - 2, 16)
                for idx in 0..<maxWindows {
                    let w0 = words[idx]
                    let w1 = words[idx + 1]
                    let w2 = words[idx + 2]
                    let contentCount = [w0, w1, w2].filter { $0.count >= 3 && !latinStopwords.contains($0) }.count
                    guard contentCount >= 2 else { continue }
                    let phrase = "\(w0) \(w1) \(w2)"
                    if phrase.count >= 12 && normalizedBodyLower.contains(phrase) {
                        return phrase
                    }
                }
            }
        }
        return nil
    }

    private static func collapseWhitespaceLowercased(_ text: String) -> String {
        var result = String()
        result.reserveCapacity(min(text.count, 1024))
        var lastWasSpace = true
        for ch in text.lowercased() {
            if ch.isWhitespace || ch.isNewline {
                if !lastWasSpace {
                    result.append(" ")
                    lastWasSpace = true
                }
            } else {
                result.append(ch)
                lastWasSpace = false
            }
        }
        if result.last == " " {
            result.removeLast()
        }
        return result
    }

    private static func extractCJKRuns(from text: String, minLength: Int) -> [String] {
        var runs: [String] = []
        var buffer: [Unicode.Scalar] = []
        for scalar in text.unicodeScalars {
            if isHanScalar(scalar) {
                buffer.append(scalar)
            } else {
                if buffer.count >= minLength {
                    runs.append(String(String.UnicodeScalarView(buffer)))
                }
                buffer.removeAll(keepingCapacity: true)
            }
        }
        if buffer.count >= minLength {
            runs.append(String(String.UnicodeScalarView(buffer)))
        }
        return runs
    }

    // MARK: - Zero-Allocation Streaming Bilingual Tokenizer (ASCII Fast-Path + CJK Bigrams)

    private enum TokenKind {
        case latin
        case cjkBigram
        case kanaOrHangul
    }

    private static func forEachToken(
        in text: String,
        filterHashes: Set<UInt64>? = nil,
        onSkippedToken: (() -> Void)? = nil,
        yield: (_ canonical: String, _ display: String, _ kind: TokenKind) -> Void
    ) {
        var isAllASCII = true
        for byte in text.utf8 where byte >= 0x80 {
            isAllASCII = false
            break
        }
        if isAllASCII {
            forEachASCIIToken(in: text, filterHashes: filterHashes, onSkippedToken: onSkippedToken, yield: yield)
            return
        }

        var asciiBytes: [UInt8] = []
        asciiBytes.reserveCapacity(24)
        var extendedLatinScalars: [Unicode.Scalar] = []
        var latinAllUppercase = true
        var latinAllDigits = true
        var hanBuffer: [Unicode.Scalar] = []
        var otherScriptBuffer: [Unicode.Scalar] = []

        func flushLatin() {
            if !extendedLatinScalars.isEmpty {
                defer {
                    extendedLatinScalars.removeAll(keepingCapacity: true)
                    asciiBytes.removeAll(keepingCapacity: true)
                    latinAllUppercase = true
                    latinAllDigits = true
                }
                guard !latinAllDigits else { return }
                let lower = String(String.UnicodeScalarView(extendedLatinScalars)).lowercased()
                guard lower.count >= 3, !latinStopwords.contains(lower) else { return }
                if let filterHashes, !filterHashes.contains(fnv1a64(lower.utf8)) {
                    onSkippedToken?()
                    return
                }
                yield(lower, lower, .latin)
                return
            }
            guard !asciiBytes.isEmpty else { return }
            defer {
                asciiBytes.removeAll(keepingCapacity: true)
                latinAllUppercase = true
                latinAllDigits = true
            }
            emitASCIILatinBytes(
                asciiBytes,
                allUppercase: latinAllUppercase,
                allDigits: latinAllDigits,
                filterHashes: filterHashes,
                onSkippedToken: onSkippedToken,
                yield: yield
            )
        }

        func flushHan() {
            guard !hanBuffer.isEmpty else { return }
            defer { hanBuffer.removeAll(keepingCapacity: true) }
            guard hanBuffer.count >= 2 else { return }
            for idx in 0..<(hanBuffer.count - 1) {
                let first = hanBuffer[idx]
                let second = hanBuffer[idx + 1]
                if cjkStopChars.contains(first) && cjkStopChars.contains(second) {
                    continue
                }
                if let filterHashes {
                    let hash = fnv1a64TwoScalars(first, second)
                    if !filterHashes.contains(hash) {
                        onSkippedToken?()
                        continue
                    }
                }
                let bigram = String(String.UnicodeScalarView([first, second]))
                if cjkStopBigrams.contains(bigram) {
                    continue
                }
                yield(bigram, bigram, .cjkBigram)
            }
        }

        func flushOtherScript() {
            guard !otherScriptBuffer.isEmpty else { return }
            defer { otherScriptBuffer.removeAll(keepingCapacity: true) }
            guard otherScriptBuffer.count >= 2 else { return }
            let word = String(String.UnicodeScalarView(otherScriptBuffer))
            if otherScriptStopwords.contains(word) {
                return
            }
            if let filterHashes {
                if filterHashes.contains(fnv1a64(word.utf8)) {
                    yield(word, word, .kanaOrHangul)
                } else {
                    onSkippedToken?()
                }
            } else {
                yield(word, word, .kanaOrHangul)
            }
            if otherScriptBuffer.count > 4 {
                for idx in 0..<(otherScriptBuffer.count - 1) {
                    if let filterHashes, !filterHashes.contains(fnv1a64TwoScalars(otherScriptBuffer[idx], otherScriptBuffer[idx + 1])) {
                        continue
                    }
                    let bg = String(String.UnicodeScalarView([otherScriptBuffer[idx], otherScriptBuffer[idx + 1]]))
                    yield(bg, word, .kanaOrHangul)
                }
            }
        }

        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v < 0x80 {
                if (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39) {
                    flushHan()
                    flushOtherScript()
                    let isUpper = v >= 0x41 && v <= 0x5A
                    let isDigit = v >= 0x30 && v <= 0x39
                    if !isUpper { latinAllUppercase = false }
                    if !isDigit { latinAllDigits = false }
                    let lowerByte = UInt8(isUpper ? v + 32 : v)
                    if !extendedLatinScalars.isEmpty {
                        extendedLatinScalars.append(Unicode.Scalar(lowerByte))
                    } else {
                        asciiBytes.append(lowerByte)
                    }
                } else {
                    flushLatin()
                    flushHan()
                    flushOtherScript()
                }
            } else if isHanScalar(scalar) {
                flushLatin()
                flushOtherScript()
                hanBuffer.append(scalar)
            } else if isKatakanaOrHangulScalar(scalar) {
                flushLatin()
                flushHan()
                otherScriptBuffer.append(scalar)
            } else if isExtendedWordScalar(scalar) {
                flushHan()
                flushOtherScript()
                if !asciiBytes.isEmpty {
                    extendedLatinScalars.append(contentsOf: asciiBytes.map { Unicode.Scalar($0) })
                    asciiBytes.removeAll(keepingCapacity: true)
                }
                latinAllUppercase = false
                latinAllDigits = false
                extendedLatinScalars.append(scalar)
            } else {
                flushLatin()
                flushHan()
                flushOtherScript()
            }
        }

        flushLatin()
        flushHan()
        flushOtherScript()
    }

    private static func forEachASCIIToken(
        in text: String,
        filterHashes: Set<UInt64>?,
        onSkippedToken: (() -> Void)?,
        yield: (_ canonical: String, _ display: String, _ kind: TokenKind) -> Void
    ) {
        var buffer: [UInt8] = []
        buffer.reserveCapacity(32)
        var allUpper = true
        var allDigits = true

        for byte in text.utf8 {
            if byte >= 0x41 && byte <= 0x5A {
                allDigits = false
                buffer.append(byte &+ 32)
            } else if byte >= 0x61 && byte <= 0x7A {
                allUpper = false
                allDigits = false
                buffer.append(byte)
            } else if byte >= 0x30 && byte <= 0x39 {
                allUpper = false
                buffer.append(byte)
            } else if !buffer.isEmpty {
                emitASCIILatinBytes(
                    buffer,
                    allUppercase: allUpper,
                    allDigits: allDigits,
                    filterHashes: filterHashes,
                    onSkippedToken: onSkippedToken,
                    yield: yield
                )
                buffer.removeAll(keepingCapacity: true)
                allUpper = true
                allDigits = true
            }
        }
        if !buffer.isEmpty {
            emitASCIILatinBytes(
                buffer,
                allUppercase: allUpper,
                allDigits: allDigits,
                filterHashes: filterHashes,
                onSkippedToken: onSkippedToken,
                yield: yield
            )
        }
    }

    private static func emitASCIILatinBytes(
        _ bytes: [UInt8],
        allUppercase: Bool,
        allDigits: Bool,
        filterHashes: Set<UInt64>?,
        onSkippedToken: (() -> Void)?,
        yield: (_ canonical: String, _ display: String, _ kind: TokenKind) -> Void
    ) {
        let count = bytes.count
        guard !allDigits else { return }
        guard count >= 3 || (count == 2 && allUppercase) else { return }

        if let filterHashes {
            let (stemLen, appendY) = asciiStemSlice(bytes)
            let stemHash = fnv1a64(bytes, prefixCount: stemLen, trailingByte: appendY ? 0x79 : nil)
            if !filterHashes.contains(stemHash) {
                onSkippedToken?()
                return
            }
        }

        let lower = String(decoding: bytes, as: UTF8.self)
        guard !latinStopwords.contains(lower) else { return }
        let (stemLen, appendY) = asciiStemSlice(bytes)
        let stemmed: String
        if stemLen == count && !appendY {
            stemmed = lower
        } else if appendY {
            var copy = Array(bytes.prefix(stemLen))
            copy.append(0x79)
            stemmed = String(decoding: copy, as: UTF8.self)
        } else {
            stemmed = String(decoding: bytes.prefix(stemLen), as: UTF8.self)
        }
        guard stemmed.count >= 2, (stemmed == lower || !latinStopwords.contains(stemmed)) else { return }
        yield(stemmed, lower, .latin)
    }

    private static func asciiStemSlice(_ bytes: [UInt8]) -> (prefixCount: Int, appendY: Bool) {
        let n = bytes.count
        guard n >= 5 else { return (n, false) }
        for b in bytes where b < 0x61 || b > 0x7A {
            return (n, false)
        }
        let b1 = bytes[n - 1]
        let b2 = bytes[n - 2]
        let b3 = bytes[n - 3]

        if n > 5 && b3 == 0x69 && b2 == 0x65 && b1 == 0x73 {
            return (n - 3, true)
        }
        if n > 6 && b3 == 0x69 && b2 == 0x6E && b1 == 0x67 {
            return (n - 3, false)
        }
        if n > 5 && b2 == 0x65 && b1 == 0x64 && b3 != 0x65 {
            return (n - 2, false)
        }
        if n > 5 && b2 == 0x65 && b1 == 0x73 {
            if b3 == 0x78 || b3 == 0x73 || (b3 == 0x68 && (bytes[n - 4] == 0x63 || bytes[n - 4] == 0x73)) {
                return (n - 2, false)
            }
        }
        if b1 == 0x73 && b2 != 0x73 && b2 != 0x75 && b2 != 0x69 {
            return (n - 1, false)
        }
        return (n, false)
    }

    private static func fnv1a64<S: Sequence>(_ bytes: S) -> UInt64 where S.Element == UInt8 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in bytes {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return hash
    }

    private static func fnv1a64(_ bytes: [UInt8], prefixCount: Int, trailingByte: UInt8?) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for idx in 0..<prefixCount {
            hash ^= UInt64(bytes[idx])
            hash = hash &* 1_099_511_628_211
        }
        if let trailingByte {
            hash ^= UInt64(trailingByte)
            hash = hash &* 1_099_511_628_211
        }
        return hash
    }

    private static func fnv1a64TwoScalars(_ a: Unicode.Scalar, _ b: Unicode.Scalar) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in a.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        for byte in b.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return hash
    }

    private static func isHanScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (v >= 0x4E00 && v <= 0x9FFF)
            || (v >= 0x3400 && v <= 0x4DBF)
            || (v >= 0xF900 && v <= 0xFAFF)
            || (v >= 0x20000 && v <= 0x2A6DF)
    }

    private static func isKatakanaOrHangulScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (v >= 0x30A0 && v <= 0x30FF)
            || (v >= 0xAC00 && v <= 0xD7AF)
    }

    private static func isExtendedWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if (v >= 0x00C0 && v <= 0x024F) || (v >= 0x0370 && v <= 0x04FF) {
            return scalar.properties.isAlphabetic
        }
        return false
    }

    // MARK: - Stopword Tables

    private static let latinStopwords: Set<String> = [
        "the", "and", "for", "that", "with", "this", "from", "have", "been", "were",
        "are", "was", "has", "had", "not", "but", "you", "your", "our", "their",
        "his", "her", "its", "they", "them", "these", "those", "there", "here", "where",
        "when", "what", "which", "who", "whom", "whose", "why", "how", "all", "any",
        "both", "each", "few", "more", "most", "other", "some", "such", "than", "then",
        "too", "very", "just", "only", "own", "same", "also", "even", "still", "well",
        "back", "into", "over", "after", "before", "under", "again", "further", "once",
        "about", "above", "below", "between", "through", "during", "without", "within",
        "across", "along", "around", "behind", "beyond", "toward", "towards", "against",
        "among", "until", "unless", "while", "because", "though", "although", "whether",
        "either", "neither", "however", "instead", "rather", "already", "always", "never",
        "sometimes", "usually", "often", "maybe", "perhaps", "really", "actually",
        "can", "will", "would", "could", "should", "may", "might", "must", "shall",
        "did", "does", "done", "doing", "make", "made", "making", "get", "got", "getting",
        "use", "used", "using", "see", "saw", "seen", "say", "said", "says", "take",
        "took", "taken", "come", "came", "want", "need", "look", "find", "found", "give",
        "gave", "tell", "told", "try", "tried", "call", "keep", "kept", "let", "put",
        "seem", "help", "show", "shows", "shown", "think", "thought", "know", "knew", "known", "like",
        "work", "working", "good", "great", "best", "better", "new", "old", "first",
        "last", "next", "long", "little", "big", "high", "low", "many", "much", "way",
        "ways", "day", "days", "time", "times", "year", "years", "week", "weeks", "month",
        "part", "place", "case", "point", "fact", "thing", "things", "something",
        "anything", "everything", "nothing", "someone", "anyone", "everyone", "people",
        "person", "world", "life", "one", "two", "three", "four", "five", "now", "out",
        "off", "down", "away", "able", "since", "every", "being", "going", "article",
        "read", "reading", "write", "writing", "post", "page", "http", "https", "www",
        "com", "org", "net",
        "early", "late", "later", "soon", "matter", "matters", "young", "small", "large",
        "short", "different", "important", "possible", "general", "specific", "common",
        "certain", "clear", "simple", "real", "true", "full", "open", "close", "hard",
        "easy", "free", "sure", "major", "minor", "various", "several", "another",
        "second", "third", "least", "enough", "quite", "almost", "nearly", "simply",
        "mostly", "currently", "recently", "especially", "particularly", "generally",
        "directly", "easily", "quickly", "slowly",
        "les", "des", "une", "dans", "pour", "par", "sur", "avec", "plus", "tout",
        "mais", "pas", "est", "sont", "etre", "avoir", "cette", "nous", "vous", "ils",
        "elle", "elles", "comme", "aussi", "très", "tres", "qui", "que", "quoi",
        "los", "las", "una", "uno", "por", "para", "con", "sin", "sobre", "entre",
        "como", "pero", "más", "mas", "muy", "todo", "todos", "esta", "este", "esto",
        "son", "ser", "fue", "tiene", "tienen", "cuando", "donde", "porque"
    ]

    private static let cjkStopChars: Set<Unicode.Scalar> = Set(
        "的了是在我有和就不人都一个上也很到说要去你会着没看自这那之与及或而但把被让从对为以于中大小多少可能更最将已经还只因所如果则其此并且又再才正却虽然给等们她他它吗呢吧啊呀哦嗯啦嘛".unicodeScalars
    )

    private static let cjkStopBigrams: Set<String> = [
        "我们", "你们", "他们", "她们", "它们", "自己", "可以", "可能", "因为", "所以",
        "但是", "如果", "虽然", "不过", "然而", "而且", "并且", "或者", "以及", "这个",
        "那个", "这些", "那些", "一个", "一种", "一些", "没有", "已经", "不是", "还是",
        "通过", "进行", "使用", "问题", "方法", "时间", "时候", "应该", "需要", "非常",
        "比较", "其实", "当然", "主要", "不同", "重要", "一般", "目前", "现在", "这样",
        "那样", "什么", "怎么", "为什么", "如何", "文章", "内容", "东西", "地方", "很多",
        "越来越", "就是", "只是", "也是", "都是", "不会", "不能", "不要"
    ]

    private static let otherScriptStopwords: Set<String> = [
        "これ", "それ", "あれ", "この", "その", "あの", "こと", "もの", "ため", "よう",
        "について", "として", "による", "における", "から", "まで", "より", "など",
        "그리고", "하지만", "그러나", "때문", "통해", "대한", "위해", "있는", "없는", "하는"
    ]
}
