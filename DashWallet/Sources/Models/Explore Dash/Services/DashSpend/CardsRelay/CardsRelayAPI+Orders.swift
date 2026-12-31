//
//  CardsRelayAPI+Orders.swift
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

import Foundation

extension CardsRelayAPI {
    /// Places the order of one purchase attempt. Every send carries the same request, so key and body never change;
    /// while CardsRelay still processes the attempt it waits the time asked and repeats, at most 3 times.
    /// A failure is reported as `orderMayExist` when a send's outcome is unknown (`leavesOrderUnknown`), on the
    /// first send too, and after a still-processing answer for a cancellation or any failure but a refusal of the
    /// order itself (`CardsRelayError.isRefusalOfTheOrder`).
    /// A shielded order CardsRelay takes no shielded payment for is reported as `shieldedPaymentsUnavailable`; no
    /// Core order is placed instead.
    /// `expecting` is the wallet and network the refund address belongs to; another active context sends nothing and
    /// is reported before an invalid input.
    func placeOrder(_ request: CardsRelayOrderRequest,
                    expecting: CardsRelaySessionKey) async throws -> CardsRelayOrder {
        let context = callContext.current()
        return try await perform(.placeOrder, context, paymentNetwork: request.paymentNetwork,
                                 outcome: { .order($0) }, work: { baseURL in
            // Asked before every send: the session load, a renewal and a wait each take time a switch can use.
            let stillExpected = { [callContext = self.callContext] in
                for current in [context, callContext.current()] {
                    guard let walletId = current.walletId,
                          CardsRelaySessionKey(walletId: walletId, network: current.network) == expecting else {
                        throw CardsRelayError.noSession
                    }
                }
            }
            // Before the inputs: a refund address of the wallet or network that was left is no bad address.
            try stillExpected()
            let invalid = (Self.isResourceId(request.merchantId) ? [] : ["merchantId"])
                + Self.invalidAmountInputs(request.amount)
                + (Self.isRefundAddress(request.refundAddress, on: context.network) ? [] : ["refundAddress"])
                + (CardsRelayOrderRequest.isAttemptKey(request.attemptKey) ? [] : ["attemptKey"])
            guard invalid.isEmpty else { throw CardsRelayError.invalidInput(inputs: invalid) }
            var repeats = 0
            var renewal = RenewalState()
            while true {
                do {
                    let (status, body) = try await self.signedIn(context, renewal: &renewal,
                                                                 beforeSend: stillExpected) {
                        .placeOrder(baseURL: baseURL, accessToken: $0, request: request)
                    }
                    return try Self.decodeOrder(status: status, body: body)
                } catch let refused as Refused {
                    guard let progress = refused.inProgress, repeats < Self.maxInProgressRepeats else {
                        let refused = Self.refusal(refused, ofOrderOn: request.paymentNetwork)
                        throw Self.mayExist(refused.error, after: repeats)
                            ? Refused(error: .orderMayExist(after: refused.error), code: refused.code,
                                      messageLength: refused.messageLength)
                            : refused
                    }
                    repeats += 1
                    await self.sleep(Self.boundedWait(progress.retryAfter))
                    // CardsRelay is processing the attempt: a cancelled call leaves an order that may exist.
                    if Task.isCancelled { throw CardsRelayError.orderMayExist(after: .stillProcessing) }
                } catch let error as CardsRelayError {
                    // A renewal failure came after a refused send and before the next one, so that send placed nothing.
                    // It says nothing about an order CardsRelay was already processing: that one may exist.
                    let mayExist = renewal.renewing ? repeats > 0 : Self.mayExist(error, after: repeats)
                    throw mayExist ? CardsRelayError.orderMayExist(after: error) : error
                }
            }
        })
    }

    /// The sign-in an order for `session` would carry now. Nothing is sent and no session is renewed.
    func signIn(for session: CardsRelaySessionKey) async throws -> Int {
        try await coordinators.coordinator(for: session.network).credential(for: session.walletId).signIn
    }

    private static let maxInProgressRepeats = 3

    /// The card's amount must read as a plain positive decimal (`CardsRelayAmount.decimal`); names the body field
    /// it is sent in when it does not.
    private static func invalidAmountInputs(_ amount: CardsRelayOrderAmount) -> [String] {
        switch amount {
        case .denomination(let value): return (value.decimal ?? 0) > 0 ? [] : ["denomination"]
        case .range(let value): return (value.decimal ?? 0) > 0 ? [] : ["fiatAmount"]
        }
    }

