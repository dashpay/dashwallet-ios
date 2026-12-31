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

// MARK: - ContactRequestFlow

/// Contact requests as every screen that offers them runs them (Add Contact,
/// Contacts, Notifications, a contact's profile): what a request to someone or
/// the answer to theirs takes, the sheet that asks the user, the send itself,
/// and the keys the user's own identity may need first.
/// `View.contactRequestFlow(_:isCovered:onAction:)` shows its sheet and messages.
@MainActor
final class ContactRequestFlow: ObservableObject {
    /// The contacts service, injected so tests run without an SDK.
    struct Actions {
        var preview: @MainActor (_ contactId: Data) async throws -> ContactActionPreview = {
            try await SwiftDashSDKContactsService.shared.previewContactRequest(to: $0)
        }
        var send: @MainActor (_ contact: ContactCandidate, _ agreed: ContactRequestStep) async throws -> ContactActionOutcome = {
            try await SwiftDashSDKContactsService.shared.sendContactRequest(
                to: $0.identityId, usernameHint: $0.fullName, agreed: $1)
        }
        /// `nil` for a request that is answered already.
        var previewAnswer: @MainActor (_ contactId: Data) async throws -> ContactActionPreview? = {
            try await SwiftDashSDKContactsService.shared.previewAnswer(to: $0)
        }
        var accept: @MainActor (_ contactId: Data, _ agreed: ContactRequestStep) async throws -> ContactActionOutcome = {
            try await SwiftDashSDKContactsService.shared.acceptContactRequest(from: $0, agreed: $1)
        }
        var enableDashPay: @MainActor () async throws -> Void = {
            _ = try await SwiftDashSDKContactsService.shared.enableDashPay()
        }
        var addKeyExchangeKeys: @MainActor () async throws -> Void = {
            _ = try await SwiftDashSDKContactsService.shared.addKeyExchangeKeys()
        }
        var eligibility: @MainActor (_ contactId: Data) async -> Bool? = {
            await SwiftDashSDKContactsService.shared.contactRequestEligibility(for: [$0])[$0]
        }
        /// `ownerId` is the identity the request went out from.
        var keepNotice: @MainActor (ContactActionNotice, _ ownerId: Data?) -> Void = {
            SwiftDashSDKContactsService.shared.keepNotice($0, for: $1)
        }
        /// The row of someone the lists hold.
        var contact: @MainActor (_ contactId: Data) -> ContactItem? = {
            SwiftDashSDKContactsService.shared.contactItem(for: $0)
        }
    }

    enum PreviewState: Equatable {
        case loading
        case ready(ContactActionPreview)
        case failed(String)
    }

    /// What the user chose in the preview. It runs once the sheet is gone, so
    /// the PIN prompt is never presented from a controller that is leaving.
    enum PreviewAction: Equatable {
        /// The step is the one the sheet showed the user.
        case send(ContactRequestStep)
        case accept(ContactRequestStep)
        case enableDashPay
        case addKeyExchangeKeys
    }

    enum Collision: Equatable {
        case none
        case established
        case alreadyRequested
        /// A request that is under way, or may have gone out.
        case unsettled(ContactHold)
        case theyAskedUs
        case isSelf
        /// The identity lacks the DashPay encryption and decryption keys a
        /// request needs on a network without key exchanges.
        case missingDashPayKeys
    }

    /// The person the preview sheet is about; `nil` closes it.
    @Published var previewTarget: ContactCandidate? {
        // A sheet that opens never shows the answer about someone else.
        didSet { if previewTarget != nil { preview = .loading } }
    }
    @Published private(set) var preview: PreviewState = .loading
    /// Contacts with an action under way.
    @Published private(set) var busyIds: Set<Data> = []
    /// Username of the recipient of a just-sent request (nil = no success card).
    @Published private(set) var sentToUsername: String?
    /// The contact whose request was just accepted.
    @Published private(set) var acceptedId: Data?
    @Published var notice: ContactActionNotice?
    @Published var errorMessage: String?
    /// identityId → can receive a classical contact request. Absent = unknown:
    /// the row stays actionable and the preview says what a request takes.
    @Published private(set) var eligibilityById: [Data: Bool] = [:]

