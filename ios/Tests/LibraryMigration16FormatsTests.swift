import Foundation
import ReaderPodCore
@testable import ReaderPod
import UIKit
import XCTest
import ZIPFoundation

final class LibraryMigration16FormatsTests: XCTestCase {

    // MARK: - ZIP Builder Helper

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

    // MARK: - 1. Readwise Reader CSV

    func testFormat01_ReadwiseReaderCSV() throws {
        let csv = """
        URL,Title,Author,Category,Location,Tags,Saved Date,Notes
        https://example.com/swift-concurrency,"Swift Concurrency Deep Dive","Jane Doe",article,later,"['swift', 'ios']",2025-03-10 14:22:10+00:00,"Must read before release"
        https://example.com/archive-essay,"Archived Systems Essay","John Smith",article,archive,"systems, architecture",2025-02-01T10:00:00Z,"Done reading"
        """
        let result = try FileImportService.inspectData(Data(csv.utf8), filename: "readwise_reader_export.csv")

        XCTAssertEqual(result.detectedSource.format, .readwiseReader)
        XCTAssertEqual(result.articlesCount, 2)
        XCTAssertEqual(result.archivedCount, 1)
        XCTAssertEqual(result.tagsCount, 4)

        let first = result.entries[0]
        XCTAssertEqual(first.title, "Swift Concurrency Deep Dive")
        XCTAssertEqual(first.author, "Jane Doe")
        XCTAssertEqual(first.tags, ["swift", "ios"])
        XCTAssertEqual(first.note, "Must read before release")
        XCTAssertFalse(first.isArchived)

        let second = result.entries[1]
        XCTAssertTrue(second.isArchived)
        XCTAssertEqual(second.tags, ["systems", "architecture"])
    }

    // MARK: - 2. Readwise Highlights CSV

    func testFormat02_ReadwiseHighlightsCSV() throws {
        let csv = """
        Highlight,Book Title,Book Author,URL,Note,Location,Tags,Highlighted at
        "Good software disappears into the background.","The Design of Everyday Things","Don Norman","","Core UX principle",412,"design, ux",2025-01-15 09:30:00+00:00
        "Affordances determine how things can be used.","The Design of Everyday Things","Don Norman","","Review for onboarding",520,"design",2025-01-16 10:00:00+00:00
        "Fast feedback loops compound engineering velocity.","Velocity Essay","Ada Lovelace",https://example.com/velocity,"Apply to CI",12,"engineering",2025-02-01 12:00:00+00:00
        """
        let result = try FileImportService.inspectData(Data(csv.utf8), filename: "readwise-data.csv")

        XCTAssertEqual(result.detectedSource.format, .readwiseHighlights)
        XCTAssertEqual(result.articlesCount, 2)
        XCTAssertEqual(result.highlightsCount, 3)

        let book = try XCTUnwrap(result.entries.first { $0.title == "The Design of Everyday Things" })
        XCTAssertEqual(book.author, "Don Norman")
        XCTAssertTrue(book.sourceURL.hasPrefix("readwise://book/"))
        XCTAssertEqual(book.highlights.count, 2)
        XCTAssertEqual(book.highlights[0].noteBody, "Core UX principle")
        XCTAssertEqual(book.highlights[0].location, "412")
        XCTAssertFalse(book.blocks.isEmpty)

        let essay = try XCTUnwrap(result.entries.first { $0.sourceURL == "https://example.com/velocity" })
        XCTAssertEqual(essay.highlights.count, 1)
        XCTAssertEqual(essay.highlights[0].noteBody, "Apply to CI")
    }

    // MARK: - 3. Pocket Export HTML (`ril_export.html`)

    func testFormat03_PocketExportHTML() throws {
        let html = """
        <!DOCTYPE html>
        <html>
        <head><meta http-equiv="Content-Type" content="text/html; charset=UTF-8" /><title>Pocket Export</title></head>
        <body>
          <h1>Unread</h1>
          <ul>
            <li><a href="https://example.com/pocket-unread" time_added="1700000000" tags="swift,apple">Pocket Unread Essay</a></li>
          </ul>
          <h1>Read Archive</h1>
          <ul>
            <li><a href="https://example.com/pocket-archived" time_added="1690000000" tags="history">Pocket Archived Piece</a></li>
          </ul>
        </body>
        </html>
        """
        let result = try FileImportService.inspectData(Data(html.utf8), filename: "ril_export.html")

        XCTAssertEqual(result.detectedSource.format, .pocketHTML)
        XCTAssertEqual(result.articlesCount, 2)
        XCTAssertEqual(result.archivedCount, 1)

        let unread = try XCTUnwrap(result.entries.first { $0.sourceURL == "https://example.com/pocket-unread" })
        XCTAssertFalse(unread.isArchived)
        XCTAssertEqual(unread.tags, ["swift", "apple"])
        XCTAssertNotNil(unread.publishedAt)

        let archived = try XCTUnwrap(result.entries.first { $0.sourceURL == "https://example.com/pocket-archived" })
        XCTAssertTrue(archived.isArchived)
        XCTAssertEqual(archived.tags, ["history"])
    }

    // MARK: - 4. Pocket Export CSV

    func testFormat04_PocketExportCSV() throws {
        let csv = """
        title,url,time_added,tags,status
        "Building Reliable Systems",https://example.com/reliable,1704067200,systems|reliability,unread
        "Old Deep Dive",https://example.com/old-dive,1680000000,engineering,archive
        """
        let result = try FileImportService.inspectData(Data(csv.utf8), filename: "part_000000.csv")

        XCTAssertEqual(result.detectedSource.format, .pocketCSV)
        XCTAssertEqual(result.articlesCount, 2)
        XCTAssertEqual(result.archivedCount, 1)

        XCTAssertFalse(result.entries[0].isArchived)
        XCTAssertEqual(result.entries[0].tags, ["systems", "reliability"])
        XCTAssertTrue(result.entries[1].isArchived)
    }

    // MARK: - 5. Instapaper Export CSV

