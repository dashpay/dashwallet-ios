//
//  ProfileShieldedAddressReader.swift
//  DashWallet
//
//  Reads what the active identity's DashPay profile says about its shielded
//  address, from a proved document query that throws when it fails
//  (ADR-0117). A failed or unreadable answer is a failed read, never «no
//  address».
//

import Foundation
import SwiftDashSDK

/// The facts one profile document gives: the shielded address it names (only bytes the SDK reads as a
/// shielded address), whether there is a profile, and whether it holds any other field.
struct ProfileShieldedAddressDocument: Equatable {
    let shieldedAddress: Data?
    let profileExists: Bool
    let hasOtherFields: Bool
    /// The shielded-address field holds bytes that are not an address of the network.
    var holdsUnreadableAddress = false
}

enum ProfileShieldedAddressReadFailure: Error, Equatable {
    /// The answer has no documents array, more than one profile, or a shielded field of an unknown shape.
    case malformedAnswer
}

/// The SDK calls a read needs. Read-only: it has no write.
@MainActor
protocol ProfileShieldedAddressCalls: AnyObject {
    /// The default address of the scope's Identity Shielded; nil while the account is not bound in this session.
    func defaultAddress(scope: IdentityShieldedScope) throws -> Data?
    /// Whether the network's DashPay profiles can hold a shielded address.
    func supportsShieldedAddress(scope: IdentityShieldedScope) async throws -> Bool
    /// The proved `documentList` answer for the scope identity's `profile` document.
    func profileDocuments(scope: IdentityShieldedScope) async throws -> [String: Any]
    /// Whether `address` is an address of the scope's Identity Shielded; nil while the account is not bound.
    func isOwn(_ address: Data, scope: IdentityShieldedScope) throws -> Bool?
}

/// Sleeps for the read's time limit; tests bring their own. Only differences of `now` are meaningful.
@MainActor
protocol ProfileShieldedAddressClock: AnyObject {
    var now: Date { get }

    func sleep(seconds: TimeInterval) async
}

@MainActor
final class SystemProfileShieldedAddressClock: ProfileShieldedAddressClock {
    /// A monotonic instant that keeps counting while the device sleeps; a change of the wall clock does not move it.
    var now: Date { Date(timeIntervalSinceReferenceDate: Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e9) }

    /// Sleeps on the continuous clock, which counts while the device sleeps, as `now` does.
    func sleep(seconds: TimeInterval) async {
        try? await Task.sleep(for: .seconds(seconds), clock: .continuous)
    }
}

/// Reads the shielded-address state of the scope identity's profile, in the order of the opening read: the
/// default address (none → not ready), the network's support (no → unsupported), the proved profile query,
/// then the ownership of a named address. Any failure, an unknown ownership answer, or no answer within the
/// time limit is `notKnown`; an answer that arrives after the limit is dropped. It writes no profile; each
/// proved reading is recorded in the device's publish record, so every caller's read records it.
@MainActor
final class ProfileShieldedAddressReader {
    /// How long one read, with its checks, may take.
    static let timeLimit: TimeInterval = 30

    private let calls: ProfileShieldedAddressCalls
    private let record: ProfileShieldedAddressPublishRecord
    private let clock: ProfileShieldedAddressClock

    /// Without a `clock` the limit runs on the system clock.
    init(calls: ProfileShieldedAddressCalls, record: ProfileShieldedAddressPublishRecord,
         clock: ProfileShieldedAddressClock? = nil) {
        self.calls = calls
        self.record = record
        self.clock = clock ?? SystemProfileShieldedAddressClock()
    }

    /// The default address of the scope's Identity Shielded, the one Publish and Replace write; nil when the
    /// wallet cannot name it now.
    func defaultAddress(scope: IdentityShieldedScope) -> Data? {
        try? calls.defaultAddress(scope: scope)
    }

    /// The network's support alone, within the read's time limit; nil when the check fails or times out.
    func supportsShieldedAddress(scope: IdentityShieldedScope) async -> Bool? {
        let deadline = clock.now.addingTimeInterval(Self.timeLimit)
        let supported: Bool? = await withinLimit(deadline: deadline, timedOut: nil, cancelled: nil) {
            do {
                return try await self.calls.supportsShieldedAddress(scope: scope)
            } catch {
                DWLogger.log("PROFILE-SHIELDED support failed kind=\(Self.caseName(error))")
                return nil
            }
        }
        if supported == nil { DWLogger.log("PROFILE-SHIELDED support notKnown") }
        return supported
    }

