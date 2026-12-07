//
//  UngroupedCountTests.swift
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
//

@testable import dashpay
import XCTest

/// Block heights and list counts that the Baseline built with the locale-less
/// `String(format:)` ("block #2123456") stay without thousands separators after the move to
/// `String(localized:)`, whose integer interpolation groups by locale ("2,123,456").
///
/// The route is the Baseline's own: `String(format: String(localized: "<Baseline key>", comment: …), args)`.
/// That keeps the Baseline key and renders the integers through `%d`/`%u` without grouping. The
/// zero-loss check formats both sides with `String(format:locale:)`, so it cannot see the route;
/// the source check below does. A new integer key in the Catalog fails until it is decided: ungrouped
/// through that route, or listed as one that may group.
final class UngroupedCountTests: XCTestCase {
    /// (file under DashWallet/Sources, the Baseline key at that site, read from `git show <Baseline commit>:<file>`, the Baseline commit being the merge-base with develop)
    /// of each `String(format:)` + integer site whose value can reach 1000: block and list heights,
    /// list counts, transaction input/output counts and indexes, address-pool counts, epoch day,
    /// contact requests, system status codes, pending asset-lock recoveries, Quick voting casts, special
    /// transaction types, and identity key ids (the Catalog key there, which the Baseline did not have).
    private let sites: [(file: String, key: String)] = [
        ("UI/Home/Syncing Views/Sync View/SyncView.swift", "header #%d of %d"),
        ("UI/Home/Syncing Views/Sync View/SyncView.swift", "masternode list #%d of %d"),
        ("UI/Home/Syncing Views/Sync View/SyncView.swift", "block #%d of %d"),
        ("UI/Home/Syncing Views/Alert/SyncingAlertView.swift", "block #%d of %d"),
        ("UI/Menu/Settings/About/DWAboutModel+MasternodeSync.swift", "Masternode list: %u of %u"),
        ("UI/Menu/Settings/About/DWAboutModel+MasternodeSync.swift", "Masternode list: synced at %u"),
        ("UI/Menu/Settings/About/DWAboutModel+MasternodeSync.swift", "Block #%d of %d"),
        ("UI/Menu/Tools/MasternodesScreen.swift", "Height %u"),
        ("UI/Menu/Tools/Tracked Masternodes/TrackedMasternodeDetailScreen.swift", "Height %u"),
        ("UI/Menu/SyncInfo/SwiftDashSDKSPVStatusScreen.swift",
         "Confirming saves birth height %u and clears this network's chain data at the next app launch, "
             + "re-downloading it and rescanning filters from that height. Fully close and relaunch the app to start; "
             + "the in-app Restart button does not apply this reset."),
        ("UI/Menu/SyncInfo/SwiftDashSDKSPVStatusScreen.swift", "Rescan started from height %u \u{2014} watch the Filters row."),
        ("UI/Menu/SyncInfo/SwiftDashSDKSPVStatusScreen.swift",
         "Resync armed from height %u. Fully close the app, then launch it again to start. The in-app Restart button does not apply this reset."),
        ("UI/Tx/Details/RawTransactionView.swift", "Inputs (%d)"),
        ("UI/Tx/Details/RawTransactionView.swift", "Outputs (%d)"),
        ("UI/Tx/Details/RawTransactionView.swift", "Input %d"),
        ("UI/Tx/Details/RawTransactionView.swift", "Input %d \u{2014} outpoint"),
        ("UI/Tx/Details/RawTransactionView.swift", "Output %d"),
        ("Models/Transactions/Model/RawTransactionInspector.swift", "Credit output %d"),
        ("UI/Menu/Security/Wallets/WalletAccountDetailScreen.swift", "%@ Addresses (%d)"),
        ("UI/Home/Views/Shortcuts/NodesShortcutIcon.swift", "Nodes, epoch day %d, %@ blocks proposed this epoch"),
        ("UI/DashPay/Contacts/SwiftUI/ContactsScreen.swift", "Contact Requests (%d)"),
        ("Models/DashConnect/PlatformDashConnectDataSource.swift", "Failed to generate secure random bytes for DashConnect (%d)."),
        ("Infrastructure/SwiftDashSDK/AssetLockRecoveryService.swift", "%d still in progress"),
        ("UI/Menu/SyncInfo/SwiftDashSDKSPVStatusScreen.swift", "Finishing %1$d of %2$d\u{2026}"),
        ("UI/DashPay/Voting/VotingViewModel.swift", "Quick voting\u{2026} %1$d of %2$d done"),
        ("Models/Transactions/Model/RawTransactionInspector.swift", "Unknown special type %d"),
        ("UI/Menu/Security/Wallets/IdentitiesScreen.swift", "Key #%d"),
    ]

