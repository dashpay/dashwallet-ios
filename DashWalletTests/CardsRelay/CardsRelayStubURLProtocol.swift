//
//  CardsRelayStubURLProtocol.swift
//  DashWalletTests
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

/// One request as the network layer saw it.
struct CardsRelayRecordedRequest {
    let method: String
    let url: URL
    let headers: [String: String]
    let body: Data?
    let timeoutInterval: TimeInterval

    var path: String { url.path }

    /// Header lookup that ignores the name's case, as HTTP does.
    func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    var queryItems: [URLQueryItem] {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    }
}

/// A `URLProtocol` standing in for the CardsRelay server: canned answers per path, every request recorded.
/// Call `reset()` in `setUp` and `tearDown`; install through `makeConfiguration()`.
final class CardsRelayStubURLProtocol: URLProtocol {
    enum Answer {
        case response(status: Int, body: Data)
        case failure(URLError.Code)
        /// A 3xx answer pointing at `location`; when the session follows it, the next request reaches the stub.
        case redirect(status: Int, location: String)
    }

    private static let lock = NSLock()
    private static var answers: [String: [Answer]] = [:]
    private static var observers: [String: @Sendable (Int) -> Void] = [:]
    private static var recorded: [CardsRelayRecordedRequest] = []
    private static var holds: [String: Int] = [:]
    private static var heldDeliveries: [String: HeldDelivery] = [:]

    private struct HeldDelivery {
        let deliver: () -> Void
        let fail: () -> Void
    }

    /// Also fails every request still held, outside the lock, so a test that ended before its `release` does not
    /// leave a task waiting for an answer that never comes.
    static func reset() {
        lock.lock()
        let pending = Array(heldDeliveries.values)
        answers = [:]
        observers = [:]
        recorded = []
        holds = [:]
        heldDeliveries = [:]
        lock.unlock()
        pending.forEach { $0.fail() }
    }

    /// Holds the answer to the path's `requestNumber`-th request (1-based) until `release(path:)`.
    static func hold(path: String, requestNumber: Int) {
        lock.lock()
        defer { lock.unlock() }
        holds[path] = requestNumber
    }

    /// Delivers the answer held for the path, if a request is waiting for it.
    static func release(path: String) {
        lock.lock()
        let delivery = heldDeliveries.removeValue(forKey: path)
        holds[path] = nil
        lock.unlock()
        delivery?.deliver()
    }

    static func stub(path: String, status: Int, body: String = "") {
        stub(path: path, answer: .response(status: status, body: Data(body.utf8)))
    }

    static func stub(path: String, answer: Answer) {
        lock.lock()
        defer { lock.unlock() }
        answers[path] = [answer]
    }

    /// Answers the path's requests in order; the last answer repeats for every request after it.
    static func stub(path: String, answers sequence: [Answer]) {
        lock.lock()
        defer { lock.unlock() }
        answers[path] = sequence
    }

    /// Calls `handler` with the number of requests seen for the path, when a request arrives and before
    /// its answer is delivered.
    static func onRequest(path: String, _ handler: @escaping @Sendable (Int) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        observers[path] = handler
    }

    static var requests: [CardsRelayRecordedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    static func requests(forPath path: String) -> [CardsRelayRecordedRequest] {
        requests.filter { $0.path == path }
    }

    static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CardsRelayStubURLProtocol.self]
        return configuration
    }

    // MARK: - URLProtocol

    override static func canInit(with request: URLRequest) -> Bool { true }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let request = self.request
        let record = CardsRelayRecordedRequest(method: request.httpMethod ?? "GET",
                                               url: request.url ?? URL(fileURLWithPath: "/"),
                                               headers: request.allHTTPHeaderFields ?? [:],
                                               body: Self.bodyBytes(of: request),
                                               timeoutInterval: request.timeoutInterval)
        let taken = Self.takeAnswer(for: record)
        taken.observer?(taken.count)
        let answer = taken.answer
        let held = HeldDelivery(deliver: { [self] in deliver(answer, for: request) },
                                fail: { [self] in client?.urlProtocol(self, didFailWithError: URLError(.cancelled)) })
        if Self.holdDelivery(path: record.path, count: taken.count, held) { return }
        deliver(answer, for: request)
    }

    private static func holdDelivery(path: String, count: Int, _ delivery: HeldDelivery) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard holds[path] == count else { return false }
        heldDeliveries[path] = delivery
        return true
    }

    private func deliver(_ answer: Answer, for request: URLRequest) {
        switch answer {
        case let .response(status, body):
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                                 headerFields: ["Content-Type": "application/json"]) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case let .redirect(status, location):
            guard let url = request.url, let target = URL(string: location),
                  let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                                 headerFields: ["Location": location]) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            var redirected = request
            redirected.url = target
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data())
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}

    // MARK: - Helpers

    private struct TakenAnswer {
        let answer: Answer
        let observer: (@Sendable (Int) -> Void)?
        let count: Int
    }

    private static func takeAnswer(for record: CardsRelayRecordedRequest) -> TakenAnswer {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(record)
        let count = recorded.filter { $0.path == record.path }.count
        let queue = answers[record.path] ?? []
        let answer = queue.isEmpty ? Answer.failure(.unsupportedURL) : queue[min(count, queue.count) - 1]
        return TakenAnswer(answer: answer, observer: observers[record.path], count: count)
    }

    /// `URLSession` hands a body to the protocol as a stream, not as `httpBody`.
    private static func bodyBytes(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
