//
//  ShieldedActivityHistory.swift
//  DashWallet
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
//  Shielded operations in the home transaction history. The SDK's
//  shielded persister writes one `PersistentShieldedActivity` row per
//  operation (live-recorded on execution, or scan-derived on restore);
//  this file projects those rows into immutable list items that the
//  home history interleaves with the Core transaction rows, plus the
//  detail sheet a tapped row opens.
//
//  Kinds whose Core leg is already a history row are not projected twice:
//  ShieldFromAssetLock is always omitted because its Core asset-lock spend
//  renders via `Transaction.isShieldedTransfer`, and so is the Received row a
//  restore makes of the same transfer. A Pending or Confirmed internal
//  Withdrawal is shown as Pending until its Core receipt appears, then
//  matched by destination, amount, and time and replaced by that receipt.
//

import Foundation
import SwiftData
import SwiftDashSDK
import SwiftUI
import DashUIKit

// MARK: - List item

/// Immutable projection of one `PersistentShieldedActivity` row,
/// captured at reload time so the list never holds live `@Model`
/// references (same contract as the `Transaction` snapshot wrapper).
struct ShieldedActivityItem: Identifiable {

    enum Kind: Int {
        case shield = 0              // platform transparent → shielded
        case shieldFromAssetLock = 1 // Core L1 → shielded (Core leg shown instead)
        case received = 2
        case sent = 3
        case unshield = 4            // shielded → platform transparent
        case withdrawal = 5          // shielded → Core L1 (Core leg shown instead)
        case identityCreate = 6
        case shieldedSpend = 7       // restore-path residual
        case shieldFromIdentity = 8  // identity credits → shielded
        case identityTopUp = 9       // shielded → identity credits
        case privateDocumentCreate = 13 // a private document, paid from shielded
        case privateContactRequest = 14 // a private contact request or answer, paid from shielded
        /// A kind this app has no name for. No row the SDK stores carries it.
        case unknown = -1
        /// The user's own move from the identity's private balance to the
        /// Shielded balance. The SDK stores it as `sent`; `ShieldedOwnMovePairing` tells it.
        case moveToShielded = -2

        /// The kinds that pay the network's fee and nothing else: the row's
        /// amount is that fee.
        var paysOnlyFee: Bool { self == .privateDocumentCreate || self == .privateContactRequest }
    }

    enum Direction: Int {
        case incoming = 0
        case outgoing = 1
        case selfTransfer = 2
    }

    enum Status: Int {
        case pending = 0
        case confirmed = 1
        case failed = 2
        case unknown = 3
    }

    let entryId: Data
    let accountIndex: UInt32
    /// The commitments of the row's notes.
    let noteCommitments: Set<Data>
    let kind: Kind
    let direction: Direction
    let status: Status
    /// Principal in duffs (the store keeps credits; 1000 credits = 1 duff).
    /// `nil` when the wallet does not know it: a restore finds a spend's
    /// change on chain, not what the spend paid.
    let amountDuffs: UInt64?
    /// The fee the entry recorded, if any, rounded up to a whole duff as the
    /// confirmation shows it.
    let feeDuffs: UInt64?
    let blockHeight: UInt64?
    /// Sort/grouping key. `Date.distantPast` when `hasKnownDate == false`
    /// so unknown-age entries sink to the oldest end of the history —
    /// only ever rendered through the `hasKnownDate` gate.
    let date: Date
    /// False for SDK rows with `createdAtMs == 0` — the sentinel the
    /// scan-derived (restored) entries carry because chain data holds no
    /// per-note block time and the scan clock must not masquerade as
    /// one. Render the date as unknown, never as the epoch.
    let hasKnownDate: Bool
    /// Chain-order key: the smallest commitment-tree position among the
    /// entry's own received notes. Tree positions are exact append-only
    /// chain order, so this sequences the unknown-date restored entries
    /// (whose `date` is all `.distantPast`) identically on every device.
    /// Nil on live-recorded entries (which order by their real date) and
    /// on rows persisted before the SDK carried the field.
    let minNotePosition: UInt64?
    /// Decoded UTF-8 text memo, when the 36-byte Dash memo is kind-1 text.
    let memoText: String?
    /// The created or topped-up identity's id (hex).
    let identityIdHex: String?
    /// Decoded destination, when the entry's counterparty names one:
    /// the Base58Check Core address for a withdrawal, the bech32m
    /// Platform address for an unshield, and the base58 identity id for an
    /// identity top-up or a private contact request. Nil for other kinds and
    /// for undecodable counterparties.
    let destinationAddress: String?
    /// True when the destination is NOT one of the active wallet's own
    /// addresses — the operation is money leaving the wallet, not an
    /// internal move. Set at fetch time (the ownership lookup needs the
    /// store). Withdrawals and unshields can both be internal or external.
    let isExternalDestination: Bool
    /// True for the temporary Shielded → Transparent row shown after the
    /// shielded spend is recorded but before its matching Core receipt is
    /// persisted. The row is replaced by the real Core transaction once it
    /// arrives, so the history never has a silent post-spend gap.
    let isAwaitingTransparentReceipt: Bool

