import Foundation
import os
import ReaderPodCore
import Testing

@Suite("Quota Status Decoding & 402/429 Error Mapping")
struct QuotaErrorMappingTests {
    // MARK: - Helpers

    private struct MockHTTPTransport: HTTPTransport {
        let handler: @Sendable (URLRequest) async throws -> (Data, URLResponse)

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            try await handler(request)
        }
    }

    private func makeHTTPResponse(
        url: URL? = nil,
        statusCode: Int,
        headers: [String: String] = [:]
    ) throws -> HTTPURLResponse {
        let resolvedURL = try url ?? #require(URL(string: "https://api.getreaderpod.app/v1/quota/me"))
        var allHeaders = ["Content-Type": "application/json"]
        for (key, value) in headers {
            allHeaders[key] = value
        }
        return try #require(
            HTTPURLResponse(
                url: resolvedURL,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: allHeaders
            )
        )
    }

    private func assertCalmUserCopy(_ error: EdgeQuotaError) {
        let messages = [
            error.userTitle,
            error.userMessage,
            error.localizedDescription
        ]
        for text in messages {
            #expect(!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(!text.contains("{"))
            #expect(!text.contains("}"))
            #expect(!text.lowercased().contains("<html"))
            #expect(!text.lowercased().contains("traceback"))
            #expect(!text.contains("QUOTA_EXCEEDED"))
            #expect(!text.contains("TIER_REQUIRED"))
            #expect(!text.contains("RATE_LIMITED"))
        }
    }

    @Test("Reader access messages can use normalized error codes without parsing unbounded or invalid text")
    func responseCodeUsesBoundedErrorEnvelope() {
        #expect(EdgeQuotaError.responseCode(from: Data(#"{"code":"token_expired","message":"Diagnostic"}"#.utf8))
                == "TOKEN_EXPIRED")
        #expect(EdgeQuotaError.responseCode(from: Data(#"{"code":"account_access_unavailable"}"#.utf8))
                == "ACCOUNT_ACCESS_UNAVAILABLE")
        #expect(EdgeQuotaError.responseCode(from: Data("<html>token_expired</html>".utf8)) == nil)
        #expect(EdgeQuotaError.responseCode(from: Data(
            ("{\"code\":\"TOKEN_EXPIRED\",\"message\":\"" + String(repeating: "x", count: 65_000) + "\"}").utf8
        )) == nil)
    }

    // MARK: - GET /v1/quota/me Decoding

    @Test("Decodes public Edge GET /v1/quota/me snake_case payload with ratios and trial timestamps")
    func decodesPublicEdgeQuotaMePayload() throws {
        let json = """
        {
          "effective_tier": "trial",
          "paid_tier": "free",
          "trial_active": true,
          "trial_started_at": "2026-12-10T05:00:00.000Z",
          "trial_expires_at": "2026-12-17T05:00:00.000Z",
          "trial_days_remaining": 4,
          "frontier_tts_allowed": true,
          "daily_remaining_ratio": 0.75,
          "monthly_remaining_ratio": 0.825,
          "period": "2026-12",
          "reset_at": "2027-01-01T00:00:00.000Z"
        }
        """

        let dto = try JSONDecoder().decode(UserQuotaStatusDTO.self, from: Data(json.utf8))
        #expect(dto.tier == .trial)
        #expect(dto.effectiveTier == .trial)
        #expect(dto.paidTier == .free)
        #expect(dto.trialActive == true)
        #expect(dto.trialDaysRemaining == 4)
        #expect(dto.frontierTTSAllowed == true)
        #expect(dto.trialStartedAt != nil)
        #expect(dto.trialExpiresAt != nil)
        #expect(dto.dailyRemainingRatio == 0.75)
        #expect(dto.monthlyRemainingRatio == 0.825)
        #expect(dto.effectiveDailyRemainingRatio == 0.75)
        #expect(dto.effectiveMonthlyRemainingRatio == 0.825)
        #expect(dto.period == "2026-12")
        #expect(dto.resetAtRaw == "2027-01-01T00:00:00.000Z")
        #expect(dto.resetAt != nil)
        #expect(dto.isDailyQuotaExhausted == false)
        #expect(dto.isMonthlyQuotaExhausted == false)
    }

    @Test("Decodes micro-USD snake_case counters, computes remaining ratios, and round-trips Codable")
    func decodesMicroUsdSnakeCaseAndRoundTrips() throws {
        let json = """
        {
          "tier": "pro",
          "paid_tier": "pro",
          "trial_active": false,
          "trial_days_remaining": 0,
          "frontier_tts_allowed": true,
          "daily_micro_usd_used": 1500000,
          "daily_micro_usd_limit": 1500000,
          "monthly_micro_usd_used": 1500000,
          "monthly_micro_usd_limit": 6000000,
          "period": "2026-12",
          "reset_at": "2027-01-01T00:00:00Z"
        }
        """

        let decoded = try JSONDecoder().decode(UserQuotaStatusDTO.self, from: Data(json.utf8))
        #expect(decoded.tier == .pro)
        #expect(decoded.paidTier == .pro)
        #expect(decoded.frontierTTSAllowed == true)
        #expect(decoded.dailyMicroUsdUsed == 1_500_000)
        #expect(decoded.dailyMicroUsdLimit == 1_500_000)
        #expect(decoded.dailyMicroUsdRemaining == 0)
        #expect(decoded.monthlyMicroUsdUsed == 1_500_000)
        #expect(decoded.monthlyMicroUsdLimit == 6_000_000)
        #expect(decoded.monthlyMicroUsdRemaining == 4_500_000)
        #expect(decoded.effectiveDailyRemainingRatio == 0.0)
        #expect(decoded.effectiveMonthlyRemainingRatio == 0.75)
        #expect(decoded.isDailyQuotaExhausted == true)
        #expect(decoded.isMonthlyQuotaExhausted == false)

        let encoded = try JSONEncoder().encode(decoded)
        let roundTripped = try JSONDecoder().decode(UserQuotaStatusDTO.self, from: encoded)
        #expect(roundTripped == decoded)
    }

    @Test("Decodes Durable Object camelCase QuotaStatusResponse payload cleanly")
    func decodesDurableObjectCamelCaseStatusPayload() throws {
        let json = """
        {
          "effectiveTier": "plus",
          "paidTier": "plus",
          "trialActive": false,
          "trialStartedAtMs": 1796878800000,
          "trialExpiresAtMs": 1797483600000,
          "trialDaysRemaining": 0,
          "frontierTtsAllowed": false,
          "dailyUsedMicroUsd": 250000,
          "dailyCapMicroUsd": 500000,
          "monthlyUsedMicroUsd": 500000,
          "monthlyCapMicroUsd": 2500000,
          "period": "2026-12",
          "resetAtIso": "2027-01-01T00:00:00.000Z"
        }
        """

        let dto = try JSONDecoder().decode(UserQuotaStatusDTO.self, from: Data(json.utf8))
        #expect(dto.tier == .plus)
        #expect(dto.paidTier == .plus)
        #expect(dto.frontierTTSAllowed == false)
        #expect(dto.trialStartedAt == Date(timeIntervalSince1970: 1_796_878_800))
        #expect(dto.trialExpiresAt == Date(timeIntervalSince1970: 1_797_483_600))
        #expect(dto.dailyMicroUsdUsed == 250_000)
        #expect(dto.dailyMicroUsdLimit == 500_000)
        #expect(dto.monthlyMicroUsdUsed == 500_000)
        #expect(dto.monthlyMicroUsdLimit == 2_500_000)
        #expect(dto.effectiveDailyRemainingRatio == 0.5)
        #expect(dto.effectiveMonthlyRemainingRatio == 0.8)
        #expect(dto.resetAt != nil)
    }

    @Test("Decodes unbound-DO fallback payload and clamps out-of-range numeric values")
    func decodesMinimalFallbackAndClampsBounds() throws {
        let fallbackJSON = """
        {
          "effective_tier": "free",
          "paid_tier": "free",
          "trial_active": false,
          "trial_started_at": null,
          "trial_expires_at": null,
          "trial_days_remaining": -3,
          "frontier_tts_allowed": false,
          "daily_remaining_ratio": 1.8,
          "monthly_remaining_ratio": -0.25
        }
        """

        let dto = try JSONDecoder().decode(UserQuotaStatusDTO.self, from: Data(fallbackJSON.utf8))
        #expect(dto.tier == .free)
        #expect(dto.allowStandardTTS == false)
        #expect(dto.frontierTTSAllowed == false)
        #expect(dto.trialDaysRemaining == 0)
        #expect(dto.dailyRemainingRatio == 1.0)
        #expect(dto.monthlyRemainingRatio == 0.0)
        #expect(dto.isMonthlyQuotaExhausted == true)
    }

    @Test("Decodes allow_standard_tts and additive per-feature quota counters in snake_case and camelCase")
    func decodesAllowStandardTTSAndAdditiveFeatureCounters() throws {
        let snakeJSON = """
        {
          "effective_tier": "plus",
          "paid_tier": "plus",
          "trial_active": false,
          "trial_days_remaining": 0,
          "allow_standard_tts": true,
          "frontier_tts_allowed": false,
          "translation_used_month": 42,
          "translation_limit_month": 150,
          "folio_used_month": 65,
          "folio_limit_month": 200,
          "mcp_used_day": 12,
          "mcp_limit_day": 0,
          "frontier_tts_seconds_used_month": 0,
          "frontier_tts_seconds_limit_month": 0,
          "period": "2026-12",
          "reset_at": "2027-01-01T00:00:00Z"
        }
        """
        let snakeDTO = try JSONDecoder().decode(UserQuotaStatusDTO.self, from: Data(snakeJSON.utf8))
        #expect(snakeDTO.tier == .plus)
        #expect(snakeDTO.allowStandardTTS == true)
        #expect(snakeDTO.frontierTTSAllowed == false)
        #expect(snakeDTO.translationUsedMonth == 42)
        #expect(snakeDTO.translationLimitMonth == 150)
        #expect(snakeDTO.folioUsedMonth == 65)
        #expect(snakeDTO.folioLimitMonth == 200)
        #expect(snakeDTO.mcpUsedDay == 12)
        #expect(snakeDTO.mcpLimitDay == 0)
        #expect(snakeDTO.frontierTTSSecondsUsedMonth == 0)
        #expect(snakeDTO.frontierTTSSecondsLimitMonth == 0)

        let encoded = try JSONEncoder().encode(snakeDTO)
        let roundTripped = try JSONDecoder().decode(UserQuotaStatusDTO.self, from: encoded)
        #expect(roundTripped == snakeDTO)

        let camelProJSON = """
        {
          "effectiveTier": "pro",
          "paidTier": "pro",
          "trialActive": false,
          "trialDaysRemaining": 0,
          "allowStandardTts": true,
          "frontierTtsAllowed": true,
          "translationUsedMonth": 120,
          "translationLimitMonth": 500,
          "folioUsedMonth": 180,
          "folioLimitMonth": 600,
          "mcpUsedDay": 40,
          "mcpLimitDay": 0,
          "frontierTtsSecondsUsedMonth": 7200,
          "frontierTtsSecondsLimitMonth": 18000
        }
        """
        let proDTO = try JSONDecoder().decode(UserQuotaStatusDTO.self, from: Data(camelProJSON.utf8))
        #expect(proDTO.allowStandardTTS == true)
        #expect(proDTO.frontierTTSAllowed == true)
        #expect(proDTO.translationLimitMonth == 500)
        #expect(proDTO.folioLimitMonth == 600)
        #expect(proDTO.frontierTTSSecondsUsedMonth == 7_200)
        #expect(proDTO.frontierTTSSecondsLimitMonth == 18_000)

        let freeOverrideJSON = """
        {
          "effective_tier": "free",
          "paid_tier": "free",
          "trial_active": false,
          "allow_standard_tts": false,
          "translation_used_month": 5,
          "translation_limit_month": 15,
          "folio_used_month": 10,
          "folio_limit_month": 30,
          "mcp_used_day": 3,
          "mcp_limit_day": 5
        }
        """
        let freeDTO = try JSONDecoder().decode(UserQuotaStatusDTO.self, from: Data(freeOverrideJSON.utf8))
        #expect(freeDTO.allowStandardTTS == false)
        #expect(freeDTO.translationLimitMonth == 15)
        #expect(freeDTO.folioLimitMonth == 30)
        #expect(freeDTO.mcpUsedDay == 3)
        #expect(freeDTO.mcpLimitDay == 5)
    }

    @Test("Rejects empty or unrelated JSON payloads instead of fabricating a quota snapshot")
    func rejectsMalformedOrUnrelatedQuotaStatusPayloads() {
        let badPayloads = [
            "{}",
            #"{"error":"quota_do_error","message":"internal failure"}"#,
            #"{"effective_tier":"enterprise_invalid","paid_tier":"free"}"#
        ]
        for raw in badPayloads {
            #expect(throws: (any Error).self) {
                _ = try JSONDecoder().decode(UserQuotaStatusDTO.self, from: Data(raw.utf8))
            }
        }
    }

    // MARK: - HTTP 402 Error Mapping

    @Test("Maps HTTP 402 TIER_REQUIRED to Plus or Pro upgrade prompt cleanly")
    func maps402TierRequiredPayloads() throws {
        let plusRequiredJSON = """
        {
          "code": "TIER_REQUIRED",
          "message": "Discover and translation require ReaderPod Plus.",
          "required_tier": "plus",
          "current_tier": "free"
        }
        """
        let plusErr = try #require(EdgeQuotaError.parse(statusCode: 402, data: Data(plusRequiredJSON.utf8)))
        #expect(
            plusErr == .tierRequired(
                requiredTier: .plus,
                currentTier: .free,
                code: "TIER_REQUIRED",
                serverMessage: "Discover and translation require ReaderPod Plus."
            )
        )
        #expect(plusErr.upgradeTier == .plus)
        #expect(plusErr.userTitle == "ReaderPod Plus Required")
        #expect(plusErr.primaryActionTitle == "Upgrade to Plus")
        #expect(plusErr.userMessage.contains("ReaderPod Plus"))
        assertCalmUserCopy(plusErr)

        let proRequiredJSON = """
        {
          "code": "TIER_REQUIRED",
          "message": "Frontier voices require ReaderPod Pro.",
          "required_tier": "pro",
          "current_tier": "plus"
        }
        """
        let proErr = try #require(EdgeQuotaError.parse(statusCode: 402, data: Data(proRequiredJSON.utf8)))
        #expect(proErr.upgradeTier == .pro)
        #expect(proErr.userTitle == "ReaderPod Pro Required")
        #expect(proErr.primaryActionTitle == "Upgrade to Pro")
        #expect(proErr.userMessage.contains("ReaderPod Pro"))
        assertCalmUserCopy(proErr)
    }

    @Test("Maps Edge HTTP 402 FRONTIER_TTS_REQUIRES_PRO and STANDARD_TTS_REQUIRES_PLUS honestly for Free vs Plus")
    func maps402FrontierTTSRequiresPro() throws {
        let plusJson = """
        {
          "code": "FRONTIER_TTS_REQUIRES_PRO",
          "tier": "plus",
          "message": "Access to frontier TTS models requires ReaderPod Pro.",
          "retry_after_seconds": null
        }
        """

        let plusError = try #require(EdgeQuotaError.parse(statusCode: 402, data: Data(plusJson.utf8)))
        guard case .tierRequired(let requiredTier, let currentTier, let code, _) = plusError else {
            Issue.record("Expected .tierRequired, got \(plusError)")
            return
        }
        #expect(requiredTier == .pro)
        #expect(currentTier == .plus)
        #expect(code == "FRONTIER_TTS_REQUIRES_PRO")
        #expect(plusError.primaryActionTitle == "Upgrade to Pro")
        #expect(plusError.userMessage.contains("ReaderPod Pro"))
        #expect(plusError.userMessage.contains("Standard AI voice on Plus"))
        assertCalmUserCopy(plusError)

        // Free user requesting Standard TTS gets a clear Plus/Pro prompt (NEVER free unlimited voices)
        let freeStandardJSON = """
        {
          "code": "TIER_REQUIRED",
          "reason": "STANDARD_TTS_REQUIRES_PLUS",
          "required_tier": "plus",
          "current_tier": "free"
        }
        """
        let freeStandardErr = try #require(EdgeQuotaError.parse(statusCode: 402, data: Data(freeStandardJSON.utf8)))
        #expect(freeStandardErr.errorCode == "STANDARD_TTS_REQUIRES_PLUS")
        #expect(freeStandardErr.upgradeTier == .plus)
        #expect(freeStandardErr.userMessage.contains("ReaderPod Plus or Pro"))
        #expect(!freeStandardErr.userMessage.lowercased().contains("keep listening"))
        assertCalmUserCopy(freeStandardErr)

        // Pro user exhausting 5h/mo Frontier TTS gets structured FRONTIER_TTS_DURATION_EXCEEDED
        let frontierDurationJSON = """
        {
          "code": "QUOTA_EXCEEDED",
          "reason": "FRONTIER_TTS_DURATION_EXCEEDED",
          "current_tier": "pro",
          "fallback_to_standard": true,
          "reset_at": "2027-01-01T00:00:00Z"
        }
        """
        let frontierDurationErr = try #require(EdgeQuotaError.parse(statusCode: 402, data: Data(frontierDurationJSON.utf8)))
        #expect(frontierDurationErr.errorCode == "FRONTIER_TTS_DURATION_EXCEEDED")
        #expect(frontierDurationErr.userMessage.contains("Frontier AI voice"))
        #expect(frontierDurationErr.userMessage.contains("Standard AI voices"))
        assertCalmUserCopy(frontierDurationErr)

        // Free user hitting 5/day MCP daily cap gets structured MCP_DAILY_LIMIT_EXCEEDED
        let mcpDailyJSON = """
        {
          "code": "RATE_LIMITED",
          "reason": "MCP_DAILY_LIMIT_EXCEEDED",
          "current_tier": "free",
          "retry_after_seconds": 3600
        }
        """
        let mcpDailyErr = try #require(EdgeQuotaError.parse(statusCode: 429, data: Data(mcpDailyJSON.utf8)))
        #expect(mcpDailyErr.errorCode == "MCP_DAILY_LIMIT_EXCEEDED")
        #expect(mcpDailyErr.upgradeTier == .plus)
        #expect(mcpDailyErr.userMessage.contains("daily allowance"))
        #expect(!mcpDailyErr.userMessage.lowercased().contains("standard voices"))
        assertCalmUserCopy(mcpDailyErr)

        // Free user requesting Frontier TTS is NEVER told they can fall back to free standard voices
        let freeFrontierJSON = """
        {
          "code": "FRONTIER_TTS_REQUIRES_PRO",
          "required_tier": "pro",
          "current_tier": "free"
        }
        """
        let freeFrontierErr = try #require(EdgeQuotaError.parse(statusCode: 402, data: Data(freeFrontierJSON.utf8)))
        #expect(freeFrontierErr.upgradeTier == .pro)
        #expect(freeFrontierErr.userMessage.contains("Upgrade to Plus"))
        #expect(!freeFrontierErr.userMessage.lowercased().contains("keep listening"))
        assertCalmUserCopy(freeFrontierErr)

        let playbackFreeFrontier = AudioPlaybackFailure.admission(freeFrontierErr)
        #expect(playbackFreeFrontier.preferredUpgradeTier == .pro)
        #expect(!playbackFreeFrontier.message.contains("still listen"))

        let playbackFreeStandard = AudioPlaybackFailure.admission(freeStandardErr)
        #expect(playbackFreeStandard.preferredUpgradeTier == .plus)
    }

    @Test("Maps HTTP 402 QUOTA_EXCEEDED with reset_at timestamp to calm limit-reached message")
    func maps402QuotaExceededWithResetTimestamp() throws {
        let json = """
        {
          "code": "QUOTA_EXCEEDED",
          "message": "Monthly allowance reached.",
          "current_tier": "plus",
          "required_tier": "pro",
          "reset_at": "2027-01-01T00:00:00Z"
        }
        """

        let error = try #require(EdgeQuotaError.parse(statusCode: 402, data: Data(json.utf8)))
        guard case .quotaExceeded(let currentTier, let upgradeTier, let resetAt, _, let code, _) = error else {
            Issue.record("Expected .quotaExceeded, got \(error)")
            return
        }
        #expect(currentTier == .plus)
        #expect(upgradeTier == .pro)
        #expect(code == "QUOTA_EXCEEDED")
        let parsedReset = try #require(resetAt)
        #expect(parsedReset == QuotaISO8601Parser.parse("2027-01-01T00:00:00Z"))

        let message = error.formattedUserMessage(
            locale: Locale(identifier: "en_US_POSIX"),
            timeZone: TimeZone(secondsFromGMT: 0) ?? .gmt
        )
        #expect(message.contains("usage limit"))
        #expect(message.contains("2027"))
        #expect(!message.lowercased().contains("unlimited standard voices"))
        #expect(error.userTitle == "Usage Limit Reached")
        #expect(error.primaryActionTitle == "Upgrade to Pro")
        assertCalmUserCopy(error)

        let frontierExhaustedJSON = """
        {
          "code": "FRONTIER_TTS_QUOTA_EXCEEDED",
          "current_tier": "pro",
          "reset_at": "2027-01-01T00:00:00Z"
        }
        """
        let frontierExhausted = try #require(EdgeQuotaError.parse(statusCode: 429, data: Data(frontierExhaustedJSON.utf8)))
        let frontierMessage = frontierExhausted.formattedUserMessage(
            locale: Locale(identifier: "en_US_POSIX"),
            timeZone: TimeZone(secondsFromGMT: 0) ?? .gmt
        )
        #expect(frontierMessage.contains("Frontier AI voice"))
        #expect(frontierMessage.contains("Standard AI voices"))
        assertCalmUserCopy(frontierExhausted)
    }

    @Test("Maps HTTP 429 QUOTA_EXCEEDED from UserQuotaLedgerDO cleanly and omits upgrade CTA for Pro")
    func maps429QuotaExceededFromLedgerDO() throws {
        let trialJSON = """
        {
          "code": "QUOTA_EXCEEDED",
          "tier": "trial",
          "message": "Daily AI/audio allowance reached. Standard voices remain unlimited.",
          "retry_after_seconds": 7200
        }
        """
        let trialErr = try #require(EdgeQuotaError.parse(statusCode: 429, data: Data(trialJSON.utf8)))
        guard case .quotaExceeded(let currentTier, let recommended, _, let retryAfter, _, _) = trialErr else {
            Issue.record("Expected .quotaExceeded for 429 QUOTA_EXCEEDED")
            return
        }
        #expect(currentTier == .trial)
        #expect(recommended == .plus)
        #expect(retryAfter == 7_200)
        #expect(trialErr.userMessage.contains("about 2 hours"))
        assertCalmUserCopy(trialErr)

        let proJSON = """
        {
          "code": "QUOTA_EXCEEDED",
          "current_tier": "pro",
          "retry_after_seconds": 3600
        }
        """
        let proErr = try #require(EdgeQuotaError.parse(statusCode: 429, data: Data(proJSON.utf8)))
        #expect(proErr.upgradeTier == nil)
        #expect(proErr.primaryActionTitle == nil)
        assertCalmUserCopy(proErr)
    }

    // MARK: - HTTP 429 Rate Limit Mapping

    @Test("Maps HTTP 429 RATE_LIMITED / RATE_LIMIT_EXCEEDED / TTS_RATE_LIMITED with retry-after seconds")
    func maps429RateLimitedPayloadsAndHeaders() throws {
        let bodyJSON = """
        {
          "code": "RATE_LIMITED",
          "message": "Too many requests",
          "retry_after_seconds": 42
        }
        """
        let errFromBody = try #require(EdgeQuotaError.parse(statusCode: 429, data: Data(bodyJSON.utf8)))
        #expect(errFromBody == .rateLimited(retryAfterSeconds: 42, code: "RATE_LIMITED", serverMessage: "Too many requests"))
        #expect(errFromBody.userTitle == "Too Many Requests")
        #expect(errFromBody.upgradeTier == nil)
        #expect(errFromBody.retryAfterSeconds == 42)
        #expect(errFromBody.userMessage.contains("42 seconds"))
        assertCalmUserCopy(errFromBody)

        let oneSecondJSON = #"{"code":"RATE_LIMIT_EXCEEDED","retry_after_seconds":1}"#
        let errOneSec = try #require(EdgeQuotaError.parse(statusCode: 429, data: Data(oneSecondJSON.utf8)))
        #expect(errOneSec.userMessage.contains("1 second"))
        #expect(!errOneSec.userMessage.contains("1 seconds"))
        assertCalmUserCopy(errOneSec)

        let headerFallbackResponse = try makeHTTPResponse(
            statusCode: 429,
            headers: ["Retry-After": "15"]
        )
        let errFromHeader = try #require(
            EdgeQuotaError.parse(
                response: headerFallbackResponse,
                data: Data(#"{"code":"TTS_RATE_LIMITED"}"#.utf8)
            )
        )
        #expect(errFromHeader.retryAfterSeconds == 15)
        #expect(errFromHeader.errorCode == "TTS_RATE_LIMITED")
        #expect(errFromHeader.userMessage.contains("15 seconds"))
        assertCalmUserCopy(errFromHeader)
    }

    @Test("HN digest preserves the real Folio admission reason, tier and reset")
    func hnDigestPreservesFolioDenial() async throws {
        let endpoint = try #require(URL(string: "https://readerpod.invalid/v1"))
        let transport = MockHTTPTransport { request in
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(
                url: url, statusCode: 402, httpVersion: nil, headerFields: nil
            ))
            let body = Data(#"{"code":"QUOTA_EXCEEDED","reason":"FOLIO_LIMIT_EXCEEDED","message":"opaque diagnostic","current_tier":"plus","required_tier":"pro","reset_at":"2099-01-01T00:00:00Z"}"#.utf8)
            return (body, response)
        }
        let api = ReaderPodAPIClient(baseURL: endpoint, tokenProvider: StaticAuthTokenProvider(token: "fixture"), transport: transport)
        do {
            _ = try await api.fetchHNDiscussionDigest(hnID: 1, targetLang: "en")
            Issue.record("Expected an admission refusal")
        } catch {
            let quota = try #require(error as? EdgeQuotaError)
            guard case .quotaExceeded(let tier, _, let reset, _, let code, _) = quota else {
                Issue.record("Expected actual quota, not assumed tier requirement"); return
            }
            #expect(tier == .plus)
            #expect(reset != nil)
            #expect(code == "FOLIO_LIMIT_EXCEEDED")
        }
    }

    @Test("Strict reader AI parser shares real reasons, rejects opaque or contradictory paid tiers, and preserves legacy callers")
    func strictReaderAIAdmission() throws {
        let response = try makeHTTPResponse(statusCode: 402)
        for reason in ["FOLIO_LIMIT_EXCEEDED", "TRANSLATION_LIMIT_EXCEEDED", "MONTHLY_QUOTA_EXCEEDED"] {
            let payload = Data("{\"code\":\"QUOTA_EXCEEDED\",\"reason\":\"\(reason)\",\"current_tier\":\"trial\",\"reset_at\":\"2099-01-01T00:00:00Z\"}".utf8)
            let quota = try #require(EdgeQuotaError.parseReaderAIAdmission(response: response, data: payload))
            guard case .quotaExceeded(let current, _, _, _, let actual, _) = quota else { Issue.record("quota expected"); return }
            #expect(current == .trial)
            #expect(actual == reason)
            #expect(quota.resetAt != nil)
            #expect(EdgeQuotaError.parse(response: response, data: payload)?.errorCode == "QUOTA_EXCEEDED")
        }
        for payload in ["", "not-json", #"{"code":"TIER_REQUIRED"}"#,
                        #"{"code":"TIER_REQUIRED","required_tier":"plus","current_tier":"plus"}"#,
                        #"{"code":"TIER_REQUIRED","required_tier":"pro","current_tier":"trial"}"#,
                        #"{"code":"TIER_REQUIRED","required_tier":"bogus"}"#] {
            #expect(EdgeQuotaError.parseReaderAIAdmission(response: response, data: Data(payload.utf8)) == nil)
            #expect(EdgeQuotaError.parse(response: response, data: Data(payload.utf8)) != nil)
        }
        let tier = try #require(EdgeQuotaError.parseReaderAIAdmission(
            response: response, data: Data(#"{"code":"TIER_REQUIRED","required_tier":"plus","current_tier":"free"}"#.utf8)
        ))
        #expect(tier.upgradeTier == .plus)
        let pacing = try makeHTTPResponse(statusCode: 429, headers: ["Retry-After": "30"])
        let daily = try #require(EdgeQuotaError.parseReaderAIAdmission(response: pacing,
            data: Data(#"{"code":"RATE_LIMITED","reason":"DAILY_QUOTA_EXCEEDED"}"#.utf8)))
        #expect(daily.errorCode == "DAILY_QUOTA_EXCEEDED")
        #expect(daily.retryAfterSeconds == 30)
        let burst = try #require(EdgeQuotaError.parseReaderAIAdmission(response: pacing,
            data: Data(#"{"code":"RATE_LIMIT_EXCEEDED"}"#.utf8)))
        #expect(burst == .rateLimited(retryAfterSeconds: 30, code: "RATE_LIMIT_EXCEEDED", serverMessage: nil))
        let header = try makeHTTPResponse(statusCode: 503, headers: ["X-ReaderPod-Error-Code": "MEMBERSHIP_UNAVAILABLE"])
        #expect(EdgeQuotaError.parseReaderAIAdmission(response: header, data: nil) == .membershipUnavailable(serverMessage: nil))
        let unavailable = try makeHTTPResponse(statusCode: 503)
        #expect(EdgeQuotaError.parseReaderAIAdmission(response: unavailable, data: Data(#"{"code":"MEMBERSHIP_UNAVAILABLE"}"#.utf8))
                == .membershipUnavailable(serverMessage: nil))
        #expect(EdgeQuotaError.parseReaderAIAdmission(response: unavailable, data: nil) == nil)
    }

    @Test("HN opted-in admission returns definitive 429/503 once, retains actual metadata",
          arguments: [429, 503])
    func hnAdmissionIsNotReplayed(status: Int) async throws {
        let endpoint = try #require(URL(string: "https://readerpod.invalid/v1"))
        let count = OSAllocatedUnfairLock(initialState: 0)
        let transport = MockHTTPTransport { request in
            count.withLock { $0 += 1 }
            let url = try #require(request.url)
            let headers = status == 429 ? ["Retry-After": "30"] : ["X-ReaderPod-Error-Code": "MEMBERSHIP_UNAVAILABLE"]
            let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers))
            let body = status == 429 ? Data(#"{"code":"RATE_LIMITED","reason":"DAILY_QUOTA_EXCEEDED"}"#.utf8) : Data()
            return (body, response)
        }
        let resilient = ResilientHTTPClient(configuration: .init(maxRetries: 2), transport: transport, sleeper: { _ in })
        let api = ReaderPodAPIClient(baseURL: endpoint, tokenProvider: StaticAuthTokenProvider(token: "fixture"), transport: resilient)
        do {
            _ = try await api.translateHNComments(hnID: 1, commentIDs: [2], targetLang: "en")
            Issue.record("Expected typed refusal")
        } catch {
            let quota = try #require(error as? EdgeQuotaError)
            #expect(quota.errorCode == (status == 429 ? "DAILY_QUOTA_EXCEEDED" : "MEMBERSHIP_UNAVAILABLE"))
            if status == 429 { #expect(quota.retryAfterSeconds == 30) }
            #expect(count.withLock { $0 } == 1)
        }
    }

    // MARK: - Malformed / Adversarial Payload Safety

    @Test("Never exposes raw JSON, HTML, or tracebacks and never crashes on malformed 402/429 payloads")
    func handlesMalformedAndAdversarialPayloadsSafely() throws {
        let adversarialBodies: [Data?] = [
            nil,
            Data(),
            Data("{not-valid-json".utf8),
            Data("<html><body><h1>Error 1015 Rate Limited</h1></body></html>".utf8),
            Data(#"{"code":"RATE_LIMITED","message":"{\"internal_sql\":\"SELECT * FROM trial_state\"}"}"#.utf8),
            Data(#"{"code":"TIER_REQUIRED","message":"Traceback (most recent call last): stack trace"}"#.utf8)
        ]

        for body in adversarialBodies {
            let err402 = try #require(EdgeQuotaError.parse(statusCode: 402, data: body))
            assertCalmUserCopy(err402)
            #expect(err402.upgradeTier?.isPaid == true)

            let err429 = try #require(EdgeQuotaError.parse(statusCode: 429, data: body, retryAfterHeader: "30"))
            assertCalmUserCopy(err429)
            #expect(err429.retryAfterSeconds == 30)
            #expect(err429.userMessage.contains("30 seconds"))
        }
    }

    @Test("The translation route's burst limiter and daily allowance share a status but require different recovery",
          arguments: [1, 60])
    func translationBurstIsNotAnAllowance(seconds: Int) throws {
        let response = try makeHTTPResponse(statusCode: 429, headers: ["Retry-After": "\(seconds)"])
        let burst = Data(#"{"code":"RATE_LIMIT_EXCEEDED","retry_after_seconds":\#(seconds)}"#.utf8)
        #expect(EdgeQuotaError.parseTranslationResponse(response: response, data: burst)
                == .rateLimited(retryAfterSeconds: seconds, code: "RATE_LIMIT_EXCEEDED", serverMessage: nil))

        let daily = Data(#"{"code":"RATE_LIMITED","reason":"DAILY_QUOTA_EXCEEDED"}"#.utf8)
        let quota = try #require(EdgeQuotaError.parseTranslationResponse(response: response, data: daily))
        #expect(quota.errorCode == "DAILY_QUOTA_EXCEEDED")
        #expect(quota.retryAfterSeconds == seconds)
    }

    @Test("Translation quota parsing distinguishes monthly reasons without changing generic consumers")
    func translationQuotaReasonsAndRetryBounds() throws {
        let response = try makeHTTPResponse(statusCode: 402)
        for reason in ["TRANSLATION_LIMIT_EXCEEDED", "MONTHLY_QUOTA_EXCEEDED"] {
            let data = Data("""
            {"code":"QUOTA_EXCEEDED","reason":"\(reason)","current_tier":"plus","reset_at":"2099-01-01T00:00:00Z"}
            """.utf8)
            let quota = try #require(EdgeQuotaError.parseTranslationResponse(response: response, data: data))
            #expect(quota.errorCode == reason)
            #expect(quota.resetAt != nil)
            #expect(EdgeQuotaError.parse(response: response, data: data)?.errorCode == "QUOTA_EXCEEDED")
        }
        #expect(EdgeQuotaError.parseTranslationResponse(response: response, data: Data()) == nil)

        let hugeRetry = try makeHTTPResponse(statusCode: 429, headers: ["Retry-After": "1e100"])
        let pace = try #require(EdgeQuotaError.parseTranslationResponse(response: hugeRetry, data: nil))
        #expect(pace.retryAfterSeconds == 366 * 86_400)
        let pacedBody = Data(#"{"code":"RATE_LIMITED","retry_after_seconds":1e100}"#.utf8)
        let bodyPace = try #require(EdgeQuotaError.parseTranslationResponse(
            response: makeHTTPResponse(statusCode: 429), data: pacedBody
        ))
        #expect(bodyPace.retryAfterSeconds == pace.retryAfterSeconds)
    }

    @Test("Ignores non-quota HTTP status codes", arguments: [200, 204, 400, 401, 403, 404, 410, 500, 502, 503])
    func ignoresNonQuotaStatusCodes(statusCode: Int) {
        let parsed = EdgeQuotaError.parse(
            statusCode: statusCode,
            data: Data(#"{"code":"QUOTA_EXCEEDED"}"#.utf8),
            retryAfterHeader: "30"
        )
        #expect(parsed == nil)
    }

    @Test("Maps ResilientHTTPClientError and ReaderPodAPIError cleanly via unified error parser")
    func mapsWrappedClientErrors() throws {
        let resilient = ResilientHTTPClientError.httpStatus(
            statusCode: 402,
            body: #"{"code":"TIER_REQUIRED","required_tier":"pro","current_tier":"plus"}"#
        )
        let fromResilient = try #require(EdgeQuotaError.parse(error: resilient))
        #expect(fromResilient.upgradeTier == .pro)
        assertCalmUserCopy(fromResilient)

        let apiErr = ReaderPodAPIError.unexpectedStatusCode(
            statusCode: 429,
            body: #"{"code":"RATE_LIMITED","retry_after_seconds":20}"#
        )
        let fromAPI = try #require(EdgeQuotaError.parse(error: apiErr))
        #expect(fromAPI.retryAfterSeconds == 20)
        assertCalmUserCopy(fromAPI)

        let nonQuota = ResilientHTTPClientError.httpStatus(statusCode: 503, body: #"{"code":"UNAVAILABLE"}"#)
        #expect(EdgeQuotaError.parse(error: nonQuota) == nil)
    }

    @Test("Parses HTTP 503 MEMBERSHIP_UNAVAILABLE into calm EdgeQuotaError.membershipUnavailable")
    func parses503MembershipUnavailable() throws {
        let json = #"{"code":"MEMBERSHIP_UNAVAILABLE","message":"Subscription verification service temporarily unavailable."}"#
        let parsed = try #require(EdgeQuotaError.parse(statusCode: 503, data: Data(json.utf8)))
        #expect(parsed.errorCode == "MEMBERSHIP_UNAVAILABLE")
        #expect(parsed.upgradeTier == nil)
        #expect(parsed.retryAfterSeconds == nil)
        assertCalmUserCopy(parsed)
        #expect(!parsed.userMessage.contains("MEMBERSHIP_UNAVAILABLE"))
        #expect(!parsed.userMessage.lowercased().contains("offline"))

        let wrapped = ResilientHTTPClientError.httpStatus(statusCode: 503, body: json)
        let fromResilient = try #require(EdgeQuotaError.parse(error: wrapped))
        #expect(fromResilient == parsed)
    }

    // MARK: - QuotaResponseParser Endpoint & Response Contract

    @Test("Builds /v1/quota/me endpoint safely and rejects remote cleartext HTTP")
    func buildsQuotaEndpointFailClosed() throws {
        let withV1 = try #require(URL(string: "https://api.getreaderpod.app/v1"))
        #expect(QuotaResponseParser.quotaStatusEndpoint(baseURL: withV1)?.absoluteString == "https://api.getreaderpod.app/v1/quota/me")

        let withoutV1 = try #require(URL(string: "https://api.getreaderpod.app"))
        #expect(QuotaResponseParser.quotaStatusEndpoint(baseURL: withoutV1)?.absoluteString == "https://api.getreaderpod.app/v1/quota/me")

        let localDev = try #require(URL(string: "http://127.0.0.1:8787/v1"))
        #expect(QuotaResponseParser.quotaStatusEndpoint(baseURL: localDev)?.absoluteString == "http://127.0.0.1:8787/v1/quota/me")

        let insecureRemote = try #require(URL(string: "http://api.getreaderpod.app/v1"))
        #expect(QuotaResponseParser.quotaStatusEndpoint(baseURL: insecureRemote) == nil)
    }

    @Test("QuotaResponseParser parses 200 DTO and maps 401/402/404/429/503 deterministically")
    func parsesHTTPResponsesDeterministically() throws {
        let okResponse = try makeHTTPResponse(statusCode: 200)
        let okData = Data(#"{"effective_tier":"pro","paid_tier":"pro","trial_active":false,"trial_days_remaining":0,"frontier_tts_allowed":true,"daily_micro_usd_used":10000,"daily_micro_usd_limit":1500000,"monthly_micro_usd_used":50000,"monthly_micro_usd_limit":6000000,"reset_at":"2027-01-01T00:00:00Z"}"#.utf8)
        let dto = try QuotaResponseParser.parseQuotaStatusResponse(data: okData, response: okResponse)
        #expect(dto.tier == .pro)
        #expect(dto.dailyMicroUsdUsed == 10_000)

        let resp402 = try makeHTTPResponse(statusCode: 402)
        let data402 = Data(#"{"code":"TIER_REQUIRED","required_tier":"pro","current_tier":"plus"}"#.utf8)
        #expect(throws: QuotaStatusFetchError.quota(.tierRequired(requiredTier: .pro, currentTier: .plus, code: "TIER_REQUIRED", serverMessage: nil))) {
            _ = try QuotaResponseParser.parseQuotaStatusResponse(data: data402, response: resp402)
        }

        let resp429 = try makeHTTPResponse(statusCode: 429, headers: ["Retry-After": "12"])
        let data429 = Data(#"{"code":"RATE_LIMITED"}"#.utf8)
        #expect(throws: QuotaStatusFetchError.quota(.rateLimited(retryAfterSeconds: 12, code: "RATE_LIMITED", serverMessage: nil))) {
            _ = try QuotaResponseParser.parseQuotaStatusResponse(data: data429, response: resp429)
        }

        let resp404 = try makeHTTPResponse(statusCode: 404)
        #expect(throws: QuotaStatusFetchError.endpointUnavailable) {
            _ = try QuotaResponseParser.parseQuotaStatusResponse(data: Data(), response: resp404)
        }

        let resp401 = try makeHTTPResponse(statusCode: 401)
        #expect(throws: QuotaStatusFetchError.unauthorized) {
            _ = try QuotaResponseParser.parseQuotaStatusResponse(data: Data(), response: resp401)
        }

        let resp503 = try makeHTTPResponse(statusCode: 503)
        #expect(throws: QuotaStatusFetchError.serviceUnavailable(statusCode: 503)) {
            _ = try QuotaResponseParser.parseQuotaStatusResponse(data: Data(), response: resp503)
        }

        #expect(throws: QuotaStatusFetchError.decodingFailed) {
            _ = try QuotaResponseParser.parseQuotaStatusResponse(data: Data("not-json".utf8), response: okResponse)
        }
    }

    @Test("ResilientHTTPClient quota transport retries transient 503 and surfaces 402/429 without retry delay")
    func resilientHTTPClientIntegrationForQuotaMe() async throws {
        let baseURL = try #require(URL(string: "https://api.getreaderpod.app/v1"))
        let endpoint = try #require(QuotaResponseParser.quotaStatusEndpoint(baseURL: baseURL))
        let attempts = OSAllocatedUnfairLock<Int>(initialState: 0)

        let transport = MockHTTPTransport { request in
            let current = attempts.withLock { value -> Int in
                value += 1
                return value
            }
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test_session_jwt")
            #expect(request.httpMethod == "GET")

            if current == 1 {
                let response = try #require(
                    HTTPURLResponse(
                        url: endpoint,
                        statusCode: 503,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"]
                    )
                )
                return (Data(#"{"code":"QUOTA_LEDGER_UNAVAILABLE"}"#.utf8), response)
            }

            let response = try #require(
                HTTPURLResponse(
                    url: endpoint,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )
            )
            let body = Data(
                """
                {
                  "effective_tier": "plus",
                  "paid_tier": "plus",
                  "trial_active": false,
                  "trial_days_remaining": 0,
                  "frontier_tts_allowed": false,
                  "daily_micro_usd_used": 100000,
                  "daily_micro_usd_limit": 500000,
                  "monthly_micro_usd_used": 250000,
                  "monthly_micro_usd_limit": 2500000,
                  "period": "2026-12",
                  "reset_at": "2027-01-01T00:00:00.000Z"
                }
                """.utf8
            )
            return (body, response)
        }

        let client = ResilientHTTPClient(
            configuration: ResilientHTTPClientConfiguration(
                defaultTimeout: 12,
                maxRetries: 1,
                baseBackoffSeconds: 0,
                maxBackoffSeconds: 0,
                jitterFactor: 0,
                retryableStatusCodes: [502, 503, 504]
            ),
            transport: transport,
            sleeper: { _ in }
        )

        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue("Bearer test_session_jwt", forHTTPHeaderField: "Authorization")

        let (data, response) = try await client.data(for: request)
        let dto = try QuotaResponseParser.parseQuotaStatusResponse(data: data, response: response)
        #expect(attempts.withLock { $0 } == 2)
        #expect(dto.tier == .plus)
        #expect(dto.effectiveDailyRemainingRatio == 0.8)
        #expect(dto.effectiveMonthlyRemainingRatio == 0.9)

        let rateLimitAttempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        let rateLimitClient = ResilientHTTPClient(
            configuration: ResilientHTTPClientConfiguration(
                defaultTimeout: 12,
                maxRetries: 1,
                retryableStatusCodes: [502, 503, 504]
            ),
            transport: MockHTTPTransport { _ in
                rateLimitAttempts.withLock { $0 += 1 }
                let response = try #require(
                    HTTPURLResponse(
                        url: endpoint,
                        statusCode: 429,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json", "Retry-After": "18"]
                    )
                )
                return (Data(#"{"code":"RATE_LIMITED"}"#.utf8), response)
            },
            sleeper: { _ in }
        )

        let (rlData, rlResp) = try await rateLimitClient.data(for: request)
        #expect(rateLimitAttempts.withLock { $0 } == 1)
        #expect(throws: QuotaStatusFetchError.quota(.rateLimited(retryAfterSeconds: 18, code: "RATE_LIMITED", serverMessage: nil))) {
            _ = try QuotaResponseParser.parseQuotaStatusResponse(data: rlData, response: rlResp)
        }
    }

    // MARK: - Concurrent TSan Stress Safety

    @Test("Concurrent quota status decoding and 402/429 error mapping is data-race free under TSan")
    func concurrentDecodingAndErrorMappingIsRaceFree() async throws {
        let statusData = Data(
            """
            {
              "effective_tier": "trial",
              "paid_tier": "free",
              "trial_active": true,
              "trial_started_at": "2026-12-10T05:00:00.000Z",
              "trial_expires_at": "2026-12-17T05:00:00.000Z",
              "trial_days_remaining": 5,
              "frontier_tts_allowed": true,
              "daily_micro_usd_used": 120000,
              "daily_micro_usd_limit": 600000,
              "monthly_micro_usd_used": 300000,
              "monthly_micro_usd_limit": 1500000,
              "period": "2026-12",
              "reset_at": "2027-01-01T00:00:00.000Z"
            }
            """.utf8
        )
        let quota402Data = Data(#"{"code":"QUOTA_EXCEEDED","current_tier":"plus","required_tier":"pro","reset_at":"2027-01-01T00:00:00Z"}"#.utf8)
        let rate429Data = Data(#"{"code":"RATE_LIMITED","retry_after_seconds":25}"#.utf8)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for iteration in 0..<32 {
                group.addTask {
                    let dto = try JSONDecoder().decode(UserQuotaStatusDTO.self, from: statusData)
                    #expect(dto.tier == .trial)
                    #expect(dto.effectiveDailyRemainingRatio == 0.8)

                    let err402 = try #require(EdgeQuotaError.parse(statusCode: 402, data: quota402Data))
                    #expect(err402.upgradeTier == .pro)
                    #expect(!err402.userMessage.contains("{"))

                    let err429 = try #require(
                        EdgeQuotaError.parse(
                            statusCode: 429,
                            data: rate429Data,
                            retryAfterHeader: "\(iteration + 1)"
                        )
                    )
                    #expect(err429.retryAfterSeconds == 25)
                    #expect(err429.userMessage.contains("25 seconds"))
                }
            }
            try await group.waitForAll()
        }
    }

    @Test("Audio 402 does not infer a paid plan or a higher recommendation")
    func strictAudio402RequiresActualWireEvidence() throws {
        let rejected = [
            "",
            "{}",
            "not JSON",
            #"{"code":"UNKNOWN_SKU","current_tier":"free","required_tier":"plus"}"#,
            #"{"code":"TIER_REQUIRED","current_tier":"free"}"#,
            #"{"code":"TIER_REQUIRED","required_tier":"pro"}"#,
            #"{"code":"TIER_REQUIRED","current_tier":"unknown","required_tier":"plus"}"#,
            #"{"code":"TIER_REQUIRED","current_tier":"trial","required_tier":"pro"}"#,
            #"{"code":"TIER_REQUIRED","current_tier":"pro","required_tier":"pro"}"#,
            #"{"code":"TIER_REQUIRED","reason":"STANDARD_TTS_REQUIRES_PLUS","current_tier":"free","required_tier":"pro"}"#,
            #"{"code":"FRONTIER_TTS_DURATION_EXCEEDED","reason":"MONTHLY_QUOTA_EXCEEDED","current_tier":"trial"}"#,
            #"{"code":"QUOTA_EXCEEDED","reason":"UNKNOWN_LIMIT","current_tier":"free"}"#
        ]
        for body in rejected {
            #expect(EdgeQuotaError.parseAudioAdmission(statusCode: 402, data: Data(body.utf8)) == nil,
                    "Opaque or contradictory audio response must remain a refusal")
        }
        // The generic legacy parser is unchanged for its existing non-opt-in consumers.
        #expect(EdgeQuotaError.parse(statusCode: 402, data: Data("{}".utf8)) != nil)
        let explicit = try #require(EdgeQuotaError.parseAudioAdmission(statusCode: 402, data: Data(
            #"{"code":"TIER_REQUIRED","reason":"STANDARD_TTS_REQUIRES_PLUS","current_tier":"free","required_tier":"plus"}"#.utf8)))
        #expect(AudioPlaybackFailure.admission(explicit).preferredUpgradeTier == .plus)
        let frontier = try #require(EdgeQuotaError.parseAudioAdmission(statusCode: 402, data: Data(
            #"{"code":"TIER_REQUIRED","reason":"FRONTIER_TTS_REQUIRES_PRO","current_tier":"plus","required_tier":"pro"}"#.utf8)))
        #expect(AudioPlaybackFailure.admission(frontier).preferredUpgradeTier == .pro)
        let opaqueQuota = try #require(EdgeQuotaError.parseAudioAdmission(statusCode: 402, data: Data(
            #"{"code":"QUOTA_EXCEEDED","current_tier":"free","required_tier":null}"#.utf8)))
        #expect(opaqueQuota.upgradeTier == nil)
        #expect(AudioPlaybackFailure.admission(opaqueQuota).preferredUpgradeTier == nil)
    }

    @Test("Audio admission retains true Frontier, daily, monthly, pacing and membership distinctions")
    func strictAudioRetainsGenuineQuotaReasons() throws {
        let trial = try #require(EdgeQuotaError.parseAudioAdmission(statusCode: 402, data: Data(
            #"{"code":"QUOTA_EXCEEDED","reason":"FRONTIER_TTS_DURATION_EXCEEDED","current_tier":"trial","required_tier":"pro","reset_at":"2027-02-01T00:00:00Z"}"#.utf8)))
        #expect(trial.errorCode == "FRONTIER_TTS_DURATION_EXCEEDED")
        #expect(AudioPlaybackFailure.admission(trial).preferredUpgradeTier == .pro)
        #expect(AudioPlaybackFailure.admission(trial).isFrontierAllowanceExhausted)
        let pro = try #require(EdgeQuotaError.parseAudioAdmission(statusCode: 402, data: Data(
            #"{"code":"QUOTA_EXCEEDED","reason":"FRONTIER_TTS_DURATION_EXCEEDED","current_tier":"pro","required_tier":null}"#.utf8)))
        #expect(pro.errorCode == trial.errorCode)
        #expect(AudioPlaybackFailure.admission(pro).preferredUpgradeTier == nil)
        #expect(AudioPlaybackFailure.admission(pro).message != AudioPlaybackFailure.admission(trial).message)
        let monthly = try #require(EdgeQuotaError.parseAudioAdmission(statusCode: 402, data: Data(
            #"{"code":"QUOTA_EXCEEDED","reason":"MONTHLY_QUOTA_EXCEEDED","current_tier":"plus","required_tier":"pro"}"#.utf8)))
        #expect(monthly.errorCode == "MONTHLY_QUOTA_EXCEEDED")
        let daily = try #require(EdgeQuotaError.parseAudioAdmission(statusCode: 429, data: Data(
            #"{"code":"RATE_LIMITED","reason":"DAILY_QUOTA_EXCEEDED","current_tier":"pro"}"#.utf8),
            retryAfterHeader: "120"))
        #expect(daily.errorCode == "DAILY_QUOTA_EXCEEDED")
        #expect(daily.retryAfterSeconds == 120)
        let burst = try #require(EdgeQuotaError.parseAudioAdmission(statusCode: 429,
            data: Data(#"{"code":"RATE_LIMIT_EXCEEDED"}"#.utf8), retryAfterHeader: "30"))
        guard case .rateLimited = burst else { Issue.record("Burst must not become quota or plan"); return }
        #expect(burst.retryAfterSeconds == 30)
        let header = try makeHTTPResponse(statusCode: 503, headers: ["X-ReaderPod-Error-Code": "MEMBERSHIP_UNAVAILABLE"])
        #expect(EdgeQuotaError.parseAudioAdmission(response: header, data: nil) == .membershipUnavailable(serverMessage: nil))
        #expect(EdgeQuotaError.parseAudioAdmission(statusCode: 503, data: Data(#"{"code":"MEMBERSHIP_UNAVAILABLE"}"#.utf8))
            == .membershipUnavailable(serverMessage: nil))
        #expect(EdgeQuotaError.parseAudioAdmission(statusCode: 503, data: nil) == nil)
    }

}
