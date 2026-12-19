import Foundation
import Observation
import OSLog
import ReaderPodCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Share Extension Errors

public enum ShareQueueError: LocalizedError, Sendable {
    case appGroupUnavailable
    case invalidURL

    public var errorDescription: String? {
        switch self {
        case .appGroupUnavailable:
            return String(localized: "Shared offline storage is unavailable. Tap Read Now & Save to open in ReaderPod.", comment: "Share Extension error when App Group container cannot be opened")
        case .invalidURL:
            return String(localized: "No valid web link was found to save.", comment: "Share Extension error when shared payload lacks a valid HTTP(S) URL")
        }
    }
}

// MARK: - Instant-Save ShareViewController

@MainActor
public final class ShareViewController: UIViewController {
    nonisolated public static let appGroupIdentifier = "group.app.readerpod.shared"
    private nonisolated static let logger = Logger(subsystem: "app.readerpod.ios.share", category: "ShareViewController")

    private let model = InstantShareModel()
    private var hostingController: UIHostingController<InstantShareSheetView>?
    private var pendingWriteTask: Task<Void, Never>?

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        configureSheetPresentation()
        mountSheet()
        beginInstantSave()
    }

    private func configureSheetPresentation() {
        preferredContentSize = CGSize(width: 0, height: 420)
        if let sheet = sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
            sheet.prefersScrollingExpandsWhenScrolledToEdge = true
        }
    }

    private func mountSheet() {
        let rootView = InstantShareSheetView(
            model: model,
            onReadNow: { [weak self] in self?.openInMainApp() },
            onDelete: { [weak self] in self?.deleteAndDismiss() },
            onUpdateMetadata: { [weak self] in self?.persistMetadataUpdate() },
            onRetry: { [weak self] in self?.beginInstantSave() },
            onDismiss: { [weak self] in
                self?.dismissAfterPendingWrites()
            }
        )
        let host = UIHostingController(rootView: rootView)
        host.view.backgroundColor = .clear
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        host.didMove(toParent: self)
        self.hostingController = host
    }

    private func enqueueSerializedWrite(_ work: @escaping @MainActor () async -> Void) {
        let previous = pendingWriteTask
        let next = Task { @MainActor in
            await previous?.value
            await work()
        }
        pendingWriteTask = next
    }

    private func dismissAfterPendingWrites() {
        let inFlight = pendingWriteTask
        Task { @MainActor [weak self] in
            await inFlight?.value
            self?.extensionContext?.completeRequest(returningItems: nil)
        }
    }

    private func beginInstantSave() {
        model.state = .saving
        model.openError = nil
        enqueueSerializedWrite { [weak self] in
            guard let self else { return }
            let payload = await self.extractSharedPayload()
            guard let url = payload.url else {
                self.model.state = .noLink
                self.announceVoiceOver(String(localized: "No web link found in this share.", comment: "VoiceOver announcement when no URL was found in the shared item"))
                return
            }
            self.model.sharedURL = url.absoluteString
            self.model.displayHost = Self.cleanHost(from: url)
            self.model.displaySubtitle = Self.cleanPreviewSubtitle(title: payload.title, url: url)
            await self.writePendingImport(urlString: url.absoluteString, isInitialSave: true)
        }
    }

    private func writePendingImport(urlString: String, isInitialSave: Bool) async {
        let key = model.idempotencyKey
        let tags = model.tags
        let note = model.note
        let isFavorite = model.isFavorite
        let isArchived = model.isArchived
        let appGroupID = Self.appGroupIdentifier
        do {
            // detached-justification: Offloads synchronous App Group GRDB queue write off MainActor while awaiting completion.
            let result = try await Task.detached(priority: .userInitiated) {
                try Self.enqueuePendingImport(
                    idempotencyKey: key,
                    submittedURL: urlString,
                    tags: tags,
                    note: note,
                    isFavorite: isFavorite,
                    isArchived: isArchived,
                    appGroupIdentifier: appGroupID
                )
            }.value
            if isInitialSave {
                model.alreadyInLibrary = result.alreadyExists
                model.libraryTags = result.existingTags
                model.state = .saved
                let announcement: String
                if result.alreadyExists {
                    announcement = String(localized: "Already in ReaderPod.", comment: "VoiceOver announcement when shared URL is already in library")
                } else {
                    announcement = String(localized: "Saved to ReaderPod.", comment: "VoiceOver announcement when shared URL was saved")
                }
                announceVoiceOver(announcement)
            }
        } catch ShareQueueError.appGroupUnavailable {
            Self.logger.info("App Group unavailable; prompting explicit Read Now & Save handoff")
            if isInitialSave {
                model.state = .needsAppHandoff
                announceVoiceOver(String(localized: "Not saved yet. Tap Read Now and Save to open in ReaderPod.", comment: "VoiceOver announcement when Share Extension needs app handoff to save"))
            } else {
                model.statusFeedback = String(localized: "Couldn't save changes offline — tap Read Now to sync.", comment: "Status banner when metadata update failed because App Group is unavailable")
            }
        } catch {
            Self.logger.error("Share enqueue failed: \(error.localizedDescription, privacy: .public)")
            if isInitialSave {
                model.state = .failed(String(localized: "Unable to save offline right now. You can retry or tap Read Now & Save.", comment: "Error detail when saving to offline queue failed"))
                announceVoiceOver(String(localized: "Couldn't save offline. Retry or tap Read Now and Save.", comment: "VoiceOver announcement when offline save failed"))
            } else {
                model.statusFeedback = String(localized: "Couldn't save changes — tap Read Now to sync.", comment: "Status banner when updating saved item metadata failed")
            }
        }
    }

    private func persistMetadataUpdate() {
        guard !model.sharedURL.isEmpty, model.state == .saved else { return }
        let urlString = model.sharedURL
        enqueueSerializedWrite { [weak self] in
            await self?.writePendingImport(urlString: urlString, isInitialSave: false)
        }
    }

    private func deleteAndDismiss() {
        let key = model.idempotencyKey
        let appGroupID = Self.appGroupIdentifier
        let inFlight = pendingWriteTask
        Task { @MainActor [weak self] in
            await inFlight?.value
            do {
                // detached-justification: Offloads synchronous App Group GRDB queue delete off MainActor before dismissing extension.
                try await Task.detached(priority: .userInitiated) {
                    try Self.deletePendingImport(idempotencyKey: key, appGroupIdentifier: appGroupID)
                }.value
                let announcement = self?.model.alreadyInLibrary == true
                    ? String(localized: "Update canceled.", comment: "VoiceOver announcement when pending update is canceled")
                    : String(localized: "Removed from queue.", comment: "VoiceOver announcement when saved item is removed from queue")
                self?.announceVoiceOver(announcement)
                self?.extensionContext?.completeRequest(returningItems: nil)
            } catch {
                Self.logger.error("Share delete failed: \(error.localizedDescription, privacy: .public)")
                self?.model.statusFeedback = String(localized: "Couldn't remove from queue. Try again.", comment: "Status feedback when deleting queued item fails")
                self?.announceVoiceOver(String(localized: "Couldn't remove from queue.", comment: "VoiceOver announcement when deleting queued item fails"))
            }
        }
    }

    private func openInMainApp() {
        model.openError = nil
        var components = URLComponents()
        components.scheme = "readerpod"
        components.host = "save"
        var queryItems: [URLQueryItem] = []
        if !model.sharedURL.isEmpty {
            queryItems.append(URLQueryItem(name: "url", value: model.sharedURL))
        }
        if !model.idempotencyKey.isEmpty {
            queryItems.append(URLQueryItem(name: "idempotencyKey", value: model.idempotencyKey))
        }
        if !model.tags.isEmpty {
            queryItems.append(URLQueryItem(name: "tags", value: model.tags.joined(separator: ",")))
        }
        if !model.note.isEmpty {
            queryItems.append(URLQueryItem(name: "note", value: model.note))
        }
        if model.isFavorite {
            queryItems.append(URLQueryItem(name: "favorite", value: "1"))
        }
        if model.isArchived {
            queryItems.append(URLQueryItem(name: "archive", value: "1"))
        }
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let targetURL = components.url else {
            dismissAfterPendingWrites()
            return
        }

        let inFlight = pendingWriteTask
        Task { @MainActor [weak self] in
            await inFlight?.value
            guard let self else { return }
            if let windowScene = self.view.window?.windowScene {
                let opened = await windowScene.open(targetURL, options: nil)
                if opened {
                    self.extensionContext?.completeRequest(returningItems: nil)
                    return
                }
            }
            if let context = self.extensionContext {
                let opened = await context.open(targetURL)
                if opened {
                    context.completeRequest(returningItems: nil)
                    return
                }
            }
            self.model.openError = String(localized: "Couldn't open ReaderPod automatically. Switch to ReaderPod to view your library.", comment: "Alert body when Share Extension cannot launch the host app")
            self.announceVoiceOver(String(localized: "Couldn't open ReaderPod automatically.", comment: "VoiceOver announcement when Share Extension cannot launch the host app"))
        }
    }

    private func announceVoiceOver(_ message: String) {
        AccessibilityNotification.Announcement(message).post()
    }

    // MARK: - App Group Shared ReaderPodDatabase

    public struct EnqueueResult: Sendable {
        public let alreadyExists: Bool
        public let existingTags: [String]
    }

    @discardableResult
    nonisolated public static func enqueuePendingImport(
        idempotencyKey: String,
        submittedURL: String,
        tags: [String],
        note: String,
        isFavorite: Bool = false,
        isArchived: Bool = false,
        appGroupIdentifier: String = ShareViewController.appGroupIdentifier
    ) throws -> EnqueueResult {
        let trimmed = submittedURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: trimmed),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parsed.host, !host.isEmpty else {
            throw ShareQueueError.invalidURL
        }
        guard FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupIdentifier
        ) != nil else {
            throw ShareQueueError.appGroupUnavailable
        }

        let database = try ReaderPodDatabase.appGroup(identifier: appGroupIdentifier)
        let alreadyExists = (try? database.containsLibraryURL(trimmed)) ?? false
        let existingTags = (try? database.fetchAllDistinctTags()) ?? []
        let record = PendingImportRecord(
            idempotencyKey: idempotencyKey,
            submittedURL: trimmed,
            savedVia: SavedVia.shareExtension.rawValue,
            tags: tags,
            note: note,
            xSaveMode: nil,
            isFavorite: isFavorite,
            isArchived: isArchived,
            createdAt: Date(),
            retryCount: 0,
            lastError: nil
        )
        try database.enqueuePendingImport(record)
        return EnqueueResult(alreadyExists: alreadyExists, existingTags: existingTags)
    }

    nonisolated private static func deletePendingImport(
        idempotencyKey: String,
        appGroupIdentifier: String
    ) throws {
        guard FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupIdentifier
        ) != nil else { return }
        let database = try ReaderPodDatabase.appGroup(identifier: appGroupIdentifier)
        try database.deletePendingImport(idempotencyKey: idempotencyKey)
    }

    // MARK: - Multi-Provider URL & Title Extraction

    private struct SharedPayload: Sendable {
        let url: URL?
        let title: String?
    }

    private func extractSharedPayload() async -> SharedPayload {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else {
            return SharedPayload(url: nil, title: nil)
        }
        let rawTitle = items
            .compactMap { $0.attributedTitle?.string ?? $0.attributedContentText?.string }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && !Self.looksLikeBareURL($0) }

        let providers = items.flatMap { $0.attachments ?? [] }

        // Safari shares URL and title only until its matching signed capture scope is present.
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.propertyList.identifier) {
            if let captured = await Self.loadSafariPreprocessPayload(from: provider) {
                return SharedPayload(url: captured.url, title: captured.title ?? rawTitle)
            }
        }

        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            if let url = await Self.loadHTTPURL(from: provider, typeIdentifier: UTType.url.identifier) {
                return SharedPayload(url: url, title: rawTitle)
            }
        }

        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            if let url = await Self.loadHTTPURL(from: provider, typeIdentifier: UTType.plainText.identifier) {
                return SharedPayload(url: url, title: rawTitle)
            }
        }

        return SharedPayload(url: nil, title: rawTitle)
    }

    private struct SafariPreprocessResult: Sendable {
        let url: URL
        let title: String?
    }

    private static func loadSafariPreprocessPayload(from provider: NSItemProvider) async -> SafariPreprocessResult? {
        guard let item = try? await provider.loadItem(forTypeIdentifier: UTType.propertyList.identifier),
              let dict = item as? [AnyHashable: Any],
              let results = dict[NSExtensionJavaScriptPreprocessingResultsKey] as? [AnyHashable: Any],
              let urlString = results["url"] as? String,
              let parsed = URL(string: urlString),
              let validURL = validHTTPURL(parsed) else {
            return nil
        }
        let title = (results["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return SafariPreprocessResult(
            url: validURL,
            title: (title?.isEmpty == false) ? title : nil
        )
    }

    private static func loadHTTPURL(from provider: NSItemProvider, typeIdentifier: String) async -> URL? {
        guard let item = try? await provider.loadItem(forTypeIdentifier: typeIdentifier) else {
            return nil
        }
        if let url = item as? URL { return validHTTPURL(url) }
        if let str = item as? String { return firstHTTPURL(in: str) }
        if let data = item as? Data, let str = String(data: data, encoding: .utf8) {
            return firstHTTPURL(in: str)
        }
        return nil
    }

    nonisolated private static func validHTTPURL(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }

    nonisolated private static func firstHTTPURL(in text: String) -> URL? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap(validHTTPURL)
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        for match in detector.matches(in: text, options: [], range: range) {
            if let url = match.url.flatMap(validHTTPURL) {
                return url
            }
        }
        return nil
    }

    nonisolated private static func looksLikeBareURL(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
    }

    nonisolated private static func cleanHost(from url: URL) -> String {
        let host = (url.host ?? url.absoluteString).lowercased()
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    nonisolated private static func cleanPreviewSubtitle(title: String?, url: URL) -> String {
        if let title, !title.isEmpty {
            return title
        }
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !path.isEmpty {
            return "\(cleanHost(from: url))/\(path)"
        }
        return cleanHost(from: url)
    }
}

