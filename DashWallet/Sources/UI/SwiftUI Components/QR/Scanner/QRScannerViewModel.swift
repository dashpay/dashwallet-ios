//
//  QRScannerViewModel.swift
//  DashWallet
//
//  The one QR-scanning state machine. Modes differ only in what payload
//  they primarily expect and what happens to payloads that belong to
//  another flow (route away, offer to route, or reject).
//

import Foundation
import UIKit

// MARK: - QRScannerMode

enum QRScannerMode {
    /// Send-flow scanner (home shortcut, send screens, lock screen).
    /// Validates Dash payment intents live, fetches BIP70/73 requests
    /// inline, and takes contact/invitation QR codes straight to their
    /// flows instead of rejecting them — unless the wallet is locked.
    case payment
    #if DASHPAY
    /// Add-contact scanner: expects `dashpay://user` links; other
    /// recognizable payloads get a one-tap redirect offer.
    case dashPayUser
    /// Invitation scanner (Join DashPay): expects invitation links; other
    /// recognizable payloads get a one-tap redirect offer.
    case invitation
    #endif
    /// Form-field scanner (swap deposit/refund address, evonode payout).
    /// Captures a string; when `expectsDashAddress` a scanned `dash:` URI
    /// is unwrapped to its bare address. Never auto-navigates — a redirect
    /// is only ever offered, since the user is mid-form.
    case addressInput(expectsDashAddress: Bool)
    /// Secret-bearing field (masternode and voting private keys): the
    /// scanned string comes back exactly as read. It is never classified,
    /// offered to another flow, or logged — a private key must not leave
    /// the field it was scanned for.
    case rawText
}

// MARK: - QRScannerViewModel

@MainActor
final class QRScannerViewModel: ObservableObject {
    enum Status {
        case searching
        /// BIP70/73 fetch in flight.
        case connecting
        /// Terminal: a result was accepted and is being delivered.
        case valid
        case invalid(title: String, message: String?)
        /// The payload belongs to another flow; the user may accept the
        /// redirect or keep scanning.
        case offer(payload: QRPayload, message: String, actionTitle: String)
    }

    /// Mirrors the legacy scanner's resume delay after showing an error.
    private static let resumeDelay: Duration = .seconds(2.5)
    /// How long a declined code is passed over while it is likely still in frame.
    private static let declineCooldown: Duration = .seconds(2.5)

    let mode: QRScannerMode
    /// Whether a DashConnect code is handed over, to open its own sheet.
    /// Every scanner does, but one for a masternode's address and the
    /// Connections page's, which takes the text itself. A `.rawText` scanner
    /// never looks at what it reads.
    let readsDashConnect: Bool
    /// The lock screen's payment scanner: a code's payment request is handed on unfetched, and Send fetches it
    /// after the unlock, so no merchant is contacted while the wallet is locked.
    let defersPaymentRequests: Bool
    @Published private(set) var status: Status = .searching
    @Published var torchOn = false

    var onResult: ((QRScanResult) -> Void)?
    var onCancel: (() -> Void)?

    private let inputBuilder = DWPaymentInputBuilder()
    private var paused = false
    private var finished = false
    private var resumeTask: Task<Void, Never>?
    private var currentValue: String?
    private var declined: (value: String, until: ContinuousClock.Instant)?
    /// The offer on screen dropped its code's request (one the transport would refuse): accepting it pays the
    /// address alone, and the new Send must not fetch that request either.
    private var offeredWithoutItsRequest = false
    /// Keeps the in-flight coordinator alive until its completion fires.
    private var bip70Coordinator: BIP70InteractiveCoordinator?

    /// Read at every decision, not once: the lock can engage while the
    /// scanner is up (the app backgrounds), and a scanner opened from a
    /// screen reachable before unlock (lock screen → Scan to Pay → Send →
    /// Scan QR) is as locked as the lock screen's own.
    private let isWalletLocked: @MainActor () -> Bool
    /// Whether the wallet has the DashPay identity Add Contact sends from.
    private let hasDashPayIdentity: @MainActor () -> Bool
    /// The voucher's structure, read before an invitation is handed over:
    /// storing it takes the wallet's one pending-invitation slot.
    private let checkInvitation: @MainActor (URL) -> QRScanResultRouter.InvitationCheck

