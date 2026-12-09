# ADR-0050: Mature EPUB/ZIP Extraction, PDFKit + On-Device Vision OCR, and Local HTML Alignment

- **Status**: Accepted
- **Date**: 2026-12-09
- **Related Issue**: `#50`
- **Related ADRs / Issues**: `#28`, `#30`, `#31` (Native First / OSS Second), `#33` / `#34` (`ADR-0033` Markdown-First Content Architecture), `#38` (`ADR-0038` Feed & Newsletter Standardization)
- **Owners**: iOS Engineering (`ReaderPodCore`, `ReaderPodApp`)

---

## Context

ReaderPod is a **Matter-first** global content discovery, cross-language reading, AI TTS, and Folio reading app where local documents (`.epub`, `.pdf`, `.html`, `.md`, `.txt`) are a **P1 supplement** (never an EPUB-first product pivot).

Prior to `#50`, local file import in `ios/Apps/ReaderPodApp/Services/FileImportParsers.swift` accumulated three categories of high-risk custom parsing debt:

1. **Hand-Rolled ZIP Archive Parser (`MinimalZIPArchive`, ~325 LOC, `FileImportParsers.swift:1925–2248`)**:
   - Manually scans ZIP End of Central Directory / Central Directory / Local File Header offsets and invokes raw `UnsafeMutablePointer<compression_stream>` + `memset` via `Compression`.
   - Lacks ZIP64 support, Data Descriptor support (common in streamed EPUB generators), CRC32 checksum verification, and POSIX symlink detection.
   - Silently normalizes `..` path segments instead of **failing closed on Zip-Slip path traversal**, and lacks archive-wide uncompressed size ceilings, compression-ratio zip-bomb guards, and streaming actual-inflated-byte enforcement against spoofed headers.
   - Violates `#31` **Native First / OSS Second** ("never hand-roll a ZIP parser solely to claim zero dependencies").
2. **Text-Only PDF Extraction (`LocalDocumentParser.parsePDF`, `FileImportParsers.swift:1572–1680`)**:
   - Uses Apple `PDFKit.PDFDocument` for selectable text, which is sound, but emits only a static placeholder notice for scanned/image-only PDF pages and has no optional original-layout `PDFView` reading mode or separated PDF-page annotation namespace.
3. **Regex HTML Stripping (`LocalDocumentParser.parseHTML` & `EPUBPackageParser.extractBlocks`)**:
   - Uses multi-pass regex substitution (`@@EPUB_H1@@`, `blockBoundaryRegex`, `stripHTMLTags`), flattening local `.html` files to plain paragraphs and duplicating HTML parsing outside `#34`/`#38`'s canonical Markdown-first (`markdown_v1` → `swift-markdown`) pipeline.

---

## Non-Negotiable Scope Boundaries (Non-Goals)

- **Zero full ebook reader engines**: Do NOT embed a Readium WebView navigator, OPDS browser, or EPUB-first library model.
- **Zero skeuomorphic page curl**: Original-layout PDF viewing uses continuous vertical scroll (`PDFView` with `usePageViewController(false)`).
- **Zero cloud OCR**: Scanned PDF OCR runs **100% on-device** using Apple `Vision` (`VNRecognizeTextRequest`); zero third-party OCR SDKs or paid API calls.
- **Zero parallel Markdown parsers**: All imported document prose projects through `#34`'s single canonical `markdown_v1` (`MarkdownBlockProjector` / `swift-markdown`) and `LocatorBuilder` / `EPUBLocatorBridge` pipeline.
- **Zero custom regex HTML-to-Markdown converters**: Local HTML/XHTML conversion uses structured XML/HTML DOM traversal only.
- **Zero App Intents / Shortcuts or extra word-selection translation scope**.

---

## Decision Matrix (Native First / OSS Second)

### 1. EPUB / ZIP Container Extraction

#### Step 1 — Apple iOS 18+ Public API Check
- Apple's `Compression` framework exposes raw compression codecs (`COMPRESSION_ZLIB`, `LZ4`, `LZFSE`, `LZMA`), **not** ZIP container parsing (Central Directory, ZIP64, Data Descriptors, CRC32, POSIX symlink flags, CP437/UTF-8 filenames).
- `AppleArchive` handles Apple's proprietary `.aar` container, not PKWARE `.zip` / IDPF `.epub` containers.
- Therefore, an Apple-native zero-dependency ZIP reader does not exist on iOS 18+.

#### Step 2 — Permissive OSS Candidate Comparison (Verified 2026-12-09 via GitHub API)

