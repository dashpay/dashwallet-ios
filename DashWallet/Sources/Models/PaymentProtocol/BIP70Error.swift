//
//  BIP70Error.swift
//  DashWallet
//
//  Shared error taxonomy for the app-side BIP70 protocol stack. Kept as a dependency-free
//  leaf (Foundation only) so every layer (L3 transport, L4 script codec, L5 service) can
//  throw it without inverting the inward dependency direction. The L6 adapter maps these to
//  user-facing localized titles/messages.
//

import Foundation

/// Why a signed payment request failed X.509 verification. It carries no text, so
/// `BIP70Error` equality does not depend on the language; `BIP70Error.errorDescription`
/// turns it into the localized sentence.
enum BIP70CertificateFailure: Equatable {
    /// The request names an X.509 PKI type but carries no certificate.
    case missingCertificate
    /// The certificate chain is not trusted by the system trust store.
    case untrustedChain
    /// The merchant signature does not verify with the leaf certificate's key.
    case invalidSignature
    /// The PKI type or the leaf key's algorithm is not one the verifier supports.
    case unsupportedSignatureType
}

enum BIP70Error: Error, Equatable {
    /// The payment-request / payment URL was missing or unparseable.
    case badURL
    /// https was required and a URL on the way was not https: the request URL, a BIP73
    /// uri-list target, the `payment_url`, or an HTTP redirect from any of them.
    case insecureTransport
    /// HTTP failure: non-2xx status, missing/non-HTTP response, or wrong content type.
    case unexpectedResponse(host: String?)
    /// Response body exceeded the 50 KB BIP70 cap.
    case payloadTooLarge
    /// The fetched bytes were not a decodable `PaymentRequest`.
    case malformedRequest
    /// The merchant's response was not a decodable `PaymentACK`.
    case malformedACK
    /// `PaymentDetails.network` did not match the wallet's active network (checked in L5).
    case networkMismatch(requested: String)
    /// The request's `expires` time has passed.
    case expired
    /// X.509 chain/signature verification failed for a signed request.
    case untrustedCertificate(BIP70CertificateFailure)
    /// An unsigned request while the policy allows only signed ones.
    case unsignedRequest
    /// An output used a scriptPubKey we can't send to (not P2PKH/P2SH).
    case nonStandardScript
    /// A signed merchant request without a `payment_url` to POST the Payment back to.
    case missingPaymentURL
    /// The merchant rejected / did not acknowledge the Payment.
    case ackRejected
    /// The SwiftDashSDK wallet isn't bound yet (no funded wallet to build from).
    case walletNotReady
    /// The user cancelled the PIN/biometric prompt.
    case authCancelled
    /// A second send was attempted on a `Confirmation` that has already been (or is being) sent.
    case alreadySent
    /// The Payment was posted but no acknowledgement came back. The merchant may or may not
    /// have received the signed bytes — BIP70 cannot tell those apart — so this carries the
    /// app-computed display-order tx hash: if the merchant did receive them it can broadcast
    /// independently, and the caller needs a handle on the spend it may have just made.
    case paymentNotAcknowledged(txHashDisplay: Data, reason: String)
    /// The transaction was submitted but the network returned no positive acceptance verdict
    /// within the SDK's wait window. The bytes may already be propagating — and the merchant
    /// holds a copy it can broadcast itself — so this is deliberately distinct from a
    /// rejection: it carries the app-computed display-order tx hash so callers can record the
    /// spend instead of discarding it. Never retry the same send on this error.
    case broadcastOutcomeUnknown(txHashDisplay: Data, reason: String)
    /// The merchant acknowledged the Payment, then the broadcast threw something other than a `BIP70Error`, or the
    /// request had expired by the time the acknowledgement came back, so the wallet did not broadcast.
    /// The merchant holds the signed bytes and can broadcast them itself, so the spend is committed
    /// whatever the error says. Carries the app-computed display-order tx hash and the underlying
    /// error's description. Never retry the same send on this error.
    case failedAfterAcknowledgement(txHashDisplay: Data, reason: String)
    /// The built transaction costs more network fee than the user approved. Nothing was posted
    /// or broadcast and the build was discarded; `builtFee` is the fee to put to the user.
    case feeAboveConfirmed(builtFee: UInt64)
}

