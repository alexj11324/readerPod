import Foundation
import os
import ReaderPodCore
import Testing

private struct CapturedTelemetryEvent: Equatable, Sendable {
    let event: String
    let properties: [String: ReliabilityPropertyValue]
}

private struct AsyncTelemetrySink: ReliabilityTelemetrySink {
    let deliveries = AsyncStream.makeStream(of: (CapturedTelemetryEvent, Bool).self)

    func capture(event: String, properties: [String: ReliabilityPropertyValue]) {
        let captured = CapturedTelemetryEvent(event: event, properties: properties)
        deliveries.continuation.yield((captured, Thread.isMainThread))
    }
}

private final class MockReliabilityTelemetrySink: ReliabilityTelemetrySink {
    private let lock = OSAllocatedUnfairLock<[CapturedTelemetryEvent]>(initialState: [])

    func capture(event: String, properties: [String: ReliabilityPropertyValue]) {
        lock.withLock { events in
            events.append(CapturedTelemetryEvent(event: event, properties: properties))
        }
    }

    var events: [CapturedTelemetryEvent] {
        lock.withLock { $0 }
    }
}

struct ReliabilityTelemetryTests {
    private let sampleContext = ReliabilityTelemetryContext(
        appVersion: "1.0.0",
        appBuild: "42",
        osVersion: "26.0",
        deviceClass: .iphone,
        environment: "debug"
    )

