import Foundation
import os
import SwiftDashSDK
import SwiftData

/// Shows what an app moves through `dashpay://sign`, and the top-ups that come
/// with it, in the Home history like the wallet's own sends.
@MainActor
enum AppSignHistory {
    /// The rows of the transaction `transactionId`, one for each recipient the
    /// wallet can name. A row that is there already stays as it is.
    static func record(
        _ moves: [AppSignMove], transactionId: Data, walletId: Data, scope: String,
        isOwn: (_ send: CreditSend, _ walletId: Data) -> Bool = AppSignHistory.isOwn, dao: CreditSendActivityDAO = .shared, now: Date = Date()
    ) {
        for (index, move) in moves.enumerated() {
            guard let send = send(for: move) else { continue }
            dao.insert(
                send, operationId: operationId(transactionId, index), walletId: walletId, scope: scope,
                isOwnDestination: isOwn(send, walletId), status: .submitting, sentAt: now)
        }
        guard !moves.isEmpty else { return }
        DWLogger.log("🔗 DASHCONNECT :: sign request recorded in History, recipients: \(moves.count)")
    }

    static func settle(transactionId: Data, as state: AppSignRecord.State, dao: CreditSendActivityDAO = .shared) {
        var index = 0
        while dao.settle(operationId: operationId(transactionId, index), as: settlement(for: state)) { index += 1 }
    }

    /// The top-up of the wallet's own identity from credits, until it is
    /// settled.
    struct TopUp {
        fileprivate let operationId: String

        @MainActor
        func settle(as state: AppSignRecord.State, dao: CreditSendActivityDAO = .shared) {
            dao.settle(operationId: operationId, as: AppSignHistory.settlement(for: state))
        }
    }

    static func beginTopUp(
        of identityId: Data, credits: UInt64, walletId: Data, dao: CreditSendActivityDAO = .shared
    ) -> TopUp? {
        guard let network = SwiftDashSDKHost.shared.runningNetwork else { return nil }
        let topUp = TopUp(operationId: UUID().uuidString)
        dao.insert(
            CreditSend(
                source: .platform, destinationKind: .identity, destination: identityId.toBase58String(),
                amountCredits: credits),
            operationId: topUp.operationId, walletId: walletId, scope: network.persistenceScope,
            isOwnDestination: true, status: .submitting, sentAt: Date())
        return topUp
    }

    nonisolated private static func settlement(for state: AppSignRecord.State) -> CreditSendSettlement {
        switch state {
        case .confirmed: return .sent
        case .sent: return .pending
        case .signed: return .removed
        }
    }

    private static func operationId(_ transactionId: Data, _ index: Int) -> String {
        "dashpay-sign-\(transactionId.hexEncodedString())-\(index)"
    }

    /// Nothing for a shield, whose recipient is encrypted, and for a withdrawal
    /// to the address Platform keeps, which the transition does not name.
    private static func send(for move: AppSignMove) -> CreditSend? {
        switch move.destination {
        case .identity(let id):
            return CreditSend(
                source: .identity, destinationKind: .identity, destination: id.toBase58String(), amountCredits: move.credits)
        case .platformAddress(let address):
            return CreditSend(source: .identity, destinationKind: .platform, destination: address, amountCredits: move.credits)
        case .coreAddress(let address):
            return CreditSend(source: .identity, destinationKind: .core, destination: address, amountCredits: move.credits)
        case .registeredPayout, .shielded:
            return nil
        }
    }

    /// Whether `send` pays the wallet that signed it, which need not be the
    /// active one any more. What cannot be read counts as someone else's.
    static func isOwn(_ send: CreditSend, walletId: Data) -> Bool {
        guard let context = SwiftDashSDKHost.shared.modelContainer?.mainContext else { return false }
        switch send.destinationKind {
        case .platform:
            return SwiftDashSDKWalletSource.isActiveWalletPlatformAddress(send.destination, walletId: walletId, in: context)
        case .core:
            return SwiftDashSDKWalletSource.isActiveWalletCoreAddress(send.destination, walletId: walletId, in: context)
        case .identity:
            guard let identityId = Data.identifier(fromBase58: send.destination) else { return false }
            return PersistentIdentity.fetch(in: context, identityId: identityId)?.wallet?.walletId == walletId
        }
    }
}

/// The Core transactions that topped the identity up for a request, by the
/// wallet that paid. The history shows them as internal transfers, like the
/// top-ups from the other balances.
final class AppSignCoreTopUps {
    static let shared = AppSignCoreTopUps()

    private let defaults: UserDefaults
    private let known = OSAllocatedUnfairLock<[String: Set<Data>]>(initialState: [:])

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private static func key(_ walletIdHex: String) -> String { "dashpaySign.coreTopUps.v1_\(walletIdHex)" }

