import ReaderPodCore

extension ArticleReaderView {
    func resolvedBodyCompleteness(for item: LibraryItemViewModel, blocks: [ContentBlock]) -> BodyCompleteness {
        BodyCompletenessPolicy.resolveEffectiveCompleteness(
            stored: item.bodyCompleteness,
            accessState: item.accessState,
            importStatus: item.importStatus,
            blocks: blocks,
            savedVia: item.savedVia.rawValue
        )
    }
}