    func read(scope: IdentityShieldedScope) async -> ProfileShieldedAddressReadResult {
        let started = clock.now
        // Taken before the read's first await: a wipe while it runs leaves its reading unrecorded.
        let ticket = record.ticket(scope)
        DWLogger.log("PROFILE-SHIELDED read started")
        let deadline = started.addingTimeInterval(Self.timeLimit)
        let outcome = await withinLimit(deadline: deadline, timedOut: Outcome.failed("timedOut"),
                                        cancelled: .failed("cancelled")) { await self.readUnbounded(scope: scope) }
        let elapsed = String(format: "%.1f", clock.now.timeIntervalSince(started))
        switch outcome {
        case .answered(let result):
            DWLogger.log("PROFILE-SHIELDED read answered kind=\(Self.kind(result)) elapsed=\(elapsed)s")
            recordReading(result, scope: scope, since: ticket)
            return result
        case .failed(let kind):
            DWLogger.log("PROFILE-SHIELDED read failed kind=\(kind) elapsed=\(elapsed)s")
            return .notKnown
        }
    }

    // MARK: - Internals

    /// The own address → mark and published; another, or a value that is not an address of the network → mark
    /// and not published; none → not published. A result that proves nothing records nothing, and nothing is
    /// recorded once the wallet was wiped since `ticket`.
    private func recordReading(_ result: ProfileShieldedAddressReadResult, scope: IdentityShieldedScope,
                               since ticket: ProfileShieldedAddressPublishRecord.Ticket) {
        switch result {
        case .reading(let reading):
            switch reading.address {
            case .own:
                record.recordMark(scope, since: ticket)
                record.setLastKnownState(.published, scope: scope, since: ticket)
            case .other:
                record.recordMark(scope, since: ticket)
                record.setLastKnownState(.notPublished, scope: scope, since: ticket)
            case .none:
                if reading.holdsUnreadableAddress { record.recordMark(scope, since: ticket) }
                record.setLastKnownState(.notPublished, scope: scope, since: ticket)
            }
        case .unsupported, .notReady, .notKnown:
            break
        }
    }

    private enum Outcome {
        case answered(ProfileShieldedAddressReadResult)
        /// Why the state is not known: the step that failed, never its text.
        case failed(String)
    }