extension BIP70Error: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .badURL:
            return String(localized: "Invalid payment request URL.", comment: "Send › Payment request: error when the link of a merchant's payment request (BIP70) is not valid.")
        case .insecureTransport:
            return String(localized: "This payment request does not use a secure connection.",
                comment: "Send › Payment request: error when a merchant's payment request (BIP70) is not loaded over a secure (HTTPS) connection.")
        case let .unexpectedResponse(host):
            guard let host else {
                return String(localized: "Unexpected response from the payment server.",
                    comment: "Send › Payment request: error when the merchant's payment server answered with something the wallet cannot use.")
            }
            return String(localized: "Unexpected response from \(host).",
                comment: "Send › Payment request: error, the merchant's payment server answered with something unusable. %@ = server host (e.g. pay.example.com).")
        case .payloadTooLarge:
            return String(localized: "The payment request is too large.",
                comment: "Send › Payment request: error when a merchant's payment request (BIP70) is larger than the wallet accepts.")
        case .malformedRequest:
            return String(localized: "The payment request could not be read.",
                comment: "Send › Payment request: error when a merchant's payment request (BIP70) could not be read.")
        case .malformedACK:
            return String(localized: "The payment acknowledgement could not be read.",
                comment: "Send › Payment request: error when the merchant's confirmation that it got the payment could not be read.")
        case let .networkMismatch(requested):
            return String(localized: "Requested network \"\(requested)\" is not currently in use.",
                comment: "Send › Payment request: error, the request is for another Dash network than the wallet's. %@ = the network name in the request (e.g. test).")
        case .expired:
            return String(localized: "This payment request has expired.",
                comment: "Send › Payment request: error when a merchant's payment request (BIP70) is past its expiry time.")
        case let .untrustedCertificate(failure):
            let reason: String
            switch failure {
            case .untrustedChain:
                return String(localized: "Untrusted certificate.", comment: "Send › Payment request: error when the merchant's security certificate is not trusted.")
            case .missingCertificate:
                reason = String(localized: "Missing certificate", comment: "BIP70 payment error: why the certificate is not trusted")
            case .invalidSignature:
                reason = String(localized: "Invalid signature", comment: "BIP70 payment error: why the certificate is not trusted")
            case .unsupportedSignatureType:
                reason = String(localized: "Unsupported signature type",
                                           comment: "BIP70 payment error: why the certificate is not trusted")
            }
            return Self.untrustedCertificateText(reason)
        case .unsignedRequest:
            return Self.untrustedCertificateText(
                String(localized: "Unsigned request", comment: "BIP70 payment error: why the certificate is not trusted"))
        case .nonStandardScript:
            return String(localized: "This payment request uses an unsupported output type.",
                comment: "Send › Payment request: error when the merchant's payment request asks to pay to a kind of output the wallet does not support.")
        case .missingPaymentURL:
            return String(localized: "The payment request is missing a payment URL.",
                comment: "Send › Payment request: error when the merchant's payment request has no address to send the payment to.")
        case .ackRejected:
            return String(localized: "The merchant did not acknowledge the payment.",
                comment: "Send › Payment request: error when the merchant's server refused or did not acknowledge the payment.")
        case .walletNotReady:
            return String(localized: "The wallet isn't ready yet. Please try again in a moment.",
                comment: "Send › Payment request: error when the wallet is still loading and cannot pay yet.")
        case .authCancelled:
            return String(localized: "Authentication was cancelled.", comment: "Send › Payment request: error when the user cancelled the PIN or Face ID / Touch ID prompt.")
        case .alreadySent:
            return String(localized: "This payment is already being processed.",
                comment: "Send › Payment request: error when the user tries to pay a request that is already being paid.")
        case .paymentNotAcknowledged:
            return String(localized: "The merchant did not confirm receiving the payment.",
                comment: "Send › Payment request: error when the merchant did not confirm that it received the payment.")
        case .broadcastOutcomeUnknown:
            return String(localized: "Your payment was sent, but the network has not confirmed it yet.",
                                     comment: "Send › Payment request: message when the payment was sent but the Dash network has not confirmed it yet.")
        case .failedAfterAcknowledgement:
            return Self.acknowledgedPaymentMessage
        case .feeAboveConfirmed:
            return String(localized: "The network fee for this payment is higher than shown. Nothing was sent.",
                                     comment: "Send › Payment request: error when the network fee turned out higher than the one shown, so the payment was stopped.")
        }
    }

    /// What a payment the merchant acknowledged shows when its broadcast failed or its request expired after the POST.
    static var acknowledgedPaymentMessage: String {
        String(localized: "The merchant received your payment, so it may still complete. Check your transactions before you pay again.",
                          comment: "BIP70 payment error: the merchant acknowledged the payment, the wallet did not finish it")
    }

    /// "Untrusted certificate - <reason>." from the text lists.
    private static func untrustedCertificateText(_ reason: String) -> String {
        String(localized: "Untrusted certificate - \(reason).",
            comment: "Send › Payment request: error when the merchant's security certificate is not trusted. %@ = the reason (e.g. Missing certificate).")
    }
}
