import Foundation

/// Remote-controllable configuration for Apple's native App Store review prompt (`requestReview`).
///
/// Enforces Apple Human Interface Guidelines (Ratings & Reviews) and App Store Review Guideline 5.6.1:
/// - Minimum 14-day spacing floor between prompts (default 90 days)
/// - Maximum 3 prompts per rolling 365-day window (matches Apple StoreKit's hard limit)
/// - Never asks on first launch or during onboarding
/// - Never gates or filters users with a custom "Do you like this app?" pre-prompt
public struct InAppReviewRemoteConfig: Codable, Equatable, Sendable {
    public static let minimumAllowedCooldownDays = 14
    public static let maximumAllowedPromptsPerYear = 3

    public let minDaysSinceFirstLaunch: Int
    public let minCompletedArticles: Int
    public let minPositiveEvents: Int
    public let minDaysBetweenPrompts: Int
    public let maxPromptsPerYear: Int
    public let maxOncePerVersion: Bool
    public let appStoreID: String?

    public static let `default` = InAppReviewRemoteConfig()

    public init(
        minDaysSinceFirstLaunch: Int = 3,
        minCompletedArticles: Int = 2,
        minPositiveEvents: Int = 4,
        minDaysBetweenPrompts: Int = 90,
        maxPromptsPerYear: Int = 3,
        maxOncePerVersion: Bool = true,
        appStoreID: String? = nil
    ) {
        self.minDaysSinceFirstLaunch = min(max(minDaysSinceFirstLaunch, 1), 365)
        self.minCompletedArticles = min(max(minCompletedArticles, 1), 100)
        self.minPositiveEvents = min(max(minPositiveEvents, 1), 200)
        self.minDaysBetweenPrompts = min(max(minDaysBetweenPrompts, Self.minimumAllowedCooldownDays), 365)
        self.maxPromptsPerYear = min(max(maxPromptsPerYear, 1), Self.maximumAllowedPromptsPerYear)
        self.maxOncePerVersion = maxOncePerVersion
        self.appStoreID = Self.sanitizedAppStoreID(appStoreID)
    }

    private enum CodingKeys: String, CodingKey {
        case minDaysSinceFirstLaunch = "min_days_since_first_launch"
        case minCompletedArticles = "min_completed_articles"
        case minPositiveEvents = "min_positive_events"
        case minDaysBetweenPrompts = "min_days_between_prompts"
        case maxPromptsPerYear = "max_prompts_per_year"
        case maxOncePerVersion = "max_once_per_version"
        case appStoreID = "app_store_id"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Self.default
        let minDays = (try? container.decodeIfPresent(Int.self, forKey: .minDaysSinceFirstLaunch))
            ?? defaults.minDaysSinceFirstLaunch
        let minCompleted = (try? container.decodeIfPresent(Int.self, forKey: .minCompletedArticles))
            ?? defaults.minCompletedArticles
        let minEvents = (try? container.decodeIfPresent(Int.self, forKey: .minPositiveEvents))
            ?? defaults.minPositiveEvents
        let cooldown = (try? container.decodeIfPresent(Int.self, forKey: .minDaysBetweenPrompts))
            ?? defaults.minDaysBetweenPrompts
        let maxPerYear = (try? container.decodeIfPresent(Int.self, forKey: .maxPromptsPerYear))
            ?? defaults.maxPromptsPerYear
        let oncePerVersion = (try? container.decodeIfPresent(Bool.self, forKey: .maxOncePerVersion))
            ?? defaults.maxOncePerVersion
        let rawAppStoreID = try? container.decodeIfPresent(String.self, forKey: .appStoreID)

        self.init(
            minDaysSinceFirstLaunch: minDays,
            minCompletedArticles: minCompleted,
            minPositiveEvents: minEvents,
            minDaysBetweenPrompts: cooldown,
            maxPromptsPerYear: maxPerYear,
            maxOncePerVersion: oncePerVersion,
            appStoreID: rawAppStoreID
        )
    }

    public static func sanitizedAppStoreID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 6, trimmed.allSatisfy(\.isASCII), trimmed.allSatisfy(\.isNumber) else {
            return nil
        }
        return trimmed
    }
}

