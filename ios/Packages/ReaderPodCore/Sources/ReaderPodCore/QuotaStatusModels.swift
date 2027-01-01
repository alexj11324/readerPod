import Foundation

/// Effective account tier resolved by the Cloudflare Edge `UserQuotaLedgerDO`.
/// Unlike `SubscriptionTier` (which models paid StoreKit/RevenueCat tiers only),
/// this includes the server-authoritative 7-day complimentary `.trial` tier.
public enum QuotaEffectiveTier: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case free
    case trial
    case plus
    case pro

    public var displayName: String {
        switch self {
        case .free:
            return String(localized: "Free", bundle: .module, comment: "Effective account tier name for the free plan")
        case .trial:
            return String(localized: "Trial", bundle: .module, comment: "Effective account tier name during complimentary trial")
        case .plus:
            return "Plus"
        case .pro:
            return "Pro"
        }
    }

    public var badgeLabel: String {
        switch self {
        case .free:
            return String(localized: "FREE", bundle: .module, comment: "Short uppercase badge label for the free plan")
        case .trial:
            return String(localized: "TRIAL", bundle: .module, comment: "Short uppercase badge label during complimentary trial")
        case .plus:
            return "PLUS"
        case .pro:
            return "PRO"
        }
    }

    /// Standard AI voices are permitted during active 7-day trial, on Plus, and on Pro (removed on Free).
    public var allowsStandardTTS: Bool {
        self != .free
    }

    /// Frontier AI voices (e.g. Fish Audio) are permitted during active 7-day trial and on Pro.
    public var allowsFrontierTTS: Bool {
        self == .pro || self == .trial
    }

    /// Maps non-trial effective tiers to their canonical `SubscriptionTier` counterpart.
    public var paidTierEquivalent: SubscriptionTier? {
        switch self {
        case .free: return .free
        case .trial: return nil
        case .plus: return .plus
        case .pro: return .pro
        }
    }

    public static func parse(_ raw: String?) -> QuotaEffectiveTier? {
        guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else {
            return nil
        }
        return QuotaEffectiveTier(rawValue: normalized)
    }
}

/// Thread-safe, modern ISO-8601 timestamp parser backed by `Date.ISO8601FormatStyle`
/// (zero legacy `ISO8601DateFormatter` / `DateFormatter` allocations).
public enum QuotaISO8601Parser {
    public static func parse(_ raw: String?) -> Date? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        let fractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        if let parsed = try? fractionalStyle.parse(trimmed) {
            return parsed
        }
        let standardStyle = Date.ISO8601FormatStyle()
        return try? standardStyle.parse(trimmed)
    }
}

/// Authoritative account quota & trial status decoded from `GET /v1/quota/me`
/// (supports both the public snake_case Edge Gateway payload and the Durable Object
/// `QuotaStatusResponse` micro-USD / camelCase wire representation).
public struct UserQuotaStatusDTO: Codable, Equatable, Sendable {
    public let tier: QuotaEffectiveTier
    public let paidTier: SubscriptionTier
    public let trialActive: Bool
    public let trialStartedAt: Date?
    public let trialExpiresAt: Date?
    public let trialDaysRemaining: Int
    public let allowStandardTTS: Bool
    public let frontierTTSAllowed: Bool

    /// Integer micro-USD counters (`1 USD = 1_000_000 micro-USD`) when exposed by the ledger.
    public let dailyMicroUsdUsed: Int?
    public let dailyMicroUsdLimit: Int?
    public let monthlyMicroUsdUsed: Int?
    public let monthlyMicroUsdLimit: Int?

    /// Per-feature usage & allowance counters exposed by `/v1/quota/me` (additive, nil when omitted).
    public let translationUsedMonth: Int?
    public let translationLimitMonth: Int?
    public let folioUsedMonth: Int?
    public let folioLimitMonth: Int?
    public let mcpUsedDay: Int?
    public let mcpLimitDay: Int?
    public let frontierTTSSecondsUsedMonth: Int?
    public let frontierTTSSecondsLimitMonth: Int?

    /// Server-computed remaining ratios (`0.0 ... 1.0`) when returned by `/v1/quota/me`.
    public let dailyRemainingRatio: Double?
    public let monthlyRemainingRatio: Double?

    /// Billing period identifier (e.g. `"2026-12"`).
    public let period: String?
    /// Raw ISO-8601 reset timestamp string as returned by the server.
    public let resetAtRaw: String?
    /// Parsed `reset_at` timestamp when valid ISO-8601.
    public let resetAt: Date?

    public init(
        tier: QuotaEffectiveTier,
        paidTier: SubscriptionTier,
        trialActive: Bool,
        trialStartedAt: Date? = nil,
        trialExpiresAt: Date? = nil,
        trialDaysRemaining: Int = 0,
        allowStandardTTS: Bool? = nil,
        frontierTTSAllowed: Bool? = nil,
        dailyMicroUsdUsed: Int? = nil,
        dailyMicroUsdLimit: Int? = nil,
        monthlyMicroUsdUsed: Int? = nil,
        monthlyMicroUsdLimit: Int? = nil,
        translationUsedMonth: Int? = nil,
        translationLimitMonth: Int? = nil,
        folioUsedMonth: Int? = nil,
        folioLimitMonth: Int? = nil,
        mcpUsedDay: Int? = nil,
        mcpLimitDay: Int? = nil,
        frontierTTSSecondsUsedMonth: Int? = nil,
        frontierTTSSecondsLimitMonth: Int? = nil,
        dailyRemainingRatio: Double? = nil,
        monthlyRemainingRatio: Double? = nil,
        period: String? = nil,
        resetAtRaw: String? = nil,
        resetAt: Date? = nil
    ) {
        self.tier = tier
        self.paidTier = paidTier
        self.trialActive = trialActive
        self.trialStartedAt = trialStartedAt
        self.trialExpiresAt = trialExpiresAt
        self.trialDaysRemaining = max(0, trialDaysRemaining)
        self.allowStandardTTS = allowStandardTTS ?? tier.allowsStandardTTS
        self.frontierTTSAllowed = frontierTTSAllowed ?? tier.allowsFrontierTTS
        self.dailyMicroUsdUsed = dailyMicroUsdUsed.map { max(0, $0) }
        self.dailyMicroUsdLimit = dailyMicroUsdLimit.map { max(0, $0) }
        self.monthlyMicroUsdUsed = monthlyMicroUsdUsed.map { max(0, $0) }
        self.monthlyMicroUsdLimit = monthlyMicroUsdLimit.map { max(0, $0) }
        self.translationUsedMonth = translationUsedMonth.map { max(0, $0) }
        self.translationLimitMonth = translationLimitMonth.map { max(0, $0) }
        self.folioUsedMonth = folioUsedMonth.map { max(0, $0) }
        self.folioLimitMonth = folioLimitMonth.map { max(0, $0) }
        self.mcpUsedDay = mcpUsedDay.map { max(0, $0) }
        self.mcpLimitDay = mcpLimitDay.map { max(0, $0) }
        self.frontierTTSSecondsUsedMonth = frontierTTSSecondsUsedMonth.map { max(0, $0) }
        self.frontierTTSSecondsLimitMonth = frontierTTSSecondsLimitMonth.map { max(0, $0) }
        self.dailyRemainingRatio = Self.clampRatio(dailyRemainingRatio)
        self.monthlyRemainingRatio = Self.clampRatio(monthlyRemainingRatio)
        self.period = period?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let cleanResetRaw = resetAtRaw?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let parsedReset = resetAt ?? QuotaISO8601Parser.parse(cleanResetRaw)
        self.resetAt = parsedReset
        self.resetAtRaw = cleanResetRaw ?? parsedReset?.formatted(.iso8601)
    }

