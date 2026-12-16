import Foundation
import ReaderPodCore

extension ReaderPodAppStore {
    /// Identity is the exact saved item and annotation, never a matching
    /// article URL or nearby selection. V1 offsets have no encoding proof.
    nonisolated static func projectLibraryAnnotations(
        local: [ReaderAnnotation], items: [LibraryItemViewModel],
        previous: LibraryReplica?, new: LibraryReplica,
        pending: [LibraryAnchorDraft] = [], accepted: Set<String> = []
    ) -> [ReaderAnnotation] {
        let library = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func projected(_ source: LibraryReplica) -> [String: ReaderAnnotation] {
            var result = [String: ReaderAnnotation]()
            var consumed = Set<String>()
            let links = Dictionary(grouping: source.notes.values, by: \.highlight_id)
            for row in source.highlights.values {
                guard let article = source.items[row.library_item_id]?.article,
                      article.id == row.article_id, row.deleted_at == nil else { continue }
                let notes = (links[row.id] ?? []).filter { $0.library_item_id == row.library_item_id }
                    .sorted { ($0.created_at, $0.id) < ($1.created_at, $1.id) }
                let rich = row.anchor_version == 2
                let track = rich ? row.track.flatMap(HighlightTrack.init(rawValue:)) ?? .original
                    : (row.view_mode == "translated" ? HighlightTrack.translation : .original)
                if let note = notes.first { consumed.insert(note.id) }
                let updated = row.clientUpdatedAt ?? row.updated_at
                result[row.id.lowercased()] = ReaderAnnotation(
                    id: row.id, itemID: row.library_item_id, articleID: row.article_id,
                    articleTitle: article.title, sourceDomain: article.sourceDomain, locatorID: row.locator_id,
                    utf16Start: rich ? row.start_utf16 : nil, utf16Length: rich ? row.length_utf16 : nil,
                    quotedText: row.quoted_text, prefixContext: rich ? row.prefix_context : nil,
                    suffixContext: rich ? row.suffix_context : nil, track: track,
                    isLegacyTrackInferred: rich ? row.is_legacy_track_inferred == true
                        : (row.view_mode == nil || row.view_mode == "bilingual"),
                    contentVersion: row.content_version ?? article.contentVersion,
                    presentationStyle: row.presentation_style.flatMap(HighlightPresentationStyle.init(rawValue:)) ?? .highlight,
                    noteBody: notes.first?.body ?? "", color: HighlightColor(rawValue: row.color) ?? .yellow,
                    viewLanguage: row.view_language ?? article.detectedLanguage, createdAt: row.clientCreatedAt ?? row.created_at,
                    updatedAt: rich ? updated : max(notes.first?.updated_at ?? updated, updated)
                )
            }
            // Multiple notes on a single highlight remain distinct. Never
            // concatenate them into a draft that could overwrite several IDs.
            for note in source.notes.values where !consumed.contains(note.id) {
                guard let article = source.items[note.library_item_id]?.article, note.deleted_at == nil else { continue }
                let id = "note:" + note.id.lowercased()
                result[id] = ReaderAnnotation(
                    id: id, itemID: note.library_item_id, articleID: article.id,
                    articleTitle: article.title, sourceDomain: article.sourceDomain,
                    locatorID: note.locator_id ?? "", quotedText: "", contentVersion: article.contentVersion,
                    noteBody: note.body, viewLanguage: article.detectedLanguage,
                    createdAt: note.created_at, updatedAt: note.updated_at
                )
            }
            return result
        }
        let prior = previous.map(projected) ?? [:]
        let incoming = projected(new)
        var seen = Set<String>()
        var result = [ReaderAnnotation]()
        func unchanged(_ annotation: ReaderAnnotation, from base: ReaderAnnotation) -> Bool {
            annotation.itemID == base.itemID && annotation.articleID == base.articleID
                && annotation.quotedText == base.quotedText && annotation.noteBody == base.noteBody
                && annotation.color == base.color && annotation.presentationStyle == base.presentationStyle
                && annotation.locatorID == base.locatorID && annotation.prefixContext == base.prefixContext
                && annotation.suffixContext == base.suffixContext && annotation.track == base.track
                && annotation.contentVersion == base.contentVersion && annotation.viewLanguage == base.viewLanguage
                && annotation.isLegacyTrackInferred == base.isLegacyTrackInferred
                && annotation.utf16Start == base.utf16Start && annotation.utf16Length == base.utf16Length
                && abs(annotation.updatedAt.timeIntervalSince(base.updatedAt)) < 0.0011
        }
        for annotation in local {
            let key = annotation.id.lowercased()
            seen.insert(key)
            guard accepted.contains(key) || prior[key].map({ unchanged(annotation, from: $0) }) == true else {
                result.append(annotation)
                continue
            }
            if let replacement = incoming[key], replacement.itemID == annotation.itemID,
               replacement.articleID == annotation.articleID, library[annotation.itemID]?.articleID == annotation.articleID {
                result.append(replacement)
            }
        }
        for (key, annotation) in incoming.sorted(by: { $0.key < $1.key })
            where !seen.contains(key) && library[annotation.itemID]?.articleID == annotation.articleID {
            result.append(annotation)
        }
        return overlayLibraryDrafts(pending, on: result, items: items)
    }

    nonisolated static func overlayLibraryDrafts(
        _ drafts: [LibraryAnchorDraft], on source: [ReaderAnnotation], items: [LibraryItemViewModel]
    ) -> [ReaderAnnotation] {
        guard !drafts.isEmpty else { return source }
        let library = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var merged = source
        for draft in drafts.reversed() {
            let row = draft.record
            guard let item = library[row.libraryItemID], item.articleID == row.articleID,
                  item.readOwnerKey == draft.owner else { continue }
            if draft.isDeletion && draft.conflict { continue }
            merged.removeAll {
                $0.itemID == row.libraryItemID && $0.articleID == row.articleID && $0.id.lowercased() == row.id.lowercased()
            }
            if draft.isDeletion { continue }
            let value = ReaderAnnotation(
                id: row.id, itemID: row.libraryItemID, articleID: row.articleID,
                articleTitle: item.title, sourceDomain: item.sourceDomain, locatorID: row.startLocatorID,
                utf16Start: draft.explicitRange ? row.startOffset : nil,
                utf16Length: draft.explicitRange ? row.endOffset - row.startOffset : nil,
                quotedText: row.quotedText, prefixContext: row.prefixContext, suffixContext: row.suffixContext,
                track: HighlightTrack(rawValue: row.track) ?? .original, isLegacyTrackInferred: draft.inferredTrack,
                contentVersion: row.contentVersion,
                presentationStyle: HighlightPresentationStyle(rawValue: row.presentationStyle) ?? .highlight,
                noteBody: row.noteBody, color: HighlightColor(rawValue: row.color) ?? .yellow,
                viewLanguage: row.viewLanguage, createdAt: row.createdAt, updatedAt: row.updatedAt
            )
            merged.insert(value, at: 0)
        }
        return merged
    }
}
