import Foundation
import GRDB
import LinkPresentation
import Observation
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
            return "Enter a valid http:// or https:// link before saving to your queue."
        }
    }
}

// MARK: - ShareViewController

/// Native iOS/iPadOS Share Extension that captures a shared URL with optional tags, note,
/// and X outbound-link choice, persists it to the App Group `pending_import_queue`,
/// and dismisses cleanly without waiting for remote parsing.
@MainActor
public final class ShareViewController: UIViewController {
    nonisolated public static let appGroupIdentifier = "group.app.readerpod.shared"

    private let composerModel = ShareComposerModel()
    private var hostingController: UIHostingController<ShareExtensionComposerView>?

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        mountComposerImmediately()

        extractSharedURL { [weak self] extraction in
            guard let self else { return }
            self.composerModel.applyExtracted(
                url: extraction.url,
                initialTitle: extraction.initialTitle
            )
        }
    }

    private func mountComposerImmediately() {
        let composer = ShareExtensionComposerView(
            model: composerModel,
            onSave: { [weak self] payload in
                guard let self else { return }
                try await self.enqueueAndDismiss(payload: payload)
            },
            onCancel: { [weak self] in
                self?.extensionContext?.cancelRequest(
                    withError: NSError(domain: "app.readerpod.share", code: NSUserCancelledError)
                )
            }
        )

        let host = UIHostingController(rootView: composer)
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

    /// Writes the pending import intent into the shared App Group GRDB SQLite WAL queue
    /// and dismisses the share sheet only on success. Errors propagate to the SwiftUI alert.
    private func enqueueAndDismiss(payload: ShareImportDraft) async throws {
        let appGroupID = Self.appGroupIdentifier
        try await Task.detached(priority: .userInitiated) {
            try Self.enqueuePendingImport(payload, appGroupIdentifier: appGroupID)
        }.value
        extensionContext?.completeRequest(returningItems: nil)
    }

    nonisolated public static func enqueuePendingImport(
        _ payload: ShareImportDraft,
        appGroupIdentifier: String = ShareViewController.appGroupIdentifier
    ) throws {
        guard !payload.submittedURL.isEmpty else {
            throw ShareQueueError.invalidURL
        }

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

    private struct SharedExtractionResult: Sendable {
        let url: URL?
        let initialTitle: String?
    }

    private func extractSharedURL(completion: @escaping @MainActor @Sendable (SharedExtractionResult) -> Void) {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else {
            completion(SharedExtractionResult(url: nil, initialTitle: nil))
            return
        }

        let initialTitle = Self.extractInitialTitle(from: items)
        let providers = items.compactMap(\.attachments).flatMap { $0 }

        if let urlProvider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.url.identifier) }) {
            urlProvider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { [weak self] item, _ in
                let resolved = Self.resolveURL(from: item)
                Task { @MainActor in
                    if let resolved {
                        let cleanedTitle = Self.cleanedInitialTitle(initialTitle, matching: resolved)
                        completion(SharedExtractionResult(url: resolved, initialTitle: cleanedTitle))
                    } else if let self {
                        self.extractFallbackPlainText(initialTitle: initialTitle, completion: completion)
                    } else {
                        completion(SharedExtractionResult(url: nil, initialTitle: initialTitle))
                    }
                }
            }
            return
        }

        extractFallbackPlainText(initialTitle: initialTitle, completion: completion)
    }

    private func extractFallbackPlainText(
        initialTitle: String?,
        completion: @escaping @MainActor @Sendable (SharedExtractionResult) -> Void
    ) {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else {
            completion(SharedExtractionResult(url: nil, initialTitle: initialTitle))
            return
        }
        let providers = items.compactMap(\.attachments).flatMap { $0 }
        guard let textProvider = providers.first(where: {
            $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
        }) else {
            completion(SharedExtractionResult(url: nil, initialTitle: initialTitle))
            return
        }

        textProvider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
            let resolved = Self.resolveURLFromPlainText(item)
            let cleanedTitle = Self.cleanedInitialTitle(initialTitle, matching: resolved)
            Task { @MainActor in
                completion(SharedExtractionResult(url: resolved, initialTitle: cleanedTitle))
            }
        }
    }

    private static func extractInitialTitle(from items: [NSExtensionItem]) -> String? {
        for item in items {
            if let title = normalizedNonEmpty(item.attributedTitle?.string), !Self.looksLikeRawURL(title) {
                return title
            }
        }
        for item in items {
            if let contentText = normalizedNonEmpty(item.attributedContentText?.string), !Self.looksLikeRawURL(contentText) {
                return contentText
            }
        }
        return nil
    }

    private nonisolated static func normalizedNonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private nonisolated static func looksLikeRawURL(_ text: String) -> Bool {
        let lower = text.lowercased()
        return (lower.hasPrefix("http://") || lower.hasPrefix("https://")) && !text.contains(" ")
    }

    private nonisolated static func cleanedInitialTitle(_ title: String?, matching url: URL?) -> String? {
        guard let title = normalizedNonEmpty(title) else { return nil }
        if let urlString = url?.absoluteString, title.caseInsensitiveCompare(urlString) == .orderedSame {
            return nil
        }
        return title
    }

    private nonisolated static func resolveURL(from item: NSSecureCoding?) -> URL? {
        if let url = item as? URL {
            return url
        }
        if let data = item as? Data {
            if let url = URL(dataRepresentation: data, relativeTo: nil) {
                return url
            }
            if let utf8 = String(data: data, encoding: .utf8) {
                let trimmed = utf8.trimmingCharacters(in: .whitespacesAndNewlines)
                return URL(string: trimmed) ?? firstHTTPURL(in: trimmed)
            }
        }
        if let string = item as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return URL(string: trimmed) ?? firstHTTPURL(in: trimmed)
        }
        return nil
    }

    private nonisolated static func resolveURLFromPlainText(_ item: NSSecureCoding?) -> URL? {
        if let text = item as? String {
            return firstHTTPURL(in: text)
        }
        if let data = item as? Data, let text = String(data: data, encoding: .utf8) {
            return firstHTTPURL(in: text)
        }
        return nil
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

// MARK: - Share Extension Draft & Source Metadata

public enum ShareXSaveMode: String, CaseIterable, Identifiable, Sendable {
    case post
    case linkedArticle = "linked_article"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .post: return "Save X Post"
        case .linkedArticle: return "Save Linked Article"
        }
    }

    public var systemImage: String {
        switch self {
        case .post: return "bubble.left.and.text.bubble.right"
        case .linkedArticle: return "doc.text"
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
        let parsedTags = tagsInput
            .split(separator: ",")
            .map { String($0) }
        self.init(
            idempotencyKey: idempotencyKey,
            submittedURL: submittedURL,
            tags: parsedTags,
            note: note,
            xSaveMode: xSaveMode
        )
    }

    public init(
        idempotencyKey: String = UUID().uuidString,
        submittedURL: String,
        tags: [String],
        note: String,
        xSaveMode: ShareXSaveMode?
    ) {
        self.idempotencyKey = idempotencyKey
        self.submittedURL = submittedURL.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen = Set<String>()
        var uniqueTags: [String] = []
        for raw in tags {
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !cleaned.isEmpty, seen.insert(cleaned).inserted else { continue }
            uniqueTags.append(cleaned)
        }
        self.normalizedTags = uniqueTags
        self.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        self.xSaveMode = xSaveMode
    }
}

