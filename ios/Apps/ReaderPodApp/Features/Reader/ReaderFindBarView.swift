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

struct ReaderBottomFloatingPills: View {
    let isNearArticleEnd: Bool
    let bottomOverscroll: CGFloat
    let isArmedForNextArticle: Bool
    let onMoreLikeThis: () -> Void
    let onNextArticle: () -> Void

    @State private var containerWidth: CGFloat = 0
    @State private var pillWidth: CGFloat = 0

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 16) {
                pillsRow
            }
        } else {
            pillsRow
        }
    }

    private var pillsRow: some View {
        // Continuous 1:1 rubber-band progress (0 = bottom-left "More like this", 1 = dead center "Release for next")
        let linearProgress = min(max(bottomOverscroll / 84.0, 0), 1.0)
        let easedProgress = 1.0 - pow(1.0 - linearProgress, 2.0)
        let maxCenterOffset = max(0, (containerWidth - pillWidth) / 2.0 - 16.0)
        let horizontalOffset = isArmedForNextArticle ? maxCenterOffset : (maxCenterOffset * easedProgress)
        let liftScale = 1.0 + (0.04 * easedProgress)

        return HStack(spacing: 0) {
            if isNearArticleEnd || bottomOverscroll > 0 || isArmedForNextArticle {
                Button {
                    if isArmedForNextArticle {
                        onNextArticle()
                    } else {
                        onMoreLikeThis()
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: isArmedForNextArticle ? "arrow.down" : "square.stack")
                            .font(.subheadline.weight(.semibold))
                            .contentTransition(.symbolEffect(.replace))
                        Text(isArmedForNextArticle ? "Release for next" : "More like this")
                            .font(.subheadline.weight(.medium))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, isArmedForNextArticle ? 20 : 16)
                    .frame(minHeight: 44)
                    .readerPodGlassCapsule()
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onGeometryChange(for: CGFloat.self) { geo in
                    geo.size.width
                } action: { newWidth in
                    pillWidth = newWidth
                }
                .scaleEffect(liftScale)
                .offset(x: horizontalOffset)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .accessibilityLabel(isArmedForNextArticle ? "Release for next article" : "More like this")
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .onGeometryChange(for: CGFloat.self) { geo in
            geo.size.width
        } action: { newWidth in
            containerWidth = newWidth
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.82), value: isArmedForNextArticle)
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: isNearArticleEnd)
    }
}