    private func load(_ walletIdHex: String) -> Set<Data> {
        Set((defaults.array(forKey: Self.key(walletIdHex)) as? [Data]) ?? [])
    }

    func insert(_ txHash: Data, walletIdHex: String) {
        known.withLock { known in
            var hashes = known[walletIdHex] ?? load(walletIdHex)
            hashes.insert(txHash)
            known[walletIdHex] = hashes
            defaults.set(Array(hashes), forKey: Self.key(walletIdHex))
        }
    }

    func contains(_ txHash: Data, walletIdHex: String) -> Bool {
        known.withLock { known in
            if let hashes = known[walletIdHex] { return hashes.contains(txHash) }
            let hashes = load(walletIdHex)
            known[walletIdHex] = hashes
            return hashes.contains(txHash)
        }
    }

    func clearForWallet(walletIdHex: String) {
        known.withLock { known in
            known[walletIdHex] = nil
            defaults.removeObject(forKey: Self.key(walletIdHex))
        }
    }

    /// Finds the asset lock of a top-up that began at `start`: the SDK's call
    /// does not return it.
    @MainActor
    func insertLock(since start: Date, walletId: Data, in container: ModelContainer) {
        let descriptor = FetchDescriptor<PersistentAssetLock>(
            predicate: #Predicate { $0.walletId == walletId && $0.createdAt >= start && ($0.fundingTypeRaw == 1 || $0.fundingTypeRaw == 2) })
        let context = ModelContext(container)
        withExtendedLifetime(context) {
            for lock in (try? context.fetch(descriptor)) ?? [] {
                // The transaction id as it is shown, a colon and the output's number.
                guard let txid = lock.outPointHex.split(separator: ":").first.flatMap({ Data(hex: String($0)) }) else { continue }
                insert(Data(txid.reversed()), walletIdHex: walletId.hexEncodedString())
            }
        }
    }
}

/// Pairs what an app moved to the wallet's own addresses with its arrival, so
/// that the history shows one row for both.
enum AppSignArrivals {
    /// The Platform payments that did not come from one of the wallet's own
    /// `sends`. Each send accounts for one of them.
    static func withoutOwnSends(
        _ payments: [PlatformAddressActivityItem], _ sends: [CreditSendRecord]
    ) -> [PlatformAddressActivityItem] {
        var own = sends.filter { $0.isOwnDestination && $0.send.destinationKind == .platform }
        guard !own.isEmpty else { return payments }
        let arrivals = Set(payments.sorted { $0.date < $1.date }.compactMap { payment -> String? in
            guard let index = own.firstIndex(where: {
                $0.send.destination == CreditSend.canonicalDestination(payment.address, kind: .platform)
                    && Int64(clamping: $0.send.amountDuffs) == payment.amountDuffs && $0.sentAt <= payment.date
            }) else { return nil }
            own.remove(at: index)
            return payment.id
        })
        return payments.filter { !arrivals.contains($0.id) }
    }

    /// `sends` without the withdrawals to an own Core address whose payout is
    /// among `coreTransactions`: that transaction is their row, and reads as
    /// one (`isPayout`) until the next call.
    static func withoutPaidOut(_ sends: [CreditSendRecord], coreTransactions: [Transaction]) -> [CreditSendRecord] {
        var paidOut: [String: Data] = [:]
        for send in sends where send.isOwnDestination && send.send.destinationKind == .core {
            paidOut[send.operationId] = coreTransactions
                .filter { isPayout($0, of: send) && !paidOut.values.contains($0.txHashData) }
                .min { $0.date < $1.date }?.txHashData
        }
        payouts.withLock { $0 = Set(paidOut.values) }
        return sends.filter { paidOut[$0.operationId] == nil }
    }

    private static func isPayout(_ transaction: Transaction, of send: CreditSendRecord) -> Bool {
        transaction.direction == .received && send.sentAt <= transaction.date
            && isPayout(
                addresses: transaction.outputAddresses, duffs: transaction.sdkNetAmount ?? 0, of: send.send)
    }

    /// Core's fee, which the app chose, comes out of what was withdrawn.
    static func isPayout(addresses: [String], duffs: Int64, of send: CreditSend) -> Bool {
        duffs > 0 && addresses.contains(send.destination)
            && UInt64(duffs) <= send.amountDuffs
    }

    /// Whether the transaction pays out a withdrawal an app asked for.
    static func isPayout(_ txHash: Data) -> Bool {
        payouts.withLock { $0.contains(txHash) }
    }

    private static let payouts = OSAllocatedUnfairLock(initialState: Set<Data>())
}