    func testFormat05_InstapaperExportCSV() throws {
        let csv = """
        URL,Title,Selection,Folder,Timestamp,Tags
        https://example.com/insta-1,"Clean Architecture","Simplicity requires effort.",Unread,1700000000,"[""architecture"",""swift""]"
        https://example.com/insta-2,"Archived Note","",Archive,1695000000,"[]"
        https://example.com/insta-3,"Starred Classic","Great quote",Starred,1699000000,"[]"
        https://example.com/insta-4,"Custom Folder Essay","",AI Research,1701000000,"[]"
        """
        let result = try FileImportService.inspectData(Data(csv.utf8), filename: "instapaper-export.csv")

        XCTAssertEqual(result.detectedSource.format, .instapaperCSV)
        XCTAssertEqual(result.articlesCount, 4)
        XCTAssertEqual(result.highlightsCount, 2)
        XCTAssertEqual(result.archivedCount, 1)

        XCTAssertEqual(result.entries[0].tags, ["architecture", "swift"])
        XCTAssertEqual(result.entries[0].highlights.first?.quotedText, "Simplicity requires effort.")
        XCTAssertTrue(result.entries[1].isArchived)
        XCTAssertTrue(result.entries[2].isStarred)
        XCTAssertFalse(result.entries[2].isArchived)
        XCTAssertTrue(result.entries[3].tags.contains("ai research"))
    }

    // MARK: - 6. Instapaper Export HTML (`<h1>` folders)

    func testFormat06_InstapaperExportHTML() throws {
        let html = """
        <!DOCTYPE html>
        <html>
        <head><title>Instapaper: Export</title></head>
        <body>
          <h1>Unread</h1>
          <ol><li><a href="https://example.com/instapaper-unread">Unread Essay</a></li></ol>
          <h1>Archive</h1>
          <ol><li><a href="https://example.com/instapaper-archive">Archived Essay</a></li></ol>
          <h1>Starred</h1>
          <ol><li><a href="https://example.com/instapaper-starred">Starred Essay</a></li></ol>
          <h1>Systems</h1>
          <ol><li><a href="https://example.com/instapaper-folder">Folder Essay</a></li></ol>
        </body>
        </html>
        """
        let result = try FileImportService.inspectData(Data(html.utf8), filename: "instapaper-export.html")

        XCTAssertEqual(result.detectedSource.format, .instapaperHTML)
        XCTAssertEqual(result.articlesCount, 4)
        XCTAssertEqual(result.archivedCount, 1)

        XCTAssertFalse(result.entries[0].isArchived)
        XCTAssertTrue(result.entries[1].isArchived)
        XCTAssertTrue(result.entries[2].isStarred)
        XCTAssertTrue(result.entries[3].tags.contains("systems"))
    }

    // MARK: - 7. Omnivore JSON & ZIP Export

    func testFormat07_OmnivoreJSONAndZIPWithContentMatching() throws {
        let metadataJSON = """
        [
          {
            "id": "omni-1",
            "slug": "local-first-software",
            "title": "Local-First Software",
            "author": "Martin Kleppmann",
            "url": "https://example.com/local-first",
            "state": "ACTIVE",
            "labels": ["local-first", "crdt"],
            "savedAt": "2024-11-01T12:00:00Z",
            "highlights": [
              {
                "quote": "Your data belongs to you, not a cloud vendor.",
                "annotation": "Key ReaderPod principle",
                "createdAt": "2024-11-02T08:00:00Z"
              }
            ]
          },
          {
            "id": "omni-2",
            "slug": "archived-note",
            "title": "Archived Omnivore Article",
            "url": "https://example.com/omni-archived",
            "state": "ARCHIVED",
            "labels": [{"name": "archive-tag"}],
            "savedAt": "2024-10-01T10:00:00Z"
          },
          {
            "id": "omni-3",
            "slug": "deleted-item",
            "title": "Should Be Skipped",
            "url": "https://example.com/deleted",
            "state": "DELETED",
            "labels": []
          }
        ]
        """

        // Direct JSON inspection
        let jsonResult = try FileImportService.inspectData(Data(metadataJSON.utf8), filename: "metadata_0_to_10.json")
        XCTAssertEqual(jsonResult.detectedSource.format, .omnivore)
        XCTAssertEqual(jsonResult.articlesCount, 2)
        XCTAssertEqual(jsonResult.highlightsCount, 1)
        XCTAssertEqual(jsonResult.archivedCount, 1)
        XCTAssertEqual(jsonResult.entries[0].highlights[0].quotedText, "Your data belongs to you, not a cloud vendor.")
        XCTAssertEqual(jsonResult.entries[0].highlights[0].noteBody, "Key ReaderPod principle")
        XCTAssertTrue(jsonResult.entries[1].isArchived)

        // Full Omnivore ZIP bundle with matched `content/<slug>.html`
        let articleHTML = """
        <!DOCTYPE html>
        <html><head><title>Local-First Software</title></head>
        <body>
          <h1>Local-First Software</h1>
          <p>Local-first apps keep primary data on your own device and sync seamlessly in the background.</p>
        </body></html>
        """
        let zipData = try buildZIPData(files: [
            ArchiveFileSpec(path: "metadata_0_to_10.json", text: metadataJSON),
            ArchiveFileSpec(path: "content/local-first-software.html", text: articleHTML)
        ])
        let zipResult = try FileImportService.inspectData(zipData, filename: "omnivore-export.zip")
        XCTAssertEqual(zipResult.detectedSource.format, .omnivore)
        XCTAssertTrue(zipResult.detectedSource.isFromZIPBundle)
        XCTAssertEqual(zipResult.articlesCount, 2)

        let hydrated = try XCTUnwrap(zipResult.entries.first { $0.sourceURL == "https://example.com/local-first" })
        XCTAssertFalse(hydrated.blocks.isEmpty)
        XCTAssertTrue(hydrated.blocks.contains { $0.plainText.contains("keep primary data on your own device") })
        XCTAssertEqual(hydrated.highlights.count, 1)
    }