    /// Alias matching `QuotaStatusResponse.effectiveTier`.
    public var effectiveTier: QuotaEffectiveTier { tier }

    /// Remaining daily budget ratio (`0.0 ... 1.0`), preferring server ratio or deriving from micro-USD counters.
    public var effectiveDailyRemainingRatio: Double? {
        if let dailyRemainingRatio {
            return dailyRemainingRatio
        }
        return Self.computeRemainingRatio(used: dailyMicroUsdUsed, limit: dailyMicroUsdLimit)
    }

    /// Remaining monthly budget ratio (`0.0 ... 1.0`), preferring server ratio or deriving from micro-USD counters.
    public var effectiveMonthlyRemainingRatio: Double? {
        if let monthlyRemainingRatio {
            return monthlyRemainingRatio
        }
        return Self.computeRemainingRatio(used: monthlyMicroUsdUsed, limit: monthlyMicroUsdLimit)
    }

    public var dailyMicroUsdRemaining: Int? {
        guard let used = dailyMicroUsdUsed, let limit = dailyMicroUsdLimit else { return nil }
        return max(0, limit - used)
    }

    public var monthlyMicroUsdRemaining: Int? {
        guard let used = monthlyMicroUsdUsed, let limit = monthlyMicroUsdLimit else { return nil }
        return max(0, limit - used)
    }

    public var isDailyQuotaExhausted: Bool {
        if let used = dailyMicroUsdUsed, let limit = dailyMicroUsdLimit, limit > 0 {
            return used >= limit
        }
        if let ratio = dailyRemainingRatio {
            return ratio <= 0
        }
        return false
    }

    public var isMonthlyQuotaExhausted: Bool {
        if let used = monthlyMicroUsdUsed, let limit = monthlyMicroUsdLimit, limit > 0 {
            return used >= limit
        }
        if let ratio = monthlyRemainingRatio {
            return ratio <= 0
        }
        return false
    }

    private enum CodingKeys: String, CodingKey {
        case tier
        case effectiveTierSnake = "effective_tier"
        case effectiveTierCamel = "effectiveTier"
        case paidTierSnake = "paid_tier"
        case paidTierCamel = "paidTier"
        case trialActiveSnake = "trial_active"
        case trialActiveCamel = "trialActive"
        case trialStartedAtSnake = "trial_started_at"
        case trialStartedAtMsCamel = "trialStartedAtMs"
        case trialExpiresAtSnake = "trial_expires_at"
        case trialExpiresAtMsCamel = "trialExpiresAtMs"
        case trialDaysRemainingSnake = "trial_days_remaining"
        case trialDaysRemainingCamel = "trialDaysRemaining"
        case allowStandardTTSSnake = "allow_standard_tts"
        case allowStandardTTSCamel = "allowStandardTts"
        case standardTTSAllowedSnake = "standard_tts_allowed"
        case standardTTSAllowedCamel = "standardTtsAllowed"
        case allowFrontierTTSSnake = "allow_frontier_tts"
        case allowFrontierTTSCamel = "allowFrontierTts"
        case frontierTTSAllowedSnake = "frontier_tts_allowed"
        case frontierTTSAllowedCamel = "frontierTtsAllowed"
        case dailyMicroUsdUsed = "daily_micro_usd_used"
        case dailyUsedMicroUsdSnake = "daily_used_micro_usd"
        case dailyUsedMicroUsdCamel = "dailyUsedMicroUsd"
        case dailyMicroUsdLimit = "daily_micro_usd_limit"
        case dailyCapMicroUsdSnake = "daily_cap_micro_usd"
        case dailyCapMicroUsdCamel = "dailyCapMicroUsd"
        case monthlyMicroUsdUsed = "monthly_micro_usd_used"
        case monthlyUsedMicroUsdSnake = "monthly_used_micro_usd"
        case monthlyUsedMicroUsdCamel = "monthlyUsedMicroUsd"
        case monthlyMicroUsdLimit = "monthly_micro_usd_limit"
        case monthlyCapMicroUsdSnake = "monthly_cap_micro_usd"
        case monthlyCapMicroUsdCamel = "monthlyCapMicroUsd"
        case translationUsedMonthSnake = "translation_used_month"
        case translationUsedMonthCamel = "translationUsedMonth"
        case translationLimitMonthSnake = "translation_limit_month"
        case translationLimitMonthCamel = "translationLimitMonth"
        case folioUsedMonthSnake = "folio_used_month"
        case folioUsedMonthCamel = "folioUsedMonth"
        case folioLimitMonthSnake = "folio_limit_month"
        case folioLimitMonthCamel = "folioLimitMonth"
        case mcpUsedDaySnake = "mcp_used_day"
        case mcpUsedDayCamel = "mcpUsedDay"
        case mcpLimitDaySnake = "mcp_limit_day"
        case mcpLimitDayCamel = "mcpLimitDay"
        case frontierTTSSecondsUsedMonthSnake = "frontier_tts_seconds_used_month"
        case frontierTTSSecondsUsedMonthCamel = "frontierTtsSecondsUsedMonth"
        case frontierTTSSecondsLimitMonthSnake = "frontier_tts_seconds_limit_month"
        case frontierTTSSecondsLimitMonthCamel = "frontierTtsSecondsLimitMonth"
        case dailyRemainingRatioSnake = "daily_remaining_ratio"
        case dailyRemainingRatioCamel = "dailyRemainingRatio"
        case monthlyRemainingRatioSnake = "monthly_remaining_ratio"
        case monthlyRemainingRatioCamel = "monthlyRemainingRatio"
        case period
        case resetAtSnake = "reset_at"
        case resetAtIsoCamel = "resetAtIso"
        case resetAtCamel = "resetAt"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        let rawTier = Self.firstString(in: container, keys: [.effectiveTierSnake, .tier, .effectiveTierCamel])
        let rawPaidTier = Self.firstString(in: container, keys: [.paidTierSnake, .paidTierCamel])

        guard rawTier != nil || rawPaidTier != nil else {
            throw DecodingError.keyNotFound(
                CodingKeys.tier,
                DecodingError.Context(
                    codingPath: container.codingPath,
                    debugDescription: "Quota status payload is missing tier / effective_tier / paid_tier."
                )
            )
        }