/// Natural completed user value moments that qualify for Apple's native review prompt once the user
/// returns to a calm, non-reading surface.
public enum InAppReviewTriggerReason: String, Codable, Equatable, Sendable {
    case articleCompleted = "article_completed"
    case highlightCreated = "highlight_created"
    case folioAnswered = "folio_answered"
    case articleSaved = "article_saved"
}

/// Compact persisted scalar engagement snapshot (< 1 KB) stored in UserDefaults.
public struct InAppReviewEngagementSnapshot: Codable, Equatable, Sendable {
    public var firstLaunchAt: Date?
    public var completedArticleCount: Int
    public var highlightCount: Int
    public var folioSuccessCount: Int
    public var savedArticleCount: Int
    public var promptHistoryDates: [Date]
    public var lastPromptedAppVersion: String?
    public var pendingTriggerReason: InAppReviewTriggerReason?

    public init(
        firstLaunchAt: Date? = nil,
        completedArticleCount: Int = 0,
        highlightCount: Int = 0,
        folioSuccessCount: Int = 0,
        savedArticleCount: Int = 0,
        promptHistoryDates: [Date] = [],
        lastPromptedAppVersion: String? = nil,
        pendingTriggerReason: InAppReviewTriggerReason? = nil
    ) {
        self.firstLaunchAt = firstLaunchAt
        self.completedArticleCount = max(0, completedArticleCount)
        self.highlightCount = max(0, highlightCount)
        self.folioSuccessCount = max(0, folioSuccessCount)
        self.savedArticleCount = max(0, savedArticleCount)
        self.promptHistoryDates = promptHistoryDates
        self.lastPromptedAppVersion = lastPromptedAppVersion
        self.pendingTriggerReason = pendingTriggerReason
    }

    public var totalPositiveEvents: Int {
        completedArticleCount + highlightCount + folioSuccessCount + savedArticleCount
    }
}

/// Runtime surface state passed to `InAppReviewPolicyEngine` so prompts never interrupt active tasks.
public struct InAppReviewSurfaceContext: Equatable, Sendable {
    public let hasCompletedOnboarding: Bool
    public let isCalmSurface: Bool
    public let currentAppVersion: String
    public let didShowReviewPromptThisSession: Bool
    public let didShowPromoPopupThisSession: Bool

    public init(
        hasCompletedOnboarding: Bool,
        isCalmSurface: Bool,
        currentAppVersion: String,
        didShowReviewPromptThisSession: Bool = false,
        didShowPromoPopupThisSession: Bool = false
    ) {
        self.hasCompletedOnboarding = hasCompletedOnboarding
        self.isCalmSurface = isCalmSurface
        self.currentAppVersion = currentAppVersion
        self.didShowReviewPromptThisSession = didShowReviewPromptThisSession
        self.didShowPromoPopupThisSession = didShowPromoPopupThisSession
    }
}

public enum InAppReviewSkipReason: String, Equatable, Sendable {
    case disabledByRemoteFlag = "disabled_by_remote_flag"
    case onboardingIncomplete = "onboarding_incomplete"
    case busySurface = "busy_surface"
    case alreadyPromptedThisSession = "already_prompted_this_session"
    case promoShownThisSession = "promo_shown_this_session"
    case noPendingMilestone = "no_pending_milestone"
    case insufficientInstallAge = "insufficient_install_age"
    case insufficientEngagement = "insufficient_engagement"
    case alreadyPromptedThisVersion = "already_prompted_this_version"
    case cooldownActive = "cooldown_active"
    case yearlyCapReached = "yearly_cap_reached"
}

public enum InAppReviewEvaluationResult: Equatable, Sendable {
    case requestReview(reason: InAppReviewTriggerReason)
    case skip(InAppReviewSkipReason)
}

/// Pure, deterministic Apple StoreKit / HIG / Guideline 5.6.1 review prompt policy engine.
public enum InAppReviewPolicyEngine: Sendable {
    private static let secondsPerDay: TimeInterval = 86_400
    private static let rollingYearSeconds: TimeInterval = 365 * 86_400

