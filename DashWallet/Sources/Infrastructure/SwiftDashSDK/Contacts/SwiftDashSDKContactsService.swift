//
//  SwiftDashSDKContactsService.swift
//  DashWallet
//
//  App-side boundary for the DashPay contacts subsystem (migration
//  Row #18) — the SwiftDashSDK replacement for the DashSync trio
//  `DWDashPayContactsUpdater` (fetch) / `DWDashPayContactsActions`
//  (accept-decline) / Core Data FRC data sources (reads).
//
//  Read model: the SDK's DashPay background sync (started by
//  `PlatformAddressSyncCoordinator`) persists contact-request and
//  contact-profile rows to SwiftData via the Rust persister callback.
//  This service materializes those rows into `[ContactItem]`
//  snapshots — classification: a (owner, contact) pair with BOTH
//  direction rows is established, a single incoming row is a pending
//  incoming request, a single outgoing row is a pending outgoing
//  request. Reads re-run on `NSManagedObjectContextDidSave` (SwiftData
//  posts it under the hood — same mechanism `HomeViewModel` uses for
//  the tx list), debounced, and publish via `@Published` + the typed
//  `contactsDidChangeNotification`.
//
//  Write model: `sendContactRequest` / `acceptContactRequest` follow
//  the exact `DWProfileUpdateCoordinator` sequence — PIN/biometric
//  gate via `DWIdentityAuthorizer`, then `KeychainSigner` into the
//  `ManagedPlatformWallet` call. A request the SDK routes through a key
//  exchange is paid from the Shielded balance instead
//  (`ShieldedTransferCoordinator.sendKeyExchangeContactRequest`), and
//  only with the user's agreement. `ignoreSender` is a local-only mute
//  (no signer, no auth — parity with the legacy decline, which never
//  performed an on-chain action either).
//
//  Singleton justification (per the architecture guardrails): one
//  SwiftData/SDK-backed source of truth consumed by multiple screens
//  (contacts list, add-contact search, notifications badge, user
//  profile) — same shape as `SwiftDashSDKWalletState` and
//  `DWCurrentUserIdentityInfo`. A protocol seam is deliberately
//  deferred until a second implementation (mock/tests) exists; the
//  unit-test target is currently broken repo-wide.
//
//  dashpay target only.
//

import Combine
import CoreData
import Foundation
import SwiftData
import SwiftDashSDK
import UIKit

@MainActor
final class SwiftDashSDKContactsService: ObservableObject {

    static let shared = SwiftDashSDKContactsService()

    private static let logger = AppLogger(category: "swift-sdk-migration.contacts-service")

    /// Posted after every published-snapshot rebuild. New typed name —
    /// consumers migrate here from the legacy
    /// `DWDashPayContactsDidUpdateNotification` as their surfaces are
    /// rewritten (Row #18 phases 2–5).
    static let contactsDidChangeNotification =
        Notification.Name("DWSwiftDashSDKContactsDidChangeNotification")

    // MARK: - Published read model

    /// Established (mutual) contacts, sorted by display title.
    @Published private(set) var contacts: [ContactItem] = []

    /// Pending incoming requests (they asked us), newest first.
    @Published private(set) var incomingRequests: [ContactItem] = []

    /// Pending outgoing requests (we asked them), newest first.
    @Published private(set) var outgoingRequests: [ContactItem] = []

    /// People a contact request is on its way to, or may be, that the wallet
    /// has no stored request for yet: one this app is paying for now, or one
    /// the SDK still holds the pair for. They are not among
    /// `outgoingRequests`, which the notifications count as sent.
    @Published private(set) var unsettledRequests: [ContactItem] = []

    @Published private var missedNotices = MissedContactNotices()

    /// How a request of the current identity ended whose screen was closed
    /// meanwhile, until a screen that lists contacts shows it.
    var missedNotice: ContactActionNotice? {
        missedNotices.notice(for: DWCurrentUserIdentityInfo.shared.identityId)
    }

    // MARK: - Errors

    enum ServiceError: LocalizedError {
        case noWallet
        case noModelContainer
        case noIdentity
        case authCancelled
        case authFailed
        case requestNotFound
        /// The requests that came through key exchanges could not be read, so no request went out.
        case requestsNotRead
        /// The request or answer would be paid from the Shielded balance, and the user was not asked.
        case needsAgreement
        /// The SDK now names another way to the contact than the one the user agreed to.
        case requestWayChanged
        /// The contact's own request waits for an answer.
        case contactAskedFirst
        case sdk(Error)

        var errorDescription: String? {
            switch self {
            case .noWallet:
                return String(localized: "Wallet is not ready", comment: "DashPay › Contacts: error when the wallet is not loaded yet and the contact action cannot run.")
            case .noModelContainer:
                return String(localized: "Storage is not configured",
                    comment: "DashPay › Contacts: error when the wallet's local storage is not set up and the contact action cannot run.")
            case .noIdentity:
                return String(localized: "No DashPay identity is registered",
                    comment: "DashPay › Contacts: error when this wallet has no registered DashPay identity (username account). Identity = the user's DashPay account.")
            case .authCancelled:
                return String(localized: "Authentication cancelled",
                    comment: "DashPay › Contacts: error when the user cancelled the PIN or Face ID check, so the contact action did not run.")
            case .authFailed:
                return String(localized: "Authentication failed", comment: "DashPay › Contacts: error when the PIN or Face ID check failed, so the contact action did not run.")
            case .requestNotFound:
                return String(localized: "Contact request not found", comment: "DashPay › Contacts: error when the contact request the user acted on no longer exists.")
            case .requestsNotRead:
                return Self.requestsNotReadNotice
            case .needsAgreement:
                return String(
                    localized: "A contact request to this person is private and paid from your Shielded balance. Nothing was sent.",
                    comment: "DashPay › Contacts: error when the app would have to pay for a contact request the user did not agree to. Shielded = the wallet's private balance.")
            case .requestWayChanged:
                return String(
                    localized: "The way to send this contact request has changed. Nothing was sent.",
                    comment: "DashPay › Add contact: error when the kind of the contact request, or its cost, is no longer the one the user just agreed to.")
            case .contactAskedFirst:
                return String(
                    localized: "This person has already sent you a contact request. Nothing was sent. Accept their request instead.",
                    comment: "DashPay › Add contact: error when the user sends a contact request to someone whose own request to the user waits for an answer.")
            case .sdk(let underlying):
                return Self.message(for: underlying)
            }
        }

        private static var needsNewerAppNotice: String {
            String(
                localized: "Contact requests with this person need a newer version of the app. Nothing was sent.",
                comment: "DashPay › Contacts: error when the user sends or accepts a contact request of a newer kind, which this version of the app cannot send or answer.")
        }

        private static var requestsNotReadNotice: String {
            String(
                localized: "Your contact requests could not be read, so nothing was sent. Please try again.",
                comment: "DashPay › Contacts: error when the app could not load the user's contact requests from the network, which it does before it sends or accepts one.")
        }

        /// Where the network's DashPay contract takes no new contact request.
        /// The SDK refuses the send before it signs; a network that closed the
        /// document type after the SDK read the contract refuses it itself.
        static var requestsClosedNotice: String {
            String(
                localized: "Contact requests are temporarily unavailable on this network. Your existing contacts and payments to them work as before.",
                comment: "DashPay Contacts: the network takes no new contact request")
        }

        private static func message(for error: Error) -> String {
            if case PlatformWalletError.documentTypeClosedToNewDocuments = error {
                return requestsClosedNotice
            }
            if PlatformRefusal.of(error) == .documentTypeClosed { return requestsClosedNotice }
            switch error {
            case PlatformWalletError.privateContactStoreNotRead:
                return requestsNotReadNotice
            case PlatformWalletError.privateContactRequestNeedsPrivateReply:
                return needsNewerAppNotice
            case PlatformWalletError.keyExchangeRequestsUsedUp:
                return String(
                    localized: "You cannot send this contact any more contact requests. Nothing was sent.",
                    comment: "DashPay › Contacts: error when the user already sent this contact the highest number of contact requests the network allows.")
            case PlatformWalletError.contactInfoNotFullyReadable:
                return String(
                    localized: "The saved details of this contact could not be read in full, so nothing was changed. Please try again later.",
                    comment: "DashPay › Contact profile: error when saving a contact's nickname, note or hidden setting. Saving would have lost details the app could not read.")
            default:
                return PlatformRefusal.text(for: error)
            }
        }
    }

    // MARK: - Private state

    private let authorizer = DWIdentityAuthorizer()
    private var saveObserverCancellable: AnyCancellable?
    private var activeWalletCancellable: AnyCancellable?

    /// Last run of the payments projection (see
    /// `refreshPaymentsProjection`). Throttles the piggyback call in
    /// `refresh()` so the projection's own SwiftData save can't loop
    /// it through the save-observer.
    private var lastPaymentsProjection: Date = .distantPast

    /// What the last read of the requests through key exchanges left, and for
    /// which wallet object. A wallet or network switch loads another object,
    /// for which nothing was read.
    private struct KeyExchangeReadRecord {
        weak var wallet: ManagedPlatformWallet?
        let read: KeyExchangeRead
    }

    @Published private var keyExchangeReadRecord: KeyExchangeReadRecord?

    /// The wallet object whose last read of those requests failed; `nil` after one that ended.
    private struct FailedKeyExchangeRead {
        weak var wallet: ManagedPlatformWallet?
    }

    @Published private var failedKeyExchangeRead: FailedKeyExchangeRead?

    /// The background read under way, so two callers share one.
    private var keyExchangeReadTask: Task<KeyExchangeRead?, Never>?

    /// The wallet object the last read was started for, and when.
    private weak var lastKeyExchangeReadWallet: ManagedPlatformWallet?
    private var lastKeyExchangeRead: Date = .distantPast

    /// What the SDK tracks per contact of `requestStatesOwner`, beside the
    /// stored rows `refresh()` reads.
    private var requestStates: [Data: ContactRequestState] = [:]
    private var requestStatesOwner: Data?
    private var requestStatesTask: Task<Void, Never>?
    private var lastRequestStatesRead: Date = .distantPast

    private var didBecomeActiveCancellable: AnyCancellable?

    /// The requests and answers under way, one per pair.
    private let actionsInFlight = ContactActionsInFlight()

    /// Pairs a request of this process may be on its way for, and since when.
    /// The SDK's holds say when that is over.
    private var unsettledPairs: [ContactPair: Date] = [:]