    // MARK: - 8. Cubox Export HTML / CSV / JSON

    func testFormat08_CuboxHTMLCSVAndJSON() throws {
        // HTML with `data-tags` & `<dd>` note
        let html = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <TITLE>Cubox Bookmarks</TITLE>
        <H1>Cubox</H1>
        <DL><p>
          <DT><H3>深度阅读</H3>
          <DL><p>
            <DT><A HREF="https://example.com/cubox-1" ADD_DATE="1700000000" data-tags="ai,reading" data-starred="true">Cubox 精选文章</A>
            <DD>非常清晰的系统设计总结
            <DT><A HREF="https://example.com/cubox-2" data-tags="archive-test" data-state="archived">已归档文章</A>
          </DL><p>
        </DL>
        """
        let htmlResult = try FileImportService.inspectData(Data(html.utf8), filename: "cubox-bookmarks.html")
        XCTAssertEqual(htmlResult.detectedSource.format, .cubox)
        XCTAssertEqual(htmlResult.articlesCount, 2)
        XCTAssertEqual(htmlResult.archivedCount, 1)
        XCTAssertTrue(htmlResult.entries[0].tags.contains("ai"))
        XCTAssertTrue(htmlResult.entries[0].tags.contains("深度阅读"))
        XCTAssertTrue(htmlResult.entries[0].isStarred)
        XCTAssertEqual(htmlResult.entries[0].note, "非常清晰的系统设计总结")
        XCTAssertTrue(htmlResult.entries[1].isArchived)

        // CSV (Chinese headers)
        let csv = """
        标题,链接,描述,标签,收藏夹,创建时间
        "深度架构思考",https://example.com/cubox-csv,"核心笔记","swift,架构","归档",2025-02-14T08:00:00Z
        """
        let csvResult = try FileImportService.inspectData(Data(csv.utf8), filename: "cubox.csv")
        XCTAssertEqual(csvResult.detectedSource.format, .cubox)
        XCTAssertEqual(csvResult.articlesCount, 1)
        XCTAssertTrue(csvResult.entries[0].isArchived)
        XCTAssertEqual(csvResult.entries[0].tags, ["swift", "架构"])

        // JSON
        let json = """
        [
          {
            "cuboxId": "cb-101",
            "title": "Cubox JSON Card",
            "target_url": "https://example.com/cubox-json",
            "description": "Saved from Safari",
            "tags": ["ios", "design"],
            "groupName": "Product",
            "isArchived": false,
            "isStarred": true,
            "annotations": [
              {"quote": "Craft is noticed subconsciously.", "note": "Keep this"}
            ]
          }
        ]
        """
        let jsonResult = try FileImportService.inspectData(Data(json.utf8), filename: "cubox-export.json")
        XCTAssertEqual(jsonResult.detectedSource.format, .cubox)
        XCTAssertEqual(jsonResult.articlesCount, 1)
        XCTAssertEqual(jsonResult.highlightsCount, 1)
        XCTAssertTrue(jsonResult.entries[0].isStarred)
        XCTAssertTrue(jsonResult.entries[0].tags.contains("product"))
    }

    // MARK: - 9. Matter Export Markdown & CSV

    func testFormat09_MatterMarkdownAndCSV() throws {
        let md = """
        # Designing Calm Tools

        ## Metadata
        * Author: Maya Lin
        * URL: https://example.com/calm-tools
        * Tags: #design #software
        * Saved: 2025-02-20

        ## Highlights
        * "Calm tools respect the reader's attention and never shout."
          * Note: Benchmark against Apple HIG
        * "Whitespace is an active structural element."
        """
        let mdResult = try FileImportService.inspectData(Data(md.utf8), filename: "designing-calm-tools.md")
        XCTAssertEqual(mdResult.detectedSource.format, .matter)
        XCTAssertEqual(mdResult.articlesCount, 1)
        XCTAssertEqual(mdResult.highlightsCount, 2)
        let entry = mdResult.entries[0]
        XCTAssertEqual(entry.title, "Designing Calm Tools")
        XCTAssertEqual(entry.author, "Maya Lin")
        XCTAssertEqual(entry.sourceURL, "https://example.com/calm-tools")
        XCTAssertTrue(entry.tags.contains("design"))
        XCTAssertTrue(entry.tags.contains("software"))
        XCTAssertEqual(entry.highlights[0].quotedText, "Calm tools respect the reader's attention and never shout.")
        XCTAssertEqual(entry.highlights[0].noteBody, "Benchmark against Apple HIG")

        // Matter CSV
        let csv = """
        Article Title,Article URL,Author,Publication,Tags,Highlight,Note,Queue_Status
        "Systems Thinking",https://example.com/matter-csv,"Donella Meadows","Sustainability","systems,thinking","Feedback loops stabilize or amplify change.","Key insight",archive
        """
        let csvResult = try FileImportService.inspectData(Data(csv.utf8), filename: "matter-export.csv")
        XCTAssertEqual(csvResult.detectedSource.format, .matter)
        XCTAssertEqual(csvResult.articlesCount, 1)
        XCTAssertEqual(csvResult.highlightsCount, 1)
        XCTAssertTrue(csvResult.entries[0].isArchived)
    }

    // MARK: - 10. Raindrop.io Export CSV & HTML

    func testFormat10_RaindropCSVAndHTML() throws {
        let csv = """
        id,title,note,excerpt,url,tags,created,highlights,folder,favorite
        1001,"Swift Evolution","Important proposal","Typed throws design",https://example.com/swift-evo,"swift, lang",2025-01-20T12:00:00Z,"Typed throws improve ergonomic error handling.\nZero-cost ABI guarantees.","Engineering/Apple",true
        """
        let csvResult = try FileImportService.inspectData(Data(csv.utf8), filename: "raindrop-export.csv")
        XCTAssertEqual(csvResult.detectedSource.format, .raindrop)
        XCTAssertEqual(csvResult.articlesCount, 1)
        XCTAssertEqual(csvResult.highlightsCount, 2)
        XCTAssertTrue(csvResult.entries[0].isStarred)
        XCTAssertTrue(csvResult.entries[0].tags.contains("engineering"))
        XCTAssertTrue(csvResult.entries[0].tags.contains("apple"))
        XCTAssertEqual(csvResult.entries[0].note, "Important proposal")

        let html = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <TITLE>Raindrop.io Bookmarks</TITLE>
        <DL><p>
          <DT><H3>Design Systems</H3>
          <DL><p>
            <DT><A HREF="https://example.com/raindrop-html" ADD_DATE="1700000000" TAGS="hig,typography" data-important="true">Apple Typography Guide</A>
            <DD>Optical sizing notes
          </DL><p>
        </DL>
        """
        let htmlResult = try FileImportService.inspectData(Data(html.utf8), filename: "raindrop.html")
        XCTAssertEqual(htmlResult.detectedSource.format, .raindrop)
        XCTAssertEqual(htmlResult.articlesCount, 1)
        XCTAssertTrue(htmlResult.entries[0].isStarred)
        XCTAssertTrue(htmlResult.entries[0].tags.contains("design systems"))
        XCTAssertEqual(htmlResult.entries[0].note, "Optical sizing notes")
    }

