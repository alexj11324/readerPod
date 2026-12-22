import Foundation
import Testing
@testable import ReaderPodCore

@Suite("FeedSubscriptionArticleMatcher")
struct FeedSubscriptionArticleMatcherTests {
    @Test("Multi-author Chinese publication RSSHub feed matches all real-author articles on sspai.com")
    func multiAuthorSspaiPublicationMatchesAllContributors() {
        let target = FeedSubscriptionMatchTarget(
            sourceKind: .feed,
            feedURL: "rsshub://sspai/index",
            siteDomain: "sspai.com",
            title: "少数派 sspai · 首页"
        )

        let contributors: [(title: String, author: String, url: String)] = [
            ("社区速递 171", "Matrix机器人", "https://sspai.com/post/121501"),
            ("App+1｜lil babel", "Ventuss", "https://sspai.com/post/121502"),
            ("回顾 2026：我的效率工具演进", "PiEgg", "https://sspai.com/post/121503"),
            ("派早报：苹果发布新系统更新", "少数派编辑部", "https://sspai.com/post/121504"),
            ("派评｜近期值得关注的 App", "manman", "https://sspai.com/post/121505"),
            ("桌面改造指南 2026", "大大大K", "https://sspai.com/post/121506"),
        ]

        for sample in contributors {
            let article = FeedMatchArticleCandidate(
                canonicalURL: sample.url,
                sourceDomain: "sspai.com",
                title: sample.title,
                authors: [sample.author],
                publishedAt: Date(timeIntervalSince1970: 1_766_400_000)
            )
            #expect(
                FeedSubscriptionArticleMatcher.matches(article: article, target: target),
                "Expected publication feed \(target.title) to match contributor \(sample.author)"
            )
        }