        let parsedPaidTier: SubscriptionTier
        if let rawPaidTier {
            guard let normalizedPaid = SubscriptionTier(
                rawValue: rawPaidTier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            ) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .paidTierSnake,
                    in: container,
                    debugDescription: "Unrecognized paid_tier value."
                )
            }
            parsedPaidTier = normalizedPaid
        } else if let rawTier, let effective = QuotaEffectiveTier.parse(rawTier) {
            parsedPaidTier = effective.paidTierEquivalent ?? .free
        } else {
            parsedPaidTier = .free
        }

        let parsedTier: QuotaEffectiveTier
        if let rawTier {
            guard let effective = QuotaEffectiveTier.parse(rawTier) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .tier,
                    in: container,
                    debugDescription: "Unrecognized tier value."
                )
            }
            parsedTier = effective
        } else {
            let trialFlag = Self.firstBool(in: container, keys: [.trialActiveSnake, .trialActiveCamel]) ?? false
            if trialFlag && parsedPaidTier == .free {
                parsedTier = .trial
            } else {
                parsedTier = QuotaEffectiveTier(rawValue: parsedPaidTier.rawValue) ?? .free
            }
        }

        let trialActive = Self.firstBool(in: container, keys: [.trialActiveSnake, .trialActiveCamel])
            ?? (parsedTier == .trial)
        let trialStartedAt = Self.decodeTimestamp(
            in: container,
            isoKey: .trialStartedAtSnake,
            epochMsKey: .trialStartedAtMsCamel
        )
        let trialExpiresAt = Self.decodeTimestamp(
            in: container,
            isoKey: .trialExpiresAtSnake,
            epochMsKey: .trialExpiresAtMsCamel
        )
        let trialDaysRemaining = Self.firstInt(
            in: container,
            keys: [.trialDaysRemainingSnake, .trialDaysRemainingCamel]
        ) ?? 0
        let allowStandardTTS = Self.firstBool(
            in: container,
            keys: [.allowStandardTTSSnake, .allowStandardTTSCamel, .standardTTSAllowedSnake, .standardTTSAllowedCamel]
        ) ?? parsedTier.allowsStandardTTS
        let frontierTTSAllowed = Self.firstBool(
            in: container,
            keys: [.frontierTTSAllowedSnake, .frontierTTSAllowedCamel, .allowFrontierTTSSnake, .allowFrontierTTSCamel]
        ) ?? parsedTier.allowsFrontierTTS

        let dailyUsed = Self.firstInt(
            in: container,
            keys: [.dailyMicroUsdUsed, .dailyUsedMicroUsdSnake, .dailyUsedMicroUsdCamel]
        )
        let dailyLimit = Self.firstInt(
            in: container,
            keys: [.dailyMicroUsdLimit, .dailyCapMicroUsdSnake, .dailyCapMicroUsdCamel]
        )
        let monthlyUsed = Self.firstInt(
            in: container,
            keys: [.monthlyMicroUsdUsed, .monthlyUsedMicroUsdSnake, .monthlyUsedMicroUsdCamel]
        )
        let monthlyLimit = Self.firstInt(
            in: container,
            keys: [.monthlyMicroUsdLimit, .monthlyCapMicroUsdSnake, .monthlyCapMicroUsdCamel]
        )

        let translationUsedMonth = Self.firstInt(
            in: container,
            keys: [.translationUsedMonthSnake, .translationUsedMonthCamel]
        )
        let translationLimitMonth = Self.firstInt(
            in: container,
            keys: [.translationLimitMonthSnake, .translationLimitMonthCamel]
        )
        let folioUsedMonth = Self.firstInt(
            in: container,
            keys: [.folioUsedMonthSnake, .folioUsedMonthCamel]
        )
        let folioLimitMonth = Self.firstInt(
            in: container,
            keys: [.folioLimitMonthSnake, .folioLimitMonthCamel]
        )
        let mcpUsedDay = Self.firstInt(
            in: container,
            keys: [.mcpUsedDaySnake, .mcpUsedDayCamel]
        )
        let mcpLimitDay = Self.firstInt(
            in: container,
            keys: [.mcpLimitDaySnake, .mcpLimitDayCamel]
        )
        let frontierTTSSecondsUsedMonth = Self.firstInt(
            in: container,
            keys: [.frontierTTSSecondsUsedMonthSnake, .frontierTTSSecondsUsedMonthCamel]
        )
        let frontierTTSSecondsLimitMonth = Self.firstInt(
            in: container,
            keys: [.frontierTTSSecondsLimitMonthSnake, .frontierTTSSecondsLimitMonthCamel]
        )

        let dailyRatio = Self.firstDouble(
            in: container,
            keys: [.dailyRemainingRatioSnake, .dailyRemainingRatioCamel]
        )
        let monthlyRatio = Self.firstDouble(
            in: container,
            keys: [.monthlyRemainingRatioSnake, .monthlyRemainingRatioCamel]
        )
        let period = try? container.decodeIfPresent(String.self, forKey: .period)
        let resetAtRaw = Self.firstString(in: container, keys: [.resetAtSnake, .resetAtIsoCamel, .resetAtCamel])

        self.init(
            tier: parsedTier,
            paidTier: parsedPaidTier,
            trialActive: trialActive,
            trialStartedAt: trialStartedAt,
            trialExpiresAt: trialExpiresAt,
            trialDaysRemaining: trialDaysRemaining,
            allowStandardTTS: allowStandardTTS,
            frontierTTSAllowed: frontierTTSAllowed,
            dailyMicroUsdUsed: dailyUsed,
            dailyMicroUsdLimit: dailyLimit,
            monthlyMicroUsdUsed: monthlyUsed,
            monthlyMicroUsdLimit: monthlyLimit,
            translationUsedMonth: translationUsedMonth,
            translationLimitMonth: translationLimitMonth,
            folioUsedMonth: folioUsedMonth,
            folioLimitMonth: folioLimitMonth,
            mcpUsedDay: mcpUsedDay,
            mcpLimitDay: mcpLimitDay,
            frontierTTSSecondsUsedMonth: frontierTTSSecondsUsedMonth,
            frontierTTSSecondsLimitMonth: frontierTTSSecondsLimitMonth,
            dailyRemainingRatio: dailyRatio,
            monthlyRemainingRatio: monthlyRatio,
            period: period,
            resetAtRaw: resetAtRaw
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(tier.rawValue, forKey: .tier)
        try container.encode(tier.rawValue, forKey: .effectiveTierSnake)
        try container.encode(paidTier.rawValue, forKey: .paidTierSnake)
        try container.encode(trialActive, forKey: .trialActiveSnake)
        try container.encodeIfPresent(trialStartedAt?.formatted(.iso8601), forKey: .trialStartedAtSnake)
        try container.encodeIfPresent(trialExpiresAt?.formatted(.iso8601), forKey: .trialExpiresAtSnake)
        try container.encode(trialDaysRemaining, forKey: .trialDaysRemainingSnake)
        try container.encode(allowStandardTTS, forKey: .allowStandardTTSSnake)
        try container.encode(frontierTTSAllowed, forKey: .frontierTTSAllowedSnake)
        try container.encodeIfPresent(dailyMicroUsdUsed, forKey: .dailyMicroUsdUsed)
        try container.encodeIfPresent(dailyMicroUsdLimit, forKey: .dailyMicroUsdLimit)
        try container.encodeIfPresent(monthlyMicroUsdUsed, forKey: .monthlyMicroUsdUsed)
        try container.encodeIfPresent(monthlyMicroUsdLimit, forKey: .monthlyMicroUsdLimit)
        try container.encodeIfPresent(translationUsedMonth, forKey: .translationUsedMonthSnake)
        try container.encodeIfPresent(translationLimitMonth, forKey: .translationLimitMonthSnake)
        try container.encodeIfPresent(folioUsedMonth, forKey: .folioUsedMonthSnake)
        try container.encodeIfPresent(folioLimitMonth, forKey: .folioLimitMonthSnake)
        try container.encodeIfPresent(mcpUsedDay, forKey: .mcpUsedDaySnake)
        try container.encodeIfPresent(mcpLimitDay, forKey: .mcpLimitDaySnake)
        try container.encodeIfPresent(frontierTTSSecondsUsedMonth, forKey: .frontierTTSSecondsUsedMonthSnake)
        try container.encodeIfPresent(frontierTTSSecondsLimitMonth, forKey: .frontierTTSSecondsLimitMonthSnake)
        try container.encodeIfPresent(dailyRemainingRatio, forKey: .dailyRemainingRatioSnake)
        try container.encodeIfPresent(monthlyRemainingRatio, forKey: .monthlyRemainingRatioSnake)
        try container.encodeIfPresent(period, forKey: .period)
        try container.encodeIfPresent(resetAtRaw, forKey: .resetAtSnake)
    }

    private static func clampRatio(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return min(max(value, 0.0), 1.0)
    }

    private static func computeRemainingRatio(used: Int?, limit: Int?) -> Double? {
        guard let used, let limit, limit > 0 else { return nil }
        let remaining = Double(max(0, limit - used))
        return min(max(remaining / Double(limit), 0.0), 1.0)
    }

    private static func firstString(
        in container: KeyedDecodingContainer<CodingKeys>,
        keys: [CodingKeys]
    ) -> String? {
        for key in keys {
            if let value = try? container.decodeIfPresent(String.self, forKey: key),
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value
            }
        }
        return nil
    }

    private static func firstBool(
        in container: KeyedDecodingContainer<CodingKeys>,
        keys: [CodingKeys]
    ) -> Bool? {
        for key in keys {
            if let value = try? container.decodeIfPresent(Bool.self, forKey: key) {
                return value
            }
        }
        return nil
    }

    private static func firstInt(
        in container: KeyedDecodingContainer<CodingKeys>,
        keys: [CodingKeys]
    ) -> Int? {
        for key in keys {
            if let value = try? container.decodeIfPresent(Int.self, forKey: key) {
                return value
            }
            if let doubleValue = try? container.decodeIfPresent(Double.self, forKey: key),
               doubleValue.isFinite {
                return Int(doubleValue.rounded())
            }
        }
        return nil
    }

    private static func firstDouble(
        in container: KeyedDecodingContainer<CodingKeys>,
        keys: [CodingKeys]
    ) -> Double? {
        for key in keys {
            if let value = try? container.decodeIfPresent(Double.self, forKey: key),
               value.isFinite {
                return value
            }
        }
        return nil
    }

    private static func decodeTimestamp(
        in container: KeyedDecodingContainer<CodingKeys>,
        isoKey: CodingKeys,
        epochMsKey: CodingKeys
    ) -> Date? {
        if let rawISO = try? container.decodeIfPresent(String.self, forKey: isoKey),
           let parsed = QuotaISO8601Parser.parse(rawISO) {
            return parsed
        }
        if let epochMs = try? container.decodeIfPresent(Double.self, forKey: epochMsKey),
           epochMs.isFinite, epochMs > 0 {
            return Date(timeIntervalSince1970: epochMs / 1_000.0)
        }
        return nil
    }
}

