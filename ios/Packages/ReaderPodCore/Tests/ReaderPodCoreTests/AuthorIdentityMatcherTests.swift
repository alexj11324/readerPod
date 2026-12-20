import Foundation
import Testing
@testable import ReaderPodCore

@Suite("AuthorIdentityMatcher Shared-Hosting Domain Isolation")
struct AuthorIdentityMatcherTests {
    @Test("x.com articles by Thariq and OpenAI Developers NEVER match dominik kundel")
    func xComForeignAuthorsNeverMatchDominikKundel() {
        let targetNames: Set<String> = ["dominik kundel", "Dominik Kundel"]

        let thariqMatches = AuthorIdentityMatcher.matchesArticle(
            targetAuthorNames: targetNames,
            targetDomain: "x.com",
            targetXHandle: "dkundel",
            isMultiAuthorHost: false,
            itemAuthors: ["Thariq"],
            itemAuthorsDisplay: "Thariq",
            itemDomain: "x.com",
            itemCanonicalURL: "https://x.com/trq212/status/1900000000000000001"
        )
        #expect(!thariqMatches, "Thariq's 'Making Playgrounds using Claude Code' must never match dominik kundel")

        let openaiDevsMatches = AuthorIdentityMatcher.matchesArticle(
            targetAuthorNames: targetNames,
            targetDomain: "x.com",
            targetXHandle: "dkundel",
            isMultiAuthorHost: false,
            itemAuthors: ["OpenAI Developers"],
            itemAuthorsDisplay: "OpenAI Developers",
            itemDomain: "x.com",
            itemCanonicalURL: "https://x.com/OpenAIDevs/status/1900000000000000002"
        )
        #expect(!openaiDevsMatches, "OpenAI Developers' 'November for OpenAI developers' must never match dominik kundel")

        // Even when targetXHandle is nil, domain equality on x.com MUST NOT match foreign authors
        let thariqWithoutHandle = AuthorIdentityMatcher.matchesArticle(
            targetAuthorNames: targetNames,
            targetDomain: "x.com",
            targetXHandle: nil,
            isMultiAuthorHost: false,
            itemAuthors: ["Thariq"],
            itemAuthorsDisplay: "Thariq",
            itemDomain: "x.com",
            itemCanonicalURL: "https://x.com/trq212/status/1900000000000000001"
        )
        #expect(!thariqWithoutHandle)
    }

    @Test("dominik kundel's own x.com articles match by author name or handle")
    func dominikKundelOwnArticlesMatch() {
        let targetNames: Set<String> = ["dominik kundel"]

        // Match by normalized author name (including inline handle suffix)
        let matchByName = AuthorIdentityMatcher.matchesArticle(
            targetAuthorNames: targetNames,
            targetDomain: "x.com",
            targetXHandle: nil,
            isMultiAuthorHost: true,
            itemAuthors: ["Dominik Kundel (@dkundel)"],
            itemAuthorsDisplay: "Dominik Kundel (@dkundel)",
            itemDomain: "x.com",
            itemCanonicalURL: "https://x.com/dkundel/status/1900000000000000003"
        )
        #expect(matchByName)

        // Match by canonicalURL X handle even if author display name differs
        let matchByHandle = AuthorIdentityMatcher.matchesArticle(
            targetAuthorNames: targetNames,
            targetDomain: "x.com",
            targetXHandle: "dkundel",
            isMultiAuthorHost: true,
            itemAuthors: ["dkundel"],
            itemAuthorsDisplay: "dkundel",
            itemDomain: "x.com",
            itemCanonicalURL: "https://x.com/dkundel/status/1900000000000000004"
        )
        #expect(matchByHandle)
    }

    @Test("All 16 canonical shared-hosting domains isolate foreign authors")
    func allSharedHostingDomainsIsolateForeignAuthors() {
        let requiredSharedDomains = [
            "x.com",
            "twitter.com",
            "medium.com",
            "substack.com",
            "youtube.com",
            "youtu.be",
            "github.com",
            "mp.weixin.qq.com",
            "zhihu.com",
            "reddit.com",
            "linkedin.com",
            "notion.site",
            "mirror.xyz",
            "paragraph.xyz",
            "beehiiv.com",
            "ghost.io"
        ]

        for domain in requiredSharedDomains {
            #expect(AuthorIdentityMatcher.isSharedHostingDomain(domain), "\(domain) must be a shared-hosting domain")
            let foreignMatch = AuthorIdentityMatcher.matchesArticle(
                targetAuthorNames: ["Alice Writer"],
                targetDomain: domain,
                targetXHandle: nil,
                isMultiAuthorHost: false,
                itemAuthors: ["Bob Completely Different"],
                itemAuthorsDisplay: "Bob Completely Different",
                itemDomain: domain,
                itemCanonicalURL: "https://\(domain)/bob/post-123"
            )
            #expect(!foreignMatch, "Foreign author on \(domain) must never match Alice Writer by domain")
        }
    }