private struct ShareSourceDescriptor: Equatable {
    let cleanHost: String?
    let brandAssetName: String?
    let contentTypeLabel: String
    let isXURL: Bool

    static func describe(url: URL?) -> ShareSourceDescriptor {
        guard let url, let rawHost = url.host?.lowercased(), !rawHost.isEmpty else {
            return ShareSourceDescriptor(
                cleanHost: nil,
                brandAssetName: nil,
                contentTypeLabel: "Article",
                isXURL: false
            )
        }

        let cleanHost = stripCommonSubdomains(rawHost)

        if matchesDomain(cleanHost, "x.com")
            || matchesDomain(cleanHost, "twitter.com")
            || matchesDomain(cleanHost, "fxtwitter.com")
            || matchesDomain(cleanHost, "vxtwitter.com") {
            return ShareSourceDescriptor(
                cleanHost: cleanHost,
                brandAssetName: "BrandX",
                contentTypeLabel: "X Post",
                isXURL: true
            )
        }

        if matchesDomain(cleanHost, "youtube.com") || matchesDomain(cleanHost, "youtu.be") {
            return ShareSourceDescriptor(
                cleanHost: cleanHost,
                brandAssetName: "BrandYouTube",
                contentTypeLabel: "YouTube",
                isXURL: false
            )
        }

        if matchesDomain(cleanHost, "podcasts.apple.com") {
            return ShareSourceDescriptor(
                cleanHost: cleanHost,
                brandAssetName: "BrandPodcasts",
                contentTypeLabel: "Podcast",
                isXURL: false
            )
        }

        if matchesDomain(cleanHost, "substack.com") {
            return ShareSourceDescriptor(
                cleanHost: cleanHost,
                brandAssetName: "BrandSubstack",
                contentTypeLabel: "Article",
                isXURL: false
            )
        }

        if matchesDomain(cleanHost, "nytimes.com") {
            return ShareSourceDescriptor(
                cleanHost: cleanHost,
                brandAssetName: "BrandNYT",
                contentTypeLabel: "Article",
                isXURL: false
            )
        }

        if matchesDomain(cleanHost, "theatlantic.com") {
            return ShareSourceDescriptor(
                cleanHost: cleanHost,
                brandAssetName: "BrandAtlantic",
                contentTypeLabel: "Article",
                isXURL: false
            )
        }

        if matchesDomain(cleanHost, "wordpress.com") {
            return ShareSourceDescriptor(
                cleanHost: cleanHost,
                brandAssetName: "BrandWordPress",
                contentTypeLabel: "Article",
                isXURL: false
            )
        }

        if url.pathExtension.lowercased() == "pdf" {
            return ShareSourceDescriptor(
                cleanHost: cleanHost,
                brandAssetName: "BrandPDF",
                contentTypeLabel: "PDF",
                isXURL: false
            )
        }

        return ShareSourceDescriptor(
            cleanHost: cleanHost,
            brandAssetName: nil,
            contentTypeLabel: "Article",
            isXURL: false
        )
    }