    private var eligibilityInFlight: Set<Data> = []
    private var queuedAction: (action: PreviewAction, target: ContactCandidate)?
    /// The contact `notice` is about, for another try.
    private var noticeTarget: ContactCandidate?
    private var isOnScreen = false
    /// A message can only be shown over the screen itself, not over a sheet.
    private var canShowNotice: Bool { isOnScreen && previewTarget == nil }

    private let actions: Actions
    private let service = SwiftDashSDKContactsService.shared
    private let ownIdentityId: @MainActor () -> Data?

    init(
        actions: Actions = Actions(),
        ownIdentityId: @escaping @MainActor () -> Data? = { DWCurrentUserIdentityInfo.shared.identityId }
    ) {
        self.actions = actions
        self.ownIdentityId = ownIdentityId
    }

    // MARK: Screen

    func screenAppeared() {
        isOnScreen = true
        showMissedNotice()
    }

    /// A request under way goes on; how it ends is then kept for the next
    /// screen that lists contacts.
    func screenDisappeared() {
        isOnScreen = false
    }

    /// Shows how a request ended whose own screen is gone.
    func showMissedNotice() {
        guard canShowNotice, notice == nil, let missed = service.missedNotice else { return }
        noticeTarget = nil
        notice = missed
        service.dropMissedNotice()
    }

    // MARK: Relationship

    func collision(identityId: Data) -> Collision {
        if ownIdentityId() == identityId { return .isSelf }
        guard let contact = actions.contact(identityId) else {
            return eligibilityById[identityId] == false ? .missingDashPayKeys : .none
        }
        if contact.relationship == .established { return .established }
        if let hold = contact.hold { return .unsettled(hold) }
        return contact.relationship == .incoming ? .theyAskedUs : .alreadyRequested
    }

    /// The contact this screen is paying a request or an answer to now, if any.
    var payingContact: ContactItem? {
        busyIds.lazy.compactMap { self.actions.contact($0) }.first { $0.hold == .sending }
    }

    /// Asks once whether an identity can receive a classical request, the first
    /// time its row scrolls into view or its scan is verified, so the user sees
    /// "Can't receive contact requests" before the PIN prompt.
    func checkEligibilityIfNeeded(id: Data) {
        guard eligibilityById[id] == nil, !eligibilityInFlight.contains(id) else { return }
        eligibilityInFlight.insert(id)
        Task {
            defer { eligibilityInFlight.remove(id) }
            if let eligible = await actions.eligibility(id) { eligibilityById[id] = eligible }
        }
    }

    // MARK: Preview

    /// Asks what a request to `target`, or the answer to theirs, takes, for the
    /// sheet that shows it. Someone the user has, or has asked, needs neither,
    /// and a sheet that opened with the answer does not ask again.
    func loadPreview(for target: ContactCandidate) async {
        guard preview == .loading else { return }
        do {
            let loaded: ContactActionPreview?
            switch collision(identityId: target.identityId) {
            case .none: loaded = try await actions.preview(target.identityId)
            case .theyAskedUs: loaded = try await actions.previewAnswer(target.identityId)
            case .established, .alreadyRequested, .unsettled, .isSelf, .missingDashPayKeys: return
            }
            guard !Task.isCancelled, previewTarget == target else { return }
            // A request answered meanwhile makes the two contacts, and the
            // sheet says that instead.
            if let loaded { preview = .ready(loaded) }
        } catch {
            guard !Task.isCancelled, previewTarget == target else { return }
            preview = .failed(error.localizedDescription)
        }
    }

    func reloadPreview(for target: ContactCandidate) async {
        preview = .loading
        await loadPreview(for: target)
    }

    /// Closes the sheet; the action follows with `performQueuedAction()`.
    func choose(_ action: PreviewAction) {
        guard queuedAction == nil, let target = previewTarget else { return }
        queuedAction = (action, target)
        previewTarget = nil
    }

    func performQueuedAction() {
        // The sheet may have covered a message meanwhile.
        defer { showMissedNotice() }
        guard let (action, target) = queuedAction else { return }
        // Consumed first, so a repeated dismissal callback cannot start the
        // same action twice.
        queuedAction = nil
        // A sync may have changed the relationship while the sheet was closing.
        let collision = collision(identityId: target.identityId)
        switch action {
        case .send(let step):
            guard collision == .none else { return }
            send(to: target, agreed: step)
        case .accept(let step):
            guard collision == .theyAskedUs else { return }
            run(on: target) { await self.answer(target, agreed: step, from: $0) }
        case .enableDashPay:
            addKeys(for: target, with: actions.enableDashPay)
        case .addKeyExchangeKeys:
            addKeys(for: target, with: actions.addKeyExchangeKeys)
        }
    }

