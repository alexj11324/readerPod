import SwiftUI

/// Keyboard-docked bottom in-article find bar extracted from `ArticleReaderView`.
struct ReaderFindBarView: View {
    @Binding var query: String
    @Binding var currentMatchIndex: Int
    let matchCount: Int
    var isFocused: FocusState<Bool>.Binding
    let backgroundColor: Color
    let onQueryChanged: () -> Void
    let onPreviousMatch: () -> Void
    let onNextMatch: () -> Void
    let onDone: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)

                    TextField("Search in article...", text: $query)
                        .focused(isFocused)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit {
                            onNextMatch()
                        }
                        .font(.body)
                        .onChange(of: query) { _, _ in
                            onQueryChanged()
                        }

                    if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(matchCount == 0 ? "No matches" : "\(min(max(0, currentMatchIndex), matchCount - 1) + 1)/\(matchCount)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .layoutPriority(1)
                    }

                    if !query.isEmpty {
                        Button {
                            query = ""
                            onQueryChanged()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, query.isEmpty ? 12 : 2)
                .frame(minHeight: 44)
                .readerPodGlassCapsule(interactive: true)

                Button(action: onPreviousMatch) {
                    Image(systemName: "chevron.up")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(matchCount == 0 ? Color.secondary.opacity(0.4) : Color.accentColor)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(matchCount == 0)
                .accessibilityLabel("Previous match")

                Button(action: onNextMatch) {
                    Image(systemName: "chevron.down")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(matchCount == 0 ? Color.secondary.opacity(0.4) : Color.accentColor)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(matchCount == 0)
                .accessibilityLabel("Next match")

                Button("Done", action: onDone)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(minHeight: 44)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(backgroundColor)
        }
    }
}