    public static func evaluate(
        isFeatureEnabled: Bool,
        config: InAppReviewRemoteConfig = .default,
        snapshot: InAppReviewEngagementSnapshot,
        context: InAppReviewSurfaceContext,
        now: Date = Date()
    ) -> InAppReviewEvaluationResult {
        guard isFeatureEnabled else {
            return .skip(.disabledByRemoteFlag)
        }
        guard context.hasCompletedOnboarding else {
            return .skip(.onboardingIncomplete)
        }
        guard context.isCalmSurface else {
            return .skip(.busySurface)
        }
        guard !context.didShowReviewPromptThisSession else {
            return .skip(.alreadyPromptedThisSession)
        }
        guard !context.didShowPromoPopupThisSession else {
            return .skip(.promoShownThisSession)
        }
        guard let pendingReason = snapshot.pendingTriggerReason else {
            return .skip(.noPendingMilestone)
        }

        // Apple HIG: Never ask on first launch; wait until the user has experienced the app.
        guard let firstLaunchAt = snapshot.firstLaunchAt else {
            return .skip(.insufficientInstallAge)
        }
        let elapsedSinceFirstLaunch = now.timeIntervalSince(firstLaunchAt)
        if elapsedSinceFirstLaunch < Double(config.minDaysSinceFirstLaunch) * secondsPerDay {
            return .skip(.insufficientInstallAge)
        }

        let meetsArticleThreshold = snapshot.completedArticleCount >= config.minCompletedArticles
        let meetsPositiveEventsThreshold = snapshot.totalPositiveEvents >= config.minPositiveEvents
        guard meetsArticleThreshold || meetsPositiveEventsThreshold else {
            return .skip(.insufficientEngagement)
        }

        let normalizedVersion = context.currentAppVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        if config.maxOncePerVersion,
           !normalizedVersion.isEmpty,
           snapshot.lastPromptedAppVersion == normalizedVersion
        {
            return .skip(.alreadyPromptedThisVersion)
        }

        let recentPrompts = recentPromptDates(in: snapshot.promptHistoryDates, now: now)
        if recentPrompts.count >= config.maxPromptsPerYear {
            return .skip(.yearlyCapReached)
        }

        if let lastPromptDate = recentPrompts.max() {
            let elapsedSinceLastPrompt = now.timeIntervalSince(lastPromptDate)
            if elapsedSinceLastPrompt < Double(config.minDaysBetweenPrompts) * secondsPerDay {
                return .skip(.cooldownActive)
            }
        }

        return .requestReview(reason: pendingReason)
    }

    /// Updates the persisted snapshot after `requestReview()` is invoked.
    public static func recordPromptShown(
        in snapshot: inout InAppReviewEngagementSnapshot,
        appVersion: String,
        now: Date = Date()
    ) {
        var pruned = recentPromptDates(in: snapshot.promptHistoryDates, now: now)
        pruned.append(now)
        snapshot.promptHistoryDates = pruned
        let normalizedVersion = appVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalizedVersion.isEmpty {
            snapshot.lastPromptedAppVersion = normalizedVersion
        }
        snapshot.pendingTriggerReason = nil
    }

    /// Builds Apple's official App Store write-review deep link for user-initiated Settings buttons:
    /// `https://apps.apple.com/app/id<APP_STORE_ID>?action=write-review`.
    /// Per Apple StoreKit docs, manual buttons must open this URL instead of calling `requestReview()`.
    public static func writeReviewURL(appStoreID: String?) -> URL? {
        guard let cleanID = InAppReviewRemoteConfig.sanitizedAppStoreID(appStoreID) else {
            return nil
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "apps.apple.com"
        components.path = "/app/id\(cleanID)"
        components.queryItems = [URLQueryItem(name: "action", value: "write-review")]
        return components.url
    }

    private static func recentPromptDates(in dates: [Date], now: Date) -> [Date] {
        let cutoff = now.addingTimeInterval(-rollingYearSeconds)
        return dates.filter { $0 >= cutoff && $0 <= now.addingTimeInterval(60) }
    }
}
