# Feature Specification: Native Long-Form Reader, Original/Translated TTS & Audio Locator

**Feature Branch**: `004-native-reader-audio-and-locator`

**Created**: 2026-12-07

**Last Updated**: 2026-12-07

**Status**: Reviewed (Aligned with Constitution v1.1.0, ADRs 0001–0005 & Issue #1 P0 Scope)

**Input**: Issue #1 Sections P0.5 (native long-form reading experience, highlights/notes/Notebook secondary entrypoint, in-article search, TOC, image zoom, More Like This) and P0.6 (Independent Original TTS & Translated TTS behind pluggable `TTSProvider`, bidirectional `locator_id` text-audio sync, background playback, AirPods/lock-screen `MPNowPlayingInfoCenter`, authorized R2 audio cache, per-article quota & cost telemetry).

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Native SwiftUI Long-Form Reader & Typography (Priority: P1)

As a reader on iPhone or iPad, I want a calm, distraction-free native SwiftUI long-form reading surface with customizable typography (system fonts `SF Pro`, `PingFang`, `New York` plus on-demand downloadable reading fonts), adjustable font size and line spacing, Light/Dark/Sepia/Pure-Black themes, Dynamic Type, VoiceOver, Reduce Motion, reading progress tracking, in-article search, Table of Contents (TOC), image zoom, and a "More Like This" footer so that long-form English and translated articles feel native, effortless, and accessible.

**Why this priority**: The native long-form reader is the core daily canvas where users spend most of their time; every annotation, translation, audio, and AI Co-Reader interaction lives inside this surface.

**Independent Test**: Open 10+ real English long-form articles (and their `zh-Hans` translations / bilingual views from `003`) on real iPhone and iPad simulators/devices; verify continuous vertical scrolling, font/size/line-spacing adjustments, Light/Dark/Sepia/Pure-Black themes, Dynamic Type (up to AX5), VoiceOver rotor navigation, Reduce Motion, TOC heading jump, in-article keyword search with match jumping, pinch-to-zoom image viewer, "More Like This" recommendations, and exact `locator_id` scroll restoration across theme/font/orientation changes and Airplane Mode.

**Acceptance Scenarios**:

1. **Given** a saved article or transcript opened in the Reader on iPhone or iPad, **When** the user adjusts font family (using Apple system APIs for `SF Pro`/`PingFang`/`New York` or on-demand downloaded optional fonts), font size, line spacing, or theme (`Light`, `Dark`, `Sepia`, `Pure-Black`), **Then** the layout updates smoothly without resetting scroll position, restoring the exact top visible `locator_id`.
2. **Given** an article with headings, inline images, code blocks, quotes, tables, or formulas, **When** the user opens the Table of Contents (TOC), searches for a phrase inside the article, or taps an inline image, **Then** TOC jumps directly to the heading's `locator_id`, in-article search highlights and navigates matches across blocks, and image zoom opens a native pinch/pan viewer with caption and dismiss gesture.
3. **Given** accessibility settings enabled (`Dynamic Type` up to accessibility sizes, `VoiceOver`, `Reduce Motion`), **When** the user navigates and reads an article, **Then** all text scales cleanly without clipping, controls carry accurate VoiceOver labels/hints, and decorative transitions respect Reduce Motion.
4. **Given** a reader who finishes scrolling to the end of an article, **When** they reach the bottom footer, **Then** ReaderPod displays a restrained "More Like This" section backed by real catalog/library candidates (or hides cleanly offline / when no real candidates exist, never fabricating recommendations).

---

### User Story 2 - Text Selection, Highlights, Notes, Bookmarks & Notebook Secondary Entrypoint (Priority: P1)

As an active reader, I want to select passages in Original, Full Translation, or Bilingual mode to create color-coded highlights, attach notes, and bookmark positions — and browse all my highlights and notes in a dedicated Notebook secondary entrypoint (without adding a 5th primary tab) — so that my insights stay anchored to exact passages across layouts, languages, and offline sessions.

**Why this priority**: Highlights, notes, and bookmarks are essential to active reading and must bind to canonical `locator_id` values so they never break when switching typography or language views.

**Independent Test**: Select text in an English article, create highlights and notes in both Original and Bilingual views, toggle typography and language modes to verify anchors persist cleanly, turn on Airplane Mode to create/edit/delete annotations locally, reconnect to verify idempotent sync, and open the Notebook secondary entrypoint to filter and jump directly back to the annotated `locator_id` in the article.

**Acceptance Scenarios**:

1. **Given** a user reading an article on iPhone or iPad, **When** they select a text span within one or more `ContentBlock` items and choose Highlight, Note, or Bookmark, **Then** the annotation is anchored to canonical `locator_id` (plus UTF-16 character offsets within the block and language/view context), persists immediately to local `GRDB.swift` storage, and syncs idempotently when online.
2. **Given** an article with existing highlights and notes, **When** the user switches font size, theme, device orientation, or reading mode (`Original` <-> `Full Translation` <-> `Bilingual`), **Then** all highlights and note indicators remain attached to their corresponding `locator_id` blocks without drifting or disappearing.
3. **Given** the user wants to review past highlights and notes, **When** they open the **Notebook** from the secondary entrypoint (profile/library drawer on iPhone or sidebar secondary section on iPad — never a 5th primary tab), **Then** they can search, filter by tag/article/color, edit or delete notes, and tap any entry to open the source article scrolled directly to its `locator_id`.
4. **Given** the device is offline (Airplane Mode), **When** the user creates, edits, or deletes highlights, notes, or bookmarks on a cached article, **Then** all changes succeed locally with zero blocking errors and queue for automatic sync upon reconnection.

---

### User Story 3 - Independent Original TTS & Translated TTS with Pluggable Provider (Priority: P1)

As a listener on the go, I want to tap Listen inside any article and independently choose **Original TTS** or **Translated TTS** (for example, listening to an English article directly in Mandarin Chinese `zh-Hans`, or any supported target language), pick a voice and playback speed, manage a playback queue, and resume from my exact last position — powered by on-demand segmented synthesis behind a pluggable `TTSProvider` interface with authorized Cloudflare R2 caching.

**Why this priority**: Readers can listen to the original article or its translation independently of the language they choose to display.

**Independent Test**: Open a real English long-form article; start Original (`en`) TTS and verify first-segment streaming playback and voice/speed controls; switch to Translated (`zh-Hans`) TTS and verify it synthesizes from the article's canonical translated segments without altering the visual reading mode unless requested; replay the same `(article_version, language, voice_id)` and verify an R2 cache hit without re-billing the TTS provider; verify cancellation, failed-segment retry, and playback queue progression.

**Acceptance Scenarios**:

1. **Given** an article with extracted `ContentBlock` items (and optional `003` translation segments), **When** the user starts audio playback in Original or Translated mode, **Then** ReaderPod detects the source/target language, enforces per-user TTS quota before calling the configured `TTSProvider`, synthesizes audio on demand in ordered segments, begins playback as soon as the first segment is ready, and caches authorized audio segments in Cloudflare R2.
2. **Given** a user listening to an article, **When** they change voice, adjust playback speed (`0.75x` to `2.5x`), switch between Original TTS and Translated TTS, or add multiple articles to the playback queue, **Then** playback updates smoothly, preserves the current `locator_id` position across language switches, and advances cleanly through the queue.
3. **Given** a previously synthesized `(article_version, audio_language, voice_id, provider_version)` exists in authorized cache (Zone C per-user prefix for private/paywalled articles; Zone A/authorized shared cache ONLY when license/public-domain authorization is verified), **When** the user plays it again, **Then** ReaderPod serves signed R2 audio URLs directly with zero redundant TTS provider billing.
4. **Given** a user cancels synthesis mid-article or a single segment fails synthesis, **When** the failure or cancellation occurs, **Then** in-flight provider work is aborted promptly, completed segments remain playable, and the user can retry only the failed segment without restarting the entire article.

---

### User Story 4 - Bidirectional `locator_id` Text-Audio Sync, Background Playback & System Media Controls (Priority: P1)

As a user who alternates between reading and listening (commuting, walking with AirPods, or reading along), I want synchronized text-audio highlighting bound to `locator_id`, seamless background playback when locking the screen or switching apps, and native `MPNowPlayingInfoCenter` + AirPods/lock-screen remote controls so that reading and listening always stay in lockstep.

**Why this priority**: Bidirectional sync and native audio controls let readers switch between reading and listening without losing their place.

**Independent Test**: Play a real English long-form article (Original and Translated TTS) on a real iPhone/iPad simulator or device; verify active paragraph/sentence highlighting follows audio timestamps (`locator_id`) and auto-scrolls smoothly (pausing auto-scroll when the user manually scrolls, with a "Jump to Audio" pill); tap any paragraph to seek audio to that `locator_id`; lock the screen and background the app to verify continuous playback, lock-screen metadata/artwork (`MPNowPlayingInfoCenter`), and play/pause/skip-15s/next-track remote commands; simulate a phone call or Bluetooth route change and verify clean pause/resume.

**Acceptance Scenarios**:

1. **Given** TTS audio is playing while the article is visible, **When** playback progresses through segments, **Then** the active `locator_id` block (and word/sentence cue when provided by the `TTSProvider`) highlights in real time, and tapping any paragraph seeks audio playback to the start of that `locator_id`.
2. **Given** the user switches from reading to listening or stops listening and resumes reading later, **When** the transition occurs, **Then** both reading progress and listening progress share the canonical `locator_id` (plus millisecond offset for audio), restoring the exact passage.
3. **Given** audio is playing and the user locks the device, switches apps, or uses AirPods / Control Center / Lock Screen controls, **When** remote commands (play, pause, skip forward/backward 15s, seek scrub, next/previous queued item) fire, **Then** `AVAudioSession` (`.playback`, `.spokenAudio`) and `MPNowPlayingInfoCenter` respond reliably with accurate article title, author, artwork, elapsed time, and duration.
4. **Given** an audio interruption (incoming call, Siri, alarm) or route change (AirPods disconnected), **When** iOS delivers the audio session notification, **Then** ReaderPod pauses playback cleanly, persists the exact `locator_id` and millisecond position, and resumes appropriately when the interruption ends (if permitted by system options).

---

### Edge Cases

- **Network Drop During Audio Playback**: If connectivity drops mid-article, already-buffered and locally cached audio segments continue playing; unbuffered segments show a clear non-blocking "Audio paused — offline" state while visual reading, scrolling, highlights, and notes on the cached article remain 100% functional.
- **TTS Synthesis Mid-Article Failure or Provider Outage**: If the `TTSProvider` times out or returns 429/5xx on segment `k`, playback of segments `0..k-1` is unaffected, bounded exponential backoff retries run, and the UI offers targeted segment retry or fallback to visual reading without crashing.
- **Quota Exhausted / Free vs. Pro Limits**: Before invoking paid TTS synthesis, the backend checks the user's entitlement (synced via RevenueCat) and remaining TTS character/minute quota. If exhausted, the API returns HTTP `429` (`quota_exceeded`) with clear reset timing and never partially bills an unauthorized request; already-cached local/R2 audio remains playable.
- **Translated TTS Requested Before Full Translation Exists**: If the user requests Translated TTS in language `L` before `003` has translated the article, the backend coordinates on-demand segmented translation (via `003`'s `translation` service) for the upcoming blocks so first-segment audio can start progressively rather than blocking on the entire article.
- **Locator Drift Between Text & Audio**: Because audio timestamps map strictly to canonical `locator_id` blocks (and re-extraction increments `content_version`), stale audio tracks from an older `content_version` are invalidated or flagged rather than misaligning highlights against changed text.
- **Paywalled / Private Article Audio Isolation**: Audio synthesized for a Zone C private/paywalled article MUST be stored exclusively under `r2://private/<user_id>/audio/<article_id>/v<n>/...` with short-lived user-bound signed URLs and NEVER shared across tenants or leaked to Zone A.
- **Audio/Video Sources With Native Audio (`YouTube` / `Podcast`)**: For `TranscriptDocument` items (`trn_v1_*` locators), text-audio sync aligns against the transcript's `start_ms`/`end_ms` cues; Translated TTS may still synthesize a translated voice track mapped to the same `trn_v1_*` locators.
- **Optional Reading Fonts Offline**: System fonts (`SF Pro`, `PingFang`, `New York`) are always available immediately via Apple system APIs; optional large fonts (e.g., Literata, Geist, Inter, Source Han Serif/Sans, LXGW WenKai) download on demand, verify license/integrity, and fall back gracefully to system fonts if offline before download.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-001 (Native Long-Form Reader Surface)**: System MUST provide a native SwiftUI long-form reader on iPhone and iPad defaulting to continuous vertical scrolling (no EPUB pagination or page-curl in P0), rendering all `ContentBlock` types (`heading`, `paragraph`, `blockquote`, `list_item`, `code`, `table`, `formula`, `image`, `divider`) and `TranscriptDocument` segments cleanly.
- **FR-002 (Typography, Themes & On-Demand Fonts)**: System MUST support font family selection (Apple system APIs for `SF Pro`, `PingFang`, `New York`; on-demand download for optional reading fonts rather than wholesale app-bundle bloat), font size, line spacing, margin width, and 4 reading themes (`Light`, `Dark`, `Sepia`, `Pure-Black`), preserving exact `locator_id` scroll position across any setting change.
- **FR-003 (Accessibility by Default)**: Reader and audio controls MUST support `Dynamic Type` (including accessibility sizes), `VoiceOver` (semantic headings, rotor navigation, audio control labels), `Reduce Motion`, and high-contrast legibility across all 4 themes.
- **FR-004 (Reader Navigation Tools)**: Reader MUST provide an auto-generated Table of Contents (TOC) from heading blocks, in-article full-text search with match highlighting and prev/next navigation, native pinch-to-zoom image viewer with captions, reading progress indicator, and a restrained "More Like This" footer backed strictly by real candidates.
- **FR-005 (Locator-Bound Highlights, Notes, Bookmarks & Notebook)**: System MUST support creating, editing, and deleting text highlights, notes, and bookmarks anchored to canonical `locator_id` + block-relative UTF-16 offsets (plus language/view metadata), persisted offline-first in `GRDB.swift`, synced idempotently, and browsable via a **Notebook** secondary entrypoint (never adding a 5th primary tab).
- **FR-006 (Independent Original & Translated TTS)**: System MUST support independent Original TTS and Translated TTS playback per article (language-agnostic architecture; `en` and `zh-Hans` launch priority) with language detection, voice selection, playback speed (`0.75x`–`2.5x`), persistent playback queue, and resume from last position.
- **FR-007 (Pluggable `TTSProvider` Abstraction)**: Backend MUST wrap all TTS synthesis behind a narrow `TTSProvider` interface (`synthesize_segment`, `list_voices`, capability flags for word/sentence timestamps, timeouts, bounded retries, cancellation, and structured character/second cost reporting). No single TTS vendor may be hardcoded across domain logic; Google GenAI App Builder credits MUST NOT be assumed to cover TTS.
- **FR-008 (On-Demand Segmented Synthesis & Authorized R2 Caching)**: Backend MUST synthesize audio on demand in ordered block-aligned segments (`AudioSegment`), stream/deliver playable segments progressively to minimize time-to-first-audio, cache outputs in Cloudflare R2 with strict Zone A vs. Zone C isolation (`r2://private/<user_id>/audio/...` for private/paywalled items), and support per-segment retry and user-initiated job cancellation.
- **FR-009 (Bidirectional `locator_id` Text-Audio Sync)**: Client and backend MUST map every audio segment and timestamp cue (`start_ms`, `end_ms`) to canonical `locator_id` values (`blk_v1_*` or `trn_v1_*`), enabling real-time active passage highlighting during playback, tap-paragraph-to-seek, and seamless handoff between reading and listening positions.
- **FR-010 (Background Playback & Apple System Media Integration)**: Apple client MUST configure `AVAudioSession` (`.playback` / `.spokenAudio`), maintain background audio playback when locked or backgrounded, publish live metadata/artwork/elapsed-time to `MPNowPlayingInfoCenter`, handle `MPRemoteCommandCenter` (AirPods, Lock Screen, Control Center), and gracefully handle audio interruptions and route changes.
- **FR-011 (Quota Enforcement & Cost Telemetry)**: Backend MUST enforce per-user TTS quotas (informed by RevenueCat entitlements) prior to invoking paid `TTSProvider` calls, record per-segment and per-article character counts, audio duration, latency, cache-hit status, and estimated USD cost in a `TTSUsageLedger`, and expose quota status to the client.
- **FR-012 (iPhone & iPad Native Ergonomics)**: iPhone MUST provide compact reader chrome with bottom mini-player and sheet controls; iPad MUST provide responsive reading column widths, keyboard shortcuts (play/pause, seek, next/prev match, highlight, TOC), and harmonious coexistence with the iPad AI Co-Reader side panel (`005`).

### Key Entities

- **ReadingPreferences**: Per-user synced/local typography and theme configuration (`font_family`, `font_size_pt`, `line_spacing`, `theme`: `light|dark|sepia|pure_black`, `preferred_audio_speed`, `default_voice_by_lang`).
- **Annotation** (Highlight / Note / Bookmark): Per-user Zone B record (`id`, `user_id`, `library_item_id`, `article_id`, `content_version`, `kind`: `highlight|note|bookmark`, `start_locator_id`, `end_locator_id`, `start_offset`, `end_offset`, `quoted_text`, `note_body`, `color`, `view_language`, `created_at`, `updated_at`, `deleted_at`).
- **AudioTrack**: Synthesized TTS track for an article (`id`, `article_id`, `content_version`, `audio_mode`: `original|translated`, `language`, `voice_id`, `provider_name`, `provider_version`, `visibility_zone`, `owner_user_id`, `status`: `queued|synthesizing|partial|ready|failed|cancelled`, `total_duration_ms`, `total_segments`, `ready_segments`).
- **AudioSegment**: Ordered playable audio chunk within an `AudioTrack` (`id`, `track_id`, `segment_index`, `locator_ids`, `r2_audio_key`, `format`: `aac|mp3|opus`, `duration_ms`, `char_count`, `status`: `queued|synthesizing|ready|failed|cancelled`, `timestamp_cues_json`).
- **AudioPlaybackQueueItem**: Per-user ordered listening queue entry (`id`, `user_id`, `library_item_id`, `audio_mode`, `language`, `voice_id`, `queue_order`, `last_locator_id`, `last_offset_ms`).
- **TTSUsageLedger**: Per-synthesis telemetry & billing audit record (`id`, `user_id`, `track_id`, `segment_id`, `provider_name`, `language`, `char_count`, `duration_ms`, `cache_hit`, `latency_ms`, `estimated_cost_usd`, `created_at`).

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001 (Native Reader & Accessibility Parity)**: On real iPhone and iPad simulators/devices across 10+ real English long-form articles, continuous vertical scrolling maintains smooth frame pacing, all 4 themes (`Light`/`Dark`/`Sepia`/`Pure-Black`), Dynamic Type (through AX5), VoiceOver rotor navigation, Reduce Motion, TOC, in-article search, and image zoom pass acceptance with 0 layout clipping or crash defects.
- **SC-002 (Locator-Stable Annotations & Offline Safety)**: 100% of highlights, notes, and bookmarks remain anchored to their exact `locator_id` across typography changes, theme switches, `Original`/`Translated`/`Bilingual` toggles, and Airplane Mode offline create/edit/sync cycles.
- **SC-003 (Bidirectional Text-Audio Sync Accuracy)**: During Original (`en`) and Translated (`zh-Hans`) TTS playback on real long-form articles, 100% of audio segments resolve to valid canonical `locator_id` blocks, active block highlighting stays synchronized with audio playback, and tapping any paragraph seeks audio to that block's start cue within 1 segment boundary.
- **SC-004 (Background & System Media Reliability)**: Background playback, screen lock, AirPods/Control Center remote commands (`MPNowPlayingInfoCenter`), and simulated audio interruptions (call/route change) pass real iOS/iPadOS verification with exact `locator_id` + millisecond position persistence.
- **SC-005 (Cache Isolation & Cost Discipline)**: Repeated playback of the same `(article_version, language, voice_id)` achieves 100% R2 cache hit with 0 redundant `TTSProvider` calls; security tests confirm 0 cross-user reads of Zone C private audio tracks; baseline first-audio-segment latency, per-article TTS cost, and client memory footprint are measured and recorded on real English long-form articles before locking production SLAs.

## Assumptions

- `001-article-import-and-library` provides `CanonicalArticle`, `ContentBlock` (`blk_v1_*`), `TranscriptDocument` (`trn_v1_*`), `LibraryItem`, and `GRDB.swift` local storage.
- `003-cross-language-reading` provides segmented full-text translation (`TranslationSegment` mapped by `locator_id`) consumed by Translated TTS when the user listens in a translated language.
- Specific TTS vendor selection (e.g., Google Chirp 3, OpenAI TTS, ElevenLabs, Azure Speech, or Cloudflare Workers AI TTS) remains an unverified candidate behind `TTSProvider` until benchmarked on naturalness (`en` + `zh-Hans`), word/sentence timestamp support, first-segment latency, and post-credit unit cost in a dedicated ADR/spike.
- EPUB dynamic pagination, page-curl animations, and AI dual-host podcast generation are explicitly deferred to `007-extended-sources-and-epub`.

## Article identity across iOS surfaces (#577, #578, #579)

- Discover source metadata identifies the publication; a named publication is not paired with author initials. Explicit author bylines and profile portraits remain author identity.
- The mini-player shows the playing article's Discover cover when available, otherwise its reader artwork, with the existing site mark as the final fallback. Moving between articles does not change the mini-player's identity.
- The expanded article player offers “Open Article” on iPhone and iPad. It opens the playing article in ReaderPod without changing playback or requiring a saved item. The existing paragraph jump remains a separate action.
- The author page uses a left-aligned name, site and bio, a trailing portrait and a text-first works list with per-article source, year and reading time. Saving and following remain independent actions.

## Audio admission presentation (#1100)

This is a client-only follow-up to the existing audio contract, using the strict reader-admission parsing foundation from #1099. The backend entitlement, quota, voice synthesis/provider, caching, account isolation and playback contracts remain unchanged.

- Starting narration, selecting a voice, and previewing a voice must distinguish confirmed Free/Plus from unknown account status, unavailable verification, and missing sign-in. Only a verified lower tier may offer the corresponding subscription action; missing verification must not send the user to checkout. Direct audio stream playback remains unaffected.
- Audio 401 requires the existing sign-in action; 403 (including unknown SKU) and opaque, malformed or contradictory 402 are request refusals, not proof of subscription deficiency or expired login. Retryable session lookup failure remains distinct. A definitive refusal must not cause an immediate repeated request or a different provider.
- Preserve actual Frontier, monthly and daily quota reasons and rate pacing. A trial Frontier limit is a trial allowance, while Pro Frontier is monthly. A stopped attempt must not claim playback continued or that a trial renews monthly. Offer a higher plan only for an explicit compatible recommendation and an existing Standard voice choice only when the account has verified access. Preserve existing legitimate Standard fallback.
- Every state must use concise, understandable copy in all seven supported locales. Membership refresh must preserve account and item identity and must not resume speech automatically. Actual iPhone and iPad failure/normal routes, an accessible sign-in action and correct subscription choices are required verification.

The observable wire interpretation and verification details are in [audio-admission-presentation.md](contracts/audio-admission-presentation.md) and [audio-admission-verification.md](audio-admission-verification.md). Acceptance is pending, not assumed from source.
