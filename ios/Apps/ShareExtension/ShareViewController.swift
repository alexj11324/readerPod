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
            return "Shared offline storage is unavailable. Tap Read Now & Save to open in ReaderPod."
        case .invalidURL:
            return "No valid web link was found to save."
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
                self?.extensionContext?.completeRequest(returningItems: nil)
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

    private func beginInstantSave() {
        model.state = .saving
        model.openError = nil
        Task {
            let payload = await extractSharedPayload()
            guard let url = payload.url else {
                model.state = .noLink
                announceVoiceOver("No web link found in this share.")
                return
            }
            model.sharedURL = url.absoluteString
            model.displayHost = Self.cleanHost(from: url)
            model.displaySubtitle = Self.cleanPreviewSubtitle(title: payload.title, url: url)
            await writePendingImport(urlString: url.absoluteString)
        }
    }

    private func writePendingImport(urlString: String) async {
        let key = model.idempotencyKey
        let tags = model.tags
        let note = model.note
        let isFavorite = model.isFavorite
        let isArchived = model.isArchived
        let appGroupID = Self.appGroupIdentifier
        do {
            let alreadyExists = try await Task.detached(priority: .userInitiated) {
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
            model.alreadyInLibrary = alreadyExists
            model.state = .saved
            announceVoiceOver(alreadyExists ? "Already in ReaderPod." : "Saved to ReaderPod.")
        } catch ShareQueueError.appGroupUnavailable {
            Self.logger.info("App Group unavailable; prompting explicit Read Now & Save handoff")
            model.state = .needsAppHandoff
            announceVoiceOver("Not saved yet. Tap Read Now and Save to open in ReaderPod.")
        } catch {
            Self.logger.error("Share enqueue failed: \(error.localizedDescription, privacy: .public)")
            model.state = .failed("Unable to save offline right now. You can retry or tap Read Now & Save.")
            announceVoiceOver("Couldn't save offline. Retry or tap Read Now and Save.")
        }
    }

    private func persistMetadataUpdate() {
        guard !model.sharedURL.isEmpty, model.state == .saved else { return }
        let urlString = model.sharedURL
        Task {
            await writePendingImport(urlString: urlString)
        }
    }

    private func deleteAndDismiss() {
        let key = model.idempotencyKey
        let appGroupID = Self.appGroupIdentifier
        Task {
            _ = try? await Task.detached(priority: .userInitiated) {
                try Self.deletePendingImport(idempotencyKey: key, appGroupIdentifier: appGroupID)
            }.value
            announceVoiceOver("Removed from queue.")
            extensionContext?.completeRequest(returningItems: nil)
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
            extensionContext?.completeRequest(returningItems: nil)
            return
        }

        // Wait for UIApplication.open completion before completing the extension request
        // so the XPC process is never torn down mid-handoff.
        openViaResponderChain(url: targetURL) { [weak self] opened in
            guard let self else { return }
            if opened {
                self.extensionContext?.completeRequest(returningItems: nil)
            } else {
                self.model.openError = "Couldn't open ReaderPod automatically. Switch to ReaderPod to view your library."
                self.announceVoiceOver("Couldn't open ReaderPod automatically.")
            }
        }
    }

    private func openViaResponderChain(url: URL, completion: @escaping @MainActor (Bool) -> Void) {
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                application.open(url, options: [:]) { success in
                    Task { @MainActor in
                        completion(success)
                    }
                }
                return
            }
            responder = current.next
        }
        completion(false)
    }

    private func announceVoiceOver(_ message: String) {
        UIAccessibility.post(notification: .announcement, argument: message)
    }

    // MARK: - App Group Shared ReaderPodDatabase (Matches Main App Path + WAL Config)

    @discardableResult
    nonisolated public static func enqueuePendingImport(
        idempotencyKey: String,
        submittedURL: String,
        tags: [String],
        note: String,
        isFavorite: Bool = false,
        isArchived: Bool = false,
        appGroupIdentifier: String = ShareViewController.appGroupIdentifier
    ) throws -> Bool {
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
        return alreadyExists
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

    // MARK: - Multi-Provider URL & Title Extraction (URL, NSURL, String, UTF-8 Data, Plain Text)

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

        // Pass 1: inspect every UTType.url attachment (accepting URL, NSURL, String, UTF-8 Data; rejecting file://)
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            if let url = await Self.loadHTTPURL(from: provider, typeIdentifier: UTType.url.identifier) {
                return SharedPayload(url: url, title: rawTitle)
            }
        }

        // Pass 2: fallback to every UTType.plainText attachment
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            if let url = await Self.loadHTTPURL(from: provider, typeIdentifier: UTType.plainText.identifier) {
                return SharedPayload(url: url, title: rawTitle)
            }
        }

        return SharedPayload(url: nil, title: rawTitle)
    }

    private static func loadHTTPURL(from provider: NSItemProvider, typeIdentifier: String) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: typeIdentifier, options: nil) { item, _ in
                let resolved: URL? = {
                    if let url = item as? URL { return validHTTPURL(url) }
                    if let nsurl = item as? NSURL { return validHTTPURL(nsurl as URL) }
                    if let str = item as? String { return firstHTTPURL(in: str) }
                    if let data = item as? Data, let str = String(data: data, encoding: .utf8) {
                        return firstHTTPURL(in: str)
                    }
                    return nil
                }()
                continuation.resume(returning: resolved)
            }
        }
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

