//
//  AppSignViewModel.swift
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

import Foundation
import SwiftDashSDK
import UIKit

/// One `dashpay://sign` request from the link or code it came in to its
/// result, for `AppSignSheet`.
@MainActor
final class AppSignViewModel: ObservableObject {
    /// What the sheet shows of a request that may be approved.
    struct Approval: Equatable {
        let description: AppSignDescription
        let effects: AppSignEffects
        /// What the identity is short of; `nil` when it can pay.
        var funding: AppSignFunding?
        /// The name of the identity that signs, when the wallet knows one.
        let identityName: String?
        let identityId: String
        let key: AppTransitionSigningKey
        /// The app the request says it comes from.
        let claimedAppId: String?
        /// The website of the return link in the request, also of a scanned
        /// one, which never opens it.
        let claimedHost: String?
        let carrier: AppSignCarrier
        let expiresAt: Date
    }

    /// A request for an identity that this wallet, which has one, does not
    /// hold, with the names or shortened ids of both.
    struct NotInWallet: Equatable {
        let requested: String
        let active: String
        /// The website that asks, when the request names one.
        let host: String?
    }

    /// How a request ended.
    enum Result: Equatable {
        case confirmed
        /// Confirmed by an earlier approval of the same request.
        case alreadyDone
        case pending
        case notSent
        case stale
        case insufficientCredits
        case rejected(String)
        /// Not taken, with what the user is told.
        case refused(AppConnect.CallbackStatus, String)

        var status: AppConnect.CallbackStatus {
            switch self {
            case .confirmed, .alreadyDone: return .ok
            case .pending: return .pending
            case .stale: return .stale
            case .notSent, .insufficientCredits, .rejected: return .failed
            case .refused(let status, _): return status
            }
        }
    }

    enum Phase: Equatable {
        case checking
        case approval(Approval)
        /// Another identity of the wallet in the scope has to sign.
        case otherIdentity(id: Data, name: String?, scope: AppSignScope)
        case notInWallet(NotInWallet)
        /// Platform could not be read; the request itself may be good.
        case unreadable
        /// Signed bytes are on their way, or being sent again. The sheet may be
        /// closed: the result is stored, and the same link shows it.
        case sending
        case finished(Result)
        /// Declined; the sheet asks whether to return to the app.
        case returning
    }

    @Published private(set) var phase: Phase = .checking
    /// From the tap on Approve until the request is signed and stored.
    @Published private(set) var isApproving = false
    /// Why the last approval did not go on: shown on the sheet.
    @Published private(set) var note: String?
    /// Another request came and was not taken. Kept apart from `note`, which
    /// reading the request sets anew, until the user acts or closes it.
    @Published private(set) var anotherRequestNote: String?
    /// Both, as the sheet shows them.
    var shownNote: String? { ConnectionsViewModel.sheetNote(anotherRequest: anotherRequestNote, own: note) }
    /// The decoded fields have been on screen. Approve waits for it when the
    /// sheet's words do not say everything.
    @Published private(set) var hasSeenDecodedFields = false
    /// The balance that tops the identity up, when the request needs it.
    @Published var topUpSource: ChainNetwork?
    /// The identities the request names, once the wallet has looked them up.
    @Published private(set) var profiles: [Data: AppSignProfile] = [:]
    /// The identity got its top-up in this approval.
    @Published private(set) var hasToppedUp = false
    /// The balance is too low, and a top-up made for the request before may
    /// still arrive.
    @Published private(set) var mayGetEarlierTopUp = false

    /// Closes the sheet. Set by its presenter.
    var onClose: () -> Void = {}

    private let service: AppSignService
    private let platform: any AppSignPlatform
    private let openURL: @MainActor (URL) -> Void
    private let now: () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void

    private var request: AppSignUri?
    private var carrier: AppSignCarrier?
    private var opening: (review: AppTransitionReview, context: AppSignContext)?
    /// The key signed the request in an approval that then stopped. The app is
    /// not told that the user declined it, although nothing was sent.
    private var hasSigned = false
    /// The return link of a request that came as a link; `nil` for a scanned
    /// one, whose app is on another screen.
    private var callback: URL?
    private var task: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var fundingRefresh: Task<Void, Never>?
    /// What is known of a top-up made for this request before.
    private var earlierTopUp: AppSignEarlierTopUp?

