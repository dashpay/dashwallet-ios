//
//  SwapKitErrorCopy.swift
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

private let logger = AppLogger(category: "swap-kit-error-copy")

/// Maps raw SwapKit error code strings to user-facing messages.
/// Mirrors Android's `SwapKitErrors`.
///
/// SwapKit reports a failure in one of two places, and the code is the only stable identifier in
/// either: the top-level `error` field (`noRoutesFound`, `validation_error`, …) on a non-2xx body,
/// or `providerErrors[].errorCode` on a 200 that carries no routes. Provider-level failures reach
/// this type through `providerErrorMessage(_:)`, which puts the code back in front of the prose so
/// a single `"<code>: <detail>"` shape covers both — matching on the prose instead would drop
/// `sellAssetAmountTooSmall` into the generic copy, which is exactly the case where the user needs
/// to be told to raise the amount.
enum SwapKitErrorCopy {
    static let mayaMemoTooLongErrorCode = "mayaMemoTooLong"
    /// Top-level code for "no provider can carry this pair/amount", lowercased for matching.
    static let noRoutesFoundCode = "noroutesfound"
    /// Maya's free-text refusal for an amount that cannot cover its outbound fee.
    static let mayaNotEnoughForFeesPhrase = "not enough asset to pay for fees"
    /// SwapKit's free-text "No routes found for <sell> -> <buy>" with no code in front.
    private static let noRoutesFoundPhrase = "No routes found"

    // The app's own swap failure messages. Defined once here so the log can name them by key.
    static var noRouteAvailableMessage: String {
        String(localized: "No route available", comment: "Dash DEX: error message when no swap service can do this swap. Route = a way to swap one coin into another.")
    }

    static var noVaultAddressMessage: String {
        String(localized: "No vault address returned by SwapKit",
            comment: "Dash DEX: error message when the swap service returned no address to send the Dash to. SwapKit is a service name.")
    }

    static var walletUnavailableMessage: String {
        String(localized: "Your wallet isn’t ready yet. Please try again in a moment.",
            comment: "Dash DEX: error message when the wallet is still loading and cannot be used for the swap yet.")
    }

    /// A provider-level failure rendered in the same `"<code>: <detail>"` shape the top-level
    /// `error` field uses, so both reach `message(for:coin:origin:)` through one path.
    /// Nil when the provider reported neither a code nor prose.
    static func providerErrorMessage(_ error: SwapKitProviderError?) -> String? {
        let code = error?.errorCode?.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = error?.message?.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (code?.isEmpty == false ? code : nil, detail?.isEmpty == false ? detail : nil) {
        case let (code?, detail?):
            return "\(code): \(detail)"
        case let (code?, nil):
            return code
        case let (nil, detail?):
            return detail
        case (nil, nil):
            return nil
        }
    }

