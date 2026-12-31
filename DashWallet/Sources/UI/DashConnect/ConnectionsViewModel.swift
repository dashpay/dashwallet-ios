//
//  ConnectionsViewModel.swift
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
import UIKit

private let logger = AppLogger(category: "connections-view-model")

struct ConnectionsScreenMessage: Identifiable, Equatable {
    enum Kind: String {
        case error
        case success
        /// A disconnect that ended with something to tell: neither a
        /// failure nor a plain success.
        case notice
    }

    let kind: Kind
    let text: String

    var id: String {
        "\(kind.rawValue):\(text)"
    }

    var title: String {
        switch kind {
        case .error:
            return String(localized: "Error", comment: "Title of an error alert. Noun.")
        case .success:
            return String(localized: "Success", comment: "DashConnect › Connections screen: title of the message after an action succeeded. A noun.")
        case .notice:
            return String(localized: "Disconnected",
                comment: "DashConnect › Connections: title of the message after a disconnect that has more to tell. A past participle: the app was disconnected.")
        }
    }
}

/// The tabs of the Connections page.
enum ConnectionsTab: CaseIterable {
    case active
    case disconnected
    case expired
}

/// A connection as its sheet shows it: a row of the page, or an app
/// disconnected earlier.
struct ConnectionSheetItem: Identifiable, Equatable {
    let id: String
    let name: String
    let url: String
    let status: ConnectionStatus
    /// The page's row, which a disconnect acts on; `nil` for a disconnected app.
    let connection: DAppConnection?
    /// What was recorded of a disconnected app; `nil` for a row.
    let entry: DisconnectedConnection?
    /// The wallet, network and endpoint the item was published for.
    let scope: String?

    var disconnectedAt: Date? { entry?.disconnectedAt }
}

@MainActor
final class ConnectionsViewModel: ObservableObject {
    /// The wallet a held request came to: its network, and the active
    /// wallet's id once one is open (nil before a first launch opens it).
    struct WalletScope: Equatable {
        /// The chain: `activeChain` when built for the app.
        let network: String
        let walletId: String?

        /// The active chain: the network, and on devnet its configured name,
        /// since two devnets are two chains where one seed has the same
        /// wallet id. The tab bar's More stack is kept by the same value.
        static var activeChain: String { WalletEnvironment.network?.persistenceScope ?? "" }

        /// Whether a request held under this scope goes on under `now`: same
        /// network, and the same wallet, or the first one to open if none was
        /// open when it came.
        func admits(_ now: WalletScope) -> Bool {
            network == now.network && (walletId == nil || walletId == now.walletId)
        }
    }

    /// What the wallet knows of the active identity's usernames.
    enum UsernameState: Equatable {
        case present
        case missing
        /// The names are not read yet.
        case unknown
    }

    @Published private(set) var connections: [DAppConnection] = []
    /// The rows were delivered once: until then nothing is known to be
    /// connected or not.
    @Published private(set) var hasReadRows = false
    @Published var selectedTab: ConnectionsTab = .active
    /// The apps disconnected on this wallet.
    @Published private(set) var history: [DisconnectedConnection] = []
    /// The wallet, network and endpoint the rows and the history were
    /// published for.
    private var listedScope: String?
    /// What the last action from the connection sheet ended in, shown on
    /// the sheet: an alert of the page cannot appear over it.
    @Published var connectionSheetMessage: ConnectionsScreenMessage?
    /// The connection whose sheet is up.
    @Published var shownConnection: ConnectionSheetItem?
    /// What that sheet shows beyond the row; `nil` while it is read, or when
    /// it could not be read (`shownDetailsFailed`, which also says a refresh
    /// of details already shown failed).
    @Published private(set) var shownDetails: ConnectionDetails?
    @Published private(set) var shownDetailsFailed = false
    /// The lines of what the shown connection's app was given and was not;
    /// `nil` while unknown.
    var shownGrantedLines: [String]? {
        guard let item = shownConnection, let access = shownDetails?.access(shownAs: item.status) else {
            return nil
        }
        return DashConnectPermissionText.granted(
            access.granted, appLabel: item.name,
            tense: item.status == .expired || item.status == .disconnected ? .past : .present)
    }

    /// Each of the shown connection's keys with what is left of its budget,
    /// as the sheet lists them; `nil` while unknown or not read.
    var shownFundingLines: [(title: String, value: String)]? {
        guard let funding = shownDetails?.keyFunding else { return nil }
        return funding.map { key in
            let title = key.isProfileKey
                ? String(localized: "DashPay profile key", comment: "DashConnect connection sheet: a key's budget line")
                : String(localized: "App key", comment: "DashConnect connection sheet: a key's budget line")
            guard let total = key.totalBudget else {
                return (title, String(
                    localized: "No limit", comment: "DashConnect connection sheet: a key with no spending limit"))
            }
            guard let remaining = key.remaining else {
                return (title, String(localized: "Maximum of \(PlatformCreditsFormatter.dashString(total))",
                    comment: "DashConnect › approval sheet and connection details sheet: a spending limit. %@ = an amount with unit (e.g. 0.5 DASH)."))
            }
            return (title, String(localized: "\(PlatformCreditsFormatter.dashString(remaining)) left of \(PlatformCreditsFormatter.dashString(total))",
                comment: "DashConnect › connection details: what is left of an app key's budget. First %@ = the amount left, second %@ = the whole budget (e.g. 0.5 DASH)."))
        }
    }

    /// Platform could not be read for what is left of the keys' budgets.
    var shownFundingFailed: Bool { shownDetails?.fundingReadFailed == true }

    /// When the shown connection was made.
    var shownConnectedAt: Date? {
        guard let item = shownConnection else { return nil }
        if let entry = item.entry { return entry.connectedAt }
        return shownDetails?.connectedAt
    }

    /// Counts the reads of the shown sheet's details, and its closing: only
    /// the latest read is shown.
    private var detailsReadNumber = 0

    /// The sheet was opened by a row's Disconnect: it asks at once.
    private(set) var shownAsksToDisconnect = false

    var shownWithheldLines: [String] { DashConnectPermissionText.withheld }
    @Published private(set) var featureUnavailable: Bool
    /// The wallet has no username: a page with nothing connected offers to
    /// create one, and a login request that arrives is not approved
    /// (`answerWithoutUsername`).
    @Published private(set) var needsUsername: Bool
    /// The active identity's names are not read yet: a login request is
    /// not taken or approved until they are, and is not told to create one.
    private(set) var usernameUnknown = false
    /// A request that came while the names were unread waits for them
    /// (`holdUntilTheUsernameIsRead`); the page shows it is working.
    @Published private(set) var isWaitingForUsername = false
    /// The waiting request. A newer one replaces it.
    private var heldRequest: (content: String, byLink: Bool, walletScope: WalletScope)?
    /// Which hold `heldRequest` is: a check that finishes after a newer
    /// request replaced it does nothing.
    private var heldRequestGeneration = 0
    /// The held request read as a request for this network: only then may
    /// it ask for the names' read, whose recovery runs are capped.
    private var heldRequestParsed = false
    /// The held request already asked for a read that started: it asks for
    /// one at most, so a link waiting through an outage leaves the capped
    /// recovery runs to the next link the user sends.
    private var heldRequestAskedForARead = false
    private var usernameReadWait: Task<Void, Never>?
    /// How long a held request waits for the names before it is refused.
    private let usernameReadTimeout: Duration
    @Published var pendingRequest: ConnectionRequest? {
        didSet {
            DashConnectInbox.shared.isConnecting = pendingRequest != nil
            // Terms belong to one request, by its ephemeral key: a sheet for
            // another request starts from its defaults; the same request
            // rebuilt keeps what the user chose, also across a rebuild that
            // could not tell its login for a while.
            // A request resolved again reads Platform's time again.
            let platformTime = pendingRequest?.login.grantPlan?.platformTimeMs
            if platformTime != oldValue?.login.grantPlan?.platformTimeMs {
                platformTimeResolved = platformTime.map { (platform: Self.date(ms: $0), phone: now()) }
            }
            if let plan = pendingRequest?.login.grantPlan, plan.appEphemeralPubKeyHash != termsRequestHash {
                termsRequestHash = plan.appEphemeralPubKeyHash
                approvalTerms = AppConnect.defaultTerms(for: plan, now: termsStart)
            } else if pendingRequest == nil {
                termsRequestHash = nil
                approvalTerms = nil
            }
            approveNeedsTopUp = false
            if pendingRequest == nil { anotherRequestNote = nil }
            smallestFundingLimit = pendingRequest?.login.grantPlan.flatMap(AppConnect.smallestFundingLimit)
        }
    }
    /// The smallest funding limit every key of the pending v2 request can
    /// share; read once per request (`AppConnect.smallestFundingLimit`).
    private var smallestFundingLimit: UInt64?
    /// The proved Platform time the pending v2 request was resolved at, and
    /// this phone's clock then; `nil` without one.
    private var platformTimeResolved: (platform: Date, phone: Date)?

    /// What the sheet sets and bounds expiries from: the Platform time the
    /// request was resolved at, which the approval's own read of Platform
    /// time is never earlier than, so an expiry in bounds here is in bounds
    /// there; this phone's clock for a request without one.
    private var termsStart: Date { platformTimeResolved?.platform ?? now() }

    /// Whether an expiry has gone by: the Platform time the request was
    /// resolved at, moved on by this phone's clock since. The approval
    /// checks again at Platform's time.
    private var termsNow: Date {
        guard let resolved = platformTimeResolved else { return now() }
        return resolved.platform.addingTimeInterval(max(0, now().timeIntervalSince(resolved.phone)))
    }

