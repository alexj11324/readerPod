import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Sync Your Newsletters Dark Mosaic Screen (Figma 32:4527)

struct SyncNewslettersView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var isShowingGmailComingSoonAlert: Bool = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color(red: 0.08, green: 0.08, blue: 0.09)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Spacer(minLength: 60)

                // Publisher Icon Mosaic matching Figma 32:4527
                VStack(spacing: 14) {
                    HStack(spacing: 14) {
                        brandMosaicTile(assetName: "BrandWSJ", size: 80, cornerRadius: 20)

                        brandMosaicTile(assetName: "BrandEconomist", size: 66, cornerRadius: 16)
                            .offset(y: 6)
                    }

                    HStack(spacing: 14) {
                        brandMosaicTile(assetName: "BrandNYT", size: 80, cornerRadius: 20)

                        // Central Gmail Hero Tile
                        brandMosaicTile(assetName: "BrandGmail", size: 106, cornerRadius: 24)

                        brandMosaicTile(assetName: "BrandSubstack", size: 80, cornerRadius: 20)
                    }

                    HStack(spacing: 14) {
                        brandMosaicTile(assetName: "BrandNewYorker", size: 64, cornerRadius: 16)
                            .offset(y: -8)

                        brandMosaicTile(assetName: "BrandAtlantic", size: 80, cornerRadius: 20)

                        brandMosaicTile(assetName: "BrandBloomberg", size: 64, cornerRadius: 16)
                            .offset(y: -6)
                    }
                }
                .padding(.horizontal, 24)

                Spacer()

                VStack(spacing: 12) {
                    Text("Sync your newsletters")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(.white)

                    Text("Import your newsletters with our\nsecure Gmail integration")
                        .font(.subheadline)
                        .foregroundStyle(Color.white.opacity(0.55))
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 32)

                Button {
                    isShowingGmailComingSoonAlert = true
                } label: {
                    Text("Connect Gmail")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .readerPodGlassCapsule(prominent: true)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 24)
                .padding(.bottom, 28)
            }

            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .readerPodGlassCircle()
            }
            .buttonStyle(.plain)
            .padding(.leading, 16)
            .padding(.top, 12)
            .accessibilityLabel("Back")
        }
        .preferredColorScheme(.dark)
        .alert("Gmail Sync Coming Soon", isPresented: $isShowingGmailComingSoonAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Direct Gmail OAuth newsletter sync is rolling out soon. In the meantime, you can subscribe to newsletters via RSS/Feed URL or email forwarding today.")
        }
    }

    private func brandMosaicTile(
        assetName: String,
        size: CGFloat,
        cornerRadius: CGFloat
    ) -> some View {
        Image(assetName)
            .resizable()
            .scaledToFill()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.75)
            )
            .shadow(color: .black.opacity(0.32), radius: 10, y: 4)
    }
}

struct GmailBrandIcon: View {
    let size: CGFloat

    var body: some View {
        Image("BrandGmail")
            .resizable()
            .scaledToFill()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
    }
}

// MARK: - Manage Gmail Sync Sheet

struct ManageGmailSyncView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    private var surfaceBackground: Color {
        ReaderPodPalette.surfaceBackground(for: colorScheme)
    }

    var body: some View {
        VStack(spacing: 18) {
            Spacer()

            GmailBrandIcon(size: 56)

            Text("Gmail Sync Coming Soon")
                .font(.title3.weight(.bold))
                .foregroundStyle(.primary)

            Text("Direct Gmail OAuth newsletter sync is rolling out soon. You can subscribe to newsletters via RSS/Feed URL or email forwarding today.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            Spacer()

            Button {
                dismiss()
            } label: {
                Text("Done")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(Color.primary, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(surfaceBackground.ignoresSafeArea())
        .navigationTitle("Gmail Sync")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.body.weight(.semibold))
                }
                .accessibilityLabel("Back")
            }
        }
    }
}