    init(
        platform: any AppSignPlatform,
        service: AppSignService? = nil,
        openURL: @escaping @MainActor (URL) -> Void = { UIApplication.shared.open($0) },
        now: @escaping () -> Date = Date.init,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.platform = platform
        self.service = service ?? AppSignService(platform: platform, now: now)
        self.openURL = openURL
        self.now = now
        self.sleep = sleep
    }

    // MARK: - Taking a request

    /// Reads `uri` and shows what it asks for. A sheet takes one request: any
    /// later one is refused with a note, whatever became of the first.
    func receive(_ uri: String, carrier: AppSignCarrier) {
        guard self.carrier == nil else {
            refuseAnotherRequest()
            return
        }
        DWLogger.log("🔗 DASHCONNECT :: sign request received (\(carrier == .link ? "link" : "scan"))")
        self.carrier = carrier
        // Only of a request that came as a link, and also of one that does
        // not read otherwise: the user may still go back.
        callback = carrier == .link ? DashConnectUri.signCallback(of: uri, carrier: carrier) : nil
        do {
            request = try service.parse(uri, carrier: carrier)
        } catch {
            finish(refusedBy: error)
            return
        }
        check()
    }

    func refuseAnotherRequest() {
        DWLogger.log("🔗 DASHCONNECT :: sign request not taken: another one is on screen")
        anotherRequestNote = ConnectionsViewModel.anotherRequestArrivedText
    }

    func dismissNote() {
        note = nil
        anotherRequestNote = nil
    }

    /// Reads the request again, after Platform could not be read or another
    /// identity became the active one.
    func check(note: String? = nil) {
        guard let request else { return }
        phase = .checking
        self.note = nil
        hasSeenDecodedFields = false
        task = Task {
            do {
                let opening = try await service.open(request)
                guard !Task.isCancelled else { return }
                switch opening {
                case .review(let review, let context, let keys):
                    await show(review, context: context, keys: keys, of: request, note: note)
                case .otherIdentity(let id, let scope):
                    phase = .otherIdentity(id: id, name: platform.name(ofIdentity: id), scope: scope)
                case .notInWallet(let owner, let active):
                    await show(notInWallet: owner, active: active, of: request)
                case .signedBefore(let record, let scope):
                    await resume(record, scope: scope)
                case .refusedBefore(let outcome):
                    phase = .finished(Self.result(of: outcome))
                }
            } catch {
                guard !Task.isCancelled else { return }
                finish(refusedBy: error)
            }
        }
    }

    private func show(notInWallet owner: Data, active: Data, of request: AppSignUri) async {
        func shown(_ name: String?, _ id: Data) -> String {
            name ?? DashConnectIdentifierFormatting.truncateMiddle(id.toBase58String())
        }
        let requested = await platform.profile(ofIdentity: owner).username
        guard !Task.isCancelled else { return }
        phase = .notInWallet(NotInWallet(
            requested: shown(requested, owner), active: shown(platform.name(ofIdentity: active), active),
            host: request.callback?.host))
    }

    private func show(
        _ review: AppTransitionReview, context: AppSignContext, keys: [UInt32: AppSignIdentityKey], of request: AppSignUri,
        note: String? = nil
    ) async {
        let effects = AppSignEffects(
            review, transition: request.transition, isMainnet: request.network == .mainnet, identityKeys: keys,
            shieldFee: platform.shieldFee)
        let description = AppSignDescription(
            review.summary, identityKeys: keys, moves: effects.moves, keyLimits: effects.keyLimits)
        guard description.canBeShown else {
            finish(refusedBy: AppSignService.unsupported)
            return
        }
        let funding = await service.funding(of: effects, identity: review.ownerId)
        guard !Task.isCancelled else { return }
        opening = (review, context)
        earlierTopUp = service.earlierTopUp(for: request, scope: context.scope)
        topUpSource = suggestedSource(for: funding)
        hasSeenDecodedFields = description.isComplete
        phase = .approval(Approval(
            description: description, effects: effects, funding: funding,
            identityName: platform.name(ofIdentity: review.ownerId),
            identityId: review.ownerId.toBase58String(),
            key: review.signingKey,
            claimedAppId: request.appId?.toBase58String(),
            claimedHost: request.callback?.host, carrier: carrier ?? .scanned,
            expiresAt: Date(timeIntervalSince1970: TimeInterval(request.expiresAt))))
        // With the sheet, not after the names: it can be about money.
        self.note = note ?? (funding == nil ? nil : earlierTopUp.map(Self.text(of:)))
        expireWhenDue(request)
        if funding != nil { keepTopUpOptionsCurrent() }
        await lookUp(description.identities)
    }

