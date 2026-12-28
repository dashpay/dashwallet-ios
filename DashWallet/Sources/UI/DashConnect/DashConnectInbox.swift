import UIKit

/// Where a DashConnect code or link goes that cannot open right away, so that
/// none is dropped without a word: one read behind the lock screen waits for
/// the unlock, and one that comes while a payment is being sent is answered
/// once that is over.
@MainActor
@objc(DWDashConnectInbox)
final class DashConnectInbox: NSObject {
    @objc static let shared = DashConnectInbox()

    /// Posted when a request's sheet is gone.
    static let requestDidCloseNotification = Notification.Name("DWDashConnectRequestDidClose")

    /// Whether a request is on screen, or may open once the wallet is unlocked.
    var hasRequestWaitingOrOpen: Bool {
        if isLocked() || !held.isEmpty { return true }
        let presented = QRScanResultRouter.mainTabbar()?.presentedViewController
        return presented is AppSignHostingController || isConnecting
    }

    /// The Connections page asks about a sign-in.
    var isConnecting = false {
        didSet {
            guard oldValue, !isConnecting else { return }
            NotificationCenter.default.post(name: Self.requestDidCloseNotification, object: nil)
        }
    }

    private var held: [(uri: String, scanned: Bool)] = []
    private var lastPasted: (uri: String, at: ContinuousClock.Instant)?
    /// What `takesPasted` was last asked about: the address field's text before the next edit.
    private var lastText = ""
    /// A request did not open, and the user is not told yet.
    @objc private(set) var hasMissedOne = false
    private let isLocked: @MainActor () -> Bool
    private let openNow: @MainActor (_ uri: String, _ scanned: Bool) -> Void

    /// The closures are for tests.
    init(
        isLocked: @escaping @MainActor () -> Bool = QRScanResultRouter.isWalletLocked,
        openNow: @escaping @MainActor (String, Bool) -> Void = { uri, scanned in
            QRScanResultRouter.mainTabbar()?.openDashConnect(uri, scanned: scanned)
        }
    ) {
        self.isLocked = isLocked
        self.openNow = openNow
    }

    /// Opens a code one of the wallet's scanners read, or that was pasted into
    /// an address field. Behind the lock screen it waits, and what covers the
    /// lock screen closes, so that the user can unlock.
    func openScanned(_ uri: String, from presenter: UIViewController?) {
        guard isLocked() else {
            openNow(uri, true)
            return
        }
        DWLogger.log("🔗 DASHCONNECT :: scan waits for unlock")
        held.append((uri, true))
        (presenter?.view.window ?? Self.keyWindow)?.rootViewController?.dismiss(animated: true)
    }

    /// Keeps a link that came while another one already waits for the unlock.
    @objc(holdLink:)
    func hold(link: URL) {
        guard let uri = DashConnectDeepLink.uri(from: link) else { return }
        held.append((uri, false))
    }

    @objc var isHolding: Bool { !held.isEmpty }

    /// Opens what waited for the unlock. The first gets the sheet, which tells
    /// the user about any other. With `isPaying` a payment that waited too
    /// opens now and keeps the screen: the user is told that these did not
    /// open (`presentMissedNotice`).
    @objc(openHeldUnlessPaying:)
    func openHeld(unlessPaying isPaying: Bool = false) {
        let requests = held
        held = []
        guard !isPaying, !SendInFlight.isActive else {
            hasMissedOne = hasMissedOne || !requests.isEmpty
            return
        }
        for request in requests { openNow(request.uri, request.scanned) }
    }

    /// Remembers that a link was not taken because a payment was being sent.
    @objc(noteMissedLink:)
    func noteMissed(link: URL) {
        guard DashConnectDeepLink.canHandle(link) else { return }
        hasMissedOne = true
    }

    /// Says so, over what is on screen. While that still comes or goes nothing
    /// is said, and `hasMissedOne` stays: UIKit would drop the notice.
    @objc(presentMissedNoticeFrom:)
    func presentMissedNotice(from presenter: UIViewController) {
        let top = presenter.topController()
        guard hasMissedOne, !top.isBeingPresented, !top.isBeingDismissed else { return }
        hasMissedOne = false
        let alert = UIAlertController(
            title: nil, message: ConnectionsViewModel.anotherRequestArrivedText, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "OK", comment: ""), style: .cancel))
        top.present(alert, animated: true)
    }

    /// Nothing received before a wipe may be acted on after it.
    @objc func discard() {
        held = []
        hasMissedOne = false
    }

    /// Opens a DashConnect code that was put into an address field. False for
    /// any other text.
    static func takesPasted(_ text: String) -> Bool { shared.takesPasted(text) }

    /// A field may write what was pasted once more before it shows its cleared
    /// text: the same code right after opens nothing again.
    func takesPasted(_ text: String, now: ContinuousClock.Instant = .now) -> Bool {
        let isTyped = Self.insertedCount(from: lastText, to: text) <= 1
        lastText = text
        guard let uri = DashConnectDeepLink.uri(from: text), uri.contains("?") else { return false }
        if let lastPasted, lastPasted.uri == uri, now - lastPasted.at < .seconds(1) {
            lastText = ""
            return true
        }
        // A code being typed stays in the field.
        guard !isTyped else { return false }
        lastPasted = (uri, now)
        lastText = ""
        openScanned(uri, from: nil)
        return true
    }

    /// How many characters the edit from `old` to `new` put in.
    private static func insertedCount(from old: String, to new: String) -> Int {
        let start = zip(old, new).prefix { $0 == $1 }.count
        let (oldRest, newRest) = (old.dropFirst(start), new.dropFirst(start))
        return newRest.count - zip(oldRest.reversed(), newRest.reversed()).prefix { $0 == $1 }.count
    }

    private static var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
    }
}
