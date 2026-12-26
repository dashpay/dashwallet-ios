//
//  Created by tkhp
//  Copyright © 2022 Dash Core Group. All rights reserved.
//
//  Licensed under the MIT License (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//  https://opensource.org/licenses/MIT
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

import Intents
import UIKit
import MessageUI
import SwiftDashSDK

@objc
extension UIViewController {
    /// The tab bar controller somewhere at or under this one, searching
    /// children and then anything presented.
    ///
    /// Downwards, not upwards: a controller shown as a sheet sits outside the
    /// tab bar's hierarchy, so `tabBarController` is nil for it and walking
    /// presenters only finds whoever called `present`. Started from the
    /// window's root this finds the tab bar from anywhere.
    ///
    /// Two private copies of this already exist (`SwapTransactionStatus…`,
    /// `BuyReceive…`); this is the shared one they should collapse into.
    @objc
    func dw_firstTabBarController() -> UITabBarController? {
        if let tabBarController = self as? UITabBarController { return tabBarController }
        for child in children {
            if let tabBarController = child.dw_firstTabBarController() { return tabBarController }
        }
        if let presented = presentedViewController {
            return presented.dw_firstTabBarController()
        }
        return nil
    }

    @objc
    func topController() -> UIViewController {
        if let vc = self as? UITabBarController {
            if let vc = vc.selectedViewController {
                return vc.topController()
            }

            return vc
        } else if let vc = self as? UINavigationController {
            if let vc = vc.visibleViewController {
                return vc.topController()
            }

            return vc
        } else if let vc = presentedViewController {
            // Recurse like the container branches above: stopping one level
            // into the presentation stack made every "present from the top"
            // caller present from a controller that was itself already
            // presenting (e.g. PIN prompt over the receive sheet's confirm
            // sheet), which UIKit silently drops.
            return vc.topController()
        }

        return self
    }

    @objc
    class func deviceSpecificBottomPadding() -> CGFloat {
        if UIDevice.isIpad { // All iPads including ones with home indicator
            return 24.0;
        } else if UIDevice.hasHomeIndicator { // iPhone X-like, XS Max, X
            return 4.0;
        } else if UIDevice.isIphone6Plus { // iPhone 6 Plus-like
            return 20.0;
        } else { // iPhone 5-like, 6-like
            return 16.0;
        }
    }

    @objc func presentSupportEmailController() {
        // Zip the recent SwiftDashSDK log sessions off the main actor
        // first (blocking file I/O), then compose. App logs stay as
        // loose attachments — the support workflow already expects
        // them — while the SDK sessions ride along as one zip. With no
        // SDK session on disk (e.g. first launch after the update that
        // enabled file logging) the zip still carries `summary.txt` when
        // asset locks are tracked; a failed or empty export omits it.
        let network = SwiftDashSDKHost.shared.runningNetwork.map { String(describing: $0) } ?? "unknown"
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let appVersion = "\(short) (\(build))"
        let currentSession = LoggingPreferences.currentSessionDirectory
        let assetLocks = DiagnosticLogExporter.captureAssetLocks()

        Task { [weak self] in
            let sdkLogsZip = await Task.detached(priority: .userInitiated) { () -> URL? in
                try? DiagnosticLogExporter.export(
                    network: network,
                    appVersion: appVersion,
                    currentSession: currentSession,
                    appLogFiles: [],
                    assetLocks: assetLocks)
            }.value
            self?.presentSupportEmailController(sdkLogsZip: sdkLogsZip)
        }
    }

