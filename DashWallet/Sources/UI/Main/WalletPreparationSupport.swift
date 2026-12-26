import DashUIKit
import MessageUI
import SwiftUI

@MainActor
final class WalletPreparationSupportViewModel: ObservableObject {
    struct Draft: Identifiable {
        let id = UUID()
        let recipient: String
        let subject: String
        let body: String
        let report: String?
        let useMail: Bool

        var activityItems: [Any] {
            [SupportRecipientActivityItem(email: recipient, subject: subject),
             body + (report.map { "\n\n" + $0 } ?? "")]
        }
    }

    @Published var includeDiagnostics = false
    @Published var draft: Draft?
    @Published var showError = false
    let report: String
    let recipient: String
    private let kind: WalletPreparationFailure.Kind

    init(failure: WalletPreparationFailure, bundle: Bundle = .main) {
        kind = failure.kind
        recipient = bundle.object(forInfoDictionaryKey: "SupportEmail") as? String ?? ""
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        report = failure.diagnosticReport(
            appVersion: "\(version) (\(build))",
            systemVersion: ProcessInfo.processInfo.operatingSystemVersionString)
    }

    /// The sheet's first line: what to do, phrased for the failure at hand.
    var guidance: String {
        if kind == .legacyMigration {
            return String(
                localized: "Do not delete the app. Try moving your wallet again, or contact support if the problem continues.",
                comment: "Wallet preparation › Help: guidance when the wallet could not be moved from the previous app version; deleting the app would lose the wallet.")
        }
        if kind == .keychain {
            return String(
                localized: "Your wallet keys could not be read from this device. Do not delete the app. Try opening your wallet again, or contact support if the problem continues.",
                comment: "Wallet preparation › Help: guidance when the wallet keys could not be read; deleting the app would lose the wallet.")
        }
        return String(
            localized: "Your wallet keys are still stored safely on this device. Try opening your wallet again, or contact support if the problem continues.",
            comment: "Wallet preparation › Help: guidance when the wallet could not be opened but its keys are intact.")
    }

    func prepareDraft() {
        guard !recipient.isEmpty else {
            showError = true
            return
        }
        let subject: String
        let body: String
        if kind == .legacyMigration {
            subject = String(localized: "Dash Wallet — unable to move wallet",
                comment: "Wallet preparation › Help: subject of the email to support, the wallet could not be moved from the old app version. Dash Wallet = the app's name.")
            body = String(localized: "To: \(recipient)\n\nI couldn't move my wallet from the previous version of the app.\n\nWhat happened before the error:\n",
                comment: "Wallet preparation › Help: editable body of the email to support; the user writes below the last line. %@ = the support email address.")
        } else if kind == .keychain {
            subject = String(localized: "Dash Wallet — unable to read wallet keys",
                comment: "Wallet preparation › Help: subject of the email to support when the wallet keys could not be read from the device. Dash Wallet is the app's name.")
            body = String(localized: "To: \(recipient)\n\nI couldn't open my wallet. The app says my wallet keys could not be read.\n\nWhat happened before the error:\n",
                comment: "Wallet preparation › Help: editable body of the email to support; the user writes below the last line. %@ = the support email address.")
        } else {
            subject = String(localized: "Dash Wallet — unable to open wallet",
                comment: "Wallet preparation › Help: subject of the email to support when the wallet could not be opened. Dash Wallet is the app's name.")
            body = String(localized: "To: \(recipient)\n\nI couldn't open my wallet.\n\nWhat happened before the error:\n",
                comment: "Wallet preparation › Help: editable body of the email to support; the user writes below the last line. %@ = the support email address.")
        }
        draft = Draft(
            recipient: recipient,
            subject: subject,
            body: body,
            report: includeDiagnostics ? report : nil,
            useMail: MFMailComposeViewController.canSendMail())
    }

    func finishMail(failed: Bool) {
        draft = nil
        showError = failed
    }
}

