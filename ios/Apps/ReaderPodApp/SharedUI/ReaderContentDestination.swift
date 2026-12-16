import SwiftUI

/// One route for editorial links, saved items and history. Resolve the active
/// save before choosing the reader so a restored episode is not opened as text.
struct ReaderContentDestination: View {
    let item: LibraryItemViewModel
    @Bindable var store: ReaderPodAppStore

    var body: some View {
        let resolved = store.resolvedLibraryItem(for: item)
        if resolved.isTranscriptItem {
            TranscriptReaderView(item: resolved, store: store)
        } else {
            ArticleReaderView(item: resolved, store: store)
        }
    }
}