    @Test("Personal domains still match by domain while X subdomains remain isolated")
    func personalDomainsVsSubdomains() {
        #expect(!AuthorIdentityMatcher.isSharedHostingDomain("paulgraham.com"))
        #expect(!AuthorIdentityMatcher.isSharedHostingDomain("paulkrugman.substack.com"))
        #expect(AuthorIdentityMatcher.isSharedHostingDomain("mobile.twitter.com"))
        #expect(AuthorIdentityMatcher.isSharedHostingDomain("www.x.com"))

        let pgMatch = AuthorIdentityMatcher.matchesArticle(
            targetAuthorNames: ["Paul Graham"],
            targetDomain: "paulgraham.com",
            targetXHandle: nil,
            isMultiAuthorHost: false,
            itemAuthors: [],
            itemAuthorsDisplay: "",
            itemDomain: "paulgraham.com",
            itemCanonicalURL: "https://paulgraham.com/superlinear.html"
        )
        #expect(pgMatch)
    }

    @Test("extractXHandle parses valid handles and rejects reserved paths")
    func extractXHandleBehavior() {
        #expect(AuthorIdentityMatcher.extractXHandle(from: "https://x.com/dkundel/status/12345") == "dkundel")
        #expect(AuthorIdentityMatcher.extractXHandle(from: "https://mobile.twitter.com/PaulG/status/999") == "paulg")
        #expect(AuthorIdentityMatcher.extractXHandle(from: "https://x.com/i/bookmarks") == nil)
        #expect(AuthorIdentityMatcher.extractXHandle(from: "https://x.com/explore") == nil)
        #expect(AuthorIdentityMatcher.extractXHandle(from: "https://dkundel.com/blog/post") == nil)
    }

    @Test("Signal-driven fail-closed matching isolates writers on ANY multi-author publication without hardcoded domain lists")
    func multiAuthorPublicationsIsolateWritersWithoutHardcodedLists() {
        // Brand-vs-writer signal check works for ANY known or brand-new publication globally
        #expect(AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: "Paul Graham", domain: "paulgraham.com"))
        #expect(AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: "Hannah Wohl", domain: "hannahwohl.com"))
        #expect(AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: "The Guardian", domain: "theguardian.com"))
        #expect(!AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: "Hannah Wohl", domain: "theguardian.com"))
        #expect(!AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: "Claire Martin", domain: "lemonde.fr"))
        #expect(!AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: "Alice Chen", domain: "brand-new-gazette-2030.org"))

        // Lauren Almeida's Guardian news story MUST NOT match Hannah Wohl even when `isMultiAuthorHost == false`
        let foreignGuardianMatch = AuthorIdentityMatcher.matchesArticle(
            targetAuthorNames: ["Hannah Wohl"],
            targetDomain: "theguardian.com",
            targetXHandle: nil,
            isMultiAuthorHost: false,
            itemAuthors: ["Lauren Almeida"],
            itemAuthorsDisplay: "Lauren Almeida",
            itemDomain: "theguardian.com",
            itemCanonicalURL: "https://www.theguardian.com/us-news/2026/dec/09/trump-aide"
        )
        #expect(!foreignGuardianMatch)

        // Works identically for a completely unknown future publication (`brand-new-gazette-2030.org`)
        let foreignUnknownPubMatch = AuthorIdentityMatcher.matchesArticle(
            targetAuthorNames: ["Alice Chen"],
            targetDomain: "brand-new-gazette-2030.org",
            targetXHandle: nil,
            isMultiAuthorHost: false,
            itemAuthors: ["Bob Smith"],
            itemAuthorsDisplay: "Bob Smith",
            itemDomain: "brand-new-gazette-2030.org",
            itemCanonicalURL: "https://brand-new-gazette-2030.org/world/story"
        )
        #expect(!foreignUnknownPubMatch)

        // Hannah Wohl's own Guardian essay MUST match
        let ownGuardianMatch = AuthorIdentityMatcher.matchesArticle(
            targetAuthorNames: ["Hannah Wohl"],
            targetDomain: "theguardian.com",
            targetXHandle: nil,
            isMultiAuthorHost: true,
            itemAuthors: ["Hannah Wohl"],
            itemAuthorsDisplay: "Hannah Wohl",
            itemDomain: "theguardian.com",
            itemCanonicalURL: "https://www.theguardian.com/news/2026/dec/08/what-are-onlyfans-creators-really-selling"
        )
        #expect(ownGuardianMatch)
    }

