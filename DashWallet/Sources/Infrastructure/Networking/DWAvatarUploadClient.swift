//
//  DWAvatarUploadClient.swift
//  DashWallet
//
//  App-owned Imgur transport used by the legacy Objective-C avatar UI.
//


import Foundation
import Moya
import UIKit

private let logger = AppLogger(category: "avatar-upload-client")

/// Imgur anonymous-upload credentials.
///
/// Read from a bundled `Imgur-Info.plist`, mirroring how `SwapKitConstants` and
/// `Coinbase+Constants` read theirs: drop the (git-ignored) plist next to the
/// others and add it to the dashwallet/dashpay targets. Absent credentials mean
/// avatar upload is unavailable in this build — `DWAvatarUploadClient` fails the
/// request up front instead of letting Imgur reject an invalid Client-ID and
/// presenting it to the user as a retryable network error.
enum DWAvatarUploadConfiguration {
    /// Only the Client-ID is read. Imgur's anonymous upload endpoint
    /// authenticates with `Authorization: Client-ID <id>`; the client SECRET
    /// belongs to the OAuth flows we do not use, and must never be put on a
    /// request from the app.
    static var clientID: String { testingClientID ?? bundledClientID }

    /// Unit tests run inside a host app that ships no `Imgur-Info.plist`; this lets them
    /// exercise the configured path. Never set outside tests.
    static var testingClientID: String?

    private static let bundledClientID: String = {
        guard let path = Bundle.main.path(forResource: "Imgur-Info", ofType: "plist"),
              let dict = NSDictionary(contentsOfFile: path) as? [String: AnyObject],
              let clientID = dict["IMGUR_CLIENT_ID"] as? String
        else { return "" }
        return clientID
    }()

    static var isConfigured: Bool { !clientID.isEmpty }
}

enum DWAvatarEndpoint: TargetType {
    case delete(deleteHash: String)
    case upload(imageData: Data)

    var baseURL: URL {
        URL(string: "https://api.imgur.com")!
    }

    var path: String {
        switch self {
        case .delete(let deleteHash):
            return "/3/image/\(deleteHash)"
        case .upload:
            return "/3/upload"
        }
    }

    var method: Moya.Method {
        switch self {
        case .delete:
            return .delete
        case .upload:
            return .post
        }
    }

    var task: Moya.Task {
        switch self {
        case .delete:
            return .requestPlain
        case .upload(let imageData):
            return .uploadMultipart([
                MultipartFormData(
                    provider: .data(imageData),
                    name: "image",
                    fileName: "image.jpg",
                    mimeType: "image/jpeg")
            ])
        }
    }

    var headers: [String: String]? {
        ["Authorization": "Client-ID \(DWAvatarUploadConfiguration.clientID)"]
    }
}

@objc(DWAvatarUploadCancelling)
protocol DWAvatarUploadCancelling: AnyObject {
    func cancel()
}

private final class DWAvatarUploadTask: NSObject, DWAvatarUploadCancelling {
    private let lock = NSLock()
    private var cancelled = false
    private var currentRequest: Cancellable?
    private var requestGeneration: UInt = 0

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func beginRequest() -> UInt? {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return nil }
        requestGeneration &+= 1
        return requestGeneration
    }

    func replaceCurrentRequest(with request: Cancellable, generation: UInt) {
        lock.lock()
        let isCurrent = generation == requestGeneration
        if isCurrent && !cancelled {
            currentRequest = request
        }
        let shouldCancel = cancelled
        lock.unlock()

        if shouldCancel {
            request.cancel()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let request = currentRequest
        lock.unlock()
        request?.cancel()
    }
}

@objc(DWAvatarUploadClient)
final class DWAvatarUploadClient: NSObject {
    typealias UploadCompletion = (String?, String?, NSError?) -> Void

    @objc static let errorDomain = "DWAvatarUploadClient"
    /// This build ships no Imgur credentials, so no amount of retrying can make
    /// the upload succeed. The UI uses this to offer an exit instead of a
    /// "Try again" that is guaranteed to fail.
    @objc static let errorCodeNotConfigured = 2

