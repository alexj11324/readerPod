import SwiftUI
#if canImport(MessageUI) && canImport(UIKit)
import MessageUI
import UIKit

/// Payload for presenting Apple's native in-app `MFMailComposeViewController`.
public struct MailComposerPayload: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let recipients: [String]
    public let subject: String
    public let body: String

    public init(recipients: [String], subject: String, body: String) {
        self.recipients = recipients
        self.subject = subject
        self.body = body
    }
}

/// Native in-app Mail composer backed by `MessageUI.MFMailComposeViewController`
/// so Feedback and Issue Reporting stay inside ReaderPod instead of bouncing out to Mail.app.
public struct MailComposerSheet: UIViewControllerRepresentable {
    public static var canSendMail: Bool {
        MFMailComposeViewController.canSendMail()
    }

    public let payload: MailComposerPayload
    public let onResult: @MainActor (MFMailComposeResult) -> Void

    @Environment(\.dismiss) private var dismiss

    public init(
        payload: MailComposerPayload,
        onResult: @escaping @MainActor (MFMailComposeResult) -> Void = { _ in }
    ) {
        self.payload = payload
        self.onResult = onResult
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(dismiss: dismiss, onResult: onResult)
    }

    public func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let controller = MFMailComposeViewController()
        controller.mailComposeDelegate = context.coordinator
        controller.setToRecipients(payload.recipients)
        controller.setSubject(payload.subject)
        controller.setMessageBody(payload.body, isHTML: false)
        return controller
    }

    public func updateUIViewController(_ uiViewController: MFMailComposeViewController, context: Context) {}

    @MainActor
    public final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        private let dismiss: DismissAction
        private let onResult: @MainActor (MFMailComposeResult) -> Void

        init(dismiss: DismissAction, onResult: @escaping @MainActor (MFMailComposeResult) -> Void) {
            self.dismiss = dismiss
            self.onResult = onResult
        }

        public nonisolated func mailComposeController(
            _ controller: MFMailComposeViewController,
            didFinishWith result: MFMailComposeResult,
            error: (any Error)?
        ) {
            MainActor.assumeIsolated {
                onResult(result)
                dismiss()
            }
        }
    }
}
#endif
