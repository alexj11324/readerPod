import Foundation
import ReaderPodCore
@testable import ReaderPod
import XCTest
import ZIPFoundation

final class FileImportEPUBAndHTMLTests: XCTestCase {

    // MARK: - Real ZIPFoundation Archive Fixture Builder

    private struct ArchiveFileSpec {
        let path: String
        let data: Data
        let type: Entry.EntryType
        let compressionMethod: CompressionMethod

        init(
            path: String,
            text: String,
            type: Entry.EntryType = .file,
            compressionMethod: CompressionMethod = .deflate
        ) {
            self.path = path
            self.data = Data(text.utf8)
            self.type = type
            self.compressionMethod = compressionMethod
        }

        init(
            path: String,
            data: Data,
            type: Entry.EntryType = .file,
            compressionMethod: CompressionMethod = .deflate
        ) {
            self.path = path
            self.data = data
            self.type = type
            self.compressionMethod = compressionMethod
        }
    }

    private func buildZIPData(files: [ArchiveFileSpec]) throws -> Data {
        let archive = try Archive(accessMode: .create)
        for file in files {
            let payload = file.data
            try archive.addEntry(
                with: file.path,
                type: file.type,
                uncompressedSize: Int64(payload.count),
                compressionMethod: file.compressionMethod
            ) { position, size in
                let start = Int(position)
                let end = min(payload.count, start + size)
                guard start < end else { return Data() }
                return payload.subdata(in: start..<end)
            }
        }
        return try XCTUnwrap(archive.data)
    }

    private func makeStandardValidEPUBFiles(
        extraFiles: [ArchiveFileSpec] = []
    ) -> [ArchiveFileSpec] {
        var files: [ArchiveFileSpec] = [
            ArchiveFileSpec(path: "mimetype", text: "application/epub+zip", compressionMethod: .none),
            ArchiveFileSpec(
                path: "META-INF/container.xml",
                text: """
                <?xml version="1.0" encoding="UTF-8"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles>
                    <rootfile full-path="OEBPS/OPF/package.opf" media-type="application/oebps-package+xml"/>
                  </rootfiles>
                </container>
                """
            ),
            ArchiveFileSpec(
                path: "META-INF/encryption.xml",
                text: """
                <?xml version="1.0" encoding="UTF-8"?>
                <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container"
                            xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
                  <enc:EncryptedData>
                    <enc:EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/>
                    <enc:CipherData>
                      <enc:CipherReference URI="OEBPS/Fonts/Newsreader.otf"/>
                    </enc:CipherData>
                  </enc:EncryptedData>
                </encryption>
                """
            ),
            ArchiveFileSpec(
                path: "OEBPS/OPF/package.opf",
                text: """
                <?xml version="1.0" encoding="UTF-8"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Deep Reading &amp; 深度阅读</dc:title>
                    <dc:creator>Alan Kay</dc:creator>
                    <dc:creator>周明</dc:creator>
                    <dc:language>zh-Hans</dc:language>
                  </metadata>
                  <manifest>
                    <item id="nav" href="../nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
                    <item id="ch1" href="../Text/ch1.xhtml" media-type="application/xhtml+xml"/>
                    <item id="ch2" href="../Text/ch2.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="ch1" linear="yes"/>
                    <itemref idref="ch2" linear="yes"/>
                  </spine>
                </package>
                """
            ),
            ArchiveFileSpec(
                path: "OEBPS/nav.xhtml",
                text: """
                <?xml version="1.0" encoding="UTF-8"?>
                <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
                  <body>
                    <nav epub:type="toc">
                      <ol>
                        <li><a href="Text/ch1.xhtml">Chapter 1: Signal Over Noise</a></li>
                        <li><a href="Text/ch2.xhtml">第二章：跨语言阅读与定位</a></li>
                      </ol>
                    </nav>
                  </body>
                </html>
                """
            ),
            ArchiveFileSpec(
                path: "OEBPS/Text/ch1.xhtml",
                text: """
                <?xml version="1.0" encoding="UTF-8"?>
                <html xmlns="http://www.w3.org/1999/xhtml">
                  <head><title>Ch1</title><script>evil()</script><style>p{color:blue}</style></head>
                  <body>
                    <h1>Chapter 1: Signal Over Noise</h1>
                    <p>Explore <a href="https://example.com/essay">the canonical essay</a> and drop <a href="javascript:alert(1)">unsafe script links</a>.</p>
                    <blockquote><p>Good tools amplify human judgment.</p></blockquote>
                    <pre><code class="language-swift">let mode = PDFReadingMode.originalLayout</code></pre>
                  </body>
                </html>
                """
            ),
            ArchiveFileSpec(
                path: "OEBPS/Text/ch2.xhtml",
                text: """
                <?xml version="1.0" encoding="UTF-8"?>
                <html xmlns="http://www.w3.org/1999/xhtml">
                  <body>
                    <p>简体与繁體文本同样保留<strong>加粗语义</strong>与稳定锚点。</p>
                    <ul>
                      <li>支持离线本地导入</li>
                      <li>统一投影至 Markdown-first</li>
                    </ul>
                  </body>
                </html>
                """
            )
        ]
        files.append(contentsOf: extraFiles)
        return files
    }

