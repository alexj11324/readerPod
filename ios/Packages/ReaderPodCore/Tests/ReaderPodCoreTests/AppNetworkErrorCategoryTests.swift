import Foundation
import Testing
@testable import ReaderPodCore

@Suite("AppNetworkErrorCategory SSOT Classification & Presentation Matrix")
struct AppNetworkErrorCategoryTests {
    @Test("Cancellation errors always classify as .cancelled with shouldPresentToUser == false")
    func cancellationMatrix() async {
        let cancelErrors: [any Error] = [
            CancellationError(),
            URLError(.cancelled),
            NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        ]

        for error in cancelErrors {
            let onlineCat = AppNetworkErrorCategory.classify(error, isDeviceOffline: false)
            let offlineCat = AppNetworkErrorCategory.classify(error, isDeviceOffline: true)
            #expect(onlineCat == .cancelled)
            #expect(offlineCat == .cancelled)
            #expect(onlineCat.shouldPresentToUser == false)
            #expect(onlineCat.presentation(context: .discover).shouldPresent == false)
        }

        // Cancelled parent task must also classify as .cancelled.
        let task = Task<AppNetworkErrorCategory, Never> {
            withUnsafeCurrentTask { $0?.cancel() }
            return AppNetworkErrorCategory.classify(URLError(.timedOut), isDeviceOffline: false)
        }
        let taskCategory = await task.value
        #expect(taskCategory == .cancelled)
    }

    @Test("Only genuine offline URL errors or transport errors while device is offline classify as .offline")
    func offlineClassificationRules() {
        for offlineCode in [URLError.Code.notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff] {
            let category = AppNetworkErrorCategory.classify(URLError(offlineCode), isDeviceOffline: false)
            #expect(category == .offline)
            #expect(category.systemImage == "wifi.slash")
        }

        // CRITICAL: Raw -1005 (networkConnectionLost) while online MUST NEVER classify as .offline!
        let lostOnline = AppNetworkErrorCategory.classify(URLError(.networkConnectionLost), isDeviceOffline: false)
        #expect(lostOnline == .connectionInterrupted)
        #expect(lostOnline.systemImage == "exclamationmark.icloud")

        // When the device is genuinely offline, transport errors map to .offline.
        let lostOffline = AppNetworkErrorCategory.classify(URLError(.networkConnectionLost), isDeviceOffline: true)
        #expect(lostOffline == .offline)

        let hostOffline = AppNetworkErrorCategory.classify(URLError(.cannotConnectToHost), isDeviceOffline: true)
        #expect(hostOffline == .offline)
    }

    @Test("HTTP 5xx, 401/403, 429, 503 MEMBERSHIP_UNAVAILABLE, timeout, and decode NEVER classify as .offline")
    func nonOfflineErrorsNeverMisclassifyAsOffline() {
        let cases: [(any Error, AppNetworkErrorCategory, String)] = [
            (
                ResilientHTTPClientError.httpStatus(statusCode: 500, body: ""),
                .serverUnavailable(statusCode: 500),
                "exclamationmark.icloud"
            ),
            (
                ResilientHTTPClientError.httpStatus(statusCode: 502, body: ""),
                .serverUnavailable(statusCode: 502),
                "exclamationmark.icloud"
            ),
            (
                ResilientHTTPClientError.httpStatus(statusCode: 503, body: #"{"code":"UPSTREAM_DOWN"}"#),
                .serverUnavailable(statusCode: 503),
                "exclamationmark.icloud"
            ),
            (
                ResilientHTTPClientError.httpStatus(statusCode: 503, body: #"{"code":"MEMBERSHIP_UNAVAILABLE","message":"Try again"}"#),
                .membershipUnavailable(serverMessage: "Try again"),
                "exclamationmark.icloud"
            ),
            (
                ResilientHTTPClientError.httpStatus(statusCode: 504, body: ""),
                .timedOut,
                "clock.badge.exclamationmark"
            ),
            (
                ResilientHTTPClientError.httpStatus(statusCode: 401, body: ""),
                .unauthorized,
                "person.crop.circle.badge.exclamationmark"
            ),
            (
                ReaderPodAPIError.missingAuthToken,
                .unauthorized,
                "person.crop.circle.badge.exclamationmark"
            ),
            (
                ResilientHTTPClientError.httpStatus(statusCode: 429, body: ""),
                .rateLimited(retryAfter: nil),
                "clock.badge.exclamationmark"
            ),
            (
                URLError(.timedOut),
                .timedOut,
                "clock.badge.exclamationmark"
            ),
            (
                ResilientHTTPClientError.decodingFailed("invalid json"),
                .decodeFailed,
                "exclamationmark.icloud"
            ),
            (
                ReaderPodAPIError.decodingFailed("type mismatch"),
                .decodeFailed,
                "exclamationmark.icloud"
            ),
            (
                DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "bad")),
                .decodeFailed,
                "exclamationmark.icloud"
            )
        ]

        for (error, expected, expectedSymbol) in cases {
            let onlineCat = AppNetworkErrorCategory.classify(error, isDeviceOffline: false)
            let offlineCat = AppNetworkErrorCategory.classify(error, isDeviceOffline: true)
            #expect(onlineCat == expected)
            #expect(offlineCat == expected, "Non-transport error \(error) must never become .offline even when isDeviceOffline == true")
            #expect(onlineCat.systemImage == expectedSymbol)
            #expect(onlineCat.systemImage != "wifi.slash")
        }
    }

    @Test("Presentation uses wifi.slash ONLY on .offline and never claims offline for non-offline categories")
    func presentationHonestyAcrossAllContexts() {
        let nonOfflineCategories: [AppNetworkErrorCategory] = [
            .timedOut,
            .unauthorized,
            .membershipUnavailable(serverMessage: nil),
            .rateLimited(retryAfter: 30),
            .serverUnavailable(statusCode: 503),
            .decodeFailed,
            .connectionInterrupted
        ]

        for context in AppNetworkErrorContext.allCases {
            let offlinePres = AppNetworkErrorCategory.offline.presentation(context: context)
            #expect(offlinePres.systemImage == "wifi.slash")
            #expect(offlinePres.shouldPresent)

            for category in nonOfflineCategories {
                let pres = category.presentation(context: context)
                #expect(pres.shouldPresent)
                #expect(pres.systemImage != "wifi.slash")
                #expect(!pres.systemImage.contains("wifi"))
                #expect(!pres.title.lowercased().contains("offline"))
                #expect(!pres.message.lowercased().contains("offline"))
                #expect(!pres.message.lowercased().contains("check your connection"))
                #expect(!pres.cachedNotice.lowercased().contains("offline"))
            }
        }
    }

    @Test("Discover cachedNotice strings remain concise enough for 1-2 lines on 375pt iPhones and Dynamic Type AX1-AX3")
    func discoverCachedNoticesAreConcise() {
        let categories: [AppNetworkErrorCategory] = [
            .offline,
            .timedOut,
            .unauthorized,
            .membershipUnavailable(serverMessage: nil),
            .rateLimited(retryAfter: 30),
            .serverUnavailable(statusCode: 503),
            .decodeFailed,
            .connectionInterrupted
        ]
        for category in categories {
            let notice = category.presentation(context: .discover).cachedNotice
            #expect(!notice.isEmpty, "Expected non-empty Discover cachedNotice for \(category)")
            #expect(
                notice.count <= 40,
                "Discover cachedNotice '\(notice)' (\(notice.count) chars) is too verbose for compact toast display"
            )
        }
    }
}
