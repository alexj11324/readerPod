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
                self.model.state = .noLink
                return
            }
            self.model.sharedURL = url.absoluteString
            self.model.displayHost = Self.cleanHost(from: url)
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
            // H1/H5/H9: Never falsely claim "Saved" when the shared App Group container is unavailable.
            // Guide the user transparently to tap Read Now to complete the save via readerpod://save.
            Self.logger.info("App Group unavailable; prompting Read Now handoff for \(urlString, privacy: .public)")
            model.state = .needsAppHandoff
        } catch {
            Self.logger.error("Share enqueue failed: \(error.localizedDescription, privacy: .public)")
            model.state = .failed(error.localizedDescription)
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
            extensionContext?.completeRequest(returningItems: nil)
        }
    }

    private func openInMainApp() {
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

    nonisolated private static func cleanHost(from url: URL) -> String {
        let host = (url.host ?? url.absoluteString).lowercased()
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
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
        case needsAppHandoff
        case noLink
        case failed(String)
    }

    var state: SaveState = .saving
    var sharedURL: String = ""
    var displayHost: String = ""
    var idempotencyKey: String = UUID().uuidString.lowercased()
    var tags: [String] = []
    var note: String = ""
    var isFavorite: Bool = false
    var isArchived: Bool = false
    var statusFeedback: String? = nil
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
    @FocusState private var isDraftFocused: Bool

    private enum InlineEditor {
        case tag
        case note
    }

    private var canOpenInApp: Bool {
        !model.sharedURL.isEmpty && model.state != .saving && model.state != .noLink
    }

    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                // H4: Standard iOS sheet grabber + top-right close button
                ZStack {
                    Capsule()
                        .fill(Color.primary.opacity(0.22))
                        .frame(width: 36, height: 5)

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
                }
                .padding(.top, 8)
                .padding(.horizontal, 16)

                // H3: Full center region is tap-to-dismiss (or closes keyboard first if editing)
                VStack(spacing: 14) {
                    Spacer(minLength: 12)

                    if activeEditor == nil {
                        Image("BrandAppIcon")
                            .resizable()
                            .scaledToFill()
                            .frame(width: 68, height: 68)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .shadow(color: Color.black.opacity(0.14), radius: 10, y: 4)
                    }

                    statusHeader

                    // H6: Show recognized domain so user knows what was captured
                    if !model.displayHost.isEmpty {
                        Text(model.displayHost)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }

                    // H1/H6: Show live feedback & saved tag chips / note preview
                    if let feedback = model.statusFeedback {
                        Text(feedback)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .transition(.opacity)
                    }

                    if !model.tags.isEmpty || !model.note.isEmpty {
                        metadataPreview
                    }

                    Spacer(minLength: 12)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture {
                    if activeEditor != nil {
                        isDraftFocused = false
                        activeEditor = nil
                    } else if model.state == .saved || model.state == .noLink {
                        onDismiss()
                    }
                }

                // H3/H7: Auto-focused inline Tag / Note editor with keyboard Return submit & Cancel
                if let editor = activeEditor {
                    HStack(spacing: 8) {
                        TextField(
                            editor == .tag ? "Add tags (comma separated)…" : "Add quick note…",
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
                    .padding(.bottom, 14)
                }

                // Primary CTA pill: Read Now / Retry / Dismiss
                Button {
                    switch model.state {
                    case .failed:
                        onRetry()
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
                .padding(.horizontal, 24)

                Text(dismissHint)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 10)
                    .padding(.bottom, 20)
                    .padding(.horizontal, 24)

                // H4/H10: Bottom 5 quick actions with crisp icons + subtle labels
                if model.state != .noLink {
                    HStack(spacing: 14) {
                        actionCircle(icon: "trash", label: "Delete", active: false, destructive: true) {
                            onDelete()
                        }
                        actionCircle(
                            icon: model.tags.isEmpty ? "tag" : "tag.fill",
                            label: "Tag",
                            active: !model.tags.isEmpty
                        ) {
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
                            model.isFavorite.toggle()
                            model.statusFeedback = model.isFavorite ? "Added to Favorites" : "Removed from Favorites"
                            onUpdateMetadata()
                        }
                        actionCircle(
                            icon: model.isArchived ? "archivebox.fill" : "archivebox",
                            label: "Archive",
                            active: model.isArchived
                        ) {
                            model.isArchived.toggle()
                            model.statusFeedback = model.isArchived ? "Will save to Archive" : "Will save to Queue"
                            onUpdateMetadata()
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 26)
                }
            }
        }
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
            Text("Saved to ReaderPod")
                .font(.title3.weight(.bold))
                .foregroundStyle(.primary)
        case .needsAppHandoff:
            Text("Ready to Save")
                .font(.title3.weight(.bold))
                .foregroundStyle(.primary)
        case .noLink:
            VStack(spacing: 6) {
                Text("No Web Link Found")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.primary)
                Text("Share an article or post URL to save it to ReaderPod.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            }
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

    @ViewBuilder
    private var metadataPreview: some View {
        VStack(spacing: 8) {
            if !model.tags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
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
                Text("\"\(model.note)\"")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            }
        }
    }

    private var isPrimaryProminent: Bool {
        model.state == .needsAppHandoff
    }

    private var primaryButtonTitle: String {
        switch model.state {
        case .failed: return "Retry"
        case .noLink: return "Dismiss"
        case .needsAppHandoff: return "Read Now & Save"
        default: return "Read Now"
        }
    }

    private var dismissHint: String {
        switch model.state {
        case .needsAppHandoff:
            return "Tap Read Now & Save to open in ReaderPod"
        case .noLink:
            return "Tap anywhere to close"
        default:
            return "Tap anywhere to dismiss"
        }
    }

    private func commitInlineDraft(_ editor: InlineEditor) {
        let trimmed = draftInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            isDraftFocused = false
            activeEditor = nil
            return
        }
        switch editor {
        case .tag:
            let parts = trimmed
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            for tag in parts {
                if !model.tags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
                    model.tags.append(tag)
                }
            }
            model.statusFeedback = parts.count > 1 ? "Added \(parts.count) tags" : "Tag added"
        case .note:
            model.note = trimmed
            model.statusFeedback = "Note saved"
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
                            ? Color.primary
                            : (colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.06)),
                        in: Circle()
                    )

                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .frame(minWidth: 52, minHeight: 64)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}
