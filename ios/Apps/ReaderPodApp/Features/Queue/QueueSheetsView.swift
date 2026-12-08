import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Save a Link to Your Queue Modal Alert (Figma 30:2441 & 30:2581)

public struct SaveLinkSheet: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var urlInput: String = ""
    @State private var xSaveMode: XSaveMode = .post
    @State private var validationError: String?
    @FocusState private var isURLFieldFocused: Bool

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    private var trimmedURL: String {
        urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isXURL: Bool {
        var candidate = trimmedURL
        guard !candidate.isEmpty else { return false }
        if !candidate.contains("://") {
            candidate = "https://\(candidate)"
        }
        guard let host = URL(string: candidate)?.host?.lowercased() else { return false }
        return host == "x.com"
            || host.hasSuffix(".x.com")
            || host == "twitter.com"
            || host.hasSuffix(".twitter.com")
    }

    private var isShowingValidationAlert: Binding<Bool> {
        Binding(
            get: { validationError != nil },
            set: { if !$0 { validationError = nil } }
        )
    }

    public var body: some View {
        VStack(spacing: 16) {
            Text("Save a link to your Queue")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)

            // Pill URL Input with inline clear × button
            HStack(spacing: 8) {
                TextField("Enter or paste a URL", text: $urlInput)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($isURLFieldFocused)
                    .submitLabel(.done)
                    .onSubmit {
                        attemptSave()
                    }
                    .accessibilityLabel("Article or media URL")

                if !urlInput.isEmpty {
                    Button {
                        urlInput = ""
                        validationError = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, -12)
                    .accessibilityLabel("Clear URL")
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 46)
            .background(
                Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08),
                in: Capsule()
            )

            if isXURL {
                Picker("Save Mode", selection: $xSaveMode) {
                    ForEach(XSaveMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }

            // Side-by-side [Cancel] & [Save Link] capsule buttons
            actionButtonsRow
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
        .alert("Invalid Link", isPresented: isShowingValidationAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(validationError ?? "Please enter a valid web address.")
        }
        .onAppear {
            isURLFieldFocused = true
        }
    }

    private var actionButtonsRow: some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
            } label: {
                Text("Cancel")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
            }
            .buttonStyle(.plain)

            Button {
                attemptSave()
            } label: {
                Text("Save Link")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(
                        trimmedURL.isEmpty
                            ? Color.primary.opacity(0.45)
                            : Color(uiColor: .systemBackground)
                    )
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(
                        trimmedURL.isEmpty ? Color(uiColor: .tertiarySystemFill) : Color.primary,
                        in: Capsule()
                    )
            }
            .buttonStyle(.plain)
            .disabled(trimmedURL.isEmpty)
        }
    }

    private func attemptSave() {
        var candidate = trimmedURL
        if !candidate.isEmpty && !candidate.contains("://") {
            candidate = "https://\(candidate)"
        }
        if let saved = store.saveURL(
            candidate,
            tags: [],
            note: "",
            xSaveMode: isXURL ? xSaveMode : nil
        ) {
            let isPaywallLink = saved.item.accessState == .paywallPreview
                || URL(string: candidate).map(LiveWebArticleExtractor.isNonAllowlistedPaywallURL) == true
            dismiss()
            if isPaywallLink {
                let savedItem = saved.item
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    store.pendingPaywallNoticeItem = savedItem
                }
            }
        } else {
            validationError = "Please enter a valid web address."
        }
    }
}

// MARK: - Tags Bottom Sheet (Figma 30:1509 & 30:1595)

struct QueueTagsSheet: View {
    let availableTags: [String]
    @Binding var selectedTag: String?
    @Binding var noTagsOnly: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            ReaderPodPalette.surfaceBackground(for: colorScheme)
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Tags")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(.primary)

                    Spacer()