    /// Moves the sheet's Platform time up to `platformTime` when it is
    /// behind, from this phone's clock now.
    private func platformTimeIsAtLeast(_ platformTime: Date) {
        platformTimeResolved = (platform: max(termsNow, platformTime), phone: now())
    }

    private static func date(ms: UInt64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
    }
    /// The funding limit and expiry the user set for the pending v2 request;
    /// `nil` for any other request.
    @Published private(set) var approvalTerms: AppConnect.ConnectionTerms?
    /// The request `approvalTerms` were set for.
    private var termsRequestHash: Data?
    /// The last approve attempt stopped because the identity's balance
    /// cannot pay to register the keys or to publish the response; the
    /// sheet offers a top-up.
    @Published private(set) var approveNeedsTopUp = false
    /// An approval or a retry of the request on screen in flight. Its
    /// start and its end both clear the refusal of another request: what
    /// the user's action does shows, including a refusal set while it was
    /// out.
    @Published var isApproving = false {
        didSet { if isApproving != oldValue { anotherRequestNote = nil } }
    }
    /// A disconnect in progress, from the tap until it has ended and the
    /// local history shows its result, whether or not it signs an identity
    /// update.
    @Published private(set) var isDisconnecting = false
    @Published var message: ConnectionsScreenMessage?
    /// Failure of the last approve attempt, rendered **inside** the approve sheet.
    /// A screen-level `.alert` cannot appear over a presented sheet, so routing this
    /// through `message` would leave the user with no feedback at all.
    @Published var approveError: String? {
        didSet {
            approveErrorSubject = .request
            // A newer note on the approval is what the user needs now.
            if approveError != nil { anotherRequestNote = nil }
        }
    }

    /// What `approveError` is about: a change of the terms clears a note
    /// on them, and leaves any other (a balance refusal, with its top-up).
    private enum ApproveErrorSubject {
        case terms
        case request
    }

    private var approveErrorSubject = ApproveErrorSubject.request

    private let dataSource: any DashConnectDataSource
    private let usernameState: @MainActor () -> UsernameState
    /// Starts the names' read again when the last one failed; one still
    /// running is left alone. True when a read or a recovery run was asked
    /// for, false when none could be (one is running, or the runs are used up).
    private let rereadUsername: @MainActor () -> Bool
    /// The active wallet and network. A held request goes on only under the
    /// ones it came to.
    private let walletScope: @MainActor () -> WalletScope
    private let now: () -> Date
    private var pendingLoginRequest: DashKeyRequest?
    /// Opens an App Connect request's return URL.
    private let openURL: @MainActor (URL) -> Void
    /// The status the pending App Connect request's callback reports if the
    /// user closes the sheet now: set when an approval failed.
    private var pendingFailureStatus: AppConnect.CallbackStatus?
    /// Whether the pending request came as a link opened on this phone. Only
    /// then is its callback opened: a QR code scanned off another screen is
    /// answered on that screen, and opening the callback here would start an
    /// unrelated session of the app in this phone's browser.
    private var pendingRequestArrivedByLink = false
    private var cancellables = Set<AnyCancellable>()

    /// Serializes inbound requests.
    ///
    /// A QR scan arrives one at a time, but a deep link does not: any installed
    /// app can open `dashpay://connect` whenever it likes, and each one used
    /// to start its own untracked task. `pendingLoginRequest` was published
    /// BEFORE the Platform metadata lookup that builds the sheet's contents, so
    /// a second request landing inside that await replaced it while the first
    /// went on to publish the sheet — the user then approved what B asked for
    /// while reading what A said, and the login credential was encrypted to B's
    /// ephemeral key. Every request now takes a generation, and only the newest
    /// one is allowed to publish anything.
    private var requestGeneration = 0
    private var requestTask: Task<Void, Never>?

    /// Cancels an in-flight request lookup when the user navigates away from
    /// Connections. The lookup only reads; an approval is not a lookup.
    func cancelPendingResolution() {
        guard isResolvingRequest else { return }
        requestGeneration &+= 1
        requestTask?.cancel()
        requestTask = nil
        isResolvingRequest = false
    }

    /// Whether a request is mid-flight. A newer request may supersede one that
    /// is still resolving, but nothing may interrupt an approval, which is
    /// already committing to the network.
    @Published private(set) var isResolvingRequest = false

    /// Whether the hosting view has finished appearing and can present sheets
    /// and alerts. Defaults to `true` for tests and previews; the hosting
    /// controller holds presentation until `viewDidAppear` while still
    /// starting URI resolution immediately.
    @Published var isPresentationReady = true

    /// A `refreshConnections()` call arrived while a request was resolving or
    /// its sheet was up, and was deferred so it does not contend with intake or
    /// approval.
    private var needsConnectionsRefresh = false

    /// A login request arrived while `needsUsername == true` and before the
    /// initial `listing` delivered `hasReadRows == true`. Held until that
    /// delivery so ADR-0058 stays silent when the create-username page shows.
    private var pendingNoUsernameAnswer = false

    /// A request that read while a connection's sheet was up waits here for
    /// that sheet to be gone (`connectionSheetDismissed`): SwiftUI shows one
    /// sheet at a time.
    private var sheetDismissal: CheckedContinuation<Void, Never>?
    /// Moves on with every sheet opened and every dismissal reported, so a
    /// fallback timeout of an earlier dismissal does nothing.
    private var sheetDismissalNumber = 0
    /// From opening a connection's sheet until it reports being gone: it
    /// may still be leaving the screen after `shownConnection` is cleared.
    private(set) var isConnectionSheetOnScreen = false