    /// Imgur accepted the request and refused the action — a 4xx that is not a
    /// rate limit, e.g. `{"error":"These actions are forbidden."}` when the
    /// registered application is not authorised for anonymous uploads. The
    /// wallet cannot fix this from the device, so the UI must not invite a
    /// retry; only a rate limit (429) is worth trying again.
    @objc static let errorCodeRefused = 3

    // Internal test seam used by AvatarUploadModel tests. Production callers
    // always get the normal HTTPClient and image queue.
    static var testingHTTPClient: HTTPClient<DWAvatarEndpoint>?
    static var testingImageQueue: DispatchQueue?

    private static let deleteAttemptCount = 4
    private let httpClient: HTTPClient<DWAvatarEndpoint>
    private let imageQueue: DispatchQueue

    var httpClientForTesting: HTTPClient<DWAvatarEndpoint> {
        httpClient
    }

    override convenience init() {
        if let testingHTTPClient = Self.testingHTTPClient {
            self.init(
                httpClient: testingHTTPClient,
                imageQueue: Self.testingImageQueue
                    ?? DispatchQueue(label: "org.dashfoundation.dash.avatar-upload.test-image"))
        } else {
            self.init(httpClient: HTTPClient<DWAvatarEndpoint>())
        }
    }

    init(httpClient: HTTPClient<DWAvatarEndpoint>,
         imageQueue: DispatchQueue = DispatchQueue(label: "org.dashfoundation.dash.avatar-upload.image", qos: .userInitiated)) {
        self.httpClient = httpClient
        self.imageQueue = imageQueue
        super.init()
    }

    @objc(uploadImage:deleteHash:completion:)
    func upload(
        image: UIImage,
        deleteHash: String?,
        completion: @escaping UploadCompletion
    ) -> DWAvatarUploadCancelling {
        let task = DWAvatarUploadTask()

        guard DWAvatarUploadConfiguration.isConfigured else {
            logger.error("AvatarUpload: no Imgur CLIENT_ID in this build — upload refused up front")
            finish(
                task: task,
                link: nil,
                deleteHash: nil,
                error: Self.error(
                    String(
                        localized: "Picture upload is not available in this build.",
                        comment: "Avatar upload has no configured credentials"),
                    code: Self.errorCodeNotConfigured),
                completion: completion)
            return task
        }

        let startUpload = { [weak self, weak task] in
            guard let self, let task, !task.isCancelled else { return }
            self.prepareAndUpload(image: image, task: task, completion: completion)
        }

        if let deleteHash, !deleteHash.isEmpty {
            deletePreviousImage(
                deleteHash: deleteHash,
                attemptsRemaining: Self.deleteAttemptCount,
                task: task,
                completion: { _ in startUpload() })
        } else {
            startUpload()
        }

        return task
    }

    /// Deletes an image this install uploaded. `completion` runs on the main
    /// queue: `true` once Imgur confirmed the delete, `false` after the last
    /// failed attempt.
    func delete(deleteHash: String, completion: @escaping (Bool) -> Void) {
        guard DWAvatarUploadConfiguration.isConfigured, !deleteHash.isEmpty else {
            DispatchQueue.main.async { completion(false) }
            return
        }
        // The request callbacks hold the client and the task weakly; this
        // completion keeps both alive until the delete is settled.
        let task = DWAvatarUploadTask()
        deletePreviousImage(
            deleteHash: deleteHash,
            attemptsRemaining: Self.deleteAttemptCount,
            task: task,
            completion: { deleted in
                withExtendedLifetime((self, task)) {}
                DispatchQueue.main.async { completion(deleted) }
            })
    }

