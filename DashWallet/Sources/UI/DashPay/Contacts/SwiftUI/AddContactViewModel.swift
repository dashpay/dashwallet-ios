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

#if DASHPAY
import Combine
import SwiftDashSDK
import SwiftUI
import UIKit

/// What Add contact reads and writes.
@MainActor
protocol AddContactService: UsernameLookup {
    var contacts: [ContactItem] { get }
    var incomingRequests: [ContactItem] { get }
    var outgoingRequests: [ContactItem] { get }
    /// The identity the three lists were built for; nil when they are empty for want of one.
    var listsOwner: Data? { get }

    /// Fires before any of the three lists changes.
    var changes: AnyPublisher<Void, Never> { get }
    /// The senders whose request an Accept or Ignore is answering, from any screen.
    var answeringRequests: AnyPublisher<Set<Data>, Never> { get }

    func contactItem(for identityId: Data) -> ContactItem?
    /// Re-reads the three lists from the local store.
    func refresh()
    func contactRequestEligibility(for identityIds: [Data]) async -> [Data: Bool]
    /// `authorized` runs once the PIN gate has passed.
    func sendContactRequest(
        to recipientId: Data, usernameHint: String?, authorized: @MainActor () -> Void) async throws
    func acceptContactRequest(from senderId: Data, authorized: @MainActor () -> Void) async throws
}

extension SwiftDashSDKContactsService: AddContactService {
    var changes: AnyPublisher<Void, Never> { objectWillChange.map { _ in }.eraseToAnyPublisher() }
    var answeringRequests: AnyPublisher<Set<Data>, Never> { Self.answering.eraseToAnyPublisher() }
}

/// What Add contact can tell about the screen it lives in, and the alert it shows there.
@MainActor
protocol AddContactSurface: AnyObject {
    /// Nothing is over the screen, whoever presented it, and nothing over it is still moving.
    var isClear: Bool { get }
    /// Presents now if clear, otherwise does nothing and answers false.
    func showError(_ message: String) -> Bool
}

/// UIKit's own answer: the screen did not present the PIN prompt or the Send flow of a scanned payment code.
final class AddContactScreenSurface: AddContactSurface {
    private let anchor: QRScanPresenterAnchor
    private let isAppInFront: @MainActor (UIWindow) -> Bool

    init(anchor: QRScanPresenterAnchor, isAppInFront: @escaping @MainActor (UIWindow) -> Bool) {
        self.anchor = anchor
        self.isAppInFront = isAppInFront
    }

    /// Neither the lock screen, which lives in a window of its own, nor a system prompt is over the app.
    static func isAppInFront(_ window: UIWindow) -> Bool {
        window.windowScene?.activationState == .foregroundActive && isLockScreenOut
    }

    /// The lock screen is down, and the root has decided that for this activation.
    static var isLockScreenOut: Bool {
        !WalletLifecycleOverlayPresenter.shared.lockScreenVisible
            && !WalletLifecycleOverlayPresenter.shared.lockDecisionPending
    }

    var isClear: Bool {
        guard let controller = anchor.controller, let window = controller.view.window else { return false }
        return controller.presentedViewController == nil && !controller.isInDismissal
            && controller.transitionCoordinator == nil
            && isAppInFront(window)
    }

    func showError(_ message: String) -> Bool {
        guard isClear, let controller = anchor.controller else { return false }
        let alert = UIAlertController(
            title: String(localized: "Error", comment: "Title of an error alert. Noun."), message: message,
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(
            title: String(localized: "OK",
                          comment: "Button that closes an alert or message after the user has read it."),
            style: .cancel))
        controller.present(alert, animated: true)
        return true
    }
}

/// A screen's errors, one at a time and each only once nothing is over the screen (pay-any-username AC-09): none
/// replaces another, and none closes what the screen presents.
@MainActor
final class ScreenErrors {
    /// Where the screen sits.
    let anchor: QRScanPresenterAnchor
    /// What the screen knows to be coming over it before UIKit does.
    var mayShow: () -> Bool = { true }
    private let surface: AddContactSurface
    private let retryDelay: Duration
    private var waiting: [String] = []
    private var watchTask: Task<Void, Never>?

    init(surface: AddContactSurface? = nil, retryDelay: Duration = .milliseconds(200)) {
        let anchor = QRScanPresenterAnchor()
        self.anchor = anchor
        self.surface = surface
            ?? AddContactScreenSurface(anchor: anchor, isAppInFront: AddContactScreenSurface.isAppInFront)
        self.retryDelay = retryDelay
    }

