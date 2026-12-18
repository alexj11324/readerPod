# ReaderPod navigation and visual identity rules

- **Date**: 2026-12-09
- **Related Issues**: `#12` (Author & Publisher Registry, 4-Class Image Separation, Author Isolation), `#48` (Inbox / Following / Add Sources IA Convergence)
- **Related ADRs**: [`ADR-0012`](../adr/ADR-0012-author-publisher-registry-and-enrichment.md), [`ADR-0015`](../adr/ADR-0015-ios26-native-hig-and-four-layer-anti-regression.md), [`ADR-0020`](../adr/ADR-0020-author-registry-rsshub-firecrawl.md), [`ADR-0038`](../adr/ADR-0038-feed-and-newsletter-ingestion-standardization.md)
- **Compliance**: `AGENTS.md` §1 (personal library, native iOS/iPadOS), §7 D8 (iOS 26 HIG & Anti-AI-Slop), §7 D9 (Zero Hardcoded Publisher/Author Whitelists)

---

## 1. Findings from the ReaderPod review

The December 2026 review identified two problems with managing subscriptions.

- **Adding a source (#48).** Two screens opened different sheets for the same task. Adding an RSS feed from the subscription list required a detour through Following. A single coordinator now owns both entry points.
- **Identifying a writer (#12).** Some rows displayed the publisher’s icon for every writer at that publication and opened a feed instead of a writer profile. Writer rows need a verified portrait and a canonical author ID. The identity rules below specify the fallback when either is missing.

The audit used the name Inbox for the subscriptions tab. The app now calls it Feeds. The wire value remains `inbox`.

---

## 2. Converged Information Architecture (IA) Sitemap

ReaderPod keeps **strictly 4 top-level tabs** on iPhone (`TabView`) and **0 new top-level tabs**.

```text
ReaderPod Root
├── [Tab 1 / Sidebar] Discover (Editorial Discovery & Recommendations)
│   ├── Article Card ──(push)──▶ ArticleReaderView / TranscriptReaderView
│   └── Byline Tap   ──(push)──▶ AuthorDetailView (canonical author_id)
│
├── [Tab 2 / Sidebar] Feeds (subscribed articles and newsletters)
│   ├── Article Row  ──(push / split detail)──▶ ArticleReaderView / TranscriptReaderView
│   ├── Toolbar: Following ──(iPhone: push | iPad: select Sidebar.following)──▶ SubscriptionsView ("Following")
│   ├── Toolbar: + Add Sources ──(root sheet: SourceAddCoordinator)──▶ AddSourcesView (1-tap!)
│   ├── Toolbar: ··· More ──▶ Filter Feeds / Select Items / Mark All as Read
│   └── Toolbar: Profile ──(fullScreenCover)──▶ ProfileSheetView
│
├── [Tab 3 / Sidebar] Queue (Read-it-later Queue & Active Reading)
│   └── Article Row  ──(push / split detail)──▶ ArticleReaderView / TranscriptReaderView
│
├── [Tab 4 / Sidebar] Search (Library & Source Search)
│
└── [iPad Sidebar Library Section]
    ├── Notebook
    ├── Archive
    └── Following (SubscriptionsView — MANAGE FOLLOWED SOURCES ONLY)
        ├── Unified Filter Chips: All | Writers | Feeds | Newsletters
        ├── Search Following (inline .searchable)
        ├── Writer Row      ──(push)──▶ AuthorDetailView (canonical author_id)
        ├── Feed Row        ──(push)──▶ FeedDetailView (canonical feed_id / feedURL)
        ├── Newsletter Row  ──(root sheet: SourceAddCoordinator.manageGmail)──▶ GmailConnectionDetailView
        ├── Unfollow Button ──(confirmationDialog + Undo toast)
        └── Toolbar: + Add Sources ──(EXACT SAME root sheet: SourceAddCoordinator)──▶ AddSourcesView
```

### Shared Modal Flow: Unified `AddSourcesView` (Single `SourceAddCoordinator` Owner)

```text
RootSheet (.addSources(SourceAddRoute)) ── Hosted ONCE at ReaderPodApp root
└── NavigationStack (Title: "Add Sources", Leading: "Done", Segmented: [Feeds & Writers | Newsletters])
    ├── Segment 1: Feeds & Writers
    │   ├── Native .searchable ("Search writers, feeds, or paste URL")
    │   ├── Direct URL / RSS Input Row
    │   │   ├── Follow Pill ──▶ validateAndSubscribeFeed (Edge canonical parser / RSS discovery)
    │   │   └── Row Tap ──(push)──▶ FeedDetailView (canonical feed_id / feedURL)
    │   ├── Identity Search Results (Writers / Feeds / Newsletters)
    │   │   ├── Writer Result ──(push)──▶ AuthorDetailView (canonical author_id)
    │   │   └── Feed Result   ──(push)──▶ FeedDetailView (canonical feed_id)
    │   └── Category Carousels (LazyHStack + bounded batch R2 avatar hydration)
    │       ├── Category Header ──(push)──▶ WriterCategoryListView
    │       └── Writer Card     ──(push)──▶ AuthorDetailView (canonical author_id)
    │
    └── Segment 2: Newsletters
        ├── Section A: Gmail Connection (Account OAuth State — Clearly Separated from Senders)
        │   ├── Disconnected    ──▶ Connect Gmail (ASWebAuthenticationSession OAuth)
        │   ├── Connected       ──▶ Account Status + "Choose & Manage Newsletters" ──(push)──▶ GmailConnectionDetailView
        │   └── Session Expired ──▶ Warning Status + Reconnect Gmail / Manage Connection
        └── Section B: Email Forwarding
            ├── Dedicated ReaderPod Forwarding Address (Copy + Share + Check Forwarded Issues)
            └── Collapsible Inline Setup Steps (Gmail / Apple Mail / Outlook — ZERO stacked sheets)
```

---

## 3. Navigation & Ownership Matrix

| Responsibility | Owner | Explicit Non-Owner (Prohibited) | Presentation Style | Dismiss / Return Path |
| --- | --- | --- | --- | --- |
| Read & triage subscribed items | `InboxListView` | `SubscriptionsView`, `AddSourcesView` | Root Tab / SplitView Content | Swipe actions / Back from Reader |
| Manage followed writers, feeds, newsletters (filter, search, unfollow, sync health) | `SubscriptionsView` ("Following") | `InboxListView`, `AddSourcesView` | iPhone: Push onto Inbox `NavigationStack`<br>iPad: Sidebar `.subscriptions` ("Following") | Native Back / swipe-back to Inbox (iPhone) or Sidebar switch (iPad) |
| Discover & add ANY source (Writer, RSS/URL Feed, Gmail Newsletter, Forwarding) | `SourceAddCoordinator` + `AddSourcesView` | Local `@State` sheets in `InboxListView` or `SubscriptionsView` | Single Root Sheet (`ReaderPodApp.RootSheet.addSources`) | `Done` button or interactive sheet dismiss returns directly to caller (`Inbox` or `Following`), where new source is immediately visible |
| Gmail OAuth connection status vs. sender selection | `AddSourcesView` (Newsletters segment) → pushes `GmailConnectionDetailView` | Separate `InboxActiveSheet` / `SubscriptionsActiveSheet` enums | Pushed inside `AddSourcesView`'s `NavigationStack` (never stacked sheet-on-sheet) | Back to Newsletters segment or `Done` to return to Inbox/Following |
| Individual writer profile, bio, follow/bell, cross-site works | `AuthorDetailView` | `FeedDetailView` | Pushed inside caller's `NavigationStack` (`AddSourcesView`, `SubscriptionsView`, `ArticleReaderView`, `DiscoverView`) | Native Back / interactive left-edge swipe-back |
| Publication / RSS feed preview & subscription | `FeedDetailView` | `AuthorDetailView` | Pushed for `.feed` / `.customURL` targets ONLY | Native Back / interactive left-edge swipe-back |

### Adaptive iPhone vs. iPad Behavior

| Flow | iPhone (`horizontalSizeClass == .compact`) | iPad (`horizontalSizeClass == .regular`) |
| --- | --- | --- |
| Open Following from Inbox | Pushes `SubscriptionsView` on Inbox `NavigationStack` (tab bar hidden in pushed detail; native swipe-back) | Selects `SidebarDestination.subscriptions` ("Following") in `NavigationSplitView` sidebar |
| Open Add Sources from Inbox `+` or Following `+` | Presents single root `.sheet` (`AddSourcesView` inside `NavigationStack`) | Presents single root `.sheet` (form-sheet modal, adaptive width) without disturbing SplitView detail pane |
| Tap article in Inbox / Following / Feed / Author Detail | Pushes `ArticleReaderView` / `TranscriptReaderView` | Updates `store.selectedArticleID` in SplitView detail column (or pushes inside modal sheet when previewing inside `AddSourcesView`) |
| Tap Writer in Add Sources / Following / Reader | Pushes `AuthorDetailView` on current `NavigationStack` | Pushes `AuthorDetailView` on current `NavigationStack` |

---

## 4. Strict 4-Class Image Separation & Canonical Identity Contract (#12)

### 4.1 Four Mutually Exclusive Visual Classes

| Class | Component | Primary Data Source | Fallback | Strictly Forbidden |
| --- | --- | --- | --- | --- |
| **1. Writer** (`Person`) | `AuthorPortraitAvatarView` | Verified personal portrait via canonical `author_id` → R2 Avatar Mirror (`/v1/authors/avatar/:key`) → `AuthorAvatarCache` (composite `(domain, authorName)`) → verified personal-site portrait | Clean editorial **initials monogram** (circular / neutral surface) | **NEVER** render publisher brand logos (`BrandAtlantic`, `BrandNYT`, `BrandSubstack`, `BrandX`), multi-author favicons, or article cover photos as a writer's face |
| **2. Publisher / Feed** (`Organization`) | `SourceFaviconView` (`preferSiteIconOnly: true`) | Bundled `.xcassets` brand asset → Permanent R2 Publisher Brand icon → High-res domain favicon | Neutral domain initial / globe badge | **NEVER** use to render individual writer cards, carousels, search writer rows, or writer following rows |
| **3. Newsletter** (`NewsletterSender`) | `NewsletterSenderBadgeView` | Sender/newsletter verified brand icon or domain icon with clear newsletter identity (never conflated with another writer's personal portrait unless verified) | Neutral newsletter envelope / sender monogram | **NEVER** steal an unrelated writer's portrait or poison a writer's `author_id` |
| **4. Article Artwork** (`Cover / Inline`) | `FixedAspectImage` / `ArticleArtworkThumbnailView` | Explicit article structural `cover` or first inline `image` block (`mediaRef`) | Falls back to Class 3 (if newsletter), Class 1 (if verified writer portrait), or Class 2 (publisher mark) via explicit `EntityLeadingArtworkView` | **NEVER** leak social-only generic cards or publisher logos into writer portrait caches |

### 4.2 Canonical Identity, Disambiguation & Zero Hardcoded Publisher Lists (D9)

1. **Deterministic Cross-Stack `author_id`**:
   - Both Cloudflare Edge (`infra/workers/author-registry.ts` `computeDeterministicAuthorId`) and iOS (`ReaderPodCore` `AuthorIdentityMatcher.deterministicAuthorID`) derive the exact same RFC-4122 UUID v5 from `readerpod:author:v2:writer:<normalized_domain>::<normalized_slug>` (or `same_as` when cross-domain identity is verified on server).
2. **Canonical `feed_id` & Persisted `FollowedSourceKind`**:
   - Every `FeedSubscriptionItem` persists `sourceKind` (`.writer` | `.feed` | `.newsletter`), canonical `feedID` (SHA-256 derived from normalized `feedURL`), optional `authorID`, and optional verified `authorAvatarURL`.
   - Legacy subscriptions infer `sourceKind` purely from structural signals (author path segments `/author/`, `/authors/`, `/profile/`, `/column/`, `/by/`, `readerpod-mail://`, verified personal-site profile, `authorMatchesSiteDomain`) — **zero hardcoded editorial publication or writer domain arrays** (D9).
3. **Fail-Closed Disambiguation Rules**:
   - **Same-name distinct authors** (e.g., *Alex Chen* at `theatlantic.com` vs. *Alex Chen* at `sspai.com`): distinct `author_id`s; `AuthorAvatarCacheStore`, `AuthorRegistryCacheStore`, and `AuthorIdentityMatcher.matchesArticle` NEVER collapse them via bare `author:<name>` or name-only subscription matching.
   - **Same author across multiple publications**: unified ONLY via verified `same_as` / `source_domains` / canonical `author_id` from Author Registry V2 (`ADR-0020`).
   - **Multi-author publications** (*The Atlantic*, *NYT*, *sspai.com*, or any unseen publication worldwide) & **shared-hosting platforms** (`substack.com`, `medium.com`, `x.com`, etc.): never share avatars or articles by bare domain; slug-substring URL matching is removed completely.
4. **Bounded Read-Only Batch Hydration & Zero Scroll-Triggered Paid Calls**:
   - Edge exposes read-only `POST /v1/authors/batch` (hard cap `<= 30` writers/request, R2-only `<100ms`, zero upstream scraping, zero RSSHub wakes, zero Firecrawl/paid calls).
   - `AuthorBatchHydrationCoordinator` (`ReaderPodCore`) filters fresh positive hits (24h TTL) and fresh negative-cache tombstones (6h TTL), deduplicates in-flight keys, and issues at most one bounded batch request per screen mount — **zero per-scroll network calls**.

---

## 5. Privacy Zone B/C vs. Zone A Newsletter Deduplication

ReaderPod applies its three privacy zones when the same article arrives through multiple sources.
- **Authorized email newsletters** (Gmail OAuth / private forwarding, Zone B/C) and **public RSS/writer posts** (Zone A) are deduplicated **strictly locally within the user's private library** (`InboxNewsletterDeduplicator` in `ReaderPodCore`).
- Match requires ALL three signals: (1) normalized title equality (min 12 chars, prefixes stripped), (2) compatible sender domain or normalized author/sender name, and (3) publish/received timestamps within `±7 days`.
- **Precedence**: The authorized newsletter takes precedence over an unread public RSS copy in Inbox (preserving user tags/favorites/notes; never deleting Queue/Archive items with user annotations).
- **Zero Cross-User Leakage & Zero Background Paid Calls**: Deduplication never writes Zone B/C email content to Zone A discovery/R2 and emits 0 translation, TTS, or LLM requests.
