import ReaderPodCore
import SwiftUI

/// A conflict remains actionable across relaunch and offline transitions.
struct LibraryAnchorConflictView: View {
    @Bindable var store: ReaderPodAppStore
    let draft: LibraryAnchorDraft
    @State private var discarding = false

    init(store: ReaderPodAppStore, draft: LibraryAnchorDraft) {
        self.store = store
        self.draft = draft
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(draft.isDeletion ? "This highlight changed elsewhere" : "An edit needs review",
                  systemImage: "exclamationmark.triangle")
                .font(.headline)
            Text(draft.isDeletion ? "Your deletion wasn’t synced." : "This copy is only on this device.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if !draft.record.quotedText.isEmpty { Text(draft.record.quotedText).textSelection(.enabled) }
            if !draft.record.noteBody.isEmpty { Text(draft.record.noteBody).textSelection(.enabled) }
            if !draft.isDeletion && draft.record.kind == "highlight",
               let row = store.item(for: draft.record.libraryItemID),
               row.readOwnerKey == draft.owner, row.contentVersion == draft.record.contentVersion,
               row.accessState == .publicFull || row.accessState == .authorizedFull {
                Button("Save as a separate highlight") { store.resolveLibraryConflict(draft, keepCopy: true) }
                    .buttonStyle(.bordered)
            }
            Button(draft.isDeletion ? "Cancel local deletion" : "Discard local edit",
                   role: .destructive) { discarding = true }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .confirmationDialog("Discard this local change?", isPresented: $discarding) {
            Button("Discard change", role: .destructive) { store.resolveLibraryConflict(draft, keepCopy: false) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The synced version won’t change. Any unsynced text shown here will be removed from this device.")
        }
    }
}
