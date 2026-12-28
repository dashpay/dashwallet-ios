//
//  Created by Roman Chornyi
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
import SwiftDashSDK

/// Builds the Shielded prover's Halo 2 proving key ahead of the first Shielded spend of the session, which otherwise
/// spends about 30 s of CPU building it inside the send. `ExternalSendFlow` starts it when it opens with Shielded
/// money; app launch does not, the build being CPU-heavy.
///
/// One shared instance (`shared`): the key is process-global on the Rust side, so one build serves every flow. The SDK
/// starts the build on its own blocking pool and returns at once, so the app cannot see it end: it asks once per
/// session (another request while the build runs would only park a second thread on the same build).
@MainActor
final class ShieldedProverWarmUp {
    static let shared = ShieldedProverWarmUp()

    private let isHostReady: @MainActor () -> Bool
    private let shieldedCredits: @MainActor () -> UInt64?
    private let isProverReady: @MainActor () -> Bool
    private let build: @MainActor () async -> Void
    private let log: (String) -> Void
    /// The build was asked for in this session.
    private var requested = false

    init(
        isHostReady: @escaping @MainActor () -> Bool = { SwiftDashSDKHost.shared.wallet != nil },
        shieldedCredits: @escaping @MainActor () -> UInt64? = {
            PlatformAddressSyncCoordinator.shared.shieldedBalanceState.credits
        },
        isProverReady: @escaping @MainActor () -> Bool = { PlatformWalletManager.isShieldedProverReady },
        build: @escaping @MainActor () async -> Void = { await PlatformWalletManager.warmUpShieldedProver() },
        log: @escaping (String) -> Void = { DWLogger.log($0) }
    ) {
        self.isHostReady = isHostReady
        self.shieldedCredits = shieldedCredits
        self.isProverReady = isProverReady
        self.build = build
        self.log = log
    }

    /// Asks for the build while Shielded holds money (the Shielded source can pay every destination), unless the SDK
    /// host has no wallet yet, the key is built, or it was already asked for in this session. It never waits for the
    /// build. Returns the request, which ends once the SDK took it, not when the key is built.
    /// `paysShielded`: the send's destination is a Shielded address, whose Core to Shielded transfer proves an Orchard
    /// output too, whatever Shielded holds.
    @discardableResult
    func startIfNeeded(paysShielded: Bool = false) -> Task<Void, Never>? {
        let holdsShielded = (shieldedCredits() ?? 0) > 0
        guard !requested, isHostReady(), paysShielded || holdsShielded, !isProverReady() else {
            return nil
        }
        requested = true
        log("Shielded prover warm-up: requested")
        return Task { [build] in await build() }
    }
}
