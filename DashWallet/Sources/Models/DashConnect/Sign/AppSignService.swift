import Foundation
import SwiftDashSDK

/// Answers `dashpay://sign` requests: what a request is, whether it was
/// signed before, and signing, storing and sending it. What must outlive the
/// app is in `AppSignRecordStore`.
@MainActor
final class AppSignService {
    /// What a request turned out to be.
    enum Opening: Equatable {
        /// May be approved, for the context, with the identity's keys that
        /// describe the ones it turns off or gives new limits.
        case review(AppTransitionReview, AppSignContext, [UInt32: AppSignIdentityKey])
        /// Another identity of the wallet in the scope has to sign it.
        case otherIdentity(Data, AppSignScope)
        /// The first identity has to sign it, and this wallet, which uses the
        /// second, does not hold it.
        case notInWallet(Data, active: Data)
        /// Signed before, in the scope; only its bytes may be sent, never new
        /// ones.
        case signedBefore(AppSignRecord, AppSignScope)
        /// Signed before in this run of the app, and refused by Platform.
        case refusedBefore(AppTransitionOutcome)
    }

    /// Why an approval did not go on although the request may be good.
    enum Interruption: Error, Equatable {
        /// The wallet, the network, the identity or the signing key is not
        /// the one that was shown.
        case changed
        /// The signed bytes, or that a top-up starts, could not be stored, so
        /// nothing was sent.
        case notStored
        /// The key did not sign.
        case notSigned
        /// The top-up did not reach the identity, with what the user is told.
        case topUpFailed(String)
        /// The top-up may have been sent.
        case topUpUnconfirmed
        /// The user cancelled the PIN prompt.
        case cancelled
        case notAuthorized
    }

    private static let logger = AppLogger(category: "dashconnect.app-sign")
    /// The SDK waits a little over a minute for a result before it says it
    /// does not know.
    private static let sendTimeout: Duration = .seconds(120)

    /// This run of the app.
    private static let currentLaunch = UUID()

    private let platform: any AppSignPlatform
    private let store: AppSignRecordStore
    private let launch: UUID
    private let operationGate: DashConnectOperationGate
    private let now: () -> Date
    private let makeExecutor: (@escaping @Sendable (PlatformWrite) async throws -> Void) -> AppConnectWriteExecutor

    init(
        platform: any AppSignPlatform,
        store: AppSignRecordStore = AppSignRecordStore(),
        operationGate: DashConnectOperationGate = .shared,
        launch: UUID = AppSignService.currentLaunch,
        now: @escaping () -> Date = Date.init,
        makeExecutor: ((@escaping @Sendable (PlatformWrite) async throws -> Void) -> AppConnectWriteExecutor)? = nil
    ) {
        self.platform = platform
        self.store = store
        self.operationGate = operationGate
        self.launch = launch
        self.now = now
        self.makeExecutor = makeExecutor
            ?? { .live(timeout: Self.sendTimeout, log: Self.logger, submit: $0) }
    }

    // MARK: - Reading a request

    /// The URI's own rules, then the network: both before anything is read
    /// from it.
    func parse(_ uri: String, carrier: AppSignCarrier) throws -> AppSignUri {
        let request: AppSignUri
        do {
            request = try DashConnectUri.parseSignRequest(uri, carrier: carrier)
        } catch let error as AppConnectRequestError {
            switch error {
            case .unsupported(let reason):
                Self.logger.info("🔗 DASHCONNECT :: sign request unsupported: \(reason, privacy: .public)")
                throw Self.unsupported
            case .invalid(let reason):
                Self.logger.info("🔗 DASHCONNECT :: sign request invalid: \(reason, privacy: .public)")
                throw Self.invalid
            }
        }
        try Self.requireNetwork(platform.network, for: request)
        return request
    }

    private static func requireNetwork(_ network: DashConnectNetwork, for request: AppSignUri) throws {
        guard request.network == network else {
            throw AppConnect.Refusal(.failed, String(
                localized: "This request is for \(request.network.displayName), but your wallet is on \(network.displayName).",
                comment: "DashConnect › Sign a request: error message. In order: %@ = the network the request is for, %@ = the network the wallet uses, e.g. Testnet"))
        }
    }