    private static func stripCommonSubdomains(_ host: String) -> String {
        for prefix in ["www.", "m.", "mobile."] {
            if host.hasPrefix(prefix) {
                return String(host.dropFirst(prefix.count))
            }
        }
        return host
    }

    private static func matchesDomain(_ host: String, _ domain: String) -> Bool {
        host == domain || host.hasSuffix(".\(domain)")
    }
}

// MARK: - Observable Composer Model

@MainActor
@Observable
public final class ShareComposerModel {
    public var urlString: String
    public var title: String?
    public var tags: [String] = []
    public var noteInput: String = ""
    public var xSaveMode: ShareXSaveMode = .post
    public var isExtracting: Bool
    public var isEnrichingMetadata: Bool = false

    @ObservationIgnored
    private var metadataTask: Task<Void, Never>?
    @ObservationIgnored
    private var lastEnrichedURLString: String?

    public init(
        initialURLString: String = "",
        initialTitle: String? = nil,
        isExtracting: Bool = true
    ) {
        self.urlString = initialURLString
        self.title = initialTitle
        self.isExtracting = isExtracting
    }

    public func applyExtracted(url: URL?, initialTitle: String?) {
        if let url {
            self.urlString = url.absoluteString
        }
        if let initialTitle, !initialTitle.isEmpty {
            self.title = initialTitle
        }
        self.isExtracting = false
        refreshMetadataIfNeeded(force: true)
    }

    public func refreshMetadataIfNeeded(force: Bool = false) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = Self.validHTTPURL(from: trimmed) else {
            metadataTask?.cancel()
            metadataTask = nil
            isEnrichingMetadata = false
            return
        }

        if !force, lastEnrichedURLString == parsed.absoluteString {
            return
        }

        lastEnrichedURLString = parsed.absoluteString
        metadataTask?.cancel()
        isEnrichingMetadata = true

        let targetURLString = parsed.absoluteString
        metadataTask = Task { [weak self] in
            let fetchedTitle = await Self.fetchPageTitle(for: parsed)
            guard !Task.isCancelled, let self else { return }
            let currentTrimmed = self.urlString.trimmingCharacters(in: .whitespacesAndNewlines)
            if currentTrimmed == targetURLString, let fetchedTitle, !fetchedTitle.isEmpty {
                self.title = fetchedTitle
            }
            self.isEnrichingMetadata = false
        }
    }

    public func cancelMetadataFetch() {
        metadataTask?.cancel()
        metadataTask = nil
        isEnrichingMetadata = false
    }

    public func addTag(_ raw: String) {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            .lowercased()
        guard !cleaned.isEmpty, !tags.contains(cleaned) else { return }
        tags.append(cleaned)
    }

    public func removeTag(_ tag: String) {
        tags.removeAll { $0 == tag }
    }

    public static func validHTTPURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: trimmed),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parsed.host,
              !host.isEmpty else {
            return nil
        }
        return parsed
    }

    private nonisolated static func fetchPageTitle(for url: URL) async -> String? {
        let provider = LPMetadataProvider()
        provider.timeout = 4.0
        provider.shouldFetchSubresources = false

        guard let metadata = try? await provider.startFetchingMetadata(for: url) else {
            return nil
        }
        let cleaned = metadata.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (cleaned?.isEmpty == false) ? cleaned : nil
    }
}

