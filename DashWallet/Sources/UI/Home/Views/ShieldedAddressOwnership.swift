//
//  ShieldedAddressOwnership.swift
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
//  The one SDK read of "does this account own this shielded address" that
//  History uses to pair own transfers. Its scope is the open wallet that
//  History reads, with or without an identity. Answers are cached per scope;
//  an unknown answer or an SDK error is held until an event that can answer it
//  (`askAgain`) or a sync pass's `recheck`, so History's rebuilds do not ask (and
//  log) it again.
//

import Foundation
import SwiftDashSDK

/// The open wallet ownership is asked about: the SDK's check needs the wallet and the manager running it,
/// never an identity. The network is part of it so a network switch drops the cache.
struct ShieldedOwnershipScope: Equatable {
    let walletId: Data
    let network: String
    let managerInstance: ObjectIdentifier
}

@MainActor
protocol ShieldedAddressOwnershipSDKCalling: AnyObject {
    /// `nil` when the SDK cannot tell (the account is not bound on the wallet).
    func isOwn(scope: ShieldedOwnershipScope, account: UInt32, address: Data) throws -> Bool?
}

@MainActor
final class ShieldedAddressOwnership {
    typealias Question = ShieldedOwnTransferPairing.OwnershipQuestion

    private struct Key: Hashable {
        let account: UInt32
        let address: Data
    }

    /// A query that threw: the SDK's errors here are wallet-wide, so nothing more is asked while it holds.
    private struct Failure {
        let reason: String
        let question: Question
    }

    private let sdk: ShieldedAddressOwnershipSDKCalling
    private var scope: ShieldedOwnershipScope?
    private var answers: [Key: Bool] = [:]
    /// Accounts the SDK answered «unknown» for (not bound), each with one question to ask again: the SDK answers
    /// «unknown» for an unbound account whatever the address, so its other questions are not asked meanwhile.
    private var unbound: [UInt32: Question] = [:]
    private var failure: Failure?
    /// What was last logged as unanswered, so a hold that repeats logs nothing more.
    private var loggedUnbound = Set<UInt32>()
    private var loggedFailureReason: String?

    init(sdk: ShieldedAddressOwnershipSDKCalling) {
        self.sdk = sdk
    }

    /// A changed scope (including none) drops the cache; an equal scope keeps it.
    func setScope(_ newScope: ShieldedOwnershipScope?) {
        guard newScope != scope else { return }
        scope = newScope
        answers = [:]
        unbound = [:]
        failure = nil
        loggedUnbound = []
        loggedFailureReason = nil
    }

    /// Whether a question was left unanswered (an unbound account or an SDK error) and is held.
    var hasUnanswered: Bool {
        failure != nil || !unbound.isEmpty
    }

    /// Lets the next read ask again what was left unanswered: an event happened that can answer it (an identity
    /// account prepared, the wallet's identity accounts changed, the shielded wallet bound).
    func askAgain() {
        unbound = [:]
        failure = nil
    }

    /// At a completed sync pass, which ends no hold by itself: a changed live scope of the held wallet drops the
    /// cache; otherwise only the held questions are asked again (one per unbound account, one for a failure),
    /// never a History read. True when a hold ended, so History should read again.
    func recheck(liveScope: (_ walletId: Data) -> ShieldedOwnershipScope?) -> Bool {
        guard hasUnanswered, let scope else { return false }
        let live = liveScope(scope.walletId)
        guard live == scope else {
            setScope(live)
            return true
        }
        if let held = failure {
            failure = nil
            ask(held.question, scope: scope)
            return failure == nil
        }
        var ended = false
        for (account, question) in unbound {
            unbound[account] = nil
            ask(question, scope: scope)
            if unbound[account] == nil, failure == nil { ended = true }
            if failure != nil { break }
        }
        return ended
    }

    /// One History read: its wallet's scope, then its questions.
    func answer(_ questions: [Question], scope: ShieldedOwnershipScope?) -> [Question: Bool] {
        setScope(scope)
        return answer(questions)
    }