/// Deliberately does not use the general support log exporter. Database errors
/// may contain stored values, so this flow shares only the previewed report.
struct WalletPreparationSupportView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var viewModel: WalletPreparationSupportViewModel

    init(failure: WalletPreparationFailure) {
        _viewModel = StateObject(wrappedValue: WalletPreparationSupportViewModel(failure: failure))
    }

    var body: some View {
        VStack(spacing: 0) {
            DashUIKit.NavigationBar(
                central: {
                    Text(String(localized: "Help", comment: "Wallet preparation (shown when the wallet cannot open): button and screen title, a noun: help and contact support."))
                        .dashFont(.subheadMedium)
                        .foregroundColor(.dash.primaryText)
                },
                trailing: { DashUIKit.NavigationBarElement.close.button { dismiss() } })
            Form {
                Section {
                    Text(viewModel.guidance)
                    Text(String(
                        localized: "Never share your recovery phrase or private keys with anyone, including support.",
                        comment: "Wallet preparation › Help: security warning above the button that contacts support."))
                    if !viewModel.recipient.isEmpty {
                        Text(viewModel.recipient).textSelection(.enabled)
                    }
                }
                Section {
                    Toggle(String(localized: "Include diagnostic report",
                        comment: "Wallet preparation › Help: switch label, attach a technical report to the message for support."), isOn: $viewModel.includeDiagnostics)
                    DisclosureGroup(String(localized: "Preview diagnostic report",
                        comment: "Wallet preparation › Help: expandable section label, shows the technical report before it is sent.")) {
                        Text(viewModel.report)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                } footer: {
                    Text(String(
                        localized: "Only the app and system versions, time and error codes. No wallet data, keys or full logs. Nothing is sent automatically.",
                        comment: "Wallet preparation › Help: note under 'Include diagnostic report', what the technical report contains."))
                }
                Section {
                    Button(String(localized: "Contact Support",
                        comment: "Wallet preparation › Help: button, a verb phrase: write a message to the support team.")) { viewModel.prepareDraft() }
                } footer: {
                    Text(String(
                        localized: "Review and send the message in your mail app, or choose a sharing option.",
                        comment: "Wallet preparation › Help: note under the 'Contact Support' button."))
                }
            }
        }
        .background(Color(UIColor.systemGroupedBackground))
        .sheet(item: $viewModel.draft) { draft in
            if draft.useMail {
                WalletPreparationMailView(draft: draft, onFinish: viewModel.finishMail)
            } else {
                ActivityView(activityItems: draft.activityItems)
            }
        }
        .alert(String(localized: "Couldn't prepare the support message",
            comment: "Wallet preparation › Help: alert title when the message for the support team could not be prepared."), isPresented: $viewModel.showError) {
            Button(String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."), role: .cancel) {}
        } message: {
            Text(String(localized: "Try again or copy the support address and write to us from your mail app.",
                comment: "Wallet preparation › Help: alert message under 'Couldn't prepare the support message'."))
        }
    }
}

/// Presentation adapter only; the user controls Send, Save and Cancel.
private struct WalletPreparationMailView: UIViewControllerRepresentable {
    let draft: WalletPreparationSupportViewModel.Draft
    let onFinish: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let composer = MFMailComposeViewController()
        composer.mailComposeDelegate = context.coordinator
        composer.setToRecipients([draft.recipient])
        composer.setSubject(draft.subject)
        composer.setMessageBody(draft.body, isHTML: false)
        if let report = draft.report {
            composer.addAttachmentData(Data(report.utf8), mimeType: "text/plain", fileName: "wallet-diagnostic.txt")
        }
        return composer
    }

    func updateUIViewController(_ uiViewController: MFMailComposeViewController, context: Context) {}

    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        let onFinish: (Bool) -> Void

        init(onFinish: @escaping (Bool) -> Void) { self.onFinish = onFinish }

        func mailComposeController(_ controller: MFMailComposeViewController,
                                   didFinishWith result: MFMailComposeResult, error: Error?) {
            onFinish(result == .failed || error != nil)
        }
    }
}
