import Foundation
import SwiftUI

enum AnalyticsConsent {
    // Legacy builds defaulted to opted in. Absence of an objection isn't consent.
    private static let key = "readerpod.telemetry.consent.v1"

    static func isGranted(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: key) as? Bool == true
    }

    static func effective(in defaults: UserDefaults, available: Bool) -> Bool {
        available && isGranted(in: defaults)
    }

    static func update(_ enabled: Bool, in defaults: UserDefaults) {
        defaults.set(enabled, forKey: key)
        defaults.removeObject(forKey: "readerpod.telemetry.opted_out")
    }
}

struct AnalyticsConsentSection: View {
    @State private var enabled = LiveServicesManager.isTelemetryEnabled

    var body: some View {
        Section {
            if LiveServicesManager.isOptionalAnalyticsAvailable {
                Toggle("Share App Analytics", isOn: Binding(
                    get: { enabled },
                    set: { value in
                        LiveServicesManager.setTelemetryEnabled(value)
                        enabled = value
                    }
                ))
                .accessibilityIdentifier("settings.analytics.consent")
            } else {
                LabeledContent("Share App Analytics", value: "Unavailable")
            }
        } header: {
            Text("Privacy")
        } footer: {
            if LiveServicesManager.isOptionalAnalyticsAvailable {
                Text("Share usage, crash and performance data with PostHog to improve ReaderPod. This includes an ID for this app installation. Optional and off by default. You can turn it off at any time.")
            } else {
                Text("Optional usage analytics and crash reporting are unavailable in this version.")
            }
        }
    }
}
