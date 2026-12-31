import SwiftDashSDK
import XCTest
@testable import dashpay

@MainActor
final class DashConnectInboxTests: XCTestCase {
    private var isLocked = false
    private var opened: [String] = []
    /// Whether a request has the screen, and how often it was told of another.
    private var hasOne = true
    private var refused = 0

    private func inbox() -> DashConnectInbox {
        DashConnectInbox(
            isLocked: { [unowned self] in isLocked }, openNow: { [unowned self] in opened.append("\($1 ? "scan" : "link") \($0)") },
            refuse: { [unowned self] in
                refused += 1
                return hasOne
            })
    }

    func testAScanBehindTheLockScreenOpensAfterTheUnlock() {
        let inbox = inbox()
        isLocked = true
        inbox.openScanned(AppSignVector.uri, from: nil)
        XCTAssertEqual(opened, [])
        isLocked = false
        inbox.openHeld()
        inbox.openHeld()
        XCTAssertEqual(opened, ["scan \(AppSignVector.uri)"])
        inbox.openScanned("dashpay://connect?v=2", from: nil)
        XCTAssertEqual(opened.last, "scan dashpay://connect?v=2")
    }

    func testOnlyADashConnectLinkWaitsHere() {
        let inbox = inbox()
        inbox.hold(link: URL(string: AppSignVector.uri)!)
        inbox.hold(link: URL(string: "dash:yP8A3cbdxRtLRduy5mXDsBnJtMzHWs6ZXr")!)
        inbox.openHeld()
        XCTAssertEqual(opened, ["link \(AppSignVector.uri)"])
        XCTAssertEqual(refused, 0)
    }

    /// Opened in turn, the last sign-in would replace the ones before it, which
    /// are not read yet.
    func testOfSeveralRequestsTheFirstOpensAndTheUserIsToldOfTheOthers() {
        let inbox = inbox()
        func hold() { for number in 1...3 { inbox.hold(link: URL(string: "dashpay://connect?v=\(number)")!) } }
        hold()
        inbox.openHeld()
        XCTAssertEqual(opened, ["link dashpay://connect?v=1"])
        XCTAssertEqual(refused, 1)
        XCTAssertFalse(inbox.hasMissedOne, "the first one says so")

        // The first link is held elsewhere and opened just before these.
        hold()
        inbox.openHeld(after: true)
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(refused, 2)

        // An invitation shows: a link does not open over it, a scan does.
        hold()
        isLocked = true
        inbox.openScanned("dashpay://connect?v=4", from: nil)
        isLocked = false
        inbox.openHeld(scansOnly: true)
        XCTAssertEqual(opened.last, "scan dashpay://connect?v=4")
        XCTAssertEqual(opened.count, 2)
        XCTAssertEqual(refused, 3)

        // The first is over already, such as one that did not read.
        hasOne = false
        hold()
        inbox.openHeld()
        XCTAssertEqual(opened.count, 3)
        XCTAssertTrue(inbox.hasMissedOne, "a notice says so")
    }

    // MARK: - A request to sign over the tab bar