    // MARK: - 11. Wallabag JSON

    func testFormat11_WallabagJSON() throws {
        let json = """
        [
          {
            "url": "https://example.com/wallabag-1",
            "title": "Self-Hosted Reading",
            "published_by": ["Claire Martin"],
            "tags": [{"id": 1, "label": "self-hosted", "slug": "self-hosted"}, {"id": 2, "label": "rss"}],
            "is_archived": 1,
            "is_starred": 1,
            "created_at": "2024-12-01T10:15:00+00:00",
            "annotations": [
              {
                "quote": "Own your archive for decades.",
                "text": "Exactly why data portability matters",
                "created_at": "2024-12-02T11:00:00+00:00"
              }
            ]
          }
        ]
        """
        let result = try FileImportService.inspectData(Data(json.utf8), filename: "wallabag-export.json")
        XCTAssertEqual(result.detectedSource.format, .wallabag)
        XCTAssertEqual(result.articlesCount, 1)
        XCTAssertEqual(result.highlightsCount, 1)
        XCTAssertEqual(result.archivedCount, 1)

        let item = result.entries[0]
        XCTAssertEqual(item.author, "Claire Martin")
        XCTAssertEqual(item.tags, ["self-hosted", "rss"])
        XCTAssertTrue(item.isArchived)
        XCTAssertTrue(item.isStarred)
        // Verify Wallabag's `quote` = highlight text and `text` = user's note (never swapped!)
        XCTAssertEqual(item.highlights[0].quotedText, "Own your archive for decades.")
        XCTAssertEqual(item.highlights[0].noteBody, "Exactly why data portability matters")
    }

    // MARK: - 12. GoodLinks JSON

    func testFormat12_GoodLinksJSON() throws {
        let json = """
        [
          {
            "url": "https://example.com/goodlinks-read",
            "title": "Native iOS Craft",
            "summary": "Why SwiftUI + TextKit 2 feels effortless",
            "tags": ["ios", "craft"],
            "starred": true,
            "addedAt": 1700000000,
            "readAt": 1700100000
          },
          {
            "url": "https://example.com/goodlinks-unread",
            "title": "Unread Queue Article",
            "summary": "To read this weekend",
            "tags": ["weekend"],
            "starred": false,
            "addedAt": 1700200000,
            "readAt": 0
          }
        ]
        """
        let result = try FileImportService.inspectData(Data(json.utf8), filename: "goodlinks-export.json")
        XCTAssertEqual(result.detectedSource.format, .goodLinks)
        XCTAssertEqual(result.articlesCount, 2)
        XCTAssertEqual(result.archivedCount, 1)

        XCTAssertTrue(result.entries[0].isArchived)
        XCTAssertTrue(result.entries[0].isStarred)
        XCTAssertEqual(result.entries[0].note, "Why SwiftUI + TextKit 2 feels effortless")
        XCTAssertFalse(result.entries[1].isArchived)
    }

    // MARK: - 13. Pinboard JSON & Browser Netscape Bookmarks HTML (Chrome / Safari / Firefox / Arc)

