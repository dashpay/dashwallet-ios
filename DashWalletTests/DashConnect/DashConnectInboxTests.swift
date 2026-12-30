import SwiftDashSDK
import XCTest
@testable import dashpay

@MainActor
final class DashConnectInboxTests: XCTestCase {
    private var isLocked = false
    private var opened: [String] = []

    private func inbox() -> DashConnectInbox {
        DashConnectInbox(isLocked: { [unowned self] in isLocked }, openNow: { [unowned self] in opened.append("\($1 ? "scan" : "link") \($0)") })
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

    /// The first link's sheet tells the user about the second.
    func testALaterLinkFollowsTheFirstOne() {
        let inbox = inbox()
        inbox.hold(link: URL(string: AppSignVector.uri)!)
        inbox.hold(link: URL(string: "dash:yP8A3cbdxRtLRduy5mXDsBnJtMzHWs6ZXr")!)
        inbox.openHeld()
        XCTAssertEqual(opened, ["link \(AppSignVector.uri)"])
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