    private func window() throws -> (UIWindow, UITabBarController) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let tabBar = UITabBarController()
        tabBar.viewControllers = [UIViewController()]
        window.rootViewController = tabBar
        window.makeKeyAndVisible()
        return (window, tabBar)
    }

    private func route(on tabBar: UITabBarController) -> AppSignViewModel {
        let viewModel = AppSignViewModel(platform: FakeAppSignPlatform(), now: { AppSignVector.now })
        AppSignHostingController.route(
            AppSignVector.uri, carrier: .link, tabBar: tabBar, makeScreen: { AppSignHostingController(viewModel: viewModel) })
        return viewModel
    }

    /// Also while what covered the tab bar still closes: a sign-in that comes
    /// then would open its page under the sheet.
    func testARequestToSignHasTheScreenFromTheMomentItIsRouted() async throws {
        let (window, tabBar) = try window()
        defer { window.isHidden = true }
        XCTAssertNil(AppSignHostingController.open(on: tabBar))
        let cover = UIViewController()
        await withCheckedContinuation { shown in tabBar.present(cover, animated: false) { shown.resume() } }

        let viewModel = route(on: tabBar)
        let sheet = try XCTUnwrap(AppSignHostingController.open(on: tabBar))
        sheet.refuseAnotherRequest()
        let shown = expectation(for: NSPredicate { _, _ in tabBar.presentedViewController === sheet }, evaluatedWith: nil)
        await fulfillment(of: [shown], timeout: 5)
        XCTAssertTrue(AppSignHostingController.open(on: tabBar) === sheet)
        XCTAssertEqual(viewModel.anotherRequestNote, ConnectionsViewModel.anotherRequestArrivedText)
        await withCheckedContinuation { gone in tabBar.dismiss(animated: false) { gone.resume() } }
        XCTAssertNil(AppSignHostingController.open(on: tabBar))
    }

    /// A payment that waited too keeps the screen; the request is not opened over it later either.
    func testNothingOpensOverAPaymentThatWaitedToo() {
        let inbox = inbox()
        inbox.hold(link: URL(string: AppSignVector.uri)!)
        XCTAssertTrue(inbox.isHolding)
        inbox.openHeld(unlessPaying: true)
        XCTAssertFalse(inbox.isHolding)
        inbox.openHeld()
        XCTAssertEqual(opened, [])
    }

    /// A field writes a pasted code twice before it shows its cleared text.
    func testAPastedCodeOpensOnce() {
        let inbox = inbox()
        let start = ContinuousClock.now
        XCTAssertFalse(inbox.takesPasted("yP8A3cbdxRtLRduy5mXDsBnJtMzHWs6ZXr", replacing: "", now: start))
        XCTAssertTrue(inbox.takesPasted(AppSignVector.uri, replacing: "", now: start))
        XCTAssertTrue(inbox.takesPasted(AppSignVector.uri, replacing: "", now: start + .milliseconds(20)))
        XCTAssertEqual(opened, ["scan \(AppSignVector.uri)"])
        XCTAssertTrue(inbox.takesPasted(AppSignVector.uri, replacing: "", now: start + .seconds(5)))
        XCTAssertEqual(opened.count, 2, "pasted again")
    }

    func testACodeBeingTypedStaysInTheField() {
        let inbox = inbox()
        let code = "dashpay://sign?v=2&n=t"
        for length in 1...code.count {
            XCTAssertFalse(inbox.takesPasted(String(code.prefix(length)), replacing: String(code.prefix(length - 1))), "\(length)")
        }
        XCTAssertFalse(inbox.takesPasted(String(code.dropLast()), replacing: code), "a character deleted")
        XCTAssertEqual(opened, [])
        XCTAssertTrue(inbox.takesPasted(AppSignVector.uri, replacing: code), "pasted over what was typed")
        XCTAssertEqual(opened, ["scan \(AppSignVector.uri)"])
    }

    /// The clipboard is no edit: it opens whatever the field holds.
    func testTheClipboardOpensACodeTheFieldHoldsToo() {
        let inbox = inbox()
        XCTAssertFalse(inbox.takesPasted(AppSignVector.uri, replacing: AppSignVector.uri))
        XCTAssertTrue(inbox.takesPasted(AppSignVector.uri, replacing: nil))
        XCTAssertEqual(opened, ["scan \(AppSignVector.uri)"])
    }

    func testAWipeForgetsWhatWaited() {
        let inbox = inbox()
        inbox.hold(link: URL(string: AppSignVector.uri)!)
        inbox.discard()
        inbox.openHeld()
        XCTAssertEqual(opened, [])
    }

    // MARK: - The keys the wallet adds by itself

    private typealias Upgrader = DWIdentityKeyUpgrader
    private let master = Upgrader.HeldKey(purpose: .authentication, securityLevel: .master, keyType: .ecdsaSecp256k1)
    private let critical = Upgrader.HeldKey(purpose: .authentication, securityLevel: .critical, keyType: .ecdsaSecp256k1)
    private let transfer = Upgrader.HeldKey(purpose: .transfer, securityLevel: .critical, keyType: .ecdsaSecp256k1)
    private let encryption = Upgrader.HeldKey(purpose: .encryption, securityLevel: .medium, keyType: .ecdsaSecp256k1, isLimited: true, isHeld: false)
    private let decryption = Upgrader.HeldKey(purpose: .decryption, securityLevel: .medium, keyType: .ecdsaSecp256k1, isLimited: true)

    func testACompleteIdentityGetsNoKey() {
        XCTAssertEqual(Upgrader.missingKeys(in: [master, critical, transfer, encryption, decryption], lastId: 5), .none)
    }

    func testMissingKeysAreAddedAfterTheLastOne() {
        guard case .add(let keys) = Upgrader.missingKeys(in: [master], lastId: 7) else { return XCTFail("nothing added") }
        XCTAssertEqual(keys.map(\.keyId), [8, 9, 10, 11])
        XCTAssertEqual(keys.map(\.purpose), [.authentication, .transfer, .encryption, .decryption])
        XCTAssertEqual(keys.map(\.securityLevel), [.critical, .critical, .medium, .medium])
        XCTAssertEqual(keys.map { $0.contractBounds == nil }, [true, true, false, false])
    }

    func testAKeyThatCannotSignEveryRequestDoesNotCount() {
        var limited = critical, off = critical, elsewhere = critical
        limited.isLimited = true
        off.isEnabled = false
        elsewhere.isHeld = false
        for unusable in [limited, off, elsewhere] {
            guard case .add(let keys) = Upgrader.missingKeys(in: [master, unusable, transfer, encryption, decryption], lastId: 5) else {
                return XCTFail("nothing added")
            }
            XCTAssertEqual(keys, [.init(keyId: 6, purpose: .authentication, securityLevel: .critical)])
        }
    }

    /// The app built its request on the identity as it is. It may have come, or
    /// been approved, while Platform was read.
    func testKeysAreNotAddedOnceARequestRestsOnTheIdentity() async throws {
        typealias Maintenance = DWIdentityKeyMaintenance
        let missing = Upgrader.missingKeys(in: [master], lastId: 0)
        var isInUse = false
        var added = 0
        func run(_ missing: Upgrader.MissingKeys, credits: UInt64 = 1_000_000_000) async throws -> Maintenance.Outcome {
            try await Maintenance.add(
                missing,
                balance: {
                    isInUse = isInUse || credits == 2_000_000_000
                    return credits
                },
                mayAdd: { !isInUse }, add: { added += $0.count })
        }
        var outcome = try await run(missing, credits: 2_000_000_000)
        XCTAssertEqual(added, 0, "it came during the last read")
        XCTAssertEqual(outcome, .unfinished, "no failure, and looked at again")
        isInUse = false
        outcome = try await run(missing)
        XCTAssertEqual(added, 4)
        XCTAssertEqual(outcome, .unfinished, "the next look confirms them")
        outcome = try await run(missing, credits: 0)
        XCTAssertEqual(added, 4)
        XCTAssertEqual(outcome, .unfinished)
        outcome = try await run(.none)
        XCTAssertEqual(outcome, .settled)
    }

    // MARK: - The PIN

    private final class Prompt: SendAuthenticationPrompting {
        var didAuthenticate = false
        var asked: [String] = []
        func authenticate(usingBiometrics: Bool, spendAmount: UInt64?) async -> AuthenticationService.AuthOutcome {
            asked.append("\(usingBiometrics ? "biometrics" : "PIN") \(spendAmount.map(String.init) ?? "-")")
            return .authenticated(usedBiometrics: usingBiometrics)
        }
    }

    /// Where biometrics are on, a risky request still takes the PIN.
    func testARiskyRequestAsksForThePinAlone() async throws {
        let options = DWGlobalOptions.sharedInstance()
        let saved = options.biometricAuthEnabled
        defer { options.biometricAuthEnabled = saved }
        options.biometricAuthEnabled = true
        let prompt = Prompt()
        let authorizer = DWIdentityAuthorizer(prompt: prompt)
        try await authorizer.authorizeForDashConnect(.pin)
        try await authorizer.authorizeForDashConnect(.payment(duffs: 7))
        XCTAssertEqual(prompt.asked, ["PIN -", "biometrics 7"])
    }

    func testWithoutTheMasterKeyNothingCanBeAdded() {
        XCTAssertEqual(Upgrader.missingKeys(in: [critical], lastId: 1), .cannotAdd)
        var elsewhere = master
        elsewhere.isHeld = false
        XCTAssertEqual(Upgrader.missingKeys(in: [elsewhere], lastId: 0), .cannotAdd)
    }
}
