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

import Foundation
import SwiftData
import SwiftDashSDK

/// The explanation of the current wallet's charged Shielded registration failure.
///
/// `refresh()` reads the record of one (network, wallet) scope (none once the wallet owns a
/// username or contends for one in a vote, which drops it), fixes the returned amount from the
/// fallback address's balance the first time it is seen, and builds the text from the figures as
/// they are now. No record in scope means no text.
@MainActor
final class ShieldedChargedFailureExplanationModel: ObservableObject {
    private typealias Policy = PlatformPaymentIdentityFundingPolicy

    private let store: ShieldedChargedFailureStore
    private let networkRawValue: Int
    private let walletIdHex: String?
    /// nil when the Platform balance read failed — unknown, never an empty wallet.
    private let candidates: () -> [Policy.Candidate]?
    private let nextReceive: () -> Policy.Candidate?
    private let fundingDuffs: (_ isContested: Bool) -> UInt64
    /// What the Platform address paying the retry's fee must keep.
    private let feeReserveCredits: () -> UInt64
    private let holdsName: () -> Bool
    private let boundScope: () -> BoundScope?

    /// nil when there is no record in scope.
    @Published private(set) var text: (block1: String, block2: String?)?
    /// A record exists and the returned amount is not fixed yet.
    @Published private(set) var needsBalanceUpdates = false
    /// A record exists in scope, whatever its figures.
    @Published private(set) var hasRecord = false
    /// The name of the registration the record is about; nil without a record.
    @Published private(set) var username: String?

    init(
        store: ShieldedChargedFailureStore,
        networkRawValue: Int,
        walletIdHex: String?,
        candidates: @escaping () -> [PlatformPaymentIdentityFundingPolicy.Candidate]?,
        nextReceive: @escaping () -> PlatformPaymentIdentityFundingPolicy.Candidate?,
        fundingDuffs: @escaping (_ isContested: Bool) -> UInt64,
        feeReserveCredits: @escaping () -> UInt64 = { PlatformPaymentIdentityFundingPolicy.feeHeadroomCredits },
        holdsName: @escaping () -> Bool,
        boundScope: @escaping () -> BoundScope?
    ) {
        self.store = store
        self.networkRawValue = networkRawValue
        self.walletIdHex = walletIdHex
        self.candidates = candidates
        self.nextReceive = nextReceive
        self.fundingDuffs = fundingDuffs
        self.feeReserveCredits = feeReserveCredits
        self.holdsName = holdsName
        self.boundScope = boundScope
    }

    /// A (network, wallet) scope in the record's key form.
    struct BoundScope: Equatable {
        let networkRawValue: Int
        let walletIdHex: String
    }

    /// The wallet and network the SDK host is bound to now. Its identity and Platform balances
    /// are what the live reads return, which during a wallet switch can belong to another
    /// wallet than the one selected; nil while none is bound.
    static func currentBoundScope() -> BoundScope? {
        guard let walletId = SwiftDashSDKHost.shared.wallet?.walletId,
              let network = SwiftDashSDKHost.shared.runningNetwork else { return nil }
        return BoundScope(
            networkRawValue: WalletEnvironment.networkKind(for: network).rawValue,
            walletIdHex: walletId.hexEncodedString())
    }

    /// The model of the active network and wallet, reading the live Platform balances.
    static func forCurrentScope() -> ShieldedChargedFailureExplanationModel {
        ShieldedChargedFailureExplanationModel(
            store: ShieldedChargedFailureStore(),
            networkRawValue: WalletEnvironment.networkKind.rawValue,
            walletIdHex: WalletEnvironment.activeWalletIdHex as String?,
            candidates: { try? Policy.currentCandidates() },
            nextReceive: {
                // The derived row carries the bech32m address only; its type and hash come from the
                // same decoder the funding code uses. Its balance is read from the persisted rows.
                guard let address = PlatformAddressSyncCoordinator.shared.derivedAddresses.nextReceiveAddress,
                      let parsed = PlatformAddressSyncCoordinator.parsePlatformRecipient(bech32m: address.address),
                      let candidates = try? Policy.currentCandidates()
                else { return nil }
                let balance = candidates.first {
                    $0.addressType == parsed.ffiAddressType && $0.hash == parsed.hash
                }?.balance ?? 0
                return Policy.Candidate(addressType: parsed.ffiAddressType, hash: parsed.hash, balance: balance)
            },
            fundingDuffs: {
                ContestedUsernameFee.shared.amounts.newIdentityFundingDuffs(isContested: $0, fromShielded: false)
            },
            feeReserveCredits: { NewIdentityFeeReserve.shared.credits },
            holdsName: { ShieldedChargedFailureStore.activeWalletHoldsName() },
            boundScope: currentBoundScope)
    }

    func refresh() {
        // The live reads (the identity's username, the Platform balances) are this scope's only
        // while the host is bound to it; otherwise none of them is applied to its record.
        let isBound = walletIdHex.map { boundScope() == BoundScope(networkRawValue: networkRawValue, walletIdHex: $0) }
            ?? false
        guard var record = store.liveRecord(
            networkRawValue: networkRawValue, walletIdHex: walletIdHex, holdsName: isBound && holdsName())
        else {
            text = nil
            needsBalanceUpdates = false
            hasRecord = false
            username = nil
            return
        }
        hasRecord = true
        username = record.username
        let current = isBound ? candidates() : nil

        if record.returnedDuffs == nil, let current, let snapshotCredits = record.snapshotCredits {
            let fallbackCredits = current.first {
                Data([$0.addressType]) + $0.hash == record.fallbackAddress
            }?.balance ?? 0
            if let returned = Policy.returnedDuffs(
                snapshotCredits: snapshotCredits,
                currentCredits: fallbackCredits,
                exitDenominationDuffs: record.exitDenominationDuffs) {
                store.fixReturnedAmount(returned, networkRawValue: networkRawValue, walletIdHex: walletIdHex)
                // Re-read: the form may have fixed another value first, and the first wins.
                record = store.record(networkRawValue: networkRawValue, walletIdHex: walletIdHex) ?? record
            }
        }

        // Without a baseline no balance can fix the amount, so none is waited for.
        needsBalanceUpdates = record.returnedDuffs == nil && record.snapshotCredits != nil
        guard let returned = record.returnedDuffs else {
            text = ShieldedChargedFailureExplanation.text(returnedDuffs: nil, retry: nil)
            return
        }
        // Unknown until the next receive address is derived again, e.g. right after a relaunch,
        // and while the balance cannot be read.
        var retry: ShieldedChargedFailureExplanation.Retry?
        if let current, let next = nextReceive() {
            retry = .init(
                platformBalanceDuffs: current.reduce(0) { $0 + $1.balance } / Policy.creditsPerDuff,
                amountToAddDuffs: Policy.amountToAddDuffs(
                    candidates: current, nextReceive: next, fundingDuffs: fundingDuffs(record.isContested),
                    feeReserveCredits: feeReserveCredits()))
        }
        text = ShieldedChargedFailureExplanation.text(returnedDuffs: returned, retry: retry)
    }
}
