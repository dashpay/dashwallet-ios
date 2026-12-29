//
//  UnfinishedLocksWarningViewModel.swift
//  DashWallet
//
//  Copyright © 2026 Dash Core Group. All rights reserved.
//
//  Licensed under the MIT License (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//  https://opensource.org/licenses/MIT
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

import Combine
import Foundation
import SwiftDashSDK

/// The warning in place of a payment refused beside unfinished asset locks
/// (`UnfinishedLocksRefusal`): each lock the refusal names, what the wallet
/// can do about it, and "Pay anyway", which is there whatever the locks can
/// do, also after a Finish that failed.
///
/// Which locks refuse a payment is the SDK's rule. The rows come from its list
/// in memory; it asked Platform about them right before it refused.
@MainActor
final class UnfinishedLocksWarningViewModel: ObservableObject {
    enum Step: Equatable {
        /// The app is paying with the lock right now: a Finish would run beside it.
        case wait
        /// A resume takes the lock further.
        case finish
        /// Nothing in this wallet takes it further.
        case none
        /// The list could not be read, so nothing is known about the lock.
        case unknown
    }

    struct Row: Equatable, Identifiable {
        let outPoint: AssetLockBuiltOutPoint
        /// nil when the wallet lists the lock as unfinished no longer, or when
        /// the list could not be read (`Step.unknown`).
        let lock: UnfinishedAssetLock?
        let step: Step

        var id: AssetLockBuiltOutPoint { outPoint }
        /// Whether the warning says that the lock is no longer unfinished.
        var saysFinished: Bool { lock == nil && step != .unknown }
    }

    enum Activity: Equatable {
        case finishing(AssetLockBuiltOutPoint)
        case paying
    }

    /// The refused payment and the ways on from it.
    struct Actions {
        /// Resumes a paid registration with this lock; nil where the refused
        /// payment has no registration to resume it in.
        var finishRegistration: ((AssetLockBuiltOutPoint) -> Void)?
        /// Starts the refused payment again as a new payment.
        var payAgain: () -> Void
    }

    let refusal: UnfinishedLocksRefusal
    @Published private(set) var rows: [Row] = []
    /// Before the first read nothing is known about the locks, so nothing is offered.
    @Published private(set) var hasRead = false
    @Published private(set) var activity: Activity?
    @Published private(set) var errorMessage: String?
    /// What a Finish that did not fail established short of a completion.
    @Published private(set) var infoMessage: String?
    /// The locks a Finish of this sheet brought to an end.
    private var finishedHere: Set<AssetLockBuiltOutPoint> = []

    private let source: @MainActor () -> UnfinishedLocksSource?
    private let isRunning: @MainActor (UnfinishedAssetLock) -> Bool
    private let resumer: HeldAssetLockResuming
    private let actions: Actions

    init(
        refusal: UnfinishedLocksRefusal,
        actions: Actions,
        resumer: HeldAssetLockResuming? = nil,
        source: (@MainActor () -> UnfinishedLocksSource?)? = nil,
        isRunning: (@MainActor (UnfinishedAssetLock) -> Bool)? = nil
    ) {
        self.refusal = refusal
        self.actions = actions
        self.resumer = resumer ?? LiveHeldAssetLockResumer()
        // The wallet the payment was refused on: another one holds none of these locks.
        self.source = source ?? {
            SwiftDashSDKHost.shared.wallet.flatMap { $0.walletId == refusal.walletId ? $0 : nil }
        }
        self.isRunning = isRunning ?? Self.isRunningInApp
    }

    // MARK: - Reading