    var id: String {
        Self.id(entryId: entryId, accountIndex: accountIndex)
    }

    /// The id a row projects to, for callers that need it without building
    /// the item (`persistedShieldedActivityIds`).
    static func id(entryId: Data, accountIndex: UInt32) -> String {
        "shielded-" + entryId.map { String(format: "%02x", $0) }.joined() + "-\(accountIndex)"
    }

    /// The amount the SDK recorded for `row`, or `nil` when it knows none: it
    /// stores zero then. For a spend it could not tell from a transfer to the
    /// wallet itself it stores the sum of the wallet's own notes, which is no
    /// spent amount either. A kind this app does not know has no amount: a
    /// token's is counted in the token's own unit, not in credits.
    static func recordedAmountCredits(of row: PersistentShieldedActivity) -> UInt64? {
        guard row.amount > 0, let kind = Kind(rawValue: row.kindTag), kind != .unknown,
              kind != .shieldedSpend || row.direction != Direction.selfTransfer.rawValue
        else { return nil }
        return row.amount
    }

    /// `amountCreditsOverride` takes precedence over the recorded amount; with
    /// neither, the amount is unknown.
    ///
    /// Projects the current persisted status. Only Pending and Confirmed entries
    /// can be shown as awaiting a Core receipt; Failed and Unknown remain explicit.
    init(
        row: PersistentShieldedActivity,
        kindOverride: Kind? = nil,
        amountCreditsOverride: UInt64? = nil,
        destinationAddress: String? = nil,
        isExternalDestination: Bool = false,
        isAwaitingTransparentReceipt: Bool = false
    ) {
        self.destinationAddress = destinationAddress
        self.isExternalDestination = isExternalDestination
        let storedStatus = Status(rawValue: row.status) ?? .unknown
        let awaitingReceipt = isAwaitingTransparentReceipt && (storedStatus == .pending || storedStatus == .confirmed)
        self.isAwaitingTransparentReceipt = awaitingReceipt
        let effectiveKind = kindOverride ?? Kind(rawValue: row.kindTag) ?? .unknown
        entryId = row.entryId
        accountIndex = row.accountIndex
        noteCommitments = SwiftDashSDKWalletSource.noteCmxs(of: row)
        kind = effectiveKind
        direction = effectiveKind == .moveToShielded
            ? .selfTransfer : Direction(rawValue: row.direction) ?? .selfTransfer
        status = awaitingReceipt ? .pending : storedStatus
        amountDuffs = (amountCreditsOverride ?? Self.recordedAmountCredits(of: row)).map { $0 / 1000 }
        // The fee is the whole amount of these kinds, so it is not listed again.
        feeDuffs = row.hasFee && !effectiveKind.paysOnlyFee ? PlatformWithdrawalAmountPolicy.minimumDuffs(row.fee) : nil
        // A row that keeps a note position was found by a sync: its height only
        // bounds the payment's block from above, so it is not shown as one.
        blockHeight = row.hasBlockHeight && !row.hasMinNotePosition ? row.blockHeight : nil
        hasKnownDate = row.createdAtMs > 0
        date = hasKnownDate
            ? Date(timeIntervalSince1970: Double(row.createdAtMs) / 1000.0)
            : .distantPast
        minNotePosition = row.hasMinNotePosition ? row.minNotePosition : nil
        memoText = Self.decodeTextMemo(row.memo)
        identityIdHex = [.identityCreate, .identityTopUp].contains(effectiveKind) && row.identityId.count == 32
            ? row.identityId.map { String(format: "%02x", $0) }.joined()
            : nil
    }

    // MARK: Display

