# Historical regression inventory

This review uses commit subjects through `d274071`. It includes fix-prefixed commits and subjects mentioning fixes, bugs or regressions. One commit can contain several defects. Unlabelled changes and reports outside Git are outside this inventory.

Each mapped row names a related property, which can cover only part of the commit. An open row means no corresponding property was confirmed in this review. It may already have example tests, a static check or a device test. No row implies a simulator run or a production check.

## Running the properties

Run these from the repository root with the project's test dependencies installed. Use a local PostgreSQL test database with pgvector for concurrency tests.

```sh
(cd backend && python -m pytest apps/*/tests/*properties*.py tests/test_history_properties.py apps/discovery/tests/test_{author_provenance,catalog_sync_api}.py apps/library/tests/test_library_api.py)
(cd infra && node --import ./workers/__tests__/ts-loader.mjs --test workers/__tests__/{*property*,entity-resolver,author-replay}.test.mjs)
swift test --package-path ios/Packages/ReaderPodCore --filter BugfixInvariantsPropertyTests
```

The Worker suite reports the seed and trial. Python parametrized IDs identify the failing sequence. Swift uses the existing seeded generator. The author tests mix guest posts, missing bylines, coauthors, repeated pages, namesakes and later corrections.

## Review by commit

### Related properties (57)