    /// The closures are for tests; the app reads the real wallet state.
    init(mode: QRScannerMode,
         readsDashConnect: Bool = true,
         defersPaymentRequests: Bool = false,
         isWalletLocked: (@MainActor () -> Bool)? = nil,
         hasDashPayIdentity: (@MainActor () -> Bool)? = nil,
         checkInvitation: (@MainActor (URL) -> QRScanResultRouter.InvitationCheck)? = nil) {
        self.mode = mode
        self.readsDashConnect = readsDashConnect
        self.defersPaymentRequests = defersPaymentRequests
        self.isWalletLocked = isWalletLocked ?? { QRScanResultRouter.isWalletLocked() }
        self.hasDashPayIdentity = hasDashPayIdentity ?? { QRScanResultRouter.hasDashPayIdentity() }
        self.checkInvitation = checkInvitation ?? { QRScanResultRouter.checkInvitation($0) }
    }

    func cancel() {
        // After a result the scanner is already closing: a late Cancel tap
        // must not dismiss its host a second time.
        guard !finished else { return }
        // A BIP70 fetch still in flight must not deliver after Cancel.
        finished = true
        bip70Coordinator?.cancelFetch()
        bip70Coordinator = nil
        resumeTask?.cancel()
        onCancel?()
    }

    // MARK: Detection

    func didDetectCodes(_ values: [String]) {
        guard !paused, !finished else { return }
        if let declined, ContinuousClock.now >= declined.until { self.declined = nil }
        let candidates = values.filter { $0 != declined?.value }
        guard let value = preferredValue(in: candidates) else { return }
        paused = true
        currentValue = value
        process(value)
    }

    /// With several codes in frame, the payment scanner prefers a valid
    /// Dash intent anywhere in it (legacy `preferredMetadataObjectInObjects:`
    /// behavior), then a whole request URL, then whatever is first.
    private func preferredValue(in values: [String]) -> String? {
        guard case .payment = mode else { return values.first }
        let payloads = values.map { QRPayload.classify($0) }
        func firstPayment(where matches: (ParsedPaymentURI) -> Bool) -> String? {
            zip(values, payloads).first {
                if case .payment(let parsed) = $0.1 { return matches(parsed) }
                return false
            }?.0
        }
        // A Dash intent first, then an Identity ID: an Identity code beside a Dash payment does not take its place.
        return firstPayment { Self.isOfferablePayment($0) && !ParsedPaymentURI.isIdentityID(string: $0.rawString) }
            ?? firstPayment(where: Self.isOfferablePayment)
            ?? firstPayment { $0.isWholeRequestURL }
            ?? values.first
    }