                    Button {
                        dismiss()
                    } label: {
                        Text("Done")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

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

                Spacer()
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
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
    @State private var isPresentingImportAlert: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Import a library")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(.primary)

            Text("Import from Pocket, Instapaper, Readwise, Omnivore, or browser bookmarks. Supports CSV, HTML, OPML, and JSON files.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 12) {
                stepRow(1, "Export your saved links as CSV, HTML, OPML, or JSON")
                stepRow(2, "Choose the exported file from your device")
                stepRow(3, "Articles and highlights are added directly to your Queue")
            }
            .padding(.top, 2)

            importButtonsRow
                .padding(.top, 6)
        }
        .padding(.horizontal, 22)
        .padding(.top, 24)
        .padding(.bottom, 8)
        .fileImporter(
            isPresented: $isPresentingFileImporter,
            allowedContentTypes: FileImportService.supportedContentTypes,
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                do {
                    let entries = try FileImportService.importFile(at: url)
                    let summary = store.importParsedEntries(entries)
                    importAlertTitle = "Import Complete"
                    importAlertMessage = "Imported \(summary.itemsAdded) items and \(summary.highlightsAdded) highlights into your Queue."
                    isPresentingImportAlert = true
                } catch {
                    importAlertTitle = "Import Failed"
                    importAlertMessage = error.localizedDescription
                    isPresentingImportAlert = true
                }
            case .failure(let error):
                importAlertTitle = "Import Failed"
                importAlertMessage = error.localizedDescription
                isPresentingImportAlert = true
            }
        }
        .alert(importAlertTitle, isPresented: $isPresentingImportAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importAlertMessage)
        }
    }

    private var importButtonsRow: some View {
        HStack(spacing: 12) {
            Button {
                isPresentingFileImporter = true
            } label: {
                Text("Choose File")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background(Color.primary, in: Capsule())
            }
            .buttonStyle(.plain)

            Button {
                dismiss()
            } label: {
                Text("Done")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 96)
                    .frame(height: 50)
                    .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
            }
            .buttonStyle(.plain)
        }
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
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            ReaderPodPalette.surfaceBackground(for: colorScheme)
                .ignoresSafeArea()

            VStack(spacing: 20) {
                Spacer()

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

                Spacer()

                Text("Set up link saving")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(.primary)

                VStack(alignment: .leading, spacing: 12) {
                    stepItem(1, "Open the share menu")
                    stepItem(2, "Scroll to the right and tap \"More\"")
                    stepItem(3, "Tap edit, find \"ReaderPod\", tap the + icon")
                }

                setupBottomActionsRow
                    .padding(.top, 10)
            }
            .padding(24)
        }
    }

    private var setupBottomActionsRow: some View {
        HStack(spacing: 12) {
            if let sampleShareURL = URL(string: "https://paulgraham.com/read.html") {
                ShareLink(item: sampleShareURL) {
                    Label("Open Share Menu", systemImage: "square.and.arrow.up")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background(Color.primary, in: Capsule())
                }
            }

            Button {
                onCompleted()
            } label: {
                Text("Done")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 92, height: 52)
                    .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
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

    var body: some View {
        ZStack {
            ReaderPodPalette.surfaceBackground(for: colorScheme)
                .ignoresSafeArea()

            VStack(spacing: 18) {
                Spacer()

                VStack(spacing: 14) {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 36, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 68, height: 68)
                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 18, style: .continuous))

                    Text("Desktop Web Companion Coming Soon")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)

                    Text("Browser extensions for Chrome, Safari, and Firefox are in development. In the meantime, save any article directly from your iPhone or iPad via the Share menu or paste a link in your Queue.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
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

                Spacer()

                Button {
                    onCompleted()
                } label: {
                    Text("Done")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background(Color.primary, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(24)
        }
    }
}

// MARK: - Send to Kindle Setup Sheet (Figma 29:1422–29:1581)

struct KindleSetupSheet: View {
    let approvedSender: String
    @Binding var kindleEmail: String
    let onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @State private var draftEmail: String = ""
    @State private var showCopiedToast: Bool = false
    @State private var invalidEmailMessage: String?

    private var accentBlue: Color {
        colorScheme == .dark
            ? Color(red: 0.42, green: 0.70, blue: 1.0)
            : Color(red: 0.10, green: 0.40, blue: 0.85)
    }

    private var trimmedDraftEmail: String {
        draftEmail.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isShowingInvalidEmailAlert: Binding<Bool> {
        Binding(
            get: { invalidEmailMessage != nil },
            set: { if !$0 { invalidEmailMessage = nil } }
        )
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                ScrollView {
                    VStack(spacing: 26) {
                        // Step 1
                        VStack(spacing: 10) {
                            Text("1. Open Amazon settings")
                                .font(.system(size: 17, weight: .bold))
                            Text("Go to your Amazon \"Manage Your Content and Devices Preferences\" page. Expand \"Personal Documents Settings\" section.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)

                            Button {
                                if let url = URL(string: "https://www.amazon.com/hz/mycd/preferences/myx") {
                                    openURL(url)
                                }
                            } label: {
                                Text("Open Amazon Settings")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(Color(uiColor: .systemBackground))
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 46)
                                    .background(Color.primary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .padding(.top, 4)
                        }

                        // Step 2
                        VStack(spacing: 10) {
                            Text("2. Add approved email sender")
                                .font(.system(size: 17, weight: .bold))
                            Text("This allows us to deliver articles to Kindle on your behalf.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)

                            Button {
                                #if canImport(UIKit)
                                UIPasteboard.general.string = approvedSender
                                #endif
                                showCopiedToast = true
                                Task {
                                    try? await Task.sleep(for: .seconds(2))
                                    showCopiedToast = false
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Text(approvedSender)
                                        .font(.footnote.weight(.medium))
                                        .foregroundStyle(accentBlue)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 4)
                                    HStack(spacing: 4) {
                                        Image(systemName: "doc.on.doc")
                                            .font(.caption.weight(.semibold))
                                        Text("Tap to copy")
                                            .font(.caption.weight(.semibold))
                                    }
                                    .foregroundStyle(accentBlue)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(
                                    accentBlue.opacity(colorScheme == .dark ? 0.18 : 0.10),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Copy approved sender email \(approvedSender)")
                        }

                        // Step 3
                        VStack(spacing: 10) {
                            Text("3. Enter your Kindle email")
                                .font(.system(size: 17, weight: .bold))
                            Text("Find your personal Kindle email address and paste it here.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)

                            TextField("Kindle email", text: $draftEmail)
                                .keyboardType(.emailAddress)
                                .textContentType(.emailAddress)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .submitLabel(.done)
                                .onSubmit {
                                    attemptSaveEmail()
                                }
                                .padding(.horizontal, 14)
                                .frame(height: 46)
                                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                                )

                            Button {
                                attemptSaveEmail()
                            } label: {
                                Text("Save")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(Color(uiColor: .systemBackground))
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 46)
                                    .background(
                                        trimmedDraftEmail.isEmpty ? Color.primary.opacity(0.35) : Color.primary,
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    )
                            }
                            .buttonStyle(.plain)
                            .disabled(trimmedDraftEmail.isEmpty)
                        }
                    }
                    .padding(24)
                }

                if showCopiedToast {
                    DarkStatusToast(message: "Email address copied!")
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
        .alert("Invalid Kindle Email", isPresented: isShowingInvalidEmailAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(invalidEmailMessage ?? "Please enter a valid Kindle email address.")
        }
        .onAppear {
            draftEmail = kindleEmail
        }
    }

    private func attemptSaveEmail() {
        let clean = trimmedDraftEmail
        guard isValidEmail(clean) else {
            invalidEmailMessage = "Please enter a valid Kindle email address (for example, name@kindle.com)."
            return
        }
        kindleEmail = clean
        onSaved()
    }

    private func isValidEmail(_ email: String) -> Bool {
        guard !email.isEmpty, !email.contains(" ") else { return false }
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let local = parts[0]
        let domain = parts[1]
        guard !local.isEmpty, !domain.isEmpty else { return false }
        let domainParts = domain.split(separator: ".", omittingEmptySubsequences: false)
        guard domainParts.count >= 2,
              domainParts.allSatisfy({ !$0.isEmpty }),
              let tld = domainParts.last,
              tld.count >= 2
        else {
            return false
        }
        return true
    }
}

struct DarkStatusToast: View {
    let message: String

    var body: some View {
        Text(message)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .background(Color(red: 0.14, green: 0.14, blue: 0.15), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
    }
}