    /// `origin` is what started the request the error answers: an unmapped code is logged at its level.
    static func message(for rawError: String?, coin: SwapCryptoCurrency, origin: SwapActionOrigin) -> String {
        let code = code(of: rawError)

        // Per-provider below-minimum codes are family-matched rather than enumerated: SwapKit does
        // not document the per-provider vocabulary, and the prefix names whichever side was too
        // small (`sellAssetAmountTooSmall` today). Both forms carry "amount", so an unrelated
        // below-threshold code — a too-low fee, say — stays out.
        if isBelowMinimumCode(code) {
            return String(
                localized: "This amount is below the minimum for this swap. Please enter a larger amount.",
                comment: "Dash DEX: error message when the amount is below the minimum of the swap."
            )
        }

        // A provider's trading halt (`swapHalted` today) is not something the user can fix with a
        // different amount or address: the coin cannot be swapped until the provider resumes.
        if isHaltedCode(code) {
            return unavailableNowMessage(coin: coin)
        }

        switch code {
        // `memoTooLongForSourceChain` is SwapKit's own name for what the wallet also detects
        // locally before broadcasting; both mean the OP_RETURN will not fit.
        case "mayamemotoolong", "memotoolongforsourcechain":
            // Two things drive the memo past the 80-byte OP_RETURN limit: the destination
            // address, and the amount-dependent streaming-limit field. Measured on 2026-08-04,
            // one ARB.YUM route to a fixed address ran 79 / 80 / 79 / 79 bytes at 0.1 / 1 / 10 /
            // 50 DASH — so blaming the address alone would send the user to the wrong fix.
            let chainLabel = SwapCryptoCurrency.chainDisplayName(coin.chain)
            return String(localized: "This swap's Maya instruction doesn't fit in a Dash transaction. Try a different amount, or a shorter \(chainLabel) address.",
                comment: "Dash DEX: error message when the swap data for Maya is too long for a Dash transaction. %@ = the network of the receiving address (e.g. Ethereum).")
        case noRoutesFoundCode:
            return String(
                localized: "This amount can't be swapped right now. Routes can be briefly unavailable — try again shortly, or try a different amount.",
                comment: "Dash DEX: error message when no swap service can swap this amount now. Route = a way to swap one coin into another."
            )
        case "blacklistasset", "invalidasset":
            return unavailableNowMessage(coin: coin)
        case "invalidrequest", "validation_error":
            return String(
                localized: "We couldn't set up your swap. Please check the amount and address, then try again.",
                comment: "Dash DEX: error message when the swap service rejected the request for the entered amount and address."
            )
        // `apiRequestFailed` is SwapKit failing to reach the provider it quotes through — an
        // upstream outage from the user's side, same as an unavailable swap desk.
        case "apikeyinvalid", "unauthorized", "apirequestfailed":
            return String(
                localized: "Swaps are temporarily unavailable. Please try again later.",
                comment: "Dash DEX: error message when the swap service cannot be reached."
            )
        case "swaproutenotfound":
            return String(
                localized: "This quote expired. Please go back and try again.",
                comment: "Error message when the price offer ran out of time (Dash DEX swap, DashSpend gift card). Quote = a price offer."
            )
        case "issanctionedaddress":
            return String(
                localized: "This address can't be used for swaps.",
                comment: "Dash DEX: error message when the swap service blocks the entered address."
            )
        case "insufficientbalance":
            return String(
                localized: "The amount is more than what you're sending.",
                comment: "Dash DEX: error message when the amount is larger than the balance available for the swap."
            )
        case "insufficientallowance":
            return String(
                localized: "This token needs approval before it can be swapped.",
                comment: "Dash DEX: error message when the coin needs its owner's approval on its network before a swap. Token = a coin."
            )
        // `invalidRoute` is a quoted route SwapKit then refuses to execute — nothing the user can
        // correct, and retrying re-quotes, so it takes the same copy as a failed build.
        case "unabletobuildtransaction", "invalidroute":
            return String(
                localized: "We couldn't prepare this swap. Please try again.",
                comment: "Dash DEX: error message when the swap transaction could not be prepared."
            )
        case "invalidsourceaddress":
            return String(localized: "That refund address isn't a valid \(coin.code) address.",
                comment: "Dash DEX › Buy Dash › Refund address: error under the address field. %@ = the coin's ticker (e.g. BTC).")
        case "invaliddestinationaddress":
            return String(
                localized: "We couldn't set up your deposit. Please try again.",
                comment: "Dash DEX: error message when the swap service refused the receiving address, so no deposit could be set up."
            )
        case "outputamountdeviationtoohigh":
            return String(
                localized: "The price moved too much. Please go back and try again.",
                comment: "Dash DEX: error message when the price changed too much since the price offer."
            )
        default:
            // The generic copy is a dead end for diagnosis: the screen says only "something
            // went wrong" and the raw code is dropped here, so a QA log export contains no
            // trace of what actually failed. Record it — an unmapped code is either a new
            // SwapKit error worth adding above, or a real defect.
            origin.log("SwapKit: unmapped swap error for \(coin.code, privacy: .public) — code: \(logCode(of: rawError), privacy: .public)",
                       to: logger)
            return String(
                localized: "Something went wrong setting up your swap. Please try again.",
                comment: "Dash DEX: error message when the swap could not be set up for an unknown reason."
            )
        }
    }