| Criterion | `weichsel/ZIPFoundation` (`0.9.21`) — **SELECTED** | `readium/swift-toolkit` (`3.11.1`) — **REJECTED** | Hand-rolled `MinimalZIPArchive` — **REJECTED** |
|---|---|---|---|
| **License (SPDX)** | **`MIT`** (permissive; passes `supply-chain-and-release-guard.sh`) | `BSD-3-Clause` (permissive) | Internal |
| **External Transitive Deps (iOS)** | **0** (links Darwin system `zlib` / Foundation only) | **4 repos**: `marmelroy/Zip` (stale since Aug 2024, 120 open issues), `readium/Fuzi` (C `libxml2`), `readium/ZIPFoundation` fork, `scinfu/SwiftSoup` | 0 |
| **Source Size & File Count** | **30 files / 217 KB** (`6.6 MB` repo) | **589 files / 3.19 MB** (`107 MB` repo; `Shared`+`Streamer` alone: 288 files / 1.0 MB + 4 transitive packages + resources) | ~325 LOC |
| **iOS Deployment & Swift 6** | iOS 12+/15+, ships `Package@swift-5.9.swift` (Swift 5.9–6.3) & `Package@swift-6.4.swift` (`.swiftLanguageMode(.v5)`). Compiles cleanly under `SWIFT_STRICT_CONCURRENCY: complete` + `SWIFT_TREAT_WARNINGS_AS_ERRORS: YES` when confined synchronously. | `swift-tools-version:6.2`, links `UIKit` + `CoreServices` in `ReadiumShared`, enables upcoming language flags; heavy CI build-time tax. | Raw `UnsafeMutablePointer<compression_stream>` |
| **Apple Privacy Manifest (`ITMS-91053`)** | Ships official `Resources/PrivacyInfo.xcprivacy` (`NSPrivacyTracking: false`, `FileTimestamp` reason `0A2A.1`). | Requires manual manifest audit across 5 packages. | N/A |
| **Maintenance & Security** | Active (`0.9.21` released `2026-11-21`, commit `e7048f0569f0ba37df26f8357f560b9d25e9a284`, 2,766 stars, `SECURITY.md` private disclosure, `0.9.18` path-escape fix, `0.9.21` symlink containment fix). | Active (`3.11.1`, `2026-10-16`), but carries ebook navigator/LCP/OPDS scope far beyond ReaderPod's needs. | Missing ZIP64, Data Descriptors, CRC32, symlinks, streaming bomb abort, fail-closed zip-slip |
| **In-Memory Zero-Disk Extraction** | `archive.extract(entry, bufferSize: 65_536, skipCRC32: false, consumer:)` streams chunks directly into memory with CRC32 verification — **never extracts untrusted paths to disk**. | Full publication streamer abstraction; overkill for flat Markdown-first import. | No CRC32 or streaming inflation cap |