    func testFormat13_PinboardJSONAndBrowserBookmarksHTML() throws {
        let pinboardJSON = """
        [
          {
            "href": "https://example.com/pinboard-1",
            "description": "Minimalist Web Design",
            "extended": "Great reference for typography spacing",
            "tags": "design typography minimalism",
            "time": "2024-09-12T18:30:00Z",
            "toread": "yes",
            "shared": "yes"
          },
          {
            "href": "https://example.com/pinboard-2",
            "description": "Finished Reference",
            "extended": "Already read",
            "tags": "reference",
            "time": "2024-08-01T12:00:00Z",
            "toread": "no"
          }
        ]
        """
        let pinboardResult = try FileImportService.inspectData(Data(pinboardJSON.utf8), filename: "pinboard_export.json")
        XCTAssertEqual(pinboardResult.detectedSource.format, .pinboard)
        XCTAssertEqual(pinboardResult.articlesCount, 2)
        XCTAssertEqual(pinboardResult.archivedCount, 1)

        XCTAssertEqual(pinboardResult.entries[0].title, "Minimalist Web Design")
        XCTAssertEqual(pinboardResult.entries[0].note, "Great reference for typography spacing")
        XCTAssertEqual(pinboardResult.entries[0].tags, ["design", "typography", "minimalism"])
        XCTAssertFalse(pinboardResult.entries[0].isArchived)
        XCTAssertTrue(pinboardResult.entries[1].isArchived)

        // Chrome/Safari/Firefox/Arc Netscape Bookmark HTML with nested folders
        let netscapeHTML = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <TITLE>Bookmarks</TITLE>
        <H1>Bookmarks</H1>
        <DL><p>
          <DT><H3>Bookmarks Bar</H3>
          <DL><p>
            <DT><H3>Engineering</H3>
            <DL><p>
              <DT><H3>Swift</H3>
              <DL><p>
                <DT><A HREF="https://example.com/swift-org" ADD_DATE="1700000000">Swift.org Evolution</A>
                <DD>Official language evolution proposals
              </DL><p>
            </DL><p>
          </DL><p>
        </DL>
        """
        let browserResult = try FileImportService.inspectData(Data(netscapeHTML.utf8), filename: "chrome_bookmarks.html")
        XCTAssertEqual(browserResult.detectedSource.format, .browserBookmarks)
        XCTAssertEqual(browserResult.articlesCount, 1)
        let bm = browserResult.entries[0]
        XCTAssertEqual(bm.title, "Swift.org Evolution")
        XCTAssertEqual(bm.note, "Official language evolution proposals")
        XCTAssertTrue(bm.tags.contains("engineering"))
        XCTAssertTrue(bm.tags.contains("swift"))
        XCTAssertFalse(bm.tags.contains("bookmarks bar"))
    }

    // MARK: - 14. Kindle `My Clippings.txt` (English + Chinese Locales + Notes)

    func testFormat14_KindleClippingsEnglishAndChineseWithNotes() throws {
        let clippings = """
        \u{FEFF}Designing Data-Intensive Applications (Martin Kleppmann)
        - Your Highlight on Location 1024-1030 | Added on Sunday, March 10, 2024 8:15:00 PM

        Reliability means continuing to work correctly even when things go wrong.
        ==========
        Designing Data-Intensive Applications (Martin Kleppmann)
        - Your Note on Location 1030 | Added on Sunday, March 10, 2024 8:16:12 PM

        Foundational definition for offline sync.
        ==========
        置身事内：中国政府与经济发展 (兰小欢)
        - 您在位置 #412-418的标注 | 添加于 2024年3月15日星期五 下午8:30:12

        理解现实世界比套用抽象理论更重要。
        ==========
        置身事内：中国政府与经济发展 (兰小欢)
        - 您在位置 #418 的笔记 | 添加于 2024年3月15日星期五 下午8:31:00

        第四章核心观点。
        ==========
        """
        let result = try FileImportService.inspectData(Data(clippings.utf8), filename: "My Clippings.txt")

        XCTAssertEqual(result.detectedSource.format, .kindleClippings)
        XCTAssertEqual(result.articlesCount, 2)
        XCTAssertEqual(result.highlightsCount, 2)

        let enBook = try XCTUnwrap(result.entries.first { $0.title == "Designing Data-Intensive Applications" })
        XCTAssertEqual(enBook.author, "Martin Kleppmann")
        XCTAssertEqual(enBook.highlights.count, 1)
        XCTAssertEqual(enBook.highlights[0].quotedText, "Reliability means continuing to work correctly even when things go wrong.")
        XCTAssertEqual(enBook.highlights[0].noteBody, "Foundational definition for offline sync.")
        XCTAssertEqual(enBook.highlights[0].location, "Location 1024-1030")
        XCTAssertNotNil(enBook.highlights[0].createdAt)

        let zhBook = try XCTUnwrap(result.entries.first { $0.title == "置身事内：中国政府与经济发展" })
        XCTAssertEqual(zhBook.author, "兰小欢")
        XCTAssertEqual(zhBook.highlights.count, 1)
        XCTAssertEqual(zhBook.highlights[0].quotedText, "理解现实世界比套用抽象理论更重要。")
        XCTAssertEqual(zhBook.highlights[0].noteBody, "第四章核心观点。")
        XCTAssertEqual(zhBook.highlights[0].location, "位置 #412-418")
        XCTAssertNotNil(zhBook.highlights[0].createdAt)

        // Verify pure Chinese `您在位置` file alone is accurately detected as Kindle Clippings
        let zhOnly = """
        原则 (瑞·达利欧)
        - 您在位置 #88-92的标注 | 添加于 2024年6月1日星期六 上午9:05:00

        痛苦加反思等于进步。
        ==========
        """
        XCTAssertTrue(KindleClippingsParser.isKindleClippings(zhOnly))
        let zhOnlyResult = try FileImportService.inspectData(Data(zhOnly.utf8), filename: "My Clippings.txt")
        XCTAssertEqual(zhOnlyResult.detectedSource.format, .kindleClippings)
        XCTAssertEqual(zhOnlyResult.highlightsCount, 1)
    }

    // MARK: - 15. OPML 1.0 / 2.0 (Nested Folders + `category` + RSSHub URLs)

    func testFormat15_OPMLNestedFoldersCategoriesAndRssHub() throws {
        let opml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0">
          <head><title>Folo &amp; Reeder Subscriptions</title></head>
          <body>
            <outline text="Tech" title="Tech">
              <outline text="Apple" title="Apple">
                <outline type="rss" text="Daring Fireball" title="Daring Fireball" xmlUrl="https://daringfireball.net/feeds/main" htmlUrl="https://daringfireball.net" category="/Apple/Commentary"/>
              </outline>
              <outline type="rss" text="SSPAI RSSHub" title="SSPAI RSSHub" xmlUrl="rsshub://sspai/matrix" htmlUrl="https://sspai.com"/>
            </outline>
            <outline type="rss" text="Stratechery" xmlUrl="https://stratechery.com/feed/" category="Strategy,Tech"/>
          </body>
        </opml>
        """
        let result = try FileImportService.inspectData(Data(opml.utf8), filename: "subscriptions.opml")

        XCTAssertEqual(result.detectedSource.format, .opml)
        XCTAssertEqual(result.feedsCount, 3)
        XCTAssertEqual(result.articlesCount, 0)

        let df = try XCTUnwrap(result.entries.first { $0.title == "Daring Fireball" })
        XCTAssertTrue(df.isFeedSubscription)
        XCTAssertTrue(df.tags.contains("tech"))
        XCTAssertTrue(df.tags.contains("apple"))
        XCTAssertTrue(df.tags.contains("commentary"))

        let rssHub = try XCTUnwrap(result.entries.first { $0.title == "SSPAI RSSHub" })
        XCTAssertTrue(rssHub.isFeedSubscription)
        XCTAssertEqual(rssHub.sourceURL, "rsshub://sspai/matrix")
        XCTAssertEqual(rssHub.domain, "sspai.com")
        XCTAssertTrue(rssHub.tags.contains("rsshub"))

        let strat = try XCTUnwrap(result.entries.first { $0.title == "Stratechery" })
        XCTAssertTrue(strat.tags.contains("strategy"))
    }