    private func process(_ value: String) {
        switch mode {
        case .rawText:
            finish(.text(value))

        case _ where handsOverDashConnect(value):
            break

        case .payment:
            processForPayment(QRPayload.classify(value))

        #if DASHPAY
        case .dashPayUser:
            let payload = QRPayload.classify(value)
            if case .dashPayUser(let link) = payload {
                finishDashPayUser(link)
            } else {
                offerRedirect(for: payload, fallbackMessage: notAUserQRMessage)
            }

        case .invitation:
            let payload = QRPayload.classify(value)
            if case .invitation(let url) = payload {
                if !refusesWhileLocked(), !refusesInvitation(url) {
                    finish(.invitation(url))
                }
            } else {
                offerRedirect(for: payload, fallbackMessage: notAnInvitationQRMessage)
            }
        #endif

        case .addressInput(let expectsDashAddress):
            switch QRPayload.classify(value) {
            case .payment(let parsed) where ParsedPaymentURI.isIdentityID(string: parsed.rawString):
                // An Identity ID in an address field: the field validates it, as one typed in; a Core-only field
                // refuses it itself, and nothing offers a send of the user's own funds.
                finish(.text(value.trimmingCharacters(in: .whitespacesAndNewlines)))
            case .payment(let parsed):
                if parsed.isValidDashPaymentIntent, parsed.rURL != nil {
                    // A merchant request is the merchant's to fill in, not
                    // a field's: offered, never unwrapped.
                    offerPaymentRedirect(parsed, fallbackMessage: nil)
                } else if expectsDashAddress, parsed.isValidDashPaymentIntent, !parsed.requiresAmount,
                          parsed.isAddressValidForCurrentNetwork, let address = parsed.address {
                    // The field wants a bare Dash address; unwrap it from
                    // the payment URI instead of pasting the whole URI.
                    finish(.text(address))
                } else if parsed.hasUnsupportedRequirement || parsed.hasMalformedRequiredRequest
                            || (parsed.requiresRequest && parsed.rURL == nil)
                            || (expectsDashAddress && parsed.rURL == nil && parsed.address != nil && !parsed.isValidDashPaymentIntent) {
                    // A link that requires a request it cannot use is no address for a field either.
                    showInvalid(message: invalidQRMessage(for: parsed))
                } else if expectsDashAddress, parsed.address != nil, !parsed.isAddressValidForCurrentNetwork {
                    // A Platform or Shielded address in a Core-only field:
                    // the field rejects it itself, as one typed in. Offering
                    // Send here would offer a send of the user's own funds.
                    finish(.text(value.trimmingCharacters(in: .whitespacesAndNewlines)))
                } else if Self.isOfferablePayment(parsed) {
                    offerPaymentRedirect(parsed, fallbackMessage: nil)
                } else {
                    // Not payable here (a plain https URL): the field
                    // validates its own input.
                    finish(.text(value.trimmingCharacters(in: .whitespacesAndNewlines)))
                }
            #if DASHPAY
            case .dashPayUser(let link):
                offerDashPayUserRedirect(link)
            case .invitation(let url):
                offerInvitationRedirect(url)
            #endif
            case .text(let value):
                finish(.text(value))
            }
        }
    }

    /// A DashConnect code goes over whole, before anything else reads it; its
    /// sheet reports a malformed or refused one, as for a link. Behind the lock
    /// screen the router asks to unlock first (`DashConnectInbox`).
    private func handsOverDashConnect(_ value: String) -> Bool {
        guard readsDashConnect else { return false }
        if let uri = DashConnectDeepLink.uri(from: value) {
            finish(.dashConnect(uri))
            return true
        }
        guard DashConnectUri.isUnsupportedDashpayVerb(value.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return false
        }
        if !refusesWhileLocked() { finish(.needsNewerApp) }
        return true
    }

    // MARK: Payment mode (port of DWQRScanModel)

    private func processForPayment(_ payload: QRPayload) {
        switch payload {
        case .payment(let parsed) where ParsedPaymentURI.isIdentityID(string: parsed.rawString):
            // An Identity ID, bare or in a link: the new Send pays it, as the old scanner let through.
            finish(.payment(inputBuilder.paymentInput(withParsedURI: parsed, source: .scanQR)))
        case .payment(let parsed):
            if parsed.isValidDashPaymentIntent {
                if parsed.prefetchesPaymentRequest, !defersPaymentRequests {
                    // Start fetching the payment protocol request right away: only a request the new Send keeps.
                    fetchBIP70(parsed: parsed, fallBackToEmbeddedAddress: true)
                } else {
                    // Anything else goes on unfetched: Send reads the link and fetches what it keeps, after the
                    // unlock on the lock screen.
                    finish(.payment(inputBuilder.paymentInput(withParsedURI: parsed, source: .scanQR)))
                }
            } else if parsed.isWholeRequestURL, defersPaymentRequests {
                // A BIP73 request URL scanned on the lock screen: handed on unfetched, Send fetches it after the
                // unlock.
                finish(.payment(inputBuilder.paymentInput(withParsedURI: parsed, source: .scanQR)))
            } else if parsed.isWholeRequestURL {
                // A BIP73 http(s) request URL scanned whole → fetch it. A
                // foreign scheme's `r=` is that currency's request, not Dash's.
                fetchBIP70(parsed: parsed, fallBackToEmbeddedAddress: false)
            } else if parsed.scheme == "http", parsed.rURL != nil {
                // A cleartext request URL is refused before it is fetched, whatever the build.
                showInvalid(message: BIP70Error.insecureTransport.errorDescription)
            } else {
                showInvalid(message: invalidQRMessage(for: parsed))
            }

        #if DASHPAY
        case .dashPayUser(let link):
            finishDashPayUser(link)
        case .invitation(let url):
            // Claiming fills the wallet's one pending-invitation slot: only
            // on the user's say-so.
            offerInvitationRedirect(url)
        #endif

        case .text(let value):
            showInvalid(message: invalidQRMessage(for: ParsedPaymentURI.parse(paymentString: value)))
        }
    }