    /// A refund is sent back to this address: it must be a P2PKH or P2SH address of the call's network.
    static func isRefundAddress(_ address: String, on network: WalletEnvironment.NetworkKind) -> Bool {
        let paymentNetwork: PaymentNetwork
        switch network {
        case .mainnet: paymentNetwork = .mainnet
        case .testnet: paymentNetwork = .testnet
        case .devnet: paymentNetwork = .devnet
        }
        return ScriptAddressCodec.scriptPubKey(forAddress: address, network: paymentNetwork) != nil
    }

    /// An answer does not say which payment network was asked for, so its meaning for a shielded order is decided
    /// here and not where the answer is read.
    private static func refusal(_ refused: Refused, ofOrderOn paymentNetwork: CardsRelayPaymentNetwork) -> Refused {
        switch paymentNetwork {
        case .core: return refused
        case .shielded: break
        }
        let cause: CardsRelayError.ShieldedUnavailableCause
        if refused.error == .invalidInput(inputs: ["network"]) {
            cause = .notForThisApp
        } else if refused.error == .cryptoUnavailable {
            cause = .noDashPayment
        } else {
            return refused
        }
        return Refused(error: .shieldedPaymentsUnavailable(cause), code: refused.code,
                       messageLength: refused.messageLength)
    }

    private static func mayExist(_ error: CardsRelayError, after repeats: Int) -> Bool {
        repeats > 0 ? !error.isRefusalOfTheOrder : leavesOrderUnknown(error)
    }

    /// Whether a failure of an order send leaves its outcome unknown: CardsRelay may have placed the order. No
    /// failure before the send (session, store, renewal) is one of these. A definitive refusal is not. One arm per
    /// case, no wildcard: a new error must decide.
    static func leavesOrderUnknown(_ error: CardsRelayError) -> Bool {
        switch error {
        case .unexpectedResponse(let httpStatus), .unrecognised(_, let httpStatus, _, _):
            // A refused session (401) or a limited request (429) placed nothing.
            return httpStatus != 401 && httpStatus != 429
        case .connectionFailed, .serviceUnavailable, .stillProcessing, .idempotencyConflict:
            // `connectionFailed` includes a send the transport counted as never sent: kept as may exist, since the
            // system can report no connection for a send already in flight (`CardsRelayTransport.neverSent`), and
            // sending the same request again with the same key is safe.
            return true
        case .orderMayExist:
            return false // already marked
        case .authInvalid, .noSession, .renewalAbandoned, .sessionStoreFailed, .rateLimited,
             .codeInvalid, .codeExpired, .tooManyAttempts, .merchantNotFound, .orderNotFound, .endpointNotFound,
             .invalidInput, .amountBelowLimit, .amountAboveLimit, .denominationNotOffered, .outOfStock,
             .quantityAboveLimit, .mixedCartNotSupported, .dailyLimitReached, .cryptoUnavailable,
             .merchantDisabled, .orderRefused, .unpaidOrdersPaused, .clientUnknown, .methodNotAllowed, .payloadTooLarge,
             .regionNotAllowed, .notAvailableOnNetwork, .shieldedPaymentsUnavailable:
            return false
        }
    }

    /// The wait CardsRelay asked for, kept within 1...10 seconds.
    private static func boundedWait(_ retryAfter: Int?) -> TimeInterval {
        TimeInterval(min(max(retryAfter ?? 1, 1), 10))
    }

    /// Whether one public call has already had its single renewal; after it, a «sign in again» refusal ends the
    /// session instead of renewing again.
    struct RenewalState {
        var renewed = false
        /// True while the call's renewal runs: a failure then came before the order was sent again.
        var renewing = false
        /// The sign-in of the first credential the call sent; every later send carries it.
        var signIn: Int?
    }

    /// Reads one order by its id. With `expecting`, another active wallet or network sends nothing.
    func order(id: String, expecting: CardsRelaySessionKey? = nil) async throws -> CardsRelayOrder {
        let context = callContext.current()
        // The value is written to the line only once it has passed the check.
        let checked = Self.isResourceId(id) ? id : nil
        return try await perform(.order, context, requestedId: checked, outcome: { .order($0) }, work: { baseURL in
            guard Self.isResourceId(id) else { throw CardsRelayError.invalidInput(inputs: ["id"]) }
            try Self.check(context, is: expecting)
            var renewal = RenewalState()
            let (status, body) = try await self.signedIn(
                context, renewal: &renewal, beforeSend: self.stillExpected(context, expecting)) {
                .order(baseURL: baseURL, accessToken: $0, id: id)
            }
            return try Self.decodeOrder(status: status, body: body)
        })
    }

