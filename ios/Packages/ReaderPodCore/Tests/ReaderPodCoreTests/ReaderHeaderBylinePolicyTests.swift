import Foundation
import Testing
@testable import ReaderPodCore

/// Deterministic SplitMix64 generator for reproducible, TSan-safe property tests.
private struct SplitMix64Generator: RandomNumberGenerator, Sendable {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextBool() -> Bool {
        (next() & 1) == 1
    }

    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        Int.random(in: range, using: &self)
    }

    mutating func pick<T>(from array: [T]) -> T {
        precondition(!array.isEmpty)
        return array[nextInt(in: 0...(array.count - 1))]
    }
}

@Suite("ReaderHeaderBylinePolicy — Masthead & Byline Deduplication")
struct ReaderHeaderBylinePolicyTests {

    @Test("Unsigned multi-author publication with masthead returns compactMetadataOnly")
    func unsignedMultiAuthorPublicationSuppressesDuplicate() {
        let mode = ReaderHeaderBylinePolicy.decide(
            rawAuthors: [],
            resolvedProfileDisplayName: nil,
            isPersonalSiteProfile: false,
            publisherDisplayName: "Eurozine",
            publisherDomain: "eurozine.com",
            showsPublicationMasthead: true
        )
        #expect(mode == .compactMetadataOnly)
    }

    @Test("Domain-as-author strings are dropped and return compactMetadataOnly when masthead is shown")
    func domainAsAuthorSuppressedWhenMastheadShown() {
        for rawDomain in [
            "eurozine.com",
            "www.eurozine.com",
            "EUROZINE.COM",
            "m.eurozine.com",
            "https://www.eurozine.com/speech-to-europe/",
            "http://eurozine.com",
            "eurozine.com/en/articles",
            "editor@eurozine.com"
        ] {
            let mode = ReaderHeaderBylinePolicy.decide(
                rawAuthors: [rawDomain],
                resolvedProfileDisplayName: nil,
                isPersonalSiteProfile: false,
                publisherDisplayName: "Eurozine",
                publisherDomain: "eurozine.com",
                showsPublicationMasthead: true
            )
            #expect(mode == .compactMetadataOnly, "Expected compactMetadataOnly for raw domain/URL '\(rawDomain)'")
        }
    }