/// Calm, user-safe domain error mapping for Cloudflare Edge HTTP `402`, `429`,
/// and `503 MEMBERSHIP_UNAVAILABLE` responses.
/// Guarantees that raw error JSON, HTML, or internal diagnostics are never surfaced in UI copy.
public enum EdgeQuotaError: Error, Equatable, Sendable, LocalizedError {
    /// HTTP 402 indicating the requested capability requires ReaderPod Plus or Pro.
    case tierRequired(
        requiredTier: SubscriptionTier,
        currentTier: QuotaEffectiveTier?,
        code: String,
        serverMessage: String?
    )

    /// HTTP 402 or 429 indicating the account reached its daily or monthly AI/audio allowance.
    case quotaExceeded(
        currentTier: QuotaEffectiveTier?,
        recommendedUpgradeTier: SubscriptionTier?,
        resetAt: Date?,
        retryAfterSeconds: Int?,
        code: String,
        serverMessage: String?
    )

    /// HTTP 429 indicating transient request-rate throttling with optional retry cooldown.
    case rateLimited(
        retryAfterSeconds: Int?,
        code: String,
        serverMessage: String?
    )

    /// HTTP 503 with `code == "MEMBERSHIP_UNAVAILABLE"` indicating the backend membership
    /// verification service could not confirm entitlement status right now.
    case membershipUnavailable(serverMessage: String?)

    public var errorCode: String {
        switch self {
        case .tierRequired(_, _, let code, _),
             .quotaExceeded(_, _, _, _, let code, _),
             .rateLimited(_, let code, _):
            return code
        case .membershipUnavailable:
            return "MEMBERSHIP_UNAVAILABLE"
        }
    }

    public var upgradeTier: SubscriptionTier? {
        switch self {
        case .tierRequired(let requiredTier, _, _, _):
            return requiredTier == .free ? .plus : requiredTier
        case .quotaExceeded(_, let recommended, _, _, _, _):
            return recommended
        case .rateLimited, .membershipUnavailable:
            return nil
        }
    }

    public var retryAfterSeconds: Int? {
        switch self {
        case .tierRequired, .membershipUnavailable:
            return nil
        case .quotaExceeded(_, _, _, let seconds, _, _):
            return seconds
        case .rateLimited(let seconds, _, _):
            return seconds
        }
    }

    public var resetAt: Date? {
        switch self {
        case .quotaExceeded(_, _, let resetAt, _, _, _):
            return resetAt
        case .tierRequired, .rateLimited, .membershipUnavailable:
            return nil
        }
    }

    public var userTitle: String {
        switch self {
        case .tierRequired(let requiredTier, _, _, _):
            switch requiredTier {
            case .pro:
                return String(localized: "ReaderPod Pro Required", bundle: .module, comment: "Alert title when a feature requires ReaderPod Pro")
            case .plus:
                return String(localized: "ReaderPod Plus Required", bundle: .module, comment: "Alert title when a feature requires ReaderPod Plus")
            case .free:
                return String(localized: "Upgrade Required", bundle: .module, comment: "Generic alert title when an upgrade is required")
            }
        case .quotaExceeded:
            return String(localized: "Usage Limit Reached", bundle: .module, comment: "Alert title when quota allowance is reached")
        case .rateLimited:
            return String(localized: "Too Many Requests", bundle: .module, comment: "Alert title when requests are temporarily rate limited")
        case .membershipUnavailable:
            return String(localized: "Membership Verification Unavailable", bundle: .module, comment: "Alert title when membership verification service is temporarily unavailable")
        }
    }

    public var primaryActionTitle: String? {
        guard let tier = upgradeTier, tier.isPaid else { return nil }
        return String(localized: "Upgrade to \(tier.displayName)", bundle: .module, comment: "Primary button title prompting upgrade to a paid tier")
    }

