//
//  Created by tkhp
//  Copyright © 2022 Dash Core Group. All rights reserved.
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
import Moya

private let logger = AppLogger(category: "http-client")

typealias CompletionHandler = (Swift.Result<Response, HTTPClientError>) -> ()

private let acceptableCodes = Array(200..<300)

private func JSONResponseDataFormatter(_ data: Data) -> String {
    do {
        let dataAsJSON = try JSONSerialization.jsonObject(with: data)
        let prettyData = try JSONSerialization.data(withJSONObject: dataAsJSON, options: .prettyPrinted)
        return String(data: prettyData, encoding: .utf8) ?? String(data: data, encoding: .utf8) ?? ""
    } catch {
        return String(data: data, encoding: .utf8) ?? ""
    }
}

// MARK: - HTTPClientError

enum HTTPClientError: LocalizedError {
    case statusCode(Moya.Response)
    case mapping(Moya.Response)
    case moya(MoyaError)
    case decoder(DecodingError)

    var errorDescription: String? {
        switch self {
        case .statusCode(let response):
            return "\(response.debugDescription)\nError: \(response.errorDescription ?? "")"
        case .mapping(let response):
            return "\(response.debugDescription)"
        case .moya(let error):
            return "\(String(describing: error.errorDescription))"
        case .decoder(let error):
            switch error {
            case .typeMismatch(_, let context),
                 .valueNotFound(_, let context),
                 .keyNotFound(_, let context),
                 .dataCorrupted(let context):
                return context.debugDescription
            @unknown default:
                return error.localizedDescription
            }
        }
    }
}

typealias AccessTokenProvider = () -> String?

// MARK: - HTTPClient

private let apiWorkQueue = DispatchQueue(label: "org.dashfoundation.dash.queue.api",
                                         attributes: .concurrent)
private let eTagReaderQueue = DispatchQueue(label: "org.dashfoundation.dash.queue.api.etag",
                                            target: apiWorkQueue)

// MARK: - HTTPClient

public class HTTPClient<Target: TargetType> {
    private var provider: MoyaProvider<Target>!
    private var etags: [String: String] = [:]

    var accessTokenProvider: AccessTokenProvider?

    private var receiveMemoryWarningHandler: Any!