    /// Whether the payment came to the private balance of the user's identity,
    /// which is not the Shielded balance (account 0, the only other one the app has).
    var isIdentityReceipt: Bool {
        kind == .received && accountIndex != ShieldedOwnMovePairing.shieldedAccount
    }

    var title: String {
        if isAwaitingTransparentReceipt || (kind == .withdrawal && !isExternalDestination) {
            return String(localized: "Internal Transfer", comment: "Transaction within the wallet, transfer of own funds")
        }
        switch kind {
        case .shield, .shieldFromAssetLock:
            return String(
                localized: "Shielded (activity type)", defaultValue: "Shielded",
                comment: "Shielded activity: the title of a row whose funds moved into the private shielded balance")
        case .received:
            return String(localized: "Received",
                comment: "Home › Shielded activity: title of a row for funds that came into the private Shielded balance. Adjective, past tense: money that was received.")
        case .sent:
            return String(localized: "Sent", comment: "Transaction list, filters and Apple Watch: type of a transaction that sent Dash from this wallet. Past participle.")
        case .unshield, .withdrawal:
            return isExternalDestination
                ? String(localized: "Sent", comment: "Transaction list, filters and Apple Watch: type of a transaction that sent Dash from this wallet. Past participle.")
                : String(localized: "Unshielded", comment: "Shielded activity: funds moved out of the private shielded balance")
        case .moveToShielded:
            return String(localized: "Moved to Shielded",
                comment: "Home › history row title: the user's own move from the Identity Shielded balance to the Shielded balance. Past participle, not a command.")
        case .identityCreate:
            return String(localized: "Identity registration", comment: "Asset lock funding a DashPay identity registration")
        case .shieldedSpend:
            return String(localized: "Shielded Spend", comment: "Shielded activity: a spend restored from on-chain data whose exact type is unknown")
        case .privateDocumentCreate:
            return String(
                localized: "Private document",
                comment: "Shielded activity: title of a row for a fee paid to store a private document on Dash Platform. A noun.")
        case .privateContactRequest:
            return String(
                localized: "Private contact request",
                comment: "Shielded activity: title of a row for the fee of a private DashPay contact request, or of the answer to one. A noun.")
        case .unknown:
            return String(
                localized: "Shielded activity",
                comment: "Shielded activity: title of a row for an operation of the private Shielded balance that this version of the app has no name for. A noun.")
        case .shieldFromIdentity, .identityTopUp:
            return isExternalDestination
                ? String(localized: "Sent", comment: "")
                : String(localized: "Internal Transfer",
                         comment: "Transaction within the wallet, transfer of own funds")
        }
    }

    /// Route/context pill under the time — mirrors the Core internal-
    /// transfer rows' "Transparent → Shielded" wording. The memo wins
    /// when present (it's the sender's message, strictly more useful).
    var detailsText: String? {
        if let memoText { return memoText }
        switch kind {
        case .shield, .shieldFromAssetLock:
            return String(localized: "Platform → Shielded", comment: "Transfer of own funds from the Platform balance into the private shielded balance")
        case .unshield, .withdrawal, .sent, .shieldFromIdentity, .identityTopUp:
            if isExternalDestination {
                // External destination: show where the money went,
                // shortened to row-pill size (the detail sheet carries
                // the full address).
                if let address = destinationAddress {
                    return Self.shortAddress(address)
                }
                return String(localized: "Shielded",
                    comment: "Home › Shielded activity: Type value of a row; names the private Shielded balance the funds moved from. Keep it short.")
            }
            switch kind {
            case .unshield:
                return String(localized: "Shielded → Platform", comment: "Transfer of own funds from the private shielded balance to the Platform balance")
            case .withdrawal:
                return String(localized: "Shielded → Core", comment: "Transfer of own funds from the private shielded balance back to the transparent wallet")
            case .identityTopUp:
                return String(
                    localized: "Shielded → Identity",
                    comment: "Transfer of own funds from the private shielded balance to the wallet's identity")
            case .shieldFromIdentity:
                return String(
                    localized: "Identity → Shielded",
                    comment: "Transfer of the wallet's identity credits into its private shielded balance")
            default:
                // A Sent row whose recipient couldn't be decoded.
                return String(localized: "Shielded",
                    comment: "Home › Shielded activity: Type value of a row; names the private Shielded balance the funds were sent from. Keep it short.")
            }
        case .moveToShielded:
            return IdentityShieldedBalance.name
        case .privateDocumentCreate, .privateContactRequest:
            return String(
                localized: "Network fee",
                comment: "Home › Shielded activity › details: row label: the fee paid to the network for this operation.")
        case .received where isIdentityReceipt:
            return IdentityShieldedBalance.name
        case .received, .identityCreate, .shieldedSpend, .unknown:
            return String(localized: "Shielded",
                comment: "Home › Shielded activity: Type value of a row and its details; names the private Shielded balance the funds belong to. Used as a name; keep it short.")
        }
    }