    private func deletePreviousImage(
        deleteHash: String,
        attemptsRemaining: Int,
        task: DWAvatarUploadTask,
        completion: @escaping (_ deleted: Bool) -> Void
    ) {
        guard let requestGeneration = task.beginRequest() else { return }

        let request = httpClient.request(.delete(deleteHash: deleteHash)) { [weak self, weak task] result in
            guard let self, let task, !task.isCancelled else { return }

            switch result {
            case .success:
                completion(true)
            case .failure(let error):
                // Logged separately from the upload: the delete runs first and
                // retries four times, so without its own tag a stale delete
                // hash is indistinguishable from a failing upload in the log.
                logger.warning(
                    "AvatarUpload: DELETE /3/image failed (\(attemptsRemaining) attempt(s) left) — \(Self.failureDetail(error), privacy: .public)")
                if attemptsRemaining > 1 {
                    self.deletePreviousImage(
                        deleteHash: deleteHash,
                        attemptsRemaining: attemptsRemaining - 1,
                        task: task,
                        completion: completion)
                } else {
                    // Avatar replacement has always been best-effort: a failed
                    // delete must not prevent the new image from uploading.
                    completion(false)
                }
            }
        }
        task.replaceCurrentRequest(with: request, generation: requestGeneration)
    }

    private func prepareAndUpload(
        image: UIImage,
        task: DWAvatarUploadTask,
        completion: @escaping UploadCompletion
    ) {
        imageQueue.async { [weak self, weak task] in
            guard let self, let task, !task.isCancelled else { return }

            let maxImageSide: CGFloat = 600
            let resultImage: UIImage
            if image.size.width > maxImageSide || image.size.height > maxImageSide {
                resultImage = image.dw_resize(
                    CGSize(width: maxImageSide, height: maxImageSide),
                    with: .high)
            } else {
                resultImage = image
            }

            guard let imageData = resultImage.jpegData(compressionQuality: 0.5) else {
                self.finish(
                    task: task,
                    link: nil,
                    deleteHash: nil,
                    error: Self.error("Unable to encode avatar image"),
                    completion: completion)
                return
            }

            guard let requestGeneration = task.beginRequest() else { return }
            let request = self.httpClient.request(.upload(imageData: imageData)) { [weak self, weak task] result in
                guard let self, let task, !task.isCancelled else { return }

                switch result {
                case .success(let response):
                    do {
                        let object = try JSONSerialization.jsonObject(with: response.data)
                        guard let json = object as? [String: Any],
                              (json["success"] as? NSNumber)?.boolValue == true
                        else {
                            // The status code tells a bad Client-ID from a rate limit
                            // or a rejected image. Imgur's error string is not logged:
                            // it can quote request values. Neither reaches the UI.
                            logger.error("AvatarUpload: Imgur rejected the upload — status \(response.statusCode)")
                            throw Self.error("Imgur rejected the avatar upload")
                        }
                        let data = json["data"] as? [String: Any]
                        self.finish(
                            task: task,
                            link: data?["link"] as? String,
                            deleteHash: data?["deletehash"] as? String,
                            error: nil,
                            completion: completion)
                    } catch {
                        self.finish(
                            task: task,
                            link: nil,
                            deleteHash: nil,
                            error: error as NSError,
                            completion: completion)
                    }
                case .failure(let error):
                    logger.error("AvatarUpload: POST /3/upload failed — \(Self.failureDetail(error), privacy: .public)")
                    self.finish(
                        task: task,
                        link: nil,
                        deleteHash: nil,
                        error: Self.uploadError(from: error),
                        completion: completion)
                }
            }
            task.replaceCurrentRequest(with: request, generation: requestGeneration)
        }
    }

    private func finish(
        task: DWAvatarUploadTask,
        link: String?,
        deleteHash: String?,
        error: NSError?,
        completion: @escaping UploadCompletion
    ) {
        DispatchQueue.main.async {
            guard !task.isCancelled else { return }
            completion(link, deleteHash, error)
        }
    }

    /// A failed request as it may be exported: the HTTP status of a non-2xx
    /// (`.statusCode(response)`), then the error's type and code. Imgur's
    /// response body is never written: it can quote the request's values.
    private static func failureDetail(_ error: Error) -> String {
        if let clientError = error as? HTTPClientError,
           case .statusCode(let response) = clientError {
            return "status \(response.statusCode), \(AppLogMessage.errorSummary(error))"
        }
        return AppLogMessage.errorSummary(error)
    }