    // MARK: - 1. Valid Multilingual EPUB via ZIPFoundation + Markdown-First Parity

    func testValidMultilingualEPUBExtractsViaZIPFoundationWithMarkdownAndLocatorParity() throws {
        let epubData = try buildZIPData(files: makeStandardValidEPUBFiles())
        let entry = try LocalDocumentParser.parseEPUB(
            data: epubData,
            filename: "deep-reading.epub"
        )

        XCTAssertEqual(entry.title, "Deep Reading & 深度阅读")
        XCTAssertEqual(entry.author, "Alan Kay, 周明")
        XCTAssertEqual(entry.domain, "local.epub")
        XCTAssertNotNil(entry.sourceURL.range(
            of: #"^readerpod://local/epub/deep-reading-[0-9a-f]{16}\.epub$"#, options: .regularExpression
        ))
        XCTAssertNil(entry.stagedOriginal)
        XCTAssertTrue(entry.tags.contains("epub"))

        let markdown = try XCTUnwrap(entry.canonicalMarkdown)
        XCTAssertTrue(markdown.contains("# Chapter 1: Signal Over Noise"))
        XCTAssertTrue(markdown.contains("[the canonical essay](https://example.com/essay)"))
        XCTAssertFalse(markdown.contains("javascript:"))
        XCTAssertFalse(markdown.contains("evil()"))
        XCTAssertTrue(markdown.contains("## 第二章：跨语言阅读与定位"))
        XCTAssertTrue(markdown.contains("简体与繁體文本同样保留**加粗语义**与稳定锚点。"))

        // Canonical MarkdownBlockProjector parity (zero parallel Markdown parser)
        let projected = MarkdownBlockProjector.project(markdown: markdown)
        XCTAssertEqual(entry.blocks, projected.blocks)
        XCTAssertTrue(entry.blocks.contains { block in
            (block.richSpans ?? []).contains { $0.kind == "link" && $0.href == "https://example.com/essay" }
        })

        // EPUBLocatorBridge CFI parity
        let bridge = try XCTUnwrap(entry.epubLocatorBridge)
        XCTAssertEqual(bridge.entries.count, entry.blocks.count)
        for bridgeEntry in bridge.entries {
            XCTAssertTrue(EPUBLocatorBridge.isValidCFI(bridgeEntry.cfi))
            XCTAssertEqual(bridge.locatorID(forCFI: bridgeEntry.cfi), bridgeEntry.locatorID)
        }
    }

    // MARK: - 2. Malicious Zip-Slip, Symlink & Zip-Bomb Real Archives (Fail-Closed)