    /// An address shortened to row-pill size: its first and last six characters.
    static func shortAddress(_ address: String) -> String {
        String(address.prefix(6)) + "…" + String(address.suffix(6))
    }

    /// Corner-badge SF symbol next to the shield primary icon; nil keeps
    /// the plain shield (the details pill already carries the route).
    var secondarySystemIcon: String? {
        switch kind {
        case .received: return "arrow.down"
        case .sent: return "arrow.up"
        case .unshield:
            return isExternalDestination ? "arrow.up" : "creditcard.fill"
        case .withdrawal:
            return isExternalDestination ? "arrow.up" : "d.circle.fill"
        case .identityCreate: return "person.crop.circle.fill"
        case .shieldedSpend, .unknown: return "questionmark"
        case .privateDocumentCreate: return "doc.fill"
        case .privateContactRequest: return "person.crop.circle.badge.plus"
        case .identityTopUp:
            return isExternalDestination ? "arrow.up" : "person.crop.circle.fill"
        case .shieldFromIdentity:
            return isExternalDestination ? "arrow.up" : nil
        case .shield, .shieldFromAssetLock, .moveToShielded: return nil
        }
    }

    /// Internal moves between the user's own balances (Platform ↔
    /// Shielded, the identity's private balance → Shielded). The recorded direction reflects the shielded pool's
    /// perspective (a shield is "incoming"), but no funds were gained
    /// or lost — these render signless, like self-transfers. An
    /// unshield or withdrawal to an EXTERNAL address is real money
    /// leaving the wallet, so it is NOT internal despite its kind
    /// being an own-initiated one.
    var isInternalMove: Bool {
        switch kind {
        case .shield, .shieldFromAssetLock, .moveToShielded:
            return true
        case .unshield, .withdrawal, .shieldFromIdentity, .identityTopUp:
            return !isExternalDestination
        case .received, .sent, .identityCreate, .shieldedSpend, .privateDocumentCreate, .privateContactRequest, .unknown:
            return false
        }
    }

    /// Whether the amount renders with a +/− direction sign.
    var showsDirectionSign: Bool {
        !isInternalMove && direction != .selfTransfer
    }

    /// From/To wording for the detail sheet. Internal moves name the
    /// user's own balances on both sides (a guarantee — see the fetch
    /// doc); an external unshield/withdrawal names the destination
    /// address (or an honest "External address" when the counterparty
    /// script couldn't be decoded); a Sent entry names its decoded
    /// recipient and stays route-less when the counterparty didn't decode.
    var internalMoveRoute: (source: String, destination: String)? {
        let platform = String(localized: "Your Platform balance", comment: "Shielded activity: source/destination of an internal move")
        let shielded = String(localized: "Your Shielded balance", comment: "Shielded activity: source/destination of an internal move")
        let transparent = String(localized: "Your Core balance", comment: "Shielded activity: source/destination of an internal move")
        switch kind {
        case .shield: return (platform, shielded)
        case .shieldFromAssetLock: return (transparent, shielded)
        case .moveToShielded: return (IdentityShieldedBalance.name, shielded)
        case .unshield, .withdrawal:
            if isExternalDestination {
                let fallback = String(localized: "External address", comment: "Shielded activity: destination outside this wallet whose exact address is unknown")
                return (shielded, destinationAddress ?? fallback)
            }
            return kind == .unshield ? (shielded, platform) : (shielded, transparent)
        case .sent:
            // Only when the recipient address decoded — a bare Sent row
            // (no counterparty recovered) keeps the sheet route-less
            // rather than claiming a destination we don't know.
            guard let destinationAddress else { return nil }
            return (shielded, destinationAddress)
        case .identityTopUp:
            let identity = String(
                localized: "Your identity",
                comment: "Shielded activity: the wallet's identity as the destination of an internal move")
            guard isExternalDestination else { return (shielded, identity) }
            guard let destinationAddress else { return nil }
            return (shielded, destinationAddress)
        case .shieldFromIdentity:
            let identity = String(
                localized: "Your identity",
                comment: "Shielded activity: the wallet's identity as the destination of an internal move")
            guard isExternalDestination else { return (identity, shielded) }
            guard let destinationAddress else { return nil }
            return (identity, destinationAddress)
        case .privateContactRequest:
            guard let destinationAddress else { return nil }
            return (shielded, destinationAddress)
        case .received, .identityCreate, .shieldedSpend, .privateDocumentCreate, .unknown: return nil
        }
    }