    /// Formats a calm, human-friendly message suitable for native iOS alerts/banners.
    /// Never exposes raw JSON payloads, HTML error pages, or stack traces.
    public func formattedUserMessage(
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        // Align CLDR plural evaluation with the .lproj chosen by Bundle.module so bilingual
        // environments (e.g. English app bundle on a zh-Hans/ja/ko region locale) never fall back
        // to the `other` plural branch for `1` ("1 seconds").
        let bundleLocale = Locale(identifier: Bundle.module.preferredLocalizations.first ?? "en")
        switch self {
        case .tierRequired(let requiredTier, let currentTier, let code, _):
            if code == "STANDARD_TTS_REQUIRES_PLUS"
                || code == "TTS_REQUIRES_PLUS"
                || code == "AUDIO_REQUIRES_PLUS" {
                return String(
                    localized: "AI voices require ReaderPod Plus or Pro. Upgrade to Plus for unlimited Standard AI voices, or Pro for Frontier AI voices.",
                    bundle: .module,
                    locale: bundleLocale,
                    comment: "Error message when a Free account taps AI voice narration"
                )
            }
            if code == "FRONTIER_TTS_REQUIRES_PRO" {
                if currentTier == .free {
                    return String(
                        localized: "Frontier AI voices require ReaderPod Pro. Upgrade to Plus for unlimited Standard AI voices, or Pro for Frontier AI voices.",
                        bundle: .module,
                        locale: bundleLocale,
                        comment: "Error message when a Free account requests a Frontier AI voice"
                    )
                }
                return String(
                    localized: "Frontier AI voices require ReaderPod Pro. Upgrade to Pro to use this voice, or listen with a Standard AI voice on Plus.",
                    bundle: .module,
                    locale: bundleLocale,
                    comment: "Error message when a Plus account requests a Frontier AI voice"
                )
            }
            switch requiredTier {
            case .pro:
                return String(
                    localized: "This feature requires ReaderPod Pro. Upgrade to Pro to continue.",
                    bundle: .module,
                    locale: bundleLocale,
                    comment: "Error message when a feature requires ReaderPod Pro"
                )
            case .plus, .free:
                return String(
                    localized: "This feature requires ReaderPod Plus or Pro. Upgrade to continue.",
                    bundle: .module,
                    locale: bundleLocale,
                    comment: "Error message when a feature requires ReaderPod Plus or Pro"
                )
            }

        case .quotaExceeded(let currentTier, _, let resetAt, let retryAfterSeconds, let code, _):
            let isDailyQuota = code == "DAILY_QUOTA_EXCEEDED"
                || code == "MCP_DAILY_QUOTA_EXCEEDED"
                || code == "MCP_DAILY_LIMIT_EXCEEDED"
            let isFrontierTTSQuota = code.contains("FRONTIER_TTS") && currentTier != .free
            if let resetAt {
                let style = Date.FormatStyle(
                    date: .abbreviated,
                    time: .shortened,
                    locale: locale,
                    timeZone: timeZone
                )
                let formattedReset = resetAt.formatted(style)
                if isFrontierTTSQuota {
                    return String(
                        localized: "You've used your monthly Frontier AI voice allowance. It resets \(formattedReset). Playback continues with Standard AI voices.",
                        bundle: .module,
                        locale: bundleLocale,
                        comment: "Error message when monthly Frontier AI voice quota is reached with an exact reset time"
                    )
                }
                if isDailyQuota {
                    return String(
                        localized: "You've reached your daily allowance. Your allowance resets \(formattedReset).",
                        bundle: .module,
                        locale: bundleLocale,
                        comment: "Error message when daily allowance is reached with an exact reset time"
                    )
                }
                return String(
                    localized: "You've reached your current usage limit. Your allowance resets \(formattedReset).",
                    bundle: .module,
                    locale: bundleLocale,
                    comment: "Error message when usage limit is reached with an exact reset time"
                )
            }
            if let seconds = retryAfterSeconds, seconds > 0 {
                let window = Self.formatCalmDuration(seconds: seconds, locale: bundleLocale)
                if isFrontierTTSQuota {
                    return String(
                        localized: "You've used your monthly Frontier AI voice allowance. It resets in \(window). Playback continues with Standard AI voices.",
                        bundle: .module,
                        locale: bundleLocale,
                        comment: "Error message when monthly Frontier AI voice quota is reached with a relative reset duration"
                    )
                }
                if isDailyQuota {
                    return String(
                        localized: "You've reached your daily allowance. Your allowance resets in \(window).",
                        bundle: .module,
                        locale: bundleLocale,
                        comment: "Error message when daily allowance is reached with a relative reset duration"
                    )
                }
                return String(
                    localized: "You've reached your current usage limit. Your allowance resets in \(window).",
                    bundle: .module,
                    locale: bundleLocale,
                    comment: "Error message when usage limit is reached with a relative reset duration"
                )
            }
            if isFrontierTTSQuota {
                return String(
                    localized: "You've used your monthly Frontier AI voice allowance. Playback continues with Standard AI voices until it resets.",
                    bundle: .module,
                    locale: bundleLocale,
                    comment: "Error message when monthly Frontier AI voice quota is reached without a known reset time"
                )
            }
            if isDailyQuota {
                return String(
                    localized: "You've reached your daily allowance. Please check back once your allowance resets.",
                    bundle: .module,
                    locale: bundleLocale,
                    comment: "Error message when daily allowance is reached without a known reset time"
                )
            }
            return String(
                localized: "You've reached your current usage limit. Please check back once your allowance resets.",
                bundle: .module,
                locale: bundleLocale,
                comment: "Error message when usage limit is reached without a known reset time"
            )

        case .rateLimited(let retryAfterSeconds, _, _):
            if let seconds = retryAfterSeconds, seconds > 0 {
                if seconds <= 120 {
                    return String(
                        localized: "You're making requests a little too quickly. Please try again in \(seconds) seconds.",
                        bundle: .module,
                        locale: bundleLocale,
                        comment: "Rate limit message with exact retry delay in seconds"
                    )
                }
                let window = Self.formatCalmDuration(seconds: seconds, locale: bundleLocale)
                return String(
                    localized: "You're making requests a little too quickly. Please try again in \(window).",
                    bundle: .module,
                    locale: bundleLocale,
                    comment: "Rate limit message with human-readable retry duration"
                )
            }
            return String(
                localized: "You're making requests a little too quickly. Please wait a moment and try again.",
                bundle: .module,
                locale: bundleLocale,
                comment: "Rate limit message without an explicit retry delay"
            )

        case .membershipUnavailable:
            return String(
                localized: "We couldn't verify your membership status right now. Please try again in a moment.",
                bundle: .module,
                locale: bundleLocale,
                comment: "Error message when membership verification service is temporarily unavailable"
            )
        }
    }

    public var userMessage: String {
        formattedUserMessage()
    }

    public var errorDescription: String? {
        userMessage
    }

    public var failureReason: String? {
        userTitle
    }

    // MARK: - Parsers

    /// Maps HTTP `402`, `429`, and `503 MEMBERSHIP_UNAVAILABLE` Edge responses to a calm `EdgeQuotaError`.
    /// Returns `nil` for all other HTTP status codes (including ordinary non-membership 503s).
    /// Never throws or crashes on malformed input.
    public static func parse(
        statusCode: Int,
        data: Data?,
        retryAfterHeader: String? = nil
    ) -> EdgeQuotaError? {
        parse(statusCode: statusCode, data: data, retryAfterHeader: retryAfterHeader, isTranslation: false)
    }

    /// Translation reports its two distinct monthly limits and does not infer a plan from an opaque 402.
    public static func parseTranslationResponse(response: HTTPURLResponse, data: Data?) -> EdgeQuotaError? {
        parse(
            statusCode: response.statusCode, data: data,
            retryAfterHeader: response.value(forHTTPHeaderField: "Retry-After"), isTranslation: true
        )
    }