    func raise(_ message: String) {
        waiting.append(message)
        guard watchTask == nil else { return }
        watchTask = Task { [weak self] in
            while !Task.isCancelled, let delay = self?.showNextAndRetryDelay() {
                try? await Task.sleep(for: delay)
            }
        }
    }

    /// nil once nothing waits.
    private func showNextAndRetryDelay() -> Duration? {
        if let message = waiting.first, mayShow(), surface.showError(message) { waiting.removeFirst() }
        guard !waiting.isEmpty else {
            watchTask = nil
            return nil
        }
        return retryDelay
    }
}

/// The state of Add contact: the search, the requests, the scanned code, and what is waiting to be shown. The
/// screen shows something of its own (an error, a verified scan's preview) only from `release()`: never inside the
/// event that asked for it, and only while nothing is over the screen (pay-any-username AC-08, AC-09). Otherwise it
/// waits, and `release()` looks again until it can.
@MainActor
final class AddContactViewModel: ObservableObject {
    /// What the screen presents over itself. The pay choice and the payment run over the preview.
    enum Cover: Equatable {
        case preview(ContactCandidate)
        case scanner
        case myQR
    }

    /// The action picked on a row or a preview, run once any preview has closed: the PIN prompt is never presented from
    /// a controller that is disappearing.
    enum PreviewAction {
        case send(ContactCandidate)
        case accept(ContactCandidate)

        var target: ContactCandidate {
            switch self {
            case .send(let target), .accept(let target): return target
            }
        }
    }

    @Published var query: String {
        didSet { if query != oldValue { scheduleSearch() } }
    }

    @Published private(set) var results: [ContactCandidate] = []
    @Published private(set) var isSearching = false
    /// The query `results` answer.
    private var resultsPrefix = ""
    /// identityId → can receive a contact request. Absent = unknown: the row stays actionable and the send path
    /// surfaces the real error.
    @Published private(set) var eligibilityById: [Data: Bool] = [:]
    @Published private(set) var sendingIds: Set<Data> = [] {
        didSet { wake() }
    }

    @Published private var answeringIds: Set<Data> = []
    private var answeringCancellable: AnyCancellable?

    /// A request to or from this person is picked, running, or being answered on another screen: its row and preview
    /// offer no second tap.
    func isBusy(_ identityId: Data) -> Bool {
        sendingIds.contains(identityId) || answeringIds.contains(identityId)
            || queuedAction?.target.identityId == identityId
    }

    /// Username of the recipient of a just-sent request: the success card.
    @Published private(set) var sentToUsername: String? {
        didSet { wake() }
    }

    /// A scanned user code is being checked against Platform.
    @Published private(set) var isVerifyingScan = false

    @Published private(set) var cover: Cover? {
        didSet { wake() }
    }

    /// Where the screen sits, for `surface` and for the flow a scanned code is routed to.
    let anchor: QRScanPresenterAnchor

    /// Who raised a waiting error. A newer search or scan replaces its own; every request keeps its own.
    private enum ErrorSource {
        case search, scan, request
    }

    @Published private var queuedAction: PreviewAction?
    private var waitingErrors: [(source: ErrorSource, message: String)] = []
    /// Requests whose PIN may still come up.
    @Published private var authorizingIds: Set<Data> = [] {
        didSet { wake() }
    }
    private var waitingScan: ContactCandidate?
    private var scannedLink: DashPayUserLink?
    private var redirect: QRScanResult?
    private var watchTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var scanTask: Task<Void, Never>?
    private var eligibilityInFlight: Set<Data> = []
    private var serviceChanges: AnyCancellable?

    private let service: AddContactService
    private let surface: AddContactSurface
    private let ownIdentity: @MainActor () -> KnownCurrentIdentity
    /// Whom the screen was opened for, or the first identity known after that: nothing held is shown or started for
    /// another one.
    private var openedFor: Data?
    /// The last identity read was another one, or none.
    private var identityChanged = false
    private let normalize: @MainActor (String) -> String?
    private let searchDelay: Duration
    private let sentCardTime: Duration
    private let retryDelay: Duration