    /// Signed duffs for the row amount label, `nil` for an unknown amount.
    /// Internal moves and self-transfers stay positive (and render signless
    /// via `showsDirectionSign`) — own funds moved, not gained or lost.
    var signedDashAmount: Int64? {
        amountDuffs.map {
            let magnitude = Int64(clamping: $0)
            // An identity's credits shielded to someone else leave the wallet whatever direction the pool recorded.
            let leaves = direction == .outgoing || (kind == .shieldFromIdentity && isExternalDestination)
            return leaves && showsDirectionSign ? -magnitude : magnitude
        }
    }

    var fiatAmount: String? {
        amountDuffs.map { CurrencyExchanger.shared.fiatAmountString(for: $0.dashAmount) }
    }

    /// Shown in place of an amount the wallet does not know.
    static var unknownAmountText: String {
        String(localized: "Amount unknown", comment: "Shielded activity: a restored operation whose amount is not recoverable")
    }

    /// Why the details can be incomplete, for an entry a restore rebuilt.
    var restoredNote: String? {
        if kind == .unknown {
            return String(
                localized: "This version of the app does not know this type of operation. Update the app to see its details.",
                comment: "Shielded activity › details: note on an operation of the private Shielded balance the app has no name for")
        }
        if amountDuffs == nil {
            return String(
                localized: "Restored wallets can't always recover the type and amount of an operation. This entry was reconstructed from on-chain note data and can stand for several operations.",
                comment: "Shielded activity: a restored entry without an amount")
        }
        guard kind == .shieldedSpend else { return nil }
        return String(localized: "Restored wallets can't always recover the operation type. This entry was reconstructed from on-chain note data.", comment: "Home › Shielded activity › details: note on an entry rebuilt after a wallet restore. Note = an encrypted Shielded payment record.")
    }

    var trailingStatusText: String? {
        switch status {
        case .pending: return String(localized: "Pending", comment: "Home › transaction list / details: status of a transaction or swap that has not finished yet. Adjective.")
        case .failed: return String(localized: "Failed",
            comment: "Home › shielded activity list: status of a shielded transfer that did not go through. An adjective.")
        case .unknown: return String(localized: "Unknown", comment: "Shown when a value is not known (a status, a date, a network name, an error type). Adjective.")
        case .confirmed: return nil
        }
    }

    var shortTimeString: String {
        guard hasKnownDate else { return "" }
        return DWDateFormatter.sharedInstance.timeOnly(from: date)
    }

    /// Decode the 36-byte Dash memo when it is kind-1 UTF-8 text:
    /// 4-byte LE kind tag == 1, then up to 32 bytes of UTF-8 with
    /// trailing zeros trimmed. Nil for empty / non-text memos.
    private static func decodeTextMemo(_ memo: Data) -> String? {
        guard memo.count >= 4 else { return nil }
        let bytes = [UInt8](memo)
        let kind = UInt32(bytes[0]) | (UInt32(bytes[1]) << 8)
            | (UInt32(bytes[2]) << 16) | (UInt32(bytes[3]) << 24)
        guard kind == 1 else { return nil }
        let payload = bytes[4...].prefix(while: { $0 != 0 })
        guard !payload.isEmpty else { return nil }
        return String(bytes: payload, encoding: .utf8)
    }
}

// MARK: - History row

/// Renders a shielded operation from its immutable history projection.
struct ShieldedActivityHistoryRow: View {
    let item: ShieldedActivityItem
    let icon: AnyView
    let onSelect: () -> Void