    /// Reads the rows, and again every few seconds while a lock is only to be waited for.
    func watch() async {
        await read()
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            if activity == nil, rows.contains(where: { $0.step == .wait }) { await read() }
        }
    }

    func read() async {
        var listed: [UnfinishedAssetLock]?
        do {
            listed = try await source()?.unfinishedAssetLocks()
        } catch {
            DWLogger.log("UNFINISHED-LOCKS: list not read (\(AppLogMessage.errorSummary(error)))")
        }
        rows = Self.rows(
            for: refusal, listed: listed, isRunning: isRunning,
            canFinishRegistration: actions.finishRegistration != nil)
        hasRead = true
    }

    /// The locks `refusal` names, with what the wallet's list says about them;
    /// `listed` is nil when it could not be read.
    static func rows(
        for refusal: UnfinishedLocksRefusal, listed: [UnfinishedAssetLock]?,
        isRunning: (UnfinishedAssetLock) -> Bool, canFinishRegistration: Bool
    ) -> [Row] {
        refusal.outPoints.map { outPoint in
            guard let listed else { return Row(outPoint: outPoint, lock: nil, step: .unknown) }
            guard let lock = listed.first(where: { $0.outPoint == outPoint }) else {
                return Row(outPoint: outPoint, lock: nil, step: .none)
            }
            if isRunning(lock) { return Row(outPoint: outPoint, lock: lock, step: .wait) }
            switch lock.action {
            case .topUpIdentity:
                return Row(outPoint: outPoint, lock: lock, step: .finish)
            case .registerIdentity(let index):
                // The wallet registers its identity at one slot only.
                let canFinish = canFinishRegistration && index == DWIdentityRegistrationCoordinator.pinnedIdentityIndex
                return Row(outPoint: outPoint, lock: lock, step: canFinish ? .finish : .none)
            case .registrationSlotTaken, .loadIdentity, .assignRecipient:
                return Row(outPoint: outPoint, lock: lock, step: .none)
            }
        }
    }

    /// A resume that claimed the lock, or a registration or top-up of the same
    /// identity that is still running: the SDK lists their locks too.
    private static func isRunningInApp(_ lock: UnfinishedAssetLock) -> Bool {
        if ShieldedAssetLocksInFlight.shared.contains(
            .init(txidWire: lock.outPoint.txid, vout: lock.outPoint.vout), drainOperation: nil) { return true }
        switch lock.action {
        case .registerIdentity:
            return DWIdentityRegistrationCoordinator.shared.isAttemptActive
        // top-up not announced: a case of UnfinishedAssetLock.Action, not a payment.
        case .topUpIdentity(let identityId):
            guard let wallet = SwiftDashSDKHost.shared.wallet,
                  let network = SwiftDashSDKHost.shared.runningNetwork else { return false }
            return IdentityTopUpsInFlight.shared.contains(
                .init(walletId: wallet.walletId, network: network, identityId: identityId))
        case .registrationSlotTaken, .loadIdentity, .assignRecipient:
            return false
        }
    }

    // MARK: - Finish

    /// Finishes the row's lock: a top-up through the wallet's recovery (PIN, in-flight registry, stores), a
    /// registration by handing its outpoint to the registration.
    func finish(_ row: Row) async {
        guard activity == nil, row.step == .finish, let lock = row.lock else { return }
        errorMessage = nil
        infoMessage = nil
        if case .registerIdentity = lock.action {
            actions.finishRegistration?(row.outPoint)
            return
        }
        activity = .finishing(row.outPoint)
        do {
            let outcome = try await resumer.resume(HeldAssetLock(
                fundingTypeRaw: Int(lock.fundingType.rawValue), txidWire: row.outPoint.txid, vout: row.outPoint.vout))
            DWLogger.log("UNFINISHED-LOCKS: finish outcome=\(outcome)")
            if outcome == .completed { finishedHere.insert(row.outPoint) }
            if case .info(let text) = SendLockHeldViewModel.result(for: outcome) { infoMessage = text }
        } catch DWIdentityAuthorizer.AuthError.cancelled {
            DWLogger.log("UNFINISHED-LOCKS: finish cancelled")
        } catch AssetLockRecoveryService.RecoveryError.inProgress(let message) {
            errorMessage = message
        } catch {
            DWLogger.log("UNFINISHED-LOCKS: finish failed (\(AppLogMessage.errorSummary(error)))")
            errorMessage = SendLockHeldViewModel.isFinal(error)
                ? SendLockHeldViewModel.refusedText : SendLockHeldViewModel.failedText
        }
        await read()
        activity = nil
    }

    // MARK: - Pay anyway

    /// One tap agrees to every lock the refusal named and starts the payment again. A stop pays nothing: the rows are
    /// read again, so the next tap is about what the sheet shows then.
    func payAnyway() async {
        guard activity == nil, hasRead else { return }
        errorMessage = nil
        infoMessage = nil
        activity = .paying
        let shownAsFinished = Set(rows.filter(\.saysFinished).map(\.outPoint))
        do {
            guard let source = source() else { throw WalletChanged() }
            try await UnfinishedLocksAcknowledgement.acknowledge(
                refusal.outPoints, shownAsFinished: shownAsFinished, on: source)
        } catch {
            DWLogger.log("UNFINISHED-LOCKS: pay anyway stopped (\(AppLogMessage.errorSummary(error)))")
            errorMessage = Self.stopText(for: error)
            await read()
            activity = nil
            return
        }
        DWLogger.log("UNFINISHED-LOCKS: pay anyway, locks=\(refusal.outPoints.count)")
        activity = nil
        actions.payAgain()
    }

    /// The wallet the payment was refused on is not the running one any more.
    private struct WalletChanged: Error {}

    private static func stopText(for error: Error) -> String {
        if let used = error as? UnfinishedLocksAcknowledgement.EarlierPaymentUsed {
            return used.localizedDescription
        }
        return String(
            localized: "Nothing was paid. Try again in a moment.",
            comment: "Unfinished earlier payment warning: error after 'Pay anyway' when the wallet could not start the new payment.")
    }

    // MARK: - Words

    /// What is known about all the named locks together.
    private enum Standing {
        case unfinished
        case finishedHere
        case mayHaveGoneThrough
    }

    private var standing: Standing {
        guard hasRead, !rows.isEmpty, rows.allSatisfy(\.saysFinished) else { return .unfinished }
        return rows.allSatisfy { finishedHere.contains($0.outPoint) } ? .finishedHere : .mayHaveGoneThrough
    }

    /// Every named lock is finished, so nothing is left to wait for or to finish.
    var allFinished: Bool { standing != .unfinished }

    var title: String {
        let one = refusal.outPoints.count == 1
        switch (refusal.payment, standing) {
        case (.topUp, .unfinished):
            return one
                ? String(localized: "An earlier top-up is unfinished",
                         comment: "Unfinished earlier payment warning: title, one earlier payment of credits to an identity was paid but has not arrived. Top-up = adding credits.")
                : String(localized: "Earlier top-ups are unfinished",
                         comment: "Unfinished earlier payment warning: title, several earlier payments of credits to an identity were paid but have not arrived. Top-up = adding credits.")
        case (.registration, .unfinished):
            return one
                ? String(localized: "An earlier registration payment is unfinished",
                         comment: "Unfinished earlier payment warning: title, one earlier payment for registering an identity was made but the registration has not finished.")
                : String(localized: "Earlier registration payments are unfinished",
                         comment: "Unfinished earlier payment warning: title, several earlier payments for registering an identity were made but the registration has not finished.")
        case (.topUp, .mayHaveGoneThrough):
            return one
                ? String(localized: "An earlier top-up may have gone through",
                         comment: "Unfinished earlier payment warning: title, one earlier payment of credits to an identity is no longer unfinished. Top-up = adding credits.")
                : String(localized: "Earlier top-ups may have gone through",
                         comment: "Unfinished earlier payment warning: title, several earlier payments of credits to an identity are no longer unfinished. Top-up = adding credits.")
        case (.registration, .mayHaveGoneThrough), (.registration, .finishedHere):
            return one
                ? String(localized: "An earlier registration payment may have gone through",
                         comment: "Unfinished earlier payment warning: title, one earlier payment for registering an identity is no longer unfinished.")
                : String(localized: "Earlier registration payments may have gone through",
                         comment: "Unfinished earlier payment warning: title, several earlier payments for registering an identity are no longer unfinished.")
        case (.topUp, .finishedHere):
            return one
                ? String(localized: "The earlier top-up is finished",
                         comment: "Unfinished earlier payment warning: title after the user finished the one earlier payment of credits to an identity. Top-up = adding credits.")
                : String(localized: "The earlier top-ups are finished",
                         comment: "Unfinished earlier payment warning: title after the user finished all the earlier payments of credits to an identity. Top-up = adding credits.")
        }
    }

    var consequence: String {
        switch standing {
        case .unfinished:
            return String(
                localized: "This payment was not sent. The earlier one may still go through, and then a new one pays a second time.",
                comment: "Unfinished earlier payment warning: text under the title. 'The earlier one' = the earlier payment that is not finished.")
        case .mayHaveGoneThrough:
            return String(
                localized: "This payment was not sent. If the earlier one went through, a new one pays a second time.",
                comment: "Unfinished earlier payment warning: text under the title when the earlier payment is no longer unfinished.")
        case .finishedHere:
            return String(
                localized: "This payment was not sent. The earlier one went through, so a new one is paid on top of it.",
                comment: "Unfinished earlier payment warning: text under the title after the user finished the earlier payment.")
        }
    }

    func amountDuffs(of row: Row) -> Int64? {
        row.lock.flatMap { Int64(exactly: $0.amountDuffs) }
    }

    /// What the lock paid for.
    func purpose(of row: Row) -> String? {
        guard let lock = row.lock else { return nil }
        switch lock.action {
        case .registerIdentity, .registrationSlotTaken:
            return String(localized: "Registration of your identity",
                          comment: "Unfinished earlier payment warning: what an earlier payment was for: registering the user's identity on Dash Platform.")
        // top-up not announced: a case of UnfinishedAssetLock.Action, not a payment.
        case .topUpIdentity(let identityId) where lock.fundingType == .identityTopUpNotBound:
            let identity = Self.shortened(identityId.toBase58String())
            return String(localized: "Top-up of identity \(identity)",
                          comment: "Unfinished earlier payment warning: what an earlier payment was for: adding credits to someone else's identity. %@ = the shortened id of that identity.")
        case .topUpIdentity, .loadIdentity, .assignRecipient:
            return String(localized: "Top-up of your identity",
                          comment: "Unfinished earlier payment warning: what an earlier payment was for: adding credits to the user's own identity.")
        }
    }

    /// Where the lock stands, then what can be done about it when there is no Finish.
    func status(of row: Row) -> String {
        guard let lock = row.lock else {
            if row.step == .unknown {
                return String(localized: "Its state could not be read. It may still go through.",
                              comment: "Unfinished earlier payment warning: status of an earlier payment when the wallet could not read it.")
            }
            if finishedHere.contains(row.outPoint) {
                return String(localized: "Finished", comment: "Unfinished earlier payment warning: status of an earlier payment the user has just finished. Past participle.")
            }
            return String(localized: "No longer unfinished: it may have gone through. Check your identity before you pay again.",
                          comment: "Unfinished earlier payment warning: status of an earlier payment the wallet no longer lists as unfinished.")
        }
        let status = Self.text(for: lock.status)
        switch row.step {
        case .finish, .unknown:
            return status
        case .wait:
            return SendOutcomeText.joined(title: status, message: String(
                localized: "The wallet is finishing it right now.",
                comment: "Unfinished earlier payment warning: second sentence of an earlier payment's status while the wallet itself is finishing it."))
        case .none:
            return SendOutcomeText.joined(title: status, message: String(
                localized: "It can't be finished in this wallet.",
                comment: "Unfinished earlier payment warning: second sentence of an earlier payment's status when this wallet has no way to finish it."))
        }
    }

    private static func text(for status: ManagedAssetLockManager.AssetLockStatus) -> String {
        switch status {
        case .built:
            return String(localized: "Prepared, not confirmed as sent",
                          comment: "Unfinished earlier payment warning: status of an earlier payment that was prepared but may not have been sent to the network.")
        case .broadcast:
            return String(localized: "Sent, waiting for the network's confirmation",
                          comment: "Unfinished earlier payment warning: status of an earlier payment that was sent and is not confirmed by the Dash network yet.")
        case .instantSendLocked, .chainLocked:
            return String(localized: "Paid, but not credited yet",
                          comment: "Unfinished earlier payment warning: status of an earlier payment the Dash network confirmed, but whose credits have not reached the identity.")
        // The wallet lists no used, drained or refunded lock as unfinished.
        case .recoveredFromChain, .consumed, .drainCompleted, .refunded:
            return String(localized: "Paid, it is not known whether it was credited",
                          comment: "Unfinished earlier payment warning: status of an earlier payment found again after a restore; the wallet does not know whether its credits reached the identity.")
        }
    }

    /// The transaction as the history shows it, shortened.
    func transaction(of row: Row) -> String {
        Self.shortened(Transaction.displayHex(row.outPoint.txid))
    }

    private static func shortened(_ text: String) -> String {
        text.count > 16 ? String(text.prefix(6)) + "…" + String(text.suffix(6)) : text
    }
}
