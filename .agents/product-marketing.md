# ReaderPod Product Marketing Context

Canonical marketing copy reference, subordinate to current product contracts and actual released behavior, for all ReaderPod copywriting, ASO, App Store screenshots, release notes, paywalls, SEO, and AEO skills. Read this file before drafting or editing any user-facing copy.

## 1. Product & Positioning
- **Name:** ReaderPod
- **Publisher:** Aspectly Labs
- **Platforms:** Native iPhone and iPad (adaptive SwiftUI layouts), plus iOS Share Sheet, Chromium browser extension, and companion web app
- **Website:** `https://getreaderpod.app`
- **App Store ID:** `6844244508`
- **Supported App Locales (7):** `en`, `zh-Hans`, `zh-Hant`, `fr`, `ja`, `es`, `ko`
- **Category:** News / Reading & Knowledge Library
- **Positioning:** A personal reading and knowledge library for iPhone and iPad where curious readers collect articles, RSS feeds, newsletters, and DRM-free PDFs to read offline, translate side-by-side, listen with natural AI voices, and think alongside Folio.
- **Core Promise:** Save anything you want to read in one tap, read it offline in a calm article-first reader, use paragraph-by-paragraph bilingual translation within your allowance or listen with read-along AI narration on an eligible plan, and ask Folio questions grounded in your reading and highlights.
- **Primary Navigation Structure:** Four tabs in order: **Discover** (editorial carousels), **Feeds** (RSS subscriptions and newsletters), **Queue** (saved items for reading and listening), and **Search** (catalog and personal library). Secondary destinations: **Notebook** (highlights and notes) and **Archive**. Inside the reader: clean article-first reading, offline library, native DRM-free PDFs, inline bilingual translation, original and translated AI audio with synced text, annotations, and **Folio** (AI reading assistant).

## 2. Audience (Psychological Segmentation)
- Curious readers, researchers, engineers, founders, students, and bilingual readers who save long-form articles, newsletters, RSS feeds, and PDFs across devices and want one calm place to finish them.
- Readers frustrated by cluttered browser tabs, scattered email newsletters, broken offline readers, robotic text-to-speech, or generic AI chat tools that are disconnected from what they are actually reading.

## 3. Verified Feature & Tier Truth (NEVER misstate Free vs Plus vs Pro!)

The subscription prices below are U.S. App Store base prices; actual storefront prices and any website checkout price or availability are shown at payment. Eligible new accounts get a separate 7-day complimentary trial at sign-in with no payment card and no automatic charge. A paid subscription begins only if explicitly selected through the App Store or website checkout where available.

Translation article counts and Folio query counts below are ceilings, not guaranteed usage: separate daily and monthly shared AI usage allowances can limit translation, Folio and Frontier narration earlier. Entitled Standard AI narration is not charged to that shared allowance. Do not present internal budget amounts as customer pricing. A trial has its own limits and is not a paid tier.

### Free (`$0`)
- Queue, offline reader, highlights & notes (including native DRM-free PDFs and one-tap saving via iOS Share Sheet and browser extension)
- Up to `50` RSS feeds & Following
- `5/day` MCP access (OAuth)
- Up to `15/mo` bilingual translations (per unique article)
- Up to `30/mo` Folio AI assistant queries
- **Not included in Free:** No Standard or Frontier AI voices, no Newsletter forwarding or Gmail sync, and no Discover editorial picks

### Plus (`$9.99/mo`, `$83.99/yr`)
- Everything in Free
- Up to `500` RSS feeds & Following
- Personal newsletter forwarding address (`@mail.getreaderpod.app`); direct Gmail newsletter sync only where available and separately authorized
- Discover editorial picks
- Unlimited MCP access (OAuth)
- Up to `150/mo` bilingual translations (per unique article)
- Up to `200/mo` Folio AI assistant queries
- Unlimited Standard AI voices

### Pro (`$19.99/mo`, `$143.99/yr`)
- Everything in Plus
- Up to `2,000` RSS feeds & Following
- Up to `500/mo` bilingual translations (per unique article)
- Up to `600/mo` Folio AI assistant queries
- Up to `5h/mo` Frontier AI voices, subject to shared AI usage limits (with automatic fallback to unlimited Standard AI voices when the Frontier allowance is reached)

### Availability and data portability
- Free excludes Standard and Frontier AI voices. Do not imply that ReaderPod supplies free system narration, or make claims about independent device narration from the AI entitlement rule.
- Paid newsletter forwarding is distinct from direct Gmail sync. Google sign-in does not grant email access. Describe Gmail as optional and read-only if the feature is available in the account.
- A portable copy of the library, highlights, notes and followed feeds can be requested at `privacy@getreaderpod.app`. On-device Markdown/JSON full-library export is only available when the feature is enabled; never promise self-service export without verified access. Highlight sync, individual sharing and external MCP access are not a full-library export.

## 4. Brand Voice & Copy Rules
- **Tone:** Calm, direct, editorial, human, specific. Respect the reader's intelligence.
- **Product Naming:** Always call the in-reader AI assistant `Folio` (never generic "AI chat" or "chatbot"). Keep tab names exact (`Discover`, `Feeds`, `Queue`, `Search`, `Notebook`, `Archive`).
- **Plain user language over engineering jargon:**
  - **Strictly banned in App Store copy, metadata, screenshot pills, and release notes:** NEVER mention `REST API`, `API Token`, `CLI`, `TextKit 2`, `GRDB`, `Cloudflare R2`, `Defuddle`, `RSSHub`, `StoreKit 2`, `Clerk`, `RevenueCat`, `PostHog`, `SwiftUI`, `AVQueuePlayer`, or internal refactors, paywall tweaks, or privacy manifests (`PrivacyInfo.xcprivacy`).
  - Translate technical work into plain reader outcomes:
    - Clean article extraction and storage -> `clean, distraction-free offline reading`
    - Synchronized audio playback -> `read-along AI audio with highlighted text`
    - MCP OAuth integration -> `connect your library to AI tools with OAuth`
- **Zero AI Slop (`stop-slop` enforced):**
  - No em-dashes (`—`).
  - No filler adverbs (`really`, `just`, `simply`, `truly`, `effortlessly`, `seamlessly`, `deeply`).
  - No AI clichés (`crafted`, `elevate`, `zero clutter`, `unlock your potential`, `reimagine`, `supercharge`, `built to stay out of your way`).
  - No dramatic fragments (`A. B. C.`) or binary contrasts (`It's not X, it's Y`).
  - All App Store copy must score at least `35/50` on the `stop-slop` rubric.
- **One idea per screenshot headline:** 3 to 5 short common words per line, scannable in under 1 second at App Store search thumbnail size.
- **No unverified claims:** Never invent rating counts, download milestones, publisher partnerships, or paywall-bypass promises (ReaderPod respects publisher rights and never bypasses paywalls).
