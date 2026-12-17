import Foundation
import Testing

// MARK: - Helpers

private func iosDirectoryURL() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // ReaderPodCoreTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // ReaderPodCore
        .deletingLastPathComponent() // Packages
        .deletingLastPathComponent() // ios
}

private func loadAppSource(relativePath: String) throws -> String {
    let url = iosDirectoryURL().appendingPathComponent(relativePath)
    return try String(contentsOf: url, encoding: .utf8)
}

/// Extracts the balanced `{ ... }` block for the declaration matching `anchor` in Swift source,
/// ignoring braces inside line comments and double-quoted string literals.
private func extractBlock(containing anchor: String, in source: String) throws -> String {
    let anchorRange = try #require(source.range(of: anchor), "Expected declaration matching '\(anchor)'")
    var index = anchorRange.upperBound
    while index < source.endIndex, source[index] != "{" {
        index = source.index(after: index)
    }
    try #require(index < source.endIndex && source[index] == "{", "Missing opening brace for '\(anchor)'")

    let blockStart = anchorRange.lowerBound
    var depth = 0
    var inLineComment = false
    var inString = false
    var escaped = false

    while index < source.endIndex {
        let ch = source[index]
        let next = source.index(after: index)

        if inLineComment {
            if ch == "\n" {
                inLineComment = false
            }
            index = next
            continue
        }

        if inString {
            if escaped {
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "\"" {
                inString = false
            }
            index = next
            continue
        }

        if ch == "/", next < source.endIndex, source[next] == "/" {
            inLineComment = true
            index = source.index(after: next)
            continue
        }

        if ch == "\"" {
            inString = true
            index = next
            continue
        }

        if ch == "{" {
            depth += 1
        } else if ch == "}" {
            depth -= 1
            if depth == 0 {
                return String(source[blockStart...index])
            }
        }
        index = next
    }

    Issue.record("Unbalanced braces while parsing '\(anchor)'")
    return ""
}

// MARK: - Permanent Clerk Auth Completion & Fail-Closed Contract Tests

struct AuthSignInCompletionContractTests {
    private static let liveServicesPath = "Apps/ReaderPodApp/Services/LiveServicesManager.swift"
    private static let featuresPath = "Apps/ReaderPodApp/SharedUI/ReaderPodAppStore+Features.swift"

    @Test func verifyEmailCodeNeverDiscardsClerkVerificationResults() throws {
        let source = try loadAppSource(relativePath: Self.liveServicesPath)
        let body = try extractBlock(containing: "public static func verifyEmailCode(", in: source)

        #expect(!body.contains("_ = try await"), "verifyEmailCode must never discard Clerk SignIn/SignUp verification results")
        #expect(!body.contains("_ = try await signIn.verifyCode"))
        #expect(!body.contains("_ = try await signUp.verifyEmailCode"))
        #expect(body.contains("let verifiedSignIn = try await signIn.verifyCode(code)"))
        #expect(body.contains("try await completeSignInResult(verifiedSignIn, provider: \"Email\")"))
        #expect(body.contains("let verifiedSignUp = try await signUp.verifyEmailCode(code)"))
        #expect(body.contains("try await completeSignUpResult(verifiedSignUp, provider: \"Email\")"))
        #expect(body.contains("await syncAuthenticatedIdentity()"))
    }

    @Test func appleAndGoogleSignInNeverDiscardTransferFlowResults() throws {
        let source = try loadAppSource(relativePath: Self.liveServicesPath)

        for (anchor, provider, callSnippet) in [
            ("public static func signInWithApple(", "Apple", "Clerk.shared.auth.signInWithApple()"),
            ("public static func signInWithGoogle(", "Google", "Clerk.shared.auth.signInWithOAuth(provider: .google)")
        ] {
            let body = try extractBlock(containing: anchor, in: source)

            #expect(
                !body.contains("_ = try await"),
                "\(anchor) must never discard Clerk TransferFlowResult with `_ = try await`"
            )
            #expect(body.contains("guard isClerkConfigured else"))
            #expect(body.contains("Clerk.shared.user != nil, Clerk.shared.session?.status == .active"))
            #expect(body.contains("let result = try await \(callSnippet)"))
            #expect(body.contains("let retryResult = try await \(callSnippet)"))
            #expect(body.contains("try await completeTransferFlowResult(result, provider: \"\(provider)\")"))
            #expect(body.contains("try await completeTransferFlowResult(retryResult, provider: \"\(provider)\")"))
            #expect(body.contains("try await activateAndVerifyAuthenticatedSession(createdSessionId: nil, provider: \"\(provider)\")"))
        }
    }

    @Test func completionHelpersEnforceCompleteStatusSessionActivationAndNonNilUser() throws {
        let source = try loadAppSource(relativePath: Self.liveServicesPath)

        let signInHelper = try extractBlock(containing: "private static func completeSignInResult(", in: source)
        #expect(signInHelper.contains("guard signIn.status == .complete else"))
        #expect(signInHelper.contains("throw AccountAuthError.incompleteSignIn("))
        #expect(signInHelper.contains("createdSessionId: signIn.createdSessionId"))

        let signUpHelper = try extractBlock(containing: "private static func completeSignUpResult(", in: source)
        #expect(signUpHelper.contains("guard signUp.status == .complete else"))
        #expect(signUpHelper.contains("signUp.missingFields"))
        #expect(signUpHelper.contains("signUp.unverifiedFields"))
        #expect(signUpHelper.contains("throw AccountAuthError.incompleteSignUp("))
        #expect(signUpHelper.contains("createdSessionId: signUp.createdSessionId"))

        let transferHelper = try extractBlock(containing: "private static func completeTransferFlowResult(", in: source)
        #expect(transferHelper.contains("case .signIn(let signIn):"))
        #expect(transferHelper.contains("case .signUp(let signUp):"))
        #expect(transferHelper.contains("try await completeSignInResult(signIn, provider: provider)"))
        #expect(transferHelper.contains("try await completeSignUpResult(signUp, provider: provider)"))

        let activationHelper = try extractBlock(containing: "private static func activateAndVerifyAuthenticatedSession(", in: source)
        #expect(activationHelper.contains("Clerk.shared.session?.id != sessionId || Clerk.shared.user == nil"))
        #expect(activationHelper.contains("try await Clerk.shared.auth.setActive(sessionId:"))
        #expect(activationHelper.contains("if session.status == .pending"))
        #expect(activationHelper.contains("throw AccountAuthError.sessionPendingTasks(provider: provider)"))
        #expect(activationHelper.contains("session.status == .active"))
        #expect(activationHelper.contains("Clerk.shared.user != nil"))
        #expect(activationHelper.contains("let user = Clerk.shared.user"))
        #expect(activationHelper.contains("!user.id.isEmpty"))
        #expect(activationHelper.contains("throw AccountAuthError.sessionNotEstablished(provider: provider)"))
    }

    @Test func syncAuthenticatedIdentityInitializesProductSession() throws {
        let source = try loadAppSource(relativePath: Self.liveServicesPath)

        let ensureHelper = try extractBlock(containing: "public static func ensureProductSessionInitialized() async -> Bool", in: source)
        #expect(ensureHelper.contains("guard let lease = productReadLease else"))
        #expect(ensureHelper.contains("preparedProductToken()"))
        #expect(ensureHelper.contains("hasProductAdmission(lease)"))

        let preparedTokenHelper = try extractBlock(containing: "fileprivate static func preparedProductToken()", in: source)
        #expect(preparedTokenHelper.contains("initializeProductAccount()"))

        let syncHelper = try extractBlock(containing: "public static func syncAuthenticatedIdentity() async", in: source)
        #expect(syncHelper.contains("await ensureProductSessionInitialized()"))
    }

    @Test func errorClassifierHandlesAccountAuthAndAppleErrorsWithoutBreakingAccountActionError() throws {
        let liveServicesSource = try loadAppSource(relativePath: Self.liveServicesPath)
        let actionErrorBlock = try extractBlock(containing: "public enum AccountActionError: LocalizedError", in: liveServicesSource)
        #expect(actionErrorBlock.contains("case notConfigured"))
        #expect(actionErrorBlock.contains("case notSignedIn"))
        let declaredCases = actionErrorBlock
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("case ") && !$0.hasPrefix("case .") }
        #expect(
            declaredCases == ["case notConfigured", "case notSignedIn"],
            "AccountActionError must remain 2-case to preserve exhaustive switches in OnboardingView"
        )

        let featuresSource = try loadAppSource(relativePath: Self.featuresPath)
        let classifierBlock = try extractBlock(containing: "static func classifyAccountMutationError(", in: featuresSource)
        #expect(classifierBlock.contains("error as? AccountAuthError"))
        #expect(classifierBlock.contains("case .incompleteSignUp"))
        #expect(classifierBlock.contains("case .incompleteSignIn"))
        #expect(classifierBlock.contains("case .sessionNotEstablished"))
        #expect(classifierBlock.contains("case .sessionPendingTasks"))
        #expect(classifierBlock.contains("error as? ASAuthorizationError"))
        #expect(classifierBlock.contains("missing_requirements"))
    }
}