    /// Opt-in for Folio/HN. The same decoder preserves the actual quota reason and
    /// never infers a paid tier from an opaque response.
    public static func parseReaderAIAdmission(response: HTTPURLResponse, data: Data?) -> EdgeQuotaError? {
        if response.statusCode == 503, hasMembershipUnavailableHeader(response) {
            return .membershipUnavailable(serverMessage: nil)
        }
        return parseReaderAIAdmission(
            statusCode: response.statusCode, data: data, retryAfterHeader: response.value(forHTTPHeaderField: "Retry-After")
        )
    }

    public static func parseReaderAIAdmission(
        statusCode: Int, data: Data?, retryAfterHeader: String? = nil
    ) -> EdgeQuotaError? {
        parse(statusCode: statusCode, data: data, retryAfterHeader: retryAfterHeader, isTranslation: false, isReaderAI: true)
    }

    /// Audio uses the same wire decoder, but never guesses paid access from
    /// opaque or contradictory 402s. Preserve the exact Frontier exhaustion reason.
    public static func parseAudioAdmission(response: HTTPURLResponse, data: Data?) -> EdgeQuotaError? {
        if response.statusCode == 503, hasMembershipUnavailableHeader(response) {
            return .membershipUnavailable(serverMessage: nil)
        }
        return parseAudioAdmission(statusCode: response.statusCode, data: data,
                                   retryAfterHeader: response.value(forHTTPHeaderField: "Retry-After"))
    }

    public static func parseAudioAdmission(
        statusCode: Int, data: Data?, retryAfterHeader: String? = nil
    ) -> EdgeQuotaError? {
        parse(statusCode: statusCode, data: data, retryAfterHeader: retryAfterHeader,
              isTranslation: false, isAudio: true)
    }

    /// Read a structured Edge error code without using its diagnostic message as UI copy.
    public static func responseCode(from data: Data?) -> String? {
        decodePayloadSafely(from: data)?.normalizedCode
    }

    public static func hasMembershipUnavailableHeader(_ response: HTTPURLResponse) -> Bool {
        response.value(forHTTPHeaderField: "X-ReaderPod-Error-Code")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased() == "MEMBERSHIP_UNAVAILABLE"
    }

    private static func parse(
        statusCode: Int, data: Data?, retryAfterHeader: String?, isTranslation: Bool, isReaderAI: Bool = false, isAudio: Bool = false
    ) -> EdgeQuotaError? {
        if statusCode == 503 {
            guard let payload = decodePayloadSafely(from: data) else {
                return nil
            }
            let normalizedCode = payload.normalizedCode
            let normalizedReason = payload.reasonRaw?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
            guard normalizedCode == "MEMBERSHIP_UNAVAILABLE" || normalizedReason == "MEMBERSHIP_UNAVAILABLE" else {
                return nil
            }
            return .membershipUnavailable(serverMessage: sanitizeServerMessage(payload.messageRaw))
        }

        guard statusCode == 402 || statusCode == 429 else {
            return nil
        }

        let payload = decodePayloadSafely(from: data)
        let normalizedCode = payload?.normalizedCode ?? ""
        let normalizedReason = payload?.reasonRaw?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        let currentTier = QuotaEffectiveTier.parse(payload?.currentTierRaw)
        let explicitRequiredTier = parsePaidTier(payload?.requiredTierRaw)
        let resetAt = QuotaISO8601Parser.parse(payload?.resetAtRaw)
        let retryAfter = payload?.retryAfterSeconds ?? parseRetryAfterHeader(retryAfterHeader)
        let safeServerMessage = sanitizeServerMessage(payload?.messageRaw)

        // The Worker sends HTTP 429 for both burst pacing and exhaustion of daily/MCP allowances,
        // and HTTP 402 with structured `reason` (e.g. `FRONTIER_TTS_DURATION_EXCEEDED`,
        // `STANDARD_TTS_REQUIRES_PLUS`) while preserving generic `TIER_REQUIRED`/`QUOTA_EXCEEDED`
        // codes for legacy reasons (`FRONTIER_TTS_REQUIRES_PRO`, `MONTHLY_QUOTA_EXCEEDED`).
        // checkEdgeRateLimit uses RATE_LIMIT_EXCEEDED for brief bursts. The shared
        // quota matcher also accepts *_LIMIT_EXCEEDED, so exclude this route code.
        let translationBurst = (isTranslation || isReaderAI || isAudio) && statusCode == 429 && normalizedCode == "RATE_LIMIT_EXCEEDED"
        let quotaCode: String = {
            if statusCode == 429 && (normalizedCode == "RATE_LIMITED" || translationBurst)
                && (normalizedReason == "DAILY_QUOTA_EXCEEDED" || normalizedReason == "MCP_DAILY_LIMIT_EXCEEDED") {
                return normalizedReason
            }
            if isQuotaExceededCode(normalizedCode),
               normalizedReason == "FRONTIER_TTS_DURATION_EXCEEDED"
                || ((isTranslation || isReaderAI) && ["TRANSLATION_LIMIT_EXCEEDED", "MONTHLY_QUOTA_EXCEEDED"].contains(normalizedReason))
                || (isAudio && normalizedReason == "MONTHLY_QUOTA_EXCEEDED")
                || (isReaderAI && normalizedReason == "FOLIO_LIMIT_EXCEEDED") {
                return normalizedReason
            }
            return normalizedCode
        }()
        let knownAIQuota = ["FOLIO_LIMIT_EXCEEDED", "TRANSLATION_LIMIT_EXCEEDED", "MONTHLY_QUOTA_EXCEEDED", "DAILY_QUOTA_EXCEEDED", "QUOTA_EXCEEDED"].contains(quotaCode)
        let knownAudioQuota: Bool = {
            if statusCode == 402 {
                let exactReasons = ["MONTHLY_QUOTA_EXCEEDED", "FRONTIER_TTS_DURATION_EXCEEDED"]
                if normalizedCode == "QUOTA_EXCEEDED" {
                    return normalizedReason.isEmpty || exactReasons.contains(normalizedReason)
                }
                return exactReasons.contains(normalizedCode)
                    && (normalizedReason.isEmpty || normalizedReason == normalizedCode)
            }
            if quotaCode == "DAILY_QUOTA_EXCEEDED" {
                return (normalizedCode == quotaCode && (normalizedReason.isEmpty || normalizedReason == quotaCode))
                    || (["RATE_LIMITED", "RATE_LIMIT_EXCEEDED"].contains(normalizedCode) && normalizedReason == quotaCode)
            }
            return false
        }()
        if isQuotaExceededCode(quotaCode), !translationBurst || quotaCode != normalizedCode,
           !isReaderAI || knownAIQuota, !isAudio || knownAudioQuota {
            // Audio only offers the upgrade recommendation actually supplied on
            // the wire. The presentation owner additionally checks it is higher.
            let recommended = isAudio ? explicitRequiredTier.flatMap { $0.isPaid ? $0 : nil }
                : resolveUpgradeTierForQuotaExceeded(
                    explicitRequired: explicitRequiredTier, currentTier: currentTier
                )
            return .quotaExceeded(
                currentTier: currentTier,
                recommendedUpgradeTier: recommended,
                resetAt: resetAt,
                retryAfterSeconds: retryAfter,
                code: quotaCode,
                serverMessage: safeServerMessage
            )
        }

        if statusCode == 402 {
            if isAudio {
                guard normalizedCode == "TIER_REQUIRED", let required = explicitRequiredTier,
                      required.isPaid, let currentTier, let paid = currentTier.paidTierEquivalent,
                      paid < required else { return nil }
                // The deployed TTS contract includes these reasons. A missing
                // reason can still identify a plan when both tiers are explicit.
                if !normalizedReason.isEmpty {
                    guard (normalizedReason == "STANDARD_TTS_REQUIRES_PLUS" && required == .plus)
                        || (normalizedReason == "FRONTIER_TTS_REQUIRES_PRO" && required == .pro) else { return nil }
                }
            }
            if isTranslation || isReaderAI {
                guard normalizedCode == "TIER_REQUIRED", let required = explicitRequiredTier, required.isPaid else { return nil }
                if isReaderAI, let currentTier {
                    guard let paid = currentTier.paidTierEquivalent, paid < required else { return nil }
                }
                if isReaderAI, payload?.currentTierRaw != nil, currentTier == nil { return nil }
            }
            let tierCode: String = {
                if normalizedReason == "STANDARD_TTS_REQUIRES_PLUS"
                    && (normalizedCode.isEmpty || normalizedCode == "TIER_REQUIRED") {
                    return normalizedReason
                }
                return normalizedCode.isEmpty ? "TIER_REQUIRED" : normalizedCode
            }()
            let requiredTier = resolveRequiredTierFor402(
                explicitRequired: explicitRequiredTier,
                currentTier: currentTier,
                normalizedCode: tierCode
            )
            return .tierRequired(
                requiredTier: requiredTier,
                currentTier: currentTier,
                code: tierCode,
                serverMessage: safeServerMessage
            )
        }

        return .rateLimited(
            retryAfterSeconds: retryAfter,
            code: normalizedCode.isEmpty ? "RATE_LIMITED" : normalizedCode,
            serverMessage: safeServerMessage
        )
    }

