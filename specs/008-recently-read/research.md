# Phase 0 evidence

- `DiscoverView` builds hero and adaptive sections from `visibleLiveDiscoverSections`; cached reloads replace the raw catalog. Filtering only the original response would reintroduce read items.
- `makePreviewItem` intentionally does not save; `updateReadingProgress` only accepts saved IDs and requires actual progress. Reading activity minutes use a bounded legacy timestamp map with neither transient titles nor ownership. Do not use it as a global recents store.
- `ArticleReaderView` already observes visible block IDs through SwiftUI. Use the existing full-body policy plus visible prose to reject queued summaries, blocked content, and failed/cancelled extraction.
- `SyncEntityType.historyEvent` is a type declaration; there is no matching native history publisher and materializer. This increment is device-local. Nothing is written to the shared feed.
- Native SwiftUI NavigationLink/List/ContentUnavailableView and existing ReaderPod design tokens cover the UI. A separate web view, ranking engine, or third-party SDK is unnecessary.