    init(
        dataSource: (any DashConnectDataSource)? = nil,
        featureUnavailable: Bool? = nil,
        openURL: (@MainActor (URL) -> Void)? = nil,
        usernameState: @escaping @MainActor () -> UsernameState = { .present },
        rereadUsername: @escaping @MainActor () -> Bool = { true },
        walletScope: @escaping @MainActor () -> WalletScope = { WalletScope(network: "", walletId: nil) },
        now: @escaping () -> Date = Date.init,
        notificationCenter: NotificationCenter = .default,
        usernameReadTimeout: Duration = .seconds(30)
    ) {
        self.usernameReadTimeout = usernameReadTimeout
        // Every network: a request is refused while the network's Platform
        // protocol is below the one App Connect needs (14).
        let computedFeatureUnavailable = featureUnavailable ?? false
        self.featureUnavailable = computedFeatureUnavailable
        self.usernameState = usernameState
        self.rereadUsername = rereadUsername
        self.walletScope = walletScope
        let username = usernameState()
        self.needsUsername = username == .missing
        self.usernameUnknown = username == .unknown
        self.now = now
        self.dataSource = dataSource ?? Self.defaultDataSource(featureUnavailable: computedFeatureUnavailable)
        self.openURL = openURL ?? { UIApplication.shared.open($0) }

        // The rows and the history come in one value, under the wallet they
        // are of: a sheet of another wallet's app closes on its own.
        self.dataSource.listing
            .receive(on: DispatchQueue.main)
            .sink { [weak self] listing in
                guard let self else { return }
                self.listedScope = listing.scope
                self.connections = listing.rows.sorted(by: { $0.updatedAt > $1.updatedAt })
                self.history = listing.disconnected
                self.hasReadRows = true
                if self.pendingNoUsernameAnswer {
                    self.pendingNoUsernameAnswer = false
                    self.answerWithoutUsername()
                }
                self.updateShownConnection()
            }
            .store(in: &cancellables)

        // The identity's names may still be loading when the page opens:
        // they are read again once they load, or the identity changes. On a
        // cold start from a link the SDK is not running yet either, and its
        // start is the only signal when the names come from its cache. A
        // restored wallet's identity is known only once recovery settles.
        // A held login whose read could not start yet (one was already going,
        // or recovery was not taking retries) asks on each of them.
        let identitySignals = [Notification.Name.DWDashPayRegistrationStatusUpdated, SwiftDashSDKHost.runtimeDidStartNotification]
        for name in identitySignals {
            notificationCenter.publisher(for: name)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.refreshUsername()
                    self?.askForTheNamesForTheHeldRequest(because: "\(name.rawValue) came without the names")
                }
                .store(in: &cancellables)
        }
        // A request the user signed can turn off or limit the key of a connection.
        notificationCenter.publisher(for: AppConnectIdentityChange.notification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in Task { await self?.refreshConnections() } }
            .store(in: &cancellables)
        #if DASHPAY
        notificationCenter.publisher(for: DWSameSeedIdentityRecoveryCoordinator.didSettleNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.identityRecoveryEnded() }
            .store(in: &cancellables)
        notificationCenter.publisher(for: DWSameSeedIdentityRecoveryCoordinator.askedReadDroppedNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.askedReadDropped() }
            .store(in: &cancellables)
        #endif
    }

    /// A recovery run ended. With an answer, the names are read again as on
    /// any other signal. Without one (Platform was down, or a run that was
    /// already going when the login came), a held login that has not asked
    /// for a read yet asks now.
    func identityRecoveryEnded() {
        refreshUsername()
        askForTheNamesForTheHeldRequest(because: "a recovery run ended without the names")
    }

    /// A read the held request asked for was dropped before it ran to its
    /// end: the hold has not had its read, so it may ask again, now or at
    /// the next signal.
    func askedReadDropped() {
        guard heldRequest != nil else { return }
        heldRequestAskedForARead = false
        askForTheNamesForTheHeldRequest(because: "the read it asked for was dropped")
    }

    /// The held request asks for the names' read, once per hold: only after
    /// it read as a request for this network, only while it is held for the
    /// wallet open now and the names are unread, and only until a read
    /// actually started for it.
    private func askForTheNamesForTheHeldRequest(because reason: String) {
        guard let held = heldRequest, heldRequestParsed, !heldRequestAskedForARead, usernameUnknown,
              held.walletScope.admits(walletScope()) else { return }
        heldRequestAskedForARead = rereadUsername()
        DWLogger.log("🔗 DASHCONNECT :: held request asks for the names (\(reason)): \(heldRequestAskedForARead ? "asked" : "none can start now")")
    }

    /// The rows of `tab`. A disconnected app is listed while it is not a row.
    func rows(for tab: ConnectionsTab) -> [ConnectionSheetItem] {
        switch tab {
        case .active:
            return connections.filter { Self.tab(of: $0) == .active }.map { item(for: $0) }
        case .expired:
            return connections.filter { Self.tab(of: $0) == .expired }.map { item(for: $0) }
        case .disconnected:
            return history.map(item(for:))
        }
    }

    /// The tab of a row, from the state-to-actions table (ADR-0019).
    private static func tab(of connection: DAppConnection) -> AppConnect.Tab {
        AppConnect.StateActions.row(for: connection.status).tab
    }

    /// Whether the page shows its tabs: once anything was connected.
    var hasConnectionsOrHistory: Bool {
        !connections.isEmpty || !history.isEmpty
    }

    /// Whether anything was ever connected: a refused attempt connected
    /// nothing, so a wallet with only those still offers to create a
    /// username, and lists them once it has one.
    var hasConnectedOrHistory: Bool {
        connections.contains { $0.status != .refused } || !history.isEmpty
    }

    private func item(for connection: DAppConnection) -> ConnectionSheetItem {
        ConnectionSheetItem(
            id: connection.id, name: connection.name, url: connection.url, status: connection.status,
            connection: connection, entry: nil, scope: connection.scope)
    }

    private func item(for entry: DisconnectedConnection) -> ConnectionSheetItem {
        ConnectionSheetItem(
            id: entry.id, name: entry.name, url: entry.url, status: .disconnected,
            connection: nil, entry: entry, scope: listedScope)
    }

    /// Opens the sheet of `item`, and reads what it shows. Not while a
    /// request reads or is on screen: its sheet comes next.
    /// With `asksToDisconnect`, the sheet asks about a disconnect as it
    /// opens: a row's Disconnect goes through the same question.
    func showConnection(_ item: ConnectionSheetItem, asksToDisconnect: Bool = false) {
        guard !isResolvingRequest, pendingRequest == nil, pendingReturn == nil else { return }
        isConnectionSheetOnScreen = true
        sheetDismissalNumber &+= 1
        shownConnection = item
        shownDetails = nil
        shownDetailsFailed = false
        connectionSheetMessage = nil
        readShownDetails(item)
        shownAsksToDisconnect = asksToDisconnect
    }

    /// The sheet opened by a row's Disconnect is up: its question, asked
    /// once (`disconnectQuestion`).
    func takeDisconnectQuestion() -> Bool {
        guard shownAsksToDisconnect else { return false }
        shownAsksToDisconnect = false
        return disconnectQuestion()
    }

    /// Whether the shown sheet may ask about a disconnect now; when it may
    /// not, the sheet says why.
    func disconnectQuestion() -> Bool {
        guard shownDisconnectable != nil else {
            connectionSheetMessage = Self.noLongerDisconnectableMessage
            return false
        }
        guard !isBusyWithAnotherRequest else {
            connectionSheetMessage = Self.anotherRequestMessage
            return false
        }
        connectionSheetMessage = nil
        return true
    }

    /// Something that signs, or touches the records a disconnect does, is
    /// running or about to show: a disconnect waits for it.
    private var isBusyWithAnotherRequest: Bool { isBusySigning || isResolvingRequest }

    /// Whether the screen has a sheet of its own up: an approval or its
    /// return step, or a connection's sheet. A link for the
    /// screen is answered on that sheet. Closed from outside, the sheet
    /// would go the way a swipe-down takes it: the request on it declined
    /// without a word, and the newcomer's refusal written to a sheet that
    /// is gone.
    var showsOwnSheet: Bool {
        pendingRequest != nil || pendingReturn != nil || shownConnection != nil
    }

    /// Something signs, or an approval is on screen. A request still
    /// resolving is not counted here: a newer scan supersedes it.
    private var isBusySigning: Bool {
        isDisconnecting || isApproving || pendingRequest != nil || pendingReturn != nil
    }

    /// Whether a scan may start now; otherwise the page says why.
    func mayScan() -> Bool {
        guard isBusySigning else { return true }
        // The return step covers the page, and an alert cannot show over it.
        if pendingReturn == nil { message = Self.anotherRequestMessage }
        return false
    }

    private static let anotherRequestMessage = ConnectionsScreenMessage(
        kind: .error,
        text: String(
            localized: "Another DashConnect request is in progress. Try again when it finishes.",
            comment: "DashConnect › Connections screen: error message when a new sign-in request comes while another one is still being handled."))

    private static let noLongerDisconnectableMessage = ConnectionsScreenMessage(
        kind: .error,
        text: String(
            localized: "This connection has nothing to disconnect now.",
            comment: "DashConnect: a disconnect asked for on a connection that no longer offers one"))

    /// With `keepingShown`, a read that fails leaves what the sheet shows.
    private func readShownDetails(_ item: ConnectionSheetItem, keepingShown: Bool = false) {
        detailsReadNumber += 1
        let number = detailsReadNumber
        if let entry = item.entry {
            shownDetails = ConnectionDetails(
                appId: entry.id, identityId: entry.identityId, username: entry.username, recorded: entry.access)
            shownDetailsFailed = false
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let details = await self.dataSource.connectionDetails(id: item.id, scope: item.connection?.scope)
            // Only the latest read of the sheet still up: one started before
            // the sheet closed, opened again or read again tells of a
            // connection as it was then.
            guard number == self.detailsReadNumber, self.shownConnection != nil else { return }
            // A refresh that fails keeps what the sheet shows, and says it
            // could not be read again.
            if details == nil, keepingShown, self.shownDetails != nil {
                self.shownDetailsFailed = true
                return
            }
            // A refresh from the same read of the identity keeps the funding
            // lines shown until its own read of them ends; one from another
            // read drops them, as they tell of keys it may not show.
            var shown = details
            if keepingShown, let previous = self.shownDetails {
                shown = shown?.keepingFunding(of: previous)
            }
            self.shownDetails = shown
            self.shownDetailsFailed = details == nil
            if let basis = details?.basis { self.readShownFunding(item, for: basis, number: number) }
        }
    }

    /// What is left of the budgets of the keys `basis` gives the app, read
    /// after the details told from it so the sheet does not wait on it; the
    /// latest read only, and only beside details told from `basis`.
    private func readShownFunding(_ item: ConnectionSheetItem, for basis: ConnectionBasis, number: Int) {
        Task { [weak self] in
            guard let self else { return }
            // The keys of the connection the sheet shows: for an Expired row,
            // only those of the connection it follows.
            let funding = await self.dataSource.connectionFunding(
                for: basis.shown(as: item.status), scope: item.connection?.scope)
            guard number == self.detailsReadNumber, self.shownConnection != nil,
                  let details = self.shownDetails?.attaching(funding, for: basis) else { return }
            self.shownDetails = details
        }
    }

    func hideConnection() {
        detailsReadNumber += 1
        shownAsksToDisconnect = false
        shownConnection = nil
        shownDetails = nil
        shownDetailsFailed = false
        connectionSheetMessage = nil
    }

    /// Whether the sheet's details have to be read again for `item` after
    /// `previous`: another app, a row whose status changed, or a
    /// disconnected app's entry recorded again.
    private static func readsAnew(_ item: ConnectionSheetItem, from previous: ConnectionSheetItem) -> Bool {
        item.id != previous.id || item.connection?.status != previous.connection?.status
            || item.disconnectedAt != previous.disconnectedAt
    }

    /// The connection's sheet is gone from the screen.
    func connectionSheetDismissed() {
        isConnectionSheetOnScreen = false
        sheetDismissalNumber &+= 1
        // A request on its way owns the screen: the page cannot show an
        // alert and its sheet at once.
        if let waiting = messageAfterSheet, !isResolvingRequest, pendingRequest == nil, pendingReturn == nil {
            message = waiting
        }
        messageAfterSheet = nil
        sheetDismissal?.resume()
        sheetDismissal = nil
    }

    /// Closes an open connection's sheet and returns once it is gone, so a
    /// request's sheet can show. A sheet that never reports going (the
    /// screen is not up) is waited for no longer than a second.
    func closeConnectionSheet() async {
        guard isConnectionSheetOnScreen else { return }
        hideConnection()
        sheetDismissalNumber &+= 1
        let number = sheetDismissalNumber
        await withCheckedContinuation { continuation in
            sheetDismissal?.resume()
            sheetDismissal = continuation
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, self.sheetDismissalNumber == number else { return }
                self.connectionSheetDismissed()
            }
        }
    }

    /// Keeps an open sheet in step with the rows: its status and what it
    /// shows, or closed once it is neither a row nor a disconnected app, or
    /// is another wallet's. Not during a disconnect from it: the sheet waits
    /// for the list that shows the app disconnected.
    private func updateShownConnection() {
        guard let shown = shownConnection, !isDisconnecting else { return }
        let current = ConnectionsTab.allCases.lazy.flatMap { self.rows(for: $0) }.first { $0.id == shown.id }
        // Another wallet's row or disconnected app of the same app is
        // another connection: the sheet, its question and what it said were
        // about the one before.
        if let current, current.scope != shown.scope {
            hideConnection()
            return
        }
        if let current {
            if current != shown { shownConnection = current }
            // What the sheet reads changes with the app, its row, or whether
            // it is still connected.
            if Self.readsAnew(current, from: shown) {
                shownDetails = nil
                shownDetailsFailed = false
                readShownDetails(current)
            } else {
                // Same app and status: what it holds may still have changed
                // (another approval of it, a limits update), and the row
                // does not tell. Read again, showing the old until then.
                readShownDetails(current, keepingShown: true)
            }
        } else {
            // What the sheet was saying goes to the page once it has gone.
            if let said = connectionSheetMessage { holdForAfterSheet(said) }
            hideConnection()
        }
    }

    func onQRScanned(_ content: String) {
        receive(content, byLink: false)
    }

    /// Reads again whether the wallet has a username, for a page coming back
    /// from creating one. A request held for the names goes on once they
    /// are read.
    func refreshUsername() {
        bindHeldRequestToTheOpenedWallet()
        // A login held under a wallet that is no longer open goes now, not at
        // its timeout, even while this wallet's names are still unread.
        if let held = heldRequest, !held.walletScope.admits(walletScope()) {
            _ = takeHeldRequest()
        }
        readUsername()
        guard !usernameUnknown, let held = takeHeldRequest() else { return }
        DWLogger.log("🔗 DASHCONNECT :: held request goes on: the username was read")
        receive(held.content, byLink: held.byLink)
    }

    private func readUsername() {
        let username = usernameState()
        needsUsername = username == .missing
        usernameUnknown = username == .unknown
        if !needsUsername, pendingNoUsernameAnswer {
            pendingNoUsernameAnswer = false
            sayUnsaidRefusal()
        }
    }

    /// A login request while the names are unread (a link that cold-starts
    /// the wallet comes before the SDK runs) waits for them instead of being
    /// refused; `refreshUsername` takes it on. If they are still unread after
    /// `usernameReadTimeout`, it is refused as before.
    private func holdUntilTheUsernameIsRead(_ content: String, byLink: Bool) {
        DWLogger.log("🔗 DASHCONNECT :: request held: the username is not read yet")
        heldRequest = (content, byLink, walletScope())
        heldRequestGeneration &+= 1
        heldRequestParsed = false
        heldRequestAskedForARead = false
        let generation = heldRequestGeneration
        isWaitingForUsername = true
        // A read that failed earlier is not tried again by itself: the
        // request that waits for it starts it, once it reads as a request
        // for this wallet's network. The parse is local; one that does not
        // read is refused now, and never spends a retry of the identity's
        // recovery (`rereadUsername`), which is capped.
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await dataSource.parseQR(content)
            } catch {
                guard isStillHeld(generation) else { return }
                DWLogger.log("🔗 DASHCONNECT :: held request refused: it does not read (\(type(of: error)))")
                _ = takeHeldRequest()
                showRequestFailure(error)
                sayUnsaidRefusal()
                return
            }
            guard isStillHeld(generation) else { return }
            heldRequestParsed = true
            askForTheNamesForTheHeldRequest(because: "it reads as a login for this network")
        }
        usernameReadWait?.cancel()
        let timeout = usernameReadTimeout
        usernameReadWait = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self?.usernameReadTimedOut()
        }
    }

    /// Whether the hold `generation` is still the one on the page, under the
    /// wallet and network it came to. One that is not is dropped here without
    /// a word: neither its parse error nor a recovery retry is about the
    /// wallet now open.
    private func isStillHeld(_ generation: Int) -> Bool {
        guard generation == heldRequestGeneration, let held = heldRequest else { return false }
        guard held.walletScope.admits(walletScope()) else {
            _ = takeHeldRequest()
            return false
        }
        return true
    }

    private func usernameReadTimedOut() {
        guard let held = takeHeldRequest() else { return }
        readUsername()
        if usernameUnknown {
            DWLogger.log("🔗 DASHCONNECT :: held request refused: the username was not read in time")
            answerWithoutUsername()
        } else {
            receive(held.content, byLink: held.byLink)
        }
    }

    /// A request held before any wallet was open (a first launch that opens
    /// the kept wallet) belongs to the wallet that opens first: from then on
    /// a switch to another wallet drops it.
    private func bindHeldRequestToTheOpenedWallet() {
        guard let held = heldRequest, held.walletScope.walletId == nil else { return }
        let now = walletScope()
        guard now.walletId != nil, held.walletScope.admits(now) else { return }
        heldRequest = (held.content, held.byLink, now)
    }

    /// The held request, gone from the page either way. Nil when it came
    /// under another wallet or network: it is not answered under this one.
    private func takeHeldRequest() -> (content: String, byLink: Bool)? {
        guard let held = heldRequest else { return nil }
        heldRequest = nil
        isWaitingForUsername = false
        usernameReadWait?.cancel()
        usernameReadWait = nil
        guard held.walletScope.admits(walletScope()) else {
            DWLogger.log("🔗 DASHCONNECT :: held request dropped: the wallet or network changed")
            sayUnsaidRefusal()
            return nil
        }
        return (held.content, held.byLink)
    }

    /// Why a login is not taken or approved without a known username, or
    /// nil when the active identity has one.
    private var usernameRefusal: String? {
        if needsUsername { return Self.usernameNeededText }
        if usernameUnknown { return Self.usernameUnreadText }
        return nil
    }

    private func receive(_ content: String, byLink: Bool) {
        guard !featureUnavailable else { return }
        // A newer request replaces one still waiting for the names.
        _ = takeHeldRequest()
        // Before the sheet, username and busy checks: an older code gets the
        // same answer whatever the wallet is doing, and starts no name read.
        guard !DashConnectUri.isLegacyUri(content.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            refuseLegacyCode()
            return
        }
        // Read before the request: the page shows whether to create a
        // username, and a request needs one.
        readUsername()
        // A request the user is already looking at owns the screen until they
        // answer it: `pendingRequest` presents the connection approval, and
        // stays set while an approval is in flight.
        // Refusing the newcomer beats replacing a request mid-read — and beats
        // what replacing used to cost, since resolving the newcomer starts by
        // clearing the sheet, so an unparseable link could dismiss a legitimate
        // approval on its way to failing.
        //
        // The refusal has to appear where the user is looking: the sheet
        // covers the screen, and a screen-level `.alert` cannot show over it.
        // So this comes before the username check, whose answer goes to the
        // page: a username lost or unread while a sheet is up still gets the
        // newcomer refused on that sheet.
        guard pendingRequest == nil else {
            DWLogger.log("🔗 DASHCONNECT :: request not taken: another one is on screen")
            // Its own note, shown first by whichever sheet is up (the
            // approval, or a terms sheet over it): it does not replace the
            // sheet's own note, which shows again once it is closed.
            anotherRequestNote = Self.anotherRequestArrivedText
            return
        }
        guard pendingReturn == nil else {
            DWLogger.log("🔗 DASHCONNECT :: request not taken: the last one still asks about its return")
            returnStepNote = Self.anotherRequestArrivedText
            return
        }

        // Without a username a request is not approved
        // (`answerWithoutUsername`), or waits while the names are unread.
        if needsUsername || usernameUnknown {
            // Only with nothing else on the page: a sheet that is up (or
            // going) or work under way keeps its own answer, as before.
            if usernameUnknown, !isBusyWithAnotherRequest, !isConnectionSheetOnScreen {
                holdUntilTheUsernameIsRead(content, byLink: byLink)
            } else {
                DWLogger.log("🔗 DASHCONNECT :: request not taken: \(needsUsername ? "no username" : "username not read yet")")
                answerWithoutUsername()
            }
            return
        }

        guard !isDisconnecting else {
            DWLogger.log("🔗 DASHCONNECT :: request not taken: a disconnect is running")
            let refusal = ConnectionsScreenMessage(
                kind: .error,
                text: String(localized: "Finish the current DashConnect request first, then try again.",
                                        comment: "DashConnect: a second request arrived during key registration")
            )
            // A disconnect runs from its connection's sheet, which the
            // page's alert cannot show over.
            answerWhereShown(refusal)
            sayUnsaidRefusal()
            return
        }

        requestGeneration &+= 1
        let generation = requestGeneration
        requestTask?.cancel()
        isResolvingRequest = true

        requestTask = Task {
            defer {
                if generation == requestGeneration {
                    requestTask = nil
                    isResolvingRequest = false
                    sayUnsaidRefusal()
                    runDeferredRefreshIfIdle()
                }
            }
            do {
                // Nothing to clear: the guard above refuses a request while one
                // is on screen, and bumping the generation stops any request
                // still resolving from publishing one.
                let request = try await dataSource.parseQR(content)
                guard generation == requestGeneration else { return }
                // Resolve first, publish second, and publish the pair
                // together. Between these two lines a newer request may
                // have arrived; if it has, this one is stale and must
                // publish nothing — the sheet and the key it authorizes
                // have to describe the same request.
                let connectionRequest = await dataSource.makeConnectionRequest(from: request)
                guard generation == requestGeneration else { return }
                // The approval cannot show over a connection's sheet, up
                // now: it closes first.
                await closeConnectionSheet()
                guard generation == requestGeneration else { return }
                pendingLoginRequest = request
                pendingRequestArrivedByLink = byLink
                // What an earlier approval left unsaid is about another request.
                messageAfterApproveSheet = nil
                pendingFailureStatus = nil
                // So is an alert still held back until the screen appears:
                // it would be asked for together with this sheet.
                message = nil
                pendingRequest = connectionRequest
                DWLogger.log("🔗 DASHCONNECT :: login request shown (\(byLink ? "link" : "scan"))")
            } catch {
                guard generation == requestGeneration else { return }
                showRequestFailure(error)
            }
        }
    }

    /// Tells the user about a request that was refused while the one before it
    /// was being read, now that this one shows or ended.
    private func sayUnsaidRefusal() {
        guard hasUnsaidRefusal, !isReadingRequest else { return }
        hasUnsaidRefusal = false
        if pendingRequest != nil {
            anotherRequestNote = Self.anotherRequestArrivedText
        } else {
            let text = [message?.text, Self.anotherRequestArrivedText].compactMap { $0 }.joined(separator: "\n\n")
            answerWhereShown(ConnectionsScreenMessage(kind: .error, text: text))
        }
    }

    /// Whether a refusal was still to be told when the page closed. It is
    /// forgotten here, for the caller to tell.
    func leavesARefusalUnsaid() -> Bool {
        defer { hasUnsaidRefusal = false }
        return hasUnsaidRefusal
    }

    private func showRequestFailure(_ error: Error) {
        DWLogger.log("🔗 DASHCONNECT :: request not read: \(type(of: error))")
        let failure = ConnectionsScreenMessage(
            kind: .error,
            text: String(localized: "Could not complete the DashConnect request: \(error.localizedDescription)",
                comment: "DashConnect: error message when a sign-in request failed. %@ = the reason, an error message. DashConnect is a feature name.")
        )
        // A request that did not read leaves an open connection's
        // sheet, or the return step, up, and says so on it.
        answerWhereShown(failure)
    }

    /// Says why a `dash-key:` or `dash-st:` code is not taken, where the user
    /// is looking: the page's alert cannot show over a sheet.
    private func refuseLegacyCode() {
        DWLogger.log("🔗 DASHCONNECT :: request not taken: a dash-key or dash-st code")
        let text = AppConnect.legacyCodeRefusal.localizedDescription
        // Over the approval it is a newcomer's refusal like any other: its
        // own note, which leaves the approval's note in place.
        if pendingRequest != nil {
            anotherRequestNote = text
            return
        }
        // Like any newer code, it supersedes a request still resolving,
        // whose sheet or error would take the refusal's place.
        requestGeneration &+= 1
        requestTask?.cancel()
        requestTask = nil
        isResolvingRequest = false
        runDeferredRefreshIfIdle()
        if pendingReturn != nil {
            returnStepNote = text
            return
        }
        let note = ConnectionsScreenMessage(kind: .error, text: text)
        if shownConnection != nil {
            connectionSheetMessage = note
        } else if isConnectionSheetOnScreen {
            holdForAfterSheet(note)
        } else {
            message = note
        }
        sayUnsaidRefusal()
    }

    /// A login request that came while the wallet has no username: only
    /// the create-username note is shown, on the page, on an open
    /// connection's sheet, or on the return step's sheet when one is up.
    /// Nothing is opened and no return step starts: the user never saw this
    /// request's sheet, so its return address was not shown to anyone.
    private func answerWithoutUsername() {
        guard let refusal = usernameRefusal else { return }
        // Wait for the first listing when `needsUsername` arrived before rows
        // loaded (e.g. from `DashConnectHostingController.init`), so the alert
        // is not shown over the create-username page (ADR-0058).
        if pendingReturn == nil, needsUsername, !usernameUnknown, !hasReadRows {
            pendingNoUsernameAnswer = true
            return
        }
        // The create-username page says it by itself; the return step and a
        // page that may show connections say it where the user is looking.
        if pendingReturn != nil || usernameUnknown || hasConnectedOrHistory {
            answerWhereShown(ConnectionsScreenMessage(kind: .error, text: refusal))
        }
        sayUnsaidRefusal()
    }

    /// An answer to a request goes where the user is looking: the page's
    /// alert cannot show over the return step or a connection's sheet. The
    /// approve sheet has its own notes (`receive`).
    private func answerWhereShown(_ note: ConnectionsScreenMessage) {
        if pendingReturn != nil {
            returnStepNote = note.text
        } else if shownConnection != nil {
            connectionSheetMessage = note
        } else {
            message = note
        }
    }

    /// Whether a request is being read, or waits for the names.
    private var isReadingRequest: Bool { isResolvingRequest || heldRequest != nil }

    /// A request was refused while the one before it was being read, and the
    /// user is not told yet: what says so comes up with that one.
    private var hasUnsaidRefusal = false

    /// Refuses a request while this page has one: on the sheet that is up, or
    /// as soon as the one that is being read, or that waits for the page
    /// (`whileOneWaits`), shows or ends. False when the page has none. A newer
    /// sign-in replaces one that is being read instead (ADR-0089).
    func refusesAnotherRequest(whileOneWaits isWaiting: Bool = false) -> Bool {
        guard showsOwnSheet else {
            guard isWaiting || isReadingRequest else { return false }
            DWLogger.log("🔗 DASHCONNECT :: request not taken: another one is being read")
            hasUnsaidRefusal = true
            return true
        }
        if pendingRequest != nil {
            anotherRequestNote = Self.anotherRequestArrivedText
        } else {
            answerWhereShown(ConnectionsScreenMessage(kind: .error, text: Self.anotherRequestArrivedText))
        }
        return true
    }

    static var anotherRequestArrivedText: String {
        String(
            localized: "Another DashConnect request arrived. Finish this one first, then try again.",
            comment: "DashConnect: a second request arrived while one was on screen")
    }

    /// The refusal of a request that came while the approval was up, for a
    /// sheet over the approval (its funding limit, expiry or an info sheet)
    /// to say too: the approval's own note is under that sheet.
    @Published private(set) var anotherRequestNote: String?

    /// The user closed the refusal of another request. It only tells them
    /// why a link did nothing, so it may go; the approval's own note (why
    /// Approve did not go through) is under it and shows again.
    func dismissAnotherRequestNote() {
        anotherRequestNote = nil
    }

    /// Whether the approval and its terms sheets show their header close.
    /// Not while the refusal of another request shows its own close: VoiceOver
    /// would read two buttons named "Close", and the approval's declines the
    /// request. Deny (or Back and swiping down) stays; closing the refusal
    /// brings the header close back.
    var showsSheetCloseButton: Bool { anotherRequestNote == nil }

    /// For a sheet with one note line and no way to close it: the refusal
    /// of another request and the approval's own note both show, so neither
    /// hides the other.
    static func sheetNote(anotherRequest: String?, own: String?) -> String? {
        let notes = [anotherRequest, own].compactMap { $0 }
        return notes.isEmpty ? nil : notes.joined(separator: "\n")
    }

    static var usernameNeededText: String {
        String(
            localized: "Create a username to connect apps, then ask the app for a new code.",
            comment: "DashConnect: a request arrived while the wallet has no username")
    }

    static var topUpThenAskAgainText: String {
        String(
            localized: "Your identity's balance is too low for this connection. Top up, then ask the app for a new code.",
            comment: "DashConnect approve sheet: Platform refused the approval for the identity's balance")
    }

    static var usernameUnreadText: String {
        String(
            localized: "The wallet is still reading your username. Try again in a moment.",
            comment: "DashConnect: a request arrived before the wallet read the identity's usernames")
    }

    /// A DashConnect link opened by an app running on this phone.
    /// It carries exactly what the QR code encodes, so it takes the same path,
    /// except that only a link's callback is opened.
    func onURIReceived(_ uri: String) {
        receive(uri, byLink: true)
    }

    func approvePendingRequest() {
        // `isResolvingRequest` guards the window where a newer request has been
        // accepted but has not published yet: approving during it would
        // authorize the request on screen moments before it is replaced.
        // An unresolved login has nothing to approve; the sheet offers
        // `retryPendingRequest` for it instead.
        guard var consent = pendingRequest, consent.login.isApprovable,
              let pendingLoginRequest, !isApproving, !isResolvingRequest, !approveNeedsTopUp else { return }
        // The user acts on the request on screen: what Approve does next
        // shows, not the refusal of another one. Here too, not only in
        // `isApproving`: a tap stopped before the approval starts shows why.
        anotherRequestNote = nil
        // Read again: the active identity may have lost its username, or
        // another one become active, since the request came.
        refreshUsername()
        if let refusal = usernameRefusal {
            approveError = refusal
            return
        }

        // A v2 approval registers its keys with the terms the user set.
        if consent.login.grantPlan != nil {
            // The button is off then; a tap that comes anyway gets the
            // reason as the sheet's note.
            guard let applied = termsAppliedPlan else {
                approveError = approveDisabledReason
                approveErrorSubject = .terms
                return
            }
            consent.login = .appConnect(applied)
        }

        isApproving = true
        approveError = nil
        approveNeedsTopUp = false

        Task {
            defer { isApproving = false }

            do {
                _ = try await dataSource.approveLogin(pendingLoginRequest, consent: consent)
                openCallback(of: pendingLoginRequest, status: .ok, asksToReturn: true)
                self.pendingRequest = nil
                self.pendingLoginRequest = nil
                self.approveError = nil
                // With no return to ask about (a scanned code, or a link
                // with no callback), the app is on another screen: the user
                // is told to go back to it, once the sheet has gone.
                if pendingReturn == nil {
                    messageAfterApproveSheet = ConnectionsScreenMessage(
                        kind: .success,
                        text: String(
                            localized: "Connected to \(consent.resolvedAppLabel). Go back to your browser to continue.",
                            comment: "DashConnect › Connections screen: message after a sign-in was approved when the wallet cannot go back to the app. %@ = the app's name."))
                }
            } catch DashConnectPlatformError.approvalOutOfDate {
                Self.logApprovalStopped(DashConnectPlatformError.approvalOutOfDate)
                // Another identity, wallet or network became active, or the
                // network now answers with the other login: what the sheet
                // showed is not what would run. Nothing was signed. The sheet is rebuilt from
                // the same request as it stands now, for a new decision.
                // An earlier failure was on the sheet this one replaces.
                self.pendingFailureStatus = nil
                self.pendingRequest = await dataSource.makeConnectionRequest(from: pendingLoginRequest)
                // The identity it was rebuilt for may have no username.
                self.refreshUsername()
                self.approveError = self.usernameRefusal
                    ?? DashConnectPlatformError.approvalOutOfDate.localizedDescription
            } catch DashConnectPlatformError.approvalTermsExpired {
                Self.logApprovalStopped(DashConnectPlatformError.approvalTermsExpired)
                // The expiry went by while the PIN prompt was up, or while
                // the earlier grant was fenced. No key was added and the
                // request was not recorded: the sheet stays, and says why itself
                // (`approveDisabledReason`). Closing the sheet now is a
                // decline, not a failure. Platform's time is at least that
                // expiry now, though the sheet's estimate may be behind it:
                // the estimate moves up, so the same terms are not offered
                // again.
                self.pendingFailureStatus = nil
                self.approveError = nil
                if let expiresAt = self.approvalTerms?.expiresAt {
                    self.platformTimeIsAtLeast(Self.date(ms: expiresAt))
                }
            } catch DashConnectPlatformError.loginUnresolved {
                Self.logApprovalStopped(DashConnectPlatformError.loginUnresolved)
                // The wallet could not check which login this network gets.
                // Nothing was signed. The sheet is rebuilt: when it still
                // cannot tell, it says so itself and offers "Try again"
                // instead of Approve; when it can again, the note says why
                // the approval did not go through.
                let rebuilt = await dataSource.makeConnectionRequest(from: pendingLoginRequest)
                self.pendingFailureStatus = nil
                self.pendingRequest = rebuilt
                self.approveError = rebuilt.login == .unresolved
                    ? nil : DashConnectPlatformError.loginUnresolved.localizedDescription
            } catch DashConnectPlatformError.networkRefused(let code) where PlatformRefusal(code: code) != .identityBalanceTooLow {
                Self.logApprovalStopped(DashConnectPlatformError.networkRefused(code: code))
                // Platform refused the attempt for a reason a top-up does not
                // fix. The attempt was recorded before it was sent, so the
                // request is answered: the sheet shows the refusal as its
                // answer, and offers no Approve.
                let refusal = AppConnect.Refusal(
                    .failed, DashConnectPlatformError.networkRefused(code: code).localizedDescription)
                self.pendingFailureStatus = refusal.status
                self.pendingRequest?.login = .refused(refusal)
                self.approveError = nil
            } catch let refusal as AppConnect.Refusal {
                logger.error("🔗 DASHCONNECT :: approval refused: \(refusal.status, privacy: .public)")
                // A refusal fails the same way on every try: the sheet shows
                // it as the request's answer, and offers no Approve.
                self.pendingFailureStatus = refusal.status
                self.pendingRequest?.login = .refused(refusal)
                self.approveError = nil
            } catch {
                // Keep the sheet up so the user can retry without rescanning the QR.
                // A cancelled PIN prompt is the user declining, not a failure,
                // whatever an earlier attempt ended in.
                self.pendingFailureStatus = DashConnectPlatformError.isUserCancel(error) ? nil : .failed
                // Platform refused the identity update, or the response's
                // publish after it, for the identity's balance. The attempt
                // was recorded before it was sent, so this request counts as
                // answered and is not approved again: the user tops up and
                // asks the app for a new code.
                let needsTopUp = AppConnect.isInsufficientBalance(error)
                Self.logApprovalStopped(error, offersTopUp: needsTopUp)
                self.approveError = needsTopUp
                    ? Self.topUpThenAskAgainText
                    : String(localized: "Could not complete the DashConnect request: \(error.localizedDescription)",
                        comment: "DashConnect: error message when a sign-in request failed. %@ = the reason, an error message. DashConnect is a feature name.")
                self.approveNeedsTopUp = needsTopUp
            }
        }
    }

    /// The exported log's line for an approval that did not go through:
    /// the error's case or type and a consensus code, never its text. A
    /// failure is an error; the user's cancel is an info line.
    static func logApprovalStopped(_ error: Error, offersTopUp: Bool = false) {
        let kind: String
        if case .networkRefused(let code)? = error as? DashConnectPlatformError {
            kind = "networkRefused \(code)"
        } else if error is DashConnectPlatformError {
            kind = AppLogMessage.caseName(of: error) ?? String(describing: type(of: error))
        } else {
            kind = String(describing: type(of: error))
        }
        let line: AppLogMessage =
            "🔗 DASHCONNECT :: approval stopped: \(kind, privacy: .public)\(offersTopUp ? ", top-up offered" : "", privacy: .public)"
        if DashConnectPlatformError.isUserCancel(error) {
            logger.info(line)
        } else {
            logger.error(line)
        }
    }

    /// Builds the pending request again, for a sheet that could not tell
    /// which login it would run. Approves nothing.
    func retryPendingRequest() {
        guard pendingRequest != nil, let pendingLoginRequest, !isApproving, !isResolvingRequest else { return }

        isApproving = true
        approveError = nil

        Task {
            defer { isApproving = false }
            self.pendingFailureStatus = nil
            self.pendingRequest = await dataSource.makeConnectionRequest(from: pendingLoginRequest)
        }
    }

    // MARK: Approval terms

    /// The pending v2 plan with the user's terms applied, as the sheet lists
    /// it; `nil` for any other request or terms out of bounds.
    var termsAppliedPlan: AppConnect.GrantPlan? {
        guard let plan = pendingRequest?.login.grantPlan else { return nil }
        // Encryption keys only: no term applies to them, recorded or not.
        if plan.auth.isEmpty { return plan }
        guard let approvalTerms, approvalTerms.expiresAt > AppConnect.milliseconds(termsNow) else { return nil }
        return AppConnect.applying(approvalTerms, to: plan, now: termsStart)
    }

    /// "Maximum of 0.5 DASH" for the pending request's funding limit.
    var approvalFundingText: String? {
        approvalTerms.map {
            String(localized: "Maximum of \(PlatformCreditsFormatter.dashString($0.fundingLimit))",
                comment: "DashConnect › approval sheet and connection details sheet: a spending limit. %@ = an amount with unit (e.g. 0.5 DASH).")
        }
    }

    /// The pending request's expiry as the sheet writes dates.
    var approvalExpiryText: String? {
        approvalTerms.map {
            DashConnectPermissionText.expiryFormatter.string(
                from: Date(timeIntervalSince1970: TimeInterval($0.expiresAt) / 1000))
        }
    }

    /// The lines of what the pending v2 request's app will be able to do.
    var approvalGrantedLines: [String]? {
        guard let plan = termsAppliedPlan, let request = pendingRequest else { return nil }
        // What the app asks for: a response that leaves an encryption slot out
        // is only known once it is sealed, so messages are said as a maybe.
        return DashConnectPermissionText.requested(plan, appLabel: request.resolvedAppLabel)
    }

    /// How long ago the pending v2 request was made.
    var approvalRequestAge: String? {
        pendingRequest?.login.grantPlan.map { AppConnectOriginText.age($0, now: termsNow) }
    }

    /// The host of the return the step asks about (`pendingReturn`) or,
    /// before it, of the pending request's: a link's callback, which the
    /// return step asks about before opening. `nil` for a scanned code or a
    /// request with no callback. The parser takes lowercase hosts only.
    var pendingReturnHost: String? {
        if let pendingReturn { return pendingReturn.host }
        guard pendingRequestArrivedByLink, let callback = pendingLoginRequest?.appConnect?.callback else { return nil }
        return callback.host
    }

    /// What the sheet says first about any app, which the wallet does not
    /// know: naming `returnHost` when the wallet will ask before returning
    /// there.
    static func unknownAppText(returnHost: String?) -> String {
        guard let returnHost else {
            return String(
                localized: "This wallet does not know this app.",
                comment: "DashConnect approve sheet: an app the wallet does not know")
        }
        return String(localized: "This wallet does not know this app, so it cannot confirm where it will return you (\(returnHost)).",
            comment: "DashConnect › sign-in approval sheet: warning about an app the wallet does not know. %@ = the web address the wallet returns to afterwards (e.g. yap.pr).")
    }

    /// The first-connection caution. It does not name the app: the name is
    /// the one the request gives, shown in the title.
    static var firstConnectionText: String {
        String(
            localized: "You have never connected to this app before. Only approve if you trust it.",
            comment: "DashConnect: approve sheet, first connection caution")
    }

    /// The approve sheet's caution box for a v2 request, read from the
    /// pending request alone (the sheet's own). For a re-login: "This
    /// connection already exists." over since when it is on, then the
    /// unknown-app sentence (`unknownAppText`, naming the host of a link's
    /// return), one per line. Otherwise the unknown-app sentence over the
    /// first-connection caution, or over nothing.
    var approvalCaution: (title: String, subtitle: String?)? {
        guard let request = pendingRequest, request.login.grantPlan != nil else { return nil }
        if request.isRelogin {
            let lines = [request.connectedSinceText, Self.unknownAppText(returnHost: pendingReturnHost)]
            return (ConnectionRequest.alreadyConnectedText, lines.compactMap { $0 }.joined(separator: "\n"))
        }
        return (
            Self.unknownAppText(returnHost: pendingReturnHost),
            pendingIsFirstConnection ? Self.firstConnectionText : nil)
    }

    /// The first-connection caution: the app is neither connected nor
    /// disconnected, in any status. Until the rows are read there is no
    /// caution: an earlier connection cannot be ruled out.
    var pendingIsFirstConnection: Bool {
        guard hasReadRows, let id = pendingRequest?.appContractId else { return false }
        // A Refused attempt connected nothing.
        return !connections.contains { $0.id == id && $0.status != .refused } && !history.contains { $0.id == id }
    }

    /// The funding presets every key of the pending request can share, with
    /// the one in effect.
    var fundingPresets: [(credits: UInt64, isSelected: Bool)] {
        AppConnect.fundingPresets
            .filter { preset in smallestFundingLimit.map { preset >= $0 } ?? false }
            .map { ($0, $0 == approvalTerms?.fundingLimit) }
    }

    /// The funding limit in effect when it is none of the presets offered
    /// (an app's own ask, or a typed amount), as "0.51 DASH"; `nil` when a
    /// preset is in effect.
    var customFundingLimitText: String? {
        guard let limit = approvalTerms?.fundingLimit, !fundingPresets.contains(where: \.isSelected) else { return nil }
        return PlatformCreditsFormatter.dashString(limit)
    }

    /// The custom limit as the keypad writes it ("0.51"), for the keypad to
    /// open on; `nil` when a preset is in effect.
    var customFundingLimitTyped: String? {
        guard customFundingLimitText != nil, let limit = approvalTerms?.fundingLimit else { return nil }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.maximumFractionDigits = Self.creditDigits
        return formatter.string(from: NSDecimalNumber(
            decimal: Decimal(limit) / Decimal(PlatformCreditsFormatter.creditsPerDash)))
    }

    /// Whether the pending v2 request has a funding limit and an expiry to
    /// set: not for a plan of encryption keys only.
    var approvalHasTerms: Bool {
        pendingRequest?.login.grantPlan.map { !$0.auth.isEmpty } ?? false
    }

    /// Whether the user may change the funding limit: not for a request of
    /// DashPay profile keys only, whose budget is fixed (`profileKeyShare`).
    var canChangeFundingLimit: Bool {
        guard let plan = pendingRequest?.login.grantPlan else { return false }
        return !plan.auth.allSatisfy(AppConnect.isProfileKey)
    }

    /// The expiry presets in days, with the one in effect (to the day).
    var expiryPresets: [(days: Int, isSelected: Bool)] {
        let start = termsStart
        return AppConnect.expiryPresetDays.map { days in
            (days, approvalTerms.map { Self.sameDay($0.expiresAt, AppConnect.expiry(days: days, from: start)) } ?? false)
        }
    }

    /// The expiry in effect when it is none of the presets (an app's own
    /// ask, or a picked date), as the sheet writes dates; `nil` when a preset
    /// is in effect.
    var customExpiryText: String? {
        guard approvalTerms != nil, !expiryPresets.contains(where: \.isSelected) else { return nil }
        return approvalExpiryText
    }

    /// The latest expiry the user may pick now.
    var latestExpiry: Date { termsStart.addingTimeInterval(AppConnect.v2LifetimeCap) }

    /// Sets the funding limit. False when it is out of bounds.
    @discardableResult
    func setFundingLimit(_ credits: UInt64) -> Bool {
        guard approvalTerms != nil, AppConnect.isValidFundingLimit(credits),
              let plan = pendingRequest?.login.grantPlan,
              AppConnect.keyBudgets(for: plan, limit: credits) != nil else { return false }
        approvalTerms?.fundingLimit = credits
        // A note on the terms before is out of date, and so is the refusal
        // of another request: the user acts on the request on screen.
        if approveErrorSubject == .terms { approveError = nil }
        anotherRequestNote = nil
        return true
    }

    /// The credits a typed amount in DASH comes to, or `nil` when it is not a
    /// number this locale writes, or not a whole number of credits.
    func credits(fromDash text: String, locale: Locale = .current) -> UInt64? {
        guard let credits = typedCredits(fromDash: text, locale: locale), Self.isWhole(credits) else { return nil }
        return NSDecimalNumber(decimal: credits).uint64Value
    }

    private func typedCredits(fromDash text: String, locale: Locale) -> Decimal? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let dash = Decimal(string: trimmed, locale: locale), dash >= 0 else { return nil }
        let credits = dash * Decimal(PlatformCreditsFormatter.creditsPerDash)
        return credits <= Decimal(UInt64.max) ? credits : nil
    }

    /// The decimal places of DASH a credit is: a limit has no more.
    private static let creditDigits = String(PlatformCreditsFormatter.creditsPerDash).count - 1

    private static func isWhole(_ value: Decimal) -> Bool {
        var value = value
        var whole = Decimal()
        NSDecimalRound(&whole, &value, 0, .down)
        return whole == value
    }

    /// Why a typed funding limit cannot be set, or `nil` when it can.
    func fundingLimitError(forDash text: String, locale: Locale = .current) -> String? {
        // Finer than a credit: said rather than cut to a smaller limit.
        if let typed = typedCredits(fromDash: text, locale: locale), !Self.isWhole(typed) {
            return String(localized: "Use at most \(Self.creditDigits) digits after the decimal point",
                comment: "DashConnect › Funding limit keypad: error for a typed amount with too many decimals. %lld = the largest number of decimal places allowed.")
        }
        guard let credits = credits(fromDash: text, locale: locale), credits > 0 else { return nil }
        guard credits <= AppConnect.v2BudgetCapCredits else {
            return String(localized: "Max limit is \(PlatformCreditsFormatter.dashString(AppConnect.v2BudgetCapCredits))",
                comment: "DashConnect › Funding limit keypad: error for a typed amount above the highest limit. %@ = that limit with unit (e.g. 5 DASH).")
        }
        // Every key needs a budget of its own: a limit too small to share
        // gives one of them nothing.
        if let plan = pendingRequest?.login.grantPlan, AppConnect.keyBudgets(for: plan, limit: credits) == nil {
            return smallestFundingLimit.map {
                String(localized: "Min limit is \(PlatformCreditsFormatter.dashString($0))",
                    comment: "DashConnect › Funding limit keypad: error for a typed amount below the smallest limit. %@ = that limit with unit (e.g. 0.001 DASH).")
            } ?? String(
                localized: "This limit cannot be shared between the app's keys.",
                comment: "DashConnect › Funding limit keypad: error when the typed limit is too small to give each of the app's keys a part of it.")
        }
        return nil
    }

    /// Why Approve cannot be pressed for the pending v2 request with the
    /// terms on screen; `nil` when it can.
    var approveDisabledReason: String? {
        guard pendingRequest?.login.grantPlan != nil, termsAppliedPlan == nil else { return nil }
        if let expiresAt = approvalTerms?.expiresAt, expiresAt <= AppConnect.milliseconds(termsNow) {
            return String(
                localized: "This expiry has passed. Pick another one, then approve.",
                comment: "DashConnect approve sheet: the chosen expiry is in the past")
        }
        return String(
            localized: "Set a funding limit and an expiry within the limits, then approve.",
            comment: "DashConnect approve sheet: the terms are out of bounds")
    }

    /// The expiry in effect, as a date, for the date picker to open on.
    var approvalExpiryDate: Date? {
        approvalTerms.map { Date(timeIntervalSince1970: TimeInterval($0.expiresAt) / 1000) }
    }

    /// The dates the date picker offers: from now to the latest expiry
    /// allowed. Once now is past that latest expiry (a phone clock far
    /// ahead), only the latest is offered, and `setExpiry(date:)` refuses it.
    var expiryDateRange: ClosedRange<Date> {
        let latest = latestExpiry
        return min(termsNow, latest)...latest
    }

    /// Sets the expiry to `days` from now.
    /// False when that expiry is not after now.
    @discardableResult
    func setExpiry(days: Int) -> Bool {
        setExpiry(AppConnect.expiry(days: days, from: termsStart))
    }

    /// Sets the expiry to the end of the day of `date`, capped at the latest
    /// allowed. False when that is not after now.
    @discardableResult
    func setExpiry(date: Date) -> Bool {
        let endOfDay = Calendar.current.date(bySettingHour: 23, minute: 59, second: 59, of: date) ?? date
        let expiry = min(AppConnect.milliseconds(endOfDay), AppConnect.milliseconds(latestExpiry))
        return setExpiry(expiry)
    }

    @discardableResult
    private func setExpiry(_ expiresAt: UInt64) -> Bool {
        guard approvalTerms != nil, AppConnect.isValidExpiry(expiresAt, now: termsStart),
              expiresAt > AppConnect.milliseconds(termsNow) else {
            return false
        }
        approvalTerms?.expiresAt = expiresAt
        // A note on the terms before is out of date, and so is the refusal
        // of another request: the user acts on the request on screen.
        if approveErrorSubject == .terms { approveError = nil }
        anotherRequestNote = nil
        return true
    }

    private static func sameDay(_ lhs: UInt64, _ rhs: UInt64) -> Bool {
        Calendar.current.isDate(
            Date(timeIntervalSince1970: TimeInterval(lhs) / 1000),
            inSameDayAs: Date(timeIntervalSince1970: TimeInterval(rhs) / 1000))
    }

    /// Declines the request on screen. `asksToReturn`: the Deny button; a
    /// sheet closed by the user (`false`) does not go on to ask about the
    /// return, and nothing is opened.
    func denyPendingRequest(asksToReturn: Bool) {
        guard !isApproving else { return }
        // A request refused before the sheet never showed where it would
        // return, so its callback is not opened. One refused or failed at
        // Approve did, and the app hears how it ended.
        if let pendingLoginRequest, pendingRequest?.login.isApprovable == true || pendingFailureStatus != nil {
            openCallback(of: pendingLoginRequest, status: pendingFailureStatus ?? .declined, asksToReturn: asksToReturn)
        }
        pendingRequest = nil
        pendingLoginRequest = nil
        pendingFailureStatus = nil
        approveError = nil
    }

    /// Returns to the app that sent an App Connect request, with how it
    /// ended (`ac=<status>`): only for a request that came as a link, and
    /// only once the user has answered it. The wallet knows no app's
    /// website, so every return is asked about on the sheet first
    /// (`pendingReturn`) when `asksToReturn`, and is not opened otherwise.
    /// The app treats it as a nudge to look for the response, never as
    /// proof of anything.
    private func openCallback(
        of request: DashKeyRequest,
        status: AppConnect.CallbackStatus,
        asksToReturn: Bool
    ) {
        guard asksToReturn, pendingRequestArrivedByLink,
              let callback = request.appConnect?.callback,
              let url = AppConnect.callbackURL(callback, status: status) else { return }
        pendingReturn = url
    }

    /// The return to an app the wallet does not know, of a request already
    /// answered: the approve sheet stays up and asks whether to open it
    /// (`openPendingReturn`, `stayInWallet`).
    @Published private(set) var pendingReturn: URL? {
        didSet { returnStepNote = nil }
    }

    /// Why a request that came while the return step is up was not taken,
    /// said on the step's sheet.
    @Published private(set) var returnStepNote: String?

    /// Opens the return the sheet asked about, and closes the sheet.
    func openPendingReturn() {
        guard let url = pendingReturn else { return }
        pendingReturn = nil
        openURL(url)
    }

    /// Closes the sheet without opening the return.
    func stayInWallet() {
        pendingReturn = nil
    }

    /// The shown sheet's row, while its status still offers a disconnect
    /// (`StateActions`): a row that turned Refused or Disconnected while the
    /// sheet asked no longer does.
    private var shownDisconnectable: DAppConnection? {
        guard let shown = shownConnection, let connection = shown.connection,
              AppConnect.StateActions.row(for: shown.status).actions.contains(.disconnect) else { return nil }
        return connection
    }

    /// A disconnect confirmed on the shown sheet. It runs only if the sheet
    /// still offers one; otherwise the sheet says why nothing ran.
    func disconnectShown() {
        guard let connection = shownDisconnectable else {
            connectionSheetMessage = Self.noLongerDisconnectableMessage
            return
        }
        disconnect(connection)
    }

    func disconnect(_ connection: DAppConnection) {
        // Disconnecting an App Connect connection signs an identity update,
        // which takes seconds. It must not overlap anything else that signs
        // one or touches the same records: a second tap, an approval on
        // screen or in flight, a request still resolving.
        guard !isBusyWithAnotherRequest else {
            // The user confirmed it; say why nothing ran.
            show(Self.anotherRequestMessage, from: connection)
            return
        }
        isDisconnecting = true
        Task { [weak self] in
            guard let self else { return }
            self.connectionSheetMessage = nil
            let result: DashConnectDisconnectResult
            do {
                result = try await self.dataSource.disconnect(id: connection.id, scope: connection.scope)
            } catch {
                self.isDisconnecting = false
                // It may have turned some keys off before it failed, or the
                // records changed: what the sheet shows is read again.
                self.updateShownConnection()
                if let shown = self.shownConnection, shown.id == connection.id {
                    self.shownDetails = nil
                    self.shownDetailsFailed = false
                    self.readShownDetails(shown)
                }
                self.show(ConnectionsScreenMessage(
                    kind: .error,
                    text: String(localized: "Could not disconnect: \(error.localizedDescription)",
                        comment: "DashConnect › connection details sheet: error message when disconnecting an app failed. %@ = the reason, an error message.")),
                    from: connection)
                self.runDeferredRefreshIfIdle()
                return
            }
            self.isDisconnecting = false
            self.updateShownConnection()
            self.runDeferredRefreshIfIdle()
            let notTurnedOff = result.keysStillLive > 0 || result.fencesNotPlaced > 0
            guard notTurnedOff || result.keysOnAnotherIdentity || result.keysNotChecked > 0 || result.keysNotAttributable > 0
                || result.unrecordedKeysTurnedOff > 0 || result.responsesMayAppear else { return }
            var texts: [String] = []
            if result.unrecordedKeysTurnedOff > 0 {
                // swiftlint:disable line_length
                texts.append(String(localized: "This also turned off keys on your identity that this wallet has no record of giving (\(result.unrecordedKeysTurnedOff)), such as keys given on another device or DashPay profile keys.",
                    comment: "DashConnect › Connections: message after a disconnect that also turned off keys this wallet did not give. %lld = the number of those keys."))
                // swiftlint:enable line_length
            }
            if result.keysStillLive > 0 {
                texts.append(String(localized: "Not every key was turned off: \(result.keysStillLive) still on your identity. The connection stays listed; disconnect it again to turn them off.",
                    comment: "DashConnect › Connections: message after a disconnect that did not turn off every app key. %lld = the number of keys still on."))
            }
            if result.fencesNotPlaced > 0 {
                texts.append(String(localized: "The sign-in may still land: some temporary keys (\(result.fencesNotPlaced)) may not be placed yet. Disconnect again to be sure they are turned off.",
                    comment: "DashConnect › Connections: message after a disconnect. %lld = the number of temporary keys. Land: take effect on the network."))
            }
            if result.keysNotChecked > 0 {
                texts.append(String(localized: "This wallet could not tell yet which app holds some keys on your identity (\(result.keysNotChecked)), so it left them on. Open Connections again later to check them.",
                    comment: "DashConnect › Connections: message after a disconnect. %lld = the number of keys left on. Connections is this screen's name."))
            }
            if result.keysNotAttributable > 0 {
                // swiftlint:disable line_length
                texts.append(String(localized: "Some keys on your identity (\(result.keysNotAttributable)) may belong to another app of the same developer, so this wallet left them on. Each one shows on its own row in Connections; disconnect it there if you no longer need it.",
                    comment: "DashConnect › Connections: message after a disconnect that left some keys on. %lld = the number of those keys. Connections is this screen's name."))
                // swiftlint:enable line_length
            }
            if result.keysOnAnotherIdentity {
                texts.append(DashConnectPlatformError.grantOnAnotherIdentity.localizedDescription)
            }
            if result.responsesMayAppear {
                // swiftlint:disable line_length
                // Behind a warning that keys stay on, or that some may be
                // the app's and were left on, the note does not say they are off.
                let someLeftOn = notTurnedOff || result.keysNotChecked > 0 || result.keysNotAttributable > 0
                    || result.keysOnAnotherIdentity
                texts.append(someLeftOn
                    ? String(
                        localized: "The app's response may still appear; an App Connect approval or disconnect on this identity after it appears deletes it.",
                        comment: "DashConnect: after a disconnect that left keys on, whose app's response may still land on Platform")
                    : String(
                        localized: "The app's keys are off. Its response may still appear; an App Connect approval or disconnect on this identity after it appears deletes it.",
                        comment: "DashConnect: after a disconnect whose app's response may still land on Platform"))
                // swiftlint:enable line_length
            }
            // Keys still live, or nothing turned off here while the app still
            // has keys elsewhere, is not a success.
            let failed = notTurnedOff || (result.keysOnAnotherIdentity && result.keysTurnedOff == 0)
            self.show(
                ConnectionsScreenMessage(kind: failed ? .error : .notice, text: texts.joined(separator: "\n\n")),
                from: connection)
        }
    }

    /// Reads the active identity again when the screen shows, so a
    /// connection whose update landed or was turned off elsewhere shows as it
    /// is. Skipped while anything else is running; deferred while a connect
    /// request is resolving so it does not contend with intake queries.
    func refreshConnections() async {
        guard !featureUnavailable else { return }
        if isResolvingRequest || pendingRequest != nil || pendingReturn != nil {
            needsConnectionsRefresh = true
            return
        }
        guard !isDisconnecting, !isApproving else { return }
        needsConnectionsRefresh = false
        await dataSource.refreshConnections()
    }

    /// On the connection's sheet while it is up, on the page otherwise;
    /// once a sheet that is going away has gone, since the page cannot show
    /// it over that sheet.
    private func show(_ message: ConnectionsScreenMessage, from connection: DAppConnection) {
        if shownConnection?.id == connection.id {
            connectionSheetMessage = message
        } else if isConnectionSheetOnScreen {
            holdForAfterSheet(message)
        } else {
            self.message = message
        }
    }

    /// A page message waiting for the connection's sheet to go.
    private var messageAfterSheet: ConnectionsScreenMessage?

    /// A page message waiting for the approve sheet to go: the page cannot
    /// show an alert while that sheet is still up.
    private var messageAfterApproveSheet: ConnectionsScreenMessage?

    /// The approve sheet has gone: says what an approval left to say, and runs
    /// any refresh deferred while the request was resolving.
    func approveSheetDismissed() {
        if let waiting = messageAfterApproveSheet {
            messageAfterApproveSheet = nil
            message = waiting
        }
        runDeferredRefreshIfIdle()
    }

    private var deferredRefreshTask: Task<Void, Never>?

    private func runDeferredRefreshIfIdle() {
        guard needsConnectionsRefresh, deferredRefreshTask == nil,
              !featureUnavailable, !isBusyWithAnotherRequest else { return }
        deferredRefreshTask = Task {
            await refreshConnections()
            deferredRefreshTask = nil
            runDeferredRefreshIfIdle()
        }
    }

    /// Waits with `message` for the sheet to go, after any already waiting.
    private func holdForAfterSheet(_ message: ConnectionsScreenMessage) {
        guard let waiting = messageAfterSheet else {
            messageAfterSheet = message
            return
        }
        // An error wins.
        messageAfterSheet = ConnectionsScreenMessage(
            kind: waiting.kind == .error || message.kind == .error ? .error : .success,
            text: waiting.text + "\n\n" + message.text)
    }

    func removeConnection(_ connection: DAppConnection) {
        Task {
            await dataSource.remove(id: connection.id, scope: connection.scope)
        }
    }

    static func defaultDataSource(featureUnavailable: Bool) -> any DashConnectDataSource {
        let isPreview = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
        if isPreview || featureUnavailable {
            return MockDashConnectDataSource()
        }
        return PlatformDashConnectDataSource()
    }
}
