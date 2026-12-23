//
//  QRPayload.swift
//  DashWallet
//
//  One classification for every QR payload family the app understands,
//  so each scanner recognizes content that belongs to another flow
//  instead of dead-ending on it.
//

import Foundation

/// The parse-level meaning of a scanned QR string.
enum QRPayload {
    /// A Dash payment intent: `dash:`/`pay:` URI, bare address, or a
    /// BIP70/73 request URL (`rURL` set). Carries the app-side parse.
    case payment(ParsedPaymentURI)
    #if DASHPAY
    /// `dashpay://user?id=…&username=…` — another user's contact QR.
    case dashPayUser(DashPayUserLink)
    /// Any accepted invitation transport (`dashpay://invite`, applink,
    /// OneLink). Carries the original URL; the claim flow re-normalizes.
    case invitation(URL)
    #endif
    /// Anything else — plain text, foreign-chain addresses, unknown URIs.
    case text(String)

    /// Classification runs strict-to-loose: the DashPay recognizers are
    /// exact-shape parsers that reject everything else, so they go first;
    /// the payment parser accepts loosely (bare addresses, request URLs);
    /// whatever remains is plain text. `dashwallet://` deeplink actions
    /// (scanqr, x-callback request) are deliberately NOT recognized here —
    /// as camera input they are nonsensical or hostile, and `pay`-style
    /// deeplinks already normalize through the payment parser.
    static func classify(_ scanned: String) -> QRPayload {
        let trimmed = scanned.trimmingCharacters(in: .whitespacesAndNewlines)

        #if DASHPAY
        if let link = DashPayUserLink.parse(trimmed) {
            return .dashPayUser(link)
        }
        if DWInvitationLinkNormalizer.normalize(trimmed) != nil, let url = URL(string: trimmed) {
            return .invitation(url)
        }
        #endif

        let parsed = ParsedPaymentURI.parse(paymentString: trimmed)
        // An Identity ID, bare or in a link, is a payment the new Send makes.
        if ParsedPaymentURI.isIdentityID(string: trimmed) { return .payment(parsed) }
        // An unpayable amount or an unusable required request still makes it
        // a payment request, one that is refused rather than passed on as text.
        if parsed.isValidDashPaymentIntent || parsed.rURL != nil || parsed.hasInvalidAmount || parsed.requiresRequest
            || parsed.hasUnsupportedRequirement {
            return .payment(parsed)
        }
        return .text(trimmed)
    }
}

/// A finished scan: what the scanner hands back after validation (and,
/// for BIP70/73 payment requests, after the fetch/verify round-trip).
enum QRScanResult {
    case payment(DWPaymentInput)
    #if DASHPAY
    case dashPayUser(DashPayUserLink)
    case invitation(URL)
    #endif
    /// A DashConnect code (`dashpay://connect`, `dashpay://sign`, or a refused `dash-key:` / `dash-st:`).
    /// Only a payment scanner that reads them produces one: Home's.
    case dashConnect(String)
    /// A `dashpay://` code this version does not know, from the same scanner.
    case needsNewerApp
    /// Raw captured string — only produced by `.addressInput` and
    /// `.rawText` scanners.
    case text(String)
}
