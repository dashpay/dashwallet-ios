//  
//  Created by Andrei Ashikhmin
//  Copyright © 2023 Dash Core Group. All rights reserved.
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

private let kCoinJoinMixDashShown = "coinJoinMixDashShownKey"
private let kJoinDashPayInfoShown = "joinDashPayInfoShownKey"
private let kRequestedUsernameId = "requestedUsernameIdKey"
private let kAlreadyPaid = "alreadyPaidForUsernameKey"
private let kJoinDashPayDismissed = "joinDashPayDismissed"
private let kInFlightRegistrationUsername = "inFlightRegistrationUsername"
private let kLostContestUsername = "lostContestUsername"
private let kLostContestWasBlocked = "lostContestWasBlocked"
private let kCompletedTileUsername = "usernameRegistrationCompletedTile"
private let kFailedCompanion = "failedCompanionUsernameRecord"

/// Keeps the Upgrade-to-DashPay banner dismissal attached to the wallet and
/// network where the user made that choice. A global flag leaks between
/// Mainnet and Testnet; an in-memory scalar also serves stale state after a
/// network round-trip.
enum JoinDashPayDismissalScope {
    static func storageKey(networkRawValue: Int, walletIdHex: String?) -> String {
        scopedKey(kJoinDashPayDismissed, networkRawValue: networkRawValue, walletIdHex: walletIdHex)
    }

    /// The same wallet + network scoping, for the other username-registration
    /// flags that must not leak across a network switch.
    static func scopedKey(_ base: String, networkRawValue: Int, walletIdHex: String?) -> String {
        let walletScope = walletIdHex.flatMap { $0.isEmpty ? nil : $0 } ?? "unbound"
        return "\(scopePrefix(base))\(networkRawValue).\(walletScope)"
    }

    /// What every scoped key of `base` starts with, whatever its network and
    /// wallet.
    static func scopePrefix(_ base: String) -> String {
        "\(base).v2."
    }
}

// MARK: - UsernamePrefs

class UsernamePrefs {
    public static let shared: UsernamePrefs = .init()
    
    private var _mixDashShown: Bool? = nil
    var mixDashShown: Bool {
        get { _mixDashShown ?? UserDefaults.standard.bool(forKey: kCoinJoinMixDashShown) }
        set(value) {
            _mixDashShown = value
            UserDefaults.standard.set(value, forKey: kCoinJoinMixDashShown)
        }
    }
    
    private var _joinDashPayInfoShown: Bool? = nil
    var joinDashPayInfoShown: Bool {
        get { _joinDashPayInfoShown ?? UserDefaults.standard.bool(forKey: kJoinDashPayInfoShown) }
        set(value) {
            _joinDashPayInfoShown = value
            UserDefaults.standard.set(value, forKey: kJoinDashPayInfoShown)
        }
    }
    
    private var _requestedUsernameId: String? = nil
    var requestedUsernameId: String? {
        get { _requestedUsernameId ?? UserDefaults.standard.string(forKey: kRequestedUsernameId) }
        set(value) {
            _requestedUsernameId = value
            UserDefaults.standard.set(value, forKey: kRequestedUsernameId)
        }
    }
    
    private var _alreadyPaid: Bool? = nil
    var alreadyPaid: Bool {
        get { _alreadyPaid ?? UserDefaults.standard.bool(forKey: kAlreadyPaid) }
        set(value) {
            _alreadyPaid = value
            UserDefaults.standard.set(value, forKey: kAlreadyPaid)
        }
    }
    
    var joinDashPayDismissed: Bool {
        get { UserDefaults.standard.bool(forKey: joinDashPayDismissedKey) }
        set(value) {
            UserDefaults.standard.set(value, forKey: joinDashPayDismissedKey)
        }
    }

    private var joinDashPayDismissedKey: String {
        JoinDashPayDismissalScope.storageKey(
            networkRawValue: WalletEnvironment.networkKind.rawValue,
            walletIdHex: WalletEnvironment.activeWalletIdHex as String?)
    }

