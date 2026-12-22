import Foundation
import SwiftDashSDK

/// Answers `dashpay://sign` requests: what a request is, whether it was
/// signed before, and signing, storing and sending it. Holds no state of its
/// own; what must outlive the app is in `AppSignRecordStore`.
@MainActor
final class AppSignService {
    /// What a request turned out to be.
    enum Opening: Equatable {
        /// May be approved, for `context`.
        case review(AppTransitionReview, AppSignContext)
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

    private let platform: any AppSignPlatform
    private let store: AppSignRecordStore
    private let operationGate: DashConnectOperationGate
    private let now: () -> Date
    private let makeExecutor: (@escaping @Sendable (PlatformWrite) async throws -> Void) -> AppConnectWriteExecutor

    init(
        platform: any AppSignPlatform,
        store: AppSignRecordStore = AppSignRecordStore(),
        operationGate: DashConnectOperationGate = .shared,
        now: @escaping () -> Date = Date.init,
        makeExecutor: ((@escaping @Sendable (PlatformWrite) async throws -> Void) -> AppConnectWriteExecutor)? = nil
    ) {
        self.platform = platform
        self.store = store
        self.operationGate = operationGate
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
        guard request.network == platform.network else {
            throw AppConnect.Refusal(.failed, String(
                localized: "This request is for \(request.network.displayName), but your wallet is on \(platform.network.displayName).",
                comment: "DashConnect sign: the placeholders are network names"))
        }
        return request
    }

    /// What the wallet can do with `request`. A request signed before is
    /// found first: its expiry limits signing, not sending again.
    func open(_ request: AppSignUri) async throws -> Opening {
        let hash = AppSignRecord.hash(of: request.transition)
        if let scopeKey = platform.scopeKey(on: request.network),
           let record = try signedBefore(hash, scopeKey: scopeKey) {
            return .signedBefore(record)
        }
        try requireValid(request)

        let context = try await platform.context()
        // No wallet may have been open before that.
        if let record = try signedBefore(hash, scopeKey: context.scopeKey) { return .signedBefore(record) }
        let review = try await reviewed(request)
        guard review.transitionHash == hash else { throw Self.invalid }
        guard review.ownerId == context.identityId else { return .otherIdentity(review.ownerId) }
        return .review(review, context)
    }

    /// The record of a request signed before. A stored one that does not read
    /// refuses the request: it may be a signed copy.
    private func signedBefore(_ hash: Data, scopeKey: String) throws -> AppSignRecord? {
        if let record = store.record(of: hash, scopeKey: scopeKey) { return record }
        guard store.hasUnreadableRecord(of: hash, scopeKey: scopeKey) else { return nil }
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
        return await send(record, scopeKey: context.scopeKey)
    }

    private func sign(
        _ request: AppSignUri, review: AppTransitionReview, context: AppSignContext
    ) async throws -> AppSignRecord {
        // Two sheets, or a double tap: whoever came first signed it.
        if let record = try signedBefore(review.transitionHash, scopeKey: context.scopeKey) { return record }
        try requireValid(request)
        try await requireUnchanged(context)

        do {
            try await platform.authorize()
        } catch {
            PlatformDashConnectDataSource.logAuthorizationFailure(error)
            throw DashConnectPlatformError.isUserCancel(error) ? Interruption.cancelled : Interruption.notAuthorized
        }

        // The prompt can outlast the request, or a switch of the wallet, its
        // network or its identity.
        try await requireUnchanged(context)
        try requireValid(request)
        let signed: SignedAppTransition
        do {
            signed = try await platform.sign(request.transition, keyId: review.signingKey.id)
        } catch AppTransitionError.keyChanged {
            throw Interruption.changed
        } catch AppTransitionError.signingFailed {
            Self.logger.error("🔗 DASHCONNECT :: sign request: the key did not sign")
            throw Interruption.notSigned
        } catch let error as AppTransitionError {
            throw refusal(of: error)
        }
        // A wipe does not wait for the signature: nothing is stored for a
        // wallet that is gone.
        try await requireUnchanged(context)
        let record = AppSignRecord(
            transitionHash: review.transitionHash, transactionId: signed.transactionId,
            identityId: review.ownerId, network: request.network.rawValue, signedAt: now(),
            signedTransition: signed.signedBytes, state: .signed)
        guard store.insert(record, scopeKey: context.scopeKey, now: now()) else { throw Interruption.notStored }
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

    private func requireUnchanged(_ context: AppSignContext) async throws {
        guard try await platform.context() == context else { throw Interruption.changed }
    }

    // MARK: - Sending

    /// Sends the stored bytes of `record`, for the first time or again, and
    /// keeps what came of it. Never signs.
    func send(_ record: AppSignRecord, scopeKey: String) async -> AppTransitionOutcome {
        var mayHaveBeenSent = false
        // Before the bytes are handed over: a kill in between must leave a
        // record that says a copy may be out.
        let marked = store.update(record.transitionHash, scopeKey: scopeKey) { stored in
            guard stored.state != .confirmed else { return stored }
            mayHaveBeenSent = stored.mayHaveBeenSent
            var stored = stored
            stored.state = .sent
            stored.mayHaveBeenSent = true
            stored.attempt += 1
            return stored
        }
        guard let marked else { return record.mayHaveBeenSent ? .pending : .notSent }
        guard marked.state != .confirmed, let bytes = marked.signedTransition else { return .confirmed }

        let (platform, store, attempt) = (platform, store, marked.attempt)
        let isResend = mayHaveBeenSent
        let answer = Answer()
        // The answer is stored where it arrives, so one that comes after the
        // wait for it ended still counts.
        let executor = makeExecutor { _ in
            let outcome = try await platform.submit(bytes, mayHaveBeenSent: isResend, scopeKey: scopeKey)
                .considering(mayHaveBeenSent: isResend)
            await MainActor.run {
                let kept = store.update(record.transitionHash, scopeKey: scopeKey) {
                    $0.settled(by: outcome, ofAttempt: attempt)
                }
                // An earlier send of the same bytes may have been confirmed
                // while this one waited.
                answer.outcome = kept?.state == .confirmed ? .confirmed : outcome
                // The user is not kept waiting for it.
                if outcome == .confirmed { Task { await platform.refresh(identity: record.identityId) } }
            }
        }
        _ = await executor.run(.sendSigned(transitionHash: record.transitionHash))
        // Without an answer (an error, or the wait timed out) a copy may be out.
        return answer.outcome ?? .pending
    }

    @MainActor
    private final class Answer {
        var outcome: AppTransitionOutcome?
    }

    /// Sends a request that was signed before again.
    func resume(_ request: AppSignUri, record: AppSignRecord) async throws -> AppTransitionOutcome {
        _ = try await platform.context()
        guard let scopeKey = platform.scopeKey(on: request.network) else { throw Interruption.changed }
        return await send(record, scopeKey: scopeKey)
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
