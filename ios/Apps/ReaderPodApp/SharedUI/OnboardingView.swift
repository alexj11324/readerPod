import ReaderPodShaders
import SwiftUI

/// Onboarding splash and welcome experience backed by the procedural Bayer dithering Metal shader.
/// Automatically freezes shader animation and simplifies transitions when Reduce Motion is enabled.
public struct OnboardingView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    public let onContinue: () -> Void
    public let onExplorePro: () -> Void

    @State private var emailAddress: String = ""
    @State private var isShowingEmailOTP: Bool = false

    public init(
        onContinue: @escaping () -> Void,
        onExplorePro: @escaping () -> Void
    ) {
        self.onContinue = onContinue
        self.onExplorePro = onExplorePro
    }

    public var body: some View {
        ZStack {
            ProceduralDitheringBackground(
                colorBack: backgroundBackColor,
                colorFront: backgroundFrontColor,
                pixelSize: 3.0,
                speed: reduceMotion ? 0.0 : 0.75
            )
            .accessibilityHidden(true)

            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Spacer(minLength: 48)

                    VStack(alignment: .leading, spacing: 12) {
                        Label("ReaderPod", systemImage: "books.vertical.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isHeader)

                        Text("A calm home for global long-form reading.")
                            .font(.largeTitle.weight(.bold))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)

                        Text("Save articles, X threads, WeChat essays, YouTube lectures, and podcast transcripts into one offline-ready Queue.")
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: 14) {
                        OnboardingPillarRow(
                            icon: "arrow.down.doc",
                            title: "Save from anywhere in < 1 second",
                            detail: "Non-blocking Share Extension with offline App Group sync."
                        )
                        OnboardingPillarRow(
                            icon: "captions.bubble",
                            title: "Transcript-First for Video & Podcasts",
                            detail: "Timestamped transcripts with speaker and track provenance."
                        )
                        OnboardingPillarRow(
                            icon: "lock.shield",
                            title: "Respectful & Private by Design",
                            detail: "Strict three-zone isolation and transparent paywall fallback."
                        )
                    }
                    .padding(16)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                    VStack(spacing: 12) {
                        Button {
                            onContinue()
                        } label: {
                            Label("Continue with Apple", systemImage: "apple.logo")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityHint("Signs in with Apple via Clerk authentication")

                        Button {
                            onContinue()
                        } label: {
                            Label("Continue with Google", systemImage: "globe")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityHint("Signs in with Google via Clerk authentication")

                        Button {
                            isShowingEmailOTP.toggle()
                        } label: {
                            Text("Use Email Verification Code")
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.plain)

                        if isShowingEmailOTP {
                            VStack(spacing: 10) {
                                TextField("name@example.com", text: $emailAddress)
                                    .textContentType(.emailAddress)
                                    .keyboardType(.emailAddress)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .textFieldStyle(.roundedBorder)

                                Button("Send One-Time Code") {
                                    onContinue()
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(emailAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                            .padding(12)
                            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }

                    Button("Explore ReaderPod Pro") {
                        onExplorePro()
                    }
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 4)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 32)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: isShowingEmailOTP)
    }

    private var backgroundBackColor: Color {
        colorScheme == .dark
            ? Color(red: 0.06, green: 0.06, blue: 0.07)
            : Color(red: 0.94, green: 0.94, blue: 0.96)
    }

    private var backgroundFrontColor: Color {
        colorScheme == .dark
            ? Color(red: 0.20, green: 0.21, blue: 0.25)
            : Color(red: 0.84, green: 0.85, blue: 0.89)
    }
}

private struct OnboardingPillarRow: View {
    let icon: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 28)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

#Preview {
    OnboardingView(onContinue: {}, onExplorePro: {})
}
