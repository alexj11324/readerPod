import ReaderPodCore
import SwiftUI
import UIKit

/// Search home visual components shared with the live search state.
struct LibrarySearchDock: View {
    @Bindable var store: ReaderPodAppStore
    let surfaceBackground: Color
    let cardBackground: Color
    let cardOutline: Color
    let cardShadowColor: Color

    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isHomeSearchFocused: Bool

    var body: some View {
        VStack(spacing: 8) {
            if #available(iOS 26.1, *), store.audioPlayer.hasActiveSession, store.activeReaderDepth == 0 {
                AudioMiniPlayerView(controller: store.audioPlayer) {
                    store.isPresentingRootAudioSheet = true
                }
            }

            HStack(spacing: 12) {
                searchContextMenu

                HStack(spacing: 9) {
                    Image("SearchHome-magnifier")
                        .foregroundStyle(.primary)
                        .accessibilityHidden(true)
                    TextField(
                        "Search",
                        text: $store.searchQuery,
                        prompt: Text("Search").foregroundStyle(
                            colorScheme == .dark ? Color(uiColor: .secondaryLabel) : Color(white: 110 / 255)
                        )
                    )
                        .font(.callout)
                        .textInputAutocapitalization(.never)
                        .submitLabel(.search)
                        .focused($isHomeSearchFocused)
                        .accessibilityLabel("Search your library")
                        .accessibilityIdentifier("readerpod.search.field")
                        .onSubmit { isHomeSearchFocused = false }
                    if !store.searchQuery.isEmpty {
                        Button {
                            store.searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 48)
                .background(cardBackground, in: Capsule())
                .overlay { Capsule().strokeBorder(cardOutline) }
                .shadow(color: cardShadowColor, radius: 8, y: 4)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 2)
        .background(surfaceBackground.ignoresSafeArea(edges: .bottom))
    }

    private var searchContextMenu: some View {
        Menu {
            ForEach(PrimaryDestination.allCases.filter { $0 != .search }) { destination in
                Button {
                    isHomeSearchFocused = false
                    store.selectedPrimaryTab = destination
                } label: {
                    Label(destination.title, systemImage: destination.systemImage)
                }
            }
            Button {
                isHomeSearchFocused = false
                store.isPresentingProfileSheet = true
            } label: {
                Label("Profile and settings", systemImage: "person")
            }
        } label: {
            Image("SearchHome-context")
                .foregroundStyle(.primary)
                .frame(width: 48, height: 48)
                .background(cardBackground, in: Circle())
                .overlay { Circle().strokeBorder(cardOutline) }
                .shadow(color: cardShadowColor, radius: 5, y: 4)
                .contentShape(Circle())
        }
        .accessibilityLabel("Library navigation")
        .accessibilityIdentifier("readerpod.search.navigation")
    }
}

struct SearchHomeShortcutCard: View {
    let title: LocalizedStringKey
    let asset: String
    let systemImage: String
    let iconColor: Color
    let count: Int
    let usesPhoneSearchHome: Bool
    let cardBackground: Color
    let cardOutline: Color
    let cardShadowColor: Color

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: usesPhoneSearchHome ? 18 : 16)
        return VStack(alignment: .leading, spacing: usesPhoneSearchHome ? 9 : 12) {
            if usesPhoneSearchHome {
                Image("SearchHome-\(asset)")
                    .accessibilityHidden(true)
            } else {
                HStack {
                    Image(systemName: systemImage)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(iconColor)
                    Spacer(minLength: 4)
                    Text(verbatim: "\(count)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            Text(title)
                .font(.callout.weight(.semibold))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: usesPhoneSearchHome ? 78 : nil, alignment: .leading)
        .background(cardBackground, in: shape)
        .overlay { if usesPhoneSearchHome { shape.strokeBorder(cardOutline) } }
        .shadow(color: cardShadowColor, radius: 5, y: 2)
        .contentShape(shape)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(Text(verbatim: "\(count)"))
    }
}

struct SearchHomePanel: ViewModifier {
    let background: Color
    let outline: Color
    let shadow: Color
    let showsOutline: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: showsOutline ? 20 : 16)
        content
            .background(background, in: shape)
            .overlay { if showsOutline { shape.strokeBorder(outline) } }
            .shadow(color: shadow, radius: 5, y: 2)
    }
}

struct LibrarySearchTitle: View {
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 32

    var body: some View {
        Text("Search")
            .font(.system(size: size, weight: .bold))
            .tracking(-0.4)
            .accessibilityAddTraits(.isHeader)
    }
}

struct LibrarySearchLoadingResults<Row: View>: View {
    @ViewBuilder let row: (LibraryItemViewModel) -> Row

    var body: some View {
        ScrollView {
            LibraryLoadingRows(label: "Loading Search", row: row)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
        }
        .scrollDismissesKeyboard(.interactively)
    }
}