    /// Resumes once: with the work's outcome when it completes before `deadline`, fixed when the read was asked
    /// for; with `timedOut` when the deadline passes first or the outcome completes after it, however late the
    /// timer or the completion got to run; with `cancelled` when the caller is cancelled. The SDK call cannot be
    /// cancelled; a late answer finds its task cancelled, stops at its next step and is dropped.
    private func withinLimit<Value>(deadline: Date, timedOut: Value, cancelled: Value,
                                    _ work: @escaping @MainActor () async -> Value) async -> Value {
        let gate = OnceGate<Value>()
        let worker = Task { @MainActor in await work() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.set(continuation)
                let timer = Task { @MainActor [clock] in
                    let remaining = deadline.timeIntervalSince(clock.now)
                    if remaining > 0 { await clock.sleep(seconds: remaining) }
                    guard !Task.isCancelled else { return }
                    worker.cancel()
                    gate.resume(timedOut)
                }
                Task { @MainActor [clock] in
                    let outcome = await worker.value
                    timer.cancel()
                    gate.resume(clock.now < deadline ? outcome : timedOut)
                }
            }
        } onCancel: {
            worker.cancel()
            gate.resume(cancelled)
        }
    }

    private func readUnbounded(scope: IdentityShieldedScope) async -> Outcome {
        let found: Data?
        do {
            found = try calls.defaultAddress(scope: scope)
        } catch {
            return .failed("defaultAddress \(Self.caseName(error))")
        }
        guard let defaultAddress = found else { return .answered(.notReady) }
        do {
            guard try await calls.supportsShieldedAddress(scope: scope) else { return .answered(.unsupported) }
        } catch {
            return .failed("support \(Self.caseName(error))")
        }
        guard !Task.isCancelled else { return .failed("timedOut") }
        return await readProfile(scope: scope, defaultAddress: defaultAddress)
    }

    /// The proved profile query, then the ownership of the address it names.
    private func readProfile(scope: IdentityShieldedScope, defaultAddress: Data) async -> Outcome {
        let answer: [String: Any]
        do {
            answer = try await calls.profileDocuments(scope: scope)
        } catch {
            return .failed("query \(Self.caseName(error))")
        }
        guard !Task.isCancelled else { return .failed("timedOut") }
        guard let network = Self.network(of: scope) else { return .failed("network") }
        let document: ProfileShieldedAddressDocument
        switch Self.decode(response: answer, network: network) {
        case .success(let decoded): document = decoded
        case .failure(let failure): return .failed("decode \(failure)")
        }
        guard let named = document.shieldedAddress else {
            return .answered(.reading(ShieldedAddressReading(address: .none, profileExists: document.profileExists,
                                                             hasOtherFields: document.hasOtherFields,
                                                             holdsUnreadableAddress: document.holdsUnreadableAddress)))
        }
        let isOwn: Bool?
        do {
            isOwn = try calls.isOwn(named, scope: scope)
        } catch {
            return .failed("ownership \(Self.caseName(error))")
        }
        let address: ShieldedAddressReading.Address
        switch isOwn {
        // Only the account's default address is the identity's published one (AC-02); another address of its own
        // account — a fresh one, possibly handed to a contact — reads as another address, so Replace is offered.
        case .some(true): address = named == defaultAddress ? .own : .other(named)
        case .some(false): address = .other(named)
        case .none: return .failed("ownership unknown")
        }
        let ownAccount = isOwn == true && named != defaultAddress
        return .answered(.reading(ShieldedAddressReading(address: address, profileExists: document.profileExists,
                                                         hasOtherFields: document.hasOtherFields,
                                                         isOwnAccountAddress: ownAccount)))
    }

    /// An error's type and case for a log line, never its text.
    private static func caseName(_ error: Error) -> String {
        "\(type(of: error)).\(AppLogMessage.caseName(of: error) ?? "error")"
    }

    /// The SDK network of `scope`, recorded as `IdentityShieldedScope.networkKey`; nil for any other value.
    nonisolated static func network(of scope: IdentityShieldedScope) -> Network? {
        UInt32(scope.network).flatMap(Network.init(rawValue:))
    }

    private static func kind(_ result: ProfileShieldedAddressReadResult) -> String {
        switch result {
        case .reading(let reading):
            switch reading.address {
            case .none: return reading.profileExists ? "notPublished" : "noProfile"
            case .own: return "published"
            case .other: return "another"
            }
        case .unsupported: return "unsupported"
        case .notReady: return "notReady"
        case .notKnown: return "notKnown"
        }
    }

    /// The profile's fields other than the shielded address, as every DashPay contract version names them (v4
    /// adds `postQuantumPlatformPaymentAddress`, a property of its own in the document).
    nonisolated static let otherFieldNames = [
        "displayName", "publicMessage", "avatarUrl", "avatarHash", "avatarFingerprint", "corePaymentAddress",
        "platformPaymentAddress", "postQuantumPlatformPaymentAddress",
    ]
    nonisolated static let shieldedFieldName = "shieldedAddress"

    /// Decodes a `documentList` answer for the `profile` type queried by `$ownerId`. No documents array, more
    /// than one profile, or a shielded field that is neither base64 text nor an array of bytes is a failed
    /// read. Bytes the SDK does not read as a shielded address of `network` are no address, as the SDK's own
    /// profile reading treats them. Any other field that is set, even to an empty text, counts.
    nonisolated static func decode(
        response: [String: Any], network: Network
    ) -> Result<ProfileShieldedAddressDocument, ProfileShieldedAddressReadFailure> {
        guard let documents = response["documents"] as? [[String: Any]], documents.count <= 1 else {
            return .failure(.malformedAnswer)
        }
        guard let document = documents.first else {
            return .success(ProfileShieldedAddressDocument(shieldedAddress: nil, profileExists: false,
                                                           hasOtherFields: false))
        }
        let hasOtherFields = otherFieldNames.contains { name in
            guard let value = document[name] else { return false }
            return !(value is NSNull)
        }
        let bytes: Data?
        switch document[shieldedFieldName] {
        case nil, is NSNull:
            bytes = nil
        case let text as String:
            guard let decoded = Data(base64Encoded: text) else { return .failure(.malformedAnswer) }
            bytes = decoded
        case let numbers as [NSNumber]:
            let values = numbers.map(byte(of:))
            guard values.allSatisfy({ $0 != nil }) else { return .failure(.malformedAnswer) }
            bytes = Data(values.compactMap { $0 })
        default:
            return .failure(.malformedAnswer)
        }
        // An empty value is no value; anything else that is not an address of the network is unreadable.
        let value = bytes.flatMap { $0.isEmpty ? nil : $0 }
        let address = value.flatMap {
            DashPayProfile.paymentAddressString(kind: .shielded, bytes: $0, network: network) == nil ? nil : $0
        }
        return .success(ProfileShieldedAddressDocument(shieldedAddress: address, profileExists: true,
                                                       hasOtherFields: hasOtherFields,
                                                       holdsUnreadableAddress: value != nil && address == nil))
    }

    /// A number of the answer as a byte: only a finite, exactly integral value in 0...255 that is not a boolean.
    nonisolated static func byte(of number: NSNumber) -> UInt8? {
        guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let value = number.doubleValue
        guard value.isFinite, value.rounded(.towardZero) == value, (0...255).contains(value) else { return nil }
        // A large 64-bit integer can round to an in-range double: the exact integer must agree.
        guard number.int64Value == Int64(value) else { return nil }
        return UInt8(value)
    }
}