// MARK: - Instant Share Model & Main Sheet View

@MainActor
@Observable
final class InstantShareModel {
    enum SaveState: Equatable {
        case saving
        case saved
        case needsAppHandoff
        case noLink
        case failed(String)
    }

    var state: SaveState = .saving
    var sharedURL: String = ""
    var displayHost: String = ""
    var displaySubtitle: String = ""
    var alreadyInLibrary: Bool = false
    var idempotencyKey: String = UUID().uuidString.lowercased()
    var tags: [String] = []
    var libraryTags: [String] = []
    var note: String = ""
    var isFavorite: Bool = false
    var isArchived: Bool = false
    var statusFeedback: String? = nil
    var openError: String? = nil
}

private enum ShareSubSheet: String, Identifiable {
    case tags
    case note
    var id: String { rawValue }
}

private struct InstantShareSheetView: View {
    @Bindable var model: InstantShareModel
    let onReadNow: () -> Void
    let onDelete: () -> Void
    let onUpdateMetadata: () -> Void
    let onRetry: () -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var activeSubSheet: ShareSubSheet? = nil
    @State private var isConfirmingDelete: Bool = false
    @State private var hasUserInteracted: Bool = false

    private var canTapBackgroundToDismiss: Bool {
        switch model.state {
        case .saved, .noLink:
            return true
        case .saving, .needsAppHandoff, .failed:
            return false
        }
    }