    /// Classify a failed upload. A 4xx other than 429 is Imgur declining the
    /// action itself — the app's API authorisation, not anything the device can
    /// change — so it is reported as non-retryable. A 429 is a rate limit and a
    /// 5xx is transient: both stay retryable, as does anything without a status.
    private static func uploadError(from error: Error) -> NSError {
        guard let clientError = error as? HTTPClientError,
              case .statusCode(let response) = clientError,
              (400..<500).contains(response.statusCode),
              response.statusCode != 429
        else {
            return error as NSError
        }
        return self.error(
            String(
                localized: "Imgur refused the upload, so picture upload is unavailable right now.",
                comment: "Avatar upload rejected by the image host"),
            code: errorCodeRefused)
    }

    private static func error(_ description: String, code: Int = 1) -> NSError {
        NSError(
            domain: errorDomain,
            code: code,
            userInfo: [NSLocalizedDescriptionKey: description])
    }
}

// MARK: - AvatarUploadRecords

/// One image this install uploaded to Imgur, with the hash that deletes it.
/// `link` is `nil` when Imgur's answer had no usable link.
struct AvatarUploadRecord: Codable, Equatable {
    let link: String?
    let deleteHash: String
}

/// The delete hashes of uploaded avatars, kept per DashPay identity, so an
/// image is deleted only on behalf of the profile it was uploaded for.
///
/// An upload is only recorded here. The images are deleted by
/// `AvatarUploadRetirement`, after a profile update that set a new avatar
/// succeeded: the replaced picture and any upload that was never saved.
enum AvatarUploadRecords {
    static let defaultsKey = "ImgurAvatarUploads"

    static func key(forIdentity identityId: Data) -> String {
        identityId.map { String(format: "%02x", $0) }.joined()
    }

    static func records(forIdentity identityId: Data, defaults: UserDefaults = .standard) -> [AvatarUploadRecord] {
        all(defaults)[key(forIdentity: identityId)] ?? []
    }

    static func add(_ record: AvatarUploadRecord, forIdentity identityId: Data, defaults: UserDefaults = .standard) {
        var all = all(defaults)
        let key = key(forIdentity: identityId)
        all[key, default: []].removeAll { $0.deleteHash == record.deleteHash }
        all[key, default: []].append(record)
        save(all, defaults)
    }

    static func remove(deleteHash: String, forIdentity identityId: Data, defaults: UserDefaults = .standard) {
        var all = all(defaults)
        let key = key(forIdentity: identityId)
        all[key]?.removeAll { $0.deleteHash == deleteHash }
        if all[key]?.isEmpty == true { all[key] = nil }
        save(all, defaults)
    }

    private static func all(_ defaults: UserDefaults) -> [String: [AvatarUploadRecord]] {
        guard let data = defaults.data(forKey: defaultsKey),
              let all = try? JSONDecoder().decode([String: [AvatarUploadRecord]].self, from: data) else {
            return [:]
        }
        return all
    }

    private static func save(_ all: [String: [AvatarUploadRecord]], _ defaults: UserDefaults) {
        if all.isEmpty {
            defaults.removeObject(forKey: defaultsKey)
        } else if let data = try? JSONEncoder().encode(all) {
            defaults.set(data, forKey: defaultsKey)
        }
    }
}

// MARK: - AvatarUploadRetirement

/// Deletes an identity's uploaded avatars that its profile no longer shows.
@MainActor
enum AvatarUploadRetirement {
    /// Call after a profile update that set `publishedLink` as the avatar
    /// succeeded. Every other image recorded for the identity is deleted; a
    /// record is dropped once Imgur confirms, so a failed delete is tried
    /// again after the next such update.
    static func retire(identityId: Data,
                       keeping publishedLink: String?,
                       client: DWAvatarUploadClient = DWAvatarUploadClient(),
                       defaults: UserDefaults = .standard) {
        let stale = AvatarUploadRecords.records(forIdentity: identityId, defaults: defaults)
            .filter { $0.link == nil || $0.link != publishedLink }
        for record in stale {
            client.delete(deleteHash: record.deleteHash) { deleted in
                guard deleted else { return }
                AvatarUploadRecords.remove(deleteHash: record.deleteHash, forIdentity: identityId, defaults: defaults)
            }
        }
    }
}