// MARK: - SwiftUI Editorial Composer View

public struct ShareExtensionComposerView: View {
    @Bindable private var model: ShareComposerModel
    public let onSave: @MainActor (ShareImportDraft) async throws -> Void
    public let onCancel: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    @State private var tagDraft: String = ""
    @State private var isEditingURL: Bool = false
    @State private var isSaving: Bool = false
    @State private var saveErrorMessage: String?
    @State private var isShowingSaveError: Bool = false
    @State private var pendingDraftID: String = UUID().uuidString

    public init(
        model: ShareComposerModel,
        onSave: @escaping @MainActor (ShareImportDraft) async throws -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.model = model
        self.onSave = onSave
        self.onCancel = onCancel
    }

    public init(
        initialURLString: String,
        initialTitle: String? = nil,
        onSave: @escaping @MainActor (ShareImportDraft) async throws -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.model = ShareComposerModel(
            initialURLString: initialURLString,
            initialTitle: initialTitle,
            isExtracting: false
        )
        self.onSave = onSave
        self.onCancel = onCancel
    }

    private var trimmedURL: String {
        model.urlString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var parsedURL: URL? {
        ShareComposerModel.validHTTPURL(from: trimmedURL)
    }

    private var isValidHTTPURL: Bool {
        parsedURL != nil
    }

    private var source: ShareSourceDescriptor {
        ShareSourceDescriptor.describe(url: parsedURL)
    }

    private var shouldShowURLEditor: Bool {
        isEditingURL || (!model.isExtracting && !isValidHTTPURL)
    }

    private var canvasBackground: some View {
        ZStack {
            if colorScheme == .dark {
                Color(red: 0.075, green: 0.075, blue: 0.085)
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.05),
                        Color.clear
                    ],
                    startPoint: .top,
                    endPoint: .center
                )
            } else {
                Color(red: 0.965, green: 0.960, blue: 0.948)
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.65),
                        Color.clear
                    ],
                    startPoint: .top,
                    endPoint: .center
                )
            }
        }
        .ignoresSafeArea()
    }

    public var body: some View {
        ZStack {
            canvasBackground

            VStack(spacing: 0) {
                headerRow
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, 10)

                ScrollView {
                    VStack(spacing: 14) {
                        articlePreviewCard

                        if source.isXURL {
                            xSaveModeCard
                        }

                        tagsCard
                        quickNoteCard
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 24)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomCTABar
        }
        .alert("Couldn't Save to Queue", isPresented: $isShowingSaveError) {
            Button("Retry") {
                submitDraft()
            }
            Button("Cancel", role: .cancel) {
                saveErrorMessage = nil
            }
        } message: {
            Text(saveErrorMessage ?? "An unexpected error occurred while saving to your offline queue.")
        }
        .onDisappear {
            model.cancelMetadataFetch()
        }
        .onChange(of: model.urlString) { _, _ in
            pendingDraftID = UUID().uuidString
            if !isEditingURL, isValidHTTPURL {
                model.refreshMetadataIfNeeded()
            }
        }
    }

    // MARK: - Header Row

    private var headerRow: some View {
        HStack(spacing: 10) {
            Image("BrandAppIcon")
                .resizable()
                .scaledToFit()
                .frame(width: 28, height: 28)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                )

            Text("Save to ReaderPod")
                .font(.headline.weight(.semibold))
                .foregroundStyle(.primary)

            Spacer(minLength: 8)

            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
                    .readerPodGlassCircle()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
    }

    // MARK: - Article Preview Card

    private var articlePreviewCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                sourceIconBadge

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(source.cleanHost ?? (model.isExtracting ? "Extracting…" : "No link yet"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        if model.isEnrichingMetadata {
                            ProgressView()
                                .controlSize(.mini)
                        }
                    }

                    Text(source.contentTypeLabel)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(colorScheme == .dark ? Color.white.opacity(0.88) : Color.primary.opacity(0.82))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule()
                                .fill(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08))
                        )
                }

                Spacer(minLength: 4)

                if !model.isExtracting && isValidHTTPURL {
                    Button {
                        let closingEditor = shouldShowURLEditor
                        withAnimation(.snappy(duration: 0.22)) {
                            isEditingURL.toggle()
                        }
                        if closingEditor, isValidHTTPURL {
                            model.refreshMetadataIfNeeded(force: true)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: shouldShowURLEditor ? "checkmark" : "pencil")
                                .font(.caption2.weight(.semibold))
                            Text(shouldShowURLEditor ? "Done" : "Edit")
                                .font(.caption.weight(.medium))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            Capsule()
                                .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06))
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(shouldShowURLEditor ? "Finish editing URL" : "Edit URL")
                }
            }

            previewTitleSection

            if shouldShowURLEditor {
                Divider()
                    .opacity(0.45)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: "link")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)

                        TextField("https://example.com/article", text: $model.urlString)
                            .font(.footnote)
                            .keyboardType(.URL)
                            .textContentType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .onSubmit {
                                if isValidHTTPURL {
                                    model.refreshMetadataIfNeeded(force: true)
                                    withAnimation(.snappy(duration: 0.2)) {
                                        isEditingURL = false
                                    }
                                }
                            }
                            .accessibilityLabel("Shared link URL")

                        if !model.urlString.isEmpty {
                            Button {
                                model.urlString = ""
                                model.title = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.footnote)
                                    .foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear URL")
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                    )

                    if !trimmedURL.isEmpty && !isValidHTTPURL {
                        Text("Enter a valid http:// or https:// URL.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(16)
        .readerPodGlassRoundedRect(cornerRadius: 18)
    }

    private var sourceIconBadge: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06))

            if let assetName = source.brandAssetName {
                Image(assetName)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 24, height: 24)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            } else {
                Image(systemName: "globe")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 42, height: 42)
    }

    @ViewBuilder
    private var previewTitleSection: some View {
        if model.isExtracting {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Reading shared link…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        } else if let title = model.title, !title.isEmpty {
            Text(title)
                .font(.system(.title3, design: .serif, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        } else if model.isEnrichingMetadata {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Fetching page title…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        } else if let host = source.cleanHost {
            Text(host)
                .font(.system(.title3, design: .serif, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)
        } else {
            Text("Paste or enter a link to save to your queue")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - X Save Mode Segmented Pill Card

    private var xSaveModeCard: some View {
        HStack(spacing: 6) {
            ForEach(ShareXSaveMode.allCases) { mode in
                let isSelected = model.xSaveMode == mode
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        model.xSaveMode = mode
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: mode.systemImage)
                            .font(.caption.weight(.semibold))
                        Text(mode.title)
                            .font(.subheadline.weight(isSelected ? .semibold : .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .padding(.horizontal, 10)
                    .background {
                        if isSelected {
                            Capsule()
                                .fill(Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.10))
                                .overlay(
                                    Capsule()
                                        .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                                )
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(5)
        .readerPodGlassRoundedRect(cornerRadius: 24)
    }

    // MARK: - Tags Card

    private var tagsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Tags", systemImage: "tag")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)

                Spacer()

                if !model.tags.isEmpty {
                    Text("\(model.tags.count)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            Capsule()
                                .fill(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.07))
                        )
                }
            }

            if !model.tags.isEmpty {
                ShareTagFlowLayout(spacing: 8) {
                    ForEach(model.tags, id: \.self) { tag in
                        HStack(spacing: 5) {
                            Text("#\(tag)")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            Button {
                                withAnimation(.snappy(duration: 0.18)) {
                                    model.removeTag(tag)
                                }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove tag \(tag)")
                        }
                        .padding(.leading, 10)
                        .padding(.trailing, 7)
                        .padding(.vertical, 6)
                        .background(
                            Capsule()
                                .fill(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08))
                        )
                    }
                }
            }

            HStack(spacing: 8) {
                TextField("Add tag (comma or return)", text: $tagDraft)
                    .font(.subheadline)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit {
                        commitTagDraft()
                    }
                    .onChange(of: tagDraft) { _, newValue in
                        if newValue.contains(",") {
                            commitCommaSeparatedTags(newValue)
                        }
                    }
                    .accessibilityLabel("Optional tags")

                if !tagDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button {
                        commitTagDraft()
                    } label: {
                        Text("Add")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                Capsule()
                                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.09))
                            )
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
            )
        }
        .padding(14)
        .readerPodGlassRoundedRect(cornerRadius: 16)
    }

    // MARK: - Quick Note Card

    private var quickNoteCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Quick Note", systemImage: "note.text")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)

                Spacer()

                Text("Optional")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }

            TextField("Why are you saving this?", text: $model.noteInput, axis: .vertical)
                .font(.subheadline)
                .lineLimit(3...6)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                )
                .accessibilityLabel("Optional note")
        }
        .padding(14)
        .readerPodGlassRoundedRect(cornerRadius: 16)
    }

    // MARK: - Bottom Prominent Liquid Glass CTA

    private var bottomCTABar: some View {
        let isProminent = !trimmedURL.isEmpty
        let canSave = isValidHTTPURL && !isSaving && !model.isExtracting

        return VStack(spacing: 8) {
            Button(action: submitDraft) {
                HStack(spacing: 8) {
                    if isSaving {
                        ProgressView()
                            .controlSize(.small)
                            .tint(isProminent ? Color.black : Color.primary)
                        Text("Saving…")
                            .font(.headline.weight(.semibold))
                    } else {
                        Image(systemName: "tray.and.arrow.down.fill")
                            .font(.subheadline.weight(.semibold))
                        Text("Save to Queue")
                            .font(.headline.weight(.semibold))
                    }
                }
                .foregroundStyle(
                    isProminent
                        ? Color.black.opacity(canSave || isSaving ? 1.0 : 0.45)
                        : Color.secondary
                )
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .contentShape(Capsule())
                .readerPodGlassCapsule(prominent: isProminent, interactive: canSave)
            }
            .buttonStyle(.plain)
            .disabled(!canSave)
            .accessibilityLabel("Save to Queue")

            Text("Saves offline immediately and syncs in the background.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .background(
            Rectangle()
                .fill(.ultraThinMaterial)
                .opacity(colorScheme == .dark ? 0.55 : 0.72)
                .ignoresSafeArea(edges: .bottom)
        )
    }

    // MARK: - Actions

    private func commitTagDraft() {
        let trimmed = tagDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        withAnimation(.snappy(duration: 0.18)) {
            for part in trimmed.split(separator: ",") {
                model.addTag(String(part))
            }
        }
        tagDraft = ""
    }

    private func commitCommaSeparatedTags(_ raw: String) {
        let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count > 1 else { return }
        withAnimation(.snappy(duration: 0.18)) {
            for part in parts.dropLast() {
                model.addTag(String(part))
            }
        }
        tagDraft = String(parts.last ?? "")
    }

    private func submitDraft() {
        guard isValidHTTPURL, !isSaving else { return }

        var finalTags = model.tags
        let leftover = tagDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !leftover.isEmpty {
            for part in leftover.split(separator: ",") {
                finalTags.append(String(part))
            }
            commitTagDraft()
        }

        let draft = ShareImportDraft(
            idempotencyKey: pendingDraftID,
            submittedURL: trimmedURL,
            tags: finalTags,
            note: model.noteInput,
            xSaveMode: source.isXURL ? model.xSaveMode : nil
        )

        isSaving = true
        saveErrorMessage = nil

        Task { @MainActor in
            do {
                try await onSave(draft)
                isSaving = false
            } catch {
                isSaving = false
                saveErrorMessage = error.localizedDescription
                isShowingSaveError = true
            }
        }
    }
}

// MARK: - Wrapping Tag Flow Layout

private struct ShareTagFlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > 0 && currentX + size.width > maxWidth {
                currentX = 0
                currentY += rowHeight + spacing
                rowHeight = 0
            }
            totalWidth = max(totalWidth, currentX + size.width)
            rowHeight = max(rowHeight, size.height)
            currentX += size.width + spacing
        }

        return CGSize(width: min(totalWidth, maxWidth), height: currentY + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > bounds.minX && currentX + size.width > bounds.maxX {
                currentX = bounds.minX
                currentY += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: currentX, y: currentY),
                proposal: ProposedViewSize(width: size.width, height: size.height)
            )
            rowHeight = max(rowHeight, size.height)
            currentX += size.width + spacing
        }
    }
}