    /// What the wallet can do with `request`. A request signed before is
    /// found first, once a wallet is open: its expiry limits signing, not
    /// sending again. Nothing is read from the network before the expiry.
    func open(_ request: AppSignUri) async throws -> Opening {
        let hash = AppSignRecord.hash(of: request.transition)
        let scope = try await platform.openedScope(on: request.network)
        if let answered = try answeredBefore(hash, scope: scope) { return answered }
        try requireValid(request)

        let context = try await platform.context()
        try Self.requireNetwork(context.network, for: request)
        // Another wallet may have been opened in the meantime.
        if let answered = try answeredBefore(hash, scope: context.scope) { return answered }
        guard try await platform.isAvailable() else { throw Self.unsupported }
        let review: AppTransitionReview
        do {
            review = try await reviewed(request)
        } catch AppTransitionError.notHeld(let owner) {
            guard let active = context.identityId else { throw Self.notHeld(owner) }
            return .notInWallet(owner, active: active)
        } catch AppTransitionError.noEligibleKey {
            // The SDK looks for a key only once it knows that the wallet holds
            // the owner. Missing keys are added to the active identity, so
            // another one has to become that first.
            if let owner = platform.owner(of: request.transition), owner != context.identityId {
                return .otherIdentity(owner, context.scope)
            }
            throw refusal(of: .noEligibleKey)
        }
        guard review.transitionHash == hash else { throw Self.invalid }
        guard review.ownerId == context.identityId else { return .otherIdentity(review.ownerId, context.scope) }
        if let limits = AppSignTransitionReader.keyLimits(in: request.transition) {
            return .review(review, context, await keysWithNewLimits(limits, ofIdentity: review.ownerId, scope: context.scope))
        }
        return .review(review, context, try await keysTurnedOff(by: review, scope: context.scope))
    }

    /// The identity's keys, to describe the one that gets `limits`. They are read
    /// from Platform first, as its limits may have been raised on another
    /// device. When that fails, the wallet's own copy still says what the key is
    /// for, which never changes, but not which limits it has now.
    private func keysWithNewLimits(
        _ limits: AppSignKeyLimits, ofIdentity identityId: Data, scope: AppSignScope
    ) async -> [UInt32: AppSignIdentityKey] {
        do {
            try await platform.refresh(identity: identityId, scope: scope)
            return platform.keys(ofIdentity: identityId)
        } catch {
            return platform.keys(ofIdentity: identityId)[limits.keyId].map {
                [limits.keyId: AppSignIdentityKey(
                    purpose: $0.purpose, securityLevel: $0.securityLevel, bounds: $0.bounds, totalBudget: nil, expiresAt: nil)]
            } ?? [:]
        }
    }

    /// The identity's keys, when `review` turns some of them off. They are read
    /// from Platform first: the key may have been added, or its limits raised,
    /// on another device. Without the current details nothing is offered.
    private func keysTurnedOff(
        by review: AppTransitionReview, scope: AppSignScope
    ) async throws -> [UInt32: AppSignIdentityKey] {
        guard case .identityUpdate(let update) = review.summary.kind, !update.disablePublicKeyIds.isEmpty else { return [:] }
        try await platform.refresh(identity: review.ownerId, scope: scope)
        let keys = platform.keys(ofIdentity: review.ownerId)
        guard update.disablePublicKeyIds.allSatisfy({ keys[$0] != nil }) else {
            throw AppTransitionError.readFailed(message: "A key to turn off is not known")
        }
        return keys
    }

    /// Whether the identity that signed `request` is the active one. Another
    /// wallet or chain answers nothing: it can have an identity with the same id.
    func isActive(identity identityId: Data, of request: AppSignUri, scope: AppSignScope) async throws -> Bool {
        let context = try await platform.context()
        try Self.requireNetwork(context.network, for: request)
        guard context.scope == scope else { throw Interruption.changed }
        return context.identityId == identityId
    }

    private func answeredBefore(_ hash: Data, scope: AppSignScope) throws -> Opening? {
        if let record = try signedBefore(hash, scope: scope) { return .signedBefore(record, scope) }
        return store.refusal(of: hash, scope: scope).map(Opening.refusedBefore)
    }

