import ClerkKit
import Foundation
import PostHog
import ReaderPodCore
import RevenueCat

/// Configures live Clerk, RevenueCat, and PostHog SDKs from Info.plist keys (zero hardcoded secrets in Swift).
@MainActor
public enum LiveServicesManager {
    private static var isConfigured = false

    public static var apiBaseURL: URL {
        if let raw = Bundle.main.object(forInfoDictionaryKey: "API_BASE_URL") as? String,
           !raw.isEmpty,
           let url = URL(string: raw)
        {
            return url
        }
        return URL(string: "https://readerpod-edge-gateway.orvilo-preview.workers.dev/v1")!
    }

    public static func configureIfNeeded() {
        guard !isConfigured else { return }
        isConfigured = true

        if let clerkKey = Bundle.main.object(forInfoDictionaryKey: "CLERK_PUBLISHABLE_KEY") as? String,
           !clerkKey.isEmpty
        {
            Clerk.configure(publishableKey: clerkKey)
        }

        if let rcKey = Bundle.main.object(forInfoDictionaryKey: "REVENUECAT_PUBLIC_API_KEY") as? String,
           !rcKey.isEmpty
        {
            Purchases.configure(withAPIKey: rcKey)
        }

        if let phToken = Bundle.main.object(forInfoDictionaryKey: "POSTHOG_PROJECT_TOKEN") as? String,
           !phToken.isEmpty
        {
            let phHost = (Bundle.main.object(forInfoDictionaryKey: "POSTHOG_HOST") as? String)
                .flatMap { $0.isEmpty ? nil : $0 } ?? "https://us.i.posthog.com"
            let config = PostHogConfig(apiKey: phToken, host: phHost)
            PostHogSDK.shared.setup(config)
        }
    }

    /// Starts Clerk Email OTP sign-in (falling back to sign-up for new emails).
    public static func sendEmailCode(to email: String) async throws -> ClerkEmailFlow {
        do {
            let signIn = try await Clerk.shared.auth.signInWithEmailCode(emailAddress: email)
            return .signIn(signIn)
        } catch {
            let signUp = try await Clerk.shared.auth.signUp(emailAddress: email)
            let sent = try await signUp.sendEmailCode()
            return .signUp(sent)
        }
    }

    public static func verifyEmailCode(_ code: String, flow: ClerkEmailFlow) async throws {
        switch flow {
        case .signIn(let signIn):
            _ = try await signIn.verifyCode(code)
        case .signUp(let signUp):
            _ = try await signUp.verifyEmailCode(code)
        }
    }

    public static func signInWithGoogle() async throws {
        _ = try await Clerk.shared.auth.signInWithOAuth(provider: .google)
    }

    public static func signInWithApple() async throws {
        _ = try await Clerk.shared.auth.signInWithApple()
    }

    public static func signOut() async {
        try? await Clerk.shared.auth.signOut()
    }
}

public enum ClerkEmailFlow: Sendable {
    case signIn(SignIn)
    case signUp(SignUp)
}

/// Bridges ClerkKit 1.8.0 active session JWTs to `ReaderPodAPIClient` Bearer Authorization.
public struct ClerkAuthTokenProvider: AuthTokenProvider, Sendable {
    public init() {}

    public func bearerToken() async throws -> String? {
        try await Clerk.shared.auth.getToken()
    }
}
