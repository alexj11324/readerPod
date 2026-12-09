import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Tags Bottom Sheet (Figma 30:1509 & 30:1595)

struct QueueTagsSheet: View {
    let availableTags: [String]
    @Binding var selectedTag: String?
    @Binding var noTagsOnly: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            tagChip(title: "No tags", isSelected: noTagsOnly) {
                                noTagsOnly.toggle()
                                if noTagsOnly {
                                    selectedTag = nil
                                }
                            }

                            ForEach(availableTags, id: \.self) { tag in
                                tagChip(title: tag, isSelected: selectedTag == tag) {
                                    if selectedTag == tag {
                                        selectedTag = nil
                                    } else {
                                        selectedTag = tag
                                        noTagsOnly = false
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }

                    if availableTags.isEmpty {
                        Text("No custom tags yet. Add tags to articles to filter your Queue.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(ReaderPodPalette.surfaceBackground(for: colorScheme).ignoresSafeArea())
            .navigationTitle("Tags")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }

    private func tagChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(isSelected ? Color(uiColor: .systemBackground) : .primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    isSelected ? Color.primary : Color(uiColor: .tertiarySystemFill),
                    in: Capsule()
                )
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Import a Library Sheet (Figma 29:1030 & 29:1101)

struct ImportLibrarySheet: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.dismiss) private var dismiss

    @State private var isPresentingFileImporter: Bool = false
    @State private var importAlertTitle: String = ""
    @State private var importAlertMessage: String = ""
    @State private var canChooseAnotherFileInAlert: Bool = false
    @State private var isPresentingImportAlert: Bool = false
    @State private var activeImportTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Import from Pocket, Instapaper, Readwise, Omnivore, Kindle Clippings, or browser bookmarks. Supports CSV, HTML, OPML, JSON, PDF, EPUB, TXT, and Markdown files.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    VStack(alignment: .leading, spacing: 12) {
                        stepRow(1, "Export your saved links, highlights, or feeds as CSV, HTML, OPML, JSON, or Kindle Clippings")
                        stepRow(2, "Choose the exported file—or a local PDF, EPUB, TXT, or Markdown file—from your device")
                        stepRow(3, "Articles, highlights, and OPML feeds are added directly to your library")
                    }
                    .padding(.top, 2)

                    importButtonsRow
                        .padding(.top, 6)
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("Import a Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .fileImporter(
            isPresented: $isPresentingFileImporter,
            allowedContentTypes: FileImportService.supportedContentTypes,
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                activeImportTask?.cancel()
                activeImportTask = Task {
                    defer {
                        if !Task.isCancelled {
                            activeImportTask = nil
                        }
                    }
                    do {
                        let entries = try await FileImportService.importFileAsync(at: url)
                        guard !Task.isCancelled else { return }
                        let summary = store.importParsedEntries(entries)
                        if summary.totalAdded == 0 {
                            importAlertTitle = "Nothing Imported"
                            importAlertMessage = "No new articles, highlights, or feeds were found in this file."
                            canChooseAnotherFileInAlert = true
                        } else {
                            importAlertTitle = "Import Complete"
                            importAlertMessage = Self.formattedImportSummary(summary)
                            canChooseAnotherFileInAlert = false
                        }
                        isPresentingImportAlert = true
                    } catch is CancellationError {
                        return
                    } catch {
                        guard !Task.isCancelled else { return }
                        importAlertTitle = "Couldn't Import File"
                        importAlertMessage = Self.friendlyImportErrorMessage(for: error)
                        canChooseAnotherFileInAlert = true
                        isPresentingImportAlert = true
                    }
                }
            case .failure(let error):
                importAlertTitle = "Couldn't Open File"
                importAlertMessage = Self.friendlyImportErrorMessage(for: error)
                canChooseAnotherFileInAlert = true
                isPresentingImportAlert = true
            }
        }
        .onDisappear {
            activeImportTask?.cancel()
            activeImportTask = nil
        }
        .alert(importAlertTitle, isPresented: $isPresentingImportAlert) {
            if canChooseAnotherFileInAlert {
                Button("Choose Another File") {
                    isPresentingFileImporter = true
                }
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text(importAlertMessage)
        }
    }

    private static func formattedImportSummary(_ summary: FileImportSummary) -> String {
        if summary.feedsAdded > 0 && summary.itemsAdded == 0 && summary.highlightsAdded == 0 {
            return "Subscribed to \(summary.feedsAdded) \(summary.feedsAdded == 1 ? "feed" : "feeds")."
        }
        var parts: [String] = []
        if summary.itemsAdded > 0 {
            parts.append("\(summary.itemsAdded) \(summary.itemsAdded == 1 ? "item" : "items")")
        }
        if summary.highlightsAdded > 0 {
            parts.append("\(summary.highlightsAdded) \(summary.highlightsAdded == 1 ? "highlight" : "highlights")")
        }
        if summary.feedsAdded > 0 {
            parts.append("\(summary.feedsAdded) \(summary.feedsAdded == 1 ? "feed" : "feeds")")
        }
        guard !parts.isEmpty else {
            return "No new articles, highlights, or feeds were found in this file."
        }
        return "Imported \(parts.joined(separator: ", ")) into your library."
    }

    private static func friendlyImportErrorMessage(for error: Error) -> String {
        if let importError = error as? FileImportError, let description = importError.errorDescription {
            return description
        }
        let lower = error.localizedDescription.lowercased()
        if lower.contains("drm") || lower.contains("encrypted") {
            return "This book is DRM-protected and can't be imported into ReaderPod."
        }
        if lower.contains("permission") || lower.contains("access") || lower.contains("denied") {
            return "ReaderPod couldn't access that file. Try copying it to Files and importing again."
        }
        if lower.contains("empty") || lower.contains("no readable") || lower.contains("unsupported") {
            return "This file format isn't supported or doesn't contain readable articles."
        }
        return "We couldn't read that file. Make sure it's a valid CSV, HTML, OPML, JSON, PDF, EPUB, TXT, or Markdown export and try again."
    }

    private var importButtonsRow: some View {
        Button {
            isPresentingFileImporter = true
        } label: {
            Text("Choose File")
                .font(.headline)
                .foregroundStyle(Color(uiColor: .systemBackground))
                .frame(maxWidth: .infinity)
                .frame(minHeight: 50)
                .background(Color.primary, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func stepRow(_ number: Int, _ text: String) -> some View {
        HStack(spacing: 12) {
            Text("\(number)")
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .background(Color.primary.opacity(0.08), in: Circle())
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.primary)
        }
    }
}

// MARK: - Set Up Link Saving Modal (Figma 30:2044)

struct SetUpLinkSavingSheet: View {
    let onCompleted: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Apps")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(["AirDrop", "Messages", "ReaderPod"], id: \.self) { app in
                            HStack(spacing: 10) {
                                sharePreviewIcon(for: app)
                                Text(app)
                                    .font(.subheadline.weight(app == "ReaderPod" ? .semibold : .regular))
                                    .foregroundStyle(.primary)
                                Spacer()
                                if app == "ReaderPod" {
                                    Image(systemName: "plus.circle.fill")
                                        .foregroundStyle(.green)
                                }
                            }
                        }
                    }
                    .padding(18)
                    .frame(width: 220)
                    .background(
                        colorScheme == .dark ? Color(.secondarySystemGroupedBackground) : Color(.systemBackground),
                        in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.25 : 0.08), radius: 14, y: 6)
                    .padding(.vertical, 8)