    /// The record of a request signed before. A stored one that does not read
    /// refuses the request: it may be a signed copy.
    private func signedBefore(_ hash: Data, scope: AppSignScope) throws -> AppSignRecord? {
        if let record = store.record(of: hash, scope: scope) { return record }
        guard store.hasUnreadableRecord(of: hash, scope: scope) else { return nil }
        throw AppConnect.Refusal(.pending, String(
            localized: "This wallet signed this request before and cannot read what came of it. Check in the app whether it went through.",
            comment: "DashConnect sign: the stored record of a signed request does not read"))
    }

    private func reviewed(_ request: AppSignUri) async throws -> AppTransitionReview {
        do {
            return try await platform.review(request.transition)
        } catch let error as AppTransitionError {
            switch error {
            case .notHeld, .noEligibleKey: throw error
            case .unsupported, .invalid, .keyChanged, .readFailed, .signingFailed: throw refusal(of: error)
            }
        }
    }

    /// What the identity is short of for a request with `effects`, and the
    /// balances that can top it up; `nil` when it can pay, or when the wallet
    /// cannot tell. Platform has the last word when the request is sent.
    func funding(of effects: AppSignEffects, identity identityId: Data) async -> AppSignFunding? {
        guard let balance = try? await platform.balance(ofIdentity: identityId) else { return nil }
        return await funding(of: effects, balance: balance)
    }

    func funding(of effects: AppSignEffects, balance: UInt64) async -> AppSignFunding? {
        guard let spent = effects.spentCredits, let needed = effects.neededCredits, needed > balance else { return nil }
        let net = AppSignTopUp.netCredits(shortfall: needed - balance, estimatedFee: effects.estimatedFeeCredits)
        return AppSignFunding(
            shortfallCredits: needed - balance, topUpCredits: net, isCertain: spent > balance,
            options: await platform.topUpOptions(netCredits: net))
    }

    func earlierTopUp(for request: AppSignUri, scope: AppSignScope) -> AppSignEarlierTopUp? {
        store.earlierTopUp(for: AppSignRecord.hash(of: request.transition), scope: scope)
    }

    // MARK: - Approving

    /// How the user approves a request: what authenticates it, and the top-up
    /// that comes with it.
    struct Approval: Equatable {
        var authorization: AppSignAuthorization
        var topUp: AppSignTopUp?
        /// The identity got the top-up.
        var onToppedUp: () -> Void = {}
        /// The key signed. What comes after can still stop the approval.
        var onSigned: () -> Void = {}
        /// The signed bytes are stored: from then on the result can be found
        /// without the call that approved it.
        var onStored: () -> Void = {}

        static func == (left: Approval, right: Approval) -> Bool {
            left.authorization == right.authorization && left.topUp == right.topUp
        }
    }

    /// Signs what `review` showed, once the user has authenticated and the
    /// identity has its top-up, stores the signed bytes and sends them.
    func approve(
        _ request: AppSignUri, review: AppTransitionReview, context: AppSignContext, as approval: Approval
    ) async throws -> AppTransitionOutcome {
        let record = try await operationGate.run(for: context.walletIdHex) {
            try await sign(request, review: review, context: context, as: approval)
        }
        approval.onStored()
        return await send(record, scope: context.scope)
    }