    /// `scannedLink` is a user code scanned elsewhere (the payment scanner): verified on the first appearance.
    init(
        initialQuery: String = "", scannedLink: DashPayUserLink? = nil, service: AddContactService? = nil,
        surface: AddContactSurface? = nil,
        isAppInFront: @escaping @MainActor (UIWindow) -> Bool = AddContactScreenSurface.isAppInFront,
        ownIdentity: @escaping @MainActor () -> KnownCurrentIdentity = {
            DWCurrentUserIdentityInfo.shared.knownCurrentIdentity()
        },
        normalize: @escaping @MainActor (String) -> String? = {
            try? SwiftDashSDKHost.shared.sdk?.dpnsNormalizeLabel($0)
        },
        searchDelay: Duration = .milliseconds(300), sentCardTime: Duration = .milliseconds(2500),
        retryDelay: Duration = .milliseconds(200)
    ) {
        let anchor = QRScanPresenterAnchor()
        self.anchor = anchor
        self.surface = surface ?? AddContactScreenSurface(anchor: anchor, isAppInFront: isAppInFront)
        self.retryDelay = retryDelay
        query = initialQuery
        self.scannedLink = scannedLink
        self.service = service ?? SwiftDashSDKContactsService.shared
        self.ownIdentity = ownIdentity
        if case .identity(let identityId) = ownIdentity() {
            openedFor = identityId
        }
        self.normalize = normalize
        self.searchDelay = searchDelay
        self.sentCardTime = sentCardTime
        serviceChanges = self.service.changes.sink { [weak self] in
            self?.objectWillChange.send()
            // A rebuild can leave the lists empty, and only the screen asks for them again.
            self?.wake()
        }
        answeringCancellable = self.service.answeringRequests.sink { [weak self] senders in
            self?.answeringIds = senders
        }
    }

    /// Something waits for the screen.
    var isWatching: Bool { watchTask != nil }

    var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

    // MARK: Screen

    func appeared() {
        wake()
        if !trimmedQuery.isEmpty { scheduleSearch() }
        // Once only: `onAppear` runs again whenever the screen's own scanner closes.
        if let link = scannedLink {
            scannedLink = nil
            verify(link)
        }
    }

    func open(_ target: ContactCandidate) { present(.preview(target)) }

    func showScanner() { present(.scanner) }

    func showMyQR() { present(.myQR) }

    /// A request has been picked and its PIN may still come up: nothing else opens until then, and the result rows
    /// and the My QR and Scan QR buttons are disabled.
    var isAwaitingPIN: Bool { queuedAction != nil || !authorizingIds.isEmpty }

    private func present(_ wanted: Cover) {
        guard !isAwaitingPIN else {
            DWLogger.log("Add contact: tap refused, a request is already under way")
            return
        }
        cover = wanted
    }

    /// The presented sheet or cover was asked to close.
    func closeCover() { cover = nil }

    /// The presented sheet or cover has finished closing.
    func coverDismissed() {
        // Looks now: the watch may be asleep between two looks.
        watchTask?.cancel()
        watchTask = nil
        wake()
    }

    // MARK: Showing

    /// Looks on a later turn, and again every `retryDelay` while something waits: nothing tells the screen that a
    /// controller it did not present has gone.
    private func wake() {
        guard watchTask == nil else { return }
        watchTask = Task { [weak self] in
            while !Task.isCancelled, let delay = self?.releaseAndRetryDelay() {
                try? await Task.sleep(for: delay)
            }
        }
    }

    /// nil once nothing waits.
    private func releaseAndRetryDelay() -> Duration? {
        if isWaitingForPeople { _ = readPeople() }
        release()
        guard queuedAction != nil || !waitingErrors.isEmpty || waitingScan != nil || isWaitingForPeople else {
            watchTask = nil
            return nil
        }
        return retryDelay
    }

    private func release() {
        guard cover == nil else { return }
        // The queued request starts first, so a waiting scan cannot open between the preview and its PIN.
        if queuedAction != nil {
            if surface.isClear, readPeople() { performQueuedAction() }
            return
        }
        // A request may raise its PIN, and a routed code is about to open its flow.
        guard authorizingIds.isEmpty, redirect == nil else { return }
        if let error = waitingErrors.first {
            if surface.isClear, readPeople(), surface.showError(error.message) { waitingErrors.removeFirst() }
            return
        }
        // The scan's preview also waits for the request and its success card.
        guard sendingIds.isEmpty, sentToUsername == nil, waitingScan != nil, surface.isClear, readPeople(),
              let scanned = waitingScan else { return }
        waitingScan = nil
        DWLogger.log("Add contact: scanned preview shown")
        cover = .preview(scanned)
    }

    /// The lists are the ones of the identity the screen opened for.
    private var knowsPeople: Bool { openedFor != nil && service.listsOwner == openedFor }

    private var isWaitingForPeople: Bool { !knowsPeople && !identityChanged }

