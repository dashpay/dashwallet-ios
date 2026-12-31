//
//  CardsRelayEndpoint.swift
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

import Alamofire
import Foundation
import Moya

// MARK: - CardsRelayEndpoint

/// One CardsRelay call. Each case carries its own server, credential and attempt key, so a call
/// never reads shared state.
enum CardsRelayEndpoint {
    case sendLoginCode(baseURL: URL, email: String)
    case verifyLoginCode(baseURL: URL, email: String, code: String)
    case refreshToken(baseURL: URL, refreshToken: String)
    case merchant(baseURL: URL, id: String)
    case placeOrder(baseURL: URL, accessToken: String, request: CardsRelayOrderRequest)
    case order(baseURL: URL, accessToken: String, id: String)
    case orderByTransaction(baseURL: URL, accessToken: String, txid: String)

    var timeout: TimeInterval {
        switch self {
        case .refreshToken:
            return CardsRelayConstants.renewalTimeout
        case .sendLoginCode, .verifyLoginCode, .merchant, .placeOrder, .order, .orderByTransaction:
            return CardsRelayConstants.ordinaryTimeout
        }
    }
}

// MARK: - Description

/// Names the case only: the email, code, tokens and refund address never reach a string.
extension CardsRelayEndpoint: CustomStringConvertible, CustomReflectable {
    var description: String {
        switch self {
        case .sendLoginCode: return "CardsRelayEndpoint.sendLoginCode"
        case .verifyLoginCode: return "CardsRelayEndpoint.verifyLoginCode"
        case .refreshToken: return "CardsRelayEndpoint.refreshToken"
        case .merchant: return "CardsRelayEndpoint.merchant"
        case .placeOrder: return "CardsRelayEndpoint.placeOrder"
        case .order: return "CardsRelayEndpoint.order"
        case .orderByTransaction: return "CardsRelayEndpoint.orderByTransaction"
        }
    }

    var customMirror: Mirror { Mirror(self, children: [:]) }
}

// MARK: - Wire bodies

private struct EmailBody: Encodable, CardsRelaySecretHolder {
    let email: String
}

private struct VerifyBody: Encodable, CardsRelaySecretHolder {
    let email: String
    let code: String
}

private struct RefreshBody: Encodable, CardsRelaySecretHolder {
    let refreshToken: String
}

private struct OrderBody: Encodable, CardsRelaySecretHolder {
    struct Item: Encodable {
        let denomination: String
        let quantity: Int
    }

    let merchantId: String
    let fiatCurrency = "USD"
    let cryptoCurrency = "DASH"
    let items: [Item]?
    let fiatAmount: String?
    let refundAddress: String
    /// `nil` for a Core order: the encoder then leaves `network` out of the body.
    let network: String?

    init(_ request: CardsRelayOrderRequest) {
        merchantId = request.merchantId
        refundAddress = request.refundAddress
        switch request.paymentNetwork {
        case .core: network = nil
        case .shielded: network = "shielded"
        }
        switch request.amount {
        case .denomination(let amount):
            items = [Item(denomination: amount.text, quantity: 1)]
            fiatAmount = nil
        case .range(let amount):
            items = nil
            fiatAmount = amount.text
        }
    }
}

// MARK: - TargetType

extension CardsRelayEndpoint: TargetType {
    var baseURL: URL {
        switch self {
        case .sendLoginCode(let baseURL, _),
             .verifyLoginCode(let baseURL, _, _),
             .refreshToken(let baseURL, _),
             .merchant(let baseURL, _),
             .placeOrder(let baseURL, _, _),
             .order(let baseURL, _, _),
             .orderByTransaction(let baseURL, _, _):
            return baseURL
        }
    }

    var path: String {
        switch self {
        case .sendLoginCode: return "login"
        case .verifyLoginCode: return "verify-email"
        case .refreshToken: return "refresh-token"
        case .merchant(_, let id): return "merchants/\(id)"
        case .placeOrder, .orderByTransaction: return "gift-cards"
        case .order(_, _, let id): return "gift-cards/\(id)"
        }
    }

    var method: Moya.Method {
        switch self {
        case .sendLoginCode, .verifyLoginCode, .refreshToken, .placeOrder:
            return .post
        case .merchant, .order, .orderByTransaction:
            return .get
        }
    }