    var body: some View {
        if item.isIdentityReceipt {
            // Closes most of the room the row leaves under its own texts.
            VStack(alignment: .leading, spacing: -10) {
                row
                PrivatePaymentOriginLines(notes: item.noteCommitments)
                    // Under the row's texts, past its icon.
                    .padding(EdgeInsets(top: 0, leading: 56, bottom: 12, trailing: 10))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onSelect) // a11y-ignore: A11Y012 VoiceOver reads this text as part of the row's button; a second button would be left out of it
            }
            .accessibilityElement(children: .combine)
        } else {
            row
        }
    }

    private var row: some View {
        Group {
            if let amount = item.signedDashAmount {
                DashUIKit.TransactionView(
                    iconView: icon,
                    secondaryIcon: item.secondarySystemIcon.map { DashIconSource.system($0) },
                    title: item.title,
                    subtitle: item.shortTimeString.isEmpty ? nil : item.shortTimeString,
                    details: item.detailsText,
                    dashAmount: amount,
                    amountSign: item.showsDirectionSign ? .always : .none,
                    amountAccessorySystemImage: item.showsDirectionSign ? nil : "arrow.triangle.2.circlepath",
                    fiat: item.fiatAmount,
                    trailingStatusText: item.trailingStatusText
                ) { onSelect() }
            } else {
                ShieldedUnknownAmountRow(item: item, icon: icon, onSelect: onSelect)
            }
        }
        .frame(minHeight: 66)
        .accessibilityIdentifier(item.id)
    }
}

/// `DashUIKit.TransactionView` for an item whose amount is unknown: that view
/// always draws a figure, zero when it is given none.
private struct ShieldedUnknownAmountRow: View {
    let item: ShieldedActivityItem
    let icon: AnyView
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 16) {
                icon
                    .overlay(alignment: .bottomTrailing) { badge }

                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title)
                        .dashFont(.footnoteMedium)
                        .foregroundStyle(Color.dash.primaryText)
                    HStack(spacing: 8) {
                        if !item.shortTimeString.isEmpty {
                            Text(item.shortTimeString)
                                .dashFont(.footnote)
                                .foregroundStyle(Color.dash.secondaryText)
                        }
                        if let details = item.detailsText {
                            Text(details)
                                .dashFont(.caption1Medium)
                                .foregroundStyle(Color.dash.blueText)
                                .padding(.horizontal, 4)
                                .background(Color.dash.blueAlpha10)
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .trailing, spacing: 1) {
                    if let status = item.trailingStatusText {
                        Text(status)
                            .dashFont(.caption1Medium)
                            .foregroundStyle(Color.dash.orange)
                    }
                    Text(ShieldedActivityItem.unknownAmountText)
                        .dashFont(.footnote)
                        .foregroundStyle(Color.dash.secondaryText)
                }
            }
            .padding(.vertical, 12)
            .padding(.horizontal, 10)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var badge: some View {
        if let symbol = item.secondarySystemIcon {
            Image(systemName: symbol)
                .resizable()
                .scaledToFit()
                .frame(width: 14, height: 14)
                .padding(2)
                .background(Circle().fill(Color.dash.secondaryBackground))
                .offset(x: 5, y: 5)
                .accessibilityHidden(true)
        }
    }
}

// MARK: - Detail sheet

