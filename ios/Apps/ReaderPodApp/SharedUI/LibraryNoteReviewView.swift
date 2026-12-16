import ReaderPodCore
import SwiftUI

extension ReaderPodAppStore {
    var libraryNoteReviewItems: [LibraryItemViewModel] {
        guard let owner = signedReadingOwner else { return [] }
        return items.filter { row in
            row.readOwnerKey == owner && row.readRevision != nil &&
                (row.noteLineage.other != nil || !NoteLineage.canSynchronize(row.note))
        }
    }

    func resolveArticleNote(_ expected: LocalLibraryRecord, choice: LibraryNoteResolution) {
        guard let owner = signedReadingOwner, owner == expected.readOwnerKey, let libraryStore,
              let index = items.firstIndex(where: { $0.id == expected.id && $0.readOwnerKey == owner }) else { return }
        do {
            let row = try libraryStore.resolveLibraryNote(expected: expected, choice: choice)
            items[index].note = row.note
            items[index].noteLineage = row.noteLineage
            scheduleSpotlightUpsert(for: items[index])
            queueLibraryDelivery()
        } catch {
            bannerMessage = "This note changed or is still syncing. Refresh to compare the latest copies."
            queueLibraryDelivery()
        }
    }
}

struct LibraryNoteReviewView: View {
    @Bindable var store: ReaderPodAppStore
    let item: LibraryItemViewModel
    @State private var showingChoice = false
    @State private var selection: Choice?

    init(store: ReaderPodAppStore, item: LibraryItemViewModel) {
        self.store = store
        self.item = item
    }

    private struct Choice {
        let record: LocalLibraryRecord
        let resolution: LibraryNoteResolution
    }

    private func choose(_ resolution: LibraryNoteResolution) {
        selection = Choice(record: item.toLocalRecord, resolution: resolution)
        showingChoice = true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Review article note", systemImage: "exclamationmark.triangle").font(.headline)
            Text(item.title).font(.subheadline).foregroundStyle(.secondary)
            Text("On this device").font(.caption.bold())
            Text(item.note.isEmpty ? "Note cleared" : item.note).textSelection(.enabled)
            if !NoteLineage.canSynchronize(item.note) {
                Text("This draft is saved locally. Edit it to fit the 4,000-character sync limit.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            if let remote = item.noteLineage.other {
                Text("Last synced").font(.caption.bold())
                Text(remote.isEmpty ? "Note cleared" : remote).textSelection(.enabled)
                if !item.note.isEmpty, !remote.isEmpty, NoteLineage.canSynchronize(item.note + "\n\n" + remote) {
                    Button("Keep both in one note") { choose(.both) }.buttonStyle(.bordered)
                }
                if NoteLineage.canSynchronize(item.note) {
                    Button("Keep this device’s version") { choose(.thisDevice) }
                }
                Button("Keep synced version") { choose(.synced) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .confirmationDialog("Resolve this article note?", isPresented: $showingChoice,
                            titleVisibility: .visible, presenting: selection) { selected in
            switch selected.resolution {
            case .both:
                Button("Combine both versions") { store.resolveArticleNote(selected.record, choice: .both) }
            case .thisDevice:
                Button("Replace synced version", role: .destructive) {
                    store.resolveArticleNote(selected.record, choice: .thisDevice)
                }
            case .synced:
                Button("Discard local draft", role: .destructive) {
                    store.resolveArticleNote(selected.record, choice: .synced)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}