    /// In-use Catalog keys with an integer placeholder that may show grouped digits ("1,234"): a
    /// count, an amount, a duration or a percentage, never a block height, an index or a status code.
    /// A key that renders such an integer goes into `sites` instead.
    private let mayGroup: Set<String> = [
        "%1$d of %2$d masternodes cancelled their vote on %3$@.",
        "%1$d of %2$d masternodes voted to approve %3$@.",
        "%1$d of %2$d masternodes voted to block %3$@.",
        "%@ notes",
        "%d ATM(s) in %@",
        "%d merchant(s) in %@",
        "%d used",
        "%ld used",
        "%ld/%ld Characters",
        "%lld already spent",
        "%lld attempt(s) left before your wallet is disabled",
        "%lld attempt(s) remaining",
        "%lld bytes",
        "%lld change",
        "%lld could not be reached",
        "%lld days",
        "%lld finished",
        "%lld key(s)",
        "%lld masternodes that vote with this key are registered to a wallet in this app and were not added. "
            + "Their voting key cannot be added separately.",
        "%lld receive",
        "%lld requests",
        "%lld sec",
        "%lld second(s)",
        "%lld syncs",
        "%lld total",
        "%lld transaction(s)",
        "%lld transfers added to your Shielded balance",
        "%lld usernames",
        "%lld usernames are skipped",
        "%lld UTXOs",
        "%lld votes",
        "%lld votes will be cast",
        "%lld waiting for the network",
        "%lld words",
        "%llu credits",
        "Added %lld of %lld masternodes that vote with this key. Enter the key again to add the rest.",
        "All %lld nodes",
        "Between %ld and %ld characters",
        "Confirm (%lld%@)",
        "Could not refresh %lld identities",
        "Dropped %lld unconfirmed transaction(s) — rescanning filters, watch the Filters row.",
        "Dropped %lld unconfirmed transaction(s), but the filter rescan couldn't start — run Rescan Filters above.",
        "Dropped %lld unconfirmed transaction(s), but the wallet stopped and the filter rescan never ran. "
            + "Restart the wallet (reopen the app, or Sync Now in Platform sync), then run Rescan Filters above.",
        "Found %lld new identities",
        "Image URL can't be longer than %ld characters.",
        "Maximum %lld characters",
        "Merchant has only %lld cards available",
        "Not every key was turned off: %lld still on your identity. The connection stays listed; disconnect "
            + "it again to turn them off.",
        "Platform Addresses (%lld)",
        "Send to (1 of %ld)",
        "Some keys on your identity (%lld) may belong to another app of the same developer, so this wallet "
            + "left them on. Each one shows on its own row in Connections; disconnect it there if you no longer "
            + "need it.",
        "SPV: %@ (%lld%%)",
        "The final amount you receive may differ from this estimate by up to %lld%% due to price slippage.",
        "The other %lld votes were not cast.",
        "The shared privacy pool is still growing (%lld of %lld deposits). Try again once it reaches the minimum.",
        "The sign-in may still land: some temporary keys (%lld) may not be placed yet. Disconnect again to "
            + "be sure they are turned off.",
        "This also turned off keys on your identity that this wallet has no record of giving (%lld), such as "
            + "keys given on another device or DashPay profile keys.",
        "This payment goes to %ld addresses.",
        "This wallet could not tell yet which app holds some keys on your identity (%lld), so it left them "
            + "on. Open Connections again later to check them.",
        "Use at most %lld digits after the decimal point",
        "Vote for all approves %d usernames",
        "Vote for all approves the linked request for %d usernames",
        "Voting ends in %lld days",
        "Write down these %lld words in order and keep them somewhere safe. They are the ONLY way to recover "
            + "this wallet. Anyone with them can spend your funds.",
        "Your device time is %@ by %lld seconds. You cannot use CoinJoin due to this difference.\n\nThe time "
            + "settings on your device needs to be changed to “Set time automatically” to use CoinJoin.",
        "Your device time is off by %lld minutes. You probably cannot send or receive Dash due to this "
            + "problem.\n\nYou should check and if necessary correct your date, time and timezone settings.",
    ]

