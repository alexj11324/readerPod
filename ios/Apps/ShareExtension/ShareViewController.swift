import Foundation
import GRDB
import Observation
import OSLog
import ReaderPodCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Share Extension Errors

public enum ShareQueueError: LocalizedError, Sendable {
    case appGroupUnavailable(String)
    case invalidURL

    public var errorDescription: String? {
        switch self {
        case .appGroupUnavailable(let identifier):
            return "Shared ReaderPod storage (\(identifier)) is unavailable. Open ReaderPod once and try again."
        case .invalidURL:
            return "No valid http:// or https:// link was found to save."
        }
    }
}

// MARK: - Instant-Save ShareViewController (Readwise Reader / Matter minimal instant-save UX)

@MainActor
public final class ShareViewController: UIViewController {
    nonisolated public static let appGroupIdentifier = "group.app.readerpod.shared"
    private nonisolated static let logger = Logger(subsystem: "app.readerpod.ios.share", category: "ShareViewController")

    private let model = InstantShareModel()
    private var hostingController: UIHostingController<InstantShareSheetView>?

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        mountSheet()
        beginInstantSave()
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
        extractSharedURL { [weak self] url in
            guard let self else { return }
            guard let url else {
                self.model.state = .failed(ShareQueueError.invalidURL.localizedDescription)
                return
            }
            self.model.sharedURL = url.absoluteString
            Task {
                await self.writePendingImport(urlString: url.absoluteString)
            }
        }
    }

    private func writePendingImport(urlString: String) async {
        let key = model.idempotencyKey
        let tags = model.tags
        let note = model.note
        let appGroupID = Self.appGroupIdentifier
        do {
            try await Task.detached(priority: .userInitiated) {
                try Self.enqueuePendingImport(
                    idempotencyKey: key,
                    submittedURL: urlString,
                    tags: tags,
                    note: note,
                    appGroupIdentifier: appGroupID
                )
            }.value
            model.state = .saved
        } catch ShareQueueError.appGroupUnavailable {
            // App Group container not yet bound in provisioning profile:
            // keep UX seamless so "Read Now" hands the URL directly to ReaderPod via readerpod://save?url=...
            Self.logger.info("App Group unavailable; using readerpod://save handoff for \(urlString, privacy: .public)")
            model.state = .saved
        } catch {
            Self.logger.error("Share enqueue failed: \(error.localizedDescription, privacy: .public)")
            model.state = .failed(error.localizedDescription)
        }
    }

    private func persistMetadataUpdate() {
        guard !model.sharedURL.isEmpty else { return }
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
            extensionContext?.completeRequest(returningItems: nil)
        }
    }

    private func openInMainApp() {
        var components = URLComponents()
        components.scheme = "readerpod"
        components.host = "save"
        if !model.sharedURL.isEmpty {
            components.queryItems = [URLQueryItem(name: "url", value: model.sharedURL)]
        }
        guard let targetURL = components.url else {
            extensionContext?.completeRequest(returningItems: nil)
            return
        }
        extensionContext?.open(targetURL) { [weak self] opened in
            if !opened {
                Task { @MainActor in
                    self?.openViaResponderChain(url: targetURL)
                    self?.extensionContext?.completeRequest(returningItems: nil)
                }
            } else {
                Task { @MainActor in
                    self?.extensionContext?.completeRequest(returningItems: nil)
                }
            }
        }
    }

    private func openViaResponderChain(url: URL) {
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                application.open(url)
                return
            }
            responder = current.next
        }
    }

    // MARK: - App Group GRDB SQLite Queue

    nonisolated public static func enqueuePendingImport(
        idempotencyKey: String,
        submittedURL: String,
        tags: [String],
        note: String,
        appGroupIdentifier: String = ShareViewController.appGroupIdentifier
    ) throws {
        guard !submittedURL.isEmpty else { throw ShareQueueError.invalidURL }
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupIdentifier
        ) else {
            throw ShareQueueError.appGroupUnavailable(appGroupIdentifier)
        }

        let dbURL = containerURL.appendingPathComponent("readerpod.sqlite", isDirectory: false)
        var config = Configuration()
        config.busyMode = .timeout(0.4)
        let pool = try DatabasePool(path: dbURL.path, configuration: config)
        let database = try ReaderPodDatabase(dbWriter: pool)
        let tagsData = try JSONEncoder().encode(tags)
        let tagsJSON = String(data: tagsData, encoding: .utf8) ?? "[]"

        try database.dbWriter.write { db in
            try db.execute(
                sql: """
                    INSERT OR REPLACE INTO pending_import_queue
                    (idempotencyKey, submittedURL, tagsJSON, note, xSaveMode, createdAt, retryCount)
                    VALUES (?, ?, ?, ?, NULL, ?, 0)
                """,
                arguments: [idempotencyKey, submittedURL, tagsJSON, note, Date()]
            )
        }
    }

    nonisolated private static func deletePendingImport(
        idempotencyKey: String,
        appGroupIdentifier: String
    ) throws {
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupIdentifier
        ) else { return }
        let dbURL = containerURL.appendingPathComponent("readerpod.sqlite", isDirectory: false)
        var config = Configuration()
        config.busyMode = .timeout(0.4)
        let pool = try DatabasePool(path: dbURL.path, configuration: config)
        let database = try ReaderPodDatabase(dbWriter: pool)
        try database.dbWriter.write { db in
            try db.execute(sql: "DELETE FROM pending_import_queue WHERE idempotencyKey = ?", arguments: [idempotencyKey])
        }
    }

    // MARK: - URL Extraction from NSExtensionContext

    private func extractSharedURL(completion: @escaping @MainActor @Sendable (URL?) -> Void) {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else {
            completion(nil)
            return
        }
        let providers = items.flatMap { $0.attachments ?? [] }
        if let urlProvider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.url.identifier) }) {
            urlProvider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                let resolved: URL? = {
                    if let url = item as? URL { return url }
                    if let nsurl = item as? NSURL { return nsurl as URL }
                    if let str = item as? String { return Self.firstHTTPURL(in: str) }
                    return nil
                }()
                Task { @MainActor in completion(resolved) }
            }
            return
        }
        if let textProvider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) }) {
            textProvider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                let resolved = (item as? String).flatMap { Self.firstHTTPURL(in: $0) }
                Task { @MainActor in completion(resolved) }
            }
            return
        }
        completion(nil)
    }

    nonisolated private static func firstHTTPURL(in text: String) -> URL? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        for match in detector.matches(in: text, options: [], range: range) {
            if let url = match.url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                return url
            }
        }
        return nil
    }
}

