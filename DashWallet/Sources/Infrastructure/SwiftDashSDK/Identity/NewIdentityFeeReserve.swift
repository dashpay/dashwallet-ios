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

import Combine
import Foundation
import SwiftDashSDK

/// What the Platform address paying the fee must keep when a new identity is
/// funded from Platform addresses, for the screens that say whether the
/// Platform balance is enough. The registration itself does not read it: the
/// SDK selects the addresses and leaves them the fee of the keys it registers.
///
/// With classical keys the policy's `feeHeadroomCredits` covers the fee.
/// Post-quantum keys (protocol version 16 on) cost several times more to
/// store. The SDK states no fee for an address-funded registration, so the
/// figure there is its minimum for a Core lock funding the same keys: the
/// same cost per key, within about 0.0001 DASH of the fee the SDK leaves.
///
/// Until the network answered, and while a read fails, the classical figure
/// applies. A balance between the two is then offered and refused by the SDK
/// before anything is sent.
///
/// One shared instance because the create-username form and the explanation of
/// a charged Shielded failure must state the same figure; the read is injected
/// so tests run without an SDK.
@MainActor
final class NewIdentityFeeReserve: ObservableObject {
    /// The running network's scope and a read of the SDK's funding minimum for
    /// a new identity there, `nil` where it registers classical keys.
    typealias Source = (scope: String, postQuantumMinimumCredits: () async throws -> UInt64?)

    static let shared = NewIdentityFeeReserve()

    private static let logger = AppLogger(category: "new-identity-fee-reserve")

    /// Per network, so a switch never shows another network's figure.
    @Published private var known: [String: UInt64] = [:]
    private let source: @MainActor () -> Source?

    init(source: @escaping @MainActor () -> Source? = {
        guard let wallet = SwiftDashSDKHost.shared.wallet,
              let network = SwiftDashSDKHost.shared.runningNetwork else { return nil }
        return (network.persistenceScope, {
            guard try await !wallet.newIdentityTakesClassicalDashPayKeys() else { return nil }
            return try await wallet.newIdentityFundingMinimumCredits(includeDashPayKeys: false)
        })
    }) {
        self.source = source
    }

    /// The reserve on the running network, in credits.
    var credits: UInt64 {
        source().flatMap { known[$0.scope] } ?? PlatformPaymentIdentityFundingPolicy.feeHeadroomCredits
    }

    /// Asks the network which keys a new identity registers now. Keeps the
    /// last figure when the read fails; does nothing while no wallet runs.
    func refresh() async {
        guard let (scope, read) = source() else { return }
        do {
            let headroom = PlatformPaymentIdentityFundingPolicy.feeHeadroomCredits
            let reserve = max(try await read() ?? headroom, headroom)
            if known[scope] != reserve { known[scope] = reserve }
        } catch {
            Self.logger.warning("fee reserve read failed for \(scope, privacy: .public): \(error)")
        }
    }
}