        // Articles from an unrelated domain must NOT match.
        let foreignArticle = FeedMatchArticleCandidate(
            canonicalURL: "https://theatlantic.com/ideas/archive/2026/12/test/",
            sourceDomain: "theatlantic.com",
            title: "Unrelated Atlantic Piece",
            authors: ["Derek Thompson"]
        )
        #expect(!FeedSubscriptionArticleMatcher.matches(article: foreignArticle, target: target))
    }

    @Test("Multi-author English publication matches articles by distinct human contributors")
    func multiAuthorEnglishPublicationMatchesAllContributors() {
        let target = FeedSubscriptionMatchTarget(
            sourceKind: .feed,
            feedURL: "https://www.theatlantic.com/feed/all/",
            siteDomain: "theatlantic.com",
            title: "The Atlantic"
        )

        for author in ["David Brooks", "Derek Thompson", "Annie Lowrey"] {
            let article = FeedMatchArticleCandidate(
                canonicalURL: "https://www.theatlantic.com/ideas/archive/2026/12/\(author.lowercased().replacingOccurrences(of: " ", with: "-"))/",
                sourceDomain: "www.theatlantic.com",
                title: "Essay by \(author)",
                authors: [author]
            )
            #expect(FeedSubscriptionArticleMatcher.matches(article: article, target: target))
        }
    }

    @Test("Individual writer subscription strictly isolates contributors on the same publication")
    func individualWriterStrictlyRejectsOtherContributorsOnSamePublication() {
        let davidAuthorID = AuthorIdentityMatcher.deterministicAuthorID(
            domain: "theatlantic.com",
            authorName: "David Brooks"
        )
        let derekAuthorID = AuthorIdentityMatcher.deterministicAuthorID(
            domain: "theatlantic.com",
            authorName: "Derek Thompson"
        )

        let writerTarget = FeedSubscriptionMatchTarget(
            sourceKind: .writer,
            feedURL: "https://www.theatlantic.com/author/david-brooks/feed/",
            siteDomain: "theatlantic.com",
            title: "David Brooks",
            authorID: davidAuthorID
        )

        let davidArticle = FeedMatchArticleCandidate(
            canonicalURL: "https://www.theatlantic.com/ideas/archive/2026/12/david-piece/",
            sourceDomain: "theatlantic.com",
            title: "David's Column",
            authors: ["David Brooks"],
            authorID: davidAuthorID
        )
        let derekArticle = FeedMatchArticleCandidate(
            canonicalURL: "https://www.theatlantic.com/ideas/archive/2026/12/derek-piece/",
            sourceDomain: "theatlantic.com",
            title: "Derek's Column",
            authors: ["Derek Thompson"],
            authorID: derekAuthorID
        )
        let derekArticleNoID = FeedMatchArticleCandidate(
            canonicalURL: "https://www.theatlantic.com/ideas/archive/2026/12/derek-no-id/",
            sourceDomain: "theatlantic.com",
            title: "Derek Without ID",
            authors: ["Derek Thompson"]
        )
        let authorlessAtlantic = FeedMatchArticleCandidate(
            canonicalURL: "https://www.theatlantic.com/ideas/archive/2026/12/anonymous/",
            sourceDomain: "theatlantic.com",
            title: "Staff Editorial",
            authors: []
        )

        #expect(FeedSubscriptionArticleMatcher.matches(article: davidArticle, target: writerTarget))
        #expect(!FeedSubscriptionArticleMatcher.matches(article: derekArticle, target: writerTarget))
        #expect(!FeedSubscriptionArticleMatcher.matches(article: derekArticleNoID, target: writerTarget))
        #expect(!FeedSubscriptionArticleMatcher.matches(article: authorlessAtlantic, target: writerTarget))

        // Even if sourceKind is `.feed`, an author-scoped feedURL (/author/...) still enforces strict writer isolation.
        let authorURLFeedTarget = FeedSubscriptionMatchTarget(
            sourceKind: .feed,
            feedURL: "https://www.theatlantic.com/author/david-brooks/feed/",
            siteDomain: "theatlantic.com",
            title: "David Brooks"
        )
        #expect(FeedSubscriptionArticleMatcher.matches(article: davidArticle, target: authorURLFeedTarget))
        #expect(!FeedSubscriptionArticleMatcher.matches(article: derekArticleNoID, target: authorURLFeedTarget))
    }

    @Test("Shared-hosting RSSHub route matches ONLY live-entry URLs/titles and never leaks unrelated repos")
    func sharedHostingRssHubMatchesOnlyLiveEntries() {
        let now = Date(timeIntervalSince1970: 1_766_400_000)
        let target = FeedSubscriptionMatchTarget(
            sourceKind: .feed,
            feedURL: "rsshub://github/trending/daily",
            siteDomain: "github.com",
            title: "GitHub Trending"
        )

        let liveIndex = LiveFeedMembershipIndex(
            entries: [
                LiveFeedEntryDescriptor(
                    link: "https://github.com/apple/swift-testing",
                    title: "apple/swift-testing: Modern Swift Testing Framework",
                    publishedAt: now
                ),
                LiveFeedEntryDescriptor(
                    link: "https://github.com/groue/GRDB.swift",
                    title: "groue/GRDB.swift: SQLite Toolkit for Swift",
                    publishedAt: now
                ),
            ],
            fallbackDomain: "github.com"
        )

        // Matching URL with http/www/tracking variants MUST match via liveEntries.
        let matchingRepo = FeedMatchArticleCandidate(
            canonicalURL: "http://www.github.com/apple/swift-testing/?utm_source=rsshub",
            sourceDomain: "github.com",
            title: "apple/swift-testing: Modern Swift Testing Framework",
            authors: ["apple"],
            publishedAt: now
        )
        // Unrelated github.com repo MUST NOT match (even with liveEntries present or empty).
        let unrelatedRepo = FeedMatchArticleCandidate(
            canonicalURL: "https://github.com/unrelated/private-tool",
            sourceDomain: "github.com",
            title: "unrelated/private-tool",
            authors: ["unrelated"],
            publishedAt: now
        )

        #expect(FeedSubscriptionArticleMatcher.matches(article: matchingRepo, target: target, liveEntries: liveIndex))
        #expect(!FeedSubscriptionArticleMatcher.matches(article: unrelatedRepo, target: target, liveEntries: liveIndex))
        #expect(!FeedSubscriptionArticleMatcher.matches(article: unrelatedRepo, target: target, liveEntries: .empty))

        // Same-week title mirror matches via 7-day window; 3-week-old item does NOT.
        let sameWeekMirror = FeedMatchArticleCandidate(
            canonicalURL: "https://github.com/groue/GRDB.swift/releases/latest",
            sourceDomain: "github.com",
            title: "groue/GRDB.swift: SQLite Toolkit for Swift",
            authors: ["groue"],
            publishedAt: now.addingTimeInterval(2 * 24 * 60 * 60)
        )
        let staleTitleCollision = FeedMatchArticleCandidate(
            canonicalURL: "https://github.com/groue/GRDB.swift/releases/old",
            sourceDomain: "github.com",
            title: "groue/GRDB.swift: SQLite Toolkit for Swift",
            authors: ["groue"],
            publishedAt: now.addingTimeInterval(-21 * 24 * 60 * 60)
        )
        #expect(FeedSubscriptionArticleMatcher.matches(article: sameWeekMirror, target: target, liveEntries: liveIndex))
        #expect(!FeedSubscriptionArticleMatcher.matches(article: staleTitleCollision, target: target, liveEntries: liveIndex))
    }

    @Test("Zone C private email newsletters NEVER leak into public RSS feeds and stay isolated by sender")
    func privateEmailNewsletterIsolation() {
        let publicSspaiFeed = FeedSubscriptionMatchTarget(
            sourceKind: .feed,
            feedURL: "rsshub://sspai/index",
            siteDomain: "sspai.com",
            title: "少数派 sspai · 首页"
        )
        let publicSubstackNewsletter = FeedSubscriptionMatchTarget(
            sourceKind: .newsletter,
            feedURL: "https://luttig.substack.com/feed",
            siteDomain: "luttig.substack.com",
            title: "Luttig's Newsletter"
        )
        let emailNewsletterSub = FeedSubscriptionMatchTarget(
            sourceKind: .newsletter,
            feedURL: "readerpod-mail://digest@sspai.com",
            siteDomain: "sspai.com",
            title: "少数派会员通讯"
        )
        let otherEmailNewsletterSub = FeedSubscriptionMatchTarget(
            sourceKind: .newsletter,
            feedURL: "readerpod-mail://news@other.example.com",
            siteDomain: "other.example.com",
            title: "Other Digest"
        )

        let privateGmailArticle = FeedMatchArticleCandidate(
            canonicalURL: "readerpod-mail://digest@sspai.com/msg-42",
            sourceDomain: "sspai.com",
            title: "会员专享周报 第 42 期",
            authors: ["少数派会员通讯"],
            isEmailNewsletter: true
        )
        let privateSubstackEmail = FeedMatchArticleCandidate(
            canonicalURL: "https://mail.google.com/mail/u/0/#inbox/abc123",
            sourceDomain: "luttig.substack.com",
            title: "Private Gmail Copy",
            authors: ["John Luttig"],
            isEmailNewsletter: true
        )
        let publicSubstackWebPost = FeedMatchArticleCandidate(
            canonicalURL: "https://luttig.substack.com/p/guest-essay",
            sourceDomain: "luttig.substack.com",
            title: "Guest Essay on Markets",
            authors: ["Guest Contributor"]
        )

        // Private email newsletters MUST NEVER leak into public RSS or RSSHub feeds.
        #expect(!FeedSubscriptionArticleMatcher.matches(article: privateGmailArticle, target: publicSspaiFeed))
        #expect(!FeedSubscriptionArticleMatcher.matches(article: privateSubstackEmail, target: publicSubstackNewsletter))

        // Private email newsletter matches its own email-protocol subscription and NOT unrelated newsletter subscriptions.
        #expect(FeedSubscriptionArticleMatcher.matches(article: privateGmailArticle, target: emailNewsletterSub))
        #expect(!FeedSubscriptionArticleMatcher.matches(article: privateGmailArticle, target: otherEmailNewsletterSub))

        // Dedicated web Substack newsletter still matches its public posts (including guest authors) without leaking private Gmail copies.
        #expect(FeedSubscriptionArticleMatcher.matches(article: publicSubstackWebPost, target: publicSubstackNewsletter))

        // Imported local PDFs tagged with a publisher domain must not bleed into public RSS feeds via domain fallback.
        let importedPDF = FeedMatchArticleCandidate(
            canonicalURL: "https://local.getreaderpod.app/art-pdf-1",
            sourceDomain: "sspai.com",
            title: "Local Imported PDF",
            authors: ["Me"],
            sourceType: .pdf,
            isLocalFileImport: true
        )
        #expect(!FeedSubscriptionArticleMatcher.matches(article: importedPDF, target: publicSspaiFeed))
    }
}
