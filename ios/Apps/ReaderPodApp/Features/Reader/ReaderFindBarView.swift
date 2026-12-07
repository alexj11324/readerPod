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
            HStack(spacing: 12) {
                TextField("Search in article...", text: $query)
                    .focused(isFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.body)
                    .onChange(of: query) { _, _ in
                        onQueryChanged()
                    }

                if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(matchCount == 0 ? "0/0" : "\(currentMatchIndex + 1)/\(matchCount)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Button(action: onPreviousMatch) {
                    Image(systemName: "chevron.up")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(matchCount == 0 ? Color.secondary.opacity(0.4) : Color.accentColor)
                }
                .disabled(matchCount == 0)

                Button(action: onNextMatch) {
                    Image(systemName: "chevron.down")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(matchCount == 0 ? Color.secondary.opacity(0.4) : Color.accentColor)
                }
                .disabled(matchCount == 0)

                Button("Done", action: onDone)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(backgroundColor)
        }
    }
}