    // MARK: - 16. Markdown Frontmatter, Plain-Text URL List, Generic JSON & ZIP Bundle Auto-Extraction

    func testFormat16_MarkdownFrontmatterPlainTextURLListGenericJSONAndZIPBundle() throws {
        // 16a. Markdown with YAML Frontmatter
        let mdWithFrontmatter = """
        ---
        title: "Offline Knowledge Architecture"
        author: "Alex Rivera"
        url: https://example.com/offline-arch
        tags:
          - local-first
          - swift
        date: 2025-03-01
        archived: true
        ---

        # Offline Knowledge Architecture

        Primary reading artifacts stay **durable** and portable via `markdown_v1`.
        """
        let mdResult = try FileImportService.inspectData(Data(mdWithFrontmatter.utf8), filename: "note.md")
        XCTAssertEqual(mdResult.detectedSource.format, .markdownDocument)
        XCTAssertEqual(mdResult.articlesCount, 1)
        XCTAssertEqual(mdResult.entries[0].title, "Offline Knowledge Architecture")
        XCTAssertEqual(mdResult.entries[0].author, "Alex Rivera")
        XCTAssertEqual(mdResult.entries[0].sourceURL, "https://example.com/offline-arch")
        XCTAssertTrue(mdResult.entries[0].tags.contains("local-first"))
        XCTAssertTrue(mdResult.entries[0].tags.contains("swift"))
        XCTAssertTrue(mdResult.entries[0].isArchived)
        XCTAssertFalse(mdResult.entries[0].blocks.isEmpty)
        XCTAssertFalse(mdResult.entries[0].canonicalMarkdown?.contains("local-first") ?? true)

        // 16b. Plain-Text URL List
        let urlList = """
        # Reading list to import
        https://example.com/first-essay
        Second Great Essay - https://example.com/second-essay
        - [Third Markdown Link](https://example.com/third-essay)
        """
        let urlResult = try FileImportService.inspectData(Data(urlList.utf8), filename: "reading-list.txt")
        XCTAssertEqual(urlResult.detectedSource.format, .urlList)
        XCTAssertEqual(urlResult.articlesCount, 3)
        XCTAssertEqual(urlResult.entries[1].title, "Second Great Essay")
        XCTAssertEqual(urlResult.entries[2].title, "Third Markdown Link")

        // 16c. Generic JSON
        let genericJSON = """
        {
          "items": [
            {"url": "https://example.com/gen-1", "title": "Generic Article", "tags": ["reading"], "archived": true}
          ]
        }
        """
        let genericResult = try FileImportService.inspectData(Data(genericJSON.utf8), filename: "bookmarks.json")
        XCTAssertEqual(genericResult.detectedSource.format, .genericJSON)
        XCTAssertEqual(genericResult.articlesCount, 1)
        XCTAssertTrue(genericResult.entries[0].isArchived)

        // 16d. Multi-part Pocket CSV ZIP bundle (with macOS __MACOSX junk safely ignored + cross-file deduplication)
        let part0 = """
        title,url,time_added,tags,status
        "First Essay",https://example.com/shared-url?utm_source=pocket,1700000000,swift,unread
        """
        let part1 = """
        title,url,time_added,tags,status
        "First Essay",https://example.com/shared-url,1700000100,ios,archive
        "Second Essay",https://example.com/part2-only,1700000200,reading,unread
        """
        let pocketZIP = try buildZIPData(files: [
            ArchiveFileSpec(path: "__MACOSX/._part_000000.csv", text: "junk"),
            ArchiveFileSpec(path: "pocket/part_000000.csv", text: part0),
            ArchiveFileSpec(path: "pocket/part_000001.csv", text: part1)
        ])
        let zipResult = try FileImportService.inspectData(pocketZIP, filename: "pocket-export.zip")
        XCTAssertEqual(zipResult.detectedSource.format, .pocketCSV)
        XCTAssertTrue(zipResult.detectedSource.isFromZIPBundle)
        XCTAssertEqual(zipResult.articlesCount, 2)
        let mergedFirst = try XCTUnwrap(zipResult.entries.first { $0.sourceURL.contains("shared-url") })
        XCTAssertEqual(Set(mergedFirst.tags), Set(["swift", "ios"]))
        XCTAssertTrue(mergedFirst.isArchived)

        // 16e. PDF inside a ZIP archive (in-memory PDFKit extraction)
        let pdfRenderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 300, height: 200))
        let pdfData = pdfRenderer.pdfData { context in
            context.beginPage()
            let text = "ReaderPod Offline PDF Migration Verification Document with selectable native text layer."
            let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 14)]
            text.draw(in: CGRect(x: 20, y: 20, width: 260, height: 160), withAttributes: attrs)
        }
        let pdfZIP = try buildZIPData(files: [
            ArchiveFileSpec(path: "docs/research-paper.pdf", data: pdfData, compressionMethod: .deflate)
        ])
        let pdfZIPResult = try FileImportService.inspectData(pdfZIP, filename: "papers.zip")
        XCTAssertEqual(pdfZIPResult.detectedSource.format, .pdfDocument)
        XCTAssertTrue(pdfZIPResult.detectedSource.isFromZIPBundle)
        XCTAssertEqual(pdfZIPResult.articlesCount, 1)
        XCTAssertEqual(pdfZIPResult.entries[0].domain, "local.pdf")
        XCTAssertTrue(pdfZIPResult.entries[0].blocks.contains { $0.plainText.contains("Migration Verification Document") })
    }

    // MARK: - 17. ZIP Security Hardening (Zip-Slip, Symlink, Zip-Bomb, Encrypted Entries Fail-Closed)

    func testZIPArchiveSecurityEnforcesFailClosedCaps() throws {
        // Path traversal (`../`)
        let slipZIP = try buildZIPData(files: [
            ArchiveFileSpec(path: "../evil.csv", text: "title,url\nA,https://example.com/a\n")
        ])
        XCTAssertThrowsError(try FileImportService.inspectData(slipZIP, filename: "slip.zip")) { error in
            guard case FileImportError.unsafeArchive = error else {
                return XCTFail("Expected FileImportError.unsafeArchive for ../ zip-slip, got \(error)")
            }
        }

        // Percent-encoded path traversal (`%2e%2e`)
        let encodedSlipZIP = try buildZIPData(files: [
            ArchiveFileSpec(path: "export/%2e%2e/%2e%2e/escape.csv", text: "title,url\nA,https://example.com/a\n")
        ])
        XCTAssertThrowsError(try FileImportService.inspectData(encodedSlipZIP, filename: "encoded-slip.zip")) { error in
            guard case FileImportError.unsafeArchive = error else {
                return XCTFail("Expected FileImportError.unsafeArchive for encoded zip-slip, got \(error)")
            }
        }

        // Symlink entry
        let symlinkZIP = try buildZIPData(files: [
            ArchiveFileSpec(path: "export/link.csv", text: "/etc/passwd", type: .symlink, compressionMethod: .none)
        ])
        XCTAssertThrowsError(try FileImportService.inspectData(symlinkZIP, filename: "symlink.zip")) { error in
            guard case FileImportError.unsafeArchive = error else {
                return XCTFail("Expected FileImportError.unsafeArchive for symlink, got \(error)")
            }
        }

        // High-compression zip bomb
        let repetitiveSpaces = Data(repeating: 0x20, count: 512 * 1024)
        let bombZIP = try buildZIPData(files: [
            ArchiveFileSpec(path: "export/bomb.csv", data: repetitiveSpaces, compressionMethod: .deflate)
        ])
        let tightLimits = EPUBSecurityLimits(
            maxArchiveBytes: 10 * 1024 * 1024,
            maxEntryCount: 200,
            maxSingleEntryUncompressedBytes: 2 * 1024 * 1024,
            maxTextEntryUncompressedBytes: 1 * 1024 * 1024,
            maxTotalUncompressedBytes: 4 * 1024 * 1024,
            maxCompressionRatio: 50.0,
            compressionRatioThresholdBytes: 128 * 1024
        )
        XCTAssertThrowsError(try FileImportService.inspectData(bombZIP, filename: "bomb.zip", archiveLimits: tightLimits)) { error in
            guard case FileImportError.unsafeArchive = error else {
                return XCTFail("Expected FileImportError.unsafeArchive for zip-bomb, got \(error)")
            }
        }

        // Encrypted ZIP entry (Central Directory GPBF bit 0)
        var encryptedZIP = try buildZIPData(files: [
            ArchiveFileSpec(path: "export/links.csv", text: "title,url\nA,https://example.com/a\n")
        ])
        var cdOffset: Int?
        var scan = 0
        while scan + 46 <= encryptedZIP.count {
            if encryptedZIP[scan] == 0x50 && encryptedZIP[scan + 1] == 0x4B && encryptedZIP[scan + 2] == 0x01 && encryptedZIP[scan + 3] == 0x02 {
                cdOffset = scan
                break
            }
            scan += 1
        }
        let targetCD = try XCTUnwrap(cdOffset)
        encryptedZIP[targetCD + 8] |= 0x01
        XCTAssertThrowsError(try FileImportService.inspectData(encryptedZIP, filename: "encrypted.zip")) { error in
            XCTAssertEqual(error as? FileImportError, .encryptedArchive("encrypted.zip"))
        }
    }

    // MARK: - 18. Store Preview Deduplication, Archived Preservation & Commit Flow

    @MainActor
    func testStorePreviewDeduplicationAndStatePreservingCommit() async throws {
        let store = ReaderPodAppStore(
            database: try ReaderPodDatabase.inMemory(),
            seedItems: [],
            subscriptions: [],
            apiBaseURL: nil
        )

        // Seed an already-archived local item and an existing feed subscription in store
        let archivedExisting = LibraryItemViewModel(
            id: UUID().uuidString,
            articleID: UUID().uuidString,
            sourceType: .web,
            canonicalURL: "https://example.com/already-archived",
            sourceDomain: "example.com",
            title: "Already Archived Article",
            authors: ["Author One"],
            summary: "Existing summary",
            state: .archive,
            queueOrder: 100,
            isPinned: false,
            isFavorite: false,
            tags: ["existing"],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 3,
            publishedAt: Date(),
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 1.0,
            blocks: [
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: 0, plainText: "Body text"),
                    position: 0,
                    blockType: "paragraph",
                    plainText: "Body text"
                )
            ],
            transcriptMetadata: nil,
            transcriptSegments: []
        )
        store.items.insert(archivedExisting, at: 0)

        let existingFeed = FeedSubscriptionItem(
            id: UUID().uuidString,
            feedURL: "https://example.com/feed.xml",
            title: "Existing Feed",
            siteDomain: "example.com"
        )
        store.subscriptions.append(existingFeed)

        // Build an inspected mixed payload containing:
        // 1) Duplicate URL (with tracking query param, new tag, and 1 new highlight)
        // 2) Brand-new archived local item (with starred = true + 1 highlight)
        // 3) Duplicate OPML feed + 1 brand-new OPML feed
        let dupEntry = ImportedLibraryEntry(
            title: "Already Archived Article",
            domain: "example.com",
            sourceURL: "https://example.com/already-archived?utm_source=pocket",
            tags: ["imported-tag"],
            note: "Merged note",
            blocks: [],
            highlights: [ImportedHighlight(quotedText: "Fresh highlight on duplicate", noteBody: "Nice")],
            isArchived: false,
            isStarred: true
        )
        let newArchivedEntry = ImportedLibraryEntry(
            title: "Imported Archived Book",
            author: "Ada",
            domain: "readwise.io",
            sourceURL: "readwise://book/imported-archived-book",
            tags: ["readwise", "classics"],
            note: "Finished book",
            blocks: [
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: 0, plainText: "Chapter 1"),
                    position: 0,
                    blockType: "paragraph",
                    plainText: "Chapter 1"
                )
            ],
            highlights: [ImportedHighlight(quotedText: "Timeless quote", noteBody: "Remember")],
            isArchived: true,
            isStarred: true
        )
        let dupFeedEntry = ImportedLibraryEntry(
            title: "Existing Feed",
            domain: "example.com",
            sourceURL: "https://example.com/feed.xml",
            tags: ["opml", "feed"],
            isFeedSubscription: true
        )
        let newFeedEntry = ImportedLibraryEntry(
            title: "Brand New Feed",
            domain: "swift.org",
            sourceURL: "https://swift.org/atom.xml",
            tags: ["opml", "feed", "swift"],
            isFeedSubscription: true
        )

        let entries = [dupEntry, newArchivedEntry, dupFeedEntry, newFeedEntry]
        let detected = DetectedImportSource.make(format: .zipBundle, fileName: "migration.zip", entries: entries, isFromZIPBundle: true)
        let inspection = FileImportInspectionResult(detectedSource: detected, entries: entries)
        let preview = store.buildFileImportPreview(from: inspection, sourceURL: URL(fileURLWithPath: "/tmp/migration.zip"))

        // Verify Pre-Import Preview counts match exact deduplication semantics
        XCTAssertEqual(preview.articlesCount, 2)
        XCTAssertEqual(preview.highlightsCount, 2)
        XCTAssertEqual(preview.feedsCount, 2)
        XCTAssertEqual(preview.duplicateCount, 2)
        XCTAssertEqual(preview.newArticlesCount, 1)
        XCTAssertEqual(preview.newFeedsCount, 1)
        XCTAssertEqual(preview.newHighlightsCount, 2)
        XCTAssertTrue(preview.hasNewContent)

        // Commit and verify state preservation
        let summary = try await store.commitImportPreview(preview)
        XCTAssertEqual(summary.itemsAdded, 1)
        XCTAssertEqual(summary.feedsAdded, 1)
        XCTAssertEqual(summary.highlightsAdded, 2)
        XCTAssertEqual(summary.duplicatesSkipped, 2)

        // Existing archived item must STAY archived (never clobbered back to Queue), while merging tags/note/star/highlight
        let updatedExisting = try XCTUnwrap(store.items.first { $0.id == archivedExisting.id })
        XCTAssertEqual(updatedExisting.state, .archive)
        XCTAssertTrue(updatedExisting.tags.contains("existing"))
        XCTAssertTrue(updatedExisting.tags.contains("imported-tag"))
        XCTAssertEqual(updatedExisting.note, "Merged note")
        XCTAssertTrue(updatedExisting.isFavorite)

        // Newly imported archived item must preserve `.archive` and `isFavorite == true`
        let importedNew = try XCTUnwrap(store.items.first { $0.canonicalURL == "readwise://book/imported-archived-book" })
        XCTAssertEqual(importedNew.state, .archive)
        XCTAssertTrue(importedNew.isFavorite)
        XCTAssertEqual(importedNew.tags, ["readwise", "classics"])

        // Re-previewing the exact same inspection now reports 0 new content and 4 duplicates
        let secondPreview = store.buildFileImportPreview(from: inspection, sourceURL: URL(fileURLWithPath: "/tmp/migration.zip"))
        XCTAssertEqual(secondPreview.duplicateCount, 4)
        XCTAssertEqual(secondPreview.newArticlesCount, 0)
        XCTAssertEqual(secondPreview.newFeedsCount, 0)
        XCTAssertEqual(secondPreview.newHighlightsCount, 0)
        XCTAssertFalse(secondPreview.hasNewContent)
    }

    // MARK: - 19. Supported Apps Catalog Completeness & Search

    func testSupportedImportCatalogCovers16PlusAppsAndFiltersCleanly() {
        let catalog = SupportedImportAppEntry.catalog
        XCTAssertGreaterThanOrEqual(catalog.count, 16)
        XCTAssertEqual(Set(catalog.map(\.id)).count, catalog.count, "Every supported import app entry must have a unique ID")

        let populatedCategories = Set(catalog.map(\.category))
        for category in SupportedImportCategory.allCases {
            XCTAssertTrue(
                populatedCategories.contains(category),
                "Every SupportedImportCategory (\(category)) must be populated in the catalog"
            )
        }

        // Empty / whitespace queries return the complete catalog.
        XCTAssertEqual(catalog.filter { $0.matches(query: "") }.count, catalog.count)
        XCTAssertEqual(catalog.filter { $0.matches(query: "   ") }.count, catalog.count)

        // Search narrows results accurately, stays case-insensitive, and supports localized CJK keywords.
        let omnivoreMatches = Set(catalog.filter { $0.matches(query: "omnivore") }.map(\.id))
        let upperOmnivoreMatches = Set(catalog.filter { $0.matches(query: "OMNIVORE") }.map(\.id))
        XCTAssertEqual(omnivoreMatches, upperOmnivoreMatches, "Catalog search must be case-insensitive")
        XCTAssertTrue(omnivoreMatches.isSuperset(of: ["omnivore", "zip-bundle"]))
        XCTAssertFalse(omnivoreMatches.contains("kindle-clippings"))
        XCTAssertLessThan(omnivoreMatches.count, catalog.count)

        let opmlMatches = Set(catalog.filter { $0.matches(query: "folo") }.map(\.id))
        XCTAssertTrue(opmlMatches.contains("opml"))
        XCTAssertLessThan(opmlMatches.count, catalog.count)

        let cuboxMatches = Set(catalog.filter { $0.matches(query: "收藏夹") }.map(\.id))
        XCTAssertTrue(cuboxMatches.contains("cubox"))
        XCTAssertLessThan(cuboxMatches.count, catalog.count)
    }
}