    func testZipSlipTraversalAndEncodedTraversalEPUBsAreRejectedFailClosed() throws {
        let traversalFiles = makeStandardValidEPUBFiles(extraFiles: [
            ArchiveFileSpec(path: "../escape.xhtml", text: "<html/>")
        ])
        let traversalData = try buildZIPData(files: traversalFiles)
        XCTAssertThrowsError(
            try LocalDocumentParser.parseEPUB(data: traversalData, filename: "zip-slip.epub")
        ) { error in
            guard case FileImportError.unsafeEPUB = error else {
                return XCTFail("Expected FileImportError.unsafeEPUB for ../ zip-slip, got \(error)")
            }
        }

        let encodedTraversalFiles = makeStandardValidEPUBFiles(extraFiles: [
            ArchiveFileSpec(path: "OEBPS/%2e%2e/%2e%2e/escape.xhtml", text: "<html/>")
        ])
        let encodedData = try buildZIPData(files: encodedTraversalFiles)
        XCTAssertThrowsError(
            try LocalDocumentParser.parseEPUB(data: encodedData, filename: "encoded-slip.epub")
        ) { error in
            guard case FileImportError.unsafeEPUB = error else {
                return XCTFail("Expected FileImportError.unsafeEPUB for percent-encoded zip-slip, got \(error)")
            }
        }
    }

    func testSymlinkEntryInsideEPUBIsRejectedFailClosed() throws {
        let symlinkFiles = makeStandardValidEPUBFiles(extraFiles: [
            ArchiveFileSpec(
                path: "OEBPS/symlink.xhtml",
                text: "/etc/passwd",
                type: .symlink,
                compressionMethod: .none
            )
        ])
        let data = try buildZIPData(files: symlinkFiles)
        XCTAssertThrowsError(
            try LocalDocumentParser.parseEPUB(data: data, filename: "symlink.epub")
        ) { error in
            guard case FileImportError.unsafeEPUB = error else {
                return XCTFail("Expected FileImportError.unsafeEPUB for symlink entry, got \(error)")
            }
        }
    }

    func testZipBombHighCompressionRatioArchiveIsRejectedFailClosed() throws {
        // 512 KiB of repeated zeros deflates to < 1 KiB (> 500x ratio)
        let repetitiveZeros = Data(repeating: 0x20, count: 512 * 1024)
        let bombFiles = makeStandardValidEPUBFiles(extraFiles: [
            ArchiveFileSpec(path: "OEBPS/bomb.xhtml", data: repetitiveZeros, compressionMethod: .deflate)
        ])
        let bombData = try buildZIPData(files: bombFiles)

        let tightLimits = EPUBSecurityLimits(
            maxArchiveBytes: 10 * 1024 * 1024,
            maxEntryCount: 200,
            maxSingleEntryUncompressedBytes: 2 * 1024 * 1024,
            maxTextEntryUncompressedBytes: 1 * 1024 * 1024,
            maxTotalUncompressedBytes: 4 * 1024 * 1024,
            maxCompressionRatio: 50.0,
            compressionRatioThresholdBytes: 128 * 1024
        )

        XCTAssertThrowsError(
            try LocalDocumentParser.parseEPUB(data: bombData, filename: "bomb.epub", limits: tightLimits)
        ) { error in
            guard case FileImportError.unsafeEPUB = error else {
                return XCTFail("Expected FileImportError.unsafeEPUB for zip-bomb, got \(error)")
            }
        }
    }

    // MARK: - 3. DRM EPUBs & Corrupt Archives (Fail-Closed)