    public static func parse(response: HTTPURLResponse, data: Data?) -> EdgeQuotaError? {
        parse(
            statusCode: response.statusCode,
            data: data,
            retryAfterHeader: response.value(forHTTPHeaderField: "Retry-After")
        )
    }

    public static func parse(resilientError: ResilientHTTPClientError) -> EdgeQuotaError? {
        guard case .httpStatus(let statusCode, let body) = resilientError else {
            return nil
        }
        return parse(statusCode: statusCode, data: Data(body.utf8))
    }

    public static func parse(apiError: ReaderPodAPIError) -> EdgeQuotaError? {
        switch apiError {
        case .unexpectedStatusCode(let statusCode, let body):
            return parse(statusCode: statusCode, data: Data(body.utf8))
        case .serverError(let statusCode, let envelope):
            let payload: [String: String] = [
                "code": envelope.code,
                "message": envelope.message
            ]
            let encoded = try? JSONEncoder().encode(payload)
            return parse(statusCode: statusCode, data: encoded)
        default:
            return nil
        }
    }

    public static func parse(error: any Error) -> EdgeQuotaError? {
        if let quotaError = error as? EdgeQuotaError {
            return quotaError
        }
        if let fetchError = error as? QuotaStatusFetchError,
           case .quota(let quotaError) = fetchError {
            return quotaError
        }
        if let resilientError = error as? ResilientHTTPClientError {
            return parse(resilientError: resilientError)
        }
        if let apiError = error as? ReaderPodAPIError {
            return parse(apiError: apiError)
        }
        return nil
    }

    // MARK: - Private Parsing Helpers

    private static let maxErrorPayloadBytes = 64_000
    private static let maxRetryAfterSeconds = 31_622_400 // 366 days

    private struct RawErrorPayload: Decodable {
        let codeRaw: String?
        let reasonRaw: String?
        let messageRaw: String?
        let requiredTierRaw: String?
        let currentTierRaw: String?
        let resetAtRaw: String?
        let retryAfterSeconds: Int?

        var normalizedCode: String {
            codeRaw?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        }

        private enum CodingKeys: String, CodingKey {
            case code
            case reason
            case errorCode = "error_code"
            case error
            case message
            case detail
            case requiredTierSnake = "required_tier"
            case requiredTierCamel = "requiredTier"
            case currentTierSnake = "current_tier"
            case currentTierCamel = "currentTier"
            case tier
            case effectiveTierSnake = "effective_tier"
            case effectiveTierCamel = "effectiveTier"
            case resetAtSnake = "reset_at"
            case resetAtCamel = "resetAt"
            case resetAtIsoSnake = "reset_at_iso"
            case resetAtIsoCamel = "resetAtIso"
            case retryAfterSecondsSnake = "retry_after_seconds"
            case retryAfterSecondsCamel = "retryAfterSeconds"
            case retryAfterSnake = "retry_after"
            case retryAfterCamel = "retryAfter"
        }

        private struct NestedError: Decodable {
            let code: String?
            let message: String?
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)

            let nested = try? container.decodeIfPresent(NestedError.self, forKey: .error)
            let flatErrorString = try? container.decodeIfPresent(String.self, forKey: .error)

            self.codeRaw = Self.firstNonEmpty(in: container, keys: [.code, .errorCode])
                ?? nested?.code?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? flatErrorString?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

            self.reasonRaw = Self.firstNonEmpty(in: container, keys: [.reason])
            self.messageRaw = Self.firstNonEmpty(in: container, keys: [.message, .detail])
                ?? nested?.message?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

            self.requiredTierRaw = Self.firstNonEmpty(in: container, keys: [.requiredTierSnake, .requiredTierCamel])
            self.currentTierRaw = Self.firstNonEmpty(
                in: container,
                keys: [.currentTierSnake, .currentTierCamel, .tier, .effectiveTierSnake, .effectiveTierCamel]
            )
            self.resetAtRaw = Self.firstNonEmpty(
                in: container,
                keys: [.resetAtSnake, .resetAtCamel, .resetAtIsoSnake, .resetAtIsoCamel]
            )
            self.retryAfterSeconds = Self.firstPositiveSeconds(
                in: container,
                keys: [.retryAfterSecondsSnake, .retryAfterSecondsCamel, .retryAfterSnake, .retryAfterCamel]
            )
        }