    private func sign(
        _ request: AppSignUri, review: AppTransitionReview, context: AppSignContext, as approval: Approval
    ) async throws -> AppSignRecord {
        // Two sheets, or a double tap: whoever came first signed it.
        if let record = try signedBefore(review.transitionHash, scope: context.scope) { return record }
        try requireValid(request)
        try await requireUnchanged(context, for: request)

        do {
            try await platform.authorize(approval.authorization)
        } catch {
            PlatformDashConnectDataSource.logAuthorizationFailure(error)
            throw DashConnectPlatformError.isUserCancel(error) ? Interruption.cancelled : Interruption.notAuthorized
        }

        // The prompt can outlast the request, or a switch of the wallet, its
        // network or its identity.
        try await requireUnchanged(context, for: request)
        try requireValid(request)
        if let topUp = approval.topUp {
            let (hash, scope) = (review.transitionHash, context.scope)
            let earlier = store.earlierTopUp(for: hash, scope: scope)
            guard store.setEarlierTopUp(.unconfirmed, for: hash, scope: scope) else {
                store.setEarlierTopUp(earlier, for: hash, scope: scope)
                throw Interruption.notStored
            }
            switch await platform.topUp(identity: review.ownerId, with: topUp, scope: scope) {
            case .toppedUp:
                // The one before it may still arrive as well.
                store.setEarlierTopUp(earlier == .unconfirmed ? .unconfirmed : .arrived, for: hash, scope: scope)
                approval.onToppedUp()
            case .unconfirmed:
                throw Interruption.topUpUnconfirmed
            case .failed(let message):
                // This one moved nothing; the one before it may still arrive.
                store.setEarlierTopUp(earlier, for: hash, scope: scope)
                throw Interruption.topUpFailed(message)
            }
            // A top-up can take minutes.
            try await requireUnchanged(context, for: request)
            try requireValid(request)
        }
        let signed: SignedAppTransition
        do {
            signed = try await platform.sign(
                request.transition, keyId: review.signingKey.id, reviewedHash: review.transitionHash)
        } catch AppTransitionError.keyChanged {
            throw Interruption.changed
        } catch AppTransitionError.signingFailed {
            Self.logger.error("🔗 DASHCONNECT :: sign request: the key did not sign")
            throw Interruption.notSigned
        } catch let error as AppTransitionError {
            throw refusal(of: error)
        }
        approval.onSigned()
        // A wipe does not wait for the signature: nothing is stored for a
        // wallet that is gone. The SDK reads Platform before it signs, which
        // can outlast the request: its bytes are then dropped.
        try await requireUnchanged(context, for: request)
        try requireValid(request)
        let record = AppSignRecord(
            transitionHash: review.transitionHash, transactionId: signed.transactionId,
            identityId: review.ownerId, network: request.network.rawValue, signedAt: now(),
            signedTransition: signed.signedBytes, state: .signed, neverSentIn: launch)
        guard store.insert(record, scope: context.scope, now: now()) else { throw Interruption.notStored }
        Self.logger.info("🔗 DASHCONNECT :: sign request signed and stored")
        return record
    }

    private func requireValid(_ request: AppSignUri) throws {
        switch request.validity(at: now()) {
        case .valid:
            return
        case .expired:
            throw Self.expired
        case .tooFarAhead:
            throw AppConnect.Refusal(.stale, String(
                localized: "This request is valid for longer than the wallet allows. Check this device's date and time, then ask the app for a new one.",
                comment: "DashConnect sign: the request's expiry is more than an hour ahead"))
        }
    }

    private func requireUnchanged(_ context: AppSignContext, for request: AppSignUri) async throws {
        let active = try await platform.context()
        try Self.requireNetwork(active.network, for: request)
        guard active == context else { throw Interruption.changed }
    }

    // MARK: - Sending

