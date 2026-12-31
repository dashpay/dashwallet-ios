//
//  Created by Roman Chornyi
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

/// What a fresh read of a contact's recipient answered (ADR-0003 of pay-contact-shielded). Each caller decides what
/// a name that no longer exists means for it: the pay choice shows «Could not be checked», Continue stops.
enum ContactRecipientAnswer: Equatable {
    /// The tip review: whom the contact's username pays now, how it compares with the recipient on file, and
    /// whether an earlier payment to it is unresolved.
    case payable(ShieldedTipReview, displayName: String? = nil)
    /// The username belongs to another identity than the contact.
    case usernameMoved
    /// The contact's profile holds no shielded address, or one that is not valid: proven by the read.
    case notPublished
    /// The username no longer exists.
    case nameGone
    /// Everything else: the read failed, did not finish within the deadline, or the shielded accounts were not
    /// ready within it. Never shown as «has not published».
    case couldNotBeChecked
}

/// A fresh read of a contact's recipient.
@MainActor
protocol ContactRecipientReading {
    /// `source` is the account the payment pays from: the review reads what is on file for it.
    /// `withName` also reads the display name on the recipient's profile, for someone who is not a contact.
    func read(
        username: String, contactIdentityId: Data, source: ShieldedTipSource, withName: Bool
    ) async -> ContactRecipientAnswer
}

/// The display name on a person's DashPay profile; nil when the profile holds none.
protocol RecipientNameReading {
    func displayName(identityId: Data) async throws -> String?
}

/// The SDK's tip review for the active wallet.
@MainActor
protocol ContactTipReviewing {
    func reviewShieldedTip(
        source: ShieldedTipSource, username: String, contactIdentityId: Data
    ) async throws -> ShieldedTipReview
}

/// Whether the wallet's shielded accounts are bound, so a tip review can be made.
@MainActor
protocol ShieldedAccountsReadiness {
    var isReady: Bool { get }
    /// Returns once the accounts are ready, or when the calling task is cancelled.
    func waitUntilReady() async
}

/// Reads a contact's recipient through the tip review, once per `read`, within an app-side deadline of 30 seconds
/// counted from the call. Accounts that are not ready yet are waited for inside the same deadline. The first of the
/// answer and the deadline wins; a later answer is dropped (the review changes nothing, so dropping it is safe; the
/// SDK call itself keeps running until its own retries end, as nothing cancels it at the FFI).
@MainActor
final class ContactRecipientReader: ContactRecipientReading {
    static let deadline: TimeInterval = 30

    private let reviewing: ContactTipReviewing
    private let readiness: ShieldedAccountsReadiness
    private let sleep: (TimeInterval) async -> Void
    private let names: RecipientNameReading
    private let now: () -> Date

