import Foundation
import ReaderPodCore
import Testing

struct EPUBImportSecurityPolicyTests {

    // MARK: - Zip-Slip & Malicious Entry Path Rejection

    @Test("Rejects zip-slip traversal, absolute paths, drive letters, encoded traversal, NUL bytes, and symlinks")
    func rejectsAllZipSlipAndUnsafePaths() {
        let maliciousPaths = [
            "../etc/passwd",
            "OEBPS/../../secret.xhtml",
            "..\\windows\\system32\\evil.dll",
            "/etc/passwd",
            "\\Windows\\win.ini",
            "//server/share/chapter.xhtml",
            "C:\\Users\\evil.xhtml",
            "D:/OEBPS/ch1.xhtml",
            "file:///etc/passwd",
            "%2e%2e/secret.xhtml",
            "OEBPS/%2e%2e/%2e%2e/escape.xhtml",
            "%252e%252e%252fescape.xhtml",
            "OEBPS/ch1.xhtml\0.txt",
            "OEBPS/ch1\n.xhtml",
            "OEBPS/ch1\r.xhtml",
            ""
        ]

        for badPath in maliciousPaths {
            #expect(throws: EPUBSecurityError.self, "Expected rejection for malicious path: \(badPath)") {
                _ = try EPUBImportSecurityPolicy.validateAndNormalizePath(badPath)
            }
        }

