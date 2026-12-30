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

private let kKeychainUserAccessKey = "coinbaseUserAccessKey"
private let kStoredUserCoderKey = "kStoredUserCoderKey"

// MARK: - CBUserManager

class CBUserManager {
    /// Set while the keychain still holds a user whose removal it refused.
    private static let removalPendingKey = "coinbaseUserRemovalPending"

    private let write: (Data?) -> Bool

    init(write: @escaping (Data?) -> Bool = CBUserManager.writeToKeychain) {
        self.write = write
    }

    private static func writeToKeychain(_ data: Data?) -> Bool {
        KeychainStore.set(data: data,
                          account: kKeychainUserAccessKey,
                          accessibility: .afterFirstUnlockThisDeviceOnly)
    }

    var storedUser: CBUser? {
        if UserDefaults.standard.bool(forKey: Self.removalPendingKey) {
            removeUser()
            return nil
        }

        guard let data = KeychainStore.data(account: kKeychainUserAccessKey),
              !data.isEmpty else {
            return nil
        }

        let decoder = JSONDecoder()
        return try? decoder.decode(CBUser.self, from: data)
    }

    @discardableResult
    func removeUser() -> Bool {
        let removed = write(nil)
        if removed {
            UserDefaults.standard.removeObject(forKey: Self.removalPendingKey)
        } else {
            UserDefaults.standard.set(true, forKey: Self.removalPendingKey)
        }
        return removed
    }

    @discardableResult
    func store(user: CBUser) -> Bool {
        let encoder = JSONEncoder()
        let data = try? encoder.encode(user)

        let stored = write(data)
        if stored, data != nil {
            UserDefaults.standard.removeObject(forKey: Self.removalPendingKey)
        }
        return stored
    }
}