    /// True when the failure is the "no provider can carry this pair/amount" code — reported
    /// top-level and, per provider, inside `providerErrors[]`.
    ///
    /// Only the per-provider form is conclusive. SwapKit answers top-level `noRoutesFound` for an
    /// amount far below a route's floor as well as for a pair it cannot carry: measured
    /// 2026-08-28, DASH → BTC returned it at 0.01 DASH, `sellAssetAmountTooSmall` (min 0.175) at
    /// 0.05, and a route at 0.3. Callers must not read the top-level form as "this cannot be
    /// swapped at all" — hence the neutral copy. The live-availability probes
    /// (`LiveRouteState.classify`, `classifyPerProvider`) take it as conclusive because they are sized
    /// well above every route floor; the address screen re-asks without the address before trusting it.
    static func isNoRoute(_ rawError: String?) -> Bool {
        code(of: rawError) == noRoutesFoundCode
    }

    /// True when the failure is specifically "under this route's minimum" — the unambiguous
    /// counterpart to [isNoRoute]. Routability probing needs both: a provider-level
    /// `noRoutesFound` does mean the provider can't carry the asset, whereas a below-minimum
    /// reply only says the probe amount was too small.
    static func isBelowMinimum(_ rawError: String?) -> Bool {
        isBelowMinimumCode(code(of: rawError))
    }

    /// "<coin> can't be swapped at the moment." — for a coin no provider can carry right now, where
    /// neither the amount nor the address is the user's to change.
    static func unavailableNowMessage(coin: SwapCryptoCurrency) -> String {
        String(localized: "\(coin.code) can't be swapped at the moment.",
            comment: "Dash DEX: error message when no swap service can swap the chosen coin right now. %@ = the coin's ticker (e.g. BTC).")
    }

    /// True when a provider reported a trading halt for the pair (`swapHalted`, as Maya does while a
    /// chain's trading is paused). SwapKit does not enumerate the halt codes, so the family is matched.
    static func isHalted(_ rawError: String?) -> Bool {
        isHaltedCode(code(of: rawError))
    }

    private static func isHaltedCode(_ code: String) -> Bool {
        code.contains("halted")
    }

    private static func isBelowMinimumCode(_ code: String) -> Bool {
        code.hasSuffix("amounttoosmall") || code.hasSuffix("amounttoolow")
    }

    /// A raw SwapKit error as it may be exported: a key for a known message, its
    /// code, as written, when that is a plain identifier, or only the raw
    /// text's length. A message can
    /// quote the request's addresses and values; an identifier limited to
    /// letters and `_`, at most 30 long, cannot be an address or a txid.
    static func logCode(of rawError: String?) -> String {
        guard let rawError else { return "<nil>" }
        if let key = knownMessageKey(of: rawError) {
            return key
        }
        let code = leadingToken(of: rawError)
        let isIdentifier = (1...30).contains(code.count)
            && code.allSatisfy { $0.isASCII && ($0.isLetter || $0 == "_") }
        return isIdentifier ? code : "<text, \(rawError.count) chars>"
    }

    /// A stable, locale-independent key for a failure message that carries no
    /// request data: the app's own messages and SwapKit's / Maya's known refusals.
    private static func knownMessageKey(of rawError: String) -> String? {
        switch rawError {
        case noRouteAvailableMessage: return "noRouteAvailable"
        case noVaultAddressMessage: return "noVaultAddress"
        case walletUnavailableMessage: return "walletUnavailable"
        default:
            if rawError.contains(mayaNotEnoughForFeesPhrase) { return "mayaNotEnoughForFees" }
            if rawError.hasPrefix(noRoutesFoundPhrase) { return "noRoutesFound" }
            return nil
        }
    }

    /// The SwapKit code carried by a raw error: the leading token before an optional
    /// `": <detail>"`, lowercased, so a bare `validation_error` and `validation_error: <detail>`
    /// both match.
    private static func code(of rawError: String?) -> String {
        leadingToken(of: rawError).lowercased()
    }

    private static func leadingToken(of rawError: String?) -> String {
        rawError?
            .components(separatedBy: ":")
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            ?? ""
    }
}
