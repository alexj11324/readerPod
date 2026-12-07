import Foundation
import GRDB
import ReaderPodCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Native iOS/iPadOS Share Extension that captures a shared URL with optional tags, note,
/// and X outbound-link choice, persists it synchronously to the App Group `pending_import_queue`,
/// and dismisses in < 1s without waiting for remote parsing.
@MainActor
public final class ShareViewController: UIViewController {
    public static let appGroupIdentifier = "group.app.readerpod.shared"

    private var hostingController: UIHostingController<ShareExtensionComposerView>?

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        extractSharedURL { [weak self] sharedURL in
            guard let self else { return }
            self.presentComposer(initialURL: sharedURL)
        }
    }

    private func presentComposer(initialURL: URL?) {
        let composer = ShareExtensionComposerView(
            initialURLString: initialURL?.absoluteString ?? "",
            onSave: { [weak self] payload in
                self?.enqueueAndDismiss(payload: payload)
            },
            onCancel: { [weak self] in
                self?.extensionContext?.cancelRequest(
                    withError: NSError(domain: "app.readerpod.share", code: NSUserCancelledError)
                )
            }
        )

        let host = UIHostingController(rootView: composer)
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

    /// Writes the pending import intent synchronously into the shared App Group GRDB SQLite WAL queue
    /// and immediately dismisses the share sheet without blocking on network requests.
    private func enqueueAndDismiss(payload: ShareImportDraft) {
        do {
            try Self.enqueuePendingImport(payload, appGroupIdentifier: Self.appGroupIdentifier)
        } catch {
            // Even if local App Group storage is unavailable in an unconfigured sandbox,
            // never hang the system share sheet.
        }
        extensionContext?.completeRequest(returningItems: nil)
    }

    public static func enqueuePendingImport(
        _ payload: ShareImportDraft,
        appGroupIdentifier: String = ShareViewController.appGroupIdentifier
    ) throws {
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupIdentifier
        ) else {
            return
        }

        let dbURL = containerURL.appendingPathComponent("readerpod.sqlite", isDirectory: false)
        var config = Configuration()
        config.busyMode = .timeout(0.4)
        let pool = try DatabasePool(path: dbURL.path, configuration: config)
        let database = try ReaderPodDatabase(dbWriter: pool)

        let tagsData = try JSONEncoder().encode(payload.normalizedTags)
        let tagsJSON = String(data: tagsData, encoding: .utf8) ?? "[]"

        try database.dbWriter.write { db in
            try db.execute(
                sql: """
                    INSERT OR REPLACE INTO pending_import_queue
                    (idempotencyKey, submittedURL, tagsJSON, note, xSaveMode, createdAt, retryCount)
                    VALUES (?, ?, ?, ?, ?, ?, 0)
                """,
                arguments: [
                    payload.idempotencyKey,
                    payload.submittedURL,
                    tagsJSON,
                    payload.note,
                    payload.xSaveMode?.rawValue,
                    Date()
                ]
            )
        }
    }

    private func extractSharedURL(completion: @escaping @MainActor (URL?) -> Void) {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else {
            completion(nil)
            return
        }

        let providers = items.compactMap(\.attachments).flatMap { $0 }

        if let urlProvider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.url.identifier) }) {
            urlProvider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                let resolved = (item as? URL) ?? (item as? String).flatMap(URL.init(string:))
                Task { @MainActor in
                    completion(resolved)
                }
            }
            return
        }

        if let textProvider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) }) {
            textProvider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                let text = item as? String ?? ""
                let resolved = Self.firstHTTPURL(in: text)
                Task { @MainActor in
                    completion(resolved)
                }
            }
            return
        }

        completion(nil)
    }

    private nonisolated static func firstHTTPURL(in text: String) -> URL? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return detector.matches(in: text, options: [], range: range)
            .compactMap(\.url)
            .first { url in
                let scheme = url.scheme?.lowercased()
                return scheme == "http" || scheme == "https"
            }
    }
}

// MARK: - Share Extension Draft & SwiftUI Composer

public enum ShareXSaveMode: String, CaseIterable, Identifiable, Sendable {
    case post
    case linkedArticle = "linked_article"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .post: return "Save X Post / Thread"
        case .linkedArticle: return "Follow & Save Linked Article"
        }
    }
}

public struct ShareImportDraft: Sendable {
    public let idempotencyKey: String
    public let submittedURL: String
    public let normalizedTags: [String]
    public let note: String
    public let xSaveMode: ShareXSaveMode?

    public init(
        idempotencyKey: String = UUID().uuidString,
        submittedURL: String,
        tagsInput: String,
        note: String,
        xSaveMode: ShareXSaveMode?
    ) {
        self.idempotencyKey = idempotencyKey
        self.submittedURL = submittedURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.normalizedTags = tagsInput
            .split(separator: ",")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        self.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        self.xSaveMode = xSaveMode
    }
}

public struct ShareExtensionComposerView: View {
    public let onSave: (ShareImportDraft) -> Void
    public let onCancel: () -> Void

    @State private var urlString: String
    @State private var tagsInput: String = ""
    @State private var noteInput: String = ""
    @State private var xSaveMode: ShareXSaveMode = .post

    public init(
        initialURLString: String,
        onSave: @escaping (ShareImportDraft) -> Void,
        onCancel: @escaping () -> Void
    ) {
        _urlString = State(initialValue: initialURLString)
        self.onSave = onSave
        self.onCancel = onCancel
    }

    private var isValidHTTPURL: Bool {
        guard let parsed = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parsed.host,
              !host.isEmpty else {
            return false
        }
        return true
    }

    private var isXURL: Bool {
        let lower = urlString.lowercased()
        return lower.contains("x.com/") || lower.contains("twitter.com/")
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("Save to ReaderPod Queue") {
                    TextField("https://example.com/article", text: $urlString)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Shared link URL")
                }

                if isXURL {
                    Section("X Post / Thread Choice") {
                        Picker("What should ReaderPod save?", selection: $xSaveMode) {
                            ForEach(ShareXSaveMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.inline)
                    }
                }

                Section("Optional Tags & Note") {
                    TextField("Tags (comma separated)", text: $tagsInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Optional tags")

                    TextField("Quick note", text: $noteInput, axis: .vertical)
                        .lineLimit(2...4)
                        .accessibilityLabel("Optional note")
                }

                Section {
                    Text("Saves immediately to your offline Queue and syncs in the background.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Save to Queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let draft = ShareImportDraft(
                            submittedURL: urlString,
                            tagsInput: tagsInput,
                            note: noteInput,
                            xSaveMode: isXURL ? xSaveMode : nil
                        )
                        onSave(draft)
                    }
                    .disabled(!isValidHTTPURL)
                }
            }
        }
    }
}
