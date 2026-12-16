import Foundation
import ReaderPodCore
import SwiftUI

/// The same parser is used by the editor, duplicates and the actual enqueue path.
/// Hostnames without a scheme are accepted, but pasted credentials are never saved.
enum QueueLinkAddress {
    static func parse(_ input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: { $0.isWhitespace || $0.isNewline }),
              !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !text.contains("\\"), !text.hasPrefix("//") else { return nil }
        let prepared = text.contains("://") ? text : "https://" + text
        guard let url = URL(string: prepared), let host = url.host, host.utf8.count <= 253,
              !host.contains(".."), !host.contains("%"),
              host.split(separator: ".").allSatisfy({
                  !$0.hasPrefix("-") && !$0.hasSuffix("-") && $0.utf8.count <= 63
              }), url.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        return ShareHandoff.webURL(url.absoluteString)
    }
}

struct QueueLinkEditor: View {
    let store: ReaderPodAppStore
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var draft = ""
    @State private var writeFailed = false
    @State private var initialEpoch: UUID?
    @State private var initialScope: LibraryScope?
    @State private var bound = false
    private var parsed: URL? { QueueLinkAddress.parse(draft) }
    private var isBlank: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var switched: Bool {
        bound && (initialScope == nil || initialScope != store.localLibraryScope || initialEpoch != store.readingEpoch)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Enter or paste a URL", text: $draft, axis: .vertical)
                        .lineLimit(1...5)
                        .focused($focused)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit(save)
                        .accessibilityLabel("Web address")
                        .accessibilityIdentifier("queue.link.input")
                        .onChange(of: draft) { _, _ in writeFailed = false }
                } header: {
                    Text("Web address")
                } footer: {
                    if switched {
                        Text("The active library changed. Cancel and open Save Link again.")
                    } else if writeFailed {
                        Text("Couldn’t save the link on this device. Your address is still here. Try again.")
                            .accessibilityIdentifier("queue.link.writeError")
                    } else if !isBlank && parsed == nil {
                        Label("Enter an HTTP or HTTPS address, such as example.com/article.", systemImage: "exclamationmark.circle")
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("queue.link.invalid")
                    } else {
                        Text("Save a web link to your Queue. An internet connection is needed to download the article.")
                    }
                }
            }
            .navigationTitle("Save Link")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }.accessibilityIdentifier("queue.link.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(!bound || parsed == nil || switched)
                        .accessibilityLabel("Save Link")
                        .accessibilityIdentifier("queue.link.confirm")
                }
            }
            .onAppear {
                guard !bound else { return }
                initialEpoch = store.readingEpoch
                initialScope = store.localLibraryScope
                bound = true
                focused = true
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func save() {
        guard bound, !switched, let parsed else { return }
        guard store.saveURL(parsed.absoluteString) != nil else { writeFailed = true; return }
        dismiss()
    }
}
