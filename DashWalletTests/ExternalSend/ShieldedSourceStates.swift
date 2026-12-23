import Combine
@testable import dashpay
import Foundation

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

    private let events = PassthroughSubject<SourceReadability, Never>()
    private var pending: [SourceReadability] = []
    private var connection: AnyCancellable?

    /// Balances in duffs; nil is not read (Shielded unavailable, Identity Shielded unknown).
    init(shieldedDuffs: UInt64? = nil, identityShieldedDuffs: UInt64? = nil) {
        shielded = CurrentValueSubject(Self.shieldedState(shieldedDuffs))
        identityCredits = identityShieldedDuffs.map { $0 * PlatformPaymentIdentityFundingPolicy.creditsPerDuff }
        identityShielded = CurrentValueSubject(identityCredits.map { .available($0) } ?? .unknown)
    }

    /// The events Send subscribes to. As the live publisher, the subscription starts with the current state's
    /// events. Live they land one hop after Send opens, before its load reads anything, which drops them; here they
    /// come at once, with the same effect. Every later event waits for `deliverEvents()`.
    var readability: AnyPublisher<SourceReadability, Never> {
        Deferred { [unowned self] () -> AnyPublisher<SourceReadability, Never> in
            MainActor.assumeIsolated {
                self.connect()
                let opening = self.pending
                self.pending = []
                return opening.publisher.append(self.events).eraseToAnyPublisher()
            }
        }.eraseToAnyPublisher()
    }

    private func connect() {
        guard connection == nil else { return }
        connection = SendAmountViewModel.sourceReadability(
            shielded: shielded.eraseToAnyPublisher(), holds: holds.eraseToAnyPublisher(),
            identityShielded: identityShielded.eraseToAnyPublisher()
        ).sink { [weak self] in self?.pending.append($0) }
    }

    /// Delivers the events the state changes so far implied, in order: the main-queue hop.
    func deliverEvents() {
        let due = pending
        pending = []
        due.forEach { events.send($0) }
    }

    var hasPendingEvents: Bool { !pending.isEmpty }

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
