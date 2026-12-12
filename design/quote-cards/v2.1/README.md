# ReaderPod — approved Highlight Share Cards V2.1

Tracking: [#17](https://github.com/alexj11324/readerPod/issues/17), spec 007 / T021.

**Partial handoff only.** The local V2.1 archive and original engineering kit were verified, but the binary asset transfer to GitHub is not available from the current chat environment. Do not treat this directory as a complete asset pack. The separate local archives must be imported without changing their approved pixels.

| Archive | SHA-256 |
| --- | --- |
| ReaderPod-Textured-Templates-v2.1.zip | 1abc7c3518d91d4c9f5dd4317a9cf724917b531de4c3c08f5caa3eeb56c5257c |
| ReaderPod-20-Share-Card-Engineering-Kit.zip | 12effcbd694dcef4c173ef2ea936507618086124f892335e94c6b18d9b3e93ed |

## Canonical sources

- V2.1 archive: backgrounds/, svg/, textures/, references/, manifest.json and Xcode imagesets. PNG backgrounds are 1080 x 1080 and authoritative; SVG files include embedded raster textures, and 02/07 contain photography. Ticket #19 PNG is authoritative over approximate SVG.
- Original engineering kit: design-references/01-12-approved.png and design-references/13-20-concepts.png (the text-bearing originals are essential to layout and typography), templates.json and ios/QuoteCardRenderer.swift. Do not ship concept images as runtime backgrounds. Do not use the obsolete V1 background files.
- background-sha256.txt records exact hashes of all 20 V2.1 backgrounds. After import run sha256sum -c ../background-sha256.txt from backgrounds/ (or shasum -a 256 -c ../background-sha256.txt on macOS).

## Integration contract

Keep one native preview/export renderer. Render approved local PNG background, dynamic exact excerpt and optional author/source, and existing BrandAppIcon or approved brand mark independently. Use native typography measurements, not baked text. #01 ink strips follow actual line wrapping; #02/#07 photo placeholders must not be overlaid onto the approved fixed photos; #09 decorative quotes stay in the artwork; #13 retain print grain; #19 use thicker approved outline. Initial scope square 1080 x 1080; other ratios require separate validation. No AI call, backend or R2 dependency for rendering.

Follow AGENTS.md and spec 007. Inspect all 20 real rendered cards against text-bearing concept boards, verify short/long EN and zh-Hans text, missing metadata, hidden watermark, offline sharing, preview/export parity, device acceptance and snapshot/accessibility tests before CI. No app feature implementation or device tests have been run here.