    /// The label of a registration that was handed off to the Home tile and has
    /// not reached a terminal state yet.
    ///
    /// The SDK persists the *money* side of a Core-funded attempt (the
    /// asset-lock recovery row, the identity row) but nothing persists the
    /// label once the SwiftUI form is used — `submitUsernameRequest` goes
    /// straight to the bridge, and the `DWGlobalOptions` mirror is written only
    /// on completion. Without this record, an app killed mid-registration comes
    /// back showing the "Upgrade to DashPay" call to action to a user whose
    /// funds may already be spent, which is indistinguishable from never having
    /// tried.
    var inFlightRegistrationUsername: String? {
        get { UserDefaults.standard.string(forKey: inFlightRegistrationUsernameKey) }
        set(value) {
            if let value, !value.isEmpty {
                UserDefaults.standard.set(value, forKey: inFlightRegistrationUsernameKey)
            } else {
                UserDefaults.standard.removeObject(forKey: inFlightRegistrationUsernameKey)
            }
        }
    }

    /// Drops the in-flight record when it is `label`'s — the request reached
    /// an outcome that is reported from its own record (a contest won or
    /// lost). A record for any other name stays: it is another request's.
    func retireInFlightRegistration(matching label: String) {
        guard let inFlight = inFlightRegistrationUsername,
              DWContestedNameStatusService.labelsMatch(inFlight, label) else { return }
        inFlightRegistrationUsername = nil
    }

    private var inFlightRegistrationUsernameKey: String {
        scoped(kInFlightRegistrationUsername)
    }

    /// The username whose registration finished and whose success tile the user
    /// has not acted on yet. Cleared when they open the profile from it or
    /// dismiss it.
    ///
    /// A name rather than an acknowledged flag because the bridge drops
    /// `currentUsername` once the registration is done: with only a flag, the
    /// next status notification would have nothing to rebuild the success tile
    /// from and would wipe it before the user ever saw it. Presence here is
    /// also what distinguishes "just registered" from "registered long ago" —
    /// the latter has no record, so no tile.
    var completedTileUsername: String? {
        get { UserDefaults.standard.string(forKey: completedTileUsernameKey) }
        set(value) {
            if let value, !value.isEmpty {
                UserDefaults.standard.set(value, forKey: completedTileUsernameKey)
            } else {
                UserDefaults.standard.removeObject(forKey: completedTileUsernameKey)
            }
        }
    }

    /// The contested name this wallet asked for and did NOT get — its vote
    /// ended in someone else's favour or in a lock. Which of the two is in
    /// `lostContestWasBlocked`.
    ///
    /// Kept for the same reason as `completedTileUsername`: when the bookmark
    /// is cleared the row has nothing left to report from, and the loss went
    /// straight back to "Join DashPay — request your username" as if the
    /// request had never happened. Cleared when the user acts on the row
    /// (retry) or dismisses it.
    var lostContestUsername: String? {
        get { UserDefaults.standard.string(forKey: lostContestUsernameKey) }
        set(value) {
            if let value, !value.isEmpty {
                UserDefaults.standard.set(value, forKey: lostContestUsernameKey)
            } else {
                UserDefaults.standard.removeObject(forKey: lostContestUsernameKey)
            }
        }
    }

    /// `true` when `lostContestUsername` was locked by the network rather
    /// than won by another identity.
    ///
    /// The two outcomes are not interchangeable advice: a locked name is
    /// gone for everyone and asking for it again achieves nothing, while a
    /// name given to someone else is simply taken. Written together with
    /// `lostContestUsername` and cleared with it.
    var lostContestWasBlocked: Bool {
        get { UserDefaults.standard.bool(forKey: lostContestWasBlockedKey) }
        set(value) {
            if value {
                UserDefaults.standard.set(true, forKey: lostContestWasBlockedKey)
            } else {
                UserDefaults.standard.removeObject(forKey: lostContestWasBlockedKey)
            }
        }
    }

    private var lostContestWasBlockedKey: String {
        scoped(kLostContestWasBlocked)
    }

    private var lostContestUsernameKey: String {
        scoped(kLostContestUsername)
    }

    private var completedTileUsernameKey: String {
        scoped(kCompletedTileUsername)
    }

    // MARK: - Instant (companion) username failure

    /// The instant username that failed to register next to a contested
    /// request, the contested label it was asked for with, and why.
    ///
    /// The contested request still goes in when its companion fails, and the
    /// form hands the outcome to the status row before it is known, so this
    /// record is what lets Request details tell the user and offer a retry.
    /// Scoped to the wallet and network like the other registration records;
    /// cleared once a request for another name is written to Platform, when
    /// the instant name itself registers, when the contest resolves, or when
    /// Request details finds the name owned. `reason` is the raw error, worded
    /// when shown; `refusalCode` is the network's code when the error had one.
    struct FailedCompanion: Equatable, Codable {
        let username: String
        let contestedLabel: String
        let reason: String
        var refusalCode: UInt32?
    }