/// Read-only detail for one shielded activity entry, presented from the
/// history list inside the standard `BottomSheet`.
struct ShieldedActivityDetailsView: View {
    let item: ShieldedActivityItem

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: "shield.fill")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundColor(.dash.blue)
                    .frame(width: 56, height: 56)
                    .background(Circle().fill(Color.dash.blue.opacity(0.08)))
                if let badge = item.secondarySystemIcon {
                    Image(systemName: badge)
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(Color.dash.whiteText)
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Color.dash.blue))
                        .offset(x: 4, y: 4)
                }
            }
            .padding(.top, 24)

            Text(item.title)
                .font(.headline)
                .foregroundColor(.dash.primaryText)
                .padding(.top, 12)

            if let amount = item.signedDashAmount, let fiat = item.fiatAmount {
                DashAmount(amount: amount, font: .title2, showDirection: item.showsDirectionSign)
                    .padding(.top, 4)
                Text(fiat)
                    .font(.footnote)
                    .foregroundColor(.dash.tertiaryText)
                    .padding(.top, 2)
            } else {
                Text(ShieldedActivityItem.unknownAmountText)
                    .font(.title2)
                    .foregroundColor(.dash.secondaryText)
                    .padding(.top, 4)
            }

            if item.isIdentityReceipt {
                PrivatePaymentOriginLines(notes: item.noteCommitments, alignment: .center)
                    .padding(.horizontal, 32)
                    .padding(.top, 8)
            }

            VStack(spacing: 0) {
                if let details = item.detailsText {
                    infoRow(String(localized: "Type",
                        comment: "Home › Shielded activity › operation details: row title; the value says where the money moved (e.g. Platform → Shielded). A noun."), details)
                }
                // Internal moves are self-originated BY CONSTRUCTION: the
                // shield/unshield kinds are only ever live-recorded for
                // this wallet's own operation (the restore-path scan can't
                // prove origin, so it never labels anything a shield —
                // an old own-shield resurfaces as plain "Received").
                // Saying From/To here is therefore a guarantee, not a guess.
                if let route = item.internalMoveRoute {
                    infoRow(String(localized: "From", comment: "Home › Shielded activity › details: row label, a preposition: the balance the funds moved from."), route.source)
                    if item.isExternalDestination, let address = item.destinationAddress {
                        copyableRow(String(localized: "To", comment: "Home › Shielded activity › details: row label, a preposition: the address the funds were sent to."), address)
                    } else {
                        infoRow(String(localized: "To",
                            comment: "Home › Shielded activity › details: row label, a preposition: the balance the funds moved to."), route.destination)
                    }
                    // Internal unshields still name the exact receiving
                    // address (the counterparty the SDK recorded), not
                    // just "your Platform balance".
                    if !item.isExternalDestination, let address = item.destinationAddress {
                        copyableRow(String(localized: "Address",
                            comment: "Home › Shielded activity › operation details: title of the row with the receiving Dash address, which can be copied. A noun."), address)
                    }
                }
                infoRow(
                    String(localized: "Status", comment: "Home › Shielded activity › details: row label, a noun: the state of the operation (e.g. Confirmed)."),
                    item.trailingStatusText ?? String(localized: "Confirmed",
                        comment: "Home › Shielded activity › operation details: value of the Status row when the operation is final on the network. An adjective."))
                if let height = item.blockHeight {
                    infoRow(String(localized: "Block", comment: "Block height of a confirmed shielded operation"), "\(height)")
                }
                if let fee = item.feeDuffs, fee > 0 {
                    HStack {
                        Text(String(localized: "Network fee", comment: "Home › Shielded activity › details: row label: the fee paid to the network for this operation."))
                            .font(.footnote)
                            .foregroundColor(.dash.tertiaryText)
                        Spacer()
                        DashAmount(amount: Int64(fee), font: .footnote, showDirection: false)
                    }
                    .padding(.vertical, 10)
                }
                if let identityId = item.identityIdHex {
                    copyableRow(String(localized: "Identity ID", comment: "Home › Shielded activity › details: row label: the ID of the DashPay identity (account on Dash Platform) this operation created."), identityId)
                }
                infoRow(
                    String(localized: "Date", comment: "Transaction details: row title, the date and time of the transaction. Noun."),
                    item.hasKnownDate
                        ? DWDateFormatter.sharedInstance.longString(from: item.date)
                        : String(localized: "Unknown", comment: "Shown when a value is not known (a status, a date, a network name, an error type). Adjective."))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(Color.dash.secondaryBackground)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 20)
            .padding(.top, 24)

            if let note = item.restoredNote {
                Text(note)
                    .font(.caption)
                    .foregroundColor(.dash.tertiaryText)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                    .padding(.top, 16)
            }

            Spacer(minLength: 24)
        }
    }

    @ViewBuilder
    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.footnote)
                .foregroundColor(.dash.tertiaryText)
            Spacer()
            Text(value)
                .font(.footnote)
                .foregroundColor(.dash.primaryText)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func copyableRow(_ label: String, _ value: String) -> some View {
        Button {
            UIPasteboard.general.string = value
        } label: {
            HStack(alignment: .firstTextBaseline) {
                Text(label)
                    .font(.footnote)
                    .foregroundColor(.dash.tertiaryText)
                Spacer()
                Text(value.prefix(8) + "…" + value.suffix(8))
                    .font(.footnote)
                    .monospaced()
                    .foregroundColor(.dash.primaryText)
                Image(systemName: "doc.on.doc")
                    .font(.caption2)
                    .foregroundColor(.dash.blue)
            }
            .padding(.vertical, 10)
        }
        .buttonStyle(.plain)
    }
}
