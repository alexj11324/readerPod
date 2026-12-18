import Foundation

/// Remote-controllable configuration for ReaderPod's silent auto-activated complimentary Pro trial.
/// Delivered via PostHog `auto_free_trial_enabled` JSON payload with safe local defaults.
public struct ReverseTrialRemoteConfig: Codable, Equatable, Sendable {
    public let trialDays: Int
    public let requireAuthenticatedAccount: Bool
    public let frontierTTSTrialCharLimit: Int

    public static let `default` = ReverseTrialRemoteConfig()

    public init(
        trialDays: Int = 7,
        requireAuthenticatedAccount: Bool = true,
        frontierTTSTrialCharLimit: Int = 120_000
    ) {
        self.trialDays = min(max(1, trialDays), 30)
        self.requireAuthenticatedAccount = requireAuthenticatedAccount
        self.frontierTTSTrialCharLimit = min(max(0, frontierTTSTrialCharLimit), 500_000)
    }

    private enum CodingKeys: String, CodingKey {
        case trialDays = "trial_days"
        case requireAuthenticatedAccount = "require_authenticated_account"
        case frontierTTSTrialCharLimit = "frontier_tts_trial_char_limit"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            trialDays: (try? container.decodeIfPresent(Int.self, forKey: .trialDays)) ?? 7,
            requireAuthenticatedAccount: (try? container.decodeIfPresent(Bool.self, forKey: .requireAuthenticatedAccount)) ?? true,
            frontierTTSTrialCharLimit: (try? container.decodeIfPresent(Int.self, forKey: .frontierTTSTrialCharLimit)) ?? 120_000
        )
    }
}

/// One-time complimentary trial record bound to an authenticated user account.
public struct ReverseTrialRecord: Codable, Equatable, Sendable {
    public let accountKey: String
    public let startedAt: Date
    public let expiresAt: Date
    public let trialDaysGranted: Int

    public init(
        accountKey: String,
        startedAt: Date,
        expiresAt: Date,
        trialDaysGranted: Int
    ) {
        self.accountKey = accountKey
        self.startedAt = startedAt
        self.expiresAt = expiresAt
        self.trialDaysGranted = trialDaysGranted
    }
}

/// Compact persisted store of per-account complimentary trial records (`UserDefaults`, < 2 KB).
public struct ReverseTrialStoreState: Codable, Equatable, Sendable {
    public var recordsByAccount: [String: ReverseTrialRecord]

    public static let maxStoredAccounts = 8

    public init(recordsByAccount: [String: ReverseTrialRecord] = [:]) {
        self.recordsByAccount = recordsByAccount
    }

    public mutating func upsert(_ record: ReverseTrialRecord) {
        recordsByAccount[record.accountKey] = record
        if recordsByAccount.count > Self.maxStoredAccounts {
            let sorted = recordsByAccount.values.sorted { $0.startedAt > $1.startedAt }
            recordsByAccount = Dictionary(
                uniqueKeysWithValues: sorted.prefix(Self.maxStoredAccounts).map { ($0.accountKey, $0) }
            )
        }
    }
}

/// Result of evaluating a user's silent auto-activated complimentary Pro trial.
public enum ReverseTrialEvaluation: Equatable, Sendable {
    /// No authenticated account is signed in yet.
    case notSignedIn
    /// User already holds a paid StoreKit / RevenueCat Pro subscription.
    case paidSubscriptionActive
    /// Complimentary trial is active right now (no card, no auto-renewal, stops automatically).
    case active(daysRemaining: Int, expiresAt: Date, newlyActivated: Bool)
    /// Complimentary trial already ended and silently reverted to Free.
    case expired(endedAt: Date)
    /// Remote feature flag disabled trial auto-activation for accounts without an existing record.
    case disabled

    public var isActive: Bool {
        if case .active = self { return true }
        return false
    }

    public var daysRemaining: Int {
        if case .active(let days, _, _) = self { return days }
        return 0
    }

    public var expiresAt: Date? {
        if case .active(_, let date, _) = self { return date }
        return nil
    }

    public var newlyActivated: Bool {
        if case .active(_, _, let fresh) = self { return fresh }
        return false
    }
}

/// Pure, deterministic state machine for ReaderPod's silent 7-day auto-activated Pro trial.
///
/// Apple App Store Guideline 3.1.1 / 3.1.2 guarantees:
/// - Grants complimentary time-limited Pro access silently on sign-in (Gmail / Apple / Email) with NO payment sheet and NO auto-charge.
/// - Automatically and silently reverts to Free when `expiresAt` is reached; paid upgrades always go through StoreKit 2 IAP.
/// - Never re-grants a second trial to the same account after expiration or sign-out/sign-in.
public enum ReverseTrialPolicyEngine {
    public static func normalizedAccountKey(userID: String?, email: String?) -> String? {
        if let userID {
            let trimmed = userID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return "uid:\(trimmed.lowercased())"
            }
        }
        if let email {
            let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !trimmed.isEmpty {
                return "email:\(trimmed)"
            }
        }
        return nil
    }

    public static func reconcile(
        state: inout ReverseTrialStoreState,
        accountKey: String?,
        isAuthenticated: Bool,
        isPaidSubscriber: Bool,
        isFeatureEnabled: Bool,
        config: ReverseTrialRemoteConfig = .default,
        now: Date
    ) -> ReverseTrialEvaluation {
        if isPaidSubscriber {
            return .paidSubscriptionActive
        }

        if config.requireAuthenticatedAccount {
            guard isAuthenticated, let key = accountKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
                return .notSignedIn
            }
            return reconcileForKey(
                state: &state,
                key: key,
                isFeatureEnabled: isFeatureEnabled,
                config: config,
                now: now
            )
        }

        let key = accountKey?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "device:default"
        return reconcileForKey(
            state: &state,
            key: key,
            isFeatureEnabled: isFeatureEnabled,
            config: config,
            now: now
        )
    }

    private static func reconcileForKey(
        state: inout ReverseTrialStoreState,
        key: String,
        isFeatureEnabled: Bool,
        config: ReverseTrialRemoteConfig,
        now: Date
    ) -> ReverseTrialEvaluation {
        if let existing = state.recordsByAccount[key] {
            if existing.expiresAt > now {
                let remainingSeconds = existing.expiresAt.timeIntervalSince(now)
                let daysLeft = max(1, Int(ceil(remainingSeconds / 86_400.0)))
                return .active(daysRemaining: daysLeft, expiresAt: existing.expiresAt, newlyActivated: false)
            }
            return .expired(endedAt: existing.expiresAt)
        }

        guard isFeatureEnabled else {
            return .disabled
        }

        let expiresAt = now.addingTimeInterval(TimeInterval(config.trialDays) * 86_400.0)
        let record = ReverseTrialRecord(
            accountKey: key,
            startedAt: now,
            expiresAt: expiresAt,
            trialDaysGranted: config.trialDays
        )
        state.upsert(record)
        return .active(daysRemaining: config.trialDays, expiresAt: expiresAt, newlyActivated: true)
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
