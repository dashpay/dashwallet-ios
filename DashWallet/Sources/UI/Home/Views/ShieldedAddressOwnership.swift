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
//  an unknown answer or an SDK error is kept until the next sync pass, or until
//  `askAgain` when the identity's account is prepared, so the rebuilds of one
//  pass do not ask (and log) it again.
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
    private struct Key: Hashable {
        let account: UInt32
        let address: Data
    }

    private let sdk: ShieldedAddressOwnershipSDKCalling
    private var scope: ShieldedOwnershipScope?
    private var pass: Int?
    private var answers: [Key: Bool] = [:]
    /// Accounts the SDK could not answer for in this pass: it answers «unknown» only for an account it has not
    /// bound, whatever the address, so the account's other questions are not asked until the next pass.
    private var unboundThisPass = Set<UInt32>()
    /// Whether a query failed in this pass: the SDK's errors here are wallet-wide, so the rest would fail too.
    private var failedThisPass = false

    init(sdk: ShieldedAddressOwnershipSDKCalling) {
        self.sdk = sdk
    }

    /// A changed scope (including none) drops the cache; an equal scope keeps it.
    func setScope(_ newScope: ShieldedOwnershipScope?) {
        guard newScope != scope else { return }
        scope = newScope
        answers = [:]
        startNewPass()
    }

    /// The sync pass a read belongs to: a new number asks again what the last pass could not answer.
    func enterPass(_ number: Int) {
        guard number != pass else { return }
        pass = number
        startNewPass()
    }

    private func startNewPass() {
        unboundThisPass = []
        failedThisPass = false
    }

    /// Whether a question of this pass was left unanswered (an unbound account or an SDK error).
    var hasUnanswered: Bool {
        failedThisPass || !unboundThisPass.isEmpty
    }

    /// Asks again what this pass could not answer: an identity account was prepared since, so the SDK may now
    /// answer for it.
    func askAgain() {
        startNewPass()
    }

    /// One History read: its wallet's scope and its pass, then its questions.
    func answer(
        _ questions: [ShieldedOwnTransferPairing.OwnershipQuestion], scope: ShieldedOwnershipScope?, pass: Int
    ) -> [ShieldedOwnTransferPairing.OwnershipQuestion: Bool] {
        setScope(scope)
        enterPass(pass)
        return answer(questions)
    }

    /// Answers a whole read's questions; a question that cannot be answered is left out. After the first SDK
    /// error nothing more is asked until the next pass, so one failing pass costs one call and one log line.
    func answer(
        _ questions: [ShieldedOwnTransferPairing.OwnershipQuestion]
    ) -> [ShieldedOwnTransferPairing.OwnershipQuestion: Bool] {
        var result: [ShieldedOwnTransferPairing.OwnershipQuestion: Bool] = [:]
        guard let scope else { return result }
        for question in questions where !question.address.isEmpty {
            let key = Key(account: question.account, address: question.address)
            if let cached = answers[key] {
                result[question] = cached
                continue
            }
            guard !failedThisPass, !unboundThisPass.contains(question.account) else { continue }
            do {
                guard let answer = try sdk.isOwn(scope: scope, account: question.account, address: question.address)
                else {
                    unboundThisPass.insert(question.account)
                    continue
                }
                answers[key] = answer
                result[question] = answer
            } catch {
                failedThisPass = true
                let source = IdentityShieldedLog.source(question.account)
                if let reason = Self.skipReason(error) {
                    DWLogger.log("IDENTITY-SHIELDED ownership query skipped \(source) reason=\(reason)")
                } else {
                    let summary = AppLogMessage.errorSummary(error)
                    DWLogger.log("IDENTITY-SHIELDED ownership query failed \(source) error=\(summary)")
                }
            }
        }
        return result
    }

    /// Why a query was not made: the manager the scope was set with is gone or replaced, so the next read's
    /// scope asks again. `nil` for an SDK failure.
    private static func skipReason(_ error: Error) -> String? {
        guard let callError = error as? SwiftDashSDKIdentityShieldedCalls.CallError else { return nil }
        switch callError {
        case .managerChanged: return "manager changed"
        case .noManager: return "no manager"
        case .restoreIncomplete: return nil
        }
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