    private var actionsDisabled: Bool {
        model.state == .saving
    }

    var body: some View {
        ZStack {
            // Full-bleed background catches taps EVERYWHERE outside interactive controls
            Color(uiColor: .systemBackground)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    if isConfirmingDelete {
                        isConfirmingDelete = false
                        model.statusFeedback = nil
                    } else if canTapBackgroundToDismiss {
                        onDismiss()
                    }
                }

            VStack(spacing: 0) {
                // Top-right close button
                HStack {
                    Spacer()
                    Button {
                        onDismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 32, height: 32)
                            .background(Color.primary.opacity(0.08), in: Circle())
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss")
                }
                .padding(.top, 10)
                .padding(.horizontal, 16)

                Spacer(minLength: 16)

                // Centered App Icon + Status + Title Subtitle (tapping empty areas passes through to dismiss)
                VStack(spacing: 14) {
                    Image("BrandAppIcon")
                        .resizable()
                        .scaledToFill()
                        .frame(width: 68, height: 68)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .shadow(color: Color.black.opacity(0.14), radius: 10, y: 4)
                        .allowsHitTesting(false)

                    statusHeader
                        .allowsHitTesting(false)

                    if let feedback = model.statusFeedback {
                        Text(feedback)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .transition(.opacity)
                            .allowsHitTesting(false)
                    }

                    if hasMetadataPreview {
                        metadataPreview
                    }
                }

                Spacer(minLength: 20)

                // Primary CTA pill
                VStack(spacing: 8) {
                    Button {
                        hasUserInteracted = true
                        switch model.state {
                        case .noLink:
                            onDismiss()
                        default:
                            onReadNow()
                        }
                    } label: {
                        Text(primaryButtonTitle)
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(isPrimaryProminent ? Color(uiColor: .systemBackground) : Color.primary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 50)
                            .background(
                                isPrimaryProminent
                                    ? Color.primary
                                    : (colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.06)),
                                in: Capsule()
                            )
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(model.state == .saving)
                    .opacity(model.state == .saving ? 0.5 : 1.0)

                    if case .failed = model.state {
                        Button("Retry Offline Save") {
                            onRetry()
                        }
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(minHeight: 36)
                    }
                }
                .padding(.horizontal, 24)

                Text(dismissHint)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 10)
                    .padding(.bottom, 18)
                    .padding(.horizontal, 24)
                    .allowsHitTesting(false)

                // Bottom 5 quick action circles
                if model.state != .noLink {
                    HStack(spacing: 12) {
                        if model.state == .saved {
                            actionCircle(
                                icon: isConfirmingDelete ? "checkmark" : "trash",
                                label: removeActionLabel,
                                active: isConfirmingDelete,
                                destructive: true
                            ) {
                                if isConfirmingDelete {
                                    isConfirmingDelete = false
                                    onDelete()
                                } else {
                                    isConfirmingDelete = true
                                    model.statusFeedback = model.alreadyInLibrary
                                        ? String(localized: "Tap Confirm to cancel update", comment: "Prompt confirming cancellation of pending library update")
                                        : String(localized: "Tap Confirm to remove", comment: "Prompt confirming removal of newly saved item")
                                }
                            }
                        }

                        actionCircle(
                            icon: model.tags.isEmpty ? "tag" : "tag.fill",
                            label: "Tag",
                            active: !model.tags.isEmpty
                        ) {
                            isConfirmingDelete = false
                            activeSubSheet = .tags
                        }

                        actionCircle(
                            icon: model.note.isEmpty ? "text.bubble" : "text.bubble.fill",
                            label: "Note",
                            active: !model.note.isEmpty
                        ) {
                            isConfirmingDelete = false
                            activeSubSheet = .note
                        }

                        actionCircle(
                            icon: model.isFavorite ? "star.fill" : "star",
                            label: "Favorite",
                            active: model.isFavorite
                        ) {
                            isConfirmingDelete = false
                            model.isFavorite.toggle()
                            if model.isFavorite {
                                model.statusFeedback = model.state == .saved
                                    ? String(localized: "Added to Favorites", comment: "Status feedback after favoriting a saved item")
                                    : String(localized: "Will favorite on Read Now", comment: "Status feedback when favorite will apply on Read Now")
                            } else {
                                model.statusFeedback = String(localized: "Removed from Favorites", comment: "Status feedback after unfavoriting an item")
                            }
                            onUpdateMetadata()
                        }

                        actionCircle(
                            icon: model.isArchived ? "archivebox.fill" : "archivebox",
                            label: "Archive",
                            active: model.isArchived
                        ) {
                            isConfirmingDelete = false
                            model.isArchived.toggle()
                            model.statusFeedback = model.isArchived
                                ? String(localized: "Will save to Archive", comment: "Status feedback when item is routed to Archive")
                                : String(localized: "Will save to Queue", comment: "Status feedback when item is routed to Queue")
                            onUpdateMetadata()
                        }
                    }
                    .disabled(actionsDisabled)
                    .opacity(actionsDisabled ? 0.45 : 1.0)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 20)
                }
            }
        }
        .sensoryFeedback(.success, trigger: model.state == .saved)
        .sheet(item: $activeSubSheet) { sheet in
            switch sheet {
            case .tags:
                ShareTagPickerSheet(
                    selectedTags: $model.tags,
                    suggestedTags: model.libraryTags,
                    onCommit: {
                        let bundleLocale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")
                        model.statusFeedback = model.tags.isEmpty
                            ? nil
                            : String(localized: "\(model.tags.count) tags selected", locale: bundleLocale, comment: "Status feedback reporting how many tags are selected")
                        onUpdateMetadata()
                    }
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            case .note:
                ShareNoteEditorSheet(
                    note: $model.note,
                    onCommit: {
                        if model.note.isEmpty {
                            model.statusFeedback = String(localized: "Note cleared", comment: "Status feedback when a note is cleared")
                        } else {
                            model.statusFeedback = model.state == .saved
                                ? String(localized: "Note saved", comment: "Status feedback when a note is saved")
                                : String(localized: "Will save note on Read Now", comment: "Status feedback when note will be saved on Read Now")
                        }
                        onUpdateMetadata()
                    }
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
        }
        .onChange(of: activeSubSheet) { _, newValue in
            if newValue != nil {
                hasUserInteracted = true
            }
        }
        .onChange(of: model.isFavorite) { _, _ in hasUserInteracted = true }
        .onChange(of: model.isArchived) { _, _ in hasUserInteracted = true }
        .onChange(of: isConfirmingDelete) { _, newValue in
            if newValue { hasUserInteracted = true }
        }
        .task(id: model.state) {
            guard model.state == .saved else { return }
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled,
                  model.state == .saved,
                  !hasUserInteracted,
                  activeSubSheet == nil,
                  !isConfirmingDelete,
                  model.openError == nil else {
                return
            }
            onDismiss()
        }
        .alert(
            "Couldn't Open ReaderPod",
            isPresented: Binding(
                get: { model.openError != nil },
                set: { if !$0 { model.openError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                model.openError = nil
            }
        } message: {
            Text(model.openError ?? "")
        }
    }

    private var hasMetadataPreview: Bool {
        !model.tags.isEmpty || !model.note.isEmpty || model.isFavorite || model.isArchived
    }

    @ViewBuilder
    private var statusHeader: some View {
        switch model.state {
        case .saving:
            HStack(spacing: 10) {
                ProgressView()
                Text("Saving to ReaderPod…")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.primary)
            }
        case .saved:
            Group {
                if model.alreadyInLibrary {
                    Text("Already in ReaderPod")
                } else {
                    Text("Saved to ReaderPod")
                }
            }
            .font(.title3.weight(.bold))
            .foregroundStyle(.primary)
        case .needsAppHandoff:
            Text("Not Saved Yet")
                .font(.title3.weight(.bold))
                .foregroundStyle(.primary)
        case .noLink:
            VStack(spacing: 6) {
                Text("No Web Link Found")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.primary)
                Text("Share an article or post URL (http/https) from Safari, X, or another app.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            }
        case .failed(let message):
            VStack(spacing: 6) {
                Text("Couldn't Save Offline")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.primary)
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            }
        }
    }

    @ViewBuilder
    private var metadataPreview: some View {
        VStack(spacing: 8) {
            if model.isFavorite || model.isArchived || !model.tags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        if model.isFavorite {
                            Button {
                                model.isFavorite = false
                                model.statusFeedback = String(localized: "Removed from Favorites", comment: "Status feedback after unfavoriting an item")
                                onUpdateMetadata()
                            } label: {
                                HStack(spacing: 4) {
                                    Label("Favorite", systemImage: "star.fill")
                                        .font(.caption.weight(.medium))
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .bold))
                                }
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.primary.opacity(0.08), in: Capsule())
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove from Favorites")
                        }
                        if model.isArchived {
                            Button {
                                model.isArchived = false
                                model.statusFeedback = String(localized: "Will save to Queue", comment: "Status feedback when item is routed to Queue")
                                onUpdateMetadata()
                            } label: {
                                HStack(spacing: 4) {
                                    Label("Archive", systemImage: "archivebox.fill")
                                        .font(.caption.weight(.medium))
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .bold))
                                }
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.primary.opacity(0.08), in: Capsule())
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove from Archive")
                        }
                        ForEach(model.tags, id: \.self) { tag in
                            Button {
                                model.tags.removeAll { $0 == tag }
                                model.statusFeedback = String(localized: "Removed #\(tag)", comment: "Status feedback when a tag chip is removed")
                                onUpdateMetadata()
                            } label: {
                                HStack(spacing: 4) {
                                    Text(verbatim: "#\(tag)")
                                        .font(.caption.weight(.medium))
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .bold))
                                }
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.primary.opacity(0.08), in: Capsule())
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove tag \(tag)")
                        }
                    }
                    .padding(.horizontal, 24)
                }
            }

            if !model.note.isEmpty {
                Button {
                    activeSubSheet = .note
                } label: {
                    Text("\"\(model.note)\"")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edit note")
            }
        }
    }

    private var isPrimaryProminent: Bool {
        model.state == .needsAppHandoff || {
            if case .failed = model.state { return true }
            return false
        }()
    }

    private var removeActionLabel: LocalizedStringKey {
        if isConfirmingDelete {
            return "Confirm"
        }
        if model.alreadyInLibrary {
            return "Cancel Update"
        }
        return "Remove"
    }

    private var primaryButtonTitle: String {
        switch model.state {
        case .noLink:
            return String(localized: "Dismiss", comment: "Primary button to dismiss Share Extension when no link was found")
        case .needsAppHandoff, .failed:
            return String(localized: "Read Now & Save", comment: "Primary button to open ReaderPod and save the shared link")
        default:
            return String(localized: "Read Now", comment: "Primary button to open the newly saved article in ReaderPod")
        }
    }

    private var dismissHint: String {
        switch model.state {
        case .saving:
            return String(localized: "Saving…", comment: "Dismiss hint while share save is in progress")
        case .needsAppHandoff:
            return String(localized: "Dismissing won't save — tap Read Now & Save to open in ReaderPod", comment: "Dismiss hint when saving requires opening the host app")
        case .noLink:
            return String(localized: "Tap anywhere to close", comment: "Dismiss hint when no web link was found")
        case .failed:
            return String(localized: "Tap Read Now & Save to open directly in ReaderPod", comment: "Dismiss hint when offline save failed")
        case .saved:
            return String(localized: "Tap anywhere to dismiss", comment: "Dismiss hint after item is saved")
        }
    }

    private func actionCircle(
        icon: String,
        label: LocalizedStringKey,
        active: Bool,
        destructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(
                        active
                            ? Color(uiColor: .systemBackground)
                            : (destructive ? Color.red.opacity(0.85) : Color.primary)
                    )
                    .frame(width: 48, height: 48)
                    .background(
                        active
                            ? (destructive ? Color.red : Color.primary)
                            : (colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.06)),
                        in: Circle()
                    )

                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(destructive && active ? Color.red : .secondary)
            }
            .frame(minWidth: 52, minHeight: 64)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// MARK: - Dedicated Mobbin-Inspired Add Tags Sub-Sheet (Oura / Savee Pattern)