    var task: Moya.Task {
        switch self {
        case .sendLoginCode(_, let email):
            return .requestCustomJSONEncodable(EmailBody(email: email), encoder: Self.encoder)
        case let .verifyLoginCode(_, email, code):
            return .requestCustomJSONEncodable(VerifyBody(email: email, code: code), encoder: Self.encoder)
        case .refreshToken(_, let refreshToken):
            return .requestCustomJSONEncodable(RefreshBody(refreshToken: refreshToken), encoder: Self.encoder)
        case .placeOrder(_, _, let request):
            return .requestCustomJSONEncodable(OrderBody(request), encoder: Self.encoder)
        case .orderByTransaction(_, _, let txid):
            return .requestParameters(parameters: ["txid": txid], encoding: URLEncoding.queryString)
        case .merchant, .order:
            return .requestPlain
        }
    }

    var headers: [String: String]? {
        var headers = ["X-Client-Id": CardsRelayConstants.clientId]
        switch self {
        case .sendLoginCode, .verifyLoginCode, .refreshToken:
            headers["Content-Type"] = "application/json"
        case .merchant:
            break
        case let .placeOrder(_, accessToken, request):
            headers["Content-Type"] = "application/json"
            headers["Authorization"] = "Bearer \(accessToken)"
            headers["Idempotency-Key"] = request.attemptKey
        case let .order(_, accessToken, _), let .orderByTransaction(_, accessToken, _):
            headers["Authorization"] = "Bearer \(accessToken)"
        }
        return headers
    }

    /// Sorted keys, so equal requests give byte-identical bodies.
    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

// MARK: - CardsRelayTransportResult

enum CardsRelayTransportResult: Equatable {
    case response(httpStatus: Int, body: Data)
    /// Sent, or maybe sent: the server may have acted on it.
    case connectionFailure
    /// Failed with an error that almost always comes before the request leaves the device (no connection, no host).
    /// Counted as never seen by the server; see `neverSent` for the accepted exception.
    case notSent
}

// MARK: - CardsRelayTransport

/// The client's own Moya provider: no ETag plugin and no shared token plugin, and every send
/// carries the time limit of its endpoint.
struct CardsRelayTransport {
    private struct TimeoutPlugin: PluginType {
        func prepare(_ request: URLRequest, target: TargetType) -> URLRequest {
            guard let endpoint = target as? CardsRelayEndpoint else { return request }
            var request = request
            request.timeoutInterval = endpoint.timeout
            return request
        }
    }

    private let provider: MoyaProvider<CardsRelayEndpoint>

    /// Redirects are never followed: a redirected request would carry the credential, the attempt key and, on a
    /// 307/308, the body (refresh credential, email and code, refund address) to wherever the answer points. The
    /// 3xx answer itself is returned.
    init(configuration: URLSessionConfiguration) {
        let session = Session(configuration: configuration, redirectHandler: Redirector(behavior: .doNotFollow))
        provider = MoyaProvider<CardsRelayEndpoint>(session: session, plugins: [TimeoutPlugin()])
    }

    static let live: CardsRelayTransport = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        return CardsRelayTransport(configuration: configuration)
    }()

    func send(_ endpoint: CardsRelayEndpoint) async -> CardsRelayTransportResult {
        await withCheckedContinuation { continuation in
            provider.request(endpoint) { result in
                switch result {
                case .success(let response):
                    continuation.resume(returning: .response(httpStatus: response.statusCode, body: response.data))
                case .failure(let error):
                    continuation.resume(returning: Self.neverSent(error) ? .notSent : .connectionFailure)
                }
            }
        }
    }

    /// Whether the error says no connection or no host to send to, so the request is counted as never sent. Accepted
    /// risk: the system can also report a lost connection (`notConnectedToInternet`, `dataNotAllowed`,
    /// `internationalRoamingOff`) for a request already in flight (redirects are not followed, so no second host
    /// sees it). For a renewal CardsRelay then has spent the refresh credential while the coordinator counted no
    /// presentation: the next check presents it again, and if that send's outcome is unknown too, the coordinator's
    /// one retry presents it a third time. CardsRelay then revokes the session family and the session ends, as an
    /// abandoned renewal would end it; no other account or wallet is touched. For an order send this result is no
    /// proof that no order exists: the outcome stays «may exist».
    private static func neverSent(_ error: MoyaError) -> Bool {
        guard case let .underlying(underlying, _) = error else { return false }
        let urlError = (underlying as? AFError)?.underlyingError as? URLError ?? underlying as? URLError
        guard let code = urlError?.code else { return false }
        switch code {
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
             .dataNotAllowed, .internationalRoamingOff:
            return true
        default:
            // URLError.Code is Foundation's open set of raw codes: any other one may have reached the server.
            return false
        }
    }
}