    /// Looks again which balances can pay the top-up while the sheet is open.
    /// A link can start the app, and a balance that is still syncing cannot
    /// pay yet.
    private func keepTopUpOptionsCurrent() {
        fundingRefresh?.cancel()
        fundingRefresh = Task { [weak self, sleep, platform] in
            while true {
                do { try await sleep(.seconds(3)) } catch { return }
                guard case .approval(let shown) = self?.phase, let funding = shown.funding else { return }
                var current: AppSignFunding? = funding
                // An earlier top-up can still arrive: the balance is read again too.
                if self?.earlierTopUp != nil, let owner = Data.identifier(fromBase58: shown.identityId) {
                    if let balance = try? await platform.balance(ofIdentity: owner), let service = self?.service {
                        current = await service.funding(of: shown.effects, balance: balance)
                    }
                } else {
                    current?.options = await platform.topUpOptions(netCredits: funding.topUpCredits)
                }
                guard !Task.isCancelled, let self, case .approval(var approval) = phase, !isApproving,
                      approval.funding == funding, current != funding else { continue }
                approval.funding = current
                phase = .approval(approval)
                if current?.options.contains(where: { $0.id == self.topUpSource }) != true { topUpSource = suggestedSource(for: current) }
            }
        }
    }

    /// The balance chosen for the user, when the request cannot go through
    /// without a top-up. None when only the estimated fee is missing, since the
    /// request may be approved as it is, and none once a top-up was made for
    /// this request. Either is then the user's own choice.
    private func suggestedSource(for funding: AppSignFunding?) -> ChainNetwork? {
        guard let funding, funding.isCertain, earlierTopUp == nil else { return nil }
        return funding.options.first?.id
    }

    private static func text(of earlier: AppSignEarlierTopUp) -> String {
        switch earlier {
        case .arrived:
            return String(
                localized: "You topped up your identity for this request already. The new balance can take a moment to show.",
                comment: "DashConnect sign: the balance still reads too low after a top-up that went through")
        case .unconfirmed:
            return String(
                localized: "A top-up for this request may still arrive, and nothing was signed. Check your balances before you approve another one.",
                comment: "DashConnect sign: the result of an earlier top-up is not known")
        }
    }

    /// Finds the names of the identities on the sheet, which is up already.
    private func lookUp(_ identities: [Data]) async {
        for identity in identities where profiles[identity] == nil {
            let profile = await platform.profile(ofIdentity: identity)
            guard !Task.isCancelled else { return }
            profiles[identity] = profile
        }
    }

    /// Ends an approval that is still on screen when the request expires.
    private func expireWhenDue(_ request: AppSignUri) {
        expiry?.cancel()
        let remaining = TimeInterval(request.expiresAt) - now().timeIntervalSince1970
        expiry = Task { [weak self, sleep] in
            do { try await sleep(.seconds(max(0, remaining))) } catch { return }
            guard let self, case .approval = phase, !isApproving else { return }
            // The device's clock may have been set back in the meantime.
            if request.validity(at: now()) == .expired {
                finish(refusedBy: AppSignService.expired)
            } else {
                expireWhenDue(request)
            }
        }
    }

    // MARK: - Deciding

    func decodedFieldsWereSeen() {
        hasSeenDecodedFields = true
    }

    /// The top-up that comes with an approval, from the balance chosen.
    var topUp: AppSignTopUp? {
        guard case .approval(let approval) = phase else { return nil }
        return approval.funding?.options.first { $0.id == topUpSource }?.topUp
    }

    var canApprove: Bool {
        guard case .approval(let approval) = phase else { return false }
        // Short of the fee alone, which is an estimate, it may still go through.
        let canPay = approval.funding.map { topUp != nil || !$0.isCertain } ?? true
        return !isApproving && hasSeenDecodedFields && canPay
    }