        private static func firstNonEmpty(
            in container: KeyedDecodingContainer<CodingKeys>,
            keys: [CodingKeys]
        ) -> String? {
            for key in keys {
                if let value = try? container.decodeIfPresent(String.self, forKey: key),
                   let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                    return trimmed
                }
            }
            return nil
        }

        private static func firstPositiveSeconds(
            in container: KeyedDecodingContainer<CodingKeys>,
            keys: [CodingKeys]
        ) -> Int? {
            for key in keys {
                if let intValue = try? container.decodeIfPresent(Int.self, forKey: key), intValue > 0 {
                    return min(intValue, EdgeQuotaError.maxRetryAfterSeconds)
                }
                if let doubleValue = try? container.decodeIfPresent(Double.self, forKey: key),
                   let parsed = EdgeQuotaError.boundedRetryAfterSeconds(doubleValue) {
                    return parsed
                }
                if let stringValue = try? container.decodeIfPresent(String.self, forKey: key),
                   let parsed = EdgeQuotaError.parseRetryAfterHeader(stringValue) {
                    return parsed
                }
            }
            return nil
        }
    }

    private static func decodePayloadSafely(from data: Data?) -> RawErrorPayload? {
        guard let data, !data.isEmpty, data.count <= maxErrorPayloadBytes else {
            return nil
        }
        return try? JSONDecoder().decode(RawErrorPayload.self, from: data)
    }

    private static func isQuotaExceededCode(_ normalizedCode: String) -> Bool {
        normalizedCode == "QUOTA_EXCEEDED"
            || normalizedCode.contains("QUOTA_EXCEEDED")
            || normalizedCode.contains("LIMIT_EXCEEDED")
            || normalizedCode.contains("DURATION_EXCEEDED")
            || normalizedCode == "ALLOWANCE_EXCEEDED"
            || normalizedCode == "BUDGET_EXCEEDED"
    }

    private static func parsePaidTier(_ raw: String?) -> SubscriptionTier? {
        guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else {
            return nil
        }
        return SubscriptionTier(rawValue: normalized)
    }

    private static func resolveRequiredTierFor402(
        explicitRequired: SubscriptionTier?,
        currentTier: QuotaEffectiveTier?,
        normalizedCode: String
    ) -> SubscriptionTier {
        if let explicitRequired, explicitRequired.isPaid {
            return explicitRequired
        }
        if normalizedCode.contains("PRO") {
            return .pro
        }
        if normalizedCode.contains("PLUS") {
            return .plus
        }
        if currentTier == .plus {
            return .pro
        }
        return .plus
    }

    private static func resolveUpgradeTierForQuotaExceeded(
        explicitRequired: SubscriptionTier?,
        currentTier: QuotaEffectiveTier?
    ) -> SubscriptionTier? {
        if let explicitRequired, explicitRequired.isPaid {
            return explicitRequired
        }
        switch currentTier {
        case .free, .trial:
            return .plus
        case .plus:
            return .pro
        case .pro, .none:
            return nil
        }
    }

    private static func parseRetryAfterHeader(_ rawHeader: String?) -> Int? {
        ResilientHTTPClient.parseRetryAfter(rawHeader).flatMap(boundedRetryAfterSeconds)
    }

    private static func boundedRetryAfterSeconds(_ seconds: Double) -> Int? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        return Int(min(ceil(seconds), Double(maxRetryAfterSeconds)))
    }

    private static func sanitizeServerMessage(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        let lower = trimmed.lowercased()
        if trimmed.hasPrefix("{")
            || trimmed.hasPrefix("[")
            || lower.contains("<html")
            || lower.contains("<!doctype")
            || lower.contains("traceback")
            || lower.contains("stack trace") {
            return nil
        }
        if trimmed.count > 240 {
            return String(trimmed.prefix(240)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    private static func formatCalmDuration(seconds: Int, locale: Locale = .current) -> String {
        if seconds < 60 {
            return String(localized: "\(seconds) seconds", bundle: .module, locale: locale, comment: "Duration in seconds")
        }
        if seconds < 3_600 {
            let minutes = max(1, Int(ceil(Double(seconds) / 60.0)))
            return String(localized: "\(minutes) minutes", bundle: .module, locale: locale, comment: "Duration in minutes")
        }
        if seconds < 86_400 {
            let hours = max(1, Int(ceil(Double(seconds) / 3_600.0)))
            return String(localized: "about \(hours) hours", bundle: .module, locale: locale, comment: "Approximate duration in hours")
        }
        let days = max(1, Int(ceil(Double(seconds) / 86_400.0)))
        return String(localized: "about \(days) days", bundle: .module, locale: locale, comment: "Approximate duration in days")
    }
}

/// Typed failure states returned by `QuotaResponseParser` and `ReaderPodQuotaClient`.
public enum QuotaStatusFetchError: Error, Equatable, Sendable, LocalizedError {
    case unauthenticated
    case invalidEndpoint
    case invalidHTTPResponse
    case endpointUnavailable
    case unauthorized
    case quota(EdgeQuotaError)
    case serviceUnavailable(statusCode: Int)
    case decodingFailed

    public var errorDescription: String? {
        switch self {
        case .unauthenticated:
            return String(localized: "Sign in to view your account usage status.", bundle: .module, comment: "Quota status error when signed out")
        case .invalidEndpoint:
            return String(localized: "Usage status service is not configured.", bundle: .module, comment: "Quota status error when endpoint is missing")
        case .invalidHTTPResponse:
            return String(localized: "Unable to check your usage status right now.", bundle: .module, comment: "Quota status error on invalid HTTP response")
        case .endpointUnavailable:
            return String(localized: "Usage status is temporarily unavailable.", bundle: .module, comment: "Quota status error when endpoint is unavailable")
        case .unauthorized:
            return String(localized: "Please sign in again to view your usage status.", bundle: .module, comment: "Quota status error when authentication expired")
        case .quota(let quotaError):
            return quotaError.userMessage
        case .serviceUnavailable:
            return String(localized: "Usage status is temporarily unavailable. Please try again later.", bundle: .module, comment: "Quota status error when server is temporarily unavailable")
        case .decodingFailed:
            return String(localized: "Unable to read your usage status right now.", bundle: .module, comment: "Quota status error when response decoding fails")
        }
    }
}

/// Pure, `Sendable` URL builder and HTTP response parser for `GET /v1/quota/me`.
public enum QuotaResponseParser {
    private static let localDevHTTPAllowedHosts: Set<String> = ["localhost", "127.0.0.1", "::1"]

    /// Builds `GET /v1/quota/me` from a configured API base URL (accepting with or without `/v1`).
    /// Fails closed (`nil`) for non-HTTPS remote hosts.
    public static func quotaStatusEndpoint(baseURL: URL) -> URL? {
        guard let components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        let isAllowedScheme = scheme == "https" || (scheme == "http" && localDevHTTPAllowedHosts.contains(host))
        guard isAllowedScheme else {
            return nil
        }

        let trimmedPath = baseURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let hasVersionPrefix = trimmedPath == "v1" || trimmedPath.hasPrefix("v1/") || trimmedPath.hasSuffix("/v1")
        let versionedBase = hasVersionPrefix ? baseURL : baseURL.appendingPathComponent("v1")
        return versionedBase
            .appendingPathComponent("quota")
            .appendingPathComponent("me")
    }

    /// Parses an HTTP response from `GET /v1/quota/me` into `UserQuotaStatusDTO`,
    /// mapping `402`/`429` into `QuotaStatusFetchError.quota(EdgeQuotaError)` without exposing raw JSON.
    public static func parseQuotaStatusResponse(
        data: Data,
        response: URLResponse
    ) throws -> UserQuotaStatusDTO {
        guard let http = response as? HTTPURLResponse else {
            throw QuotaStatusFetchError.invalidHTTPResponse
        }
        if let quotaError = EdgeQuotaError.parse(response: http, data: data) {
            throw QuotaStatusFetchError.quota(quotaError)
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw QuotaStatusFetchError.unauthorized
        }
        if http.statusCode == 404 || http.statusCode == 501 {
            throw QuotaStatusFetchError.endpointUnavailable
        }
        guard (200...299).contains(http.statusCode) else {
            throw QuotaStatusFetchError.serviceUnavailable(statusCode: http.statusCode)
        }
        do {
            return try JSONDecoder().decode(UserQuotaStatusDTO.self, from: data)
        } catch {
            throw QuotaStatusFetchError.decodingFailed
        }
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