#### Decision (EPUB / ZIP)
- **Adopt `weichsel/ZIPFoundation` (`0.9.21`, pinned by exact version / revision)** in `ReaderPodApp` + `ReaderPodAppTests` (`ios/project.yml`, **NOT** in `ShareExtension` to preserve extension memory headroom) to replace `MinimalZIPArchive` cleanly and delete all hand-rolled ZIP parsing & raw `Compression` pointer code.
- **Layer a Security-Hardened Policy Engine (`ReaderPodCore.EPUBImportSecurityPolicy`)** in front of every archive read:
  1. **Archive & Entry Limits**: Archive `<= 100 MiB`, entry count `<= 4,000`, single text/XML entry `<= 16 MiB`, single binary entry `<= 32 MiB`, cumulative uncompressed archive `<= 128 MiB`, max path length `1,024` UTF-8 bytes, max directory depth `32`.
  2. **Fail-Closed Zip-Slip Protection**: Rejects `..` path segments (including up to 2 passes of percent-decoding `%2e%2e`, `%252e%252e`, backslash `\` normalization), leading `/` or `\`, Windows drive letters (`C:`), URI schemes, NUL/control bytes (`0x00–0x1F`, `0x7F`), POSIX symlinks (`entry.type == .symlink`), and case-insensitive duplicate colliding paths (ZIP shadowing).
  3. **Two-Layer Zip-Bomb Protection**: Pre-validates declared header sizes & compression ratio (`<= 100x` above `1 MiB`, rejecting spoofed `compressedSize == 0 && uncompressedSize > 0`), **AND** enforces `EPUBStreamingInflationGuard` inside `ZIPFoundation`'s `consumer` callback to abort mid-stream if a lying header inflates past per-entry, cumulative, or ratio caps.
  4. **Fail-Closed DRM Rejection**: Rejects ZIP-encrypted entries, `META-INF/rights.xml`, `META-INF/license.lcpl` / `*.lcpl` (Readium LCP), `META-INF/sinf.xml` (FairPlay), malformed `META-INF/encryption.xml`, and any `<EncryptedData>` entry except standard IDPF (`http://www.idpf.org/2008/embedding`) or Adobe (`http://ns.adobe.com/pdf/enc#rc`) font obfuscation targeting font extensions (`.ttf`, `.otf`, `.woff`, `.woff2`, `.eot`).
  5. **Native XML Manifest & TOC Parsing**: Uses Apple `Foundation.XMLParser` for `META-INF/container.xml`, OPF (`<metadata>`, `<manifest>`, `<spine>`), EPUB 3 `nav` TOC, and EPUB 2 `.ncx` TOC, preserving chapter structure and bridging cleanly into canonical `markdown_v1` + `LocatorBuilder` (`blk_v1_*`) + `EPUBLocatorBridge` (`epub_v1_s###_####_*` ↔ `epubcfi(...)`).

---

### 2. PDFKit + On-Device Vision OCR & Annotation Isolation

#### Step 1 — Apple iOS 18+ Public API Check (**SELECTED — 0 External Dependencies**)
- **`PDFKit` (`PDFDocument`, `PDFPage`, `PDFView`)**: Native Apple framework supporting selectable text extraction, metadata, original-layout continuous vertical rendering (`usePageViewController(false)`), pinch-zoom, VoiceOver, and native Look Up.
- **`Vision` (`VNRecognizeTextRequest`, `VNImageRequestHandler`)**: Native on-device OCR supporting `.accurate` recognition, language correction, automatic language detection (iOS 16+), and explicit `["zh-Hans", "zh-Hant", "en-US"]` recognition languages with **zero cloud cost and zero Zone C privacy leakage**.

#### Architectural Contracts
1. **Selective Hybrid OCR**: For every page in a `PDFDocument`, inspect `PDFPage.string` first via `PDFTextLayerPolicy.hasUsableNativeTextLayer(_:)` (`>= 12` non-whitespace characters). Pages with selectable text use `.nativeTextLayer` directly and **never invoke Vision OCR**. Only image-only / scanned pages enter the OCR pipeline.
2. **Bounded Concurrency, Memory & Cancellation (`#30` Gate B)**:
   - Sliding-window `withThrowingTaskGroup` capped at **`maxConcurrentPages = 2`** (never unbounded page fanout).
   - Each scanned page rasterizes inside an explicit **`autoreleasepool`** using `PDFPage.transform(for: .cropBox)` into a bounded sRGB `CGContext` capped at **`2400 px`** on the longest edge (`180 DPI` target) so architectural drawings or high-DPI scans cannot OOM.
   - `PDFDocument` is **never shared across concurrent tasks** (each worker reads immutable copy-on-write `Data` locally), guaranteeing Swift 6 / TSan data-race freedom.
   - Cooperative `try Task.checkCancellation()` checked before and during every page; default document OCR cap of **40 scanned pages** with explicit `.skippedOverBudget` status for remaining pages.
3. **Honest OCR Quality Signaling (No Silent Corruption)**:
   - Computes mean `VNRecognizedText.confidence` per scanned page; pages below `0.55` are flagged `.lowConfidenceOCR`.
   - `PDFOCRDocumentReport.userFacingStatusNotice` surfaces clear, actionable status (OCR page count, low-confidence pages, over-budget truncation) and invites switching to **Original PDF** view rather than silently presenting garbled text as canonical prose.
4. **Strict Annotation Domain Separation**:
   - Reflowed-article annotations remain anchored to `blk_v1_*` / `epub_v1_*` (`DocumentAnnotationSpace.reflowedBlock`).
   - Original-layout PDF annotations use `PDFOriginalAnnotationRecord` anchored to deterministic `pdf_page_v1_p<04d>_<hash>` locators + normalized `[0, 1]` page bounds (`DocumentAnnotationSpace.originalPDFPage`).
   - `PDFAnnotationDomainPolicy` enforces namespace separation so original-PDF highlights and reflowed-text highlights never corrupt or misalign each other.

---

### 3. Local HTML & EPUB XHTML Alignment (`#34` / `#38` Offline Gap Audit)

- **Online Web URLs & Newsletters**: Continue using `#34` (`defuddle/full` + `markdown-it` on Edge) and `#38` (`feedsmith` + `postal-mime` on Edge) with zero changes.
- **Verified Offline Client Gap (Zone C Private Local Files)**:
  - Local `.html`/`.htm` and `.epub` files imported from iOS Files are **Zone C private documents** that MUST import **100% offline** (never uploaded to Edge Workers).
  - Apple's `Foundation.XMLParser` handles strict well-formed EPUB XHTML chapters cleanly with zero dependencies, and `ReaderPodCore.LocalHTMLMarkdownConverter` converts its structured `LocalHTMLDOMNode` tree directly into canonical `markdown_v1` (which then enters `#34`'s single `MarkdownBlockProjector` / `swift-markdown` pipeline).
  - Apple's `NSAttributedString(data:options:[.documentType: .html])` is **rejected** because it requires WebKit on the Main Thread, risks UI hangs/crashes on untrusted HTML, and destroys semantic Markdown structure (tables, code fences, heading levels, blockquotes).
  - **Lenient HTML5 Gap (`scinfu/SwiftSoup` `2.14.8`, MIT)**: Real-world saved `.html` files (unclosed `<p>`, void `<br>`/`<img>`/`<meta>`, HTML5 entities) and non-strict EPUB 2 HTML chapters cannot be parsed by strict `XMLParser`. `scinfu/SwiftSoup` (`2.14.8`, released `2026-12-07`, commit `73399b41161da90a1b1644b04cdd84d2ad2b7679`, `MIT`, **0 transitive dependencies**, `swift-tools-version:6.0`, **0 required-reason APIs**) fills this exact offline HTML5 DOM gap cleanly when mapped into `LocalHTMLDOMNode` → `LocalHTMLMarkdownConverter` → `MarkdownBlockProjector`.
  - **Result**: Eliminates ALL hand-rolled regex HTML stripping (`LocalDocumentParser.parseHTML` and `EPUBPackageParser.extractBlocks`) without creating any new regex HTML converter or parallel Markdown parser.