    func approve() {
        guard canApprove, let request, let opening, case .approval(let approval) = phase else { return }
        let topUp = topUp
        var toppedUp = false
        // The names still being looked up do not matter any more.
        task?.cancel()
        isApproving = true
        dismissNote()
        task = Task {
            defer {
                isApproving = false
                // It may have expired under the PIN prompt.
                if case .approval = phase { expireWhenDue(request) }
            }
            do {
                let outcome = try await service.approve(
                    request, review: opening.review, context: opening.context,
                    as: AppSignService.Approval(
                        authorization: approval.effects.authorization(topUpDuffs: topUp?.amountDuffs ?? 0), topUp: topUp,
                        onToppedUp: {
                            toppedUp = true
                            self.hasToppedUp = true
                        },
                        onSigned: { self.hasSigned = true },
                        onStored: {
                            self.phase = .sending
                            self.isApproving = false
                        }))
                await finish(outcome, signedBy: opening.review.ownerId, scope: opening.context.scope)
            } catch AppSignService.Interruption.changed {
                isApproving = false
                check(note: String(
                    localized: "What would sign this request changed while it was on screen. Check it and approve again.",
                    comment: "DashConnect sign: the identity, network or key changed during the approval"))
            } catch AppSignService.Interruption.topUpFailed(let message) {
                isApproving = false
                // An earlier one may still arrive although this one failed.
                let earlier = service.earlierTopUp(for: request, scope: opening.context.scope)
                check(note: [message, earlier.map(Self.text(of:))].compactMap { $0 }.joined(separator: "\n"))
            } catch AppSignService.Interruption.topUpUnconfirmed {
                isApproving = false
                check(note: Self.text(of: .unconfirmed))
            } catch AppSignService.Interruption.cancelled {
                note = nil
            } catch let refusal as AppConnect.Refusal {
                finish(refusedBy: refusal)
            } catch where toppedUp {
                // The balance is read again, so that the same top-up is not
                // offered once more.
                isApproving = false
                check(note: Self.text(ofFailure: error) + " " + Self.toppedUpText)
            } catch {
                note = Self.text(ofFailure: error)
            }
        }
    }

    static var toppedUpText: String {
        String(
            localized: "The top-up went through, and its credits stay on your identity.",
            comment: "DashConnect sign: a request failed after the identity was topped up for it")
    }

    /// Why an approval that may be tried again did not go on.
    private static func text(ofFailure error: Error) -> String {
        switch error as? AppSignService.Interruption {
        case .notAuthorized:
            return DashConnectPlatformError.authorizationFailed.localizedDescription
        case .notStored:
            return String(
                localized: "The wallet could not save this request, so nothing was sent. Try again.",
                comment: "DashConnect › Sign a request: error message, a problem with the storage of the device")
        case .notSigned:
            return String(
                localized: "The wallet could not sign this request. Try again.",
                comment: "DashConnect sign: the key did not sign")
        case .changed, .cancelled, .topUpFailed, .topUpUnconfirmed, nil:
            return unreadableText
        }
    }

    /// Declines the request. The close button and Decline ask about going
    /// back to the app first; a sheet the user swiped away cannot.
    func decline(asksToReturn: Bool = true) {
        guard !isApproving else { return }
        stopReading()
        // What it said was about the decision that was just made.
        dismissNote()
        if asksToReturn, callback != nil {
            phase = .returning
        } else {
            onClose()
        }
    }

    /// Makes the identity the request is for the active one, and reads the
    /// request again. If another wallet or chain is active by now, only the
    /// request is read again: the choice was not about that one.
    func switchIdentity() {
        guard case .otherIdentity(let id, _, let scope) = phase else { return }
        dismissNote()
        platform.activate(identity: id, scope: scope)
        check()
    }

    // MARK: - Sending again

    /// Sends the bytes signed earlier once more, from a result that leaves
    /// something to find out or to do.
    func sendAgain() {
        guard case .finished(let result) = phase, Self.canSendAgain(result), let request else { return }
        dismissNote()
        phase = .sending
        task = Task {
            do {
                switch try await service.open(request) {
                case .signedBefore(let record, let scope):
                    await resume(record, scope: scope)
                case .refusedBefore(let outcome):
                    phase = .finished(Self.result(of: outcome))
                // The record is gone, as after a reset. While a copy may be
                // out, that settles nothing.
                case _ where result == .pending:
                    phase = .finished(.pending)
                case .review(let review, let context, let keys):
                    await show(review, context: context, keys: keys, of: request)
                case .otherIdentity(let id, let scope):
                    phase = .otherIdentity(id: id, name: platform.name(ofIdentity: id), scope: scope)
                case .notInWallet(let owner, let active):
                    await show(notInWallet: owner, active: active, of: request)
                }
            } catch {
                if result == .pending {
                    phase = .finished(.pending)
                } else {
                    finish(refusedBy: error)
                }
            }
        }
    }

