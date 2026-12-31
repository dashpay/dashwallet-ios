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

    /// Posted for the root controller to tell the user about a missed request.
    @objc static let requestWasMissedNotification = Notification.Name("DWDashConnectRequestWasMissed")

    /// Whether a request is on screen, or may open once the wallet is unlocked.
    var hasRequestWaitingOrOpen: Bool {
        if isLocked() || !held.isEmpty || isConnecting { return true }
        return QRScanResultRouter.mainTabbar().flatMap(AppSignHostingController.open(on:)) != nil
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
    /// A request did not open, and the user is not told yet.
    @objc private(set) var hasMissedOne = false
    private let isLocked: @MainActor () -> Bool
    private let openNow: @MainActor (_ uri: String, _ scanned: Bool) -> Void
    private let refuse: @MainActor () -> Bool

    /// The closures are for tests. `refuse` tells the user, where the request
    /// that has the screen shows, that another one was not taken; false when no
    /// request has it.
    init(
        isLocked: @escaping @MainActor () -> Bool = QRScanResultRouter.isWalletLocked,
        openNow: @escaping @MainActor (String, Bool) -> Void = { uri, scanned in
            QRScanResultRouter.mainTabbar()?.openDashConnect(uri, scanned: scanned)
        },
        refuse: @escaping @MainActor () -> Bool = {
            QRScanResultRouter.mainTabbar()?.refusesAnotherDashConnectRequest() ?? false
        }
    ) {
        self.isLocked = isLocked
        self.openNow = openNow
        self.refuse = refuse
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

    /// Keeps a link that came while another entry already waits for the unlock.
    @objc(holdLink:)
    func hold(link: URL) {
        guard let uri = DashConnectDeepLink.uri(from: link) else { return }
        held.append((uri, false))
    }

    @objc var isHolding: Bool { !held.isEmpty }

    /// Opens the request that waited for the unlock first, and tells the user
    /// that any other was not taken. With `hasOpenedOne` a request that came
    /// before these opens now, so none of them does. With `isPaying` a payment
    /// that waited too opens now and keeps the screen: the user is told that
    /// these did not open (`presentMissedNotice`). With `scansOnly` an
    /// invitation shows now, over which a link does not open.
    @objc(openHeldUnlessPaying:afterRequest:scansOnly:)
    func openHeld(unlessPaying isPaying: Bool = false, after hasOpenedOne: Bool = false, scansOnly: Bool = false) {
        let requests = held
        held = []
        guard !isPaying, !SendInFlight.isActive else {
            hasMissedOne = hasMissedOne || !requests.isEmpty
            return
        }
        let first = hasOpenedOne ? nil : requests.first { $0.scanned || !scansOnly }
        if let first { openNow(first.uri, first.scanned) }
        // Not opened in turn: the first one has no sheet yet that would refuse them.
        guard requests.count > (first == nil ? 0 : 1), !refuse() else { return }
        hasMissedOne = true
    }

    /// Remembers that a link was not taken because a payment was being sent.
    @objc(noteMissedLink:)
    func noteMissed(link: URL) {
        guard DashConnectDeepLink.canHandle(link) else { return }
        hasMissedOne = true
    }

    /// Remembers that a request was not taken, and has the user told once the
    /// screen has settled.
    func noteMissedOne() {
        hasMissedOne = true
        NotificationCenter.default.post(name: Self.requestWasMissedNotification, object: nil)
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
    ///
    /// - Parameter previous: what the field held before the edit that made it
    ///   `text`, so that a code being typed stays in it. `nil` for the
    ///   clipboard, which is taken whole.
    static func takesPasted(_ text: String, replacing previous: String?) -> Bool {
        shared.takesPasted(text, replacing: previous)
    }

    /// A field may write what was pasted once more before it shows its cleared
    /// text: the same code right after opens nothing again.
    func takesPasted(_ text: String, replacing previous: String?, now: ContinuousClock.Instant = .now) -> Bool {
        guard let uri = DashConnectDeepLink.uri(from: text), uri.contains("?") else { return false }
        if let previous, Self.insertedCount(from: previous, to: text) <= 1 { return false }
        if let lastPasted, lastPasted.uri == uri, now - lastPasted.at < .seconds(1) { return true }
        lastPasted = (uri, now)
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