---

## Supply-Chain & App Store Compliance Summary

| Package | Version / Pin | SPDX License | Transitive Deps | Targets | Required-Reason APIs / PrivacyInfo |
|---|---|---|---|---|---|
| `weichsel/ZIPFoundation` | `0.9.21` (exact/minor pin) | `MIT` | `0` (Darwin) | `ReaderPodApp`, `ReaderPodAppTests` (excluded from `ShareExtension`) | Ships `PrivacyInfo.xcprivacy` (`FileTimestamp`: `0A2A.1`, already declared in `ReaderPodApp`) |
| `scinfu/SwiftSoup` | `2.14.8` (exact/minor pin) | `MIT` | `0` | `ReaderPodApp`, `ReaderPodAppTests` (excluded from `ShareExtension`) | `0` required-reason API calls verified |
| Apple `PDFKit` + `Vision` + `Foundation.XMLParser` | Apple System SDK (`iOS 18.0+`) | Apple SDK | `0` | `ReaderPodApp`, `ReaderPodCore` (`XMLParser`) | On-device system frameworks; zero cloud telemetry |

- **Zero GPL / AGPL / LGPL / SSPL dependencies** — 100% compliant with `scripts/supply-chain-and-release-guard.sh` (`#31` Gate C).

---

## Verification & Rollout Plan

1. **ReaderPodCore TSan Tests (`swift test --sanitize=thread`)**:
   - `EPUBImportSecurityPolicyTests`: Zip-slip (`../`, absolute, Windows paths, double-encoded `%252e%252e`, NUL/control chars, symlinks, duplicate collisions, OPF `full-path`/`href` escape), Zip-bomb (archive size, entry count, single-entry cap, total uncompressed cap, compression ratio, spoofed 0-compressed-size, lying-header streaming abort), DRM (`rights.xml`, `*.lcpl`, `sinf.xml`, encrypted entry, AES/ADEPT `encryption.xml`, malformed XML vs allowed IDPF/Adobe font obfuscation), OPF/NCX/Nav TOC & English/CJK XHTML → `markdown_v1` + `EPUBLocatorBridge` parity.
   - `PDFDocumentImportModelsTests`: Hybrid native-vs-scanned routing, bounded raster pixel sizing, low-confidence / over-budget / cancellation reporting, and `pdf_page_v1_*` vs `blk_v1_*` annotation domain isolation.
2. **ReaderPodApp Simulator Tests (`ReaderPodAppTests`)**:
   - `PDFVisionOCRAndOriginalViewTests`: Programmatic `UIGraphicsPDFRenderer` pure-text, scanned-image, and hybrid English+CJK PDFs; `peakConcurrentCalls <= 2` concurrency proof; cooperative task cancellation; `PDFOriginalDocumentView` rendering & annotation separation.
   - Real `ZIPFoundation` EPUB fixture suite (wired in Phase 2B after `ios/project.yml` & `FileImportParsers.swift` migration): real valid EPUB, DRM EPUB, zip-slip EPUB, zip-bomb EPUB, corrupt ZIP, large file & offline security-scoped access, legacy imported data compatibility, accessibility (Dynamic Type, VoiceOver, Reduce Transparency), and `#30` perf/memory check.
3. **Static & CI Gates**:
   - `bash scripts/adr-governance-check.sh`
   - `bash scripts/ios-architecture-guard.sh`
   - `bash scripts/ci-governance-guard.sh`
   - `bash scripts/supply-chain-and-release-guard.sh` (once PR `#54` merges)
   - macOS CI: `SwiftLint --strict`, `ReaderPodCore TSan`, `xcodegen generate` + `xcodebuild`, `ReaderPodAppTests`, `ReaderPodUITests`.