private struct ShareTagPickerSheet: View {
    @Binding var selectedTags: [String]
    let suggestedTags: [String]
    let onCommit: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draftTags: [String] = []
    @State private var query: String = ""
    @FocusState private var isSearchFocused: Bool

    private var normalizedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var allVisibleTags: [String] {
        let merged = Array(Set(suggestedTags + draftTags)).sorted()
        guard !normalizedQuery.isEmpty else { return merged }
        return merged.filter { $0.contains(normalizedQuery) }
    }

    private var canCreateNewTag: Bool {
        !normalizedQuery.isEmpty && !allVisibleTags.contains(normalizedQuery)
    }

    private var hasUnsavedChanges: Bool {
        draftTags != selectedTags || !normalizedQuery.isEmpty
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                // Clean search & create bar (Oura / Savee style)
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.secondary)

                    TextField("Search or create a tag", text: $query)
                        .textFieldStyle(.plain)
                        .submitLabel(.done)
                        .focused($isSearchFocused)
                        .onSubmit { addFromQuery() }

                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 16))
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 32, minHeight: 32)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 44)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, 16)

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if canCreateNewTag {
                            Button {
                                addFromQuery()
                            } label: {
                                Label("Create \"\(normalizedQuery)\"", systemImage: "plus")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color(uiColor: .systemBackground))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                                    .background(Color.primary, in: Capsule())
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }

                        if !allVisibleTags.isEmpty {
                            Group {
                                if normalizedQuery.isEmpty {
                                    Text("All Tags")
                                } else {
                                    Text("Matching Tags")
                                }
                            }
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)

                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 8)], alignment: .leading, spacing: 8) {
                                ForEach(allVisibleTags, id: \.self) { tag in
                                    let isSelected = draftTags.contains(tag)
                                    Button {
                                        if isSelected {
                                            draftTags.removeAll { $0 == tag }
                                        } else {
                                            draftTags.append(tag)
                                        }
                                    } label: {
                                        HStack(spacing: 5) {
                                            if isSelected {
                                                Image(systemName: "checkmark")
                                                    .font(.system(size: 11, weight: .bold))
                                            }
                                            Text(verbatim: tag)
                                                .font(.subheadline.weight(.medium))
                                                .lineLimit(1)
                                        }
                                        .foregroundStyle(isSelected ? Color(uiColor: .systemBackground) : Color.primary)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 9)
                                        .frame(maxWidth: .infinity)
                                        .background(
                                            isSelected ? Color.primary : Color(uiColor: .secondarySystemGroupedBackground),
                                            in: Capsule()
                                        )
                                        .contentShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        } else if !canCreateNewTag {
                            Text("Type a tag name above and press Done to add it.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .padding(.top, 8)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                }
            }
            .padding(.top, 8)
            .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("Add Tags")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        addFromQuery()
                        selectedTags = draftTags
                        onCommit()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                draftTags = selectedTags
                isSearchFocused = true
            }
        }
        .interactiveDismissDisabled(hasUnsavedChanges)
    }

    private func addFromQuery() {
        let parts = normalizedQuery
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for tag in parts where !draftTags.contains(tag) {
            draftTags.append(tag)
        }
        query = ""
    }
}

// MARK: - Dedicated Mobbin-Inspired Add Note Sub-Sheet

private struct ShareNoteEditorSheet: View {
    @Binding var note: String
    let onCommit: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: String = ""
    @FocusState private var isFocused: Bool

    private var hasUnsavedChanges: Bool {
        draft.trimmingCharacters(in: .whitespacesAndNewlines) != note.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                TextEditor(text: $draft)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .focused($isFocused)
                    .padding(12)
                    .frame(minHeight: 140)
                    .background(
                        Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                    .overlay(alignment: .topLeading) {
                        if draft.isEmpty {
                            Text("Why are you saving this?")
                                .font(.body)
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 17)
                                .padding(.vertical, 20)
                                .allowsHitTesting(false)
                        }
                    }

                if !draft.isEmpty {
                    HStack {
                        Spacer()
                        Button("Clear Note", role: .destructive) {
                            draft = ""
                        }
                        .font(.footnote.weight(.medium))
                    }
                }

                Spacer()
            }
            .padding(16)
            .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("Add Note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        note = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                        onCommit()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                draft = note
                isFocused = true
            }
        }
        .interactiveDismissDisabled(hasUnsavedChanges)
    }
}