// MARK: - Forward Newsletters Sheet (Figma 32:5343)

struct ForwardNewslettersView: View {
    let forwardingAddress: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var copiedAddress: Bool = false
    @State private var isShowingInstructions: Bool = false

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 0) {
                // Top visual half
                ZStack(alignment: .topLeading) {
                    ReaderPodPalette.surfaceBackground(for: colorScheme)

                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 44, height: 44)
                            .readerPodGlassCircle()
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, 16)
                    .padding(.top, 16)
                    .accessibilityLabel("Close")

                    VStack {
                        Spacer(minLength: 56)
                        ZStack {
                            RoundedRectangle(cornerRadius: 22, style: .continuous)
                                .fill(Color(red: 0.30, green: 0.54, blue: 0.43))
                                .frame(width: 88, height: 88)
                                .shadow(color: Color(red: 0.30, green: 0.54, blue: 0.43).opacity(0.28), radius: 14, y: 6)

                            Image(systemName: "envelope.arrow.triangle.branch")
                                .font(.system(size: 34, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                        Spacer(minLength: 40)
                    }
                    .frame(maxWidth: .infinity)
                }
                .frame(minHeight: 220)

                // Bottom card half
                VStack(alignment: .leading, spacing: 14) {
                    Text("Forward newsletters to your ReaderPod email")
                        .font(.system(size: 26, weight: .bold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text("It takes about five minutes to set up forwarding rules")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    VStack(spacing: 10) {
                        Text(copiedAddress ? "Copied to clipboard!" : "Tap to copy your ReaderPod email")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.blue)

                        Button {
                            UIPasteboard.general.string = forwardingAddress
                            withAnimation(.easeInOut(duration: 0.2)) {
                                copiedAddress = true
                            }
                            Task { @MainActor in
                                try? await Task.sleep(for: .seconds(2.0))
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    copiedAddress = false
                                }
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Text(forwardingAddress)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 4)
                                Image(systemName: copiedAddress ? "checkmark" : "doc.on.doc")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.blue)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .background(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .fill(Color.blue.opacity(0.04))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .stroke(
                                        Color.blue.opacity(0.65),
                                        style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])
                                    )
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 6)

                    Text("Follow the instructions from your desktop")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 6)

                    Button {
                        isShowingInstructions = true
                    } label: {
                        Text("View instructions")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(Color(uiColor: .systemBackground))
                            .frame(maxWidth: .infinity)
                            .frame(height: 52)
                            .readerPodGlassCapsule(prominent: true)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 4)
                }
                .padding(.horizontal, 24)
                .padding(.top, 28)
                .padding(.bottom, 24)
                .background(
                    (colorScheme == .dark ? Color(.secondarySystemGroupedBackground) : Color(.systemBackground))
                        .ignoresSafeArea(edges: .bottom)
                )
            }
        }
        .background(
            (colorScheme == .dark ? Color(.secondarySystemGroupedBackground) : Color(.systemBackground))
                .ignoresSafeArea()
        )
        .sheet(isPresented: $isShowingInstructions) {
            NavigationStack {
                List {
                    Section("1. Copy Your Address") {
                        Text(forwardingAddress)
                            .font(.subheadline.monospaced())
                            .textSelection(.enabled)
                    }
                    Section("2. Add a Forwarding Filter") {
                        Text("In Gmail, Fastmail, or iCloud Mail settings on desktop, create a rule that forwards incoming newsletters to your ReaderPod address.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Section("3. Read Calmly in Inbox") {
                        Text("Every forwarded issue arrives cleanly formatted in your ReaderPod Inbox, ready for Queue triage, translation, or AI audio.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .navigationTitle("Forwarding Setup")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { isShowingInstructions = false }
                    }
                }
            }
            .presentationDetents([.medium])
        }
    }
}

#Preview {
    NavigationStack {
        InboxListView(store: ReaderPodAppStore.previewStore())
    }
}