    private func presentSupportEmailController(sdkLogsZip: URL?) {
        let logFiles = DWLogger.sharedInstance().logFiles()

        if MFMailComposeViewController.canSendMail() {
            let mailComposer = MFMailComposeViewController()
            mailComposer.mailComposeDelegate = self as? MFMailComposeViewControllerDelegate

            let email = Bundle.main.infoDictionary?["SupportEmail"] as? String ?? ""
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
            mailComposer.setToRecipients([email])
            mailComposer.setSubject(String(localized: "iOS Dash Wallet: \(version) Reported issue",
                comment: "Subject of the email to support when the user reports a problem. %@ = the app's version number (e.g. 9.1.6)."))

            var totalSize: Int64 = 0
            let maxSize: Int64 = 25 * 1024 * 1024 // 25MB in bytes

            // SDK sessions first — one compressed zip; the app-log
            // loop below fills the remaining attachment budget.
            if let sdkLogsZip, let zipData = try? Data(contentsOf: sdkLogsZip) {
                mailComposer.addAttachmentData(
                    zipData,
                    mimeType: "application/zip",
                    fileName: sdkLogsZip.lastPathComponent)
                totalSize += Int64(zipData.count)
            }

            // Sort log files by modification date, most recent first
            let sortedLogFiles = logFiles.sorted { (url1, url2) -> Bool in
                let date1 = try? url1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                let date2 = try? url2.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                return (date1 ?? .distantPast) > (date2 ?? .distantPast)
            }

            for logFileURL in sortedLogFiles {
                guard let logData = try? Data(contentsOf: logFileURL) else {
                    continue
                }

                // Break if this file would exceed the size limit
                if totalSize + Int64(logData.count) > maxSize {
                    break
                }

                let fileName = logFileURL.lastPathComponent
                let mimeType = fileName.hasSuffix(".gz") ? "application/gzip" : "text/plain"
                mailComposer.addAttachmentData(logData, mimeType: mimeType, fileName: fileName)

                totalSize += Int64(logData.count)
            }

            present(mailComposer, animated: true)
        }
        else {
            // No Apple Mail account configured (common when the customer lives in Gmail), so
            // `MFMailComposeViewController` is unavailable and the logs go out through the share
            // sheet instead. Lead with a mail item carrying the support address and subject:
            // handlers that understand `mailto:` prefill the recipient from it, and the rest at
            // least show the address in the composed body — the previous items were log files
            // only, which is why reports arrived with an empty "To" field.
            let email = Bundle.main.infoDictionary?["SupportEmail"] as? String ?? ""
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
            let subject = String(localized: "iOS Dash Wallet: \(version) Reported issue",
                comment: "Subject of the email to support when the user reports a problem. %@ = the app's version number (e.g. 9.1.6).")

            var activityItems: [Any] = []
            if !email.isEmpty {
                activityItems.append(SupportRecipientActivityItem(email: email, subject: subject))
            }
            activityItems.append(contentsOf: logFiles)
            if let sdkLogsZip {
                activityItems.append(sdkLogsZip)
            }
            dw_presentActivityViewController(activityItems: activityItems)
        }
    }
}

extension UIViewController {
    /// Presents a share sheet, supplying the anchor that iPad requires:
    /// there `UIActivityViewController` is always presented as a popover, and
    /// a popover with neither `sourceView` nor `barButtonItem` throws
    /// `NSInvalidArgumentException` from `presentationTransitionWillBegin` —
    /// a hard crash. iPhone never hits it because the sheet is modal there.
    ///
    /// Callers with a tapped control pass it as `sourceView` (plus its
    /// `bounds` as `sourceRect`). Callers driven from SwiftUI have no UIKit
    /// sender, so the default anchors an arrow-less popover at the centre of
    /// this controller's view.
    func dw_presentActivityViewController(
        activityItems: [Any],
        sourceView: UIView? = nil,
        sourceRect: CGRect? = nil,
        completion: (() -> Void)? = nil,
        dismissal: (() -> Void)? = nil
    ) {
        let activityViewController = UIActivityViewController(
            activityItems: activityItems,
            applicationActivities: nil
        )
        activityViewController.completionWithItemsHandler = { _, _, _, _ in
            dismissal?()
        }

        if let popover = activityViewController.popoverPresentationController {
            let anchor = sourceView ?? view!
            popover.sourceView = anchor

            if let sourceRect {
                popover.sourceRect = sourceRect
            } else {
                popover.sourceRect = CGRect(x: anchor.bounds.midX, y: anchor.bounds.midY, width: 0, height: 0)
                popover.permittedArrowDirections = []
            }
        }

        present(activityViewController, animated: true, completion: completion)
    }
}

/// Carries the support destination into the share sheet used when `MFMailComposeViewController`
/// is unavailable. Recipients travel three ways, because no single one reaches every handler:
/// `activityViewControllerShareRecipients(_:)` for extensions that read recipient metadata, a
/// `mailto:` URL for mail activities that parse it, and plain text for everything else, where the
/// address at least stays visible in the composed message.
final class SupportRecipientActivityItem: NSObject, UIActivityItemSource {
    private let email: String
    private let subject: String

    init(email: String, subject: String) {
        self.email = email
        self.subject = subject
        super.init()
    }

    private var mailtoURL: URL? {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = email
        components.queryItems = [URLQueryItem(name: "subject", value: subject)]
        return components.url
    }

    func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any {
        mailtoURL ?? email
    }

    func activityViewController(
        _ activityViewController: UIActivityViewController,
        itemForActivityType activityType: UIActivity.ActivityType?
    ) -> Any? {
        guard let mailtoURL else { return email }
        return activityType == .mail ? mailtoURL : email
    }

    func activityViewController(
        _ activityViewController: UIActivityViewController,
        subjectForActivityType activityType: UIActivity.ActivityType?
    ) -> String {
        subject
    }

    /// Pre-fills the recipient in handlers that support it. The system calls this on the main
    /// thread while presenting, so it stays a plain value construction.
    func activityViewControllerShareRecipients(
        _ activityViewController: UIActivityViewController
    ) -> [INPerson] {
        let handle = INPersonHandle(value: email, type: .emailAddress)
        return [INPerson(personHandle: handle,
                         nameComponents: nil,
                         displayName: email,
                         image: nil,
                         contactIdentifier: nil,
                         customIdentifier: nil)]
    }
}