    static func canSendAgain(_ result: Result) -> Bool {
        switch result {
        case .pending, .notSent, .insufficientCredits: return true
        case .confirmed, .alreadyDone, .stale, .rejected, .refused: return false
        }
    }

    private func resume(_ record: AppSignRecord, scope: AppSignScope) async {
        switch record.state {
        case .confirmed:
            phase = .finished(.alreadyDone)
        case .signed where phase == .checking:
            // Approved, but Platform did not take it: the user sends it again,
            // not the link.
            if record.lacksCredits == true {
                await askForCredits(of: record.identityId, scope: scope)
            } else {
                phase = .finished(service.mayHaveBeenSent(record) ? .pending : .notSent)
            }
        case .signed, .sent:
            phase = .sending
            do {
                await finish(try await service.resume(record, scope: scope), signedBy: record.identityId, scope: scope)
            } catch {
                // The wallet is not running: an earlier copy may still be out.
                phase = .finished(service.mayHaveBeenSent(record) ? .pending : .notSent)
            }
        }
    }

    // MARK: - Results

    private func finish(_ outcome: AppTransitionOutcome, signedBy identityId: Data, scope: AppSignScope) async {
        expiry?.cancel()
        fundingRefresh?.cancel()
        note = nil
        if outcome == .insufficientCredits {
            await askForCredits(of: identityId, scope: scope)
        } else {
            phase = .finished(Self.result(of: outcome))
        }
    }

    private static func result(of outcome: AppTransitionOutcome) -> Result {
        switch outcome {
        case .confirmed: return .confirmed
        case .pending: return .pending
        case .notSent: return .notSent
        case .stale: return .stale
        case .insufficientCredits: return .insufficientCredits
        case .rejected(let message): return .rejected(AppSignText.escaped(String(message.prefix(300))))
        }
    }

    /// A top-up is always of the active identity: if that is another one by
    /// now, the user switches first.
    private func askForCredits(of identityId: Data, scope: AppSignScope) async {
        guard let request else { return }
        do {
            let isActive = try await service.isActive(identity: identityId, of: request, scope: scope)
            guard !Task.isCancelled else { return }
            mayGetEarlierTopUp = service.earlierTopUp(for: request, scope: scope) == .unconfirmed
            phase = isActive
                ? .finished(.insufficientCredits)
                : .otherIdentity(id: identityId, name: platform.name(ofIdentity: identityId), scope: scope)
        } catch {
            guard !Task.isCancelled else { return }
            finish(refusedBy: error)
        }
    }

    private func finish(refusedBy error: Error) {
        expiry?.cancel()
        fundingRefresh?.cancel()
        guard let refusal = error as? AppConnect.Refusal else {
            DWLogger.log("🔗 DASHCONNECT :: sign request not read: \(AppConnectWriteExecutor.logDescription(of: error))")
            phase = .unreadable
            return
        }
        phase = .finished(.refused(refusal.status, refusal.reason))
    }

    static var unreadableText: String {
        String(
            localized: "The wallet could not reach Dash Platform to check this request. Try again.",
            comment: "DashConnect › Sign a request: error message, a network problem before the request is shown")
    }

    // MARK: - Going back to the app

    /// Where the return leads, e.g. "yap.pr"; `nil` when there is none to
    /// offer.
    var returnHost: String? { callback?.host }

    /// Opens the app's return link with how the request ended.
    func returnToApp() {
        guard let callback else { return }
        let status: AppConnect.CallbackStatus
        switch phase {
        case .returning: status = hasSigned ? .failed : .declined
        case .finished(let result): status = result.status
        case .otherIdentity, .notInWallet: status = .failed
        // A request the wallet could not check is not answered yet.
        case .checking, .approval, .sending, .unreadable: return
        }
        onClose()
        guard let url = AppConnect.callbackURL(callback, status: status) else { return }
        openURL(url)
    }

    /// How long the request can still be approved, e.g. "in 54 minutes, 18:45".
    static func expiryText(_ expiresAt: Date, now: Date) -> String {
        let relative = relativeFormatter.localizedString(for: max(expiresAt, now), relativeTo: now)
        return "\(relative), \(timeFormatter.string(from: expiresAt))"
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    func close() {
        guard !isApproving else { return }
        stopReading()
        onClose()
    }

    /// Ends what only this sheet waits for. Sending goes on without it, so
    /// that its result is stored.
    private func stopReading() {
        expiry?.cancel()
        fundingRefresh?.cancel()
        if phase != .sending { task?.cancel() }
    }
}
