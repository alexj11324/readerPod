import ReaderPodCore
import SwiftUI
import UIKit

/// Upgraded Profile, Notebook, Language & Audio Settings, RevenueCat Pro status card,
/// Data Portability (JSON/Markdown export & Delete Account confirmation),
/// and P1 Entrypoints (Newsletter Forwarding copy & EPUB/PDF import sheet).
public struct ProfileSheetView: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.dismiss) private var dismiss

    @State private var isPresentingExportSheet: Bool = false
    @State private var isPresentingDeleteAccountSheet: Bool = false
    @State private var isPresentingP1ImportSheet: Bool = false
    @State private var copiedNewsletterToast: Bool = false

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    private var erroredFeedCount: Int {
        store.subscriptions.filter { $0.status == .error }.count
    }

    private var archivedCount: Int {
        store.items.filter { $0.state == .archive }.count
    }

    public var body: some View {
        NavigationStack {
            List {
                // RevenueCat Pro Status Card
                Section("Membership · RevenueCat StoreKit 2") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 12) {
                            ZStack {
                                Circle()
                                    .fill(store.isProEntitled ? Color.green.opacity(0.16) : Color.accentColor.opacity(0.14))
                                    .frame(width: 44, height: 44)
                                Image(systemName: store.isProEntitled ? "checkmark.seal.fill" : "sparkles")
                                    .font(.title3)
                                    .foregroundStyle(store.isProEntitled ? .green : Color.accentColor)
                            }

                            VStack(alignment: .leading, spacing: 2) {
                                Text(store.isProEntitled ? "ReaderPod Pro Active" : "ReaderPod Free Plan")
                                    .font(.headline)
                                Text(
                                    store.isProEntitled
                                        ? "Server-verified via RevenueCat · Full AI Translation, TTS & Co-Reader"
                                        : "Offline GRDB sync included · Upgrade for higher AI TTS & Co-Reader quotas"
                                )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                        }

                        Text("Zero Data Loss Guarantee: Subscription changes or offline states never delete or lock your saved articles, highlights, notes, or exports.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)

                        Button {
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                store.isPresentingProPaywall = true
                            }
                        } label: {
                            Text(store.isProEntitled ? "Manage ReaderPod Pro" : "Upgrade to ReaderPod Pro")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(.vertical, 4)
                }

                // Secondary Library Entrypoints (Notebook, Subscriptions, Archive)
                Section("Library & Notebook") {
                    NavigationLink {
                        NotebookView(store: store)
                    } label: {
                        HStack {
                            Label("Notebook", systemImage: "highlighter")
                            Spacer()
                            Text("\(store.annotations.count)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }

                    NavigationLink {
                        SubscriptionsView(store: store)
                    } label: {
                        HStack {
                            Label("Subscriptions", systemImage: "dot.radiowaves.up.forward")
                            Spacer()
                            if erroredFeedCount > 0 {
                                Label("\(erroredFeedCount)", systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.orange)
                            } else {
                                Text("\(store.subscriptions.count)")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    NavigationLink {
                        ArchiveListView(store: store)
                    } label: {
                        HStack {
                            Label("Archive", systemImage: "archivebox")
                            Spacer()
                            Text("\(archivedCount)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                // Language & Audio Settings (003 & 004)
                Section("Language & Audio Settings") {
                    Picker("Preferred Reading Language", selection: $store.languagePreferences.preferredReadLanguage) {
                        ForEach(SupportedLanguage.allCases) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }

                    Toggle("Auto-Translate Foreign Articles", isOn: $store.languagePreferences.autoTranslateArticles)

                    Toggle("Translate Discover Card Titles", isOn: $store.languagePreferences.translateDiscoverCards)

                    Toggle("TTS Follows Reading Language", isOn: $store.languagePreferences.ttsFollowsReadingLanguage)
                }

                // P1 Entrypoints: Newsletter Forwarding & EPUB/PDF Import (007)
                Section("Extended Sources (P1)") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label("Newsletter Forwarding", systemImage: "envelope.badge")
                                .font(.subheadline.weight(.medium))
                            Spacer()
                            if copiedNewsletterToast {
                                Text("Copied")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.green)
                            }
                        }

                        Text(store.newsletterForwardingAddress)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)

                        HStack(spacing: 10) {
                            Button {
                                UIPasteboard.general.string = store.newsletterForwardingAddress
                                copiedNewsletterToast = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                                    copiedNewsletterToast = false
                                }
                            } label: {
                                Label("Copy Address", systemImage: "doc.on.doc")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)

                            Button {
                                store.rotateNewsletterAddress()
                            } label: {
                                Label("Rotate Alias", systemImage: "arrow.triangle.2.circlepath")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .padding(.vertical, 4)

                    Button {
                        isPresentingP1ImportSheet = true
                    } label: {
                        Label("Import DRM-Free EPUB / PDF", systemImage: "doc.badge.plus")
                    }
                }

                // Data Portability & Account Erasure (006)
                Section("Data Portability & Privacy") {
                    Button {
                        isPresentingExportSheet = true
                    } label: {
                        Label("Export Personal Data (JSON / Markdown)", systemImage: "square.and.arrow.up")
                    }

                    Toggle("Simulate Offline Mode (QA)", isOn: $store.isOfflineMode)

                    Button(role: .destructive) {
                        isPresentingDeleteAccountSheet = true
                    } label: {
                        Label("Delete Account & Erase Data", systemImage: "trash")
                    }
                }

                Section("Experience") {
                    Button {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                            store.replayOnboarding()
                        }
                    } label: {
                        Label("Replay Onboarding", systemImage: "wand.and.sparkles")
                    }
                    .accessibilityHint("Opens the welcome screen with the procedural Bayer dithering Metal shader")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Profile & Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .sheet(isPresented: $isPresentingExportSheet) {
                PersonalDataExportSheet(store: store)
            }
            .sheet(isPresented: $isPresentingDeleteAccountSheet) {
                DeleteAccountConfirmationSheet(store: store) {
                    dismiss()
                }
            }
            .sheet(isPresented: $isPresentingP1ImportSheet) {
                P1DocumentImportSheet(store: store)
            }
        }
    }
}

// MARK: - Data Portability Export Preview Sheet (JSON / Markdown)

private struct PersonalDataExportSheet: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.dismiss) private var dismiss
    @State private var selectedFormat: Int = 0
    @State private var copied: Bool = false

    private var exportText: String {
        selectedFormat == 0
            ? store.exportPersonalDataJSON()
            : store.exportPersonalDataMarkdown()
    }

    private var formatLabel: String {
        selectedFormat == 0 ? "JSON" : "Markdown"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Picker("Export Format", selection: $selectedFormat) {
                    Text("JSON").tag(0)
                    Text("Markdown").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)

                ScrollView {
                    Text(exportText)
                        .font(.caption.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .textSelection(.enabled)
                }
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, 16)

                HStack(spacing: 12) {
                    Button {
                        UIPasteboard.general.string = exportText
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                            copied = false
                        }
                    } label: {
                        Label(copied ? "Copied \(formatLabel)" : "Copy \(formatLabel)", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    ShareLink(item: exportText) {
                        Label("Share \(formatLabel)", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
            .padding(.top, 12)
            .navigationTitle("Export Personal Data")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
    }
}

// MARK: - Two-Step Permanent Account Erasure Sheet

private struct DeleteAccountConfirmationSheet: View {
    @Bindable var store: ReaderPodAppStore
    let onDeleted: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var confirmationPhrase: String = ""

    private var canConfirm: Bool {
        confirmationPhrase.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "DELETE"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Permanent Zone B & Zone C Erasure", systemImage: "exclamationmark.triangle.fill")
                            .font(.headline)
                            .foregroundStyle(.red)
                        Text("This permanently deletes all saved library items, highlights, notes, subscriptions, private R2 artifacts, and wipes the local GRDB database on this device. This action cannot be undone.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }

                Section("Type DELETE to Confirm") {
                    TextField("DELETE", text: $confirmationPhrase)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                }

                Section {
                    Button("Permanently Delete Account & Local Data", role: .destructive) {
                        store.deleteAccountAndWipeLocalData()
                        dismiss()
                        onDeleted()
                    }
                    .disabled(!canConfirm)
                }
            }
            .navigationTitle("Delete Account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - P1 EPUB / PDF Import Sheet

private struct P1DocumentImportSheet: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.dismiss) private var dismiss

    @State private var selectedKind: P1DocumentKind = .epub
    @State private var documentTitle: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Document Format") {
                    Picker("Format", selection: $selectedKind) {
                        ForEach(P1DocumentKind.allCases) { kind in
                            Label(kind.rawValue, systemImage: kind.systemImage).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)

                    Text(selectedKind.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Import Details (DRM-Free Only)") {
                    TextField(
                        selectedKind == .epub ? "Book title (e.g., The Art of Doing Science)" : "Paper title (e.g., Local-First Software)",
                        text: $documentTitle
                    )

                    Text("ReaderPod rejects DRM-encrypted EPUB and password-locked PDF files and stores personal documents strictly in Zone C private storage.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Button {
                        let fallbackTitle = selectedKind == .epub
                            ? "Sample DRM-Free EPUB Essay Collection"
                            : "Sample Research Whitepaper (PDF)"
                        _ = store.importP1Document(
                            title: documentTitle.isEmpty ? fallbackTitle : documentTitle,
                            kind: selectedKind
                        )
                        dismiss()
                    } label: {
                        Label("Import \(selectedKind.rawValue) to Queue", systemImage: "arrow.down.doc")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .navigationTitle("Import EPUB / PDF")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

#Preview {
    ProfileSheetView(store: ReaderPodAppStore.previewStore())
}