    /// Reads the identity and the lists again, before anything held is shown or started. False while the identity is
    /// unknown or the lists cannot be read; for another identity, or none, what is held is dropped.
    private func readPeople() -> Bool {
        switch ownIdentity() {
        case .unknown:
            return false
        case .identity(let identityId) where openedFor == nil || openedFor == identityId:
            openedFor = identityId
            identityChanged = false
            service.refresh()
            return knowsPeople
        case .identity, .none:
            if queuedAction != nil || !waitingErrors.isEmpty || waitingScan != nil {
                DWLogger.log("Add contact: held items dropped, the identity changed")
            }
            identityChanged = true
            queuedAction = nil
            waitingErrors = []
            waitingScan = nil
            return false
        }
    }

    private func raise(_ message: String, from source: ErrorSource) {
        if source != .request { dropError(from: source) }
        waitingErrors.append((source, message))
        wake()
    }

    private func dropError(from source: ErrorSource) {
        waitingErrors.removeAll { $0.source == source }
    }

    // MARK: Scan

    /// The scanner's result. It closes, then a payment or invitation code is routed away (`takeRedirect`).
    func scanned(_ result: QRScanResult) {
        cover = nil
        switch result {
        case .dashPayUser(let link):
            verify(link)
        case .payment, .invitation:
            dropScan()
            redirect = result
        case .dashConnect, .text:
            // The contact scanner produces neither.
            break
        }
    }

    /// The accepted redirect, once.
    func takeRedirect() -> QRScanResult? {
        defer { redirect = nil }
        return redirect
    }

    /// A newer scan replaces the one being checked and the one waiting.
    private func dropScan() {
        if isVerifyingScan || waitingScan != nil {
            DWLogger.log("Add contact: scanned user code dropped for a newer code")
        }
        scanTask?.cancel()
        scanTask = nil
        waitingScan = nil
        redirect = nil
        dropError(from: .scan)
        isVerifyingScan = false
    }

    /// Exact DPNS resolution that must return the scanned identity, never the code's own claim. The search field is
    /// left untouched.
    private func verify(_ link: DashPayUserLink) {
        dropScan()
        isVerifyingScan = true
        DWLogger.log("Add contact: scanned user code, checking")
        scanTask = Task {
            defer {
                // A cancelled task's replacement owns the spinner.
                if !Task.isCancelled { isVerifyingScan = false }
            }
            do {
                let ownerId = try await service.resolveUsername(link.username)
                guard !Task.isCancelled else { return }
                // The name is the one the identity registered, never the code's spelling of it: a look-alike
                // («a1ice» for «alice») resolves all the same.
                var registered: String?
                if ownerId == link.identityId {
                    registered = try await UsernameSearch.registeredName(
                        for: link.username, of: link.identityId, lookup: service, normalize: normalize)
                }
                guard !Task.isCancelled else { return }
                guard let registered else {
                    DWLogger.log("Add contact: scanned user code not verified")
                    raise(String(
                        // swiftlint:disable:next line_length
                        localized: "\(link.username) couldn't be verified on the Dash network. The QR code may be outdated.",
                        // swiftlint:disable:next line_length
                        comment: "DashPay › Add contact: error after scanning a user's QR code whose username does not match its account. %@ = the scanned username."), from: .scan)
                    return
                }
                checkEligibility(id: link.identityId)
                DWLogger.log("Add contact: scanned user code verified")
                waitingScan = ContactCandidate(identityId: link.identityId, fullName: registered)
                wake()
            } catch {
                guard !Task.isCancelled else { return }
                DWLogger.log("Add contact: scanned user code check failed, \(AppLogMessage.errorSummary(error))")
                raise(error.localizedDescription, from: .scan)
            }
        }
    }

    // MARK: Search

    private func scheduleSearch() {
        searchTask?.cancel()
        dropError(from: .search)
        let prefix = trimmedQuery
        // A row can be opened, accepted or paid, so it never outlives the query it answered. The same query searched
        // again (the screen coming back, a space typed after it) keeps its rows.
        if prefix != resultsPrefix { results = [] }
        guard prefix.count >= 2 else {
            results = []
            isSearching = false
            return
        }
        // From the keystroke, not the lookup: nothing was «not found» during the pause.
        isSearching = true
        searchTask = Task {
            // Debounce keystrokes; cancelled by the next change.
            try? await Task.sleep(for: searchDelay)
            guard !Task.isCancelled else { return }
            // A cancelled search's replacement owns the spinner.
            defer { if !Task.isCancelled { isSearching = false } }
            do {
                // Ten names, the SDK's own default. Eligibility is resolved per visible row.
                let found = try await service.findUsernames(prefix: prefix, limit: 10)
                guard !Task.isCancelled else { return }
                resultsPrefix = prefix
                results = found.map { ContactCandidate(identityId: $0.identityId, fullName: $0.username) }
            } catch {
                guard !Task.isCancelled else { return }
                results = []
                raise(error.localizedDescription, from: .search)
            }
        }
    }