                    VStack(alignment: .leading, spacing: 12) {
                        stepItem(1, "Open the share menu")
                        stepItem(2, "Scroll to the right and tap \"More\"")
                        stepItem(3, "Tap edit, find \"ReaderPod\", tap the + icon")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    setupBottomActionsRow
                        .padding(.top, 10)
                }
                .padding(24)
            }
            .background(ReaderPodPalette.surfaceBackground(for: colorScheme).ignoresSafeArea())
            .navigationTitle("Set Up Link Saving")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        onCompleted()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var setupBottomActionsRow: some View {
        if let sampleShareURL = URL(string: "https://paulgraham.com/read.html") {
            ShareLink(item: sampleShareURL) {
                Label("Open Share Menu", systemImage: "square.and.arrow.up")
                    .font(.headline)
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 50)
                    .background(Color.primary, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func sharePreviewIcon(for app: String) -> some View {
        switch app {
        case "ReaderPod":
            Image("BrandAppIcon")
                .resizable()
                .scaledToFill()
                .frame(width: 24, height: 24)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        case "Messages":
            Image("BrandMessages")
                .resizable()
                .scaledToFill()
                .frame(width: 24, height: 24)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        default:
            ZStack {
                Circle()
                    .fill(Color(red: 0.0, green: 0.48, blue: 1.0))
                    .frame(width: 24, height: 24)
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
    }

    private func stepItem(_ number: Int, _ text: String) -> some View {
        HStack(spacing: 12) {
            Text("\(number)")
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .background(Color.primary.opacity(0.08), in: Circle())
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.primary)
        }
    }
}

// MARK: - Save From Desktop Copy-Link Modal (Figma 30:364 & 30:400)

struct SaveFromDesktopSheet: View {
    let onCompleted: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var showCopiedToast: Bool = false

    private let companionURLString = "https://getreaderpod.app"

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                ScrollView {
                    VStack(spacing: 18) {
                        VStack(spacing: 14) {
                            Image(systemName: "desktopcomputer")
                                .font(.largeTitle.weight(.semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 68, height: 68)
                                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 18, style: .continuous))

                            Text("ReaderPod Web Companion")
                                .font(.title3.weight(.bold))
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.center)

                            Text("Send getreaderpod.app to your computer to save links from desktop browsers, or capture articles on iPhone and iPad using the iOS Share Sheet.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)

                            VStack(spacing: 10) {
                                if let companionURL = URL(string: companionURLString) {
                                    ShareLink(
                                        item: companionURL,
                                        subject: Text("ReaderPod Web Companion"),
                                        message: Text("Open ReaderPod on your computer: \(companionURLString)")
                                    ) {
                                        Label("Share Link to Computer", systemImage: "square.and.arrow.up")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(Color(uiColor: .systemBackground))
                                            .frame(maxWidth: .infinity)
                                            .frame(minHeight: 48)
                                            .background(Color.primary, in: Capsule())
                                            .contentShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }

                                Button {
                                    #if canImport(UIKit)
                                    UIPasteboard.general.string = companionURLString
                                    ClipboardLinkPromptModifier.markInternalCopyHandled()
                                    #endif
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        showCopiedToast = true
                                    }
                                    Task { @MainActor in
                                        try? await Task.sleep(for: .seconds(2.2))
                                        withAnimation(.easeInOut(duration: 0.2)) {
                                            showCopiedToast = false
                                        }
                                    }
                                } label: {
                                    Label(showCopiedToast ? "Copied getreaderpod.app" : "Copy Link", systemImage: showCopiedToast ? "checkmark" : "doc.on.doc")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .frame(maxWidth: .infinity)
                                        .frame(minHeight: 48)
                                        .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.top, 4)
                        }
                        .padding(24)
                        .frame(maxWidth: .infinity)
                        .background(
                            colorScheme == .dark ? Color(.secondarySystemGroupedBackground) : Color(.systemBackground),
                            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                        )
                    }
                    .padding(24)
                }

                if showCopiedToast {
                    DarkStatusToast(message: "Copied getreaderpod.app to clipboard")
                        .padding(.horizontal, 16)
                        .padding(.bottom, 16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .background(ReaderPodPalette.surfaceBackground(for: colorScheme).ignoresSafeArea())
            .navigationTitle("Save from Computer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        onCompleted()
                    }
                }
            }
        }
    }
}

// MARK: - Send to Kindle Setup Sheet (Figma 29:1422–29:1581)

struct KindleSetupSheet: View {
    let approvedSender: String
    @Binding var kindleEmail: String
    let articleToSend: LibraryItemViewModel?
    let onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @State private var draftEmail: String = ""
    @State private var showCopiedToast: Bool = false
    @State private var statusToastMessage: String?
    @State private var alertTitle: String = ""
    @State private var alertMessage: String?
    @State private var isRelayFailureAlert: Bool = false
    @State private var isSending: Bool = false
    @State private var fallbackHTMLURL: URL?
    @State private var isPresentingShareHTMLSheet: Bool = false

    init(
        approvedSender: String,
        kindleEmail: Binding<String>,
        articleToSend: LibraryItemViewModel? = nil,
        onSaved: @escaping () -> Void
    ) {
        self.approvedSender = approvedSender
        self._kindleEmail = kindleEmail
        self.articleToSend = articleToSend
        self.onSaved = onSaved
    }

    private var trimmedDraftEmail: String {
        draftEmail.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var displayApprovedSender: String {
        let configured = approvedSender.trimmingCharacters(in: .whitespacesAndNewlines)
        if configured.isEmpty || configured.lowercased().hasPrefix("kindle_delivery_") {
            return "kindle@getreaderpod.app"
        }
        return configured
    }

    private var isShowingAlert: Binding<Bool> {
        Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                ScrollView {
                    VStack(spacing: 24) {
                        // Honest delivery overview
                        VStack(spacing: 6) {
                            Text("Deliver articles directly to your Kindle via Amazon's Send-to-Kindle email service. Save your @kindle.com address below to send right away.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }

                        // Step 1
                        VStack(spacing: 10) {
                            Text("1. Open Amazon settings")
                                .font(.headline.weight(.bold))
                            Text("Open \"Manage Your Content and Devices\" on Amazon and expand \"Personal Document Settings\".")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)

                            Button {
                                if let url = URL(string: "https://www.amazon.com/hz/mycd/myx#/home/settings/pdoc") {
                                    openURL(url)
                                }
                            } label: {
                                Text("Open Amazon Settings")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color(uiColor: .systemBackground))
                                    .frame(maxWidth: .infinity)
                                    .frame(minHeight: 46)
                                    .background(Color.primary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .padding(.top, 4)
                        }

                        // Step 2
                        VStack(spacing: 10) {
                            Text("2. Add approved email sender")
                                .font(.headline.weight(.bold))
                            Text("Add this sender to your Amazon Approved Personal Document E-mail List so Kindle accepts deliveries from ReaderPod.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)

                            Button {
                                #if canImport(UIKit)
                                UIPasteboard.general.string = displayApprovedSender
                                ClipboardLinkPromptModifier.markInternalCopyHandled()
                                #endif
                                showCopiedToast = true
                                Task { @MainActor in
                                    try? await Task.sleep(for: .seconds(2))
                                    showCopiedToast = false
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Text(displayApprovedSender)
                                        .font(.footnote.weight(.medium))
                                        .foregroundStyle(.blue)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 4)
                                    HStack(spacing: 4) {
                                        Image(systemName: "doc.on.doc")
                                            .font(.caption.weight(.semibold))
                                        Text("Tap to copy")
                                            .font(.caption.weight(.semibold))
                                    }
                                    .foregroundStyle(.blue)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(
                                    Color.blue.opacity(colorScheme == .dark ? 0.18 : 0.10),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Copy approved sender email \(displayApprovedSender)")
                        }

                        // Step 3
                        VStack(spacing: 10) {
                            Text("3. Enter your Kindle email")
                                .font(.headline.weight(.bold))
                            Text("Must end in @kindle.com or @free.kindle.com.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)

                            TextField("yourname@kindle.com", text: $draftEmail)
                                .keyboardType(.emailAddress)
                                .textContentType(.emailAddress)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .submitLabel(.done)
                                .onSubmit {
                                    attemptSaveAndSend()
                                }
                                .padding(.horizontal, 14)
                                .frame(minHeight: 46)
                                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                                )

                            Button {
                                attemptSaveAndSend()
                            } label: {
                                HStack(spacing: 8) {
                                    if isSending {
                                        ProgressView()
                                            .tint(Color(uiColor: .systemBackground))
                                    }
                                    Text(primaryButtonTitle)
                                        .font(.subheadline.weight(.semibold))
                                }
                                .foregroundStyle(Color(uiColor: .systemBackground))
                                .frame(maxWidth: .infinity)
                                .frame(minHeight: 46)
                                .background(
                                    (trimmedDraftEmail.isEmpty || isSending) ? Color.primary.opacity(0.35) : Color.primary,
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                )
                            }
                            .buttonStyle(.plain)
                            .disabled(trimmedDraftEmail.isEmpty || isSending)

                            if let fallbackHTMLURL {
                                ShareLink(item: fallbackHTMLURL) {
                                    Label("Share HTML to Kindle App or Mail", systemImage: "square.and.arrow.up")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .frame(maxWidth: .infinity)
                                        .frame(minHeight: 46)
                                        .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(24)
                }
                .scrollDismissesKeyboard(.interactively)

                if let toast = statusToastMessage ?? (showCopiedToast ? "Email address copied!" : nil) {
                    DarkStatusToast(message: toast)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .navigationTitle("Send to Kindle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
            }
        }
        .alert(alertTitle, isPresented: isShowingAlert) {
            if isRelayFailureAlert {
                Button("Retry") {
                    attemptSaveAndSend()
                }
                if fallbackHTMLURL != nil {
                    Button("Share HTML") {
                        isPresentingShareHTMLSheet = true
                    }
                }
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text(alertMessage ?? "Please enter a valid @kindle.com email address.")
        }
        .sheet(isPresented: $isPresentingShareHTMLSheet) {
            if let fallbackHTMLURL {
                #if canImport(UIKit)
                KindleHTMLActivitySheet(items: [fallbackHTMLURL])
                    .presentationDetents([.medium, .large])
                #endif
            }
        }
        .onAppear {
            draftEmail = kindleEmail
        }
    }

    private var primaryButtonTitle: String {
        if isSending {
            return "Sending to Kindle..."
        }
        return articleToSend != nil ? "Save & Send to Kindle" : "Save Kindle Email"
    }

    private func attemptSaveAndSend() {
        let clean = trimmedDraftEmail
        guard KindleEmailValidator.isValidKindleEmail(clean) else {
            isRelayFailureAlert = false
            alertTitle = "Invalid Kindle Email"
            alertMessage = "Please enter a valid @kindle.com or @free.kindle.com address (for example, name@kindle.com)."
            return
        }
        kindleEmail = clean

        guard let article = articleToSend else {
            onSaved()
            return
        }

        isSending = true
        fallbackHTMLURL = nil
        let paragraphs = article.blocks.map(\.plainText).filter { !$0.isEmpty }
        let effectiveParagraphs = paragraphs.isEmpty ? [article.summary].filter { !$0.isEmpty } : paragraphs
        let html = KindleHTMLFormatter.buildHTML(
            title: article.title,
            author: article.authors.joined(separator: ", "),
            url: article.canonicalURL,
            paragraphs: effectiveParagraphs
        )

        Task { @MainActor in
            defer { isSending = false }
            do {
                let result = try await IntegrationsService.shared.sendToKindle(
                    email: clean,
                    title: article.title,
                    author: article.authors.joined(separator: ", "),
                    url: article.canonicalURL,
                    htmlContent: html
                )
                statusToastMessage = result.message ?? "Sent to \(clean)"
                try? await Task.sleep(for: .milliseconds(900))
                onSaved()
            } catch {
                // Offline or relay unconfigured: fall back cleanly to native Share HTML export.
                if let fileURL = try? KindleHTMLFormatter.writeTemporaryHTMLFile(title: article.title, htmlContent: html) {
                    fallbackHTMLURL = fileURL
                }
                isRelayFailureAlert = true
                alertTitle = "Couldn't Deliver Directly"
                alertMessage = Self.friendlyKindleRelayErrorMessage(for: error)
            }
        }
    }

    private static func friendlyKindleRelayErrorMessage(for error: Error) -> String {
        if let urlError = error as? URLError,
           urlError.code == .notConnectedToInternet || urlError.code == .networkConnectionLost {
            return "You're offline right now. Your Kindle email was saved — retry when back online, or share the HTML file directly to the Kindle app."
        }
        if case IntegrationsError.relayUnconfigured = error {
            return "Direct cloud delivery to Kindle isn't enabled on this server yet. Your Kindle email was saved — share the HTML file directly to the Kindle app or Mail."
        }
        return "We couldn't reach the Kindle delivery service right now. Your Kindle email was saved — try again or share the HTML file directly to the Kindle app."
    }
}

#if canImport(UIKit)
private struct KindleHTMLActivitySheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif

struct DarkStatusToast: View {
    let message: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(message)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(DesignTokens.Colors.toastSurface(for: colorScheme), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
            )
            .shadow(color: .black.opacity(0.24), radius: 12, y: 4)
    }
}

