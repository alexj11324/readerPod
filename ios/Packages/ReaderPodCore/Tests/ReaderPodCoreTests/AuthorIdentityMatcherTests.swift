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
}