    /// One scoped key holding the whole record, so it is written and cleared
    /// as a unit.
    var failedCompanion: FailedCompanion? {
        get {
            guard let data = UserDefaults.standard.data(forKey: scoped(kFailedCompanion)) else { return nil }
            return try? JSONDecoder().decode(FailedCompanion.self, from: data)
        }
        set(value) {
            if let value, let data = try? JSONEncoder().encode(value) {
                UserDefaults.standard.set(data, forKey: scoped(kFailedCompanion))
            } else {
                UserDefaults.standard.removeObject(forKey: scoped(kFailedCompanion))
            }
        }
    }

    /// Clears the record when it belongs to the request for `contestedLabel`.
    func clearFailedCompanion(forContestedLabel contestedLabel: String) {
        if let failed = failedCompanion,
           DWContestedNameStatusService.labelsMatch(failed.contestedLabel, contestedLabel) {
            failedCompanion = nil
        }
    }

    /// Clears the record when `username` belongs to another request — neither
    /// the instant name it reports (its retry) nor the contested name it was
    /// asked with (that request driven again). A request for anything else
    /// retires it.
    func clearFailedCompanion(unlessUsername username: String) {
        if let failed = failedCompanion,
           !DWContestedNameStatusService.labelsMatch(failed.username, username),
           !DWContestedNameStatusService.labelsMatch(failed.contestedLabel, username) {
            failedCompanion = nil
        }
    }

    /// Clears the record when it is for the instant name `username`.
    func clearFailedCompanion(forUsername username: String) {
        if let failed = failedCompanion,
           DWContestedNameStatusService.labelsMatch(failed.username, username) {
            failedCompanion = nil
        }
    }

    // MARK: - Wallet deletion

    /// The registration reports kept per wallet and network: the in-flight
    /// and completed records, a lost or blocked contest, a failed instant
    /// name. `scoped(_:)` asserts that its key is listed here, so a new
    /// record added without its cleanup trips in a debug build.
    static let registrationRecordKeys = [
        kInFlightRegistrationUsername,
        kCompletedTileUsername,
        kLostContestUsername,
        kLostContestWasBlocked,
        kFailedCompanion,
        ShieldedChargedFailureStore.baseKey,
    ]

    /// Drops `walletIdHex`'s registration reports, and its form drafts, on
    /// every network. A wallet id is derived from the phrase, so re-importing
    /// a removed wallet finds the same keys — and the row reads these reports
    /// ahead of the current contest and ownership state. Addressed by id, not
    /// through the current-selection getters: the wallet being removed need
    /// not be the active one.
    static func clearRegistrationRecords(walletIdHex: String, defaults: UserDefaults = .standard) {
        // An empty id would address the "unbound" scope, which is no wallet's.
        guard !walletIdHex.isEmpty else { return }
        for network in WalletEnvironment.NetworkKind.allCases {
            for base in registrationRecordKeys {
                defaults.removeObject(forKey: JoinDashPayDismissalScope.scopedKey(
                    base, networkRawValue: network.rawValue, walletIdHex: walletIdHex))
            }
        }
        UsernameRegistrationDraftStore(defaults: defaults).clearAll(walletIdHex: walletIdHex)
    }

    /// Drops every wallet's registration reports and form drafts, for the
    /// full wipe.
    static func clearAllRegistrationRecords(defaults: UserDefaults = .standard) {
        let prefixes = registrationRecordKeys.map(JoinDashPayDismissalScope.scopePrefix)
            + [UsernameRegistrationDraftStore.keyPrefix]
        for key in defaults.dictionaryRepresentation().keys
        where prefixes.contains(where: { key.hasPrefix($0) }) {
            defaults.removeObject(forKey: key)
        }
    }

    private func scoped(_ base: String) -> String {
        assert(Self.registrationRecordKeys.contains(base), "\(base) is not cleared on wallet deletion")
        return JoinDashPayDismissalScope.scopedKey(
            base,
            networkRawValue: WalletEnvironment.networkKind.rawValue,
            walletIdHex: WalletEnvironment.activeWalletIdHex as String?)
    }
}