/// Resumes a continuation once; a later value is dropped. A value given before the continuation is set (a caller
/// cancelled before it suspended) resumes it as soon as it is set.
private final class OnceGate<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    private var early: Value?
    private var done = false

    func set(_ continuation: CheckedContinuation<Value, Never>) {
        lock.lock()
        if let value = early {
            early = nil
            lock.unlock()
            continuation.resume(returning: value)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func resume(_ value: Value) {
        lock.lock()
        guard !done else {
            lock.unlock()
            return
        }
        done = true
        guard let waiting = continuation else {
            early = value
            lock.unlock()
            return
        }
        continuation = nil
        lock.unlock()
        waiting.resume(returning: value)
    }
}

/// Production calls over the SDK, each resolved at call time. The default address and the ownership check refuse
/// an SDK manager replaced since the scope was set; the support check refuses a wallet other than the scope's;
/// the profile query refuses a running network other than the scope's.
@MainActor
final class SwiftDashSDKProfileShieldedAddressCalls: ProfileShieldedAddressCalls {
    enum CallError: Error {
        case noWallet
        case walletChanged
        case noSDK
        case networkChanged
    }

    static let profileDocumentType = "profile"
    /// Documents the profile query asks for: the profile is unique per owner, so a second document is a malformed
    /// answer the decode refuses.
    static let profileQueryLimit: UInt32 = 2

    private let manager: () -> PlatformWalletManager?
    private let wallet: () -> ManagedPlatformWallet?
    private let sdk: () -> SDK?
    private let network: () -> Network?

    /// The document query: contract id, document type, where clause and limit. Tests record it; without one the
    /// query runs on the host's SDK.
    typealias DocumentQuery = (String, String, String, UInt32) async throws -> [String: Any]

    private let query: DocumentQuery?

    init(manager: @escaping () -> PlatformWalletManager?, wallet: @escaping () -> ManagedPlatformWallet?,
         sdk: @escaping () -> SDK?, network: @escaping () -> Network?, query: DocumentQuery? = nil) {
        self.manager = manager
        self.wallet = wallet
        self.sdk = sdk
        self.network = network
        self.query = query
    }

    func defaultAddress(scope: IdentityShieldedScope) throws -> Data? {
        let current = try SwiftDashSDKIdentityShieldedCalls.checkedManager(manager(), expected: scope.managerInstance)
        return try current.shieldedDefaultAddress(walletId: scope.walletId, account: Self.account(scope))
    }

    func supportsShieldedAddress(scope: IdentityShieldedScope) async throws -> Bool {
        guard let wallet = wallet() else { throw CallError.noWallet }
        guard wallet.walletId == scope.walletId else { throw CallError.walletChanged }
        return try await wallet.dashPayPaymentAddressSupport().shielded
    }

    func profileDocuments(scope: IdentityShieldedScope) async throws -> [String: Any] {
        guard let running = network(), IdentityShieldedScope.networkKey(running) == scope.network else {
            throw CallError.networkChanged
        }
        let contractId = DWDashPayIdentityKeys.dashPayContractId.toBase58String()
        let whereClause = "[[\"$ownerId\",\"==\",\"\(scope.identityId.toBase58String())\"]]"
        let documentType = Self.profileDocumentType
        let limit = Self.profileQueryLimit
        if let query { return try await query(contractId, documentType, whereClause, limit) }
        guard let sdk = sdk() else { throw CallError.noSDK }
        // The query blocks on the network inside the SDK, so it runs off the main actor.
        return try await Task.detached(priority: .userInitiated) {
            try await sdk.documentList(dataContractId: contractId, documentType: documentType,
                                       whereClause: whereClause, limit: limit)
        }.value
    }

    func isOwn(_ address: Data, scope: IdentityShieldedScope) throws -> Bool? {
        let current = try SwiftDashSDKIdentityShieldedCalls.checkedManager(manager(), expected: scope.managerInstance)
        return try current.isOwnShieldedAddress(walletId: scope.walletId, account: Self.account(scope), raw43: address)
    }

    /// Identity Shielded's SDK shielded account.
    private static func account(_ scope: IdentityShieldedScope) -> UInt32 {
        IdentityShieldedAccountStore.accountBase + scope.identityIndex
    }
}

#if DASHPAY
extension ProfileShieldedAddressReader: ProfileShieldedAddressStateReading {}
#endif