    // MARK: Relationship

    func collision(identityId: Data) -> AddContactScreen.Collision {
        if openedFor == identityId { return .isSelf }
        guard knowsPeople else { return .unknown }
        if service.contacts.contains(where: { $0.contactIdentityId == identityId }) {
            return .established
        }
        if service.outgoingRequests.contains(where: { $0.contactIdentityId == identityId }) {
            return .alreadyRequested
        }
        if service.incomingRequests.contains(where: { $0.contactIdentityId == identityId }) {
            return .theyAskedUs
        }
        if eligibilityById[identityId] == false { return .missingDashPayKeys }
        return .none
    }

    func contactItem(for identityId: Data) -> ContactItem? {
        knowsPeople ? service.contactItem(for: identityId) : nil
    }

    /// Whether one identity can receive a contact request (DIP-15 needs the recipient's DashPay keys), read once per
    /// identity.
    func checkEligibility(id: Data) {
        guard eligibilityById[id] == nil, !eligibilityInFlight.contains(id) else { return }
        eligibilityInFlight.insert(id)
        Task {
            defer { eligibilityInFlight.remove(id) }
            let checked = await service.contactRequestEligibility(for: [id])
            eligibilityById.merge(checked) { _, new in new }
        }
    }

    // MARK: Actions

    /// The one way a Send or an Accept starts, from a row or the preview: the preview closes, and `release()` runs
    /// the action once the screen is clear and the relationship can be read. One picked request at a time.
    func queue(_ action: PreviewAction) {
        if !isAwaitingPIN, !isBusy(action.target.identityId) {
            queuedAction = action
        } else {
            DWLogger.log("Add contact: tap refused, a request is already under way")
        }
        cover = nil
    }

    private func performQueuedAction() {
        guard let action = queuedAction else { return }
        // Consumed first, so a repeated dismissal cannot dispatch it twice.
        queuedAction = nil
        switch action {
        case .send(let target):
            // The relationship may have changed while the preview was closing.
            switch collision(identityId: target.identityId) {
            case .none:
                send(to: target)
            case .missingDashPayKeys:
                raise(String(
                    localized: "This user hasn't set up the keys needed to receive contact requests yet.",
                    // swiftlint:disable:next line_length
                    comment: "DashPay › Add contact: explanation, and an error after a tap, for a user whose account cannot receive contact requests yet."), from: .request)
            case .established, .alreadyRequested, .theyAskedUs, .isSelf, .unknown:
                break
            }
        case .accept(let target):
            guard case .theyAskedUs = collision(identityId: target.identityId) else { return }
            accept(target)
        }
    }

    private func send(to target: ContactCandidate) {
        guard eligibilityById[target.identityId] != false else { return }
        guard !sendingIds.contains(target.identityId) else { return }
        sendingIds.insert(target.identityId)
        authorizingIds.insert(target.identityId)
        Task {
            defer {
                authorizingIds.remove(target.identityId)
                sendingIds.remove(target.identityId)
            }
            do {
                try await service.sendContactRequest(
                    to: target.identityId, usernameHint: target.fullName,
                    authorized: { [weak self] in self?.authorizingIds.remove(target.identityId) })
                let username = target.fullName.withoutDashSuffix
                withAnimation { sentToUsername = username }
                try? await Task.sleep(for: sentCardTime)
                // Another send may have replaced the card: only this recipient's own timer clears it.
                if sentToUsername == username {
                    withAnimation { sentToUsername = nil }
                }
            } catch SwiftDashSDKContactsService.ServiceError.authCancelled {
                // The payer backed out of the PIN prompt.
            } catch {
                raise(error.localizedDescription, from: .request)
            }
        }
    }

    private func accept(_ target: ContactCandidate) {
        guard !sendingIds.contains(target.identityId) else { return }
        sendingIds.insert(target.identityId)
        authorizingIds.insert(target.identityId)
        Task {
            defer {
                authorizingIds.remove(target.identityId)
                sendingIds.remove(target.identityId)
            }
            do {
                try await service.acceptContactRequest(
                    from: target.identityId,
                    authorized: { [weak self] in self?.authorizingIds.remove(target.identityId) })
            } catch SwiftDashSDKContactsService.ServiceError.authCancelled {
                // The payer backed out of the PIN prompt.
            } catch {
                raise(error.localizedDescription, from: .request)
            }
        }
    }
}
#endif