    /// Another try starts at the preview: what the request takes may have changed.
    func retryAfterNotice() {
        let target = noticeTarget
        notice = nil
        noticeTarget = nil
        previewTarget = target
    }

    /// Whether the notice on screen can lead to another try.
    var noticeOffersRetry: Bool {
        notice?.offersRetry == true && noticeTarget != nil
    }

    // MARK: Actions

    private func send(to target: ContactCandidate, agreed step: ContactRequestStep) {
        run(on: target) { ownerId in
            do {
                let outcome = try await self.actions.send(target, step)
                await self.show(outcome, of: .request, for: target, from: ownerId)
            } catch SwiftDashSDKContactsService.ServiceError.authCancelled {
                // The user backed out of the PIN prompt.
            } catch {
                await self.show(.of(error, sentOn: nil), of: .request, for: target, from: ownerId)
            }
        }
    }

    /// Accepts the request from `target`. An answer that is free goes out after
    /// the PIN; any other opens the sheet first, each time, so nothing is paid
    /// without the user's word.
    func accept(_ target: ContactCandidate) {
        run(on: target) { ownerId in
            do {
                guard let preview = try await self.actions.previewAnswer(target.identityId) else {
                    return await self.show(.alreadySent, of: .answer, for: target, from: ownerId)
                }
                guard preview.step != .classical || preview.hold != nil else {
                    return await self.answer(target, agreed: .classical, from: ownerId)
                }
                // Nothing was sent, so there is nothing to tell another screen,
                // and a sheet the user opened meanwhile stays.
                guard self.canShowNotice else { return }
                self.previewTarget = target
                self.preview = .ready(preview)
            } catch {
                await self.show(.of(error, sentOn: nil), of: .answer, for: target, from: ownerId)
            }
        }
    }

    private func answer(_ target: ContactCandidate, agreed step: ContactRequestStep, from ownerId: Data?) async {
        do {
            await show(try await actions.accept(target.identityId, step), of: .answer, for: target, from: ownerId)
        } catch SwiftDashSDKContactsService.ServiceError.authCancelled {
            // The user backed out of the PIN prompt.
        } catch {
            await show(.of(error, sentOn: nil), of: .answer, for: target, from: ownerId)
        }
    }

    /// Adds keys to the user's identity, then shows what the request takes with them.
    private func addKeys(for target: ContactCandidate, with add: @escaping @MainActor () async throws -> Void) {
        run(on: target) { _ in
            do {
                try await add()
                if self.isOnScreen { self.previewTarget = target }
            } catch SwiftDashSDKContactsService.ServiceError.authCancelled {
                // The user backed out of the PIN prompt.
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// `operation` gets the identity it runs for: the user can switch to
    /// another wallet while it runs.
    private func run(
        on target: ContactCandidate, _ operation: @escaping @MainActor (_ ownerId: Data?) async -> Void
    ) {
        guard busyIds.insert(target.identityId).inserted else { return }
        let ownerId = ownIdentityId()
        Task {
            await operation(ownerId)
            busyIds.remove(target.identityId)
        }
    }

    private func show(
        _ outcome: ContactActionOutcome, of action: ContactActionNotice.Action,
        for target: ContactCandidate, from ownerId: Data?
    ) async {
        // Another wallet's screen says nothing about it.
        let isCurrentOwner = ownIdentityId() == ownerId
        let name = target.fullName.withoutDashSuffix
        if let notice = ContactActionNotice(
            outcome: outcome, of: action, contactId: target.identityId, name: name) {
            guard isCurrentOwner, canShowNotice else { return actions.keepNotice(notice, ownerId) }
            noticeTarget = target
            self.notice = notice
            return
        }
        busyIds.remove(target.identityId)
        guard isCurrentOwner else { return }
        guard action == .request else {
            acceptedId = target.identityId
            return
        }
        sentToUsername = name
        try? await Task.sleep(for: .seconds(2.5))
        // Another request may have replaced the card meanwhile.
        if sentToUsername == name { sentToUsername = nil }
    }
}
