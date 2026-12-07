# ADR 0005: Multi-Source Content Acquisition, Parsing Routing & Transcript-First Pipeline

- **Status**: Accepted
- **Date**: 2026-12-07
- **Deciders**: ReaderPod Product & Engineering
- **Relates To**: Constitution v1.1.0 (Principles III, IV, V), `specs/001-article-import-and-library/`

## Context

Issue #1 elevates X (Articles, Posts, Long Posts, Threads), WeChat Official Accounts, YouTube, Apple Podcasts, and Spotify Podcasts to P0 import acceptance alongside standard web articles (blogs, Substack, Medium, news). Hand-writing brittle per-site scrapers is unmaintainable, while routing every simple static blog through a paid scraping API wastes credits. Furthermore, audio/video sources require a lawful, cost-disciplined transcript pipeline.

## Decision

1. **Strict Three-Stage Pipeline Separation**:
   - **Fetcher** (source acquisition & routing) -> **Parser** (HTML/Markdown/Transcript cleaning & deterministic `locator_id` block normalization) -> **Renderer** (native SwiftUI/TextKit/WebKit presentation).
2. **Source-Aware Acquisition Routing**:
   - **Standard public web articles**: Try low-cost open-source **Defuddle** (with **Mozilla Readability** benchmarked as fallback) on sanitized HTML first; escalate to **Firecrawl Scrape** only when primary extraction fails quality checks (e.g., JS-rendered pages, incomplete body).
   - **Complex / P0 multi-source targets (`X`, `WeChat mp.weixin.qq.com`, `YouTube`, `Podcasts`)**: Route through **Firecrawl (Scrape + Alexandria)** as the primary acquisition provider candidate (already verified on CS 61A YouTube 982 English caption segments and 30,441-char WeChat article), supplemented by official public RSS/platform metadata where lawfully available.
   - All providers sit behind a narrow `ContentAcquisitionProvider` interface with SSRF guards, timeouts, retries, cost telemetry, and per-user quotas.
3. **Transcript First, STT Fallback**:
   - For YouTube and Podcasts, resolve transcripts in strict order: (1) authorized cache, (2) lawful existing subtitles / creator RSS transcript / authorized provider (Firecrawl / Alexandria / Particle), (3) STT fallback (**Google Chirp 3** vs. **Cloudflare Whisper Large V3 Turbo** evaluated in Phase 0 audio spike) ONLY on lawfully accessible audio when missing or below quality bar.
   - Always track `audio_language`, `transcript_language`, and `source_kind` (`manual_caption|auto_caption|rss_transcript|authorized_provider|stt`) separately; never mislabel translated captions as original transcripts; never allow LLM formatting to rewrite meaning.
4. **Access-State Classification & Regression Gate**:
   - Explicitly classify every item as `public_full`, `authorized_full`, `paywall_preview`, `partial_extraction`, `fetch_failed`, or `unsupported_format`.
   - Maintain a fixed-version human-annotated regression suite (real English long-form articles, Medium/Substack/NYT/WSJ/The Atlantic public & paywalled, X, WeChat, CS 61A YouTube, Podcasts); `HTTP 200` never implies complete extraction.

## Consequences

- **Positive**: Minimizes per-article scraping cost on normal blogs while achieving high extraction quality on JS-heavy, WeChat, X, and YouTube sources without maintaining dozens of brittle custom scrapers.
- **Trade-offs**: Firecrawl/Alexandria commercial terms, X Article rich-text fidelity, and Podcast cross-platform ID mapping must be verified in `001` regression fixtures before locking production SLAs.