// MARK: - Instant Share Model & View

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
    var note: String = ""
    var isFavorite: Bool = false
    var isArchived: Bool = false
    var statusFeedback: String? = nil
    var openError: String? = nil
}

private struct InstantShareSheetView: View {
    @Bindable var model: InstantShareModel
    let onReadNow: () -> Void
    let onDelete: () -> Void
    let onUpdateMetadata: () -> Void
    let onRetry: () -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var activeEditor: InlineEditor? = nil
    @State private var draftInput: String = ""
    @State private var isConfirmingDelete: Bool = false
    @FocusState private var isDraftFocused: Bool

    private enum InlineEditor {
        case tag
        case note
    }

    private var canTapBackgroundToDismiss: Bool {
        switch model.state {
        case .saved, .noLink, .failed:
            return true
        case .saving, .needsAppHandoff:
            return false
        }
    }

    private var actionsDisabled: Bool {
        model.state == .saving
    }

    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                // Top-right close button (native sheet grabber is provided by sheetPresentationController)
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

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 14) {
                        // Tappable header region for tap-to-dismiss (isolated from interactive chips/note)
                        VStack(spacing: 12) {
                            if activeEditor == nil {
                                Image("BrandAppIcon")
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 64, height: 64)
                                    .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                                    .shadow(color: Color.black.opacity(0.14), radius: 8, y: 4)
                            }

                            statusHeader

                            if !model.displaySubtitle.isEmpty {
                                Text(model.displaySubtitle)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 20)
                            }

                            if let feedback = model.statusFeedback {
                                Text(feedback)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .transition(.opacity)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if activeEditor != nil {
                                isDraftFocused = false
                                activeEditor = nil
                            } else if canTapBackgroundToDismiss {
                                onDismiss()
                            }
                        }

                        if hasMetadataPreview {
                            metadataPreview
                        }
                    }
                    .padding(.top, 4)
                    .padding(.bottom, 12)
                }

                // Inline Tag / Note editor (auto-focused, Return commits, empty note clears)
                if let editor = activeEditor {
                    HStack(spacing: 8) {
                        TextField(
                            editor == .tag ? "Add tags (comma separated)…" : "Add quick note (leave empty to clear)…",
                            text: $draftInput
                        )
                        .textFieldStyle(.plain)
                        .submitLabel(.done)
                        .focused($isDraftFocused)
                        .onSubmit { commitInlineDraft(editor) }
                        .padding(.horizontal, 14)
                        .frame(height: 44)
                        .background(Color.primary.opacity(0.08), in: Capsule())

                        Button {
                            commitInlineDraft(editor)
                        } label: {
                            Text("Save")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color(uiColor: .systemBackground))
                                .padding(.horizontal, 16)
                                .frame(height: 44)
                                .background(Color.primary, in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)

                        Button {
                            isDraftFocused = false
                            activeEditor = nil
                            draftInput = ""
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 44, height: 44)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Cancel")
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)
                }

                // Primary CTA pill (flushes unsaved draft before handoff)
                VStack(spacing: 8) {
                    Button {
                        if let editor = activeEditor {
                            commitInlineDraft(editor)
                        }
                        switch model.state {
                        case .noLink:
                            onDismiss()
                        case .failed:
                            onReadNow()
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
                    .padding(.top, 8)
                    .padding(.bottom, 14)
                    .padding(.horizontal, 24)

                // Bottom quick actions (consistent disabled state during .saving; Remove hidden when unsaved)
                if model.state != .noLink {
                    HStack(spacing: 12) {
                        if model.state == .saved {
                            actionCircle(
                                icon: isConfirmingDelete ? "checkmark" : "trash",
                                label: isConfirmingDelete ? "Confirm" : "Remove",
                                active: isConfirmingDelete,
                                destructive: true
                            ) {
                                if isConfirmingDelete {
                                    onDelete()
                                } else {
                                    isConfirmingDelete = true
                                    model.statusFeedback = "Tap Confirm to remove from queue"
                                }
                            }
                        }

                        actionCircle(
                            icon: model.tags.isEmpty ? "tag" : "tag.fill",
                            label: "Tag",
                            active: !model.tags.isEmpty
                        ) {
                            isConfirmingDelete = false
                            draftInput = ""
                            if activeEditor == .tag {
                                isDraftFocused = false
                                activeEditor = nil
                            } else {
                                activeEditor = .tag
                                isDraftFocused = true
                            }
                        }

                        actionCircle(
                            icon: model.note.isEmpty ? "text.bubble" : "text.bubble.fill",
                            label: "Note",
                            active: !model.note.isEmpty
                        ) {
                            isConfirmingDelete = false
                            draftInput = model.note
                            if activeEditor == .note {
                                isDraftFocused = false
                                activeEditor = nil
                            } else {
                                activeEditor = .note
                                isDraftFocused = true
                            }
                        }

                        actionCircle(
                            icon: model.isFavorite ? "star.fill" : "star",
                            label: "Favorite",
                            active: model.isFavorite
                        ) {
                            isConfirmingDelete = false
                            model.isFavorite.toggle()
                            model.statusFeedback = model.isFavorite
                                ? (model.state == .saved ? "Added to Favorites" : "Will favorite on Read Now")
                                : "Removed from Favorites"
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
                                ? "Will save to Archive"
                                : "Will save to Queue"
                            onUpdateMetadata()
                        }
                    }
                    .disabled(actionsDisabled)
                    .opacity(actionsDisabled ? 0.45 : 1.0)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                }
            }
        }
        .sensoryFeedback(.success, trigger: model.state == .saved)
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
            Text(model.alreadyInLibrary ? "Already in ReaderPod" : "Saved to ReaderPod")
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
                            Label("Favorite", systemImage: "star.fill")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.primary.opacity(0.08), in: Capsule())
                        }
                        if model.isArchived {
                            Label("Archive", systemImage: "archivebox.fill")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.primary.opacity(0.08), in: Capsule())
                        }
                        ForEach(model.tags, id: \.self) { tag in
                            Button {
                                model.tags.removeAll { $0 == tag }
                                model.statusFeedback = "Removed #\(tag)"
                                onUpdateMetadata()
                            } label: {
                                HStack(spacing: 4) {
                                    Text("#\(tag)")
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
                    draftInput = model.note
                    activeEditor = .note
                    isDraftFocused = true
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

    private var primaryButtonTitle: String {
        switch model.state {
        case .noLink: return "Dismiss"
        case .needsAppHandoff, .failed: return "Read Now & Save"
        default: return "Read Now"
        }
    }

    private var dismissHint: String {
        switch model.state {
        case .needsAppHandoff:
            return "Dismissing won't save — tap Read Now & Save to open in ReaderPod"
        case .noLink:
            return "Tap above to close"
        case .failed:
            return "Tap Read Now & Save to open directly in ReaderPod"
        default:
            return "Tap above to dismiss"
        }
    }

    private func commitInlineDraft(_ editor: InlineEditor) {
        let trimmed = draftInput.trimmingCharacters(in: .whitespacesAndNewlines)
        switch editor {
        case .tag:
            let parts = trimmed
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
            var addedCount = 0
            for tag in parts {
                if !model.tags.contains(tag) {
                    model.tags.append(tag)
                    addedCount += 1
                }
            }
            if addedCount > 0 {
                let prefix = model.state == .saved ? "Added" : "Queued"
                model.statusFeedback = addedCount > 1 ? "\(prefix) \(addedCount) tags" : "\(prefix) #\(parts.last ?? "")"
            }
        case .note:
            if trimmed.isEmpty {
                if !model.note.isEmpty {
                    model.note = ""
                    model.statusFeedback = "Note cleared"
                }
            } else {
                model.note = trimmed
                model.statusFeedback = model.state == .saved ? "Note saved" : "Note ready for Read Now"
            }
        }
        isDraftFocused = false
        activeEditor = nil
        draftInput = ""
        onUpdateMetadata()
    }

    private func actionCircle(
        icon: String,
        label: String,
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