    /// A merchant request whose fetch failed, with its request URL dropped,
    /// when the embedded address and amount are ones the wallet can pay. Any
    /// payable form: a Platform or Shielded address goes on to the Send screen.
    nonisolated static func fallback(afterFailedRequest parsed: ParsedPaymentURI) -> ParsedPaymentURI? {
        guard !parsed.requiresRequest, !parsed.hasUnsupportedRequirement else { return nil }
        let cleared = parsed.byClearingRequestURL()
        guard cleared.isValidDashPaymentIntent, cleared.address != nil else { return nil }
        return cleared
    }

    private func fetchBIP70(parsed: ParsedPaymentURI, fallBackToEmbeddedAddress: Bool) {
        guard let requestURL = parsed.rURL else { return }
        status = .connecting

        let coordinator = BIP70InteractiveCoordinator()
        bip70Coordinator = coordinator
        // No callback scheme: a scan is not an app asking, so none is called back.
        coordinator.fetchAndVerify(
            requestURL: requestURL,
            scheme: parsed.scheme ?? "dash",
            callbackScheme: nil) { [weak self, weak coordinator] box, error in
                // A superseded fetch's late answer is not this scan's.
                guard let self, !self.finished, let coordinator, self.bip70Coordinator === coordinator else { return }
                self.bip70Coordinator = nil

                if let box {
                    // The code itself goes with the request: Send reads the destination from it.
                    self.finish(.payment(self.inputBuilder.paymentInput(withBIP70Confirmation: box, parsedURI: parsed,
                                                                        source: .scanQR)))
                    return
                }

                if fallBackToEmbeddedAddress {
                    if let cleared = Self.fallback(afterFailedRequest: parsed) {
                        // Send must not fetch the request again: it failed here.
                        self.finish(.payment(self.inputBuilder.paymentInput(withClearedRequest: cleared, source: .scanQR)))
                    } else {
                        self.showInvalid(
                            title: String(localized: "Invalid Payment Request",
                                comment: "QR scanner and Send: alert title when a scanned or opened payment request cannot be used."),
                            message: error?.localizedDescription)
                    }
                } else if let error, BIP70InteractiveCoordinator.isRefusal(error) {
                    // A request the app refused by rule says why.
                    self.showInvalid(message: error.localizedDescription)
                } else {
                    self.showInvalid(message: self.invalidQRMessage(for: parsed))
                }
            }
    }

    // MARK: Offers

    /// Hands a payload that belongs to another flow over to that flow as a
    /// one-tap offer. Payloads with nowhere to go — plain text, and the
    /// BIP70-only payment intents the Send screen cannot prefill — end in
    /// the invalid state carrying `fallbackMessage`.
    private func offerRedirect(for payload: QRPayload, fallbackMessage: String?) {
        switch payload {
        case .payment(let parsed):
            offerPaymentRedirect(parsed, fallbackMessage: fallbackMessage)
        #if DASHPAY
        case .dashPayUser(let link):
            offerDashPayUserRedirect(link)
        case .invitation(let url):
            offerInvitationRedirect(url)
        #endif
        case .text:
            showInvalid(message: fallbackMessage)
        }
    }

