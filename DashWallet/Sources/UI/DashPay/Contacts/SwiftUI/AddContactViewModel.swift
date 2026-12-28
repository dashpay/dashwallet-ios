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

// MARK: - AddContactViewModel

/// The actions of the Add Contact screen: what a request to someone takes, the
/// request itself, the answer to theirs, and the keys the user's own identity
/// may need first.
@MainActor
final class AddContactViewModel: ObservableObject {
    /// The contacts service, injected so tests run without an SDK.
    struct Actions {
        var preview: @MainActor (_ contactId: Data) async throws -> ContactActionPreview = {
            try await SwiftDashSDKContactsService.shared.previewContactRequest(to: $0)
        }
        var send: @MainActor (_ contact: ContactCandidate, _ agreed: ContactRequestStep) async throws -> ContactActionOutcome = {
            try await SwiftDashSDKContactsService.shared.sendContactRequest(
                to: $0.identityId, usernameHint: $0.fullName, agreed: $1)
        }
        var accept: @MainActor (_ contactId: Data) async throws -> Void = {
            try await SwiftDashSDKContactsService.shared.acceptContactRequest(from: $0)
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
        var keepNotice: @MainActor (ContactActionNotice) -> Void = {
            SwiftDashSDKContactsService.shared.keepNotice($0)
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
        case accept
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
        guard isOnScreen, notice == nil, let missed = service.missedNotice else { return }
        noticeTarget = nil
        notice = missed
        service.dropMissedNotice()
    }

    // MARK: Relationship

    func collision(identityId: Data) -> Collision {
        if ownIdentityId() == identityId { return .isSelf }
        if service.contacts.contains(where: { $0.contactIdentityId == identityId }) { return .established }
        if service.outgoingRequests.contains(where: { $0.contactIdentityId == identityId }) { return .alreadyRequested }
        if service.incomingRequests.contains(where: { $0.contactIdentityId == identityId }) { return .theyAskedUs }
        if let hold = service.unsettledRequests.first(where: { $0.contactIdentityId == identityId })?.hold {
            return .unsettled(hold)
        }
        return eligibilityById[identityId] == false ? .missingDashPayKeys : .none
    }

    /// The contact this screen is paying a request to now, if any.
    var payingContact: ContactItem? {
        service.unsettledRequests.first { $0.hold == .sending && busyIds.contains($0.contactIdentityId) }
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

    /// Asks what a request to `target` takes, for the sheet that shows it.
    /// Someone the user has, or has asked, needs no answer.
    func loadPreview(for target: ContactCandidate) async {
        guard collision(identityId: target.identityId) == .none else { return }
        preview = .loading
        do {
            let loaded = try await actions.preview(target.identityId)
            guard !Task.isCancelled, previewTarget == target else { return }
            preview = .ready(loaded)
        } catch {
            guard !Task.isCancelled, previewTarget == target else { return }
            preview = .failed(error.localizedDescription)
        }
    }

    /// Closes the sheet; the action follows with `performQueuedAction()`.
    func choose(_ action: PreviewAction) {
        guard queuedAction == nil, let target = previewTarget else { return }
        queuedAction = (action, target)
        previewTarget = nil
    }

    func performQueuedAction() {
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
        case .accept:
            guard collision == .theyAskedUs else { return }
            accept(target)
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
        run(on: target) {
            do {
                let outcome = try await self.actions.send(target, step)
                await self.show(outcome, for: target)
            } catch SwiftDashSDKContactsService.ServiceError.authCancelled {
                // The user backed out of the PIN prompt.
            } catch {
                await self.show(.of(error, sentOn: nil), for: target)
            }
        }
    }

    func accept(_ target: ContactCandidate) {
        run(on: target) {
            do {
                try await self.actions.accept(target.identityId)
            } catch SwiftDashSDKContactsService.ServiceError.authCancelled {
                // The user backed out of the PIN prompt.
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// Adds keys to the user's identity, then shows what the request takes with them.
    private func addKeys(for target: ContactCandidate, with add: @escaping @MainActor () async throws -> Void) {
        run(on: target) {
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

    private func run(on target: ContactCandidate, _ operation: @escaping @MainActor () async -> Void) {
        guard busyIds.insert(target.identityId).inserted else { return }
        Task {
            await operation()
            busyIds.remove(target.identityId)
        }
    }

    private func show(_ outcome: ContactActionOutcome, for target: ContactCandidate) async {
        let name = target.fullName.withoutDashSuffix
        if let notice = ContactActionNotice(outcome: outcome, contactId: target.identityId, name: name) {
            guard isOnScreen else { return actions.keepNotice(notice) }
            noticeTarget = target
            self.notice = notice
            return
        }
        busyIds.remove(target.identityId)
        sentToUsername = name
        try? await Task.sleep(for: .seconds(2.5))
        // Another request may have replaced the card meanwhile.
        if sentToUsername == name { sentToUsername = nil }
    }
}