    func testDRMEPUBsAndCorruptArchivesAreRejectedFailClosed() throws {
        // AES-128-CBC content DRM in encryption.xml
        let aesEncryption = """
        <?xml version="1.0" encoding="UTF-8"?>
        <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container"
                    xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
          <enc:EncryptedData>
            <enc:EncryptionMethod Algorithm="http://www.w3.org/2001/04/xmlenc#aes128-cbc"/>
            <enc:CipherData><enc:CipherReference URI="OEBPS/Text/ch1.xhtml"/></enc:CipherData>
          </enc:EncryptedData>
        </encryption>
        """
        var aesFiles = makeStandardValidEPUBFiles().filter { $0.path != "META-INF/encryption.xml" }
        aesFiles.append(ArchiveFileSpec(path: "META-INF/encryption.xml", text: aesEncryption))
        let aesData = try buildZIPData(files: aesFiles)

        XCTAssertThrowsError(
            try LocalDocumentParser.parseEPUB(data: aesData, filename: "drm-aes.epub")
        ) { error in
            XCTAssertEqual(error as? FileImportError, .drmProtectedEPUB("drm-aes.epub"))
        }

        // Readium LCP license.lcpl
        let lcpData = try buildZIPData(files: makeStandardValidEPUBFiles(extraFiles: [
            ArchiveFileSpec(path: "META-INF/license.lcpl", text: "{\"id\":\"lcp\"}")
        ]))
        XCTAssertThrowsError(
            try LocalDocumentParser.parseEPUB(data: lcpData, filename: "drm-lcp.epub")
        ) { error in
            XCTAssertEqual(error as? FileImportError, .drmProtectedEPUB("drm-lcp.epub"))
        }

        // Corrupt / truncated bytes
        let corruptBytes = Data("not-a-zip-archive-bytes".utf8)
        XCTAssertThrowsError(
            try LocalDocumentParser.parseEPUB(data: corruptBytes, filename: "corrupt.epub")
        ) { error in
            XCTAssertEqual(error as? FileImportError, .invalidEPUB("corrupt.epub"))
        }
    }

    // MARK: - 4. Legacy Non-Strict EPUB 2 HTML Chapter & Local HTML5 (`SwiftSoup` DOM -> `markdown_v1`)

    func testLegacyEPUB2MalformedHTMLChapterFallsBackCleanlyToSwiftSoupDOM() throws {
        let epub2Files: [ArchiveFileSpec] = [
            ArchiveFileSpec(path: "mimetype", text: "application/epub+zip", compressionMethod: .none),
            ArchiveFileSpec(
                path: "META-INF/container.xml",
                text: """
                <?xml version="1.0" encoding="UTF-8"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles><rootfile full-path="content.opf" media-type="application/oebps-package+xml"/></rootfiles>
                </container>
                """
            ),
            ArchiveFileSpec(
                path: "content.opf",
                text: """
                <?xml version="1.0" encoding="UTF-8"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="2.0">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Legacy EPUB 2</dc:title>
                  </metadata>
                  <manifest>
                    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
                    <item id="c1" href="ch1.html" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine toc="ncx"><itemref idref="c1"/></spine>
                </package>
                """
            ),
            ArchiveFileSpec(
                path: "toc.ncx",
                text: """
                <?xml version="1.0" encoding="UTF-8"?>
                <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/">
                  <navMap><navPoint id="n1"><navLabel><text>Part One</text></navLabel><content src="ch1.html"/></navPoint></navMap>
                </ncx>
                """
            ),
            // Intentionally invalid XML (unclosed <meta>, <br>, <hr>, unclosed <p>) — parsed via SwiftSoup DOM
            ArchiveFileSpec(
                path: "ch1.html",
                text: """
                <!DOCTYPE html>
                <html>
                <head><meta charset="utf-8"><title>Ch1</title></head>
                <body>
                  <h1>Legacy Heading</h1>
                  <p>First unclosed paragraph with <b>bold text</b>.<br>Continued line.
                  <hr>
                  <p>Second paragraph recovered cleanly via SwiftSoup HTML5 parser.
                </body>
                </html>
                """
            )
        ]

        let data = try buildZIPData(files: epub2Files)
        let entry = try LocalDocumentParser.parseEPUB(data: data, filename: "legacy-epub2.epub")
        XCTAssertEqual(entry.title, "Legacy EPUB 2")
        XCTAssertTrue(entry.blocks.contains { $0.blockType == "heading" && $0.plainText == "Legacy Heading" })
        XCTAssertTrue(entry.blocks.contains { $0.plainText.contains("SwiftSoup HTML5 parser") })
    }