    private init() {
        // SwiftData posts NSManagedObjectContextDidSave under the hood;
        // the Rust persister saves contact rows off the main context, so
        // debounce bursts (a sync pass upserts request + profile rows
        // back-to-back) into one snapshot rebuild.
        saveObserverCancellable = NotificationCenter.default
            .publisher(for: .NSManagedObjectContextDidSave)
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refresh()
            }
        // The ownerId (current identity id) changes with the active wallet, so
        // a runtime wallet switch invalidates every published snapshot. Rebuild
        // against the new wallet's ownerId. `refresh` reads the ownerId from
        // `DWCurrentUserIdentityInfo`, whose cache the same notification also
        // invalidates — but NotificationCenter delivery order between the two
        // observers isn't guaranteed, so force the identity snapshot fresh here
        // (idempotent revision bump) before reading it.
        activeWalletCancellable = NotificationCenter.default
            .publisher(for: SwiftDashSDKWalletState.activeWalletDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                DWCurrentUserIdentityInfo.shared.refreshFromSDK()
                self?.refresh()
            }
        // A read made while the device was locked could not open every request.
        didBecomeActiveCancellable = NotificationCenter.default
            .publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                guard let self, keyExchangeRead == .keyUnavailable else { return }
                Task { await self.readKeyExchangeRequests() }
            }
        refresh()
    }

    // MARK: - Reads

    /// Rebuild the published snapshots from SwiftData. Cheap enough to
    /// call eagerly; also runs automatically on every (debounced)
    /// SwiftData save.
    func refresh() {
        // Seed / update the DashPay-payment overlay alongside every snapshot
        // rebuild (service init covers the launch case, where the home tx
        // list renders before the first contacts sync pass).
        DashPayPaymentTxLookup.shared.refresh()
        guard let ownerId = DWCurrentUserIdentityInfo.shared.identityId,
              let modelContainer = SwiftDashSDKHost.shared.modelContainer else {
            // No identity (or storage not up yet) — an empty contact
            // list is the true state, not an error.
            if !contacts.isEmpty || !incomingRequests.isEmpty || !outgoingRequests.isEmpty || !unsettledRequests.isEmpty {
                contacts = []
                incomingRequests = []
                outgoingRequests = []
                unsettledRequests = []
                NotificationCenter.default.post(name: Self.contactsDidChangeNotification, object: nil)
            }
            return
        }

        let context = modelContainer.mainContext

        let requestRows: [PersistentDashpayContactRequest]
        let profileRows: [PersistentDashpayContactProfile]
        do {
            requestRows = try context.fetch(FetchDescriptor<PersistentDashpayContactRequest>(
                predicate: PersistentDashpayContactRequest.predicate(ownerIdentityId: ownerId)))
            profileRows = try context.fetch(FetchDescriptor<PersistentDashpayContactProfile>(
                predicate: PersistentDashpayContactProfile.predicate(ownerIdentityId: ownerId)))
        } catch {
            Self.logger.error("👥 CONTACTS :: SwiftData fetch failed: \(error)")
            return
        }

        let profilesByContact = Dictionary(
            profileRows.map { ($0.contactIdentityId, $0) },
            uniquingKeysWith: { first, _ in first })

        // Group request rows into (contact → directions present).
        var rowsByContact: [Data: [PersistentDashpayContactRequest]] = [:]
        for row in requestRows {
            rowsByContact[row.contactIdentityId, default: []].append(row)
        }

        if requestStatesOwner != ownerId {
            requestStatesOwner = ownerId
            requestStates = [:]
        }

        var established: [ContactItem] = []
        var incoming: [ContactItem] = []
        var outgoing: [ContactItem] = []
        let payments = actionsInFlight.payments(of: ownerId)

        for (contactId, rows) in rowsByContact {
            let hasIncoming = rows.contains { !$0.isOutgoing }
            let hasOutgoing = rows.contains { $0.isOutgoing }
            let relationship: ContactRelationship
            if hasIncoming && hasOutgoing {
                relationship = .established
            } else if hasIncoming {
                relationship = .incoming
            } else {
                relationship = .outgoing
            }

            let profile = profilesByContact[contactId]
            let requestState = requestStates[contactId] ?? ContactRequestState()
            let newestMillis = rows.map(\.createdAtMillis).max() ?? 0
            let incomingMillis = rows.filter { !$0.isOutgoing }.map(\.createdAtMillis).max()
            let outgoingMillis = rows.filter { $0.isOutgoing }.map(\.createdAtMillis).max()
            let item = ContactItem(
                contactIdentityId: contactId,
                relationship: relationship,
                username: usernameHint(for: contactId),
                profileDisplayName: profile?.displayName,
                // Owner-private contact meta lives on the request rows
                // (the persister mirrors EstablishedContact state onto
                // both directions; take the first non-nil).
                alias: rows.compactMap(\.contactAlias).first(where: { !$0.isEmpty }),
                note: rows.compactMap(\.contactNote).first(where: { !$0.isEmpty }),
                isHidden: rows.contains(where: \.contactHidden),
                // The persister mirrors the flag onto both direction
                // rows, so either carrying it means the channel is
                // broken.
                paymentChannelBroken: rows.contains(where: \.paymentChannelBroken),
                avatarURL: profile?.avatarUrl,
                publicMessage: profile?.publicMessage,
                createdAt: Date(timeIntervalSince1970: TimeInterval(newestMillis) / 1000),
                incomingCreatedAt: incomingMillis.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) },
                outgoingCreatedAt: outgoingMillis.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) },
                requestKind: requestState.kind(for: relationship),
                hold: payments[contactId] == nil ? requestState.hold : .sending,
                holdsPrivateAddress: requestState.holdsPrivateAddress)

            switch relationship {
            case .established: established.append(item)
            case .incoming: incoming.append(item)
            case .outgoing: outgoing.append(item)
            }
        }

        contacts = established.sorted {
            $0.displayTitle.localizedCaseInsensitiveCompare($1.displayTitle) == .orderedAscending
        }
        incomingRequests = incoming.sorted { $0.createdAt > $1.createdAt }
        outgoingRequests = outgoing.sorted { $0.createdAt > $1.createdAt }

        let maybeSent = contactsMaybeAsked(ownerId: ownerId, context: context)
            .filter { rowsByContact[$0.key] == nil }
        let holds = maybeSent.keys.reduce(into: [Data: ContactHold]()) { $0[$1] = requestStates[$1]?.hold }
        unsettledRequests = Self.unsettledItems(
            payments: payments, maybeSent: maybeSent, holds: holds, stored: Set(rowsByContact.keys),
            username: { usernameHint(for: $0) })

        Self.logger.info("👥 CONTACTS :: snapshot rebuilt — \(established.count, privacy: .public) established, \(incoming.count, privacy: .public) incoming, \(outgoing.count, privacy: .public) outgoing")
        NotificationCenter.default.post(name: Self.contactsDidChangeNotification, object: nil)

        backfillMissingUsernames(established + incoming + outgoing)
        updateRequestStates(for: Array(rowsByContact.keys) + maybeSent.keys, ownerId: ownerId)
        readKeyExchangeRequestsIfDue(every: Self.keyExchangeReadInterval)

        // Keep the payment-history rows complete without any screen
        // open (see refreshPaymentsProjection): ride the snapshot refresh
        // at most once a minute.
        if Date().timeIntervalSince(lastPaymentsProjection) > 60 {
            refreshPaymentsProjection()
        }
    }

    /// The people a contact request may have gone to, with when: the requests
    /// of this process that ended without a proved outcome, and the recipients
    /// of the private requests in the Shielded history, which outlives it. The
    /// history does not say which identity sent one; the SDK's hold on the
    /// pair does.
    private func contactsMaybeAsked(ownerId: Data, context: ModelContext) -> [Data: Date] {
        var contacts: [Data: Date] = [:]
        for (pair, since) in unsettledPairs where pair.ownerId == ownerId {
            contacts[pair.contactId] = since
        }
        guard let walletId = SwiftDashSDKHost.shared.wallet?.walletId else { return contacts }
        let kind = ShieldedActivityItem.Kind.privateContactRequest.rawValue
        let failed = ShieldedActivityItem.Status.failed.rawValue
        let descriptor = FetchDescriptor<PersistentShieldedActivity>(
            predicate: #Predicate { $0.walletId == walletId && $0.kindTag == kind && $0.status != failed })
        do {
            for row in try context.fetch(descriptor) where row.counterparty.count == 32 {
                contacts[row.counterparty] = contacts[row.counterparty] ?? row.createdAt
            }
        } catch {
            Self.logger.error("👥 CONTACTS :: Shielded activity fetch failed: \(error)")
        }
        return contacts
    }

    /// The rows of `unsettledRequests`, newest first: whom this app is paying a
    /// request to, and whom it may have gone to while the SDK holds the pair.
    /// A contact with a stored request has a row of its own.
    static func unsettledItems(
        payments: [Data: (contactName: String?, since: Date)],
        maybeSent: [Data: Date],
        holds: [Data: ContactHold],
        stored: Set<Data>,
        username: (Data) -> String?
    ) -> [ContactItem] {
        func item(_ contactId: Data, name: String?, since: Date, hold: ContactHold) -> ContactItem {
            ContactItem(
                contactIdentityId: contactId, relationship: .outgoing, username: name,
                profileDisplayName: nil, alias: nil, note: nil, isHidden: false, paymentChannelBroken: false,
                avatarURL: nil, publicMessage: nil, createdAt: since, incomingCreatedAt: nil,
                outgoingCreatedAt: since, requestKind: .unknown, hold: hold, holdsPrivateAddress: false)
        }
        let paying = payments.filter { !stored.contains($0.key) }.map { contactId, payment in
            item(contactId, name: payment.contactName ?? username(contactId), since: payment.since, hold: .sending)
        }
        let held = maybeSent.compactMap { contactId, since -> ContactItem? in
            guard !stored.contains(contactId), payments[contactId] == nil, let hold = holds[contactId] else { return nil }
            return item(contactId, name: username(contactId), since: since, hold: hold)
        }
        return (paying + held).sorted { $0.createdAt > $1.createdAt }
    }

    /// Has the SDK store the DashPay payment history of the main identity
    /// again, so its `PersistentDashpayPayment` rows are what the wallet holds.
    ///
    /// The SDK stores a payment when it records it and is the only writer of
    /// these rows; this call repairs rows that are missing or behind. It
    /// returns once they are stored, and throws when the store refuses them.
    func refreshPaymentsProjection() {
        guard let manager = SwiftDashSDKHost.shared.manager,
              let wallet = SwiftDashSDKHost.shared.wallet,
              let ownerId = DWCurrentUserIdentityInfo.shared.identityId else {
            // No identity yet: nothing was pulled, so leave the piggyback
            // throttle unarmed. Arming it here spent the launch's first
            // window on a call that returned immediately — the identity
            // typically lands seconds later, and the next chance to project
            // its payments was then a minute away.
            return
        }
        lastPaymentsProjection = Date()
        do {
            let payments = try manager.refreshDashPayPayments(
                walletId: wallet.walletId,
                identityId: ownerId)
            Self.logger.info("👥 CONTACTS :: payments projection — \(payments.count, privacy: .public) row(s)")
        } catch {
            Self.logger.error("👥 CONTACTS :: payments projection failed: \(error)")
        }
        // The rows may have changed; keep the tx-list
        // classification overlay in step.
        DashPayPaymentTxLookup.shared.refresh()
    }

    // MARK: - Requests through key exchanges

    /// How often the app reads them while it runs. The SDK's own DashPay sync
    /// does not, so without this one that arrives shows only after an action.
    private static let keyExchangeReadInterval: TimeInterval = 300

    /// How often a screen that lists requests reads them while it is shown.
    private static let keyExchangeReadIntervalOnScreen: TimeInterval = 60

    /// What the last read of the active wallet's requests left; `nil` while
    /// none has finished in this process.
    var keyExchangeRead: KeyExchangeRead? { Self.read(in: keyExchangeReadRecord) }

    /// `keyExchangeRead` now and after every read that ended. A read that
    /// failed leaves the record of the one before it, so it is not told here.
    var keyExchangeReads: AnyPublisher<KeyExchangeRead?, Never> {
        $keyExchangeReadRecord.map { Self.read(in: $0) }.eraseToAnyPublisher()
    }

    /// Whether the active wallet's last read failed, which `keyExchangeReads` does not tell; now and after every read.
    var keyExchangeReadFailures: AnyPublisher<Bool, Never> {
        $failedKeyExchangeRead
            .map { failed in failed?.wallet.map { $0 === SwiftDashSDKHost.shared.wallet } ?? false }
            .eraseToAnyPublisher()
    }

    private static func read(in record: KeyExchangeReadRecord?) -> KeyExchangeRead? {
        guard let record, let wallet = record.wallet, wallet === SwiftDashSDKHost.shared.wallet else { return nil }
        return record.read
    }

    /// Reads the requests that come through key exchanges. Every action runs
    /// this before it asks for the route, and the background read uses it too.
    @discardableResult
    private func readKeyExchangeRequests(of wallet: ManagedPlatformWallet) async throws -> KeyExchangeRead {
        lastKeyExchangeReadWallet = wallet
        lastKeyExchangeRead = Date()
        let read: KeyExchangeRead
        do {
            let result = try await wallet.syncKeyExchangeContactRequests(secretStore: KeyExchangeSecretStore())
            read = KeyExchangeRead(
                disposition: result.disposition, wrappingKeyUnavailable: result.wrappingKeyUnavailable)
            keyExchangeReadRecord = KeyExchangeReadRecord(wallet: wallet, read: read)
            failedKeyExchangeRead = nil
            Self.logger.info("👥 CONTACTS :: key exchange requests read — \(result.requests.count, privacy: .public) new, \(String(describing: read), privacy: .public)")
        } catch PlatformWalletError.protocolVersionNotActive(let message, let payment) {
            keyExchangeReadRecord = KeyExchangeReadRecord(wallet: wallet, read: .notActive)
            failedKeyExchangeRead = nil
            throw PlatformWalletError.protocolVersionNotActive(message, payment: payment)
        } catch {
            failedKeyExchangeRead = FailedKeyExchangeRead(wallet: wallet)
            throw error
        }
        // What the read settled is not all in the stored rows.
        lastRequestStatesRead = .distantPast
        // Only now may the wallet name the contact a private address was given to.
        PlatformAddressSyncCoordinator.shared.receivedPrivatePayments.refresh()
        return read
    }

    /// The background read: a failure is logged, and the next one is due as
    /// usual. The answer to a route says whether a missed request matters.
    /// Returns what this very read left, nil when it failed.
    @discardableResult
    private func readKeyExchangeRequests() async -> KeyExchangeRead? {
        if let running = keyExchangeReadTask { return await running.value }
        guard let wallet = SwiftDashSDKHost.shared.wallet,
              DWCurrentUserIdentityInfo.shared.identityId != nil else { return nil }
        let task = Task<KeyExchangeRead?, Never> {
            do {
                let read = try await self.readKeyExchangeRequests(of: wallet)
                self.refresh()
                return read
            } catch PlatformWalletError.protocolVersionNotActive {
                // There are none to read.
                return .notActive
            } catch {
                Self.logger.error("👥 CONTACTS :: background read of key exchange requests failed: \(error)")
                return nil
            }
        }
        keyExchangeReadTask = task
        let read = await task.value
        keyExchangeReadTask = nil
        return read
    }

    private func readKeyExchangeRequestsIfDue(every interval: TimeInterval) {
        guard keyExchangeReadTask == nil, keyExchangeRead != .notActive,
              let wallet = SwiftDashSDKHost.shared.wallet,
              wallet !== lastKeyExchangeReadWallet
              || Date().timeIntervalSince(lastKeyExchangeRead) >= interval else { return }
        Task { await self.readKeyExchangeRequests() }
    }

    /// Reads the requests again and again until the caller's task is cancelled:
    /// for as long as a screen that lists them is shown.
    func keepRequestsCurrent() async {
        while !Task.isCancelled {
            readKeyExchangeRequestsIfDue(every: Self.keyExchangeReadIntervalOnScreen)
            try? await Task.sleep(for: .seconds(15))
        }
    }

    /// Asks the SDK how the requests of `contactIds` travelled and whether one
    /// holds the pair, and rebuilds the snapshot when an answer is new. One pass
    /// runs at a time, at most every 15 seconds unless a contact has no answer
    /// yet or a read has just finished.
    private func updateRequestStates(for contactIds: [Data], ownerId: Data) {
        guard requestStatesTask == nil, !contactIds.isEmpty,
              let manager = SwiftDashSDKHost.shared.manager,
              let wallet = SwiftDashSDKHost.shared.wallet else { return }
        let isDue = Date().timeIntervalSince(lastRequestStatesRead) >= 15
            || contactIds.contains { requestStates[$0] == nil }
        guard isDue else { return }
        lastRequestStatesRead = Date()
        let known = requestStates
        let hasKeyExchanges = keyExchangeRead != .notActive
        requestStatesTask = Task {
            let pairs = await Task.detached(priority: .utility) {
                Self.pairStates(wallet: wallet, ownerId: ownerId, contactIds: contactIds)
            }.value
            var states: [Data: ContactRequestState] = [:]
            for contactId in contactIds {
                var state = known[contactId] ?? ContactRequestState()
                // A read that failed keeps what was known before it.
                if let pair = pairs[contactId] {
                    state.hold = pair.hold
                    if let holds = pair.holdsPrivateAddress { state.holdsPrivateAddress = holds }
                }
                if !hasKeyExchanges {
                    state.sentKind = .older
                    state.receivedKind = .older
                } else if let latest = try? await manager.latestContactRequests(
                    walletId: wallet.walletId, identityId: ownerId, contactId: contactId) {
                    state.sentKind = ContactRequestKind(latest.sent)
                    state.receivedKind = ContactRequestKind(latest.received)
                }
                states[contactId] = state
            }
            self.requestStatesTask = nil
            // The answers belong to a wallet that was switched away meanwhile:
            // the snapshot asks for the current one's.
            if self.requestStatesOwner == ownerId, wallet === SwiftDashSDKHost.shared.wallet {
                guard states != self.requestStates else { return }
                self.requestStates = states
            } else {
                self.lastRequestStatesRead = .distantPast
            }
            self.refresh()
        }
    }

    /// The wallet's own state of a pair, read without the network.
    private struct PairState: Sendable {
        let hold: ContactHold?
        /// nil when it could not be read.
        let holdsPrivateAddress: Bool?
    }

    /// The state of each pair, without an entry for a contact whose hold could
    /// not be read. The SDK's reads wait for its locks, so this runs off the main
    /// actor.
    private nonisolated static func pairStates(
        wallet: ManagedPlatformWallet, ownerId: Data, contactIds: [Data]
    ) -> [Data: PairState] {
        guard let identity = try? wallet.managedIdentity(identityId: ownerId) else { return [:] }
        var states: [Data: PairState] = [:]
        for contactId in contactIds {
            states[contactId] = try? PairState(
                hold: ContactHold.hold(
                    publicRequestUnconfirmed: wallet.publicContactRequestUnconfirmed(
                        senderId: ownerId, recipientId: contactId),
                    privatePairHeld: wallet.privatePairHeld(senderId: ownerId, recipientId: contactId),
                    keyExchangePending: identity.isKeyExchangeRequestPending(contactId: contactId)),
                holdsPrivateAddress: holdsPrivateAddress(of: contactId, in: identity))
        }
        return states
    }

    private nonisolated static func holdsPrivateAddress(of contactId: Data, in identity: ManagedIdentity) -> Bool? {
        do {
            return try LiveContactRequestAddressReader.latestAddress(of: contactId, in: identity) != nil
        } catch {
            logger.error("👥 CONTACTS :: a contact's private address could not be read: \(error)")
            return nil
        }
    }

    // MARK: - Notifications read-state (bell badge)

    /// Injected by `NotificationsBootstrap` as a static seam, because this
    /// singleton is created before the notifications graph exists and must
    /// not depend on the module directly. Fired by every
    /// `markNotificationsViewed`, so the notifications module can clear
    /// the tray's dashpay thread and its store seen-state whenever the
    /// bell screen was viewed. `nil` until the graph is built (and in
    /// builds without it): viewing then only advances the marker.
    static var notificationsViewedHandler: (() -> Void)?

    /// Contact events the notifications screen has not shown yet: pending
    /// incoming and outgoing requests plus established-contact events —
    /// every row the screen renders. Read from the recorded event keys
    /// (`DashPayNotificationsReadState`); until the first viewing records
    /// any, the legacy `DWNotificationsModel` date marker answers, so
    /// upgrade installs don't re-badge everything the user already saw.
    var unreadNotificationCount: Int {
        let options = DWGlobalOptions.sharedInstance()
        return DashPayNotificationsReadState.unreadCount(
            incoming: incomingRequests,
            outgoing: outgoingRequests,
            contacts: contacts,
            lastViewed: options.mostRecentViewedNotificationDate,
            viewedKeys: options.viewedNotificationEventKeys.map(Set.init))
    }

    /// Record every rendered event — incoming, outgoing, established — as
    /// viewed, and advance the legacy date marker alongside it. Re-firing on
    /// multiple exit paths is harmless: the key set only grows (within its
    /// bound) and the marker never moves backward. Reposts the change
    /// notification when either moved, so the bell badge re-renders, and
    /// always fires `notificationsViewedHandler` — stale delivered dashpay
    /// notifications must clear whenever the screen was viewed.
    func markNotificationsViewed() {
        defer { Self.notificationsViewedHandler?() }
        let options = DWGlobalOptions.sharedInstance()
        let previousKeys = options.viewedNotificationEventKeys.map(Set.init)
        let recordedKeys = DashPayNotificationsReadState.recordingViewed(
            incoming: incomingRequests,
            outgoing: outgoingRequests,
            contacts: contacts,
            previous: previousKeys)
        var changed = false
        if let stored = DashPayNotificationsReadState.storedValue(forRecorded: recordedKeys,
                                                                 previous: previousKeys) {
            options.viewedNotificationEventKeys = stored
            changed = true
        }
        if let advanced = DashPayNotificationsReadState.advancedMarker(
            incoming: incomingRequests,
            outgoing: outgoingRequests,
            contacts: contacts,
            lastViewed: options.mostRecentViewedNotificationDate) {
            options.mostRecentViewedNotificationDate = advanced
            changed = true
        }
        guard changed else { return }
        NotificationCenter.default.post(name: Self.contactsDidChangeNotification, object: nil)
    }

    /// On-demand sync pass (pull-to-refresh). The background loop
    /// already runs every 15s; this shortens the wait after a
    /// user-visible action. It also reads the requests that come through key
    /// exchanges, which that loop does not. Errors are logged, not thrown —
    /// the background reads retry anyway.
    /// Returns what this pass's read of those requests left, nil when it failed:
    /// `keyExchangeRead` then still tells of the read before it.
    @discardableResult
    func syncNow() async -> KeyExchangeRead? {
        guard let manager = SwiftDashSDKHost.shared.manager else { return nil }
        do {
            let summary = try await manager.dashPaySyncNow()
            Self.logger.info("👥 CONTACTS :: syncNow — \(summary.success, privacy: .public) ok, \(summary.errors, privacy: .public) failed")
        } catch {
            Self.logger.error("👥 CONTACTS :: syncNow failed: \(error)")
        }
        let read = await readKeyExchangeRequests()
        // A pass may have recorded new payment entries Rust-side;
        // pull them into SwiftData so the profile sheet sees them.
        refreshPaymentsProjection()
        return read
    }

    // MARK: - Actions

    /// What `perform` does with a contact.
    private enum ContactAction {
        /// `usernameHint` is the DPNS label the user picked.
        case request(usernameHint: String?)
        /// The answer to the contact's own request, which accepts it.
        case answer

        var logName: String {
            switch self {
            case .request: return "request"
            case .answer: return "answer"
            }
        }
    }

    /// Runs a contact request, or the answer to one, in the one order every
    /// such action takes: the user's approval, the step the SDK names now, its
    /// comparison with the one the user agreed to, and only then the way that
    /// step stands for. A part that throws stops the ones after it, so a
    /// refused PIN reads nothing, and a step that has changed adds no key and
    /// sends nothing.
    ///
    /// `agreed` is the step the user was shown, or `nil` where none was. An
    /// action without it goes the classical way, on which it adds the
    /// identity's own missing keys, and never pays from the Shielded balance.
    /// Every paid action needs an agreement of its own.
    ///
    /// The parts are injected so tests run without an SDK.
    static func runContactAction<Output>(
        agreed: ContactRequestStep?,
        authorize: () async throws -> Void,
        currentStep: () async throws -> ContactRequestStep,
        ensureOwnKeys: () async throws -> Void,
        sendClassical: () async throws -> Output,
        sendThroughKeyExchange: () async throws -> Output
    ) async throws -> Output {
        try await authorize()
        let step = try await currentStep()
        if let agreed, agreed != step { throw ServiceError.requestWayChanged }
        switch step {
        case .keyExchange where agreed == .keyExchange:
            return try await sendThroughKeyExchange()
        case .keyExchange, .addKeyExchangeKeys:
            throw ServiceError.needsAgreement
        // The send itself refuses for a contact that has no classical keys.
        case .classical, .enableDashPay, .notAvailable:
            try await ensureOwnKeys()
            return try await sendClassical()
        }
    }

    /// The step the SDK names now for `contactId`, after a read of the requests
    /// that come through key exchanges.
    private func currentStep(
        wallet: ManagedPlatformWallet,
        ownerId: Data,
        contactId: Data,
        eligibleClassically: () async -> Bool? = { nil }
    ) async throws -> ContactRequestStep {
        try await Self.contactRequestStep(
            readKeyExchangeRequests: { try await self.readKeyExchangeRequests(of: wallet) },
            route: { try await wallet.contactRequestRoute(identityId: ownerId, contactId: contactId) },
            eligibleClassically: eligibleClassically)
    }

    /// What a request to a contact, or the answer to one from them, takes.
    ///
    /// From protocol version 16 a request can also come through a key
    /// exchange. The SDK refuses a classical one between two identities that
    /// hold key exchange keys until the wallet has read those requests in this
    /// process (code 74), so the read comes first. Below that version there are
    /// no key exchanges and the SDK is not asked for a route. A read that ends
    /// without an error can still have left requests for later; the SDK then
    /// says with the route whether they matter for this contact.
    ///
    /// The reads are injected so tests run without an SDK.
    static func contactRequestStep(
        readKeyExchangeRequests: () async throws -> Void,
        route: () async throws -> ContactRequestRoute,
        eligibleClassically: () async -> Bool? = { nil }
    ) async throws -> ContactRequestStep {
        do {
            try await readKeyExchangeRequests()
        } catch PlatformWalletError.protocolVersionNotActive {
            return .step(route: nil, eligibleClassically: await eligibleClassically())
        } catch {
            logger.error("👥 CONTACTS :: reading key exchange contact requests failed: \(error)")
            throw ServiceError.requestsNotRead
        }
        do {
            return .step(route: try await route(), eligibleClassically: nil)
        } catch {
            logger.error("👥 CONTACTS :: contact request route failed: \(error)")
            throw ServiceError.sdk(error)
        }
    }

    /// What a contact request to `contactId` takes now, for the screen that
    /// asks the user before it is sent. It reads the network, asks for no PIN
    /// and sends nothing.
    func previewContactRequest(to contactId: Data) async throws -> ContactActionPreview {
        let (wallet, _, ownerId) = try requireContext()
        let step = try await currentStep(
            wallet: wallet, ownerId: ownerId, contactId: contactId,
            eligibleClassically: { await self.contactRequestEligibility(for: [contactId])[contactId] })
        return try await preview(of: step, wallet: wallet, pair: ContactPair(ownerId: ownerId, contactId: contactId))
    }

    /// What accepting the request from `contactId` takes now, for the screen
    /// that asks the user before the answer is sent; `nil` when it is answered
    /// already. It reads the network, asks for no PIN and sends nothing.
    func previewAnswer(to contactId: Data) async throws -> ContactActionPreview? {
        let (wallet, _, ownerId) = try requireContext()
        let pair = ContactPair(ownerId: ownerId, contactId: contactId)
        // The step first: it reads the requests that come through key exchanges.
        let step = try await currentStep(wallet: wallet, ownerId: ownerId, contactId: contactId)
        guard try await waitingRequest(wallet: wallet, pair: pair) != nil else {
            refresh()
            return nil
        }
        return try await preview(of: step, wallet: wallet, pair: pair)
    }

    private func preview(
        of step: ContactRequestStep, wallet: ManagedPlatformWallet, pair: ContactPair
    ) async throws -> ContactActionPreview {
        let (ownerId, contactId) = (pair.ownerId, pair.contactId)
        // The SDK's reads wait for its locks.
        let (hold, hasKeyExchange) = await Task.detached(priority: .userInitiated) {
            (Self.pairStates(wallet: wallet, ownerId: ownerId, contactIds: [contactId])[contactId]?.hold,
             (try? wallet.keyExchanges(ownerId: ownerId))?.contains { $0.counterpartyId == contactId } ?? false)
        }.value
        guard step == .keyExchange, hold == nil else { return ContactActionPreview(step: step, hold: hold) }
        guard let manager = SwiftDashSDKHost.shared.manager else { throw ServiceError.noWallet }

        ShieldedProverWarmup.shared.request(.shieldedRoute)
        let feeCredits = await ContactRequestCost.estimateCredits(
            hasKeyExchange: hasKeyExchange,
            fee: { try await manager.privateDocumentCreateFee(contractId: $0, documentTypeName: $1, entryCount: 1) },
            paymentFee: { try manager.estimateShieldedFee(kind: .transfer) })
        return ContactActionPreview(
            step: step,
            feeCredits: feeCredits,
            refusal: ContactRequestCost.refusal(
                estimatedCredits: feeCredits,
                balance: PlatformAddressSyncCoordinator.shared.shieldedBalanceState,
                poolNoteCount: ShieldedIdentityFundingReadiness.shared.latchedPoolNoteCount))
    }

    /// Send a contact request, after the PIN or biometrics. `usernameHint` is
    /// the DPNS label the user picked in search, stored locally so the row of
    /// the request can render a name before the profile cache syncs.
    ///
    /// `agreed` is the step the user was shown (`previewContactRequest(to:)`)
    /// and agreed to. Without it the request goes the classical way or not at
    /// all: it is never paid from the Shielded balance.
    ///
    /// The send runs in a task of the service, so closing the screen that asked
    /// for it does not stop one that may be paid for already.
    ///
    /// Throws `ServiceError.authCancelled` when the user backs out of the PIN
    /// prompt and `ServiceError.needsAgreement` for a request that needs one
    /// and has none. Every other end is the outcome.
    func sendContactRequest(
        to recipientId: Data,
        usernameHint: String?,
        agreed: ContactRequestStep?
    ) async throws -> ContactActionOutcome {
        try await Task {
            try await self.perform(.request(usernameHint: usernameHint), with: recipientId, agreed: agreed)
        }.value
    }

    /// Accept the request from `senderId` with a request back, after the PIN or
    /// biometrics. The SDK registers the external contact account of a
    /// classical one on establish, which is what later makes
    /// `sendDashPayPayment` to this contact possible.
    ///
    /// `agreed` is the step the user was shown (`previewAnswer(to:)`), or
    /// `.classical` where the answer costs nothing they have to agree to. The
    /// answer runs in a task of the service and ends as a request does; one the
    /// contact already has ends as `alreadySent`. The SDK does not say whether
    /// an answer was paid for, so no text may claim that it was.
    func acceptContactRequest(
        from senderId: Data,
        agreed: ContactRequestStep
    ) async throws -> ContactActionOutcome {
        try await Task {
            try await self.perform(.answer, with: senderId, agreed: agreed)
        }.value
    }

    private func perform(
        _ action: ContactAction,
        with contactId: Data,
        agreed: ContactRequestStep?
    ) async throws -> ContactActionOutcome {
        let context: (wallet: ManagedPlatformWallet, modelContainer: ModelContainer, ownerId: Data)
        do {
            context = try requireContext()
        } catch {
            return .of(error, sentOn: nil)
        }
        let pair = ContactPair(ownerId: context.ownerId, contactId: contactId)
        defer { refresh() }
        return try await actionsInFlight.run(pair) {
            try await self.perform(
                action, wallet: context.wallet, modelContainer: context.modelContainer, pair: pair, agreed: agreed)
        }
    }

    /// The action itself, once it has the pair. The user can switch to another
    /// wallet while it runs, so everything it keeps goes by `pair.ownerId`.
    private func perform(
        _ action: ContactAction,
        wallet: ManagedPlatformWallet,
        modelContainer: ModelContainer,
        pair: ContactPair,
        agreed: ContactRequestStep?
    ) async throws -> ContactActionOutcome {
        let nameKey = Self.hintKey(for: pair)
        // Before the request goes out: a wallet that is removed meanwhile takes
        // the names of its contacts with it.
        let keepName = {
            guard case .request(let usernameHint?) = action, !usernameHint.isEmpty, let nameKey else { return }
            UserDefaults.standard.set(usernameHint, forKey: nameKey)
        }
        // The proving key builds while the user enters the PIN.
        let timing = agreed == .keyExchange
            ? ShieldedProverWarmup.shared.beginProofOperation(.privateContactRequest) : nil

        let outcome: ContactActionOutcome
        do {
            outcome = try await Self.runContactAction(
                agreed: agreed,
                authorize: { try await self.authorize() },
                currentStep: {
                    try await self.currentStep(wallet: wallet, ownerId: pair.ownerId, contactId: pair.contactId)
                },
                ensureOwnKeys: {
                    try await self.ensureOwnDashPayKeys(
                        wallet: wallet, ownerId: pair.ownerId, modelContainer: modelContainer)
                },
                sendClassical: {
                    keepName()
                    return try await self.sendClassical(
                        action, wallet: wallet, modelContainer: modelContainer, pair: pair)
                },
                sendThroughKeyExchange: {
                    guard let timing else { throw ServiceError.needsAgreement }
                    keepName()
                    return try await self.sendPrivate(action, wallet: wallet, pair: pair, timing: timing)
                })
        } catch ServiceError.authCancelled {
            throw ServiceError.authCancelled
        } catch ServiceError.needsAgreement {
            throw ServiceError.needsAgreement
        } catch {
            // Thrown before anything was handed to the SDK.
            outcome = .of(error, sentOn: nil)
        }

        Self.logger.info("👥 CONTACTS :: \(action.logName, privacy: .public) to \(pair.contactId.prefix(4).map { String(format: "%02x", $0) }.joined(), privacy: .private)… ended \(outcome.logName, privacy: .public)")
        if outcome.mayHaveReachedContact {
            if let hold = outcome.hold {
                unsettledPairs[pair] = Date()
                // Until the SDK's own holds are read again, so a stored row
                // offers nothing meanwhile either.
                if requestStatesOwner == pair.ownerId {
                    requestStates[pair.contactId, default: ContactRequestState()].hold = hold
                }
                lastRequestStatesRead = .distantPast
            }
            // Land the new outgoing row in SwiftData without waiting for
            // the next background pass.
            Task { await self.syncNow() }
        }
        return outcome
    }

    private func sendClassical(
        _ action: ContactAction,
        wallet: ManagedPlatformWallet,
        modelContainer: ModelContainer,
        pair: ContactPair
    ) async throws -> ContactActionOutcome {
        guard let signer = SwiftDashSDKHost.shared.keychainSigner(over: modelContainer) else {
            throw ServiceError.noWallet
        }
        var answered: ContactRequest?
        if case .answer = action {
            guard let request = try await waitingRequest(wallet: wallet, pair: pair) else { return .alreadySent }
            answered = request
        }
        do {
            if let answered {
                _ = try await wallet.acceptContactRequest(answered, signer: signer)
                return .sent
            }
            let result = try await wallet.sendContactRequest(
                senderIdentityId: pair.ownerId,
                recipientIdentityId: pair.contactId,
                intent: .first,
                accountLabel: nil,
                autoAcceptProof: nil,
                signer: signer)
            switch result {
            case .sent: return .sent
            case .alreadySent: return .alreadySent
            }
        } catch {
            Self.logger.error("👥 CONTACTS :: classical \(action.logName, privacy: .public) failed: \(error)")
            return .of(ServiceError.sdk(error), sentOn: .classical)
        }
    }

    /// Sends the request, or the answer to theirs, through a key exchange, paid
    /// from the Shielded balance. A contact whose own request waits is not sent
    /// another one: the answer to theirs is what connects the two.
    private func sendPrivate(
        _ action: ContactAction,
        wallet: ManagedPlatformWallet,
        pair: ContactPair,
        timing: ShieldedProofTiming
    ) async throws -> ContactActionOutcome {
        guard let manager = SwiftDashSDKHost.shared.manager else { throw ServiceError.noWallet }
        var answered: ContactRequest?
        var contactName: String?
        switch action {
        case .answer:
            guard let request = try await waitingRequest(wallet: wallet, pair: pair) else { return .alreadySent }
            answered = request
        case .request(let usernameHint):
            guard try storedRequest(wallet: wallet, pair: pair) == nil else { throw ServiceError.contactAskedFirst }
            contactName = usernameHint
        }

        actionsInFlight.startPaying(pair, contactName: contactName)
        refresh()
        let poolNoteCount = ShieldedIdentityFundingReadiness.shared.latchedPoolNoteCount
        do {
            if let answered {
                try await ShieldedTransferCoordinator.answerThroughKeyExchange(
                    answered, on: manager, walletId: wallet.walletId, poolNoteCount: poolNoteCount, timing: timing)
                return .sent
            }
            let result = try await ShieldedTransferCoordinator.sendKeyExchangeContactRequest(
                on: manager, walletId: wallet.walletId, sender: pair.ownerId, recipient: pair.contactId,
                poolNoteCount: poolNoteCount, timing: timing)
            switch result {
            case .sent: return .sent
            case .alreadySent: return .alreadySent
            }
        } catch let error as ShieldedTransferCoordinator.CoordinatorError {
            // Refused before the SDK was called.
            return .refused(error.localizedDescription)
        } catch {
            Self.logger.error("👥 CONTACTS :: private \(action.logName, privacy: .public) failed: \(error)")
            return .of(ServiceError.sdk(error), sentOn: .keyExchange)
        }
    }

    /// Keeps how a request of `ownerId` ended for the next screen that lists
    /// its contacts, when the one that asked for it is gone.
    func keepNotice(_ notice: ContactActionNotice, for ownerId: Data?) {
        missedNotices.keep(notice, for: ownerId)
    }

    func dropMissedNotice() {
        missedNotices.drop(for: DWCurrentUserIdentityInfo.shared.identityId)
    }

    /// The contact's request that waits for an answer, or `nil` when it is
    /// answered. Ask for the step first: that is what reads the requests that
    /// come through key exchanges.
    ///
    /// The SDK tracks requests per process, while the row the user acted on may
    /// be from an earlier one. A classical request that is missing is therefore
    /// looked for once more after a sync; only then is it gone.
    private func waitingRequest(wallet: ManagedPlatformWallet, pair: ContactPair) async throws -> ContactRequest? {
        func look() throws -> RequestToAnswer<ContactRequest> {
            try .find(
                incoming: { try storedRequest(wallet: wallet, pair: pair) },
                isContact: {
                    do {
                        return try wallet.managedIdentity(identityId: pair.ownerId)
                            .isContactEstablished(contactId: pair.contactId)
                    } catch {
                        Self.logger.error("👥 CONTACTS :: contact lookup failed: \(error)")
                        throw ServiceError.requestsNotRead
                    }
                })
        }
        var found = try look()
        if case .missing = found {
            Self.logger.info("👥 CONTACTS :: incoming request not in memory — syncing before the answer")
            await syncNow()
            found = try look()
        }
        switch found {
        case .waiting(let request): return request
        case .answered: return nil
        case .missing: throw ServiceError.requestNotFound
        }
    }

    /// The contact's request as the SDK tracks it in this process.
    private func storedRequest(wallet: ManagedPlatformWallet, pair: ContactPair) throws -> ContactRequest? {
        do {
            return try wallet.managedIdentity(identityId: pair.ownerId)
                .getIncomingContactRequest(senderId: pair.contactId)
        } catch {
            Self.logger.error("👥 CONTACTS :: incoming-request lookup failed: \(error)")
            throw ServiceError.requestsNotRead
        }
    }

    /// Local-only mute: drops the sender's pending request and
    /// suppresses future ones from the sync list. No on-chain
    /// artifact, so no auth gate — parity with the legacy decline
    /// (which was a stub that never acted at all). Reversible SDK-side
    /// via `unignoreContactSender`.
    func ignoreSender(_ senderId: Data) async throws {
        let (wallet, _, ownerId) = try requireContext()

        // Never let an obsolete incoming row mute an established contact.
        // Besides avoiding a misleading action, this preserves the invariant
        // that ignored senders have no outgoing request from us.
        guard incomingRequests.contains(where: {
            $0.contactIdentityId == senderId
        }) else {
            Self.logger.info(
                "👥 CONTACTS :: ignored stale ignore — sender is no longer pending incoming")
            refresh()
            return
        }

        do {
            try await wallet.ignoreContactSender(
                ourIdentityId: ownerId,
                contactIdentityId: senderId)
        } catch {
            Self.logger.error("👥 CONTACTS :: ignoreContactSender failed: \(error)")
            throw ServiceError.sdk(error)
        }
        Self.logger.info("👥 CONTACTS :: ignored sender \(senderId.prefix(4).map { String(format: "%02x", $0) }.joined(), privacy: .private)…")

        Task { await self.syncNow() }
    }

    /// DPNS prefix search for the add-contact flow. Thin passthrough;
    /// each result pairs a label with the 32-byte identity ID that
    /// `sendContactRequest(to:)` takes.
    ///
    /// `limit == 0` (the default) defers to the SDK's own cap — 100
    /// rows, the same page size the legacy `DWUserSearchModel` fetched.
    /// Eligibility is checked lazily per visible row (see
    /// `contactRequestEligibility`), so a large result set doesn't fan
    /// out a key query for every hit up front.
    func searchUsernames(prefix: String, limit: UInt32 = 0) async throws -> [DpnsSearchResult] {
        guard let wallet = SwiftDashSDKHost.shared.wallet else {
            throw ServiceError.noWallet
        }
        do {
            return try await wallet.searchDpnsNames(prefix: prefix, limit: limit)
        } catch {
            throw ServiceError.sdk(error)
        }
    }

    /// Exact DPNS resolution on Platform: the identity id currently
    /// owning `username` ("alice" or "alice.dash"), or nil when the
    /// name is unregistered. Unlike `searchUsernames` this is not a
    /// capped prefix page, so it's the right primitive for verifying a
    /// scanned QR's username↔identity claim.
    func resolveUsername(_ username: String) async throws -> Data? {
        guard let wallet = SwiftDashSDKHost.shared.wallet else {
            throw ServiceError.noWallet
        }
        do {
            return try await wallet.resolveDpnsName(username)
        } catch {
            throw ServiceError.sdk(error)
        }
    }

    /// Look up an already-materialized `ContactItem` for `identityId`
    /// across the established / incoming / outgoing / unsettled snapshots. Used by
    /// the add-contact preview to show a contact's real profile fields
    /// when we already hold them; returns nil for a true stranger (no
    /// on-chain profile fetch exists in the SDK — reads are cache-only).
    func contactItem(for identityId: Data) -> ContactItem? {
        contacts.first { $0.contactIdentityId == identityId }
            ?? incomingRequests.first { $0.contactIdentityId == identityId }
            ?? outgoingRequests.first { $0.contactIdentityId == identityId }
            ?? unsettledRequests.first { $0.contactIdentityId == identityId }
    }

    // MARK: - Contact meta (alias / note / hidden)

    /// One row of the payments-between-us history for a contact,
    /// read from the SwiftData rows the DashPay sync reconciles.
    struct ContactPayment: Identifiable {
        /// Display-order (RPC) txid hex — the Rust `dashpay_payments`
        /// map key, produced by `dashcore::Txid::to_string()`.
        let txid: String
        let amountDuffs: UInt64
        let direction: DashPayPaymentDirection
        let memo: String?
        let date: Date
        /// Current-rate fiat equivalent of `amountDuffs`, formatted for
        /// display (e.g. "$0.35"). Nil only when the amount is zero.
        let fiatString: String?
        var id: String { txid }

        /// `amountDuffs` with its direction, in the region's number format:
        /// "-0,0345 DASH".
        var signedDashText: String {
            "\(direction == .sent ? "-" : "+")\(amountDuffs.formattedDashAmountWithoutCurrencySymbol) DASH"
        }

        /// Wire-order txid (the byte reverse of the display-order hex
        /// key) — the form `SwiftDashSDKWalletSource.fetch(txid:)` and
        /// `TxDetailModel(txidWire:)` expect, matching
        /// `PersistentTransaction.txid`. Nil when the hex won't parse.
        var txidWire: Data? {
            guard let display = Data(hex: txid) else { return nil }
            return Data(display.reversed())
        }
    }

    /// DashPay payment history with one contact, newest first.
    func payments(with contactId: Data) -> [ContactPayment] {
        guard let ownerId = DWCurrentUserIdentityInfo.shared.identityId,
              let modelContainer = SwiftDashSDKHost.shared.modelContainer else {
            return []
        }
        let descriptor = FetchDescriptor<PersistentDashpayPayment>(
            predicate: PersistentDashpayPayment.predicate(
                ownerIdentityId: ownerId,
                counterpartyIdentityId: contactId))
        let rows = (try? modelContainer.mainContext.fetch(descriptor)) ?? []

        // When the payment happened, from the transaction itself.
        //
        // `PersistentDashpayPayment.createdAt` is row bookkeeping — its own
        // model says "not payment dates" — and it only looked like the payment
        // date because a live send writes the row as it happens. A payment
        // reconstructed after a restore is written today, so every recovered
        // row rendered with today's date while the tx-detail screen, which
        // reads the transaction, showed the real one.
        var blockTimeByTxid: [Data: UInt32] = [:]
        if let transactions = try? modelContainer.mainContext.fetch(
            FetchDescriptor<PersistentTransaction>()) {
            for tx in transactions where tx.blockTimestamp > 0 {
                blockTimeByTxid[tx.txid] = tx.blockTimestamp
            }
        }

        return rows.map { row in
            let dash = Decimal(row.amountDuffs) / Decimal(100_000_000)
            // `PersistentDashpayPayment.txid` is display-order hex; the
            // transaction table is keyed by the wire-order bytes.
            let wireTxid = Data(hex: row.txid).map { Data($0.reversed()) }
            // Unconfirmed (or not-yet-synced) transactions have no block time;
            // the row's own timestamp is the best available answer there, and
            // for a live send it is the right one.
            let date = wireTxid
                .flatMap { blockTimeByTxid[$0] }
                .map { Date(timeIntervalSince1970: TimeInterval($0)) }
                ?? row.createdAt
            return ContactPayment(
                txid: row.txid,
                amountDuffs: row.amountDuffs,
                direction: row.direction,
                memo: row.memo,
                date: date,
                // Current-rate conversion (parity with the legacy
                // profile, which showed the live fiat equivalent, not a
                // historical one). Returns a "Fetching rates…" string
                // rather than throwing when rates aren't up yet.
                fiatString: row.amountDuffs > 0
                    ? CurrencyExchanger.shared.fiatAmountString(for: dash)
                    : nil)
        }
        // Sort on the payment date, not the row's insert order: reconstructed
        // rows are all written within the same second, so insert order says
        // nothing about which payment came first.
        .sorted { $0.date > $1.date }
    }

    /// Write the owner-private contact metadata (alias / note / hidden)
    /// for an established contact. One combined write: the SDK's
    /// `setDashPayContactInfo` updates the wallet manager's REAL contact
    /// state, persists it (feeds the SwiftData mirror the contacts list
    /// and payment rows read), and publishes the self-encrypted DIP-15
    /// `contactInfo` document to Platform — the "remote wins" convergence
    /// that makes the alias roam across devices.
    ///
    /// The publish signs a Platform document with the identity key, so
    /// this is PIN/biometric-gated like every other document write.
    /// Empty strings clear their field. Returns the publish outcome —
    /// local state is saved even when the document publish was deferred
    /// (DIP-15 defers until ≥ 2 established contacts) or skipped
    /// (watch-only identity).
    ///
    /// Replaces the deprecated `EstablishedContact.setAlias/setNote/hide`
    /// path, which mutated a detached FFI handle clone — nothing it wrote
    /// ever reached wallet state, disk, or Platform (platform PR #4140).
    @discardableResult
    func setContactMeta(
        alias: String?,
        note: String?,
        hidden: Bool,
        for contactId: Data
    ) async throws -> ManagedPlatformWallet.ContactInfoPublishOutcome {
        let (wallet, modelContainer, ownerId) = try requireContext()

        try await authorize()

        guard let signer = SwiftDashSDKHost.shared.keychainSigner(over: modelContainer) else {
            throw ServiceError.noWallet
        }
        let outcome: ManagedPlatformWallet.ContactInfoPublishOutcome
        do {
            outcome = try await wallet.setDashPayContactInfo(
                identityId: ownerId,
                contactId: contactId,
                alias: alias?.isEmpty == false ? alias : nil,
                note: note?.isEmpty == false ? note : nil,
                hidden: hidden,
                signer: signer)
        } catch {
            Self.logger.error("👥 CONTACTS :: contact-meta write failed: \(error)")
            throw ServiceError.sdk(error)
        }
        Self.logger.info("👥 CONTACTS :: contact meta saved — outcome \(String(describing: outcome), privacy: .public)")
        refresh()
        return outcome
    }

    // MARK: - Contact-request eligibility

    /// Check whether identities can receive a DashPay contact request:
    /// an enabled ECDSA_SECP256K1 DECRYPTION key (preferred by the SDK)
    /// or ENCRYPTION key (the supported mobile-cohort fallback).
    /// Deliberately NO contract-bounds requirement; a contract-keys
    /// query false-negatives identities whose compatible keys aren't
    /// contract-bound. Identities with neither compatible key fail the
    /// SDK's recipient-key selector, so checking up front lets the UI
    /// explain the state before the PIN gate.
    ///
    /// It is the rule of a network without key exchanges. From protocol
    /// version 16 a contact without these keys can still be reached through
    /// one, which only the SDK's route tells: nothing is returned there.
    ///
    /// Returns eligibility per requested id; an id whose key query
    /// fails is omitted — callers treat absent as "unknown" and leave
    /// the row actionable (the send path still surfaces the real
    /// error if the identity turns out ineligible).
    func contactRequestEligibility(for identityIds: [Data]) async -> [Data: Bool] {
        // Only a read of the requests tells which rule the network has.
        if keyExchangeRead == nil { await readKeyExchangeRequests() }
        guard keyExchangeRead == .notActive, let sdk = SwiftDashSDKHost.shared.sdk else { return [:] }
        var result: [Data: Bool] = [:]
        // Dedupe: DPNS search returns one row per LABEL, so an identity
        // owning several matching names appears multiple times.
        for id in Set(identityIds) {
            let base58 = id.toBase58String()
            do {
                // keyId → IdentityPublicKey JSON (dpp serde: camelCase,
                // `purpose`/`type` as serde_repr numbers, `disabledAt`
                // absent when the key is enabled), or null for a
                // requested-but-missing key id.
                let keys = try await sdk.identityGetKeys(identityId: base58)
                let usable = keys.values.compactMap { $0 as? [String: Any] }
                if let eligible = DWDashPayIdentityKeys.recipientEligibility(from: usable) {
                    result[id] = eligible
                }
            } catch {
                Self.logger.error("👥 CONTACTS :: key eligibility query failed for \(base58.prefix(8), privacy: .private)…: \(error)")
            }
        }
        return result
    }

    /// Contacts whose reverse lookup is already running, so a `refresh()`
    /// triggered by one completing does not restart the others.
    private var usernameBackfillInFlight: Set<Data> = []

    /// Resolve the DPNS label for every contact that has none yet.
    ///
    /// `username` is otherwise only populated at add time (from the username
    /// search) or by the list view's `.onAppear` on the incoming and outgoing
    /// sections. Established contacts had neither: `ContactsScreen`'s "My
    /// Contacts" section never called `resolveUsernameIfNeeded`, and a restored
    /// wallet has no add-time hint because the add happened on the previous
    /// install. `ContactItem.displayTitle` then fell through to its last
    /// resort and rendered the contact as `89fd6ddb…` permanently (BUG-27).
    ///
    /// Doing it here rather than in the view fixes every surface at once — the
    /// list, the profile sheet opened straight from a payment, and the
    /// notifications screen — and does not depend on which row happened to
    /// scroll into view.
    ///
    /// Cost is bounded: `resolveUsername` returns the cached hint without a
    /// network call once resolved, so this is one lookup per contact per
    /// install, and contacts that already have a name are skipped entirely.
    private func backfillMissingUsernames(_ items: [ContactItem]) {
        let targets = items
            .filter { $0.username == nil }
            .map(\.contactIdentityId)
            .filter { !usernameBackfillInFlight.contains($0) }
        guard !targets.isEmpty else { return }

        usernameBackfillInFlight.formUnion(targets)
        Task { @MainActor [weak self] in
            defer { self?.usernameBackfillInFlight.subtract(targets) }
            for contactId in targets {
                _ = await self?.resolveUsername(for: contactId)
            }
        }
    }

    /// Reverse DPNS lookup (identity → label) for any contact we know only by
    /// identity id — incoming-request senders, and established contacts whose
    /// add-time hint is gone (a restored wallet). On success the label is
    /// cached in the hint store, so the next `refresh()` renders it without
    /// another network hop.
    func resolveUsername(for contactId: Data) async -> String? {
        if let cached = usernameHint(for: contactId) {
            return cached
        }
        guard let sdk = SwiftDashSDKHost.shared.sdk else { return nil }
        // Before the lookup: the user can switch to another wallet meanwhile.
        let hintKey = Self.hintKey(for: contactId)
        let base58 = contactId.toBase58String()
        do {
            let usernames = try await sdk.dpnsGetUsername(identityId: base58, limit: 1)
            guard let label = usernames.first?["label"] as? String, !label.isEmpty else {
                return nil
            }
            if let hintKey { UserDefaults.standard.set(label, forKey: hintKey) }
            refresh()
            return label
        } catch {
            Self.logger.error("👥 CONTACTS :: dpnsGetUsername failed for \(base58.prefix(8), privacy: .private)…: \(error)")
            return nil
        }
    }

    // MARK: - Internals

    /// Whether the wallet's main identity lacks one of the DIP-15
    /// contact-request keys (an enabled ECDSA ENCRYPTION and DECRYPTION key —
    /// required on BOTH sides of the ECDH; without them, other users' clients
    /// find no recipient key and can't send requests to this identity).
    /// Drives the Contacts tab's "Enable DashPay" affordance. Reads the local
    /// store and what Platform confirmed this session, never the network —
    /// `enableDashPay()` re-checks Platform's authoritative key set before
    /// broadcasting anything.
    func lacksDashPayKeysLocally() -> Bool {
        guard let modelContainer = SwiftDashSDKHost.shared.modelContainer,
              let ownerId = DWCurrentUserIdentityInfo.shared.identityId,
              !platformConfirmedDashPayIdentities.contains(ownerId) else {
            return false
        }
        var descriptor = FetchDescriptor<PersistentIdentity>(
            predicate: #Predicate { $0.identityId == ownerId })
        descriptor.fetchLimit = 1
        guard let identity = (try? modelContainer.mainContext.fetch(descriptor))?.first else {
            return false
        }
        func hasEnabledECDSAKey(purposeRaw: String) -> Bool {
            identity.publicKeys.contains { key in
                key.purpose == purposeRaw
                    && key.keyTypeEnum == .ecdsaSecp256k1
                    && !key.isDisabled
            }
        }
        return !hasEnabledECDSAKey(purposeRaw: String(KeyPurpose.encryption.rawValue))
            || !hasEnabledECDSAKey(purposeRaw: String(KeyPurpose.decryption.rawValue))
    }

    /// Identity ids whose DIP-15 pair Platform has confirmed enabled this
    /// session. Platform never silently removes keys (they can only be
    /// explicitly disabled), so one confirmation spares a network query on
    /// every subsequent tab load. Published because any contact action can add
    /// the pair, also from a sheet over the Contacts tab, which gets no
    /// `onAppear` when the sheet closes.
    @Published private(set) var platformConfirmedDashPayIdentities: Set<Data> = []

    /// Records that Platform holds the DIP-15 pair of `ownerId`.
    func confirmDashPayKeysOnPlatform(identityId ownerId: Data) {
        guard !platformConfirmedDashPayIdentities.contains(ownerId) else { return }
        platformConfirmedDashPayIdentities.insert(ownerId)
    }

    /// Whether Platform holds `ownerId` without a key of the DIP-15 pair, as
    /// the SDK decides it for `ensureOwnDashPayKeys`. The local SwiftData key
    /// rows lag when the pair was added from another device —
    /// `lacksDashPayKeysLocally()` alone would keep showing the "Enable
    /// DashPay" intro for an identity that is already enabled. Takes the
    /// identity explicitly so a caller can bind the result to the identity it
    /// captured before awaiting (a wallet switch mid-flight must not apply
    /// one identity's answer to another). Returns nil when the query can't
    /// run (no wallet / network error); callers keep the local answer then.
    func lacksDashPayKeysOnPlatform(identityId ownerId: Data) async -> Bool? {
        guard let wallet = SwiftDashSDKHost.shared.wallet else {
            return nil
        }
        if platformConfirmedDashPayIdentities.contains(ownerId) { return false }
        do {
            let lacksKeys = try await wallet.identityNeedsClassicalDashPayKeys(identityId: ownerId)
            if !lacksKeys {
                confirmDashPayKeysOnPlatform(identityId: ownerId)
            }
            return lacksKeys
        } catch {
            Self.logger.error("👥 CONTACTS :: platform DashPay-key re-check failed: \(error)")
            return nil
        }
    }

    /// The most the "Enable DashPay" confirmation says the network charges for
    /// the IdentityUpdate, in credits: 0.002 DASH. Seen charged for both keys:
    /// 0.00059 DASH on testnet and 0.00084 at protocol version 16. The fee is
    /// computed at execution and taken from the identity's credit balance;
    /// this figure is the app's own margin and nothing holds the update to it.
    ///
    /// TODO(SwiftDashSDK): replace with the SDK's own estimate once one is
    /// exposed for IdentityUpdate.
    static let enableDashPayFeeLimitCredits: UInt64 = 200_000_000

    /// PIN-gated "Enable DashPay": one IdentityUpdate adding whichever of
    /// the ENCRYPTION/DECRYPTION pair the identity is missing on Platform
    /// (`DWIdentityKeyUpgrader` — the same lazy repair the contact actions
    /// run). No-op returning false when Platform already has both keys.
    func enableDashPay() async throws -> Bool {
        let (wallet, modelContainer, ownerId) = try requireContext()
        try await authorize()
        let upgraded = try await ensureOwnDashPayKeys(
            wallet: wallet, ownerId: ownerId, modelContainer: modelContainer)
        Self.logger.info("👥 CONTACTS :: enable DashPay finished (broadcast=\(upgraded, privacy: .public))")
        return upgraded
    }

    /// The same for the keys private contact requests need, which an identity
    /// registered before protocol version 16 lacks. The fee has the limit of
    /// `enableDashPayFeeLimitCredits`.
    func addKeyExchangeKeys() async throws -> Bool {
        let (wallet, modelContainer, ownerId) = try requireContext()
        try await authorize()
        guard let signer = SwiftDashSDKHost.shared.keychainSigner(over: modelContainer) else {
            throw ServiceError.noWallet
        }
        do {
            let upgraded = try await DWIdentityKeyUpgrader.ensureKeyExchangeKeys(
                wallet: wallet, ownerId: ownerId, signer: signer)
            Self.logger.info("👥 CONTACTS :: key exchange keys finished (broadcast=\(upgraded, privacy: .public))")
            return upgraded
        } catch {
            Self.logger.error("👥 CONTACTS :: key exchange key upgrade failed: \(error)")
            throw ServiceError.sdk(error)
        }
    }

    /// The limit of what adding identity keys costs, with its value in the
    /// local currency: "Up to 0.002 DASH (≈ $0.07)".
    static var identityKeysFeeText: String {
        TransferCost.dashAndFiatText(
            duffs: enableDashPayFeeLimitCredits / PlatformPaymentIdentityFundingPolicy.creditsPerDuff, .limit)
    }

    private func requireContext() throws -> (ManagedPlatformWallet, ModelContainer, Data) {
        guard let wallet = SwiftDashSDKHost.shared.wallet else {
            throw ServiceError.noWallet
        }
        guard let modelContainer = SwiftDashSDKHost.shared.modelContainer else {
            throw ServiceError.noModelContainer
        }
        guard let ownerId = DWCurrentUserIdentityInfo.shared.identityId else {
            throw ServiceError.noIdentity
        }
        return (wallet, modelContainer, ownerId)
    }

    /// Lazily repair an incomplete identity before a contact action.
    /// New registrations include the full DashPay key pair before protocol
    /// version 16; the fallback serves the identities without it, because
    /// both `sendContactRequest` and the reciprocal request inside
    /// `acceptContactRequest` need our own enabled ECDSA ENCRYPTION
    /// key for DIP-15 ECDH. No-op once both keys exist; called only from
    /// `runContactAction`, after the PIN prompt, so any IdentityUpdate is
    /// covered by the same user approval as the contact action it
    /// unblocks. Returns true when an IdentityUpdate was broadcast (the
    /// explicit Enable DashPay flow surfaces this; the contact actions
    /// ignore it).
    @discardableResult
    private func ensureOwnDashPayKeys(
        wallet: ManagedPlatformWallet,
        ownerId: Data,
        modelContainer: ModelContainer
    ) async throws -> Bool {
        // The container was read before the PIN prompt; the host gives no
        // signer once it belongs to another network's store.
        guard let signer = SwiftDashSDKHost.shared.keychainSigner(over: modelContainer) else {
            throw ServiceError.noWallet
        }
        do {
            let upgraded = try await DWIdentityKeyUpgrader.ensureDashPayKeys(
                wallet: wallet,
                ownerId: ownerId,
                signer: signer)
            if upgraded {
                Self.logger.info("👥 CONTACTS :: identity upgraded with DashPay keys before contact action")
            }
            confirmDashPayKeysOnPlatform(identityId: ownerId)
            return upgraded
        } catch {
            Self.logger.error("👥 CONTACTS :: DashPay key upgrade failed: \(error)")
            throw ServiceError.sdk(error)
        }
    }

    /// PIN / biometric prompt via the shared authorizer (same gate the
    /// registration and profile coordinators use), with the authorizer's
    /// errors translated so callers don't import its symbols.
    private func authorize() async throws {
        do {
            try await authorizer.authorize()
        } catch DWIdentityAuthorizer.AuthError.cancelled {
            throw ServiceError.authCancelled
        } catch {
            throw ServiceError.authFailed
        }
    }

    // MARK: - DPNS-label hint store

    // Device-local map (network, owner, contact) → DPNS label,
    // captured at add time or by `resolveUsername`. Modeled on
    // SwiftExampleApp's `DashPayContactMetaStore` DPNS-hint store; the
    // label is display metadata, not wallet state, so UserDefaults is
    // the honest backing.

    /// Key prefix shared by every hint of the current (owner, network) pair.
    /// Resolved once per batch so a caller reading many contacts does not
    /// re-read the identity snapshot per contact.
    private static func hintKeyPrefix() -> String? {
        DWCurrentUserIdentityInfo.shared.identityId.flatMap { hintKeyPrefix(ownerId: $0) }
    }

    private static func hintKeyPrefix(ownerId: Data) -> String? {
        guard let network = SwiftDashSDKHost.shared.runningNetwork else {
            return nil
        }
        return ContactNameHints.keyPrefix(networkRawValue: network.rawValue, ownerId: ownerId)
    }

    private static func hintKey(for contactId: Data) -> String? {
        hintKeyPrefix().map { ContactNameHints.key(prefix: $0, contactId: contactId) }
    }

    private static func hintKey(for pair: ContactPair) -> String? {
        hintKeyPrefix(ownerId: pair.ownerId).map { ContactNameHints.key(prefix: $0, contactId: pair.contactId) }
    }

    /// DPNS labels for `contactIds`, keyed by contact identity id.
    ///
    /// `static` on purpose. `DashPayPaymentTxLookup` needs the same labels the
    /// contacts snapshot uses, but it must not reach `SwiftDashSDKContactsService`
    /// **`.shared`** to get them: `init()` ends in `refresh()`, which calls
    /// `DashPayPaymentTxLookup.shared.refresh()`, so touching `.shared` from
    /// there re-enters the singleton's own `swift_once` and traps
    /// (`EXC_BREAKPOINT` reported on the `static let shared` line). Nothing
    /// here reads instance state, so there is no reason to route through it.
    static func usernameHints(for contactIds: some Sequence<Data>) -> [Data: String] {
        guard let prefix = hintKeyPrefix() else { return [:] }
        var out: [Data: String] = [:]
        for contactId in contactIds where out[contactId] == nil {
            let key = ContactNameHints.key(prefix: prefix, contactId: contactId)
            if let value = UserDefaults.standard.string(forKey: key), !value.isEmpty {
                out[contactId] = value
            }
        }
        return out
    }

    private func usernameHint(for contactId: Data) -> String? {
        guard let key = Self.hintKey(for: contactId) else { return nil }
        let value = UserDefaults.standard.string(forKey: key)
        return (value?.isEmpty == false) ? value : nil
    }
}

// MARK: - Obj-C badge bridge

/// Thin Obj-C facade for the one legacy consumer of the notifications
/// badge count: `DWDashPayModel.unreadNotificationsCount` (KVO-observed
/// by the home header). Falls away when `DWDashPayModel` is retired.
@objc(DWContactsNotificationsBridge)
@MainActor
final class ContactsNotificationsBridge: NSObject {
    @objc static var unreadCount: UInt {
        UInt(SwiftDashSDKContactsService.shared.unreadNotificationCount)
    }
}

// MARK: - DashPay payment tx lookup

/// Thread-safe (wallet, txid) → DashPay-payment snapshot, mirrored from
/// `PersistentDashpayPayment` — the same overlay shape as
/// `ShieldedTxLookup`. The home transaction list uses it to classify
/// DIP-15 contact payments: dash-spv's net-change view misreads an
/// outgoing contact payment as an incoming +amount (the jointly-derived
/// payment address is watched by our wallet, while the spent inputs
/// aren't attributed), so the payment record written by the Rust
/// payment history — which knows the true direction and amount — wins.
///
/// Scoped per wallet because one transaction can be two payments: when the
/// sender's and the receiver's wallets are both on this device, the store
/// holds a sent row and a received row under the same txid.
///
/// Txids are display-order hex, lowercased (the `PersistentDashpayPayment.txid`
/// convention, which matches explorer txids and `Transaction`'s
/// reversed `txHashData`).
final class DashPayPaymentTxLookup {
    static let shared = DashPayPaymentTxLookup()

    struct PaymentInfo: Sendable, Equatable {
        let amountDuffs: UInt64
        /// True when the wallet's identity SENT this payment.
        let isOutgoing: Bool
        let counterpartyIdentityId: Data
        /// Counterparty's DashPay profile display name, when the profile
        /// cache has one — drives the "Sent to <name>" row title.
        let counterpartyName: String?
        /// Owner-set alias for the counterparty, when one exists — wins
        /// over `counterpartyName` in the row title (the profile name then
        /// moves to the gray details line).
        let counterpartyAlias: String?
        /// Counterparty's avatar URL, when their profile carries one.
        let counterpartyAvatarURL: String?
        /// Counterparty's DPNS label, when one has been resolved. Most
        /// contacts have no `dashpay.profile.displayName`, so without this
        /// step the row had no name at all and rendered as "?" — while the
        /// contacts list, which does consult DPNS, showed the username.
        let counterpartyUsername: String?

        /// Row-title name: alias first (owner's own label for the contact),
        /// then the profile display name, then the DPNS label — the first
        /// three steps of `ContactItem.displayTitle`. It deliberately stops
        /// there: `displayTitle`'s truncated-identity last resort is right for
        /// a contact row that must render something, but a transaction row
        /// falls back to its own generic title, which beats "Sent to 89fd6ddb…".
        var titleName: String? {
            counterpartyAlias ?? counterpartyName ?? counterpartyUsername
        }
    }

    private let lock = NSLock()
    private var infoByPayment: [PaymentKey: PaymentInfo] = [:]

    private struct PaymentKey: Hashable {
        let walletId: Data
        let txid: String
    }

    /// A contact as one of the device's identities knows it: the alias and
    /// the cached profile belong to the owner, not to the contact alone.
    private struct ContactKey: Hashable {
        let ownerId: Data
        let contactId: Data
    }

    private init() {}

    /// Snapshot entry for a txid (display-order hex) as `walletId` sees it,
    /// or nil when the tx is not a DashPay payment recorded by that wallet.
    /// Thread-safe; touches no SwiftData.
    func info(forTxidHex txidHex: String, walletId: Data) -> PaymentInfo? {
        let key = PaymentKey(walletId: walletId, txid: txidHex.lowercased())
        lock.lock()
        defer { lock.unlock() }
        return infoByPayment[key]
    }

    /// Rebuild the snapshot from the active container's payment rows.
    @MainActor
    func refresh() {
        refresh(from: SwiftDashSDKHost.shared.modelContainer)
    }

    /// Rebuild the snapshot from `container`'s payment rows, for every wallet
    /// in it. Main actor: reads the SwiftData `mainContext`. A nil container
    /// clears the snapshot; a transient fetch error keeps the previous one.
    @MainActor
    func refresh(from container: ModelContainer?) {
        guard let container else {
            store([:])
            return
        }
        do {
            let rows = try container.mainContext.fetch(FetchDescriptor<PersistentDashpayPayment>())
            // Join the counterparty's cached DashPay profile for the row
            // title/avatar. Tiny tables; fetch-all and index in Swift.
            let profiles = try container.mainContext.fetch(FetchDescriptor<PersistentDashpayContactProfile>())
            var profileByContact: [ContactKey: (name: String?, avatarURL: String?)] = [:]
            for profile in profiles {
                let key = ContactKey(ownerId: profile.ownerIdentityId, contactId: profile.contactIdentityId)
                profileByContact[key] = (profile.displayName, profile.avatarUrl)
            }
            // Owner-set aliases ride on the contact-request rows (either
            // direction of the pair may carry it — same read the contacts
            // snapshot uses).
            let requests = try container.mainContext.fetch(FetchDescriptor<PersistentDashpayContactRequest>())
            var aliasByContact: [ContactKey: String] = [:]
            for request in requests {
                if let alias = request.contactAlias, !alias.isEmpty {
                    let key = ContactKey(ownerId: request.ownerIdentityId, contactId: request.contactIdentityId)
                    aliasByContact[key] = alias
                }
            }
            // DPNS labels, resolved in one batch — see `usernameHints`, which
            // is static precisely so this cannot touch the contacts service
            // singleton while that singleton is still initializing.
            let usernameByContactId = SwiftDashSDKContactsService.usernameHints(
                for: rows.lazy.filter { $0.amountDuffs > 0 }.map(\.counterpartyIdentityId))
            var walletIdByIdentity: [Data: Data] = [:]
            for identity in try container.mainContext.fetch(FetchDescriptor<PersistentIdentity>()) {
                walletIdByIdentity[identity.identityId] = identity.wallet?.walletId
            }
            var map: [PaymentKey: PaymentInfo] = [:]
            for row in rows where row.amountDuffs > 0 {
                // An owner no wallet holds has no transaction list to label. A
                // payment between two identities of one wallet moves nothing in
                // or out of it, so the transaction keeps the wallet's own
                // accounting.
                guard let walletId = walletIdByIdentity[row.ownerIdentityId],
                      walletIdByIdentity[row.counterpartyIdentityId] != walletId else { continue }
                let contact = ContactKey(ownerId: row.ownerIdentityId, contactId: row.counterpartyIdentityId)
                let profile = profileByContact[contact]
                map[PaymentKey(walletId: walletId, txid: row.txid.lowercased())] = PaymentInfo(
                    amountDuffs: row.amountDuffs,
                    isOutgoing: row.direction == .sent,
                    counterpartyIdentityId: row.counterpartyIdentityId,
                    counterpartyName: profile?.name?.isEmpty == false ? profile?.name : nil,
                    counterpartyAlias: aliasByContact[contact],
                    counterpartyAvatarURL: profile?.avatarURL?.isEmpty == false ? profile?.avatarURL : nil,
                    counterpartyUsername: usernameByContactId[row.counterpartyIdentityId]?
                        .withoutDashSuffix)
            }
            store(map)
        } catch {
            // Keep the previous snapshot on a transient fetch failure.
        }
    }

    /// Swap the snapshot in, and say so when it actually changed.
    ///
    /// The signal matters because nothing else carries it. The payment rows
    /// behind this snapshot are written by an app-pulled projection, not by
    /// the SDK persister, and they live in entities the transaction feed's
    /// SwiftData-save filter ignores — so a feed already on screen kept
    /// rendering rows with dash-spv's misread direction and no contact name
    /// for the rest of the session. That was the whole of "DashPay
    /// transactions only come back after a resync": the data was correct in
    /// this cache, and nobody asked it again.
    ///
    /// Gated on a real change: the projection re-runs on a timer, and an
    /// unconditional post would rebuild the whole history list every pass.
    private func store(_ map: [PaymentKey: PaymentInfo]) {
        lock.lock()
        let changed = infoByPayment != map
        infoByPayment = map
        lock.unlock()

        guard changed else { return }
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }
}

extension DashPayPaymentTxLookup {
    /// Posted when the DashPay-payment snapshot gained, lost, or altered an
    /// entry. Consumers re-read `info(forTxidHex:walletId:)`.
    static let didChangeNotification =
        Notification.Name("DWDashPayPaymentTxLookupDidChange")
}