    /// A Dash intent the scanner can act on, shared by ranking and offers: a
    /// merchant request the transport would fetch, or an address payable on
    /// its own. Accepting the offer fetches a request before the router opens
    /// Send. A bare request URL is not offered.
    nonisolated static func isOfferablePayment(_ parsed: ParsedPaymentURI) -> Bool {
        // An Identity ID, bare or in a link: the new Send pays it.
        if ParsedPaymentURI.isIdentityID(string: parsed.rawString) { return true }
        guard parsed.isValidDashPaymentIntent else { return false }
        if let request = parsed.rURL, PaymentProtocolTransport.isHTTPS(request) { return true }
        return parsed.isAddressPayableForCurrentNetwork && !parsed.hasInvalidAmount && !parsed.requiresRequest
    }

    private func offerPaymentRedirect(_ parsed: ParsedPaymentURI, fallbackMessage: String?) {
        guard Self.isOfferablePayment(parsed) else {
            showInvalid(message: fallbackMessage ?? invalidQRMessage(for: parsed))
            return
        }
        // An optional request the transport would refuse is dropped: the address qualified the offer.
        var offered = parsed
        let dropsRequest = parsed.rURL.map { !PaymentProtocolTransport.isHTTPS($0) } ?? false
        if dropsRequest { offered = parsed.byClearingRequestURL() }
        offeredWithoutItsRequest = dropsRequest
        offer(.payment(offered),
              message: String(localized: "This QR code is a Dash payment request.",
                  comment: "QR scanner: message shown after scanning a Dash payment request, above the 'Open Send' button."),
              actionTitle: String(localized: "Open Send", comment: "QR scanner: button shown after scanning a Dash payment request, a verb phrase: open the Send screen with it."))
    }

    #if DASHPAY
    /// A contact flow is only reachable unlocked and with an identity to
    /// send the contact request from.
    private func finishDashPayUser(_ link: DashPayUserLink) {
        guard !refusesWhileLocked() else { return }
        guard hasDashPayIdentity() else {
            showInvalid(message: noIdentityMessage)
            return
        }
        finish(.dashPayUser(link))
    }

    private func offerDashPayUserRedirect(_ link: DashPayUserLink) {
        guard !refusesWhileLocked() else { return }
        guard hasDashPayIdentity() else {
            showInvalid(message: noIdentityMessage)
            return
        }
        offer(.dashPayUser(link),
              message: String(localized: "This QR code is a DashPay user.",
                  comment: "QR scanner: message shown after scanning a DashPay user's QR code, above the 'View User' button."),
              actionTitle: String(localized: "View User", comment: "QR scanner: button shown after scanning a DashPay user's QR code, a verb phrase: open that user's profile."))
    }

    private func offerInvitationRedirect(_ url: URL) {
        guard !refusesWhileLocked(), !refusesInvitation(url) else { return }
        offer(.invitation(url),
              message: String(localized: "This QR code is a DashPay invitation.",
                  comment: "QR scanner: message shown after scanning a DashPay invitation, above the 'Claim Invitation' button."),
              actionTitle: String(localized: "Claim Invitation",
                  comment: "QR scanner: button shown after scanning a DashPay invitation QR code, a verb phrase: accept the invitation."))
    }
    #endif

    /// Nothing is offered while the wallet is locked: accepting would take
    /// the user out of this flow into one the lock is meant to hide.
    private func offer(_ payload: QRPayload, message: String, actionTitle: String) {
        guard !refusesWhileLocked() else { return }
        status = .offer(payload: payload, message: message, actionTitle: actionTitle)
    }

    /// Checked before any other flow's eligibility is read, so a locked
    /// scanner gives the same answer whatever the wallet holds.
    private func refusesWhileLocked() -> Bool {
        guard isWalletLocked() else { return false }
        showInvalid(message: nil)
        return true
    }