    func testOfflineLocalHTML5ParsesViaSwiftSoupAndMarkdownBlockProjector() throws {
        let html5 = """
        <!DOCTYPE html>
        <html lang="zh-Hans">
        <head>
          <meta charset="utf-8">
          <meta name="author" content="Margaret Hamilton">
          <title>Offline HTML5 Architecture</title>
          <script>alert('strip me');</script>
        </head>
        <body>
          <h1>Offline HTML5 Architecture</h1>
          <p>Local Zone C HTML files parse <strong>completely offline</strong> via <a href="https://example.org/dom">DOM traversal</a> and ignore <a href="javascript:void(0)">XSS links</a>.<br>中文与 English 混排保持清晰。
          <blockquote><p>Never invent a regex HTML converter.</p></blockquote>
          <pre><code class="language-python">def hello():\n    return "ok"</code></pre>
          <table>
            <thead><tr><th>Format</th><th>Parser</th></tr></thead>
            <tbody><tr><td>EPUB</td><td>ZIPFoundation</td></tr></tbody>
          </table>
        </body>
        </html>
        """

        let entry = LocalDocumentParser.parseHTML(html5, fallbackTitle: "fallback")
        XCTAssertEqual(entry.title, "Offline HTML5 Architecture")
        XCTAssertEqual(entry.author, "Margaret Hamilton")
        XCTAssertEqual(entry.domain, "local.html")

        let markdown = try XCTUnwrap(entry.canonicalMarkdown)
        XCTAssertFalse(markdown.contains("strip me"))
        XCTAssertFalse(markdown.contains("javascript:"))
        XCTAssertTrue(markdown.contains("| Format | Parser |"))
        XCTAssertTrue(markdown.contains("```python"))
        XCTAssertTrue(entry.blocks.contains { $0.blockType == "blockquote" && $0.plainText.contains("Never invent") })
        XCTAssertTrue(entry.blocks.contains { $0.blockType == "code" && $0.plainText.contains("def hello()") })
        XCTAssertTrue(entry.blocks.contains { block in
            (block.richSpans ?? []).contains { $0.kind == "link" && $0.href == "https://example.org/dom" }
        })
    }

    // MARK: - 5. End-to-End Offline FileImportService.importFileAsync & Legacy Compatibility

    func testImportFileAsyncHandlesMissingFileAndValidLocalDocumentsOffline() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-file-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Missing file fails cleanly with FileImportError
        let missingURL = tempDir.appendingPathComponent("missing.html")
        do {
            _ = try await FileImportService.importFileAsync(at: missingURL)
            XCTFail("Expected unreadableFile error for missing file")
        } catch let error as FileImportError {
            XCTAssertEqual(error, .unreadableFile("missing.html"))
        }

        // Valid EPUB on disk
        let epubURL = tempDir.appendingPathComponent("offline-book.epub")
        try buildZIPData(files: makeStandardValidEPUBFiles()).write(to: epubURL)
        let importedEPUB = try await FileImportService.importFileAsync(at: epubURL)
        XCTAssertEqual(importedEPUB.count, 1)
        XCTAssertEqual(importedEPUB[0].domain, "local.epub")

        // Valid local HTML5 on disk
        let htmlURL = tempDir.appendingPathComponent("offline-note.html")
        try Data("<html><head><title>Saved Local Note</title></head><body><p>Stored locally offline.</p></body></html>".utf8)
            .write(to: htmlURL)
        let importedHTML = try await FileImportService.importFileAsync(at: htmlURL)
        XCTAssertEqual(importedHTML.count, 1)
        XCTAssertEqual(importedHTML[0].title, "Saved Local Note")