    /// Finds the order a wallet transaction paid for; `txid` must be 64 hexadecimal characters.
    func order(paidByTransaction txid: String,
               expecting: CardsRelaySessionKey? = nil) async throws -> CardsRelayOrder {
        let context = callContext.current()
        // The value is written to the line only once it has passed the check.
        let checked = Self.isTransactionId(txid) ? txid : nil
        return try await perform(.orderByTransaction, context, paymentTxId: checked, outcome: { .order($0) },
                                 work: { baseURL in
            guard Self.isTransactionId(txid) else { throw CardsRelayError.invalidInput(inputs: ["txid"]) }
            try Self.check(context, is: expecting)
            var renewal = RenewalState()
            let (status, body) = try await self.signedIn(
                context, renewal: &renewal, beforeSend: self.stillExpected(context, expecting)) {
                .orderByTransaction(baseURL: baseURL, accessToken: $0, txid: txid)
            }
            return try Self.decodeOrder(status: status, body: body)
        })
    }

    // MARK: - Signed-in send

    /// Sends a signed-in call for the wallet and network of `context`: one send; after a «sign in again» refusal
    /// one renewal and one repeat; a second refusal ends the session. Everything it uses comes from `context`.
    func signedIn(_ context: CardsRelayCallContext,
                  endpoint: (String) -> CardsRelayEndpoint) async throws -> (status: Int, body: Data) {
        var renewal = RenewalState()
        return try await signedIn(context, renewal: &renewal, endpoint: endpoint)
    }

    /// Same, for a call that sends more than once: `renewal` carries across its passes, so after the call's renewal
    /// any «sign in again» refusal ends the session and there is no second renewal. `beforeSend` runs right before
    /// each send, and its throw sends nothing.
    func signedIn(_ context: CardsRelayCallContext, renewal: inout RenewalState,
                  beforeSend: () throws -> Void = {},
                  endpoint: (String) -> CardsRelayEndpoint) async throws -> (status: Int, body: Data) {
        guard let walletId = context.walletId else { throw CardsRelayError.noSession }
        let coordinator = coordinators.coordinator(for: context.network)
        let credential = try await coordinator.credential(for: walletId)
        // A pass under another sign-in than the call's first send is not sent.
        if let pinned = renewal.signIn, pinned != credential.signIn { throw CardsRelayError.authInvalid }
        renewal.signIn = credential.signIn
        try beforeSend()
        do {
            return try await send(endpoint(credential.accessToken))
        } catch let refused as Refused where refused.error.kind == .signInAgain {
            if renewal.renewed {
                try await endSession(coordinator, credential: credential, walletId: walletId, refused: refused)
            }
            renewal.renewing = true
            let renewed = try await coordinator.sessionRefused(credential, for: walletId)
            renewal.renewing = false
            guard renewed.signIn == credential.signIn else { throw CardsRelayError.authInvalid }
            renewal.renewed = true
            try beforeSend()
            do {
                return try await send(endpoint(renewed.accessToken))
            } catch let again as Refused where again.error.kind == .signInAgain {
                try await endSession(coordinator, credential: renewed, walletId: walletId, refused: again)
            }
        }
    }

    /// Reports the refusal that came after the call's renewal; it always throws.
    private func endSession(_ coordinator: CardsRelaySessionCoordinator, credential: CardsRelayCredential,
                            walletId: Data, refused: Refused) async throws -> Never {
        do {
            try await coordinator.sessionRefusedAfterRepeat(credential, for: walletId)
        } catch let ended as CardsRelayError {
            throw Refused(error: ended, code: refused.code, messageLength: refused.messageLength)
        }
    }

    /// Asked right before each send of an order read, the repeat after a renewal included: the session load and the
    /// renewal take time in which the caller can be stopped or the wallet or network can be switched. A stopped caller,
    /// or another wallet or network than the one expected, sends nothing.
    private func stillExpected(_ context: CardsRelayCallContext,
                               _ expecting: CardsRelaySessionKey?) -> () throws -> Void {
        { [callContext] in
            guard !Task.isCancelled else { throw CancellationError() }
            guard expecting != nil else { return }
            for current in [context, callContext.current()] { try Self.check(current, is: expecting) }
        }
    }

    private static func check(_ context: CardsRelayCallContext, is expected: CardsRelaySessionKey?) throws {
        guard let expected else { return }
        guard let walletId = context.walletId,
              CardsRelaySessionKey(walletId: walletId, network: context.network) == expected else {
            throw CardsRelayError.noSession
        }
    }

    private static func decodeOrder(status: Int, body: Data) throws -> CardsRelayOrder {
        guard let order = try? JSONDecoder().decode(CardsRelayOrder.self, from: body) else {
            throw CardsRelayError.unexpectedResponse(httpStatus: status)
        }
        return order
    }

    private static func isTransactionId(_ txid: String) -> Bool {
        txid.utf8.count == 64 && txid.utf8.allSatisfy { Character(UnicodeScalar($0)).isHexDigit }
    }
}