    @Test func endToEndReaderOpenReadyFailureAndCancellationAccounting() {
        let sink = MockReliabilityTelemetrySink()
        let emitter = ReliabilityTelemetryEmitter(
            sink: sink,
            context: sampleContext,
            configuration: ReliabilityTelemetryConfiguration(deliverSynchronously: true)
        )

        // 1. Happy path: reader_open -> data_ready -> ui_ready
        let opSuccess = "op-reader-success"
        emitter.recordReaderOpen(
            operationID: opSuccess,
            sourceType: .rss,
            cacheHit: .disk,
            networkState: .online
        )
        emitter.recordReaderContentReady(
            operationID: opSuccess,
            sourceType: .rss,
            bodyCompleteness: .full,
            readyStage: .dataReady,
            cacheHit: .disk,
            durationMS: 85,
            blockCount: 18,
            networkState: .online
        )
        emitter.recordReaderContentReady(
            operationID: opSuccess,
            sourceType: .rss,
            bodyCompleteness: .full,
            readyStage: .uiReady,
            cacheHit: .disk,
            durationMS: 112,
            blockCount: 18,
            networkState: .online
        )
        // Duplicate ui_ready for the same operation_id must be deduplicated
        emitter.recordReaderContentReady(
            operationID: opSuccess,
            sourceType: .rss,
            bodyCompleteness: .full,
            readyStage: .uiReady,
            cacheHit: .disk,
            durationMS: 120,
            blockCount: 18,
            networkState: .online
        )

        // 2. Failure path
        let opFail = "op-reader-fail"
        emitter.recordReaderOpen(
            operationID: opFail,
            sourceType: .web,
            cacheHit: .network,
            networkState: .offline
        )
        emitter.recordReaderLoadFailed(
            operationID: opFail,
            sourceType: .web,
            bodyCompleteness: .empty,
            errorCategory: .offline,
            durationMS: 42,
            networkState: .offline
        )

        // 3. Cancellation path
        let opCancel = "op-reader-cancel"
        emitter.recordReaderOpen(
            operationID: opCancel,
            sourceType: .newsletter,
            cacheHit: .network,
            networkState: .online
        )
        emitter.recordReaderOpenCancelled(
            operationID: opCancel,
            sourceType: .newsletter,
            durationMS: 210,
            networkState: .online
        )

        let captured = sink.events
        #expect(captured.count == 7)
        #expect(captured.map(\.event) == [
            "reader_open",
            "reader_content_ready",
            "reader_content_ready",
            "reader_open",
            "reader_load_failed",
            "reader_open",
            "reader_open_cancelled"
        ])

        // Verify correlation and enum metadata on ui_ready event
        let uiReady = captured[2]
        #expect(uiReady.properties["operation_id"] == .string(opSuccess))
        #expect(uiReady.properties["ready_stage"] == .string("ui_ready"))
        #expect(uiReady.properties["body_completeness"] == .string("full"))
        #expect(uiReady.properties["duration_ms"] == .int(112))
        #expect(uiReady.properties["app_build"] == .string("42"))
        #expect(uiReady.properties["device_class"] == .string("iphone"))

        let diagnostics = emitter.diagnosticsSnapshot()
        #expect(diagnostics.droppedForDedupeCount == 1)
    }

    @Test func feedRefreshSourceAddAndAvatarEventsCaptureControlledMetadata() {
        let sink = MockReliabilityTelemetrySink()
        let emitter = ReliabilityTelemetryEmitter(
            sink: sink,
            context: sampleContext,
            configuration: ReliabilityTelemetryConfiguration(deliverSynchronously: true)
        )

        emitter.recordFeedRefreshCompleted(
            operationID: "op-feed-1",
            sourceType: .rss,
            result: .partial,
            errorCategory: .timeout,
            durationMS: 640,
            feedCount: 6,
            failedCount: 1,
            itemsAdded: 9,
            cacheHit: .network,
            networkState: .online
        )
        emitter.recordSourceAddStarted(
            operationID: "op-src-1",
            sourceType: .rss,
            networkState: .online
        )
        emitter.recordSourceAddCompleted(
            operationID: "op-src-1",
            sourceType: .rss,
            durationMS: 420,
            itemsAdded: 12,
            networkState: .online
        )
        emitter.recordSourceAddFailed(
            operationID: "op-src-2",
            sourceType: .rss,
            errorCategory: .http4xx,
            durationMS: 180,
            networkState: .online
        )
        emitter.recordAuthorAvatarResolved(
            operationID: "op-avatar-1",
            resolutionSource: .verifiedPortrait,
            result: .success,
            cacheHit: .memory,
            durationMS: 2,
            networkState: .online
        )

        #expect(sink.events.map(\.event) == [
            "feed_refresh_completed",
            "source_add_started",
            "source_add_completed",
            "source_add_failed",
            "author_avatar_resolved"
        ])
        #expect(sink.events[0].properties["items_added"] == .int(9))
        #expect(sink.events[0].properties["failed_count"] == .int(1))
        #expect(sink.events[4].properties["avatar_source"] == .string("verified_portrait"))
    }

    @Test func articleImageLoadSamplingSharesConsistentSuccessAndFailureDenominator() {
        let sink = MockReliabilityTelemetrySink()
        let emitter = ReliabilityTelemetryEmitter(
            sink: sink,
            context: sampleContext,
            configuration: ReliabilityTelemetryConfiguration(
                imageSampleRate: 0.5,
                maxEventsPerMinute: 500,
                maxImageEventsPerMinute: 500,
                deliverSynchronously: true
            )
        )

        for idx in 0..<40 {
            let opID = "img-op-\(idx)"
            let failed = idx.isMultiple(of: 4)
            emitter.recordArticleImageLoad(
                operationID: opID,
                surface: .articleInline,
                result: failed ? .failure : .success,
                cacheHit: failed ? .network : .memory,
                errorCategory: failed ? .http4xx : .none,
                durationMS: failed ? 320 : 1,
                networkState: .online
            )
        }

        let completed = sink.events.filter { $0.event == "article_image_load_completed" }
        let completedFailures = completed.filter { $0.properties["result"] == .string("failure") }
        let failedEvents = sink.events.filter { $0.event == "article_image_load_failed" }

        #expect(!completed.isEmpty)
        #expect(completed.count < 40)
        // Because numerator & denominator share the exact same operation_id hash sampling decision,
        // failedEvents count MUST match completedFailures count 1:1.
        #expect(failedEvents.count == completedFailures.count)
        #expect(Set(failedEvents.compactMap { $0.properties["operation_id"]?.stringValue }) ==
                Set(completedFailures.compactMap { $0.properties["operation_id"]?.stringValue }))
    }

    @Test func monotonicTimerProducesNonNegativeElapsedMilliseconds() {
        let start = ContinuousClock.now
        let timer = ReliabilityOperationTimer(operationID: "op-timer-1", startedAt: start)
        let later = start.advanced(by: .milliseconds(275))
        let earlier = start.advanced(by: .milliseconds(-50))

        #expect(timer.elapsedMilliseconds(now: later) == 275)
        #expect(timer.elapsedMilliseconds(now: start) == 0)
        #expect(timer.elapsedMilliseconds(now: earlier) == 0)
    }

    @Test func privacySanitizerStripsForbiddenKeysAndRejectsURLsEmailsTokensAndRawErrors() {
        let sink = MockReliabilityTelemetrySink()
        let emitter = ReliabilityTelemetryEmitter(
            sink: sink,
            context: sampleContext,
            configuration: ReliabilityTelemetryConfiguration(deliverSynchronously: true)
        )

        let syntheticBearer = "Bearer " + ["eyJ", "hbGciOiJIUzI1NiJ9", ".payload.sig"].joined()
        let syntheticKey = ["sk", "live", "fixture12345"].joined(separator: "_")

        emitter.capture(
            .readerLoadFailed,
            operationID: "op-privacy-negative",
            properties: [
                // Forbidden keys MUST be stripped
                "url": .string("https://private.example.com/secret?token=abc123"),
                "canonical_url": .string("https://sspai.com/post/99999?utm_source=private"),
                "title": .string("Confidential Q4 Strategy Memo"),
                "article_body": .string("Full private newsletter body text..."),
                "email": .string("alex@example.com"),
                "sender": .string("ceo@company.com"),
                "highlight_quote": .string("Private highlighted passage"),
                "note_body": .string("My personal annotation note"),
                "folio_prompt": .string("Summarize this private contract"),
                "auth_token": .string(syntheticBearer),
                "raw_error": .string("NSURLErrorDomain -1009 https://secret.internal/api?k=1"),
                "stack_trace": .string("Thread 0 Crashed: 0x0000000104a8c000"),
                // Even inside allowlisted keys, unsafe values MUST be rejected
                "source_type": .string("https://leaked-in-allowlisted-key.example.com/a?x=1"),
                "error_category": .string("user@private.org leaked"),
                "cache_hit": .string(syntheticKey),
                "body_completeness": .string("line1\nline2 stack trace"),
                "network_state": .string(String(repeating: "a", count: 140)),
                // Legitimate controlled property MUST survive
                "result": .string("failure"),
                "duration_ms": .int(95)
            ]
        )

        #expect(sink.events.count == 1)
        let props = sink.events[0].properties

        // Forbidden keys must be absent
        let forbiddenKeys = [
            "url", "canonical_url", "title", "article_body", "email", "sender",
            "highlight_quote", "note_body", "folio_prompt", "auth_token", "raw_error", "stack_trace"
        ]
        for key in forbiddenKeys {
            #expect(props[key] == nil, "Forbidden key '\(key)' must be stripped")
        }

        // Poisoned allowlisted keys must be rejected
        #expect(props["source_type"] == nil)
        #expect(props["error_category"] == nil)
        #expect(props["cache_hit"] == nil)
        #expect(props["body_completeness"] == nil)
        #expect(props["network_state"] == nil)

        // Safe properties remain intact
        #expect(props["result"] == .string("failure"))
        #expect(props["duration_ms"] == .int(95))
        #expect(props["operation_id"] == .string("op-privacy-negative"))

        let diagnostics = emitter.diagnosticsSnapshot()
        #expect(diagnostics.sanitizedForbiddenKeyCount == forbiddenKeys.count)
        #expect(diagnostics.sanitizedForbiddenValueCount == 5)
    }

    @Test func optOutAndRateLimitAndDiagnosticRedactionHold() {
        let sink = MockReliabilityTelemetrySink()
        let emitter = ReliabilityTelemetryEmitter(
            sink: sink,
            context: sampleContext,
            configuration: ReliabilityTelemetryConfiguration(
                isEnabled: false,
                maxEventsPerMinute: 2,
                deliverSynchronously: true
            )
        )

        // Opted-out emitter drops all events
        #expect(emitter.recordReaderOpen(
            operationID: "op-optout-1",
            sourceType: .web,
            cacheHit: .network,
            networkState: .online
        ) == false)
        #expect(sink.events.isEmpty)
        #expect(emitter.diagnosticsSnapshot().droppedForOptOutCount == 1)

        // Re-enable and verify sliding rate cap (maxEventsPerMinute = 2)
        emitter.setEnabled(true)
        let t0 = ContinuousClock.now
        #expect(emitter.capture(.readerOpen, operationID: "r1", properties: [:], now: t0) == true)
        #expect(emitter.capture(.readerOpen, operationID: "r2", properties: [:], now: t0.advanced(by: .seconds(1))) == true)
        #expect(emitter.capture(.readerOpen, operationID: "r3", properties: [:], now: t0.advanced(by: .seconds(2))) == false)
        #expect(emitter.diagnosticsSnapshot().droppedForRateLimitCount == 1)
        // After 61 seconds the sliding window opens again
        #expect(emitter.capture(.readerOpen, operationID: "r4", properties: [:], now: t0.advanced(by: .seconds(61))) == true)

        // Verify diagnostic summary sanitization strips URLs, emails, paths, and addresses
        let watchdog = ReliabilityPrivacySanitizer.sanitizeDiagnosticSummary("Namespace SPRINGBOARD, Code 0x8badf00d watchdog")
        #expect(watchdog == "watchdog_timeout")
        let oom = ReliabilityPrivacySanitizer.sanitizeDiagnosticSummary("Namespace JETSAM, per-process-limit")
        #expect(oom == "jetsam_oom")
        let redacted = ReliabilityPrivacySanitizer.sanitizeDiagnosticSummary(
            "Crash at 0x0000000104a8c000 fetching https://secret.example.com/a?x=1 for alice@example.com in /var/mobile/Containers/Data/Application/sample"
        )
        #expect(!redacted.contains("https://"))
        #expect(!redacted.contains("alice@example.com"))
        #expect(!redacted.contains("0x0000000104a8c000"))
        #expect(!redacted.contains("/var/mobile/Containers"))
    }

    @Test func imageBurstNeverStarvesCoreLifecycleEvents() {
        let sink = MockReliabilityTelemetrySink()
        let emitter = ReliabilityTelemetryEmitter(
            sink: sink,
            context: sampleContext,
            configuration: ReliabilityTelemetryConfiguration(
                imageSampleRate: 1.0,
                maxEventsPerMinute: 10,
                maxImageEventsPerMinute: 3,
                deliverSynchronously: true
            )
        )

        // Saturate the dedicated image bucket far past its 3/min limit
        for idx in 0..<12 {
            emitter.recordArticleImageLoad(
                operationID: "burst-img-\(idx)",
                surface: .discoverCard,
                result: .success,
                cacheHit: .disk,
                durationMS: 4,
                networkState: .online
            )
        }

        // Core lifecycle events MUST still pass untouched in their independent bucket
        let readerOpenEmitted = emitter.recordReaderOpen(
            operationID: "core-reader-1",
            sourceType: .rss,
            cacheHit: .disk,
            networkState: .online
        )
        let readerFailEmitted = emitter.recordReaderLoadFailed(
            operationID: "core-reader-2",
            sourceType: .web,
            bodyCompleteness: .empty,
            errorCategory: .timeout,
            durationMS: 1200,
            networkState: .online
        )
        let sourceFailEmitted = emitter.recordSourceAddFailed(
            operationID: "core-source-1",
            sourceType: .rss,
            errorCategory: .http4xx,
            durationMS: 180,
            networkState: .online
        )

        #expect(readerOpenEmitted == true)
        #expect(readerFailEmitted == true)
        #expect(sourceFailEmitted == true)

        let imageEvents = sink.events.filter { $0.event == "article_image_load_completed" }
        let coreEvents = sink.events.filter {
            $0.event == "reader_open" || $0.event == "reader_load_failed" || $0.event == "source_add_failed"
        }
        #expect(imageEvents.count == 3)
        #expect(coreEvents.count == 3)
        #expect(emitter.diagnosticsSnapshot().droppedForRateLimitCount == 9)
    }

    @Test func closedEnumDiagnosticSummaryAndRequestIDAndUnexpectedContentReplace() {
        let sink = MockReliabilityTelemetrySink()
        let emitter = ReliabilityTelemetryEmitter(
            sink: sink,
            context: sampleContext,
            configuration: ReliabilityTelemetryConfiguration(deliverSynchronously: true)
        )

        // Closed enum: arbitrary raw error strings MUST collapse to redacted_diagnostic (never leak raw text)
        #expect(ReliabilityPrivacySanitizer.sanitizeDiagnosticSummary("CustomInternalServerName: failed parsing customer secret") == "redacted_diagnostic")
        #expect(ReliabilityPrivacySanitizer.sanitizeDiagnosticSummary("HTTP 403 Forbidden from cdnfile") == "http_403")
        #expect(ReliabilityPrivacySanitizer.sanitizeDiagnosticSummary("HTTP 429 rate limit exceeded") == "http_429")

        // Fine-grained HTTP status buckets
        #expect(ReliabilityErrorCategory.fromHTTPStatus(403) == .http403)
        #expect(ReliabilityErrorCategory.fromHTTPStatus(404) == .http404)
        #expect(ReliabilityErrorCategory.fromHTTPStatus(429) == .http429)
        #expect(ReliabilityErrorCategory.httpStatusBucket(for: 403) == "403")

        // Request-ID validation rejects URLs and JWTs, accepts safe opaque Edge IDs
        #expect(ReliabilityPrivacySanitizer.sanitizeRequestID("req_sspai_120244") == "req_sspai_120244")
        #expect(ReliabilityPrivacySanitizer.sanitizeRequestID("https://sspai.com/feed?secret=1") == nil)
        #expect(ReliabilityPrivacySanitizer.sanitizeRequestID("eyJhbGciOiJIUzI1NiJ9.abc.def") == nil)

        // Unexpected content replacement event records blocked downgrade + valid request_id
        let emitted = emitter.recordReaderUnexpectedContentReplace(
            operationID: "op-replace-1",
            sourceType: .rss,
            previousCompleteness: .full,
            newCompleteness: .summaryOnly,
            previousBlockCount: 32,
            newBlockCount: 1,
            contentVersion: 2,
            preservedScrollAnchor: true,
            blockedDowngrade: true,
            networkState: .online,
            requestID: "req_sspai_120244"
        )
        #expect(emitted == true)
        #expect(sink.events.count == 1)
        #expect(sink.events[0].event == "reader_unexpected_content_replace")
        #expect(sink.events[0].properties["blocked_downgrade"] == .bool(true))
        #expect(sink.events[0].properties["request_id"] == .string("req_sspai_120244"))
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)), arguments: [1, 2, 16], [false, true])
    func asyncReadyCallbacksRespectConsentAndDeliverEachStageOnce(producers: Int, uiFirst: Bool) async throws {
        let sink = AsyncTelemetrySink()
        defer { sink.deliveries.continuation.finish() }
        let emitter = ReliabilityTelemetryEmitter(sink: sink, context: sampleContext)

        // Replay the same operation after opt-in. The denied values must neither leak nor consume a stage.
        for enabled in [false, true] {
            emitter.setEnabled(enabled)
            await withTaskGroup(of: Void.self) { group in
                for index in 0..<producers {
                    group.addTask {
                        let startsWithUI = index.isMultiple(of: 2) ? uiFirst : !uiFirst
                        let stages: [ReliabilityReadyStage] = startsWithUI
                            ? [.uiReady, .dataReady] : [.dataReady, .uiReady]
                        for stage in stages {
                            emitter.recordReaderContentReady(
                                operationID: "replayed-read",
                                sourceType: .rss,
                                bodyCompleteness: .full,
                                readyStage: stage,
                                cacheHit: .disk,
                                durationMS: enabled ? 42 : 999,
                                blockCount: 12,
                                networkState: .online
                            )
                        }
                    }
                }
            }
        }

        // The next main-actor submission marks the end of the burst without polling or a synchronous drain.
        emitter.recordReaderOpen(operationID: "next-read", sourceType: .rss, cacheHit: .memory, networkState: .online)
        var stages: [String] = []
        for await (event, onMainThread) in sink.deliveries.stream {
            #expect(onMainThread == false)
            if event.event == "reader_open" {
                #expect(event.properties["operation_id"] == .string("next-read"))
                break
            }
            #expect(event.event == "reader_content_ready")
            #expect(event.properties["operation_id"] == .string("replayed-read"))
            #expect(event.properties["duration_ms"] == .int(42))
            stages.append(try #require(event.properties["ready_stage"]?.stringValue))
        }
        #expect(stages.sorted() == ["data_ready", "ui_ready"])
        let diagnostics = emitter.diagnosticsSnapshot()
        #expect(diagnostics.droppedForOptOutCount == producers * 2)
        #expect(diagnostics.droppedForDedupeCount == (producers - 1) * 2)
    }

    @Test func asynchronousCaptureEventuallyEmitsWithoutSynchronousCallerDrain() async {
        let sink = MockReliabilityTelemetrySink()
        let emitter = ReliabilityTelemetryEmitter(
            sink: sink,
            context: sampleContext,
            configuration: ReliabilityTelemetryConfiguration(deliverSynchronously: false)
        )

        #expect(emitter.recordReaderOpen(
            operationID: "op-async-1",
            sourceType: .rss,
            cacheHit: .memory,
            networkState: .online
        ) == true)

        for _ in 0..<100 where sink.events.isEmpty {
            try? await Task.sleep(for: .milliseconds(10))
        }

        #expect(sink.events.map(\.event) == ["reader_open"])
        #expect(sink.events.first?.properties["operation_id"] == .string("op-async-1"))
    }

    @Test func discoverRefreshCompletedRecordsSuccessFailureCancellationAndRespectsPrivacyAndOptOut() {
        let sink = MockReliabilityTelemetrySink()
        let emitter = ReliabilityTelemetryEmitter(
            sink: sink,
            context: sampleContext,
            configuration: ReliabilityTelemetryConfiguration(deliverSynchronously: true)
        )

        #expect(emitter.recordDiscoverRefreshCompleted(
            operationID: "op-discover-success",
            outcome: .success,
            durationMS: 245,
            trigger: "pull_to_refresh",
            isForced: true,
            itemCount: 18,
            errorCategory: .none,
            networkState: .online,
            cacheHit: .network,
            httpStatusBucket: "2xx",
            requestID: "req_discover_001"
        ) == true)

        #expect(emitter.recordDiscoverRefreshCompleted(
            operationID: "op-discover-fail",
            outcome: .failed,
            durationMS: 15_020,
            trigger: "pull_to_refresh",
            isForced: true,
            itemCount: -4,
            errorCategory: .timeout,
            networkState: .online,
            cacheHit: .network,
            httpStatusBucket: "5xx"
        ) == true)

        #expect(emitter.recordDiscoverRefreshCompleted(
            operationID: "op-discover-cancel",
            outcome: .cancelled,
            durationMS: -10,
            trigger: "background_refresh",
            isForced: false,
            itemCount: 0,
            errorCategory: .cancelled,
            networkState: .offline
        ) == true)

        // Privacy check: raw URLs/emails/JWTs in trigger or requestID must be stripped before reaching sink
        #expect(emitter.recordDiscoverRefreshCompleted(
            operationID: "op-discover-pii",
            outcome: .failed,
            durationMS: 80,
            trigger: "https://private.example.com/feed?token=secret&email=alice@example.com",
            isForced: true,
            itemCount: 0,
            errorCategory: .http5xx,
            networkState: .online,
            requestID: "eyJhbGciOiJIUzI1NiJ9.payload.sig"
        ) == true)

        #expect(sink.events.map(\.event) == [
            "discover_refresh_completed",
            "discover_refresh_completed",
            "discover_refresh_completed",
            "discover_refresh_completed"
        ])

        let successProps = sink.events[0].properties
        #expect(successProps["outcome"] == .string("success"))
        #expect(successProps["result"] == .string("success"))
        #expect(successProps["duration_ms"] == .int(245))
        #expect(successProps["trigger"] == .string("pull_to_refresh"))
        #expect(successProps["is_forced"] == .bool(true))
        #expect(successProps["item_count"] == .int(18))
        #expect(successProps["error_category"] == .string("none"))
        #expect(successProps["network_state"] == .string("online"))
        #expect(successProps["http_status_bucket"] == .string("2xx"))
        #expect(successProps["request_id"] == .string("req_discover_001"))

        let failProps = sink.events[1].properties
        #expect(failProps["outcome"] == .string("failed"))
        #expect(failProps["result"] == .string("failure"))
        #expect(failProps["error_category"] == .string("timeout"))
        #expect(failProps["item_count"] == .int(0))

        let cancelProps = sink.events[2].properties
        #expect(cancelProps["outcome"] == .string("cancelled"))
        #expect(cancelProps["result"] == .string("cancelled"))
        #expect(cancelProps["duration_ms"] == .int(0))
        #expect(cancelProps["is_forced"] == .bool(false))
        #expect(cancelProps["network_state"] == .string("offline"))

        let piiProps = sink.events[3].properties
        #expect(piiProps["trigger"] == nil)
        #expect(piiProps["request_id"] == nil)
        #expect(piiProps["outcome"] == .string("failed"))
        #expect(piiProps["error_category"] == .string("http_5xx"))

        // Opt-out must drop discover_refresh_completed completely
        emitter.setEnabled(false)
        #expect(emitter.recordDiscoverRefreshCompleted(
            operationID: "op-discover-optout",
            outcome: .failed,
            durationMS: 100,
            trigger: "pull_to_refresh",
            isForced: true,
            itemCount: 0,
            errorCategory: .offline,
            networkState: .offline
        ) == false)
        #expect(sink.events.count == 4)
        #expect(emitter.diagnosticsSnapshot().droppedForOptOutCount == 1)
    }

    @Test func libraryDuplicateDetectedRecordsPositiveCountsStripsPIIAndRespectsOptOut() {
        let sink = MockReliabilityTelemetrySink()
        let emitter = ReliabilityTelemetryEmitter(
            sink: sink,
            context: sampleContext,
            configuration: ReliabilityTelemetryConfiguration(deliverSynchronously: true)
        )

        // Zero or negative duplicate counts must not emit noisy events
        #expect(emitter.recordLibraryDuplicateDetected(duplicatesRemoved: 0, trigger: "feed_refresh") == false)
        #expect(emitter.recordLibraryDuplicateDetected(duplicatesRemoved: -2, trigger: "feed_refresh") == false)
        #expect(sink.events.isEmpty)

        // Positive duplicate count emits privacy-safe library_duplicate_detected
        #expect(emitter.recordLibraryDuplicateDetected(
            duplicatesRemoved: 3,
            trigger: "feed_refresh",
            itemCount: 42
        ) == true)

        // Unsafe URL/PII in trigger must be rejected by sanitizer while preserving count
        #expect(emitter.recordLibraryDuplicateDetected(
            duplicatesRemoved: 1,
            trigger: "https://secret.example.com/post?user=bob@example.com"
        ) == true)

        #expect(sink.events.map(\.event) == [
            "library_duplicate_detected",
            "library_duplicate_detected"
        ])
        #expect(sink.events[0].properties["duplicates_removed"] == .int(3))
        #expect(sink.events[0].properties["trigger"] == .string("feed_refresh"))
        #expect(sink.events[0].properties["item_count"] == .int(42))

        #expect(sink.events[1].properties["duplicates_removed"] == .int(1))
        #expect(sink.events[1].properties["trigger"] == nil)

        // Opt-out must drop library_duplicate_detected cleanly
        emitter.setEnabled(false)
        #expect(emitter.recordLibraryDuplicateDetected(
            duplicatesRemoved: 4,
            trigger: "cloud_sync"
        ) == false)
        #expect(sink.events.count == 2)
        #expect(emitter.diagnosticsSnapshot().droppedForOptOutCount == 1)
    }
}