    nonisolated init(
        reviewing: ContactTipReviewing = LiveContactTipReviewing(),
        readiness: ShieldedAccountsReadiness = LiveShieldedAccountsReadiness(),
        names: RecipientNameReading = LiveRecipientNameReading(),
        sleep: @escaping (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) },
        now: @escaping () -> Date = Date.init
    ) {
        self.reviewing = reviewing
        self.readiness = readiness
        self.names = names
        self.sleep = sleep
        self.now = now
    }

    func read(
        username: String, contactIdentityId: Data, source: ShieldedTipSource, withName: Bool = false
    ) async -> ContactRecipientAnswer {
        let started = now()
        DWLogger.log("Contact recipient read: started \(ContactPaymentLog.source(source))")
        let race = Race()
        let answer: ContactRecipientAnswer = await withCheckedContinuation { continuation in
            race.continuation = continuation
            // The profile is read beside the review, within the same deadline; only a payable answer waits for it.
            if withName {
                race.name = Task { [names] in
                    do {
                        race.displayName = try await names.displayName(identityId: contactIdentityId)
                    } catch {
                        DWLogger.log("Contact recipient read: name not read, \(AppLogMessage.errorSummary(error))")
                    }
                }
            }
            race.work = Task { [reviewing, readiness] in
                if !readiness.isReady { await readiness.waitUntilReady() }
                // Ended by the deadline while the accounts were waited for: no review is made.
                guard !race.isFinished, readiness.isReady else {
                    if !race.isFinished { DWLogger.log("Contact recipient read: accounts not ready") }
                    return race.finish(.couldNotBeChecked)
                }
                do {
                    let review = try await reviewing.reviewShieldedTip(
                        source: source, username: username, contactIdentityId: contactIdentityId)
                    race.review = review
                    await race.name?.value
                    race.finish(.payable(review, displayName: race.displayName))
                } catch {
                    let answer = Self.answer(for: error)
                    // A review the deadline already answered for ends here with no line of its own.
                    if case .couldNotBeChecked = answer, !race.isFinished {
                        DWLogger.log("Contact recipient read: not answered, \(AppLogMessage.errorSummary(error))")
                    }
                    race.finish(answer)
                }
            }
            race.timer = Task { [sleep] in
                await sleep(Self.deadline)
                if !race.isFinished { DWLogger.log("Contact recipient read: deadline reached") }
                // A review that answered in time stands without the name: the username is the name then.
                race.finish(race.review.map { .payable($0) } ?? .couldNotBeChecked)
                race.work?.cancel()
            }
        }
        race.timer?.cancel()
        race.name?.cancel()
        let seconds = now().timeIntervalSince(started)
        DWLogger.log("Contact recipient read: \(Self.logClass(answer)) in \(Self.durationBucket(seconds))")
        return answer
    }

    /// The first of the answer and the deadline resumes the read; the other is dropped.
    @MainActor
    private final class Race {
        var continuation: CheckedContinuation<ContactRecipientAnswer, Never>?
        var work: Task<Void, Never>?
        var name: Task<Void, Never>?
        var review: ShieldedTipReview?
        var displayName: String?
        var timer: Task<Void, Never>?
        var isFinished: Bool { continuation == nil }

        func finish(_ answer: ContactRecipientAnswer) {
            continuation?.resume(returning: answer)
            continuation = nil
        }
    }

    /// The review's refusals read through the contact payment's outcome table, so both read an error alike.
    static func answer(for error: Error) -> ContactRecipientAnswer {
        guard let error = error as? PlatformWalletError else { return .couldNotBeChecked }
        switch ContactPaymentOutcome.map(error) {
        case .notSent(.contactUsernameMoved): return .usernameMoved
        case .notSent(.contactNoAddress): return .notPublished
        case .notSent(.contactNameGone): return .nameGone
        case .notSent(.offline), .notSent(.rejected), .notSent(.earlierPaymentPending),
             .notSent(.signingKeyUnavailable), .notSent(.identityNotFound), .notSent(.belowMinimum),
             .notSent(.amountOutOfRange), .notSent(.needsRecovery), .notSent(.shieldedNeedsUpdate),
             .notSent(.expired),
             .notSent(.balanceChanged), .notSent(.failed), .notSent(.contactAddressChanged),
             .notSent(.anotherPaymentSending),
             .notSent(.earlierPaymentMayArrive), .notSent(.contactCannotBePaid), .notSent(.notActiveOnNetwork),
             .notSent(.contactScopeChanged), .notSent(.identityUnverified), .sent, .inFlight, .backToSend:
            return .couldNotBeChecked
        }
    }

    private static func logClass(_ answer: ContactRecipientAnswer) -> String {
        switch answer {
        case .payable: return "payable"
        case .usernameMoved: return "usernameMoved"
        case .notPublished: return "notPublished"
        case .nameGone: return "nameGone"
        case .couldNotBeChecked: return "couldNotBeChecked"
        }
    }

    private static func durationBucket(_ seconds: TimeInterval) -> String {
        switch seconds {
        case ..<1: return "<1s"
        case ..<5: return "<5s"
        case ..<deadline: return "<30s"
        default: return ">=30s"
        }
    }
}

/// The host's manager and active wallet.
@MainActor
struct LiveContactTipReviewing: ContactTipReviewing {
    enum Unavailable: Error {
        case noWallet
    }

    // Not the synthesized one: a default argument outside the main actor creates it.
    // swiftlint:disable:next unneeded_synthesized_initializer
    nonisolated init() {}

    func reviewShieldedTip(
        source: ShieldedTipSource, username: String, contactIdentityId: Data
    ) async throws -> ShieldedTipReview {
        guard let manager = SwiftDashSDKHost.shared.manager, let wallet = SwiftDashSDKHost.shared.wallet else {
            throw Unavailable.noWallet
        }
        return try await manager.reviewShieldedTip(
            walletId: wallet.walletId, source: source, username: username, contactIdentityId: contactIdentityId)
    }
}

/// The shielded sync monitor's bound state for the active wallet.
@MainActor
struct LiveShieldedAccountsReadiness: ShieldedAccountsReadiness {
    nonisolated init() {}

    var isReady: Bool { ShieldedSyncMonitor.shared.isBound == true }

    func waitUntilReady() async {
        for await bound in ShieldedSyncMonitor.shared.$isBound.values where bound == true || Task.isCancelled {
            return
        }
    }
}

/// The `displayName` of the person's `profile` document on the DashPay contract.
struct LiveRecipientNameReading: RecipientNameReading {
    enum Unavailable: Error {
        case noSDK
    }

    func displayName(identityId: Data) async throws -> String? {
        guard let sdk = await SwiftDashSDKHost.shared.sdk else { throw Unavailable.noSDK }
        let contractId = DWDashPayIdentityKeys.dashPayContractId.toBase58String()
        let whereClause = "[[\"$ownerId\",\"==\",\"\(identityId.toBase58String())\"]]"
        // The query blocks on the network inside the SDK, so it runs off the caller's actor.
        return try await Task.detached(priority: .userInitiated) {
            let response = try await sdk.documentList(
                dataContractId: contractId, documentType: "profile", whereClause: whereClause, limit: 1)
            return Self.displayName(in: response)
        }.value
    }

    nonisolated static func displayName(in response: [String: Any]) -> String? {
        let document = (response["documents"] as? [[String: Any]])?.first
        let name = (document?["displayName"] as? String)?.asShownName
        return name?.isEmpty == false ? name : nil
    }
}
