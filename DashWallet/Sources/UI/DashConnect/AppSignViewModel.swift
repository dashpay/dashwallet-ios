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
        /// The name of the identity that signs, when the wallet knows one.
        let identityName: String?
        let identityId: String
        let key: AppTransitionSigningKey
        /// The app the request says it comes from.
        let claimedAppId: String?
        let expiresAt: Date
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
    /// Why the last approval did not go on, or why another request was not
    /// taken: shown on the sheet.
    @Published var note: String?
    /// The decoded fields have been on screen. Approve waits for it when the
    /// sheet's words do not say everything.
    @Published private(set) var hasSeenDecodedFields = false

    /// Closes the sheet. Set by its presenter.
    var onClose: () -> Void = {}

    private let service: AppSignService
    private let platform: any AppSignPlatform
    private let openURL: @MainActor (URL) -> Void
    private let now: () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void

    private var request: AppSignUri?
    private var opening: (review: AppTransitionReview, context: AppSignContext)?
    /// The last try failed, which giving up now reports. Cancelling the PIN
    /// is no failure.
    private var hasFailed = false
    /// The return link of a request that came as a link; `nil` for a scanned
    /// one, whose app is on another screen.
    private var callback: URL?
    private var task: Task<Void, Never>?
    private var expiry: Task<Void, Never>?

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

    /// Whether a newer request may take this one's place: not while the user
    /// is deciding on it or it is being signed and sent.
    var mayBeReplaced: Bool {
        switch phase {
        case .approval, .sending: return false
        case .checking, .otherIdentity, .unreadable, .finished, .returning: return !isApproving
        }
    }

    /// Reads `uri` and shows what it asks for. Refused with a note while
    /// another request is on screen.
    func receive(_ uri: String, carrier: AppSignCarrier) {
        guard mayBeReplaced else {
            DWLogger.log("🔗 DASHCONNECT :: sign request not taken: another one is on screen")
            note = ConnectionsViewModel.anotherRequestArrivedText
            return
        }
        DWLogger.log("🔗 DASHCONNECT :: sign request received (\(carrier == .link ? "link" : "scan"))")
        task?.cancel()
        expiry?.cancel()
        request = nil
        opening = nil
        hasFailed = false
        note = nil
        phase = .checking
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

    /// Reads the request again, after Platform could not be read or another
    /// identity became the active one.
    func check(note: String? = nil) {
        guard let request else { return }
        phase = .checking
        self.note = nil
        hasFailed = false
        hasSeenDecodedFields = false
        task = Task {
            do {
                let opening = try await service.open(request)
                guard !Task.isCancelled else { return }
                switch opening {
                case .review(let review, let context, let keys):
                    show(review, context: context, keys: keys, of: request)
                    self.note = note
                case .otherIdentity(let id, let scope):
                    phase = .otherIdentity(id: id, name: platform.name(ofIdentity: id), scope: scope)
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

    private func show(
        _ review: AppTransitionReview, context: AppSignContext, keys: [UInt32: AppSignIdentityKey], of request: AppSignUri
    ) {
        let description = AppSignDescription(review.summary, identityKeys: keys)
        guard description.canBeShown else {
            finish(refusedBy: AppSignService.unsupported)
            return
        }
        opening = (review, context)
        hasSeenDecodedFields = description.isComplete
        phase = .approval(Approval(
            description: description,
            identityName: platform.name(ofIdentity: review.ownerId),
            identityId: review.ownerId.toBase58String(),
            key: review.signingKey,
            claimedAppId: request.appId?.toBase58String(),
            expiresAt: Date(timeIntervalSince1970: TimeInterval(request.expiresAt))))
        expireWhenDue(request)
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

    var canApprove: Bool {
        guard case .approval = phase else { return false }
        return !isApproving && hasSeenDecodedFields
    }

    func approve() {
        guard canApprove, let request, let opening else { return }
        isApproving = true
        hasFailed = false
        note = nil
        task = Task {
            defer {
                isApproving = false
                // It may have expired under the PIN prompt.
                if case .approval = phase { expireWhenDue(request) }
            }
            do {
                let outcome = try await service.approve(
                    request, review: opening.review, context: opening.context,
                    onStored: {
                        phase = .sending
                        isApproving = false
                    })
                await finish(outcome, signedBy: opening.review.ownerId, scope: opening.context.scope)
            } catch AppSignService.Interruption.changed {
                isApproving = false
                check(note: String(
                    localized: "What would sign this request changed while it was on screen. Check it and approve again.",
                    comment: "DashConnect sign: the identity, network or key changed during the approval"))
            } catch AppSignService.Interruption.cancelled {
                note = nil
            } catch let refusal as AppConnect.Refusal {
                finish(refusedBy: refusal)
            } catch {
                hasFailed = true
                note = Self.text(ofFailure: error)
            }
        }
    }

    /// Why an approval that may be tried again did not go on.
    private static func text(ofFailure error: Error) -> String {
        switch error as? AppSignService.Interruption {
        case .notAuthorized:
            return DashConnectPlatformError.authorizationFailed.localizedDescription
        case .notStored:
            return String(
                localized: "The wallet could not save the signed request, so nothing was sent. Try again.",
                comment: "DashConnect sign")
        case .notSigned:
            return String(
                localized: "The wallet could not sign this request. Try again.",
                comment: "DashConnect sign: the key did not sign")
        case .changed, .cancelled, nil:
            return unreadableText
        }
    }

    /// Declines the request. The close button and Decline ask about going
    /// back to the app first; a sheet the user swiped away cannot.
    func decline(asksToReturn: Bool = true) {
        guard !isApproving else { return }
        stopReading()
        // What it said was about the decision that was just made.
        note = nil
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
        platform.activate(identity: id, scope: scope)
        check()
    }

    // MARK: - Sending again

    /// Sends the bytes signed earlier once more, from a result that leaves
    /// something to find out or to do.
    func sendAgain() {
        guard case .finished(let result) = phase, Self.canSendAgain(result), let request else { return }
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
                    show(review, context: context, keys: keys, of: request)
                case .otherIdentity(let id, let scope):
                    phase = .otherIdentity(id: id, name: platform.name(ofIdentity: id), scope: scope)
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
            // not the link. Only a balance too low is a refusal kept like that.
            if record.neverSentIn == nil {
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
        guard let refusal = error as? AppConnect.Refusal else {
            DWLogger.log("🔗 DASHCONNECT :: sign request not read: \(AppConnectWriteExecutor.logDescription(of: error))")
            hasFailed = true
            phase = .unreadable
            return
        }
        phase = .finished(.refused(refusal.status, refusal.reason))
    }

    static var unreadableText: String {
        String(
            localized: "The wallet could not reach Dash Platform to check this request. Try again.",
            comment: "DashConnect sign")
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
        case .returning: status = hasFailed ? .failed : .declined
        case .finished(let result): status = result.status
        case .otherIdentity, .unreadable: status = .failed
        case .checking, .approval, .sending: return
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
        if phase != .sending { task?.cancel() }
    }
}