    @Test("Publication display names match acronym and shorthand domains while individual writers stay distinct")
    func publicationAcronymMatching() {
        #expect(AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: "The Wall Street Journal", domain: "wsj.com"))
        #expect(AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: "Harvard Business Review", domain: "hbr.org"))
        #expect(AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: "The New York Times", domain: "nytimes.com"))
        #expect(AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: "South China Morning Post", domain: "scmp.com"))
        // Individual journalists must NEVER match the publication domain (including 2-letter domains like ft.com)
        #expect(!AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: "Frank Thomas", domain: "ft.com"))
        #expect(!AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: "Sam Schechner", domain: "wsj.com"))
        #expect(!AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: "Hannah Wohl", domain: "theguardian.com"))
    }

    @Test("sanitizedDisplayName strips editorial publication and archive suffixes while preserving hyphenated surnames")
    func sanitizedDisplayNameStripsEditorialSuffixesAndPreservesHyphenatedNames() {
        // Real TestFlight case: Lorraine Boissoneault – Guernica on guernicamag.com
        #expect(
            AuthorIdentityMatcher.sanitizedDisplayName(
                "Lorraine Boissoneault – Guernica",
                domain: "guernicamag.com"
            ) == "Lorraine Boissoneault"
        )
        #expect(
            AuthorIdentityMatcher.sanitizedDisplayName(
                "Lorraine Boissoneault – Guernica",
                domain: nil,
                siteName: "Guernica"
            ) == "Lorraine Boissoneault"
        )
        #expect(
            AuthorIdentityMatcher.sanitizedDisplayName(
                "Lorraine Boissoneault – Author Archive | Guernica",
                domain: "guernicamag.com"
            ) == "Lorraine Boissoneault"
        )

        // All 7 spaced editorial separators
        let separators = [" – ", " — ", " | ", " - ", " :: ", " • ", " · "]
        for sep in separators {
            #expect(
                AuthorIdentityMatcher.sanitizedDisplayName(
                    "Elena Vasquez\(sep)Meridian",
                    domain: "meridianmag.org"
                ) == "Elena Vasquez",
                "Expected separator '\(sep)' + domain stem to be stripped"
            )
            #expect(
                AuthorIdentityMatcher.sanitizedDisplayName(
                    "Elena Vasquez\(sep)Archives",
                    domain: "unrelated.example"
                ) == "Elena Vasquez",
                "Expected separator '\(sep)' + generic archive suffix to be stripped"
            )
        }

        // Generic archive suffixes without needing domain match
        for suffix in ["Archives", "Author", "Author Archive", "Posts", "Articles", "Essays", "Contributors"] {
            #expect(
                AuthorIdentityMatcher.sanitizedDisplayName("Marcus Hale | \(suffix)", domain: nil) == "Marcus Hale"
            )
        }

        // Shorthand / acronym / subdomain brand matches
        #expect(
            AuthorIdentityMatcher.sanitizedDisplayName(
                "Sam Schechner | The Wall Street Journal",
                domain: "wsj.com"
            ) == "Sam Schechner"
        )
        #expect(
            AuthorIdentityMatcher.sanitizedDisplayName(
                "Clara Morales — London Review of Books",
                domain: "lrb.co.uk"
            ) == "Clara Morales"
        )
        #expect(
            AuthorIdentityMatcher.sanitizedDisplayName(
                "Devon Brooks · MIT Technology Review",
                domain: "technologyreview.com"
            ) == "Devon Brooks"
        )

        // Hyphenated surnames and first names MUST NEVER be split
        #expect(AuthorIdentityMatcher.sanitizedDisplayName("Anne-Marie Slaughter", domain: "newamerica.org") == "Anne-Marie Slaughter")
        #expect(AuthorIdentityMatcher.sanitizedDisplayName("Ta-Nehisi Coates", domain: "theatlantic.com") == "Ta-Nehisi Coates")
        #expect(AuthorIdentityMatcher.sanitizedDisplayName("Jean-Luc Godard", domain: "criterion.com") == "Jean-Luc Godard")
        #expect(
            AuthorIdentityMatcher.sanitizedDisplayName(
                "Anne-Marie Slaughter – The Atlantic",
                domain: "theatlantic.com"
            ) == "Anne-Marie Slaughter"
        )

        // Fail-closed: unrelated trailing segment without matching domain/siteName/archive suffix is preserved
        #expect(
            AuthorIdentityMatcher.sanitizedDisplayName(
                "Lorraine Boissoneault – Guernica",
                domain: "unrelated-blog.org",
                siteName: nil
            ) == "Lorraine Boissoneault – Guernica"
        )
    }

    @Test("sanitizedDisplayName seeded property test across arbitrary stems, separators, and hyphenated names")
    func sanitizedDisplayNameSeededPropertyTest() {
        struct SeededPRNG {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9E3779B97F4A7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
                z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
                return z ^ (z >> 31)
            }
            mutating func pick<T>(_ array: [T]) -> T {
                array[Int(next() % UInt64(array.count))]
            }
        }

        var rng = SeededPRNG(state: 0x2026_1220_A074_0001)
        let names = [
            "Lorraine Boissoneault",
            "Anne-Marie Slaughter",
            "Ta-Nehisi Coates",
            "Jean-Luc Godard",
            "Renée DiResta",
            "Mary-Louise Parker"
        ]
        let stems = ["solstice", "lantern", "harbor", "meridian", "verbena", "cobalt", "northstar", "cedarwood"]
        let domainShapes: [(String) -> String] = [
            { "\($0).com" },
            { "\($0)mag.com" },
            { "the\($0).org" },
            { "blog.\($0)review.co.uk" },
            { "www.\($0)journal.net" }
        ]
        let separators = [" – ", " — ", " | ", " - ", " :: ", " • ", " · "]
        let archiveSuffixes = ["Archives", "Author", "Author Archive", "Posts", "Articles", "Essays", "Contributors"]

        for _ in 0..<120 {
            let name = rng.pick(names)
            let stem = rng.pick(stems)
            let domain = rng.pick(domainShapes)(stem)
            let sep1 = rng.pick(separators)
            let capitalizedStem = stem.prefix(1).uppercased() + stem.dropFirst()

            // Single editorial suffix -> stripped back to exact clean name
            let singleSuffixed = "\(name)\(sep1)\(capitalizedStem)"
            let cleanedSingle = AuthorIdentityMatcher.sanitizedDisplayName(singleSuffixed, domain: domain)
            #expect(cleanedSingle == name)
            // Idempotence
            #expect(AuthorIdentityMatcher.sanitizedDisplayName(cleanedSingle, domain: domain) == name)

            // Chained archive + publication suffix -> both stripped cleanly
            let sep2 = rng.pick(separators)
            let archive = rng.pick(archiveSuffixes)
            let doubleSuffixed = "\(name)\(sep1)\(archive)\(sep2)\(capitalizedStem)"
            #expect(AuthorIdentityMatcher.sanitizedDisplayName(doubleSuffixed, domain: domain) == name)

            // Clean name alone (including hyphenated names) -> never altered
            #expect(AuthorIdentityMatcher.sanitizedDisplayName(name, domain: domain) == name)
        }
    }

    @Test("sanitizedAuthorBio rejects article-excerpt duplicates and pulled dialogue quotes while keeping genuine bios")
    func sanitizedAuthorBioHygieneAndBoundaries() {
        let articleTitle = "Each Word a Beam on a Bridge"
        let articleSummary = "The irony of it was almost too much: I'd spent a decade trying to convince doctors that something was wrong, only to receive a diagnosis I could barely pronounce."

        // 1. Exact duplicate (with smart apostrophes & extra whitespace) -> nil
        let duplicateSmartQuotes = "The irony of it was almost too much:   I’d spent a decade trying to convince doctors that something was wrong, only to receive a diagnosis I could barely pronounce."
        #expect(
            AuthorIdentityMatcher.sanitizedAuthorBio(
                duplicateSmartQuotes,
                articleTitles: [articleTitle],
                articleSummaries: [articleSummary]
            ) == nil
        )

        // 2. Exact title duplicate -> nil
        #expect(
            AuthorIdentityMatcher.sanitizedAuthorBio(
                "  Each Word a Beam on a Bridge  ",
                articleTitles: [articleTitle],
                articleSummaries: [articleSummary]
            ) == nil
        )

        // 3. Truncated excerpt sharing >= 36-char normalized substring -> nil
        let truncatedExcerpt = "The irony of it was almost too much: I’d spent a decade trying to convince doctors..."
        #expect(
            AuthorIdentityMatcher.sanitizedAuthorBio(
                truncatedExcerpt,
                articleTitles: [articleTitle],
                articleSummaries: [articleSummary]
            ) == nil
        )

        // 4. Exact 36-char vs 35-char shared substring boundary check
        let shared36 = "alpha beta gamma delta epsilon theta" // 36 chars
        #expect(shared36.count == 36)
        let bioWith36 = "Introductory preface before \(shared36) and unrelated biography ending."
        let summaryWith36 = "Opening line with \(shared36) followed by distinct narrative prose about bridges."
        #expect(
            AuthorIdentityMatcher.sanitizedAuthorBio(
                bioWith36,
                articleTitles: [],
                articleSummaries: [summaryWith36]
            ) == nil
        )

        let shared35 = String(shared36.dropLast()) // 35 chars
        #expect(shared35.count == 35)
        // Distinct boundary punctuation on both sides so the exact shared normalized substring is strictly 35 chars
        let bioWith35 = "Historian writing about:\(shared35); northern lakes and rivers."
        let summaryWith35 = "Yesterday morning(\(shared35)) appeared across municipal archives in winter."
        #expect(
            AuthorIdentityMatcher.sanitizedAuthorBio(
                bioWith35,
                articleTitles: [],
                articleSummaries: [summaryWith35]
            ) == bioWith35
        )

        // 5. Token Jaccard >= 0.65 with >= 5 shared tokens (>= 3 chars) even when reordered -> nil
        let reorderedDuplicate = "Convince doctors decade spent trying something wrong diagnosis barely pronounce receive"
        let reorderedSummary = "Spent decade trying convince doctors something wrong barely pronounce diagnosis"
        #expect(
            AuthorIdentityMatcher.sanitizedAuthorBio(
                reorderedDuplicate,
                articleTitles: [],
                articleSummaries: [reorderedSummary]
            ) == nil
        )

        // 6. Pulled story dialogue quotes (ASCII and curly opening quotes) -> nil
        #expect(
            AuthorIdentityMatcher.sanitizedAuthorBio(
                "“Wait,” I told the doctor, “you haven’t even looked at the chart.”",
                articleTitles: [],
                articleSummaries: []
            ) == nil
        )
        #expect(
            AuthorIdentityMatcher.sanitizedAuthorBio(
                "\"We need to cross the bridge before dusk,\" she whispered as rain began to fall.",
                articleTitles: [],
                articleSummaries: []
            ) == nil
        )
        #expect(
            AuthorIdentityMatcher.sanitizedAuthorBio(
                "“The irony of it was almost too much: I’d spent a decade trying to convince doctors…",
                articleTitles: [],
                articleSummaries: []
            ) == nil
        )

        // 7. Empty / whitespace-only -> nil
        #expect(AuthorIdentityMatcher.sanitizedAuthorBio("   \n\t  ", articleTitles: [], articleSummaries: []) == nil)
        #expect(AuthorIdentityMatcher.sanitizedAuthorBio(nil, articleTitles: [], articleSummaries: []) == nil)

        // 8. Genuine biographical descriptions (including mid-sentence quoted book title) -> preserved cleanly!
        let genuineBio = "Lorraine Boissoneault is a journalist and author of \"The Last Voyageurs\" covering history, science, and culture."
        #expect(
            AuthorIdentityMatcher.sanitizedAuthorBio(
                "  Lorraine Boissoneault is a journalist and author of \"The Last Voyageurs\"\n  covering history, science, and culture.  ",
                articleTitles: [articleTitle],
                articleSummaries: [articleSummary]
            ) == genuineBio
        )
    }

    @Test("sanitizedPublicationSourceLabel strips '<Author> – <Site>' prefix and AuthorRegistryCacheStore reconciles suffixed names")
    func publicationSourceLabelAndNameCompatibility() {
        #expect(
            AuthorIdentityMatcher.sanitizedPublicationSourceLabel(
                "Lorraine Boissoneault – Guernica",
                domain: "guernicamag.com",
                authorName: "Lorraine Boissoneault"
            ) == "Guernica"
        )
        #expect(
            AuthorIdentityMatcher.sanitizedPublicationSourceLabel(
                "Guernica | Lorraine Boissoneault",
                domain: "guernicamag.com",
                authorName: "Lorraine Boissoneault"
            ) == "Guernica"
        )
        #expect(
            AuthorIdentityMatcher.sanitizedPublicationSourceLabel(
                "Lorraine Boissoneault – Archives",
                domain: "guernicamag.com",
                authorName: "Lorraine Boissoneault"
            ) == nil
        )

        // Mutual compatibility between suffixed cached profile name and clean canonical name on the same domain
        #expect(
            AuthorRegistryCacheStore.isAuthorNameCompatible(
                requested: "Lorraine Boissoneault",
                candidate: "Lorraine Boissoneault – Guernica",
                domain: "guernicamag.com"
            )
        )
        #expect(
            AuthorRegistryCacheStore.isAuthorNameCompatible(
                requested: "Lorraine Boissoneault – Guernica",
                candidate: "Lorraine Boissoneault",
                domain: "guernicamag.com"
            )
        )
        // Still fail-closed for distinct authors on the same publication domain
        #expect(
            !AuthorRegistryCacheStore.isAuthorNameCompatible(
                requested: "Lorraine Boissoneault – Guernica",
                candidate: "Another Writer – Guernica",
                domain: "guernicamag.com"
            )
        )
    }

    @Test("sanitizedAuthorBio seeded property test verifies duplicate rejection, pulled-quote filtering, and idempotence")
    func sanitizedAuthorBioSeededPropertyTest() {
        struct SeededPRNG {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9E3779B97F4A7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
                z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
                return z ^ (z >> 31)
            }
            mutating func pick<T>(_ array: [T]) -> T {
                array[Int(next() % UInt64(array.count))]
            }
        }

        var rng = SeededPRNG(state: 0x2026_1220_B100_0002)
        let excerpts = [
            "For nearly a decade the coastal weather station recorded tidal shifts nobody in the valley could explain.",
            "Every autumn the archival maps arrive wrapped in cedar paper from three different regional libraries.",
            "When the municipal ferry stopped running at dusk, commuters built an informal carpool along the ridge.",
            "Archaeologists excavating the limestone cellar found forty brass instruments preserved beneath river silt."
        ]
        let genuineBios = [
            "Journalist and essayist covering environmental history, urban infrastructure, and public archives.",
            "Independent researcher writing long-form dispatches on maritime trade and cartography.",
            "Author of \"Northern Bridges\" and contributing editor focusing on climate adaptation."
        ]
        let quoteOpeners: [(String, String)] = [("\"", "\""), ("\u{201C}", "\u{201D}")]

        for _ in 0..<80 {
            let excerpt = rng.pick(excerpts)
            let genuine = rng.pick(genuineBios)
            let (openQ, closeQ) = rng.pick(quoteOpeners)

            // Exact or truncated excerpt as bio MUST be rejected
            #expect(
                AuthorIdentityMatcher.sanitizedAuthorBio(
                    excerpt,
                    articleTitles: ["Unrelated Title"],
                    articleSummaries: [excerpt]
                ) == nil
            )
            let truncated = String(excerpt.prefix(48)) + "…"
            #expect(
                AuthorIdentityMatcher.sanitizedAuthorBio(
                    truncated,
                    articleTitles: [],
                    articleSummaries: [excerpt]
                ) == nil
            )

            // Pulled dialogue quote MUST be rejected even with zero article summaries
            let pulledQuote = "\(openQ)\(String(excerpt.prefix(30)))\(closeQ) she said quietly."
            #expect(
                AuthorIdentityMatcher.sanitizedAuthorBio(
                    pulledQuote,
                    articleTitles: [],
                    articleSummaries: []
                ) == nil
            )

            // Genuine bio MUST be preserved and idempotent
            let kept = AuthorIdentityMatcher.sanitizedAuthorBio(
                "  \(genuine)\n ",
                articleTitles: ["Field Dispatch"],
                articleSummaries: [excerpt]
            )
            #expect(kept == genuine)
            #expect(
                AuthorIdentityMatcher.sanitizedAuthorBio(
                    kept,
                    articleTitles: ["Field Dispatch"],
                    articleSummaries: [excerpt]
                ) == genuine
            )
        }
    }
}
