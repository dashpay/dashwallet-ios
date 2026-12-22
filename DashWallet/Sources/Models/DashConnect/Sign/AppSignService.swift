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
        /// describe the ones it turns off.
        case review(AppTransitionReview, AppSignContext, [UInt32: AppSignIdentityKey])
        /// Another identity of this wallet has to sign it.
        case otherIdentity(Data)
        /// Signed before; only its bytes may be sent, never new ones.
        case signedBefore(AppSignRecord)
    }

    /// Why an approval did not go on although the request may be good.
    enum Interruption: Error, Equatable {
        /// The wallet, the network, the identity or the signing key is not
        /// the one that was shown.
        case changed
        /// The signed bytes could not be stored, so nothing was sent.
        case notStored
        /// The key did not sign.
        case notSigned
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
    /// How requests ended whose record is gone with that, by the hash of
    /// their transition. The answer can come after the wait for it ended.
    private var refusals: [Data: AppTransitionOutcome] = [:]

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
                comment: "DashConnect sign: the placeholders are network names"))
        }
    }

    /// What the wallet can do with `request`. A request signed before is
    /// found first, once a wallet is open: its expiry limits signing, not
    /// sending again. Nothing is read from the network before the expiry.
    func open(_ request: AppSignUri) async throws -> Opening {
        let hash = AppSignRecord.hash(of: request.transition)
        let scope = try await platform.openedScope(on: request.network)
        if let record = try signedBefore(hash, scope: scope) { return .signedBefore(record) }
        try requireValid(request)

        let context = try await platform.context()
        try Self.requireNetwork(context.network, for: request)
        // Another wallet may have been opened in the meantime.
        if let record = try signedBefore(hash, scope: context.scope) { return .signedBefore(record) }
        let review = try await reviewed(request)
        guard review.transitionHash == hash else { throw Self.invalid }
        guard review.ownerId == context.identityId else { return .otherIdentity(review.ownerId) }
        return .review(review, context, try await keysTurnedOff(by: review))
    }

    /// The identity's keys, when `review` turns some of them off. One the
    /// wallet has no details of may be a master key added elsewhere: the
    /// identity is read again, and without its details nothing is offered.
    private func keysTurnedOff(by review: AppTransitionReview) async throws -> [UInt32: AppSignIdentityKey] {
        guard case .identityUpdate(let update) = review.summary.kind, !update.disablePublicKeyIds.isEmpty else { return [:] }
        for isRefreshed in [false, true] {
            if isRefreshed { await platform.refresh(identity: review.ownerId) }
            let keys = platform.keys(ofIdentity: review.ownerId)
            if update.disablePublicKeyIds.allSatisfy({ keys[$0] != nil }) { return keys }
        }
        throw AppTransitionError.readFailed(message: "A key to turn off is not known")
    }

    func isActive(identity identityId: Data) async throws -> Bool {
        try await platform.context().identityId == identityId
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
            throw refusal(of: error)
        }
    }

    // MARK: - Approving

    /// Signs what `review` showed, once the user has authenticated, and
    /// sends it. The signed bytes are stored in between, and `onStored` is
    /// called: from then on the result can be found without this call.
    func approve(
        _ request: AppSignUri, review: AppTransitionReview, context: AppSignContext, onStored: () -> Void = {}
    ) async throws -> AppTransitionOutcome {
        let record = try await operationGate.run(for: context.walletIdHex) {
            try await sign(request, review: review, context: context)
        }
        onStored()
        return await send(record, scope: context.scope)
    }

    private func sign(
        _ request: AppSignUri, review: AppTransitionReview, context: AppSignContext
    ) async throws -> AppSignRecord {
        // Two sheets, or a double tap: whoever came first signed it.
        if let record = try signedBefore(review.transitionHash, scope: context.scope) { return record }
        try requireValid(request)
        try await requireUnchanged(context, for: request)

        do {
            try await platform.authorize()
        } catch {
            PlatformDashConnectDataSource.logAuthorizationFailure(error)
            throw DashConnectPlatformError.isUserCancel(error) ? Interruption.cancelled : Interruption.notAuthorized
        }

        // The prompt can outlast the request, or a switch of the wallet, its
        // network or its identity.
        try await requireUnchanged(context, for: request)
        try requireValid(request)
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
        refusals[record.transitionHash] = nil
        let launch = launch
        var mayHaveBeenSent = false
        // Before the bytes are handed over: a kill in between must leave a
        // record that says a copy may be out.
        let marked = store.update(record.transitionHash, scope: scope) { stored in
            guard stored.state != .confirmed, stored.isSameSignature(as: record) else { return stored }
            mayHaveBeenSent = stored.mayHaveBeenSent(in: launch)
            var stored = stored
            stored.state = .sent
            stored.neverSentIn = nil
            stored.attempt += 1
            return stored
        }
        // Gone, or not the signature that the caller decided to send.
        guard let marked, marked.state == .confirmed || marked.isSameSignature(as: record) else {
            return self.mayHaveBeenSent(record) ? .pending : .notSent
        }
        guard marked.state != .confirmed, let bytes = marked.signedTransition else { return .confirmed }

        let (platform, store) = (platform, store)
        let isResend = mayHaveBeenSent
        let answer = Answer()
        // The answer is stored where it arrives, so one that comes after the
        // wait for it ended still counts.
        let executor = makeExecutor { [weak self] _ in
            let outcome = try await platform.submit(bytes, mayHaveBeenSent: isResend, scope: scope)
                .considering(mayHaveBeenSent: isResend)
            await MainActor.run {
                store.update(record.transitionHash, scope: scope) { stored in
                    let settled = stored.settled(by: outcome, of: marked, in: launch)
                    if settled == nil { self?.refusals[record.transitionHash] = outcome }
                    return settled
                }
                answer.outcome = outcome
                // The user is not kept waiting for it.
                if outcome == .confirmed { Task { await platform.refresh(identity: record.identityId) } }
            }
        }
        _ = await executor.run(.sendSigned(transitionHash: record.transitionHash))
        // An earlier send of the same bytes may have been confirmed while this
        // one waited.
        if store.record(of: record.transitionHash, scope: scope)?.state == .confirmed { return .confirmed }
        // Without an answer (an error, or the wait timed out) a copy may be out.
        return answer.outcome ?? .pending
    }

    @MainActor
    private final class Answer {
        var outcome: AppTransitionOutcome?
    }

    /// Whether a copy of `record` may be out, as far as this launch knows.
    func mayHaveBeenSent(_ record: AppSignRecord) -> Bool {
        record.mayHaveBeenSent(in: launch)
    }

    /// The definite refusal of the last send of `request`, also when it came
    /// after `send` had returned `pending`.
    func refusal(of request: AppSignUri) -> AppTransitionOutcome? {
        refusals[AppSignRecord.hash(of: request.transition)]
    }

    /// Sends a request that was signed before again.
    func resume(_ request: AppSignUri, record: AppSignRecord) async throws -> AppTransitionOutcome {
        _ = try await platform.context()
        guard let scope = platform.scope(on: request.network) else { throw Interruption.changed }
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
            comment: "DashConnect sign: a request that breaks the format"))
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
            return AppConnect.Refusal(.failed, String(
                localized: "This request is for the identity \(owner.toBase58String()), which is not in this wallet.",
                comment: "DashConnect sign: the placeholder is an identity id"))
        case .noEligibleKey:
            return AppConnect.Refusal(.failed, String(
                localized: "This wallet holds no key of your identity that may sign this request.",
                comment: "DashConnect sign"))
        case .keyChanged, .readFailed, .signingFailed:
            return error
        }
    }
}
