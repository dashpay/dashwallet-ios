//
//  Created by Dash Core Group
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

import Combine
import UIKit

#if DASHPAY

// MARK: - AvatarUploadModel

/// Uploads a cropped avatar to Imgur and records its delete hash for the
/// identity it is for. Nothing is deleted here: the replaced avatar, and an
/// upload that is never saved, are deleted by `AvatarUploadRetirement` once a
/// profile update with a new avatar succeeds.
@MainActor
final class AvatarUploadModel: ObservableObject {
    enum State: Equatable {
        case loading
        case error
        case success
    }

    let image: UIImage
    @Published private(set) var state: State = .loading
    @Published private(set) var resultURLString: String?
    /// The reason to show instead of the generic error, when there is one.
    @Published private(set) var failureMessage: String?
    @Published private(set) var failureIsRetryable = true

    private let identityId: Data?
    private let client: DWAvatarUploadClient
    private let defaults: UserDefaults
    private var operation: DWAvatarUploadCancelling?
    /// Bumped on every retry and cancel: a completion from an earlier
    /// attempt is dropped.
    private var generation = 0

    /// For the current DashPay identity.
    convenience init(image: UIImage) {
        self.init(image: image, identityId: DWCurrentUserIdentityInfo.shared.snapshotForReading.identityId)
    }

    init(image: UIImage,
         identityId: Data?,
         client: DWAvatarUploadClient = DWAvatarUploadClient(),
         defaults: UserDefaults = .standard) {
        self.image = image
        self.identityId = identityId
        self.client = client
        self.defaults = defaults
        retry()
    }

    func retry() {
        operation?.cancel()
        generation += 1
        let attempt = generation
        failureMessage = nil
        failureIsRetryable = true
        state = .loading

        // DWAvatarUploadClient calls back on the main queue. The result is
        // handled right there: a hop through another task would let a Cancel
        // in between drop a finished upload and its delete hash.
        operation = client.upload(image: image, deleteHash: nil) { [weak self] link, newDeleteHash, error in
            MainActor.assumeIsolated {
                self?.finish(attempt: attempt, link: link, deleteHash: newDeleteHash, error: error)
            }
        }
    }

    func cancel() {
        generation += 1
        operation?.cancel()
        operation = nil
    }

    private func finish(attempt: Int, link: String?, deleteHash: String?, error: NSError?) {
        guard attempt == generation else { return }
        operation = nil

        if let error {
            // Missing credentials, or a host that refused the action outright:
            // neither can succeed on a retry, so no retry is offered. Rate
            // limits, 5xx and transport errors stay retryable.
            let permanent = error.domain == DWAvatarUploadClient.errorDomain
                && [DWAvatarUploadClient.errorCodeNotConfigured, DWAvatarUploadClient.errorCodeRefused].contains(error.code)
            failureIsRetryable = !permanent
            failureMessage = permanent ? error.localizedDescription : nil
            state = .error
            return
        }

        // A success without a usable link is a failed upload, and Try again
        // is offered. Its delete hash is still recorded, so the image is
        // deleted with the other unsaved uploads.
        guard let link, let url = URL(string: link), url.scheme != nil, url.host?.isEmpty == false else {
            record(link: nil, deleteHash: deleteHash)
            failureIsRetryable = true
            failureMessage = nil
            state = .error
            return
        }

        record(link: link, deleteHash: deleteHash)
        resultURLString = link
        state = .success
    }

    private func record(link: String?, deleteHash: String?) {
        guard let deleteHash, !deleteHash.isEmpty else { return }
        guard let identityId else {
            // TODO(avatar-upload): an upload without an identity cannot be
            // tied to a profile, so it is never deleted. Edit Profile is only
            // reachable with an identity.
            return
        }
        AvatarUploadRecords.add(AvatarUploadRecord(link: link, deleteHash: deleteHash),
                                forIdentity: identityId, defaults: defaults)
    }
}

#endif
