import Combine
@testable import dashpay
import Foundation
import XCTest

/// Shielded's and Identity Shielded's state as the live coordinator holds it, for Send's tests: the balance read
/// (`sourceBalance`) and the readable events (`readability`) both come from these states through the live functions,
/// so a test cannot make Send read one thing and be told another.
///
/// The live publisher delivers its events one main-queue hop after the state changes
/// (`SendAmountViewModel.liveSourceReadability`); here they wait until `deliverEvents()`, which stands in for that
/// hop. A test may hold an event back (the gap before it lands), never send one the state does not imply.
/// A test that needs a source held or readable sets it here: a hand-sent `SourceReadability` or a held flag outside
/// this type is a finding (REVIEW-LEDGER-1716).
@MainActor
final class ShieldedSourceStates {
    private let shielded: CurrentValueSubject<ShieldedBalanceState, Never>
    private let holds = CurrentValueSubject<ShieldedHoldState, Never>(.none)
    private let identityShielded: CurrentValueSubject<IdentityShieldedState, Never>
    /// The identity's shielded account (`IdentityShieldedAccount.accountIndex`).
    let identityAccount: UInt32 = 5
    /// Identity Shielded's credits once its store is read again (the hold end's read).
    private var identityCredits: UInt64?

    /// One subscription to `readability` (one Send): its own live pipeline and the events it has not heard yet.
    private final class Listener {
        let events = PassthroughSubject<SourceReadability, Never>()
        var pending: [SourceReadability] = []
        var opened = false
        var connection: AnyCancellable?
    }

    private var listeners: [Listener] = []

    /// Balances in duffs; nil is not read (Shielded unavailable, Identity Shielded unknown).
    init(shieldedDuffs: UInt64? = nil, identityShieldedDuffs: UInt64? = nil) {
        shielded = CurrentValueSubject(Self.shieldedState(shieldedDuffs))
        identityCredits = identityShieldedDuffs.map { $0 * PlatformPaymentIdentityFundingPolicy.creditsPerDuff }
        identityShielded = CurrentValueSubject(identityCredits.map { .available($0) } ?? .unknown)
    }

    /// The events a Send subscribes to. As the live publisher, each subscription starts with the events of the state
    /// it opens on. Live they land one hop after Send opens, before its load reads anything, which drops them; here
    /// they come at once, with the same effect. Every later event waits for `deliverEvents()`.
    var readability: AnyPublisher<SourceReadability, Never> {
        Deferred { [unowned self] () -> AnyPublisher<SourceReadability, Never> in
            MainActor.assumeIsolated {
                let listener = Listener()
                var opening: [SourceReadability] = []
                listener.connection = SendAmountViewModel.sourceReadability(
                    shielded: self.shielded.eraseToAnyPublisher(), holds: self.holds.eraseToAnyPublisher(),
                    identityShielded: self.identityShielded.eraseToAnyPublisher()
                ).sink { [unowned listener] event in
                    if listener.opened {
                        listener.pending.append(event)
                    } else {
                        opening.append(event)
                    }
                }
                listener.opened = true
                self.listeners.append(listener)
                return opening.publisher.append(listener.events).eraseToAnyPublisher()
            }
        }.eraseToAnyPublisher()
    }

    /// Delivers to every Send the events the state changes since it subscribed implied, in order: the main-queue hop.
    func deliverEvents() {
        for listener in listeners {
            let due = listener.pending
            listener.pending = []
            due.forEach { listener.events.send($0) }
        }
    }

    var hasPendingEvents: Bool { listeners.contains { !$0.pending.isEmpty } }

    /// The live read of `source` (`LiveExternalSendBalances`); nil for a source these states do not hold.
    func read(_ source: SendSource) -> SourceBalanceRead? {
        switch source {
        case .shielded:
            return LiveExternalSendBalances.shieldedRead(holds: holds.value, credits: shielded.value.credits)
        case .identityShielded:
            return LiveExternalSendBalances.identityShieldedRead(
                identityShielded.value, holds: holds.value, account: identityAccount)
        case .core, .platform, .identity:
            return nil
        }
    }

    func setShielded(duffs: UInt64?) {
        shielded.send(Self.shieldedState(duffs))
    }

    /// Identity Shielded's store reads `duffs` (nil: unknown); while it is held, the hold's end shows it.
    func setIdentityShielded(duffs: UInt64?) {
        identityCredits = duffs.map { $0 * PlatformPaymentIdentityFundingPolicy.creditsPerDuff }
        guard !holds.value.isHeld(identityAccount) else { return }
        identityShielded.send(identityCredits.map { .available($0) } ?? .unknown)
    }

    /// A hold of `source` begins after a transfer, as `publishShieldedHolds` publishes it: Identity Shielded's store
    /// turns held in the same turn (`applyIdentityShieldedHold`).
    func startHold(_ source: SendSource) {
        var held = holds.value.held
        held[account(of: source)] = ShieldedBalanceHold(reason: .pending, since: Date(timeIntervalSince1970: 1))
        holds.send(ShieldedHoldState(held: held, shieldedReconciling: false))
        if source == .identityShielded { identityShielded.send(.held(expected: nil)) }
    }

    /// The hold of `source` ends; Identity Shielded stays held until its hold end's read, which this also stands in
    /// for (`IdentityShieldedAccount.setHeld`).
    func endHold(_ source: SendSource) {
        var held = holds.value.held
        held.removeValue(forKey: account(of: source))
        holds.send(ShieldedHoldState(held: held, shieldedReconciling: false))
        if source == .identityShielded { identityShielded.send(identityCredits.map { .available($0) } ?? .unknown) }
    }

    private func account(of source: SendSource) -> UInt32 {
        switch source {
        case .identityShielded: return identityAccount
        case .shielded, .core, .platform, .identity: return 0
        }
    }

    private static func shieldedState(_ duffs: UInt64?) -> ShieldedBalanceState {
        duffs.map { .refreshed($0 * 1000) } ?? .unavailable
    }
}

/// The test type's own rules: each Send hears the state it opens on at once, and every later change only at
/// `deliverEvents()`, in order.
@MainActor
final class ShieldedSourceStatesTests: XCTestCase {
    func testEachSubscriberHearsItsOpeningStateAtOnceAndLaterChangesOnlyWhenDelivered() {
        let states = ShieldedSourceStates(shieldedDuffs: 1_000)
        var first: [SourceReadability] = []
        var second: [SourceReadability] = []
        let firstSubscription = states.readability.sink { first.append($0) }
        let readable = SourceReadability(source: .shielded, isReadable: true)
        let unreadable = SourceReadability(source: .shielded, isReadable: false)
        let identityUnknown = SourceReadability(source: .identityShielded, isReadable: false)
        XCTAssertEqual(first, [readable, identityUnknown])

        states.startHold(.shielded)
        XCTAssertEqual(first.count, 2, "a change waits for deliverEvents()")
        XCTAssertEqual(states.read(.shielded), .held)
        let secondSubscription = states.readability.sink { second.append($0) }
        XCTAssertEqual(second, [unreadable, identityUnknown], "a new Send hears the state it opens on")

        states.deliverEvents()
        XCTAssertEqual(first, [readable, identityUnknown, unreadable])
        XCTAssertEqual(second.count, 2, "nothing changed since it subscribed")

        states.endHold(.shielded)
        states.deliverEvents()
        XCTAssertEqual(first.last, readable)
        XCTAssertEqual(second.last, readable)
        XCTAssertFalse(states.hasPendingEvents)
        firstSubscription.cancel()
        secondSubscription.cancel()
    }
}
