//
//  DWAvatarUploadClientTests.swift
//  DashWalletTests
//


import Alamofire
import Combine
import Moya
import UIKit
import XCTest
@testable import dashpay

final class DWAvatarUploadClientTests: XCTestCase {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var recordedTargets: [DWAvatarEndpoint] = []
        var onRequest: ((DWAvatarEndpoint) -> Void)?

        var targets: [DWAvatarEndpoint] {
            lock.lock()
            defer { lock.unlock() }
            return recordedTargets
        }

        func append(_ target: DWAvatarEndpoint) {
            lock.lock()
            recordedTargets.append(target)
            let callback = onRequest
            lock.unlock()
            callback?(target)
        }
    }

    private typealias Sample = EndpointSampleResponse
    private static let defaultsSuite = "DWAvatarUploadClientTests"
    private let defaults = UserDefaults(suiteName: DWAvatarUploadClientTests.defaultsSuite)!
    private static let identity = Data([0x01, 0x02])
    private static let otherIdentity = Data([0x03, 0x04])

    override func setUp() {
        super.setUp()
        // The dashpay host app bundles no Imgur credentials; the client under test must
        // behave as a configured build.
        DWAvatarUploadConfiguration.testingClientID = "imgurId"
    }

    override func tearDown() {
        DWAvatarUploadConfiguration.testingClientID = nil
        DWAvatarUploadClient.testingHTTPClient = nil
        DWAvatarUploadClient.testingImageQueue = nil
        defaults.removePersistentDomain(forName: Self.defaultsSuite)
        super.tearDown()
    }

    func testMultipartEndpointContract() throws {
        let bytes = Data([0x01, 0x02, 0x03])
        let endpoint = DWAvatarEndpoint.upload(imageData: bytes)

        XCTAssertEqual(endpoint.baseURL.absoluteString, "https://api.imgur.com")
        XCTAssertEqual(endpoint.path, "/3/upload")
        XCTAssertEqual(endpoint.method, .post)
        XCTAssertEqual(endpoint.headers?["Authorization"], "Client-ID imgurId")

        guard case .uploadMultipart(let parts) = endpoint.task else {
            return XCTFail("Expected a multipart upload task")
        }
        XCTAssertEqual(parts.count, 1)
        XCTAssertEqual(parts[0].name, "image")
        XCTAssertEqual(parts[0].fileName, "image.jpg")
        XCTAssertEqual(parts[0].mimeType, "image/jpeg")
        guard case .data(let multipartBytes) = parts[0].provider else {
            return XCTFail("Expected in-memory image data")
        }
        XCTAssertEqual(multipartBytes, bytes)
    }

    func testDeleteEndpointContract() {
        let endpoint = DWAvatarEndpoint.delete(deleteHash: "old-hash")

        XCTAssertEqual(endpoint.baseURL.absoluteString, "https://api.imgur.com")
        XCTAssertEqual(endpoint.path, "/3/image/old-hash")
        XCTAssertEqual(endpoint.method, .delete)
        XCTAssertEqual(endpoint.headers?["Authorization"], "Client-ID imgurId")
        guard case .requestPlain = endpoint.task else {
            return XCTFail("Expected a plain delete request")
        }
    }

    func testOversizedImageIsResizedBeforeUpload() {
        let expected = expectation(description: "resized upload succeeds")
        let recorder = Recorder()
        let client = makeClient(recorder: recorder) { _, _ in
            .networkResponse(200, Self.successBody)
        }

        let task = client.upload(
            image: Self.image(size: CGSize(width: 1200, height: 800)),
            deleteHash: nil
        ) { _, _, error in
            XCTAssertNil(error)
            expected.fulfill()
        }

        withExtendedLifetime(task) {
            wait(for: [expected], timeout: 2)
        }
        guard let lastTarget = recorder.targets.last,
              case .upload(let imageData) = lastTarget
        else {
            return XCTFail("Expected an upload request")
        }
        XCTAssertEqual(UIImage(data: imageData)?.size, CGSize(width: 600, height: 600))
    }

    func testSuccessParsesLinkAndDeleteHash() {
        let expected = expectation(description: "upload succeeds")
        let client = makeClient { target, _ in
            guard case .upload = target else { return .networkResponse(204, Data()) }
            return .networkResponse(200, Self.successBody)
        }

        let task = client.upload(image: Self.image, deleteHash: nil) { link, deleteHash, error in
            XCTAssertNil(error)
            XCTAssertEqual(link, "https://i.imgur.com/avatar.jpg")
            XCTAssertEqual(deleteHash, "delete-me")
            expected.fulfill()
        }

        withExtendedLifetime(task) {
            wait(for: [expected], timeout: 2)
        }
    }

    func testSuccessWithoutDeleteHashReturnsNilHash() {
        let expected = expectation(description: "upload succeeds without delete hash")
        let body = Data(#"{"success":true,"data":{"link":"https://i.imgur.com/avatar.jpg"}}"#.utf8)
        let client = makeClient { _, _ in .networkResponse(200, body) }

        let task = client.upload(image: Self.image, deleteHash: nil) { link, deleteHash, error in
            XCTAssertNil(error)
            XCTAssertEqual(link, "https://i.imgur.com/avatar.jpg")
            XCTAssertNil(deleteHash)
            expected.fulfill()
        }

        withExtendedLifetime(task) {
            wait(for: [expected], timeout: 2)
        }
    }

    func testAPIFailureReturnsError() {
        let expected = expectation(description: "API failure")
        let recorder = Recorder()
        let client = makeClient(recorder: recorder) { _, _ in
            .networkResponse(200, Data(#"{"success":false}"#.utf8))
        }

        let task = client.upload(image: Self.image, deleteHash: nil) { link, deleteHash, error in
            XCTAssertNil(link)
            XCTAssertNil(deleteHash)
            XCTAssertNotNil(error)
            expected.fulfill()
        }

        withExtendedLifetime(task) {
            wait(for: [expected], timeout: 2)
        }
        XCTAssertEqual(recorder.targets.filter(\.isUpload).count, 1)
    }

    func testNon2xxUploadReturnsError() {
        let expected = expectation(description: "status failure")
        let client = makeClient { _, _ in .networkResponse(503, Data()) }

        let task = client.upload(image: Self.image, deleteHash: nil) { _, _, error in
            XCTAssertNotNil(error)
            expected.fulfill()
        }

        withExtendedLifetime(task) {
            wait(for: [expected], timeout: 2)
        }
    }

    func testTransportFailureReturnsError() {
        let expected = expectation(description: "transport failure")
        let client = makeClient { _, _ in
            .networkError(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))
        }

        let task = client.upload(image: Self.image, deleteHash: nil) { _, _, error in
            XCTAssertNotNil(error)
            expected.fulfill()
        }

        withExtendedLifetime(task) {
            wait(for: [expected], timeout: 2)
        }
    }

    // Every AvatarUpload line, on every failure path, writes the status and no
    // byte of Imgur's response body: a body can quote the request's values.
    func testRejectedUploadLogsTheStatusButNotTheBody() {
        let lines = avatarUploadLines { target, _ in
            switch target {
            case .delete: return .networkResponse(200, Data())
            case .upload: return .networkResponse(200, Self.sentinelBody(success: false))
            }
        }
        assertStatusWithoutBody(lines, status: 200)
    }

    func testFailedUploadLogsTheStatusButNotTheBody() {
        let lines = avatarUploadLines { _, _ in .networkResponse(403, Self.sentinelBody(success: false)) }
        assertStatusWithoutBody(lines, status: 403)
    }

    func testFailedDeleteLogsTheStatusButNotTheBodyOnEveryRetry() {
        let lines = avatarUploadLines(deleteHash: "old-hash") { target, _ in
            switch target {
            case .delete: return .networkResponse(400, Self.sentinelBody(success: false))
            case .upload: return .networkResponse(200, Self.successBody)
            }
        }
        XCTAssertEqual(lines.count, 4, lines.joined(separator: "\n"))
        assertStatusWithoutBody(lines, status: 400)
    }

    func testDeleteRetriesThreeTimesThenUploads() {
        let expected = expectation(description: "upload follows exhausted delete")
        let recorder = Recorder()
        let client = makeClient(recorder: recorder) { target, _ in
            switch target {
            case .delete:
                return .networkResponse(503, Data())
            case .upload:
                return .networkResponse(200, Self.successBody)
            }
        }

        let task = client.upload(image: Self.image, deleteHash: "old-hash") { _, _, error in
            XCTAssertNil(error)
            expected.fulfill()
        }

        withExtendedLifetime(task) {
            wait(for: [expected], timeout: 2)
        }
        XCTAssertEqual(recorder.targets.filter(\.isDelete).count, 4)
        XCTAssertEqual(recorder.targets.filter(\.isUpload).count, 1)
        XCTAssertEqual(
            recorder.targets.map(\.requestKind),
            [.delete, .delete, .delete, .delete, .upload])
    }

    func testManualRetryStartsASecondUpload() {
        let first = expectation(description: "first upload fails")
        let second = expectation(description: "second upload succeeds")
        let recorder = Recorder()
        let client = makeClient(recorder: recorder) { target, requestIndex in
            guard case .upload = target else { return .networkResponse(204, Data()) }
            return requestIndex == 0
                ? .networkResponse(200, Data(#"{"success":false}"#.utf8))
                : .networkResponse(200, Self.successBody)
        }

        let firstTask = client.upload(image: Self.image, deleteHash: nil) { _, _, error in
            XCTAssertNotNil(error)
            first.fulfill()
        }
        withExtendedLifetime(firstTask) {
            wait(for: [first], timeout: 2)
        }

        let secondTask = client.upload(image: Self.image, deleteHash: nil) { _, _, error in
            XCTAssertNil(error)
            second.fulfill()
        }
        withExtendedLifetime(secondTask) {
            wait(for: [second], timeout: 2)
        }
        XCTAssertEqual(recorder.targets.filter(\.isUpload).count, 2)
    }

    @MainActor
    func testModelManualRetryRestartsWholeCycleAndMutatesStateOnMain() {
        let firstFailure = expectation(description: "model reaches error")
        let retrySuccess = expectation(description: "model reaches success")
        let recorder = Recorder()
        let client = makeClient(recorder: recorder) { target, _ in
            guard case .upload = target else { return .networkResponse(204, Data()) }
            let uploadNumber = recorder.targets.filter(\.isUpload).count
            return uploadNumber == 1
                ? .networkResponse(200, Data(#"{"success":false}"#.utf8))
                : .networkResponse(200, Self.successBody)
        }
        DWAvatarUploadClient.testingHTTPClient = client.httpClientForTesting

        let model = AvatarUploadModel(image: Self.image, identityId: Self.identity, defaults: defaults)
        let observation = model.$state.dropFirst().sink { state in
            XCTAssertTrue(Thread.isMainThread)
            if state == .error {
                firstFailure.fulfill()
            } else if state == .success {
                retrySuccess.fulfill()
            }
        }

        wait(for: [firstFailure], timeout: 2)
        model.retry()
        wait(for: [retrySuccess], timeout: 2)
        XCTAssertEqual(model.resultURLString, "https://i.imgur.com/avatar.jpg")
        XCTAssertEqual(recorder.targets.filter(\.isDelete).count, 0)
        XCTAssertEqual(recorder.targets.filter(\.isUpload).count, 2)
        withExtendedLifetime(observation) {}
    }

    // A published avatar survives an upload that fails: nothing is deleted
    // before the new picture is saved.
    @MainActor
    func testFailedUploadDeletesNothing() {
        let failure = expectation(description: "model reports an error")
        let recorder = Recorder()
        let client = makeClient(recorder: recorder) { _, _ in .networkResponse(503, Data()) }
        DWAvatarUploadClient.testingHTTPClient = client.httpClientForTesting
        let published = AvatarUploadRecord(link: "https://i.imgur.com/published.jpg", deleteHash: "published-hash")
        AvatarUploadRecords.add(published, forIdentity: Self.identity, defaults: defaults)

        let model = AvatarUploadModel(image: Self.image, identityId: Self.identity, defaults: defaults)
        let observation = model.$state.sink { state in
            if state == .error { failure.fulfill() }
        }

        wait(for: [failure], timeout: 2)
        XCTAssertTrue(recorder.targets.filter(\.isDelete).isEmpty)
        XCTAssertEqual(AvatarUploadRecords.records(forIdentity: Self.identity, defaults: defaults), [published])
        withExtendedLifetime(observation) {}
    }

    // An upload that is never saved only adds a record: the published avatar
    // is untouched.
    @MainActor
    func testUploadOnlyRecordsItsDeleteHashForTheIdentity() {
        let success = expectation(description: "model succeeds")
        let recorder = Recorder()
        let client = makeClient(recorder: recorder) { _, _ in .networkResponse(200, Self.successBody) }
        DWAvatarUploadClient.testingHTTPClient = client.httpClientForTesting
        let published = AvatarUploadRecord(link: "https://i.imgur.com/published.jpg", deleteHash: "published-hash")
        AvatarUploadRecords.add(published, forIdentity: Self.identity, defaults: defaults)

        let model = AvatarUploadModel(image: Self.image, identityId: Self.identity, defaults: defaults)
        let observation = model.$state.sink { state in
            if state == .success { success.fulfill() }
        }

        wait(for: [success], timeout: 2)
        XCTAssertTrue(recorder.targets.filter(\.isDelete).isEmpty)
        XCTAssertEqual(AvatarUploadRecords.records(forIdentity: Self.identity, defaults: defaults), [
            published,
            AvatarUploadRecord(link: "https://i.imgur.com/avatar.jpg", deleteHash: "delete-me"),
        ])
        XCTAssertTrue(AvatarUploadRecords.records(forIdentity: Self.otherIdentity, defaults: defaults).isEmpty)
        withExtendedLifetime(observation) {}
    }

    @MainActor
    func testModelSuccessWithoutLinkIsARetryableErrorThatRecordsItsDeleteHash() {
        let failure = expectation(description: "model reports an error")
        let body = Data(#"{"success":true,"data":{"deletehash":"new-hash"}}"#.utf8)
        let client = makeClient { _, _ in .networkResponse(200, body) }
        DWAvatarUploadClient.testingHTTPClient = client.httpClientForTesting

        let model = AvatarUploadModel(image: Self.image, identityId: Self.identity, defaults: defaults)
        let observation = model.$state.sink { state in
            if state == .error { failure.fulfill() }
        }

        wait(for: [failure], timeout: 2)
        XCTAssertTrue(model.failureIsRetryable)
        XCTAssertNil(model.resultURLString)
        XCTAssertEqual(AvatarUploadRecords.records(forIdentity: Self.identity, defaults: defaults),
                       [AvatarUploadRecord(link: nil, deleteHash: "new-hash")])
        withExtendedLifetime(observation) {}
    }

    // After a save that published `new`, the replaced and the unsaved uploads
    // of that identity are deleted; another identity's are not.
    @MainActor
    func testRetirementDeletesTheIdentitysOtherUploadsOnly() {
        let recorder = Recorder()
        let client = makeClient(recorder: recorder) { _, _ in .networkResponse(200, Data(#"{"success":true}"#.utf8)) }
        let old = AvatarUploadRecord(link: "https://i.imgur.com/old.jpg", deleteHash: "old-hash")
        let unsaved = AvatarUploadRecord(link: nil, deleteHash: "unsaved-hash")
        let new = AvatarUploadRecord(link: "https://i.imgur.com/new.jpg", deleteHash: "new-hash")
        let foreign = AvatarUploadRecord(link: "https://i.imgur.com/foreign.jpg", deleteHash: "foreign-hash")
        for record in [old, unsaved, new] {
            AvatarUploadRecords.add(record, forIdentity: Self.identity, defaults: defaults)
        }
        AvatarUploadRecords.add(foreign, forIdentity: Self.otherIdentity, defaults: defaults)

        AvatarUploadRetirement.retire(identityId: Self.identity, keeping: new.link, client: client, defaults: defaults)

        let settled = expectation(description: "deletes settle")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { settled.fulfill() }
        wait(for: [settled], timeout: 1)
        let deleted = recorder.targets.compactMap { target -> String? in
            if case .delete(let hash) = target { return hash }
            return nil
        }
        XCTAssertEqual(Set(deleted), ["old-hash", "unsaved-hash"])
        XCTAssertEqual(AvatarUploadRecords.records(forIdentity: Self.identity, defaults: defaults), [new])
        XCTAssertEqual(AvatarUploadRecords.records(forIdentity: Self.otherIdentity, defaults: defaults), [foreign])
    }

    @MainActor
    func testRetirementKeepsARecordWhoseDeleteFailed() {
        let client = makeClient { _, _ in .networkResponse(500, Data()) }
        let old = AvatarUploadRecord(link: "https://i.imgur.com/old.jpg", deleteHash: "old-hash")
        AvatarUploadRecords.add(old, forIdentity: Self.identity, defaults: defaults)

        AvatarUploadRetirement.retire(identityId: Self.identity, keeping: "https://example.com/me.png",
                                      client: client, defaults: defaults)

        let settled = expectation(description: "deletes settle")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { settled.fulfill() }
        wait(for: [settled], timeout: 1)
        XCTAssertEqual(AvatarUploadRecords.records(forIdentity: Self.identity, defaults: defaults), [old])
    }

    func testCropURLReplacesAnEarlierCrop() {
        let url = URL(string: "https://example.com/me.png?v=2&dashpay-profile-pic-zoom=0.1,0.1,0.5,0.5")!
        let result = AvatarCropScreen.urlString(url, croppedTo: CGRect(x: 0.2, y: 0.3, width: 0.4, height: 0.5))
        let items = URLComponents(string: result)?.queryItems ?? []
        XCTAssertEqual(items.filter { $0.name == "dashpay-profile-pic-zoom" }.count, 1)
        XCTAssertEqual(items.first { $0.name == "v" }?.value, "2")
        XCTAssertEqual(items.first { $0.name == "dashpay-profile-pic-zoom" }?.value, "0.200000,0.300000,0.600000,0.800000")
    }

    func testCropURLGoesIntoTheQueryNotTheFragment() {
        let url = URL(string: "https://example.com/me.png#top")!
        let result = AvatarCropScreen.urlString(url, croppedTo: CGRect(x: 0, y: 0, width: 1, height: 1))
        let components = URLComponents(string: result)
        XCTAssertEqual(components?.fragment, "top")
        XCTAssertEqual(components?.queryItems?.first { $0.name == "dashpay-profile-pic-zoom" }?.value,
                       "0.000000,0.000000,1.000000,1.000000")
    }

    func testCancelBeforeRequestSuppressesCompletion() {
        let completion = expectation(description: "completion is suppressed")
        completion.isInverted = true
        let recorder = Recorder()
        let imageQueue = DispatchQueue(label: "avatar-test.suspended")
        imageQueue.suspend()
        let client = makeClient(recorder: recorder, imageQueue: imageQueue) { _, _ in
            .networkResponse(200, Self.successBody)
        }

        let task = client.upload(image: Self.image, deleteHash: nil) { _, _, _ in
            completion.fulfill()
        }
        task.cancel()
        imageQueue.resume()

        wait(for: [completion], timeout: 0.3)
        XCTAssertTrue(recorder.targets.isEmpty)
    }

    func testCancelDuringDeleteSuppressesUploadAndCompletion() {
        let deleteStarted = expectation(description: "delete starts")
        let completion = expectation(description: "completion is suppressed")
        completion.isInverted = true
        let recorder = Recorder()
        recorder.onRequest = { target in
            if case .delete = target { deleteStarted.fulfill() }
        }
        let client = makeClient(recorder: recorder, stub: .delayed(seconds: 1.0)) { target, _ in
            switch target {
            case .delete: return .networkResponse(204, Data())
            case .upload: return .networkResponse(200, Self.successBody)
            }
        }

        let task = client.upload(image: Self.image, deleteHash: "old-hash") { _, _, _ in
            completion.fulfill()
        }
        wait(for: [deleteStarted], timeout: 1)
        task.cancel()

        wait(for: [completion], timeout: 0.4)
        XCTAssertEqual(recorder.targets.filter(\.isDelete).count, 1)
        XCTAssertEqual(recorder.targets.filter(\.isUpload).count, 0)
    }

    func testCancelDuringUploadSuppressesLateStateMutation() {
        let uploadStarted = expectation(description: "upload starts")
        let completion = expectation(description: "completion is suppressed")
        completion.isInverted = true
        let recorder = Recorder()
        recorder.onRequest = { target in
            if case .upload = target { uploadStarted.fulfill() }
        }
        let client = makeClient(recorder: recorder, stub: .delayed(seconds: 1.0)) { _, _ in
            .networkResponse(200, Self.successBody)
        }

        let task = client.upload(image: Self.image, deleteHash: nil) { _, _, _ in
            completion.fulfill()
        }
        wait(for: [uploadStarted], timeout: 1)
        task.cancel()

        wait(for: [completion], timeout: 0.4)
        XCTAssertEqual(recorder.targets.filter(\.isUpload).count, 1)
    }

    @MainActor
    func testModelCancelDuringUploadPreventsLateStateMutation() {
        let uploadStarted = expectation(description: "model upload starts")
        let recorder = Recorder()
        recorder.onRequest = { target in
            if case .upload = target { uploadStarted.fulfill() }
        }
        let client = makeClient(recorder: recorder, stub: .delayed(seconds: 1.0)) { _, _ in
            .networkResponse(200, Self.successBody)
        }
        DWAvatarUploadClient.testingHTTPClient = client.httpClientForTesting

        let model = AvatarUploadModel(image: Self.image, identityId: Self.identity, defaults: defaults)
        wait(for: [uploadStarted], timeout: 1)
        model.cancel()

        let settled = expectation(description: "late callback window")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { settled.fulfill() }
        wait(for: [settled], timeout: 1)
        XCTAssertEqual(model.state, .loading)
        XCTAssertNil(model.resultURLString)
    }

    /// The debug request line names the endpoint case; the delete token in
    /// the request path never reaches it (AC-04).
    func testDebugRequestLineNamesTheEndpointCaseNotTheRequestPath() async throws {
        let token = "TOKEN-SENTINEL-9c1e"
        let provider = MoyaProvider<DWAvatarEndpoint>(
            endpointClosure: { target in
                Endpoint(
                    url: target.baseURL.appendingPathComponent(target.path).absoluteString,
                    sampleResponseClosure: { .networkResponse(400, Data()) },
                    method: target.method, task: target.task, httpHeaderFields: target.headers)
            },
            stubClosure: MoyaProvider.immediatelyStub)
        let client = HTTPClient<DWAvatarEndpoint>(provider: provider)
        let capture = CapturingLogger(marker: "HTTP 400")
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }

        try? await client.request(.delete(deleteHash: token))
        DDLog.flushLog()

        XCTAssertEqual(capture.texts.count, 1, "\(capture.texts)")
        XCTAssertTrue(capture.texts.first?.contains("HTTP 400 delete — 0 bytes") ?? false, "\(capture.texts)")
        XCTAssertFalse(capture.texts.joined().contains(token))
        XCTAssertFalse(capture.texts.joined().contains("/3/image/"))
    }

    /// A request the app cancelled is not a failure: info, in each form Moya reports it (before
    /// sending, in flight, by the session). Any other transport error stays a warning.
    func testCancelledRequestIsInfoAndAnyOtherTransportFailureAWarning() async {
        let capture = CapturingLogger(marker: "HTTPClient failure: ")
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }

        let errors: [Error] = [
            NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled),
            AFError.explicitlyCancelled,
            AFError.sessionTaskFailed(error: URLError(.cancelled)),
            NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut),
            AFError.sessionTaskFailed(error: URLError(.timedOut)),
        ]
        for error in errors {
            let provider = MoyaProvider<DWAvatarEndpoint>(
                endpointClosure: { target in
                    Endpoint(
                        url: target.baseURL.appendingPathComponent(target.path).absoluteString,
                        sampleResponseClosure: { .networkError(error as NSError) },
                        method: target.method, task: target.task, httpHeaderFields: target.headers)
                },
                stubClosure: MoyaProvider.immediatelyStub)
            try? await HTTPClient<DWAvatarEndpoint>(provider: provider).request(.delete(deleteHash: "x"))
        }
        DDLog.flushLog()

        XCTAssertEqual(capture.flags, [.info, .info, .info, .warning, .warning], "\(capture.texts)")
    }

    private func makeClient(
        recorder: Recorder = Recorder(),
        imageQueue: DispatchQueue = DispatchQueue(label: "avatar-test.image"),
        stub: Moya.StubBehavior = .immediate,
        response: @escaping (DWAvatarEndpoint, Int) -> Sample
    ) -> DWAvatarUploadClient {
        let endpointClosure: (DWAvatarEndpoint) -> Endpoint = { target in
            recorder.append(target)
            let requestIndex = recorder.targets.count - 1
            return Endpoint(
                url: target.baseURL.appendingPathComponent(target.path).absoluteString,
                sampleResponseClosure: { response(target, requestIndex) },
                method: target.method,
                task: target.task,
                httpHeaderFields: target.headers)
        }
        let provider = MoyaProvider<DWAvatarEndpoint>(
            endpointClosure: endpointClosure,
            stubClosure: { _ in stub })
        return DWAvatarUploadClient(
            httpClient: HTTPClient(provider: provider),
            imageQueue: imageQueue)
    }

    private static var image: UIImage {
        image(size: CGSize(width: 32, height: 32))
    }

    private static func image(size: CGSize) -> UIImage {
        UIGraphicsImageRenderer(size: size).image { context in
            UIColor.blue.setFill()
            context.cgContext.fill(CGRect(origin: .zero, size: size))
        }
    }

    private static let bodySentinel = "BODY-SENTINEL-7f3a"

    private static func sentinelBody(success: Bool) -> Data {
        Data(#"{"success":\#(success),"data":{"error":"\#(bodySentinel)"},"status":400}"#.utf8)
    }

    /// The AvatarUpload log lines one upload writes, after it completes.
    private func avatarUploadLines(
        deleteHash: String? = nil,
        response: @escaping (DWAvatarEndpoint, Int) -> Sample
    ) -> [String] {
        let capture = CapturingLogger(marker: "AvatarUpload:")
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }

        let expected = expectation(description: "upload finished")
        let client = makeClient(response: response)
        let task = client.upload(image: Self.image, deleteHash: deleteHash) { _, _, _ in
            expected.fulfill()
        }
        withExtendedLifetime(task) {
            wait(for: [expected], timeout: 2)
        }
        DDLog.flushLog()
        return capture.texts
    }

    private func assertStatusWithoutBody(
        _ lines: [String], status: Int, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertFalse(lines.isEmpty, "no AvatarUpload line was written", file: file, line: line)
        for text in lines {
            XCTAssertFalse(text.contains(Self.bodySentinel), text, file: file, line: line)
            XCTAssertTrue(text.contains("\(status)"), text, file: file, line: line)
        }
    }

    private static let successBody = Data(
        #"{"success":true,"data":{"link":"https://i.imgur.com/avatar.jpg","deletehash":"delete-me"}}"#.utf8)
}

private extension DWAvatarEndpoint {
    enum RequestKind: Equatable {
        case delete
        case upload
    }

    var requestKind: RequestKind {
        switch self {
        case .delete: return .delete
        case .upload: return .upload
        }
    }

    var isDelete: Bool {
        if case .delete = self { return true }
        return false
    }

    var isUpload: Bool {
        if case .upload = self { return true }
        return false
    }
}