    @Test("Publisher name echoing publication masthead is suppressed on multi-author publications")
    func publisherNameAsAuthorSuppressedWhenMastheadShown() {
        let cases: [(authors: [String], pubName: String, domain: String)] = [
            (["Eurozine"], "Eurozine", "eurozine.com"),
            (["eurozine"], "Eurozine", "eurozine.com"),
            (["By Eurozine"], "Eurozine", "eurozine.com"),
            (["Eurozine"], "eurozine.com", "eurozine.com"),
            (["Eurozine Editorial"], "Eurozine", "eurozine.com"),
            (["Eurozine Staff"], "eurozine.com", "eurozine.com"),
            (["The Wall Street Journal"], "The Wall Street Journal", "wsj.com"),
            (["Wall Street Journal"], "The Wall Street Journal", "wsj.com"),
            (["WSJ"], "The Wall Street Journal", "wsj.com"),
            (["The Guardian"], "theguardian.com", "theguardian.com"),
            (["New York Times"], "The New York Times", "nytimes.com"),
            (["Harvard Business Review"], "hbr.org", "hbr.org"),
            (["Quanta Magazine"], "quantamagazine.org", "quantamagazine.org"),
            (["Apple News"], "The Wall Street Journal", "wsj.com"),
            (["apple.news"], "The Wall Street Journal", "wsj.com")
        ]

        for testCase in cases {
            let mode = ReaderHeaderBylinePolicy.decide(
                rawAuthors: testCase.authors,
                resolvedProfileDisplayName: nil,
                isPersonalSiteProfile: false,
                publisherDisplayName: testCase.pubName,
                publisherDomain: testCase.domain,
                showsPublicationMasthead: true
            )
            #expect(
                mode == .compactMetadataOnly,
                "Expected compactMetadataOnly for \(testCase.authors) on \(testCase.domain) (\(testCase.pubName))"
            )
        }
    }

    @Test("Organization profile displayName echoing publication is also suppressed when masthead is shown")
    func organizationProfileEchoSuppressed() {
        let mode = ReaderHeaderBylinePolicy.decide(
            rawAuthors: [],
            resolvedProfileDisplayName: "Eurozine",
            isPersonalSiteProfile: false,
            publisherDisplayName: "Eurozine",
            publisherDomain: "eurozine.com",
            showsPublicationMasthead: true
        )
        #expect(mode == .compactMetadataOnly)

        let rawDomainProfile = ReaderHeaderBylinePolicy.decide(
            rawAuthors: [],
            resolvedProfileDisplayName: "eurozine.com",
            isPersonalSiteProfile: false,
            publisherDisplayName: "Eurozine",
            publisherDomain: "eurozine.com",
            showsPublicationMasthead: true
        )
        #expect(rawDomainProfile == .compactMetadataOnly)
    }

    @Test("Signed multi-author article preserves human author display name")
    func signedMultiAuthorArticlePreservesAuthor() {
        let mode = ReaderHeaderBylinePolicy.decide(
            rawAuthors: ["Simon Garnett"],
            resolvedProfileDisplayName: nil,
            isPersonalSiteProfile: false,
            publisherDisplayName: "Eurozine",
            publisherDomain: "eurozine.com",
            showsPublicationMasthead: true
        )
        #expect(mode == .author(displayName: "Simon Garnett"))
    }

    @Test("Mixed noisy and real authors keeps only real distinct authors and deduplicates")
    func mixedAuthorsFiltersNoiseAndPreservesHumanAuthors() {
        let mode = ReaderHeaderBylinePolicy.decide(
            rawAuthors: ["  ", "eurozine.com", "Eurozine", "Apple News", "Simon Garnett", "simon garnett", "Omri Boehm"],
            resolvedProfileDisplayName: nil,
            isPersonalSiteProfile: false,
            publisherDisplayName: "Eurozine",
            publisherDomain: "eurozine.com",
            showsPublicationMasthead: true
        )
        #expect(mode == .author(displayName: "Simon Garnett, Omri Boehm"))
    }

    @Test("Personal blog human authors are NEVER hidden even when name matches site domain or masthead")
    func personalBlogHumanAuthorsAreNeverHidden() {
        let andyVerified = ReaderHeaderBylinePolicy.decide(
            rawAuthors: ["Andy Matuschak"],
            resolvedProfileDisplayName: "Andy Matuschak",
            isPersonalSiteProfile: true,
            publisherDisplayName: "Andy Matuschak",
            publisherDomain: "andymatuschak.org",
            showsPublicationMasthead: true
        )
        #expect(andyVerified == .author(displayName: "Andy Matuschak"))

        let paulVerified = ReaderHeaderBylinePolicy.decide(
            rawAuthors: ["Paul Graham"],
            resolvedProfileDisplayName: "Paul Graham",
            isPersonalSiteProfile: true,
            publisherDisplayName: "paulgraham.com",
            publisherDomain: "paulgraham.com",
            showsPublicationMasthead: true
        )
        #expect(paulVerified == .author(displayName: "Paul Graham"))

        // Even when rawAuthors is empty, a verified personal-site profile still renders its human author.
        let paulFromProfile = ReaderHeaderBylinePolicy.decide(
            rawAuthors: [],
            resolvedProfileDisplayName: "Paul Graham",
            isPersonalSiteProfile: true,
            publisherDisplayName: "Paul Graham",
            publisherDomain: "paulgraham.com",
            showsPublicationMasthead: true
        )
        #expect(paulFromProfile == .author(displayName: "Paul Graham"))

        // Even on Frame 0 before profile hydration (isPersonalSiteProfile == false), a 2-word human name
        // on its own domain is preserved when publisherDisplayName is the domain rather than the name.
        let andyBeforeHydration = ReaderHeaderBylinePolicy.decide(
            rawAuthors: ["Andy Matuschak"],
            resolvedProfileDisplayName: nil,
            isPersonalSiteProfile: false,
            publisherDisplayName: "andymatuschak.org",
            publisherDomain: "andymatuschak.org",
            showsPublicationMasthead: true
        )
        #expect(andyBeforeHydration == .author(displayName: "Andy Matuschak"))

        // A raw domain on a personal site with no human name must STILL never show as an author.
        let personalSiteRawDomain = ReaderHeaderBylinePolicy.decide(
            rawAuthors: ["andymatuschak.org"],
            resolvedProfileDisplayName: nil,
            isPersonalSiteProfile: true,
            publisherDisplayName: "andymatuschak.org",
            publisherDomain: "andymatuschak.org",
            showsPublicationMasthead: true
        )
        #expect(personalSiteRawDomain == .compactMetadataOnly)
    }

    @Test("Human author names with initials or substring collisions with short domains are preserved")
    func humanNamesWithInitialsAndShortDomainCollisionsPreserved() {
        let rowling = ReaderHeaderBylinePolicy.decide(
            rawAuthors: ["J. K. Rowling"],
            resolvedProfileDisplayName: nil,
            isPersonalSiteProfile: false,
            publisherDisplayName: "Eurozine",
            publisherDomain: "eurozine.com",
            showsPublicationMasthead: true
        )
        #expect(rowling == .author(displayName: "J. K. Rowling"))

        let ebWhite = ReaderHeaderBylinePolicy.decide(
            rawAuthors: ["E.B. White"],
            resolvedProfileDisplayName: nil,
            isPersonalSiteProfile: false,
            publisherDisplayName: "The New Yorker",
            publisherDomain: "newyorker.com",
            showsPublicationMasthead: true
        )
        #expect(ebWhite == .author(displayName: "E.B. White"))

        let mortimerOnTime = ReaderHeaderBylinePolicy.decide(
            rawAuthors: ["Mortimer Smith"],
            resolvedProfileDisplayName: nil,
            isPersonalSiteProfile: false,
            publisherDisplayName: "TIME",
            publisherDomain: "time.com",
            showsPublicationMasthead: true
        )
        #expect(mortimerOnTime == .author(displayName: "Mortimer Smith"))
    }

    @Test("When no masthead is shown, unsigned article falls back to clean human-readable publisherDisplayName")
    func noMastheadFallsBackToPublisherDisplayName() {
        let mode = ReaderHeaderBylinePolicy.decide(
            rawAuthors: [],
            resolvedProfileDisplayName: nil,
            isPersonalSiteProfile: false,
            publisherDisplayName: "Eurozine",
            publisherDomain: "eurozine.com",
            showsPublicationMasthead: false
        )
        #expect(mode == .author(displayName: "Eurozine"))

        // Even when rawAuthors holds a raw domain, prefer human-readable publisherDisplayName.
        let domainAuthorMode = ReaderHeaderBylinePolicy.decide(
            rawAuthors: ["eurozine.com"],
            resolvedProfileDisplayName: nil,
            isPersonalSiteProfile: false,
            publisherDisplayName: "Eurozine",
            publisherDomain: "eurozine.com",
            showsPublicationMasthead: false
        )
        #expect(domainAuthorMode == .author(displayName: "Eurozine"))

        // Aggregator wrapper label is skipped in favor of clean publisher domain.
        let wrapperFallback = ReaderHeaderBylinePolicy.decide(
            rawAuthors: ["Apple News"],
            resolvedProfileDisplayName: nil,
            isPersonalSiteProfile: false,
            publisherDisplayName: "Apple News",
            publisherDomain: "wsj.com",
            showsPublicationMasthead: false
        )
        #expect(wrapperFallback == .author(displayName: "wsj.com"))

        // Completely empty metadata still fails cleanly to compactMetadataOnly.
        let emptyFallback = ReaderHeaderBylinePolicy.decide(
            rawAuthors: [],
            resolvedProfileDisplayName: nil,
            isPersonalSiteProfile: false,
            publisherDisplayName: "",
            publisherDomain: "",
            showsPublicationMasthead: false
        )
        #expect(emptyFallback == .compactMetadataOnly)
    }

    @Test("CJK authors and publications follow identical deduplication semantics")
    func cjkAuthorsAndPublications() {
        let distinctCJK = ReaderHeaderBylinePolicy.decide(
            rawAuthors: ["张小龙"],
            resolvedProfileDisplayName: nil,
            isPersonalSiteProfile: false,
            publisherDisplayName: "WeChat",
            publisherDomain: "mp.weixin.qq.com",
            showsPublicationMasthead: true
        )
        #expect(distinctCJK == .author(displayName: "张小龙"))

        let echoedCJK = ReaderHeaderBylinePolicy.decide(
            rawAuthors: ["财新网"],
            resolvedProfileDisplayName: nil,
            isPersonalSiteProfile: false,
            publisherDisplayName: "财新网",
            publisherDomain: "caixin.com",
            showsPublicationMasthead: true
        )
        #expect(echoedCJK == .compactMetadataOnly)
    }

    @Test("Seeded SplitMix64 property test (200 randomized articles): raw domains NEVER render as author when masthead is shown")
    func propertyRawDomainsNeverRenderAsAuthorWithMasthead() {
        let seed: UInt64 = 0x5245_4144_4552_0202
        var rng = SplitMix64Generator(seed: seed)

        let hostCores = [
            "eurozine", "aeon", "quantamagazine", "theguardian", "newyorker",
            "theatlantic", "wired", "bloomberg", "reuters", "economist",
            "noemamag", "restofworld", "stratechery", "worksinprogress", "nature"
        ]
        let tlds = ["com", "org", "co.uk", "net", "io", "eu", "de", "news", "co", "media"]
        let prefixes = ["", "www.", "m.", "news.", "editorial."]
        let publisherDisplayNames = [
            "Eurozine", "Aeon", "Quanta Magazine", "The Guardian", "The New Yorker",
            "The Atlantic", "WIRED", "Bloomberg", "Reuters", "The Economist",
            "Noema Magazine", "Rest of World", "Stratechery", "Works in Progress", "Nature"
        ]
        let humanAuthors = [
            "Simon Garnett", "Omri Boehm", "Annie Lowrey", "Ed Yong", "Jia Tolentino",
            "Hannah Wohl", "J. K. Rowling", "E.B. White", "Deepa Seetharaman", "阮一峰"
        ]
        let personalAuthors: [(name: String, domain: String)] = [
            ("Andy Matuschak", "andymatuschak.org"),
            ("Paul Graham", "paulgraham.com"),
            ("Simon Willison", "simonwillison.net"),
            ("Gwern Branwen", "gwern.net")
        ]
        let wrapperBoilerplate = [
            "Apple News", "apple.news", "www.apple.news", "Google News", "news.google.com",
            "Flipboard", "Opening story...", "   ", ""
        ]

        for iteration in 0..<200 {
            let coreIdx = rng.nextInt(in: 0...(hostCores.count - 1))
            let core = hostCores[coreIdx]
            let tld = rng.pick(from: tlds)
            let domain = "\(core).\(tld)"
            let prefixedDomain = "\(rng.pick(from: prefixes))\(domain)"
            let pubName = rng.nextBool() ? publisherDisplayNames[coreIdx] : domain
            let fullURL = "https://\(prefixedDomain)/articles/story-\(iteration)"

            let scenario = rng.nextInt(in: 0...4)
            switch scenario {
            case 0:
                // Unsigned or domain/URL/wrapper-only authors with masthead visible -> MUST be compactMetadataOnly
                let noisePool = [domain, prefixedDomain, domain.uppercased(), fullURL, "editor@\(domain)"] + wrapperBoilerplate
                let count = rng.nextInt(in: 0...3)
                var rawAuthors: [String] = []
                for _ in 0..<count {
                    rawAuthors.append(rng.pick(from: noisePool))
                }
                let profileNoise: String? = rng.nextBool() ? rng.pick(from: [domain, prefixedDomain, pubName]) : nil
                let result = ReaderHeaderBylinePolicy.decide(
                    rawAuthors: rawAuthors,
                    resolvedProfileDisplayName: profileNoise,
                    isPersonalSiteProfile: false,
                    publisherDisplayName: pubName,
                    publisherDomain: domain,
                    showsPublicationMasthead: true
                )
                #expect(
                    result == .compactMetadataOnly,
                    "Seed \(seed) iter \(iteration): expected compactMetadataOnly for noise \(rawAuthors) / profile \(String(describing: profileNoise)) on \(domain), got \(result)"
                )

            case 1:
                // Publisher name echo on multi-author publication with masthead visible -> MUST be compactMetadataOnly
                let result = ReaderHeaderBylinePolicy.decide(
                    rawAuthors: [pubName, prefixedDomain],
                    resolvedProfileDisplayName: pubName,
                    isPersonalSiteProfile: false,
                    publisherDisplayName: pubName,
                    publisherDomain: domain,
                    showsPublicationMasthead: true
                )
                #expect(
                    result == .compactMetadataOnly,
                    "Seed \(seed) iter \(iteration): publisher echo '\(pubName)' leaked on \(domain)"
                )

            case 2:
                // Signed human author mixed with raw domain noise -> MUST render human author and NEVER a raw domain
                let human = rng.pick(from: humanAuthors)
                let noise = rng.pick(from: [domain, prefixedDomain, fullURL, "Apple News"])
                let rawAuthors = rng.nextBool() ? [noise, human] : [human, noise]
                let result = ReaderHeaderBylinePolicy.decide(
                    rawAuthors: rawAuthors,
                    resolvedProfileDisplayName: nil,
                    isPersonalSiteProfile: false,
                    publisherDisplayName: pubName,
                    publisherDomain: domain,
                    showsPublicationMasthead: true
                )
                #expect(
                    result == .author(displayName: human),
                    "Seed \(seed) iter \(iteration): expected human author '\(human)', got \(result)"
                )
                if case .author(let displayed) = result {
                    #expect(!ReaderHeaderBylinePolicy.isRawDomainOrURL(displayed))
                }

            case 3:
                // Verified personal blog author -> MUST ALWAYS preserve the human author
                let personal = rng.pick(from: personalAuthors)
                let mastheadLabel = rng.nextBool() ? personal.name : personal.domain
                let useProfileOnly = rng.nextBool()
                let result = ReaderHeaderBylinePolicy.decide(
                    rawAuthors: useProfileOnly ? [] : [personal.name],
                    resolvedProfileDisplayName: personal.name,
                    isPersonalSiteProfile: true,
                    publisherDisplayName: mastheadLabel,
                    publisherDomain: personal.domain,
                    showsPublicationMasthead: true
                )
                #expect(
                    result == .author(displayName: personal.name),
                    "Seed \(seed) iter \(iteration): personal site author '\(personal.name)' was wrongly hidden"
                )

            default:
                // No masthead shown -> unsigned article falls back to publisherDisplayName (never empty or wrapper)
                let humanPubName = publisherDisplayNames[coreIdx]
                let result = ReaderHeaderBylinePolicy.decide(
                    rawAuthors: rng.nextBool() ? [] : [prefixedDomain, "Apple News"],
                    resolvedProfileDisplayName: nil,
                    isPersonalSiteProfile: false,
                    publisherDisplayName: humanPubName,
                    publisherDomain: domain,
                    showsPublicationMasthead: false
                )
                #expect(
                    result == .author(displayName: humanPubName),
                    "Seed \(seed) iter \(iteration): expected publisher fallback '\(humanPubName)' when masthead hidden, got \(result)"
                )
            }
        }
    }
}