    init(accessTokenProvider: AccessTokenProvider? = nil,
         provider injectedProvider: MoyaProvider<Target>? = nil) {
        self.accessTokenProvider = accessTokenProvider

        var plugins: [PluginType] = []
        let accessTokenPlugin = AccessTokenPlugin { [weak self] target in
            guard let self else { return "" }
            return self.retrieveAccessToken(for: target as! Target)
        }
        plugins.append(accessTokenPlugin)

        let etagPlugin = EtagPlugin { [weak self] _, url in
            guard let self else { return "" }
            return self.eTag(for: url)
        }
        plugins.append(etagPlugin)

        provider = injectedProvider ?? MoyaProvider<Target>(plugins: plugins)

        receiveMemoryWarningHandler = NotificationCenter.default
            .addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
                self?.etags = [:]
            }
    }

    @discardableResult
    func request(_ target: Target, completion: @escaping CompletionHandler) -> Cancellable {
        let cancellableToken = CancellableWrapper()

        apiWorkQueue.async {
            cancellableToken.innerCancellable = self._request(target, completion: completion)
        }

        return cancellableToken
    }

    public func request(_ target: Target) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            request(target) { result in
                switch result {
                case .success:
                    continuation.resume()
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func request<R: Decodable>(_ target: Target) async throws -> R {
        let r: R = try await withCheckedThrowingContinuation { continuation in
            request(target) { result in
                do {
                    let r: R = try result.decodeJSON()
                    continuation.resume(returning: r)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        return r
    }

    private func retrieveAccessToken(for target: Target) -> String {
        // Never crash when a bearer request is made without a token — e.g. opening a merchant
        // before signing in to the gift-card provider, or after the token expired. Return an empty
        // string so the request goes out without a valid Bearer and the server's 401 is handled by
        // the normal error path, instead of force-unwrapping nil (TestFlight crash, HTTPClient:152).
        if let target = target as? AccessTokenAuthorizable, target.authorizationType == .bearer,
           let provider = accessTokenProvider {
            // Token may be nil if the session expired / the user isn't signed in. Return an empty
            // string instead of force-unwrapping (which crashed): the request goes out with an
            // empty bearer token and the server responds 401, surfacing as a normal error.
            return provider() ?? ""
        }

        return ""
    }

    deinit {
        NotificationCenter.default.removeObserver(receiveMemoryWarningHandler!)
    }
}

extension HTTPClient {
    @discardableResult
    private func _request(_ target: Target, completion: @escaping CompletionHandler) -> Cancellable {
        provider.request(target, callbackQueue: apiWorkQueue) { [weak self] result in
            switch result {
            case .success(let response):
                #if DEBUG
                // Body left unprinted on purpose: the CTX rates response alone
                // is ~3000 lines of pretty-printed pairs, and dumping it
                // synchronously here stalls the UI for about a second and
                // buries every other line in a diagnostic log. Log the size
                // instead; uncomment the body when debugging a specific
                // endpoint's payload.
                let endpoint = AppLogMessage.caseName(of: target) ?? "\(Target.self)"
                logger.debug("HTTP \(response.statusCode) \(endpoint, privacy: .public) — \(response.data.count) bytes")
                // logger.debug("\(String(data: response.data, encoding: .utf8) ?? "<non-utf8>", privacy: .public)")
                #endif

                // Feed the auth stack's monotone clock from the TLS-protected
                // Date header (any response, incl. non-2xx — the header is
                // equally trustworthy there). See SecureTimeService (D5).
                if let dateHeader = response.response?.value(forHTTPHeaderField: "Date"),
                   let serverDate = SecureTimeService.parseHTTPDate(dateHeader) {
                    SecureTimeService.shared.observe(serverDate: serverDate)
                }

                if acceptableCodes.contains(response.statusCode) {
                    if let etag = response.response?.value(forHTTPHeaderField: "Etag"),
                       let key = response.request?.url?.absoluteString {
                        eTagReaderQueue.sync {
                            self?.etags[key] = etag
                        }
                    }

                    completion(.success(response))
                } else {
                    completion(.failure(.statusCode(response)))
                }
            case .failure(let error):
                let endpoint = AppLogMessage.caseName(of: target) ?? "\(Target.self)"
                let line: AppLogMessage = "HTTPClient failure: \(endpoint, privacy: .public): \(error)"
                if error.isRequestCancelled {
                    logger.info(line)
                } else {
                    logger.warning(line)
                }
                completion(.failure(.moya(error)))
            }
        }
    }
}

// MARK: - Answers about the request

extension HTTPClientError {
    /// A non-2xx that is the server's verdict on what was sent (400, 404, 422). Any other status is
    /// a failure of the service or the session, whatever its body says.
    static func isVerdictOnTheRequest(_ error: Error) -> Bool {
        guard case HTTPClientError.statusCode(let response) = error else { return false }
        return [400, 404, 422].contains(response.statusCode)
    }
}

// MARK: - Cancelled requests

private extension MoyaError {
    /// The request was cancelled by the app, as URLSession or Alamofire tells it.
    var isRequestCancelled: Bool {
        guard case .underlying(let error, _) = self else { return false }
        let cause = error.asAFError?.underlyingError ?? error
        let nsError = cause as NSError
        return error.asAFError?.isExplicitlyCancelledError == true
            || (nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled)
    }
}

// MARK: - CancellableWrapper

class CancellableWrapper: Moya.Cancellable {
    class SimpleCancellable: Moya.Cancellable {
        var isCancelled = false
        func cancel() {
            isCancelled = true
        }
    }

    private let lock = NSLock()
    private var cancellationRequested = false
    private var _innerCancellable: Moya.Cancellable = SimpleCancellable()

    internal var innerCancellable: Moya.Cancellable {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _innerCancellable
        }
        set {
            lock.lock()
            _innerCancellable = newValue
            let shouldCancel = cancellationRequested
            lock.unlock()

            // `request` installs the real Moya token asynchronously. Preserve
            // an earlier cancellation instead of losing it to the placeholder.
            if shouldCancel {
                newValue.cancel()
            }
        }
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancellationRequested || _innerCancellable.isCancelled
    }

    internal func cancel() {
        lock.lock()
        cancellationRequested = true
        let cancellable = _innerCancellable
        lock.unlock()
        cancellable.cancel()
    }
}

private func JSONResponseDataFormatter(_ data: Data) -> Data {
    do {
        let dataAsJSON = try JSONSerialization.jsonObject(with: data)
        let prettyData = try JSONSerialization.data(withJSONObject: dataAsJSON, options: .prettyPrinted)
        return prettyData
    } catch {
        return data // fallback to original data if it can't be serialized.
    }
}

extension Swift.Result where Success: Moya.Response, Failure: Error {
    func decodeJSON<T: Decodable>() throws -> T {
        switch self {
        case .success(let r):
            let jsonDecoder = JSONDecoder()
            do {
                let result = try jsonDecoder.decode(T.self, from: r.data)
                return result
            } catch let error as DecodingError {
                throw HTTPClientError.decoder(error)
            } catch {
                throw HTTPClientError.mapping(r)
            }

        case .failure(let error):
            throw error
        }
    }
}

// MARK: - EtagPlugin

public struct EtagPlugin: PluginType {

    public typealias EtagClosure = (_ target: TargetType, _ url: URL) -> String?

    /// A closure returning the etag to be applied in the header.
    public let etagClosure: EtagClosure

    /// Initialize a new `EtagPlugin`.
    ///
    /// - parameters:
    /// - etagClosure: A closure returning the etag to be applied in the pattern `Etag: tag`
    public init(etagClosure: @escaping EtagClosure) {
        self.etagClosure = etagClosure
    }

    /// Prepare a request by adding an authorization header if necessary.
    ///
    /// - parameters:
    /// - request: The request to modify.
    /// - target: The target of the request.
    /// - returns: The modified `URLRequest`.
    public func prepare(_ request: URLRequest, target: TargetType) -> URLRequest {
        var request = request
        let realTarget = (target as? MultiTarget)?.target ?? target

        if let value = etagClosure(realTarget, request.url!) {
            request.addValue(value, forHTTPHeaderField: "Etag")
        }

        return request
    }
}

extension HTTPClient {
    func eTag(for url: URL) -> String? {
        eTagReaderQueue.sync {
            self.etags[url.absoluteString]
        }
    }
}