    /// Answers a whole read's questions; a question that cannot be answered is left out. While an account is
    /// unbound its questions are not asked; after an SDK error nothing more is asked until an event or a recheck.
    func answer(_ questions: [Question]) -> [Question: Bool] {
        var result: [Question: Bool] = [:]
        guard let scope else { return result }
        for question in questions where !question.address.isEmpty {
            let key = Key(account: question.account, address: question.address)
            if let cached = answers[key] {
                result[question] = cached
                continue
            }
            guard failure == nil, unbound[question.account] == nil else { continue }
            if let answer = ask(question, scope: scope) { result[question] = answer }
        }
        return result
    }

    /// Asks the SDK one question and records its outcome: a Bool is cached, «unknown» holds the account, an
    /// error holds the wallet. Each hold logs once when it starts, and once when an answer ends it.
    @discardableResult
    private func ask(_ question: Question, scope: ShieldedOwnershipScope) -> Bool? {
        let source = IdentityShieldedLog.source(question.account)
        do {
            guard let answer = try sdk.isOwn(scope: scope, account: question.account, address: question.address)
            else {
                unbound[question.account] = question
                if loggedUnbound.insert(question.account).inserted {
                    DWLogger.log("IDENTITY-SHIELDED ownership not known \(source) reason=unbound")
                }
                return nil
            }
            answers[Key(account: question.account, address: question.address)] = answer
            if loggedUnbound.remove(question.account) != nil || loggedFailureReason != nil {
                loggedFailureReason = nil
                DWLogger.log("IDENTITY-SHIELDED ownership answered again \(source)")
            }
            return answer
        } catch {
            let skip = Self.skipReason(error)
            let reason = skip ?? AppLogMessage.errorSummary(error)
            failure = Failure(reason: reason, question: question)
            if loggedFailureReason != reason {
                loggedFailureReason = reason
                if skip != nil {
                    DWLogger.log("IDENTITY-SHIELDED ownership query skipped \(source) reason=\(reason)")
                } else {
                    DWLogger.log("IDENTITY-SHIELDED ownership query failed \(source) error=\(reason)")
                }
            }
            return nil
        }
    }

    /// Why a query was not made: the manager the scope was set with is gone or replaced, so the next read's
    /// scope asks again. `nil` for an SDK failure.
    private static func skipReason(_ error: Error) -> String? {
        guard let callError = error as? SwiftDashSDKIdentityShieldedCalls.CallError else { return nil }
        switch callError {
        case .managerChanged: return "manager changed"
        case .noManager: return "no manager"
        }
    }

    /// Whose a paid address is among `accounts`, for the hold predicate: own when an account says so; not own
    /// when every account answered no or is not bound (it cannot hold the output); unknown only while an SDK
    /// error is held, which a completed pass's `recheck` or an event's `askAgain` lets the next read ask again.
    func owner(
        of address: Data, accounts: [UInt32], scope: ShieldedOwnershipScope?
    ) -> ShieldedAddressOwner {
        let questions = accounts.map { ShieldedOwnTransferPairing.OwnershipQuestion(account: $0, address: address) }
        let answers = answer(questions, scope: scope)
        if let own = questions.first(where: { answers[$0] == true }) { return .own(own.account) }
        let errored = questions.contains { answers[$0] == nil && unbound[$0.account] == nil }
        return errored ? .unknown : .notOwn
    }
}

/// Production call over the SDK. The manager is resolved at call time, so a manager
/// that was replaced since the scope was set is refused.
@MainActor
final class SwiftDashSDKShieldedOwnershipCalls: ShieldedAddressOwnershipSDKCalling {
    private let manager: () -> PlatformWalletManager?

    init(manager: @escaping () -> PlatformWalletManager?) {
        self.manager = manager
    }

    func isOwn(scope: ShieldedOwnershipScope, account: UInt32, address: Data) throws -> Bool? {
        let current = try SwiftDashSDKIdentityShieldedCalls.checkedManager(manager(), expected: scope.managerInstance)
        return try current.isOwnShieldedAddress(walletId: scope.walletId, account: account, raw43: address)
    }
}
