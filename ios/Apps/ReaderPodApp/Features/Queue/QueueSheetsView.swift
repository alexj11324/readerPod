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
        let lower = trimmedURL.lowercased()
        return lower.contains("x.com/") || lower.contains("twitter.com/")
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

            if let validationError {
                Text(validationError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }

            // Side-by-side [Cancel] & [Save Link] capsule buttons
            HStack(spacing: 12) {
                Button {
                    dismiss()
                } label: {
                    Text("Cancel")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(
                            Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.09),
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)

                Button {
                    attemptSave()
                } label: {
                    Text("Save Link")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(
                            trimmedURL.isEmpty
                                ? Color.primary.opacity(0.55)
                                : (colorScheme == .dark ? Color.black : Color.white)
                        )
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(
                            trimmedURL.isEmpty
                                ? Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.09)
                                : Color.primary,
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .disabled(trimmedURL.isEmpty)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .presentationDetents([.height(260)])
        .presentationDragIndicator(.visible)
        .onAppear {
            isURLFieldFocused = true
        }
    }

    private func attemptSave() {
        var candidate = trimmedURL
        if !candidate.isEmpty && !candidate.contains("://") {
            candidate = "https://\(candidate)"
        }
        if store.saveURL(
            candidate,
            tags: [],
            note: "",
            xSaveMode: isXURL ? xSaveMode : nil
        ) != nil {
            dismiss()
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

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Tags")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(.primary)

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
            }

            Spacer()
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tagChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(isSelected ? Color(uiColor: .systemBackground) : .primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    isSelected ? Color.primary : Color.primary.opacity(0.08),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Import a Library Sheet (Figma 29:1030 & 29:1101)

struct ImportLibrarySheet: View {
    @State private var hasSent: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Import a library")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(.primary)

            Text("Import from Pocket, Instapaper, Readwise, or other services. We support any CSV format as long as one column contains URLs.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 12) {
                stepRow(1, "We'll email you instructions")
                stepRow(2, "Reply to the email with your CSV")
                stepRow(3, "Your library will import in ~1 hour")
            }
            .padding(.top, 4)

            Spacer()

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    hasSent = true
                }
            } label: {
                Text(hasSent ? "✓ Sent!" : "Email Me Instructions")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(Color.primary, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(24)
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
                            RoundedRectangle(cornerRadius: 6)
                                .fill(app == "ReaderPod" ? Color.primary : Color.blue.opacity(0.18))
                                .frame(width: 24, height: 24)
                                .overlay(
                                    Image(systemName: app == "ReaderPod" ? "square.3.layers.3d.top.filled" : "app.fill")
                                        .font(.caption2)
                                        .foregroundStyle(app == "ReaderPod" ? Color(uiColor: .systemBackground) : .blue)
                                )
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

                HStack(spacing: 12) {
                    ShareLink(item: URL(string: "https://paulgraham.com/read.html")!) {
                        Label("Open Share Menu", systemImage: "square.and.arrow.up")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Color(uiColor: .systemBackground))
                            .frame(maxWidth: .infinity)
                            .frame(height: 52)
                            .background(Color.primary, in: Capsule())
                    }

                    Button("Done") {
                        onCompleted()
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 92)
                    .frame(height: 52)
                    .background(Color.primary.opacity(0.10), in: Capsule())
                }
                .padding(.top, 10)
            }
            .padding(24)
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
    @State private var copied: Bool = false

    private let desktopURL = "web.readerpod.app/o/7JFR53HQ"

    var body: some View {
        ZStack {
            ReaderPodPalette.surfaceBackground(for: colorScheme)
                .ignoresSafeArea()

            VStack(spacing: 18) {
                Spacer()

                // Desktop preview graphic
                VStack(alignment: .leading, spacing: 8) {
                    Text("How to Do Great Work")
                        .font(.system(size: 18, weight: .bold, design: .serif))
                        .foregroundStyle(.primary)
                    Text("Paul Graham · 2023")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Four steps: choose a field, learn enough to get to the frontier, notice gaps, explore promising ones.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    colorScheme == .dark ? Color(.secondarySystemGroupedBackground) : Color(.systemBackground),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )

                Spacer()

                Text("Save from desktop")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(.primary)

                Text("Install the browser extension on\nChrome, Safari, or Firefox")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                Button {
                    #if canImport(UIKit)
                    UIPasteboard.general.string = "https://\(desktopURL)"
                    #endif
                    withAnimation(.easeInOut(duration: 0.2)) {
                        copied = true
                    }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Open this link on your computer:")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(copied ? "Copied!" : desktopURL)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                        }
                        Spacer()
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(16)
                    .background(
                        colorScheme == .dark ? Color(.secondarySystemGroupedBackground) : Color(.systemBackground),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)

                HStack(spacing: 12) {
                    ShareLink(item: URL(string: "https://\(desktopURL)")!) {
                        Text("Share Link")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color(uiColor: .systemBackground))
                            .frame(maxWidth: .infinity)
                            .frame(height: 52)
                            .background(Color.primary, in: Capsule())
                    }

                    Button("Done") {
                        onCompleted()
                    }
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 96)
                    .frame(height: 52)
                    .background(Color.primary.opacity(0.10), in: Capsule())
                }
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

    @Environment(\.openURL) private var openURL
    @State private var draftEmail: String = ""
    @State private var isSaving: Bool = false
    @State private var showCopiedToast: Bool = false

    var body: some View {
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
                            Text(approvedSender)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(Color(red: 0.12, green: 0.45, blue: 0.92))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .frame(maxWidth: .infinity)
                                .background(Color(red: 0.12, green: 0.45, blue: 0.92).opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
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
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .padding(.horizontal, 14)
                            .frame(height: 46)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                            )

                        Button {
                            let clean = draftEmail.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard clean.contains("@") else { return }
                            isSaving = true
                            Task {
                                try? await Task.sleep(for: .milliseconds(400))
                                kindleEmail = clean
                                isSaving = false
                                onSaved()
                            }
                        } label: {
                            Group {
                                if isSaving {
                                    ProgressView()
                                        .tint(Color(uiColor: .systemBackground))
                                } else {
                                    Text("Save")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(Color(uiColor: .systemBackground))
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(
                                draftEmail.contains("@") ? Color.primary : Color.primary.opacity(0.35),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(isSaving || !draftEmail.contains("@"))
                    }

                    Text("Need help? Visit ReaderPod Help Center for step-by-step Kindle instructions.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 4)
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
        .onAppear {
            draftEmail = kindleEmail
        }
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