- `d274071` fix(edge): add signal-driven near-h1 author profile link fallback (#713) — Existing Worker properties · near-heading bylines, directory, audio, billing or refresh
- `b577957` fix(ios): remove Starter Packs, enforce authoritative Popular/categories & first-paint directory icons (#709) — directoryDisplayProperties · authorHostProperties
- `39f7e10` fix(directory): enforce strict authoritative charts, drop starter packs, sanitize titles, and emit https icon_url (#707) — Existing Worker properties · near-heading bylines, directory, audio, billing or refresh
- `e22cab5` fix(ios): bounded HTTP timeouts, honest error SSOT, fast refresh & 503 membership audio handling (#701) — Existing Core network and account properties
- `c90f668` fix(edge): resolve staging Discover 503, R2 overlay 2x trips, Discover enqueue TTFB, directory refresh 401, and quota/container timeouts (#698) — Existing Worker properties · near-heading bylines, directory, audio, billing or refresh
- `f4568c1` fix(tts): prevent cancelled stream R2 zero-byte cache poisoning and auto-heal corrupt audio entries (#683) — Existing Worker properties · near-heading bylines, directory, audio, billing or refresh
- `cc02505` fix(billing): enforce explicit RevenueCat verification and V2 SKU mapping (#681) — Existing Worker properties · near-heading bylines, directory, audio, billing or refresh
- `347336c` fix(billing): prevent sandbox receipts from changing production access (#602) (#609) — test_wrong_store_is_ignored_before_any_database_access
- `80da49e` fix(reader): turn Datawrapper article embeds into safe links (#567) (#568) — Datawrapper embeds
- `c43354c` fix(ios): don’t present unverified subscriptions as Free (#552) — Existing Core network and account properties
- `c964ee3` fix(transcripts): enforce read-only reuse and write-once immutability via TranscriptReusePolicy SSOT (#7) (#465) — transcriptReuseProperties · Tracking variations
- `72d9955` Fix caption and alt attribution for public Markdown figures (#460) — Image alt text
- `4175ecc` fix(privacy): verify isolated per-owner translation erasure, separate private cache bypass, and document processor unknowns (#336) (#377) — Private translations separate owners
- `90a99da` fix(newsletters): enforce owner-scoped forwarded inbox via authoritative NewsletterAlias (#421) (#450) — test_only_current_owner_can_read_after_arbitrary_alias_changes
- `2d76c21` fix(stt): enforce transcript-first reuse, long-podcast chunking, and read-only persistence (#7) (#423) — transcriptReuseProperties · Tracking variations
- `5884e7d` fix(metering): harden backend/edge cost admission, concurrency, retries, and SSOT parity (#32) (#443) — Repeated settlements
- `d3f1884` fix(discover): close Worker/Django paywall overlay parity gaps and verify automatic source recovery (#341) (#440) — Public policy uses host boundaries · test_paywall_applies_only_at_domain_boundaries
- `a90b200` fix(library): preserve pdf/epub source types, file_import provenance, and owner-scoped reopen/download (#337) (#344) — test_parsed_pdf_epub_keep_exact_library_types_reopen_download_and_owner_isolation
- `9bcd729` fix(tts): harden streaming TTS cancellation, concurrency, 429 retry, long-doc chunking, and fail-closed billing (#5) (#432) — Existing Worker streaming and cancellation properties
- `096f838` fix(translation): optimize long-form chunking, caching, single-flight, and Markdown link/table preservation (#8, #297) (#429) — Markdown preserves UTF-16 link locations
- `4346bf9` fix(extraction): preserve links, Markdown tables, and publisher images with 403/plaintext classification (#297) (#275) — Markdown preserves UTF-16 link locations
- `14a0572` fix(voices): simplify Edge catalog resilience, exclude Cantonese, align server catalog, and add cached previews (#6) (#362) — AI admission and voice exclusion
- `88cb093` fix(authors): harden cross-site identity reconciliation and fail-closed namesake disambiguation (#12) (#420) — Shared publication replay, column membership and X attribution
- `7aa8c7e` fix(django-cold-start): correlate Worker/Django X-Request-Id, defer heavy cold imports, and remove dead staging script (#351) (#422) — test_request_correlation_round_trip_at_every_length
- `9bafc7b` fix: verify Worker arrival before issuing paired release proof (#360) — Release arrival reports only the current version
- `e7bd5cf` fix: accept omitted suffix in native R2 catalog reads (#262) — R2 accepts exactly complete UTF-8 catalog ranges
- `c940742` Fix Discover resume on full-range R2 catalog reads (#261) — R2 accepts exactly complete UTF-8 catalog ranges
- `469360f` fix(authors): harden attribution evidence and continuation cost guards (#181) — Shared publication replay, column membership and X attribution
- `13f4a5c` fix(discover): preserve field-level sync ordering (#11) (#219) — Catalog retries · test_catalog_replay_prefix_keeps_latest_projection_and_independent_audit
- `584a4b9` fix(discover): order catalog projection replays (#218) — Catalog retries · test_catalog_replay_prefix_keeps_latest_projection_and_independent_audit
- `8afe0bf` fix(discover): preserve complete Jev audit records (#11) (#216) — Catalog retries · test_catalog_replay_prefix_keeps_latest_projection_and_independent_audit
- `b817b88` fix(discover): track audit run checkpoint revisions (#11) (#214) — Catalog retries · test_catalog_replay_prefix_keeps_latest_projection_and_independent_audit
- `7ee95cd` fix(discover): trust durable audit completion times (#11) (#211) — Catalog retries · test_catalog_replay_prefix_keeps_latest_projection_and_independent_audit
- `b7573a5` fix(discover): preserve daily audit revisions (#11) (#209) — Catalog retries · test_catalog_replay_prefix_keeps_latest_projection_and_independent_audit
- `976ea10` fix(discover): replicate daily run audit ledger (#11) (#208) — Catalog retries · test_catalog_replay_prefix_keeps_latest_projection_and_independent_audit
- `52bceea` fix(extraction): classify bot shells truthfully (#9) (#207) — Challenge pages and Apple News redirects
- `1b98a16` fix(discovery): reconcile author catalog provenance (#11) (#200) — Shared publication replay, column membership and X attribution
- `e72f00e` fix(reader): require explicit translation generation (#14) (#173) — AI admission and voice exclusion
- `be07f25` fix(discover): harden author catalog attribution (#11) (#190) — Shared publication replay, column membership and X attribution
- `a9a609d` fix(entities): parse feed XML prologs precisely (#185) — Feed verification depends on the XML root
- `924c9eb` fix(authors): heal wrong-author rows and bound continuation cost (#178) — Books and podcasts cannot exhaust editorial discovery limits
- `f03a217` fix(entities): harden verified feed and avatar URLs (#175) — Feed verification depends on the XML root
- `3fc1084` fix(entities): verify model-supplied URLs before caching (#174) — Feed verification depends on the XML root
- `2ce6620` fix(ios): restore runtime reader and Spotlight regressions (#141) — spotlightIdentityProperties · readerRefreshProperties
- `2b89549` fix(discover): harden Jev budget ledger accounting (#11) (#149) — Repeated settlements
- `8f051c8` fix(authors): separate books from editorial bibliography counts (#140) — Books and podcasts cannot exhaust editorial discovery limits
- `a7d8f3b` fix(authors): fail closed on incomplete attribution verification (#135) — Shared publication replay, column membership and X attribution
- `da1ea13` fix(ai): allow explicit entity resolution trigger (#14) (#137) — AI admission and voice exclusion
- `d1749eb` fix(authors): verify attribution and heal poisoned bibliographies (#129) — Shared publication replay, column membership and X attribution
- `30f92f8` fix(authors): heal canonical duplicate and utility works (#117) — Tracking variations
- `9585bb2` fix(ios,edge): resolve Apple News publisher branding, preserve paywall hero/preview, and align paywall UI with Apple iOS 26 HIG (#83) — Challenge pages and Apple News redirects
- `cf5b35d` fix(discover): remove implicit cloud stt self-healing (#87) — transcriptReuseProperties · Tracking variations
- `358d933` fix(infra,backend,ci): eliminate Django container cold-start timeout & preserve PlanetScale PG SSL params (#73) — test_postgres_options_survive_query_order
- `ff93960` fix(brand,edge,ios): map WeChat mp.weixin.qq.com to wechat.com (never qq.com Tencent QQ) & guard Brandfetch parent-domain rollups (#46) — Public policy uses host boundaries
- `9795638` fix(brand,ios,edge): Apple News 1:1 signal-driven masthead & WCAG color policy + Brandfetch domain-color precedence (#39) — Publisher swatches
- `144e6d3` fix(ios): prevent cloud Firecrawl scrape from overwriting clean local X/Podcast extractions — readerRefreshProperties
- `e3bbf18` fix(ios): display per-author circular avatar for X and shared-hosting articles — authorHostProperties

### Open for property coverage (109)

- `ef0b4c9` test(ios): add seeded property-based regression suite for iOS & ReaderPodCore bugfix invariants (#705)
- `8996eb4` test(edge): add deterministic seeded property-based regression guards and fix live sanitizer/proxy edge cases (#703)
- `d59b379` test(backend): add seeded property-based regression guards for #685, #693, #697 and fix IPv6 SSRF & tie-breaker bugs (#702)
- `38bd369` fix(edge): add L1 isolate cache, SWR, fast cold bootstrap, bounded concurrency, and Apple/Discover sync fixes (#699)
- `b4c0b2f` fix(ios): preserve Standard voices on partial catalog responses (#634) (#651)
- `4388ed9` fix(ios): let RevenueCat handle offer-code transactions without restoring receipts (#671) (#672)
- `3598b35` Integrate ReaderPod 1.0.1 release fixes (#669)
- `e777819` fix(iOS): render cold loads using each current layout (#664) (#665)
- `367996c` fix(ios): match Search home to the approved Figma frame (#624) (#628)
- `1779db0` Release ReaderPod 1.0.1 (6): account onboarding, entitlements and interface fixes (#625)
- `6c2a8c1` fix(iOS): retain shipped paywall formats and server-owned account deletion (#611)
- `bc4470f` test(discover): require the conditional validator in retention regression (#273)
- `1582ba8` fix(site): align the fallback homepage and Feeds labels with ReaderPod (#544)
- `112a86a` fix(edge): serve versioned /terms and /support legal pages directly from Worker (#539)
- `f649197` feat: Plus/Pro tiers, 7d silent trial, Offer Codes, verified account deletion & 20-domain production audit fixes (#517)
- `bb9cd26` fix(newsletters): bind mail.getreaderpod.app domain and fail-closed internal inbound auth (#421) (#461)
- `279ee0c` fix(discover): eliminate catalog verify/source-directory warm-path bottlenecks (#292) (#454)
- `5a00c74` fix(discover): harden resumable intake backlog with chunked review checkpoints and bounded recovery (#291) (#278)
- `821126d` fix(discover): bound refresh proofs with per-request dedup and complete skip-free pagination (#294) (#449)
- `f32c52a` fix(discover): remove dead prewarm stubs, harden Edge R2 cache auth/privacy, and add runtime spy proofs (#14) (#436)
- `31dc25a` qa(sandbox): simplify isolated Linux smoke receipts, fix Cubic bugs, and add tests (#346) (#348)
- `9d175aa` fix(discover): scope Related membership and recheck chart expiry (#385)
- `32977e8` fix(release): verify Django HTTP readiness before cutover (#364)
- `ec166f5` fix: reverify one signed read after release edge skew (#363)
- `3e823b7` fix: share capture source identity with source review (#355)
- `eb338cc` Log fixed rejection reasons for protected release proofs (#334)
- `3d569f3` fix(discover): admit approved articles incrementally without replacing prior inventory (#268)
- `0927eec` fix(discover): retain the full eligible acquisition catalog (#267)
- `d5c333a` fix(deploy): stage Django secret without ungated rollout (#224)
- `48b68bc` fix(security): fail closed on Django production debug (#223)
- `a4dd640` fix(observability): attribute publisher brand Firecrawl calls (#14) (#222)
- `92d8039` fix(discover): complete catalog replication recovery (#11) (#221)
- `c471fee` fix(discover): single-flight catalog sync leases (#220)
- `9fb440e` fix(discover): survive catalog sync cold starts (#11) (#217)
- `441dfa8` fix(discover): replicate complete Jev decisions (#11) (#215)
- `b35e888` fix(discover): checkpoint catalog sync chunks (#11) (#213)
- `17549f2` fix(discover): scope audit correction by projection (#11) (#212)
- `4bee542` fix(discover): restore legacy audit timestamps (#11) (#210)
- `51bbe39` fix(ingestion): tolerate Django container cold starts (#14) (#206)
- `de51007` fix(discovery): backfill concurrent author catalog rows (#11) (#199)
- `81b2921` fix(discovery): make author catalog backfill deployable (#11) (#194)
- `af7f15c` fix(deploy): make author catalog backfill resumable (#193)
- `01cde5d` fix(discover): index author bibliographies in long-term catalog (#11) (#177)
- `86fd09a` fix(ingestion): use backend container binding in workflows (#14) (#182)
- `22ea04b` fix(ingestion): restore internal RSS workflow API (#14) (#166)
- `66f629d` fix(authors): recall sparse bibliographies with editorial facets (#152)
- `36a0c9d` fix(discover): replicate Jev intelligence into PostgreSQL (#11) (#162)
- `e210cbd` fix(discover): stabilize adaptive card scrolling (#11) (#147)
- `63b7ecf` fix(authors): attribute Firecrawl gateway calls (#11) (#142)
- `fc0cca6` fix(ai): distinguish author Jev attribution (#14) (#138)
- `9e7a85d` fix(ai): attribute gateway calls by trigger (#14) (#136)
- `901bee7` fix(discover): complete catalog sync response safety (#11) (#130)
- `71d727e` fix(discover): harden catalog PostgreSQL sync deploys (#11) (#128)
- `4cccd7c` fix(authors): verify bibliography indexes and preserve legacy discovery state (#127)
- `9a796c9` fix(ci): avoid release settings pipefail false negative (#126)
- `60c68f2` fix(authors): deepen sparse bibliography discovery (#125)
- `9db090a` fix(discover): reconcile catalog PostgreSQL sync (#11) (#119)
- `b18e123` fix(ios): skip table blocks in TTS/translation/language detection and optimize Queue/Archive/Discover list rendering (#77)
- `0dce386` fix(discover): implement free-first persistent supply pipeline (#11) (#94)
- `08ba537` fix(extraction): unify origin metadata extraction (#9) (#82)
- `b3081b9` fix(discovery): remove license gates and legacy ranking (#11) (#79)
- `313ab14` perf(ios): Gate B performance budgets, Feed/Following/Image hot-path fixes & privacy-safe reliability telemetry (#30) (#55)
- `5fb68c4` fix(infra,backend,ci): wire Django R2 S3 credentials, deep schema readiness gate & Expand-and-Contract migration guard (#63)
- `ed83f5c` feat(brand,edge,ios): Publisher Brand Registry V2 (Edge SVG→PNG via resvg-wasm, zero Brandfetch Client ID), Author RSS/Portrait Fixes & SwiftUI O(1) Perf Governance (#22)
- `84b3f41` fix(ios): remove ghost TabView platter shell and add ChatGPT-style soft bottom fade
- `1e0180f` fix(ios): converge 4-round Nielsen H1-H10 audit, TextKit 2 word selection, and landing copy
- `7695040` feat(voices,reader): dynamic 75-language cloud /voices API, half-sheet Appearance with haptics, and fix NYT mid-article/picture extraction
- `d567229` fix(audio): instant voice switch, stop preview on sheet dismiss, continuous paragraph advance, and 44 real official voices
- `3c95cb7` feat(audio): port official ElevenLabs UI Orb shader, filter voices by active language, and fix Voices sheet surface
- `c8337b5` fix(extractor): extract inline images, strip chrome/related footer, and clear stale paywall banner
- `22af84f` fix(share): strip heavy DOM noise in Safari preprocessor and refresh existing articles
- `2c4ab7e` fix(ios): restore auto-scrolling press marquee, refine Liquid Metal chrome-ring PRO badge, and apply frosted glass to paywall cards
- `1026a0f` fix(ios): remove artificial rim outline stroke from horizontalGlassLens shader
- `360a703` fix(ios): composite full tab bar bounds for horizontalGlassLens and refine Light Mode frosted capsule anti-aliasing
- `96ff542` fix(ios): apply iOS 26 soft scrollEdgeEffectStyle and feathered bottom tab bar gradient fade
- `313fa98` fix(ios): redesign matte AppearanceSheet & editorial typography per iOS 26 HIG, remove glass from modal sheets, and fix tab bar seam
- `0d82025` fix(ios): show clean 4-digit publish year in Queue rows and add muted auto-play with mute toggle for inline videos
- `3896941` fix(ios): default Queue sort to newest-saved-first and preserve local queueOrder on cloud sync
- `96e0792` fix(ios): open ReaderPod via UIWindowScene in ShareExtension, add first-class X Article & inline video extractor, and deduplicate hero image
- `9232205` fix(ios): deduplicate after refreshFromCloud and delete duplicate cloud records
- `bca3730` fix(ios): eliminate white dark-mode list highlight, auto-dedupe queue, render real podcast artwork, and self-heal legacy items
- `d78d5fd` fix(ios): use solid adaptive primary pill for prominent CTAs so App Switcher never dims glass to dark-on-dark
- `b88a281` fix(ios,edge): resolve all 8-subagent P0/P1 audit findings, enable PostHog crash tracking & Rule 34 contract guard
- `b03ef1a` fix(ios): Metal horizontal prism tab lens, root dark-ink prominent glass fix, and Apple Podcasts iTunes Lookup
- `ec4cb8a` fix(ios): render active tab icon above Liquid Glass lens to eliminate top/bottom refraction
- `d68f917` fix(ios): size dragging Liquid Glass lens to 90x58pt to eliminate top/bottom icon bevel refraction
- `262cdbe` fix(ios): smooth 120fps persistent Liquid Glass pill glide and defer TabView swap to drag end
- `b7c2f8f` fix(ios): hide native UITabBar shell, tap-glide Liquid Glass lens, Mobbin Share sheets & Queue restore
- `b4723b7` fix(share): resolve all P0-2..P0-7 and H1..H10 issues from independent subagent audit
- `3a4d577` fix(ios): use correct toggleFavorite and bulkArchive signatures in onOpenURL
- `8c5bc0b` fix(share): resolve all Nielsen 10 usability issues + foreground App Group ingestion
- `3e4b7a3` fix(ios): remove tab switch haptic feedback to match native TabView
- `eabb56f` fix(share,ui): instant-save Share Extension with Read Now handoff & zero-grey-track ChatGPT tab bar height
- `ffe61f9` fix(ui,reader): native UISegmentedControl glass tab bar, native swipe-back (Rule 33), real author avatar/byline & stub auto-extract
- `72d285d` fix(ui): restore 100% native iOS 26/27 Liquid Glass icon-only TabView with list.bullet
- `9051c2c` fix(ui): add interactive drag-scrubbing tab bar, fix Paywall paging/marquee & ban low-contrast text on prominent white glass (Rule 32)
- `4d19239` feat(ui): adopt ChatGPT-style borderless icon-only tab bar with list.bullet & fix Dark Mode prominent buttons (Rule 31)
- `2c29822` fix(ui): fix SwiftUI Button outer-frame hit-target bug across all sheets & add CI guard Rule 13
- `85ea63e` fix(reader): auto re-extract queued placeholder articles on open
- `c107ce2` feat(ai,billing): wire Vertex gemini-3.8-flash batched translation, Folio edge API & RevenueCat reinstall/trial fixes
- `2d9c88e` feat(ios): wire live LLM translation, Folio path fix, on-device HTML/RSS extractor & podcast AVPlayer/STT
- `047d545` fix(ios): tighten Import a library sheet layout & add iOS design/layout/simulator skills
- `a4d7adf` fix(ios): remove double glass circle on Profile close button & add bilingual blocks for default article
- `a2cd221` fix(onboarding): wire real fileImporter for Import Library & honest Gmail notice
- `24722e5` fix(ios): real brand assets, dynamic StoreKit pricing, iOS 26 Liquid Glass & 12-rule CI guard
- `f2583c5` feat(ios): fix Apple/Google OAuth, adopt NavigationStack + iOS 26 Liquid Glass + HIG alerts + full-screen simplex Dithering + Emil skills
- `0d99a88` fix(shaders): remove double-premultiplied alpha in Metal Dithering so #00b2ff Bayer 4x4 dots render crisply
- `b85bfed` fix(api): register /v1/reader-audio/audio/voices and /synthesize directly on NinjaAPI with auth=None so public cloud TTS synthesis works cleanly
- `c8b2d85` fix(audio): block Apple novelty singing voices (Cellos/Good News/Organ/Eloquence) in AVSpeechSynthesizer and add /v1/reader-audio/audio/synthesize endpoint for Fish/MiMo/Edge TTS