    /// Every in-use Catalog key with an integer placeholder is decided: either it is a `sites` key
    /// (rendered ungrouped) or it is in `mayGroup`. A new `String(localized: "Height \(height)")`
    /// adds the key "Height %lld" to the Catalog in the Debug build and fails here until someone
    /// decides it.
    func testEveryIntegerKeyInTheCatalogIsDecided() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("DashWallet/Localizable.xcstrings"))
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: [String: Any]])
        let integer = try NSRegularExpression(pattern: "%(?:[0-9]+\\$)?(?:hh|h|ll|l|q|z|t|j)?[diuoxX]")
        let integerSpecifier = try NSRegularExpression(pattern: "^(?:hh|h|ll|l|q|z|t|j)?[diuoxX]$")

        func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
            regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        }

        /// The format specifiers of the English plural substitutions ("%#@count@" with "lld").
        func substitutionSpecifiers(_ entry: [String: Any]) -> [String] {
            let localizations = entry["localizations"] as? [String: Any]
            let english = localizations?["en"] as? [String: Any]
            let substitutions = english?["substitutions"] as? [String: [String: Any]] ?? [:]
            return substitutions.values.compactMap { $0["formatSpecifier"] as? String }
        }

        let decided = Set(sites.map(\.key)).union(mayGroup)
        var integerKeys = Set<String>()
        for (key, entry) in strings where entry["extractionState"] as? String != "stale" {
            let placeholders = key.replacingOccurrences(of: "%%", with: "")
            if matches(integer, placeholders) || substitutionSpecifiers(entry).contains(where: { matches(integerSpecifier, $0) }) {
                integerKeys.insert(key)
            }
        }

        for key in integerKeys.subtracting(decided).sorted() {
            XCTFail("\(key.prefix(60)): an integer the Catalog would group by locale. Add it to mayGroup, or render it "
                + "ungrouped with String(format: String(localized: \"<key with %d>\"), n) and add it to sites")
        }
        for key in mayGroup.subtracting(integerKeys).sorted() {
            XCTFail("\(key.prefix(60)): in mayGroup but no in-use Catalog key with an integer; remove it")
        }
    }

    /// Every site looks its Baseline key up as `String(format: String(localized: "<key>"`: the literal
    /// is the key whole, so it holds no `\(` interpolation.
    func testEverySiteKeepsItsBaselineKeyInsideStringFormat() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("DashWallet/Sources")
        let formatLookup = try NSRegularExpression(pattern: #"String\(\s*format:\s*String\(\s*localized:\s*\z"#)
        for site in sites {
            let source = try String(contentsOf: root.appendingPathComponent(site.file), encoding: .utf8)
            let found = SwiftStringLiterals.literals(in: source).contains { literal in
                guard literal.text == site.key else { return false }
                let before = literal.before
                return formatLookup.firstMatch(in: before, range: NSRange(before.startIndex..., in: before)) != nil
            }
            XCTAssertTrue(found, "\(site.file): no String(format: String(localized: \"\(site.key.prefix(40))…\"")
        }
    }

    /// No lookup of a `sites` key goes through interpolation: a new `String(localized: "Height \(height)")`
    /// with a `UInt32` height extracts as the existing key "Height %u", so the Catalog check above
    /// cannot see it, and it would read "Height 2,123,456". `Text`, `Label`, `Button`, `Section`,
    /// `.navigationTitle` and other SwiftUI initializers look a literal up the same way, so every
    /// interpolated literal of a `sites` key fails, whatever takes it, in any literal form (one line,
    /// `"""`, continued lines, an interpolation over several lines). Exempt is only a literal that is
    /// a plain `String`, which no lookup groups: after `verbatim:`, before `as String`, or passed to a
    /// function of `plainStringParameters`. A raw `#"…\(…)"#` interpolates nothing and passes.
    func testNoSiteKeyIsLookedUpByInterpolation() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("DashWallet/Sources")
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" } ?? []
        let sources = try files.map { ($0.lastPathComponent, SwiftStringLiterals.literals(in: try String(contentsOf: $0, encoding: .utf8))) }
        // "%%" is a "%" of the text; any other placeholder stands where an interpolation put it.
        let placeholder = try NSRegularExpression(pattern: "%%|%(?:hh|h|ll|l|q|z|t|j)?[diuoxX@]")
        // Functions whose parameter is a `String`, so a literal passed to them is never looked up.
        let plainStringParameters = ["storageExplorerPage"]
        let plainBefore = try NSRegularExpression(
            pattern: #"(?:verbatim:|\b(?:"# + plainStringParameters.joined(separator: "|") + #")\()\s*\z"#)
        let plainAfter = try NSRegularExpression(pattern: #"^\s*as\s+String\b"#)

        /// The segments of a literal whose interpolations extract as `key`.
        func interpolatedSegments(_ key: String) -> [SwiftStringLiteral.Segment] {
            var segments: [SwiftStringLiteral.Segment] = []
            var chunk = ""
            var rest = key.startIndex
            for match in placeholder.matches(in: key, range: NSRange(key.startIndex..., in: key)) {
                guard let range = Range(match.range, in: key) else { continue }
                chunk += key[rest ..< range.lowerBound]
                rest = range.upperBound
                if key[range] == "%%" {
                    chunk += "%"
                } else {
                    if !chunk.isEmpty { segments.append(.text(chunk)) }
                    chunk = ""
                    segments.append(.interpolation)
                }
            }
            chunk += key[rest...]
            if !chunk.isEmpty { segments.append(.text(chunk)) }
            return segments
        }

        // Interpolation never yields a positional "%1$d", so only keys without one can be reached this way.
        for key in Set(sites.map(\.key)) where !key.contains("$") {
            let interpolated = interpolatedSegments(key)
            for (file, literals) in sources {
                let found = literals.contains { literal in
                    guard literal.segments == interpolated else { return false }
                    let before = literal.before, after = literal.after
                    return plainBefore.firstMatch(in: before, range: NSRange(before.startIndex..., in: before)) == nil
                        && plainAfter.firstMatch(in: after, range: NSRange(after.startIndex..., in: after)) == nil
                }
                XCTAssertFalse(found, "\(file): \"\(key.prefix(40))\" through interpolation groups its digits; use "
                    + "String(format: String(localized: \"\(key.prefix(40))\"), n), or Text(verbatim:) for text never translated")
            }
        }
    }

    /// App code renders its integers ungrouped: an interpolated `\(day)` or `\(status)` would read
    /// "1,234" or "-25,300" in a grouping locale such as the host's en_US.
    func testAppSitesRenderIntegersWithoutSeparators() {
        let label = NodesShortcutIcon.accessibilityLabel(day: 1234, blocks: 5, health: .healthy)
        XCTAssertTrue(label.contains("1234"), label)

        let message = DashConnectPlatformError.randomGenerationFailed(-25300).errorDescription ?? ""
        XCTAssertTrue(message.contains("(-25300)"), message)
    }
}