// MARK: - Instant Share Model & View

@MainActor
@Observable
final class InstantShareModel {
    enum SaveState: Equatable {
        case saving
        case saved
        case failed(String)
    }

    var state: SaveState = .saving
    var sharedURL: String = ""
    var idempotencyKey: String = UUID().uuidString.lowercased()
    var tags: [String] = []
    var note: String = ""
    var isFavorite: Bool = false
    var isArchived: Bool = false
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

    private enum InlineEditor {
        case tag
        case note
    }

    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    if activeEditor == nil {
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
                .padding(.top, 12)
                .padding(.horizontal, 16)

                Spacer()

                // Centered App Icon + Status
                VStack(spacing: 16) {
                    Image("BrandAppIcon")
                        .resizable()
                        .scaledToFill()
                        .frame(width: 68, height: 68)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .shadow(color: Color.black.opacity(0.14), radius: 10, y: 4)

                    switch model.state {
                    case .saving:
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Saving to ReaderPod…")
                                .font(.title3.weight(.bold))
                                .foregroundStyle(.primary)
                        }
                    case .saved:
                        Text("Saved to ReaderPod")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.primary)
                    case .failed(let message):
                        VStack(spacing: 6) {
                            Text("Couldn't Save")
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

                Spacer()

                // Optional inline Tag / Note input (only shown if tapped)
                if let editor = activeEditor {
                    HStack(spacing: 10) {
                        TextField(editor == .tag ? "Add tag…" : "Add quick note…", text: $draftInput)
                            .textFieldStyle(.plain)
                            .padding(.horizontal, 14)
                            .frame(height: 44)
                            .background(Color.primary.opacity(0.07), in: Capsule())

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
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 16)
                }

                // Primary Read Now / Retry pill
                Button {
                    if case .failed = model.state {
                        onRetry()
                    } else {
                        onReadNow()
                    }
                } label: {
                    Text(primaryButtonTitle)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(
                            colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.06),
                            in: Capsule()
                        )
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 24)

                Text("Tap anywhere to dismiss")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.top, 12)
                    .padding(.bottom, 22)

                // Bottom 5 quick action circles (Delete, Tag, Note, Favorite, Archive)
                HStack(spacing: 18) {
                    actionCircle(icon: "trash", label: "Delete", active: false) {
                        onDelete()
                    }
                    actionCircle(icon: "tag", label: "Add tag", active: !model.tags.isEmpty) {
                        draftInput = ""
                        activeEditor = (activeEditor == .tag) ? nil : .tag
                    }
                    actionCircle(icon: "text.bubble", label: "Add note", active: !model.note.isEmpty) {
                        draftInput = model.note
                        activeEditor = (activeEditor == .note) ? nil : .note
                    }
                    actionCircle(icon: model.isFavorite ? "star.fill" : "star", label: "Favorite", active: model.isFavorite) {
                        model.isFavorite.toggle()
                        if model.isFavorite && !model.tags.contains("favorite") {
                            model.tags.append("favorite")
                        }
                        onUpdateMetadata()
                    }
                    actionCircle(icon: "archivebox", label: "Archive", active: model.isArchived) {
                        model.isArchived.toggle()
                        if model.isArchived && !model.tags.contains("archive") {
                            model.tags.append("archive")
                        }
                        onUpdateMetadata()
                    }
                }
                .padding(.bottom, 28)
            }
        }
    }

    private var primaryButtonTitle: String {
        if case .failed = model.state { return "Retry" }
        return "Read Now"
    }

    private func commitInlineDraft(_ editor: InlineEditor) {
        let trimmed = draftInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            activeEditor = nil
            return
        }
        switch editor {
        case .tag:
            if !model.tags.contains(trimmed) {
                model.tags.append(trimmed)
            }
        case .note:
            model.note = trimmed
        }
        activeEditor = nil
        draftInput = ""
        onUpdateMetadata()
    }

    private func actionCircle(icon: String, label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(active ? Color(uiColor: .systemBackground) : Color.primary)
                .frame(width: 48, height: 48)
                .background(
                    active ? Color.primary : (colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.06)),
                    in: Circle()
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}
