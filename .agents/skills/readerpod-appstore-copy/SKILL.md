---
name: readerpod-appstore-copy
description: ReaderPod-specific orchestrator for App Store release notes (What's New), metadata, and screenshot copy. Enforces ReaderPod's product truth, Free/Plus/Pro tiering, banned engineering terms, stop-slop scoring, adversarial review, and asc localizations diff gate.
---

# ReaderPod App Store Copy Orchestrator

Before writing or editing ANY ReaderPod App Store `whatsNew`, metadata, or screenshot copy:
1. Read `.agents/product-marketing.md` (single source of truth for features, Free vs Plus vs Pro tiering, locales, and banned terms).
2. Read and apply the installed skills for your task:
   - **Screenshots:** `aso` + `app-store-screenshots` + `ogilvy` + `copy-editing` + `stop-slop`
   - **Release Notes:** `app-store-changelog` + `copy-editing` + `stop-slop`
   - **Metadata:** `aso` + `copywriting` + `ogilvy` + `copy-editing` + `stop-slop`

## 1. Release Notes ("What's New") 3-Tier Filter

Never dump `git log` commit-by-commit. Classify every change since the last released App Store version:
- **Tier 1 (MUST include: User Hero Value):** Reading and typography improvements, offline library and DRM-free PDF reading, bilingual translation quality or speed, Standard and Frontier AI voices and read-along audio sync, Folio AI reading assistant upgrades, RSS feeds, Newsletter forwarding and Gmail sync, Discover editorial picks, highlights and Notebook, iOS Share Sheet saving, MCP (OAuth) connection improvements, and adaptive iPhone/iPad layout upgrades.
- **Tier 2 (Optional: Max 1 concise bullet):** Visible UX upgrades or user-noticeable bug fixes (for example, faster sync, cleaner navigation, restored reading position, or smoother playback continuity).
- **Tier 3 (STRICTLY BANNED: Never mention):**
  - Engineering internals and legacy developer terms: `REST API`, `API Token`, `CLI`, `TextKit 2`, `GRDB`, `Cloudflare R2`, `Defuddle`, `RSSHub`, `StoreKit 2`, `Clerk`, `RevenueCat`, `PostHog`, `SwiftUI`, `AVQueuePlayer`.
  - Internal work: code refactors, paywall or pricing-screen tweaks, promo/special-offer plumbing, `PrivacyInfo.xcprivacy` or privacy manifests, telemetry or analytics instrumentation, push opt-in or review prompts, CI/build scripts, and routine icon swaps.

### Hard Rules
- Put the #1 user benefit in the first 170 characters.
- Zero banned engineering or internal terms from the Tier 3 list above.
- Zero AI slop (`stop-slop` score must be `>= 35/50`; zero em-dashes, zero filler adverbs, zero AI clichés).
- Accurately label paid tier features:
  - **Plus (`$9.99/mo`, `$83.99/yr`, 7-day trial):** up to 500 RSS feeds & Following, Newsletter forwarding & Gmail sync, Discover editorial picks, unlimited MCP access (OAuth), 150/mo bilingual translations, 200/mo Folio queries, unlimited Standard AI voices.
  - **Pro (`$19.99/mo`, `$143.99/yr`, 7-day trial):** up to 2,000 RSS feeds & Following, 500/mo bilingual translations, 600/mo Folio queries, 5h/mo Frontier AI voices with automatic fallback to unlimited Standard AI voices.
  - **Free (`$0`):** Queue, offline reader, highlights & notes, up to 50 RSS feeds & Following, 5/day MCP access (OAuth), 15/mo bilingual translations, 30/mo Folio queries (no AI voices, no Newsletter forwarding/Gmail sync, no Discover editorial picks).
- Keep all 7 supported ReaderPod locales (`en`, `zh-Hans`, `zh-Hant`, `fr`, `ja`, `es`, `ko`) natural and regionally authentic (use distinct mainland `zh-Hans` vs Taiwan/HK `zh-Hant` terminology).

## 2. Screenshot Copy & Ordering Rules
- **Slots 1 to 5 (Core Differentiators First):**
  1. Calm Queue & offline article reader (hero reading outcome)
  2. Bilingual inline translation (original and translation paragraph-by-paragraph)
  3. Natural AI voices & read-along audio (synchronized text highlighting; accurately note Plus/Pro where applicable)
  4. Folio AI reading assistant (ask grounded questions about any article or highlight)
  5. RSS Feeds, Newsletter forwarding & Gmail sync + Discover editorial picks (one calm inbox for everything you read)
- **Slots 6 to 8 (Breadth & Library Depth Last):**
  6. Highlights, Notebook & fast Search across your library
  7. Native DRM-free PDFs & one-tap Share Sheet saving
  8. Native iPhone & iPad library (7 languages, offline reading, OAuth MCP connection)
- **One idea per headline:** 3 to 5 short common words per line, parsed in under 1 second at App Store search thumbnail size.
- **100% real screenshots only:** zero fabricated screens, zero pasted stickers, zero raw Settings dumps.

## 3. Mandatory Gates
1. **Blind Adversarial Review:** Before presenting copy or gallery assets to the owner, pass all copy and rendered images through an independent blind reviewer running `.agents/skills/adversarial-review/SKILL.md` and confirm a `stop-slop` score of `>= 35/50`.
2. **App Store Connect Diff Gate:** Before submitting any build (and only after explicit personal owner authorization per `AGENTS.md`), verify `asc localizations list` across all 7 locales confirms `whatsNew` is fresh (not carried over from the prior version) and passes every rule above.
