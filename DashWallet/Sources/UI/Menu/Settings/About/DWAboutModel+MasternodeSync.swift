//
//  Created by Bartosz Rozwarski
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

// Co-located @objc extension (pattern: DWPreviewSeedPhraseModel+Mnemonic.swift)
// so the ObjC About model can render SwiftDashSDK sync state.
extension DWAboutModel {
    /// The masternode-list line of the About tech-info status, sourced from
    /// SwiftDashSDK's SPV sync progress. Replaces the DashSync
    /// "Quorums validated x/y" row, which read a masternode list that no
    /// longer syncs post-M6 (it rendered 0/0 on fresh installs).
    @objc(masternodeListSyncLine)
    func masternodeListSyncLine() -> String {
        guard let masternodes = SwiftDashSDKSPVCoordinator.shared.syncProgress.masternodes else {
            return String(localized: "Masternode list: not synced", comment: "Settings › About › technical info: line shown while the list of masternodes has not been synced.")
        }
        if masternodes.targetHeight > masternodes.currentHeight {
            return String(format: String(localized: "Masternode list: %u of %u",
                comment: "About › tech info: masternode list sync. First %u = block height reached, second %u = target."), masternodes.currentHeight, masternodes.targetHeight)
        }
        return String(format: String(localized: "Masternode list: synced at %u",
            comment: "Settings › About › technical info: line when the masternode list is synced. %u = the block height it is synced at."), masternodes.currentHeight)
    }

    /// The block line of the About tech-info status, sourced from SwiftDashSDK
    /// SPV state. Replaces the DashSync `lastSyncBlockHeight`/
    /// `estimatedBlockHeight` read, frozen post-M6.
    @objc(blockSyncLine)
    func blockSyncLine() -> String {
        let spv = SwiftDashSDKSPVCoordinator.shared
        return String(format: String(localized: "Block #%d of %d",
            comment: "Settings › About › tech info: block sync. First %d = the wallet's block height, second %d = the network's block height."), spv.tipHeight, spv.bestPeerHeight)
    }

    /// The SPV connection line of the About tech-info status. Replaces the
    /// DashSync "Connected peers" + "Download peer" rows — those read
    /// `DSPeerManager`, dead post-M6 (0 / nil), and the SDK exposes no peer
    /// count or identity, so the honest diagnostic is its sync state.
    @objc(spvConnectionLine)
    func spvConnectionLine() -> String {
        let spv = SwiftDashSDKSPVCoordinator.shared
        let stateName: String
        switch spv.state {
        case .idle: stateName = String(localized: "idle", comment: "About screen tech info: SPV state")
        case .waitingForConnections: stateName = String(localized: "connecting", comment: "About screen tech info: SPV state")
        case .syncing: stateName = String(localized: "syncing", comment: "About screen tech info: SPV state")
        // dash-spv's steady state when fully synced is waitForEvents
        // (`.synced` is a transient window) — render both as synced.
        case .synced, .waitForEvents: stateName = String(localized: "synced", comment: "About screen tech info: SPV state")
        case .error: stateName = String(localized: "error", comment: "About screen tech info: SPV state")
        case .unknown: stateName = String(localized: "unknown", comment: "About screen tech info: SPV state")
        }
        return String(localized: "SPV: \(stateName) (\(Int((spv.progress * 100).rounded()))%)",
            comment: "Settings › About: technical line with the sync state, e.g. SPV: syncing (87%). SPV: keep it. %@ = the state (e.g. syncing), %lld = the progress in percent.")
    }
}