    /// Sends the stored bytes of `record`, for the first time or again, and
    /// keeps what came of it. Never signs.
    func send(_ record: AppSignRecord, scope: AppSignScope) async -> AppTransitionOutcome {
        let (launch, sentAt) = (launch, now())
        var mayHaveBeenSent = false
        // Before the bytes are handed over: a kill in between must leave a
        // record that says a copy may be out.
        let marked = store.update(record.transitionHash, scope: scope) { stored in
            guard stored.state != .confirmed, stored.isSameSignature(as: record) else { return stored }
            mayHaveBeenSent = stored.mayHaveBeenSent(in: launch)
            var stored = stored
            stored.state = .sent
            stored.neverSentIn = nil
            stored.lacksCredits = nil
            stored.sentAt = sentAt
            stored.attempt += 1
            return stored
        }
        // Gone, or not the signature that the caller decided to send.
        guard let marked, marked.state == .confirmed || marked.isSameSignature(as: record) else {
            return self.mayHaveBeenSent(record) ? .pending : .notSent
        }
        guard marked.state != .confirmed, let bytes = marked.signedTransition else { return .confirmed }

        let (platform, store) = (platform, store)
        platform.recordInHistory(bytes, transactionId: marked.transactionId, scope: scope)
        let isResend = mayHaveBeenSent
        let answer = Answer()
        // The answer is stored where it arrives, so one that comes after the
        // wait for it ended still counts.
        let executor = makeExecutor { _ in
            let outcome = try await platform.submit(bytes, mayHaveBeenSent: isResend, scope: scope)
                .considering(mayHaveBeenSent: isResend)
            await MainActor.run {
                store.settle(marked, by: outcome, scope: scope, in: launch)
                // By the record, not this answer: an earlier or later send of
                // the same bytes may have settled it.
                let kept = store.record(of: marked.transitionHash, scope: scope)
                if kept == nil || kept?.isSameSignature(as: marked) == true {
                    platform.settleInHistory(transactionId: marked.transactionId, as: kept?.state ?? .signed)
                }
                answer.outcome = outcome
                // The user is not kept waiting for it.
                if outcome == .confirmed { Task { try? await platform.refresh(identity: record.identityId, scope: scope) } }
            }
        }
        _ = await executor.run(.sendSigned(transitionHash: record.transitionHash))
        switch store.record(of: record.transitionHash, scope: scope)?.state {
        // An earlier send of the same bytes may have been confirmed while this
        // one waited.
        case .confirmed: return .confirmed
        // Without an answer (an error, or the wait timed out) a copy may be out,
        // and so may one of a later send, which this one's answer says nothing of.
        case .sent: return .pending
        case .signed, nil: return answer.outcome ?? .pending
        }
    }

    @MainActor
    private final class Answer {
        var outcome: AppTransitionOutcome?
    }

    /// Whether a copy of `record` may be out, as far as this launch knows.
    func mayHaveBeenSent(_ record: AppSignRecord) -> Bool {
        record.mayHaveBeenSent(in: launch)
    }

    /// Sends a request that was signed before again, for the wallet and chain
    /// `record` was found in and no other: what another one has of the request
    /// says nothing about this one.
    func resume(_ record: AppSignRecord, scope: AppSignScope) async throws -> AppTransitionOutcome {
        guard try await platform.context().scope == scope else { throw Interruption.changed }
        return await send(record, scope: scope)
    }

    // MARK: - Refusals

    static var expired: AppConnect.Refusal {
        AppConnect.Refusal(.stale, String(
            localized: "This request has expired. Go back to the app and try again.",
            comment: "DashConnect sign: the request's expiry has passed"))
    }

    private static var invalid: AppConnect.Refusal {
        AppConnect.Refusal(.invalid, String(
            localized: "The wallet cannot read this request. Ask the app for a new one. If that does not help, update the wallet.",
            comment: "DashConnect sign: a request that breaks the format, or asks for a key or key limits that Dash Platform refuses"))
    }

    private static func notHeld(_ owner: Data) -> AppConnect.Refusal {
        AppConnect.Refusal(.failed, String(
            localized: "This request is for the identity \(owner.toBase58String()), which is not in this wallet.",
            comment: "DashConnect › Sign a request: error message. %@ = the id of an identity") + "\n\n" + String(
            localized: "Open this request in the wallet that holds this identity.",
            comment: "DashConnect sign: a request for an identity that is in none of this wallet's"))
    }

    static var unsupported: AppConnect.Refusal {
        AppConnect.Refusal(.unsupported, String(
            localized: "This wallet cannot sign this kind of request. A newer version of the wallet may be able to.",
            comment: "DashConnect sign: an unknown kind or version of request"))
    }

    /// The refusal the user reads for `error`, or `error` itself when
    /// another try may go through.
    private func refusal(of error: AppTransitionError) -> Error {
        Self.logger.info("🔗 DASHCONNECT :: sign request refused: \(AppConnectWriteExecutor.logDescription(of: error), privacy: .public)")
        switch error {
        case .unsupported:
            return Self.unsupported
        case .invalid:
            return Self.invalid
        case .notHeld(let owner):
            return Self.notHeld(owner)
        case .noEligibleKey:
            return AppConnect.Refusal(.failed, String(
                localized: "This wallet holds no key of your identity that may sign this request.",
                comment: "DashConnect › Sign a request: error message. Key = a cryptographic key of the identity"))
        case .keyChanged, .readFailed, .signingFailed:
            return error
        }
    }
}