        // Overlong path (> 1024 UTF-8 bytes)
        let overlong = "OEBPS/" + String(repeating: "a", count: 1_100) + ".xhtml"
        #expect(throws: EPUBSecurityError.self) {
            _ = try EPUBImportSecurityPolicy.validateAndNormalizePath(overlong)
        }

        // Excessively deep path (> 32 segments)
        let deepPath = Array(repeating: "d", count: 35).joined(separator: "/") + "/ch1.xhtml"
        #expect(throws: EPUBSecurityError.self) {
            _ = try EPUBImportSecurityPolicy.validateAndNormalizePath(deepPath)
        }
    }

    @Test("Rejects symlink entries, encrypted entries, and case-insensitive duplicate path shadowing")
    func rejectsSymlinksEncryptedAndDuplicateShadowing() {
        let symlinkEntries = [
            EPUBArchiveEntryDescriptor(rawPath: "META-INF/container.xml", kind: .file, compressedSize: 100, uncompressedSize: 200),
            EPUBArchiveEntryDescriptor(rawPath: "OEBPS/link.xhtml", kind: .symlink, compressedSize: 12, uncompressedSize: 12)
        ]
        #expect(throws: EPUBSecurityError.symlinkEntryForbidden(path: "OEBPS/link.xhtml")) {
            _ = try EPUBImportSecurityPolicy.validateArchiveInventory(archiveBytes: 1_024, entries: symlinkEntries)
        }

        let encryptedEntries = [
            EPUBArchiveEntryDescriptor(rawPath: "OEBPS/ch1.xhtml", kind: .file, compressedSize: 100, uncompressedSize: 200, isEncrypted: true)
        ]
        #expect(throws: EPUBSecurityError.encryptedEntryForbidden(path: "OEBPS/ch1.xhtml")) {
            _ = try EPUBImportSecurityPolicy.validateArchiveInventory(archiveBytes: 1_024, entries: encryptedEntries)
        }

        let shadowedEntries = [
            EPUBArchiveEntryDescriptor(rawPath: "OEBPS/Chapter1.xhtml", kind: .file, compressedSize: 100, uncompressedSize: 200),
            EPUBArchiveEntryDescriptor(rawPath: "oebps/chapter1.xhtml", kind: .file, compressedSize: 100, uncompressedSize: 200)
        ]
        #expect(throws: EPUBSecurityError.duplicateNormalizedPath(path: "oebps/chapter1.xhtml")) {
            _ = try EPUBImportSecurityPolicy.validateArchiveInventory(archiveBytes: 1_024, entries: shadowedEntries)
        }
    }

    // MARK: - Zip-Bomb Protection (Declared Headers + Lying-Header Streaming Guard)

    @Test("Rejects declared zip-bombs: archive size, entry count, single-entry size, total size, and compression ratio")
    func rejectsDeclaredZipBombs() {
        let limits = EPUBSecurityLimits(
            maxArchiveBytes: 10 * 1024 * 1024,
            maxEntryCount: 10,
            maxSingleEntryUncompressedBytes: 4 * 1024 * 1024,
            maxTextEntryUncompressedBytes: 2 * 1024 * 1024,
            maxTotalUncompressedBytes: 6 * 1024 * 1024,
            maxCompressionRatio: 50.0,
            compressionRatioThresholdBytes: 512 * 1024
        )

        // 1. Archive too large
        #expect(throws: EPUBSecurityError.archiveTooLarge(actualBytes: 20 * 1024 * 1024, maxBytes: limits.maxArchiveBytes)) {
            _ = try EPUBImportSecurityPolicy.validateArchiveInventory(
                archiveBytes: 20 * 1024 * 1024,
                entries: [EPUBArchiveEntryDescriptor(rawPath: "OEBPS/ch1.xhtml", compressedSize: 100, uncompressedSize: 200)],
                limits: limits
            )
        }

        // 2. Too many entries
        let manyEntries = (0..<11).map { idx in
            EPUBArchiveEntryDescriptor(rawPath: "OEBPS/ch\(idx).xhtml", compressedSize: 50, uncompressedSize: 100)
        }
        #expect(throws: EPUBSecurityError.tooManyEntries(count: 11, maxCount: 10)) {
            _ = try EPUBImportSecurityPolicy.validateArchiveInventory(archiveBytes: 2_048, entries: manyEntries, limits: limits)
        }

        // 3. Single text entry exceeds maxTextEntryUncompressedBytes (2 MiB)
        let hugeTextEntry = [
            EPUBArchiveEntryDescriptor(rawPath: "OEBPS/huge.xhtml", compressedSize: 500_000, uncompressedSize: 3 * 1024 * 1024)
        ]
        #expect(throws: EPUBSecurityError.entryTooLarge(path: "OEBPS/huge.xhtml", actualBytes: 3 * 1024 * 1024, maxBytes: limits.maxTextEntryUncompressedBytes)) {
            _ = try EPUBImportSecurityPolicy.validateArchiveInventory(archiveBytes: 600_000, entries: hugeTextEntry, limits: limits)
        }

        // 4. Cumulative archive total exceeds 6 MiB across entries
        let cumulativeBomb = (0..<4).map { idx in
            EPUBArchiveEntryDescriptor(rawPath: "OEBPS/part\(idx).xhtml", compressedSize: 500_000, uncompressedSize: 1_800_000)
        }
        #expect(throws: EPUBSecurityError.self) {
            _ = try EPUBImportSecurityPolicy.validateArchiveInventory(archiveBytes: 2_500_000, entries: cumulativeBomb, limits: limits)
        }

        // 5. High compression ratio (> 50x above 512 KiB)
        let ratioBomb = [
            EPUBArchiveEntryDescriptor(rawPath: "OEBPS/bomb.xhtml", compressedSize: 2_000, uncompressedSize: 1_000_000)
        ]
        #expect(throws: EPUBSecurityError.self) {
            _ = try EPUBImportSecurityPolicy.validateArchiveInventory(archiveBytes: 4_096, entries: ratioBomb, limits: limits)
        }

        // 6. Spoofed zero compressed size with non-zero uncompressed size
        let zeroCompressedSpoof = [
            EPUBArchiveEntryDescriptor(rawPath: "OEBPS/spoof.xhtml", compressedSize: 0, uncompressedSize: 4_096)
        ]
        #expect(throws: EPUBSecurityError.self) {
            _ = try EPUBImportSecurityPolicy.validateArchiveInventory(archiveBytes: 4_096, entries: zeroCompressedSpoof, limits: limits)
        }
    }

    @Test("Streaming inflation guard aborts mid-stream when a lying ZIP header inflates past limits")
    func streamingGuardDefeatsLyingHeaderZipBomb() throws {
        let limits = EPUBSecurityLimits(
            maxArchiveBytes: 10 * 1024 * 1024,
            maxEntryCount: 100,
            maxSingleEntryUncompressedBytes: 2 * 1024 * 1024,
            maxTextEntryUncompressedBytes: 1 * 1024 * 1024,
            maxTotalUncompressedBytes: 2 * 1024 * 1024,
            maxCompressionRatio: 100.0,
            compressionRatioThresholdBytes: 256 * 1024
        )

        // Lying header claims compressedSize = 512 bytes, actual stream yields > 256 KiB (ratio > 500x)
        var guardState = EPUBStreamingInflationGuard(limits: limits)
        var tracker = guardState.makeEntryTracker(path: "OEBPS/lying.xhtml", compressedSize: 512, isTextEntry: true)

        try guardState.recordChunk(byteCount: 65_536, tracker: &tracker)
        try guardState.recordChunk(byteCount: 65_536, tracker: &tracker)
        try guardState.recordChunk(byteCount: 65_536, tracker: &tracker)
        #expect(throws: EPUBSecurityError.self) {
            try guardState.recordChunk(byteCount: 65_536, tracker: &tracker)
        }

        // Entry cap check with honest compression ratio
        var sizeGuard = EPUBStreamingInflationGuard(limits: limits)
        var sizeTracker = sizeGuard.makeEntryTracker(path: "OEBPS/big.xhtml", compressedSize: 600_000, isTextEntry: true)
        try sizeGuard.recordChunk(byteCount: 600_000, tracker: &sizeTracker)
        #expect(throws: EPUBSecurityError.entryTooLarge(path: "OEBPS/big.xhtml", actualBytes: 1_200_000, maxBytes: limits.maxTextEntryUncompressedBytes)) {
            try sizeGuard.recordChunk(byteCount: 600_000, tracker: &sizeTracker)
        }
    }

    // MARK: - DRM Fail-Closed Rejection vs. Legitimate Font Obfuscation

    @Test("Fails closed on rights.xml, LCP license, FairPlay sinf, AES/ADEPT encryption.xml, and corrupt encryption.xml")
    func failsClosedOnAllContentDRMForms() throws {
        // META-INF/rights.xml
        #expect(throws: EPUBSecurityError.self) {
            _ = try EPUBImportSecurityPolicy.validateArchiveInventory(
                archiveBytes: 2_048,
                entries: [
                    EPUBArchiveEntryDescriptor(rawPath: "META-INF/container.xml", compressedSize: 100, uncompressedSize: 200),
                    EPUBArchiveEntryDescriptor(rawPath: "META-INF/rights.xml", compressedSize: 100, uncompressedSize: 200)
                ]
            )
        }

        // Readium LCP license
        #expect(throws: EPUBSecurityError.self) {
            _ = try EPUBImportSecurityPolicy.validateArchiveInventory(
                archiveBytes: 2_048,
                entries: [
                    EPUBArchiveEntryDescriptor(rawPath: "META-INF/license.lcpl", compressedSize: 100, uncompressedSize: 200)
                ]
            )
        }

        // Apple FairPlay sinf.xml
        #expect(throws: EPUBSecurityError.self) {
            _ = try EPUBImportSecurityPolicy.validateArchiveInventory(
                archiveBytes: 2_048,
                entries: [
                    EPUBArchiveEntryDescriptor(rawPath: "META-INF/sinf.xml", compressedSize: 100, uncompressedSize: 200)
                ]
            )
        }

        // AES-128-CBC content DRM in encryption.xml
        let aesEncryptionXML = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container"
                    xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
          <enc:EncryptedData>
            <enc:EncryptionMethod Algorithm="http://www.w3.org/2001/04/xmlenc#aes128-cbc"/>
            <enc:CipherData>
              <enc:CipherReference URI="OEBPS/chapter1.xhtml"/>
            </enc:CipherData>
          </enc:EncryptedData>
        </encryption>
        """.utf8)
        #expect(throws: EPUBSecurityError.self) {
            try EPUBImportSecurityPolicy.verifyEncryptionXMLHasNoContentDRM(aesEncryptionXML)
        }

        // Malformed encryption.xml MUST fail closed
        let corruptEncryptionXML = Data("<encryption><enc:EncryptedData>".utf8)
        #expect(throws: EPUBSecurityError.self) {
            try EPUBImportSecurityPolicy.verifyEncryptionXMLHasNoContentDRM(corruptEncryptionXML)
        }

        // Font-obfuscation algorithm mischievously applied to XHTML MUST fail closed
        let spoofedFontObfuscationXML = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container"
                    xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
          <enc:EncryptedData>
            <enc:EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/>
            <enc:CipherData>
              <enc:CipherReference URI="OEBPS/chapter1.xhtml"/>
            </enc:CipherData>
          </enc:EncryptedData>
        </encryption>
        """.utf8)
        #expect(throws: EPUBSecurityError.self) {
            try EPUBImportSecurityPolicy.verifyEncryptionXMLHasNoContentDRM(spoofedFontObfuscationXML)
        }

        // Legitimate IDPF & Adobe font obfuscation on .otf and .woff2 MUST succeed
        let validFontObfuscationXML = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container"
                    xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
          <enc:EncryptedData>
            <enc:EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/>
            <enc:CipherData>
              <enc:CipherReference URI="OEBPS/Fonts/Newsreader.otf"/>
            </enc:CipherData>
          </enc:EncryptedData>
          <enc:EncryptedData>
            <enc:EncryptionMethod Algorithm="http://ns.adobe.com/pdf/enc#rc"/>
            <enc:CipherData>
              <enc:CipherReference URI="OEBPS/Fonts/SourceSerif.woff2"/>
            </enc:CipherData>
          </enc:EncryptedData>
        </encryption>
        """.utf8)
        try EPUBImportSecurityPolicy.verifyEncryptionXMLHasNoContentDRM(validFontObfuscationXML)
    }

    // MARK: - Container, OPF Spine, TOC, CJK + English Canonical Markdown & Locator Parity

    @Test("Parses container.xml, OPF spine, EPUB 3 Nav & EPUB 2 NCX TOC, and projects English + CJK XHTML to markdown_v1 with EPUBLocatorBridge parity")
    func parsesValidMultilingualEPUBWithMarkdownAndLocatorParity() throws {
        let containerXML = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="OEBPS/OPF/package.opf" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """.utf8)

        let opfPath = try EPUBImportSecurityPolicy.parseContainerRootfilePath(containerXML)
        #expect(opfPath == "OEBPS/OPF/package.opf")

        // Legitimate intra-container relative href (../Text/ch1.xhtml) resolves cleanly; root escape fails closed
        let opfXML = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>Systems Thinking &amp; 系统思维</dc:title>
            <dc:creator>Ada Lovelace</dc:creator>
            <dc:creator>林思源</dc:creator>
            <dc:language>zh-Hans</dc:language>
            <dc:identifier>urn:uuid:12345678</dc:identifier>
          </metadata>
          <manifest>
            <item id="nav" href="../nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
            <item id="ncx" href="../toc.ncx" media-type="application/x-dtbncx+xml"/>
            <item id="ch1" href="../Text/ch1.xhtml" media-type="application/xhtml+xml"/>
            <item id="ch2" href="../Text/ch2.xhtml" media-type="application/xhtml+xml"/>
            <item id="cover" href="../Text/cover.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine toc="ncx">
            <itemref idref="cover" linear="no"/>
            <itemref idref="ch1" linear="yes"/>
            <itemref idref="ch2" linear="yes"/>
          </spine>
        </package>
        """.utf8)

        let package = try EPUBImportSecurityPolicy.parseOPFPackage(opfXML, opfPath: opfPath)
        #expect(package.title == "Systems Thinking & 系统思维")
        #expect(package.authors == ["Ada Lovelace", "林思源"])
        #expect(package.language == "zh-Hans")
        #expect(package.tocNavPath == "OEBPS/nav.xhtml")
        #expect(package.tocNCXPath == "OEBPS/toc.ncx")
        #expect(package.orderedReadableSpineItems.map(\.normalizedPath) == ["OEBPS/Text/ch1.xhtml", "OEBPS/Text/ch2.xhtml"])

        // Malicious OPF trying to escape container root MUST fail closed
        let escapingOPF = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
          <manifest>
            <item id="evil" href="../../../etc/passwd" media-type="application/xhtml+xml"/>
          </manifest>
          <spine><itemref idref="evil"/></spine>
        </package>
        """.utf8)
        #expect(throws: EPUBSecurityError.pathTraversalDetected(rawPath: "../../../etc/passwd")) {
            _ = try EPUBImportSecurityPolicy.parseOPFPackage(escapingOPF, opfPath: opfPath)
        }

        let navXHTML = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
          <body>
            <nav epub:type="toc">
              <ol>
                <li><a href="Text/ch1.xhtml#start">Chapter 1: Foundations</a></li>
                <li><a href="Text/ch2.xhtml">第二章：中文排版与定位</a></li>
              </ol>
            </nav>
          </body>
        </html>
        """.utf8)
        let navTOC = EPUBImportSecurityPolicy.parseEPUB3NavTOC(navXHTML, navPath: "OEBPS/nav.xhtml")
        #expect(navTOC.count == 2)
        #expect(navTOC[0].normalizedPath == "OEBPS/Text/ch1.xhtml")
        #expect(navTOC[0].fragment == "start")
        #expect(navTOC[1].title == "第二章：中文排版与定位")

        let ncxXML = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/">
          <navMap>
            <navPoint id="np1"><navLabel><text>Chapter 1</text></navLabel><content src="Text/ch1.xhtml"/></navPoint>
          </navMap>
        </ncx>
        """.utf8)
        let ncxTOC = EPUBImportSecurityPolicy.parseEPUB2NCXTOC(ncxXML, ncxPath: "OEBPS/toc.ncx")
        #expect(ncxTOC.count == 1)
        #expect(ncxTOC[0].normalizedPath == "OEBPS/Text/ch1.xhtml")

        let ch1XHTML = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml">
          <head><title>Ch1</title><script>alert('xss')</script><style>body{color:red;}</style></head>
          <body>
            <h1>Chapter 1: Foundations</h1>
            <p>Read <a href="https://example.com/spec">the spec</a> and ignore <a href="javascript:alert(1)">unsafe links</a>.</p>
            <blockquote><p>Simplicity is prerequisite for reliability.</p></blockquote>
            <pre><code class="language-swift">let safe = true</code></pre>
          </body>
        </html>
        """.utf8)

        let ch2XHTML = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml">
          <body>
            <p>中文阅读需要<strong>清晰的段落结构</strong>与稳定的锚点定位。</p>
            <ul>
              <li>第一条原则</li>
              <li>第二条原则</li>
            </ul>
          </body>
        </html>
        """.utf8)

        let projection = try EPUBImportSecurityPolicy.projectChaptersToCanonicalMarkdown(
            packageTitle: package.title,
            authors: package.authors,
            language: package.language,
            fallbackTitle: "Fallback",
            tocEntries: navTOC,
            chapters: [
                EPUBChapterInput(spineIndex: 0, normalizedPath: "OEBPS/Text/ch1.xhtml", xhtmlData: ch1XHTML),
                EPUBChapterInput(spineIndex: 1, normalizedPath: "OEBPS/Text/ch2.xhtml", xhtmlData: ch2XHTML)
            ]
        )

        #expect(projection.contentFormat == "markdown_v1")
        #expect(projection.title == "Systems Thinking & 系统思维")
        #expect(projection.author == "Ada Lovelace, 林思源")
        #expect(projection.markdownBody.contains("# Chapter 1: Foundations"))
        #expect(projection.markdownBody.contains("[the spec](https://example.com/spec)"))
        #expect(!projection.markdownBody.contains("javascript:"))
        #expect(!projection.markdownBody.contains("alert('xss')"))
        #expect(projection.markdownBody.contains("```swift\nlet safe = true\n```"))
        #expect(projection.markdownBody.contains("## 第二章：中文排版与定位"))
        #expect(projection.markdownBody.contains("中文阅读需要**清晰的段落结构**与稳定的锚点定位。"))

        // Verify deterministic blk_v1_*, MarkdownBlockProjector (`swift-markdown`), and EPUBLocatorBridge parity
        let reprojected = MarkdownBlockProjector.project(markdown: projection.markdownBody)
        #expect(projection.blocks == reprojected.blocks)
        #expect(projection.blocks.contains { block in
            (block.richSpans ?? []).contains { $0.kind == "link" && $0.href == "https://example.com/spec" }
        })
        #expect(projection.blocks.contains { block in
            (block.richSpans ?? []).contains { $0.kind == "bold" }
        })
        #expect(projection.blocks.count >= 5)
        for block in projection.blocks {
            #expect(block.locatorID.hasPrefix("blk_v1_"))
            let epubLocator = try #require(projection.blockLocatorToEPUBLocator[block.locatorID])
            #expect(epubLocator.hasPrefix("epub_v1_s"))
            let cfi = try #require(projection.locatorBridge.cfi(forLocatorID: epubLocator))
            #expect(EPUBLocatorBridge.isValidCFI(cfi))
            #expect(projection.locatorBridge.locatorID(forCFI: cfi) == epubLocator)
            // Mid-paragraph character offset fallback
            let midOffsetCFI = cfi.replacingOccurrences(of: ":0)", with: ":17)")
            #expect(projection.locatorBridge.nearestLocatorID(forCFI: midOffsetCFI) == epubLocator)
        }
    }

    // MARK: - LocalHTMLMarkdownConverter Structured DOM Tests

    @Test("LocalHTMLMarkdownConverter converts DOM trees with GFM tables, nested lists, metadata, and XXE/depth protection")
    func convertsStructuredDOMToCanonicalMarkdown() throws {
        let dom = LocalHTMLDOMNode.document(children: [
            .element(tag: "html", attributes: [:], children: [
                .element(tag: "head", attributes: [:], children: [
                    .element(tag: "title", attributes: [:], children: [.text("Offline HTML Article")]),
                    .element(tag: "meta", attributes: ["name": "author", "content": "Grace Hopper"], children: [])
                ]),
                .element(tag: "body", attributes: [:], children: [
                    .element(tag: "script", attributes: [:], children: [.text("window.evil = 1;")]),
                    .element(tag: "h1", attributes: [:], children: [.text("Offline HTML Article")]),
                    .element(tag: "p", attributes: [:], children: [
                        .text("Built with "),
                        .element(tag: "strong", attributes: [:], children: [.text("zero regexes")]),
                        .text(" and "),
                        .element(tag: "code", attributes: [:], children: [.text("markdown_v1")]),
                        .text(".")
                    ]),
                    .element(tag: "table", attributes: [:], children: [
                        .element(tag: "thead", attributes: [:], children: [
                            .element(tag: "tr", attributes: [:], children: [
                                .element(tag: "th", attributes: [:], children: [.text("Layer")]),
                                .element(tag: "th", attributes: [:], children: [.text("Engine")])
                            ])
                        ]),
                        .element(tag: "tbody", attributes: [:], children: [
                            .element(tag: "tr", attributes: [:], children: [
                                .element(tag: "td", attributes: [:], children: [.text("EPUB | ZIP")]),
                                .element(tag: "td", attributes: [:], children: [.text("ZIPFoundation")])
                            ])
                        ])
                    ]),
                    .element(tag: "ul", attributes: [:], children: [
                        .element(tag: "li", attributes: [:], children: [
                            .text("Top item"),
                            .element(tag: "ol", attributes: [:], children: [
                                .element(tag: "li", attributes: [:], children: [.text("Nested one")])
                            ])
                        ])
                    ])
                ])
            ])
        ])

        let result = LocalHTMLMarkdownConverter.convertDOMToMarkdown(dom)
        #expect(result.title == "Offline HTML Article")
        #expect(result.author == "Grace Hopper")
        #expect(result.contentFormat == "markdown_v1")
        #expect(!result.markdown.contains("window.evil"))
        #expect(result.markdown.contains("# Offline HTML Article"))
        #expect(result.markdown.contains("Built with **zero regexes** and `markdown_v1`."))
        #expect(result.markdown.contains("| Layer | Engine |\n| --- | --- |\n| EPUB \\| ZIP | ZIPFoundation |"))
        #expect(result.markdown.contains("- Top item\n  1. Nested one"))

        // Deeply nested XML bomb rejected cleanly
        let openTags = String(repeating: "<div>", count: 80)
        let closeTags = String(repeating: "</div>", count: 80)
        let deepXHTML = Data("<?xml version=\"1.0\"?>\(openTags)hi\(closeTags)".utf8)
        #expect(throws: LocalHTMLParseError.nestingDepthExceeded(maxDepth: 32)) {
            _ = try LocalHTMLMarkdownConverter.parseXHTMLToDOM(deepXHTML, maxDepth: 32)
        }

        // XXE external entity must never resolve
        let xxeXHTML = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE html [
          <!ENTITY secret SYSTEM "file:///etc/hosts">
        ]>
        <html><body><p>Safe &secret; End</p></body></html>
        """.utf8)
        if let converted = try? LocalHTMLMarkdownConverter.convertXHTMLToMarkdown(xxeXHTML) {
            #expect(!converted.markdown.contains("127.0.0.1"))
            #expect(!converted.markdown.contains("localhost"))
        }
    }

    @Test("Rejects double-encoded traversal in resolveRelativePath and detects ZIP GPBF bit 0 encryption / iterator truncation")
    func rejectsDoubleEncodedRelativePathAndZIPEncryptionFlags() throws {
        // Double-encoded `..` inside OPF/TOC relative href MUST fail closed even with non-empty baseDirectory
        #expect(throws: EPUBSecurityError.pathTraversalDetected(rawPath: "%252e%252e%252fsecret.xhtml")) {
            _ = try EPUBImportSecurityPolicy.resolveRelativePath(
                "%252e%252e%252fsecret.xhtml",
                relativeToBaseDirectory: "OEBPS/OPF"
            )
        }

        // Helper building a minimal valid ZIP Central Directory + EOCD buffer with controllable GPBF flags
        func makeMinimalZIPBuffer(entries: [(name: String, gpbf: UInt16, method: UInt16)]) -> Data {
            var data = Data()
            var cd = Data()
            for entry in entries {
                let nameBytes = Data(entry.name.utf8)
                var header = Data([0x50, 0x4B, 0x01, 0x02]) // Central directory file header signature
                header.append(contentsOf: [20, 0, 20, 0]) // version made by, version needed
                header.append(contentsOf: [UInt8(entry.gpbf & 0xFF), UInt8((entry.gpbf >> 8) & 0xFF)])
                header.append(contentsOf: [UInt8(entry.method & 0xFF), UInt8((entry.method >> 8) & 0xFF)])
                header.append(Data(repeating: 0, count: 16)) // mod time/date, crc32, comp size, uncomp size
                let nameLen = UInt16(nameBytes.count)
                header.append(contentsOf: [UInt8(nameLen & 0xFF), UInt8((nameLen >> 8) & 0xFF)])
                header.append(Data(repeating: 0, count: 16)) // extra/comment/disk/attrs/offset
                header.append(nameBytes)
                cd.append(header)
            }
            let cdOffset = UInt32(data.count)
            let cdSize = UInt32(cd.count)
            data.append(cd)
            var eocd = Data([0x50, 0x4B, 0x05, 0x06])
            eocd.append(contentsOf: [0, 0, 0, 0]) // disk numbers
            let count = UInt16(entries.count)
            eocd.append(contentsOf: [UInt8(count & 0xFF), UInt8((count >> 8) & 0xFF)])
            eocd.append(contentsOf: [UInt8(count & 0xFF), UInt8((count >> 8) & 0xFF)])
            eocd.append(contentsOf: [
                UInt8(cdSize & 0xFF), UInt8((cdSize >> 8) & 0xFF),
                UInt8((cdSize >> 16) & 0xFF), UInt8((cdSize >> 24) & 0xFF)
            ])
            eocd.append(contentsOf: [
                UInt8(cdOffset & 0xFF), UInt8((cdOffset >> 8) & 0xFF),
                UInt8((cdOffset >> 16) & 0xFF), UInt8((cdOffset >> 24) & 0xFF)
            ])
            eocd.append(contentsOf: [0, 0]) // comment len
            data.append(eocd)
            return data
        }

        // Unencrypted 2-entry archive passes when enumeratedEntryCount == 2
        let cleanZIP = makeMinimalZIPBuffer(entries: [
            (name: "META-INF/container.xml", gpbf: 0x0000, method: 8),
            (name: "OEBPS/ch1.xhtml", gpbf: 0x0800, method: 8)
        ])
        try EPUBImportSecurityPolicy.assertNoZIPEncryptedOrTruncatedEntries(in: cleanZIP, enumeratedEntryCount: 2)

        // Truncated iterator count (1 of 2) fails closed
        #expect(throws: EPUBSecurityError.self) {
            try EPUBImportSecurityPolicy.assertNoZIPEncryptedOrTruncatedEntries(in: cleanZIP, enumeratedEntryCount: 1)
        }

        // Trailing ZIP-encrypted entry (GPBF bit 0) fails closed even if earlier entries were clean
        let encryptedZIP = makeMinimalZIPBuffer(entries: [
            (name: "META-INF/container.xml", gpbf: 0x0000, method: 8),
            (name: "META-INF/encryption.xml", gpbf: 0x0001, method: 8)
        ])
        #expect(throws: EPUBSecurityError.encryptedEntryForbidden(path: "META-INF/encryption.xml")) {
            try EPUBImportSecurityPolicy.assertNoZIPEncryptedOrTruncatedEntries(in: encryptedZIP, enumeratedEntryCount: 1)
        }

        // Non-zero-indexed Data slice works cleanly without index trap
        var padded = Data([0xAA, 0xBB, 0xCC, 0xDD])
        padded.append(cleanZIP)
        let slice = padded.dropFirst(4)
        try EPUBImportSecurityPolicy.assertNoZIPEncryptedOrTruncatedEntries(in: slice, enumeratedEntryCount: 2)

        // Malicious ZIP64 locator with zip64Offset64 == Int.max rejects cleanly without arithmetic overflow trap
        var craftedZIP64 = Data(repeating: 0, count: 64)
        // ZIP64 EOCD Locator (20 bytes) immediately preceding EOCD
        craftedZIP64.append(contentsOf: [0x50, 0x4B, 0x06, 0x07]) // signature
        craftedZIP64.append(contentsOf: [0, 0, 0, 0]) // disk number
        craftedZIP64.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F]) // Int.max little-endian
        craftedZIP64.append(contentsOf: [1, 0, 0, 0]) // total disks
        // Standard EOCD (22 bytes) with saturated 0xFFFF / 0xFFFFFFFF fields
        craftedZIP64.append(contentsOf: [0x50, 0x4B, 0x05, 0x06, 0, 0, 0, 0])
        craftedZIP64.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF]) // entries saturated
        craftedZIP64.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF]) // cdSize saturated
        craftedZIP64.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF]) // cdOffset saturated
        craftedZIP64.append(contentsOf: [0, 0]) // comment len
        #expect(throws: EPUBSecurityError.self) {
            try EPUBImportSecurityPolicy.assertNoZIPEncryptedOrTruncatedEntries(in: craftedZIP64, enumeratedEntryCount: 0)
        }
    }
}