    func acceptOffer() {
        guard case .offer(let payload, _, _) = status else { return }
        // The lock may have engaged while the offer was on screen.
        guard !refusesWhileLocked() else { return }
        switch payload {
        case .payment(let parsed):
            if offeredWithoutItsRequest {
                // The address alone was offered: marked so the new Send does not fetch the dropped request.
                finish(.payment(inputBuilder.paymentInput(withClearedRequest: parsed, source: .scanQR)))
            } else {
                // Use the same BIP70 fetch/verification and address fallback as
                // the payment scanner before handing the result to the router.
                processForPayment(payload)
            }
        #if DASHPAY
        case .dashPayUser(let link):
            finish(.dashPayUser(link))
        case .invitation(let url):
            finish(.invitation(url))
        #endif
        case .text:
            resumeSearch()
        }
    }

    func declineOffer() {
        guard case .offer = status else { return }
        offeredWithoutItsRequest = false
        if let currentValue {
            declined = (currentValue, ContinuousClock.now + Self.declineCooldown)
        }
        resumeSearch()
    }

    // MARK: State transitions

    private func finish(_ result: QRScanResult) {
        finished = true
        resumeTask?.cancel()
        status = .valid
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        onResult?(result)
    }

    private func showInvalid(title: String = String(localized: "Invalid QR Code", comment: "QR scanner: alert title when the scanned QR code is not one the wallet can use."),
                             message: String?) {
        status = .invalid(title: title, message: message)
        UINotificationFeedbackGenerator().notificationOccurred(.error)
        resumeTask?.cancel()
        resumeTask = Task { [weak self] in
            try? await Task.sleep(for: Self.resumeDelay)
            guard !Task.isCancelled else { return }
            self?.resumeSearch()
        }
    }

    private func resumeSearch() {
        guard !finished else { return }
        status = .searching
        paused = false
    }

    // MARK: Messages

    /// Mirrors the legacy invalid-QR message: an explicit
    /// `dash:<something>` that failed validation reads as a malformed
    /// address; anything else (bare, garbage, foreign scheme) is
    /// "not a Dash QR code".
    private func invalidQRMessage(for parsed: ParsedPaymentURI) -> String {
        if parsed.scheme == "dash", parsed.hasInvalidAmount {
            return String(localized: "Invalid payment amount", comment: "QR scanner: error when the scanned Dash payment QR code has an invalid amount.")
        }
        if parsed.scheme == "dash", parsed.hasUnsupportedRequirement || parsed.hasMalformedRequiredRequest
            || (parsed.requiresRequest && parsed.rURL == nil) {
            return String(localized: "Invalid Payment Request", comment: "QR scanner and Send: alert title when a scanned or opened payment request cannot be used.")
        }
        if parsed.hasExplicitScheme, parsed.scheme == "dash", let address = parsed.address, address.count > 1 {
            return "\(String(localized: "Not a valid Dash address", comment: "")):\n\(address)"
        }
        return String(localized: "Not a Dash QR code", comment: "QR scanner: error message when the scanned QR code is not a Dash address or payment request.")
    }

    private var notAUserQRMessage: String {
        String(localized: "This isn't a DashPay user QR code.", comment: "DashPay Contacts: scanned QR is a payment/invitation/foreign code")
    }

    /// Only a voucher the wallet has read as well formed is handed over; one
    /// it cannot read yet is left for a retry, with nothing stored.
    private func refusesInvitation(_ url: URL) -> Bool {
        switch checkInvitation(url) {
        case .valid:
            return false
        case .malformed:
            showInvalid(title: String(localized: "Invalid Invitation",
                comment: "DashPay invitations: alert title when an opened or scanned invitation link is not valid."),
                        message: String(localized: "This invitation link is not valid.",
                            comment: "DashPay invitation: error message when the invitation link is damaged or missing."))
        case .unavailable:
            showInvalid(title: String(localized: "Wallet is not ready",
                comment: "QR scanner: alert title when an invitation QR code is scanned but the wallet is not loaded yet."), message: nil)
        }
        return true
    }

    private var noIdentityMessage: String {
        String(localized: "No DashPay identity is registered",
            comment: "QR scanner: error when an invitation is scanned but this wallet has no DashPay identity (username account).")
    }

    private var notAnInvitationQRMessage: String {
        String(localized: "This isn't an invitation QR code.", comment: "QR scanner › claim invitation: error message when the scanned code is not a DashPay invitation.")
    }
}