        // Legacy ImportedLibraryEntry initializer compatibility (pre-#50 callers)
        let legacyEntry = ImportedLibraryEntry(
            title: "Legacy Item",
            domain: "local.text",
            sourceURL: "readerpod://local/txt/legacy-item",
            blocks: [ContentBlock(locatorID: LocatorBuilder.blockLocator(position: 0, plainText: "Hello"), position: 0, blockType: "paragraph", plainText: "Hello")]
        )
        XCTAssertNil(legacyEntry.canonicalMarkdown)
        XCTAssertNil(legacyEntry.epubLocatorBridge)
        XCTAssertNil(legacyEntry.pdfOCRReport)
    }

    @MainActor
    func testOwnerScopedFilesEPUBReopensWithItsPrivateFormat() async throws {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temp) }
        let url = temp.appendingPathComponent("scope-test.epub")
        let data = try buildZIPData(files: makeStandardValidEPUBFiles())
        try data.write(to: url)
        let entries = try await FileImportService.importFileAsync(at: url)
        let entry = try XCTUnwrap(entries.first)

        let db = try ReaderPodDatabase.inMemory()
        let app = ReaderPodAppStore(
            database: db, apiBaseURL: nil, overrideOnboardingCompleted: true,
            spotlightAccountIDProvider: { "fixture-epub-owner-" + temp.lastPathComponent }
        )
        app.isAuthenticated = true
        let owner = try XCTUnwrap(app.localLibraryScope?.owner)
        try db.setShareRecipient(owner)
        let root = try XCTUnwrap(LocalDocumentParser.storedOriginalDirectory())
        let original = try XCTUnwrap(LocalDocumentParser.localOriginalURL(forCanonicalURL: entry.sourceURL, owner: owner))
        defer { try? LocalDocumentOriginal.erase(owner: owner, root: root) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        let summary = app.importParsedEntries(entries)
        XCTAssertEqual(summary.itemsAdded, 1)
        XCTAssertEqual(try Data(contentsOf: original), data)
        let other = try XCTUnwrap(ReadingProjection.ownerKey("fixture-other-epub-owner"))
        let otherOriginal = try LocalDocumentOriginal.url(for: entry.sourceURL, owner: other, root: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: otherOriginal.path))

        let record = try XCTUnwrap(db.scopedLibrary(.account(owner)).rows.first)
        XCTAssertEqual(record.canonicalURL, entry.sourceURL)
        XCTAssertEqual(record.sourceType, SourceType.epub.rawValue)
        XCTAssertEqual(record.accessState, AccessState.authorizedFull.rawValue)
        XCTAssertEqual(record.savedVia, SavedVia.fileImport.rawValue)
        app.reloadFromDatabase()
        XCTAssertEqual(app.items.first?.sourceType, .epub)
        XCTAssertEqual(app.items.first?.accessState, .authorizedFull)
        XCTAssertTrue(EditorialMastheadPolicy.shouldSkipRemoteBrandRegistry(for: "local.epub", sourceType: .epub))
    }

    func testZIPEncryptedTrailingEntryAndMissingVsZeroByteEPUBErrors() throws {
        // Flip Central Directory GPBF bit 0 (0x0001) on the final entry of a real ZIPFoundation archive
        // to simulate a ZIP-encrypted trailing entry where ZIPFoundation's makeIterator() silently stops.
        var zipData = try buildZIPData(files: makeStandardValidEPUBFiles())
        var lastCDHeaderOffset: Int?
        var scan = 0
        while scan + 46 <= zipData.count {
            if zipData[scan] == 0x50 && zipData[scan + 1] == 0x4B && zipData[scan + 2] == 0x01 && zipData[scan + 3] == 0x02 {
                lastCDHeaderOffset = scan
            }
            scan += 1
        }
        let targetCD = try XCTUnwrap(lastCDHeaderOffset)
        zipData[targetCD + 8] |= 0x01 // Set GPBF encryption bit 0

        XCTAssertThrowsError(
            try LocalDocumentParser.parseEPUB(data: zipData, filename: "zip-encrypted-tail.epub")
        ) { error in
            XCTAssertEqual(error as? FileImportError, .drmProtectedEPUB("zip-encrypted-tail.epub"))
        }

        // Missing EPUB reports unreadableFile; 0-byte EPUB reports emptyFile
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-epub-err-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let missingEPUB = tempDir.appendingPathComponent("missing.epub")
        XCTAssertThrowsError(try LocalDocumentParser.parseEPUB(at: missingEPUB)) { error in
            XCTAssertEqual(error as? FileImportError, .unreadableFile("missing.epub"))
        }

        let zeroEPUB = tempDir.appendingPathComponent("zero.epub")
        try Data().write(to: zeroEPUB)
        XCTAssertThrowsError(try LocalDocumentParser.parseEPUB(at: zeroEPUB)) { error in
            XCTAssertEqual(error as? FileImportError, .emptyFile("zero.epub"))
        }
    }
}
