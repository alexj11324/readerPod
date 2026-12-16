import ReaderPodCore
import SwiftUI
import UIKit

/// A local support message only. Opening a system draft is not delivery.
struct ReaderSupportDraft: Identifiable {
    static let recipient = "support@getreaderpod.app"
    let subject: String
    let body: String
    var id: String { subject }

    var emailURL: URL? {
        var parts = URLComponents()
        parts.scheme = "mailto"
        parts.path = Self.recipient
        parts.queryItems = [
            URLQueryItem(name: "subject", value: subject),
            URLQueryItem(name: "body", value: body)
        ]
        // Some mail clients interpret a literal plus sign as a space.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url
    }
}

/// The sheet never receives an article, title, account or reading snapshot.
/// Only an already confirmed public reader address is eligible for inclusion.
struct ReaderArticleIssue {
    enum Reason: String, CaseIterable {
        case missingText = "Missing text"
        case images = "Images won’t load"
        case links = "Broken link"
        case formatting = "Formatting"
        case other = "Other"
    }

    let publicLink: String?

    init(item: LibraryItemViewModel) {
        guard let proof = item.publishedReadingProof,
              proof.selection == item.id, proof.article == item.articleID, proof.owner == item.readOwnerKey,
              item.accessState == .publicFull, let url = item.publicationRequestURL,
              proof.canonicalURL == url.absoluteString,
              url.scheme?.lowercased() == "https", url.port == nil, url.query == nil, url.fragment == nil,
              let host = url.host?.lowercased(), host.contains("."), !host.hasSuffix("."),
              host.utf8.contains(where: { (97...122).contains($0) }),
              !host.hasSuffix(".local"), !host.hasSuffix(".localhost"), !host.hasSuffix(".internal")
        else {
            publicLink = nil
            return
        }
        publicLink = proof.canonicalURL
    }

    func draft(reason: Reason?, note: String) -> ReaderSupportDraft? {
        let parts = [reason?.rawValue, publicLink, note.trimmingCharacters(in: .whitespacesAndNewlines)]
            .compactMap { $0 }.filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }
        return ReaderSupportDraft(subject: "ReaderPod · Article issue", body: parts.joined(separator: "\n\n"))
    }
}

struct SendFeedbackSheet: View {
    private enum FeedbackCategory: String, CaseIterable, Identifiable {
        case idea = "Feature Idea"
        case bug = "Bug Report"
        case reading = "Reading & Audio"
        case other = "Other"
        var id: String { rawValue }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    private let issue: ReaderArticleIssue?
    @State private var selectedCategory: FeedbackCategory = .idea
    @State private var reason: ReaderArticleIssue.Reason?
    @State private var feedbackText = ""
    @State private var isSubmitting = false
    @State private var unavailable: ReaderSupportDraft?
    @State private var copied = false

    init(articleIssue: ReaderArticleIssue? = nil) {
        self.issue = articleIssue
    }

    @ViewBuilder
    static func articleReport(_ issue: ReaderArticleIssue) -> some View {
        let report = SendFeedbackSheet(articleIssue: issue)
        #if DEBUG
        if ReaderPodIsolatedAcceptance.requested {
            // Exercise the system-open callback without launching another app.
            report.environment(\.openURL, OpenURLAction { _ in .discarded })
        } else {
            report
        }
        #else
        report
        #endif
    }

    private var draft: ReaderSupportDraft? {
        if let issue { return issue.draft(reason: reason, note: feedbackText) }
        let text = feedbackText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return ReaderSupportDraft(subject: "ReaderPod iOS Feedback · \(selectedCategory.rawValue)", body: text)
    }

    var body: some View {
        NavigationStack {
            Form {
                if let issue {
                    Section {
                        Picker("Issue", selection: $reason) {
                            Text("Choose an issue").tag(nil as ReaderArticleIssue.Reason?)
                            ForEach(ReaderArticleIssue.Reason.allCases, id: \.self) { option in
                                Text(option.rawValue).tag(Optional(option))
                            }
                        }
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("reader.issue.reason")
                    } footer: {
                        if issue.publicLink == nil {
                            Text("No article link will be included. Choose an issue or add a note.")
                        }
                    }
                    if let link = issue.publicLink {
                        Section("Included article link") {
                            Text(verbatim: link).font(.callout).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } else {
                    Section {
                        Picker("Topic", selection: $selectedCategory) {
                            ForEach(FeedbackCategory.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.menu)
                    }
                }

                Section {
                    TextField(issue == nil ? "Tell us what's working or what we can improve…" : "What went wrong?",
                              text: $feedbackText, axis: .vertical)
                        .lineLimit(4...10)
                } header: {
                    Text(issue == nil ? "Message" : "Note (optional)")
                } footer: {
                    Text(verbatim: "You’ll review and send your message in Mail to \(ReaderSupportDraft.recipient).")
                }
                if copied { Label("Message copied. Nothing has been sent.", systemImage: "checkmark") }
            }
            .navigationTitle(issue == nil ? "Send Feedback" : "Report")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Open Mail") {
                        guard let draft, !isSubmitting else { return }
                        submit(draft)
                    }
                    .disabled(draft == nil || isSubmitting)
                }
            }
            .onChange(of: feedbackText) { copied = false }
            .onChange(of: reason) { copied = false }
            .onChange(of: selectedCategory) { copied = false }
            .alert(item: $unavailable) { message in
                Alert(
                    title: Text("Mail Unavailable"),
                    message: Text(verbatim: "Nothing was sent. You can copy your message and email it to \(ReaderSupportDraft.recipient)."),
                    primaryButton: .default(Text(issue == nil ? "Copy Feedback" : "Copy Report")) {
                        UIPasteboard.general.string = message.body
                        ClipboardLinkPromptModifier.markInternalCopyHandled()
                        copied = true
                    },
                    secondaryButton: .cancel()
                )
            }
        }
        .presentationDetents(issue == nil ? [.medium, .large] : [.large])
    }

    private func submit(_ message: ReaderSupportDraft) {
        guard let url = message.emailURL else {
            unavailable = message
            return
        }
        isSubmitting = true
        openURL(url) { accepted in
            isSubmitting = false
            if accepted { dismiss() } else { unavailable = message }
        }
    }
}
