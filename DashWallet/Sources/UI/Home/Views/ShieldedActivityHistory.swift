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
//  renders via `Transaction.isShieldedTransfer`. A Pending or Confirmed internal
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
    let kind: Kind
    let direction: Direction
    let status: Status
    /// Principal in duffs (the store keeps credits; 1000 credits = 1 duff).
    let amountDuffs: UInt64
    /// The recorded fee in duffs, rounded up (`feeDuffs(fromCredits:)`), when the entry recorded one.
    let feeDuffs: UInt64?
    // No block height: the SDK's height is the scan batch's at-or-before bound for every row, recorded or rebuilt, not the
    // block the payment is in, and is for ordering only.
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
    /// Created identity id (hex) for `identityCreate` entries.
    let createdIdentityIdHex: String?
    /// Decoded destination, when the entry's counterparty names one:
    /// the Base58Check Core address for a withdrawal, the bech32m
    /// Platform address for an unshield, the bech32m shielded address
    /// for a Sent row (the wallet's own or not; an own transfer's row
    /// holds it too but shows it nowhere). Nil for other kinds and for
    /// undecodable counterparties. A row named for a contact holds it too:
    /// the row shows only the name, its details show the address paid.
    let destinationAddress: String?
    /// True when the destination is NOT one of the active wallet's own
    /// addresses — the operation is money leaving the wallet, not an
    /// internal move. Set at fetch time (the ownership lookup needs the
    /// store), and always false for an own transfer. Per kind: a withdrawal
    /// is external unless it paid a Core address of the active wallet (an
    /// undecodable one is external); an unshield is external when its
    /// decoded Platform address is not the wallet's (an undecodable one is
    /// not); a Sent row is external only when its recipient decoded and is
    /// not own — own when its entry also has a Received row, it paid the
    /// wallet's default shielded address, or it paid an address a contact
    /// publishes that an account of the wallet, the paying one included,
    /// answers it owns (an address no contact publishes is asked only for
    /// the pairing, Shielded ↔ an identity account).
    let isExternalDestination: Bool
    /// True for the temporary Shielded → Transparent row shown after the
    /// shielded spend is recorded but before its matching Core receipt is
    /// persisted. The row is replaced by the real Core transaction once it
    /// arrives, so the history never has a silent post-spend gap.
    let isAwaitingTransparentReceipt: Bool
    /// Set when the pairing folded this Sent row into a transfer between the user's own Shielded and Identity
    /// Shielded accounts; the row and its details then draw from it.
    let ownTransfer: ShieldedOwnTransferPresentation?
    /// Whom a Sent row paid (`ShieldedHistoryNaming`): the recipient of the username payment recorded for it, a
    /// contact or not, else the one established contact publishing the address. A named row keeps its
    /// `destinationAddress`. Nil for every other kind, for an own transfer, for a row rebuilt by sync, for an
    /// unrecorded address two contacts publish, and for the wallet's own address: the read's one own value, which
    /// also keeps a decoded recipient from `isExternalDestination` (an account of the wallet that cannot answer does
    /// not make it own).
    let contactName: String?
    /// The identity of the person `contactName` names: what their profile lists the row by
    /// (pay-contact-from-profile ADR-0001). Nil exactly when `contactName` is.
    let contactIdentityId: Data?

    var id: String {
        Self.id(entryId: entryId, accountIndex: accountIndex)
    }

    /// Credits to duffs (the store keeps credits; 1000 credits = 1 duff).
    static func duffs(fromCredits credits: UInt64) -> UInt64 {
        credits / 1000
    }

    /// A fee's credits in duffs, rounded up: never below what was charged, so a fee below a duff still shows. Confirm
    /// and the Identity Shielded review show the plan's exact credits; History draws whole duffs.
    static func feeDuffs(fromCredits credits: UInt64) -> UInt64 {
        IdentityShieldedCreditsDisplay.duffsRoundedUp(credits)
    }

    /// The id a row projects to, for callers that need it without building
    /// the item (`persistedShieldedActivityIds`).
    static func id(entryId: Data, accountIndex: UInt32) -> String {
        "shielded-" + entryId.map { String(format: "%02x", $0) }.joined() + "-\(accountIndex)"
    }

    /// Projects the current persisted status. Only Pending and Confirmed entries
    /// can be shown as awaiting a Core receipt; Failed and Unknown remain explicit.
    init(
        row: PersistentShieldedActivity,
        kindOverride: Kind? = nil,
        amountCreditsOverride: UInt64? = nil,
        destinationAddress: String? = nil,
        isExternalDestination: Bool = false,
        isAwaitingTransparentReceipt: Bool = false,
        ownTransfer: ShieldedOwnTransferPresentation? = nil,
        contact: ShieldedContactAttribution? = nil
    ) {
        self.ownTransfer = ownTransfer
        // An own transfer never leaves the wallet, whatever the counterparty decoded to.
        self.isExternalDestination = isExternalDestination && ownTransfer == nil
        let storedStatus = Status(rawValue: row.status) ?? .unknown
        let awaitingReceipt = isAwaitingTransparentReceipt && (storedStatus == .pending || storedStatus == .confirmed)
        self.isAwaitingTransparentReceipt = awaitingReceipt
        let effectiveKind = kindOverride ?? Kind(rawValue: row.kindTag) ?? .shieldedSpend
        let named = effectiveKind == .sent && ownTransfer == nil ? contact : nil
        self.contactName = named?.name
        contactIdentityId = named?.contactIdentityId
        // A row named for a contact keeps its address: the name may come from an address a contact only publishes,
        // so its details show where the payment went (SCR-10).
        self.destinationAddress = destinationAddress
        entryId = row.entryId
        accountIndex = row.accountIndex
        kind = effectiveKind
        direction = Direction(rawValue: row.direction) ?? .selfTransfer
        status = awaitingReceipt ? .pending : storedStatus
        amountDuffs = ownTransfer?.amountDuffs ?? Self.duffs(fromCredits: amountCreditsOverride ?? row.amount)
        feeDuffs = row.hasFee ? Self.feeDuffs(fromCredits: row.fee) : nil
        hasKnownDate = row.createdAtMs > 0
        date = hasKnownDate
            ? Date(timeIntervalSince1970: Double(row.createdAtMs) / 1000.0)
            : .distantPast
        minNotePosition = row.hasMinNotePosition ? row.minNotePosition : nil
        memoText = Self.decodeTextMemo(row.memo)
        createdIdentityIdHex = effectiveKind == .identityCreate && row.identityId.count == 32
            ? row.identityId.map { String(format: "%02x", $0) }.joined()
            : nil
    }

    // MARK: Display

    var title: String {
        if let ownTransfer { return ownTransfer.title }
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
            if let contactName {
                return String(localized: "Sent to \(contactName)",
                              comment: "Home › transaction list and details: title of a DashPay payment the user sent to a contact. %@ = the contact's name.")
            }
            return String(localized: "Sent", comment: "Transaction list, filters and Apple Watch: type of a transaction that sent Dash from this wallet. Past participle.")
        case .unshield, .withdrawal:
            return isExternalDestination
                ? String(localized: "Sent", comment: "Transaction list, filters and Apple Watch: type of a transaction that sent Dash from this wallet. Past participle.")
                : String(localized: "Unshielded", comment: "Shielded activity: funds moved out of the private shielded balance")
        case .identityCreate:
            return String(localized: "Identity registration", comment: "Asset lock funding a DashPay identity registration")
        case .shieldedSpend:
            return String(localized: "Shielded Spend", comment: "Shielded activity: a spend restored from on-chain data whose exact type is unknown")
        case .shieldFromIdentity, .identityTopUp:
            return isExternalDestination
                ? String(localized: "Sent", comment: "")
                : String(localized: "Internal Transfer",
                         comment: "Transaction within the wallet, transfer of own funds")
        }
    }

    /// Route/context pill under the time — mirrors the Core internal-
    /// transfer rows' "Transparent → Shielded" wording. An own transfer's
    /// text wins; then the memo when present (it's the sender's message,
    /// strictly more useful); without one, a row named for a contact has
    /// no pill.
    var detailsText: String? {
        if let ownTransfer { return ownTransfer.detailsText }
        if let memoText { return memoText }
        // A row named for a contact has no pill: its title names who was paid (SCR-09).
        if contactName != nil { return nil }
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
                // A Sent row whose recipient didn't decode or is the wallet's own address.
                return String(localized: "Shielded",
                    comment: "Home › Shielded activity: Type value of a row; names the private Shielded balance the funds were sent from. Keep it short.")
            }
        case .received, .identityCreate, .shieldedSpend:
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
        if ownTransfer != nil { return nil }
        switch kind {
        case .received: return "arrow.down"
        case .sent: return "arrow.up"
        case .unshield:
            return isExternalDestination ? "arrow.up" : "creditcard.fill"
        case .withdrawal:
            return isExternalDestination ? "arrow.up" : "d.circle.fill"
        case .identityCreate: return "person.crop.circle.fill"
        case .shieldedSpend: return "questionmark"
        case .identityTopUp:
            return isExternalDestination ? "arrow.up" : "person.crop.circle.fill"
        case .shieldFromIdentity:
            return isExternalDestination ? "arrow.up" : nil
        case .shield, .shieldFromAssetLock: return nil
        }
    }

    /// Internal moves between the user's own balances (Platform ↔
    /// Shielded). The recorded direction reflects the shielded pool's
    /// perspective (a shield is "incoming"), but no funds were gained
    /// or lost — these render signless, like self-transfers. An
    /// unshield or withdrawal to an EXTERNAL address is real money
    /// leaving the wallet, so it is NOT internal despite its kind
    /// being an own-initiated one.
    var isInternalMove: Bool {
        switch kind {
        case .shield, .shieldFromAssetLock:
            return true
        case .unshield, .withdrawal, .shieldFromIdentity, .identityTopUp:
            return !isExternalDestination
        case .received, .sent, .identityCreate, .shieldedSpend:
            return false
        }
    }

    /// Whether the amount renders with a +/− direction sign.
    var showsDirectionSign: Bool {
        if let ownTransfer { return ownTransfer.showsDirectionSign }
        return !isInternalMove && direction != .selfTransfer
    }

    /// From/To wording for the detail sheet. Internal moves name the
    /// user's own balances on both sides (a guarantee — see the fetch
    /// doc); an external unshield/withdrawal names the destination
    /// address (or an honest "External address" when the counterparty
    /// script couldn't be decoded); a Sent entry names its decoded
    /// recipient (a row named for a contact too) and stays route-less when
    /// the counterparty didn't decode or it is an own transfer (its details
    /// name both sides).
    var internalMoveRoute: (source: String, destination: String)? {
        let platform = String(localized: "Your Platform balance", comment: "Shielded activity: source/destination of an internal move")
        let shielded = String(localized: "Your Shielded balance", comment: "Shielded activity: source/destination of an internal move")
        let transparent = String(localized: "Your Core balance", comment: "Shielded activity: source/destination of an internal move")
        switch kind {
        case .shield: return (platform, shielded)
        case .shieldFromAssetLock: return (transparent, shielded)
        case .unshield, .withdrawal:
            if isExternalDestination {
                let fallback = String(localized: "External address", comment: "Shielded activity: destination outside this wallet whose exact address is unknown")
                return (shielded, destinationAddress ?? fallback)
            }
            return kind == .unshield ? (shielded, platform) : (shielded, transparent)
        case .sent:
            // Only when the row holds the recipient address — a bare Sent
            // row (no counterparty recovered) keeps the sheet route-less
            // rather than claiming a destination we don't know, and an
            // own transfer has no `sentSourceText`.
            guard let destinationAddress, let source = sentSourceText else { return nil }
            return (source, destinationAddress)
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
        case .received, .identityCreate, .shieldedSpend: return nil
        }
    }

    /// The balance a Sent row paid from, for its details' «From» (SCR-10): Shielded (account 0) or Identity Shielded
    /// (an identity's account), named as Send names the source. Nil for every other row and for an own transfer,
    /// whose details name both sides.
    var sentSourceText: String? {
        guard kind == .sent, ownTransfer == nil else { return nil }
        let source: SendSource =
            accountIndex == ShieldedOwnTransferPairing.shieldedAccount ? .shielded : .identityShielded
        return source.title
    }

    /// Signed duffs for the row amount label. Internal moves and
    /// self-transfers stay positive (and render signless via
    /// `showsDirectionSign`) — own funds moved, not gained or lost.
    var signedDashAmount: Int64 {
        let magnitude = amountDuffs > UInt64(Int64.max) ? Int64.max : Int64(amountDuffs)
        // An identity's credits shielded to someone else leave the wallet whatever direction the pool recorded.
        let leaves = direction == .outgoing || (kind == .shieldFromIdentity && isExternalDestination)
        return leaves && showsDirectionSign ? -magnitude : magnitude
    }

    var fiatAmount: String {
        CurrencyExchanger.shared.fiatAmountString(for: amountDuffs.dashAmount)
    }

    var trailingStatusText: String? {
        if let confirming = ownTransfer?.trailingStatusText { return confirming }
        switch status {
        case .pending: return String(localized: "Pending", comment: "Home › transaction list / details: status of a transaction or swap that has not finished yet. Adjective.")
        case .failed: return String(localized: "Failed",
            comment: "Home › shielded activity list: status of a shielded transfer that did not go through. An adjective.")
        case .unknown: return String(localized: "Unknown", comment: "Shown when a value is not known (a status, a date, a network name, an error type). Adjective.")
        case .confirmed: return nil
        }
    }

    /// The details sheet's Status line: the row's own status, «Confirmed» only for a confirmed row.
    var detailsStatusText: String {
        trailingStatusText ?? String(localized: "Confirmed",
            comment: "Home › Shielded activity › operation details: value of the Status row when the operation is final on the network. An adjective.")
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
        DashUIKit.TransactionView(
            iconView: icon,
            secondaryIcon: item.secondarySystemIcon.map { DashIconSource.system($0) },
            title: item.title,
            subtitle: item.shortTimeString,
            details: item.detailsText,
            dashAmount: item.signedDashAmount,
            amountSign: item.showsDirectionSign ? .always : .none,
            amountAccessorySystemImage: item.ownTransfer?.amountAccessorySystemImage
                ?? (item.showsDirectionSign ? nil : "arrow.triangle.2.circlepath"),
            fiat: item.fiatAmount,
            trailingStatusText: item.trailingStatusText
        ) { onSelect() }
        .frame(minHeight: 66)
        .accessibilityIdentifier(item.id)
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
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
                .padding(.top, 12)

            DashAmount(amount: item.signedDashAmount, font: .title2, showDirection: item.showsDirectionSign)
                .padding(.top, 4)
            Text(item.fiatAmount)
                .font(.footnote)
                .foregroundColor(.dash.tertiaryText)
                .padding(.top, 2)

            VStack(spacing: 0) {
                if let ownTransfer = item.ownTransfer {
                    ownTransferLines(ownTransfer)
                } else {
                    standardLines
                }
                if let identityId = item.createdIdentityIdHex {
                    copyableRow(String(localized: "Identity ID",
                        comment: "Home › Shielded activity › details: row label: the ID of the DashPay identity (account on Dash Platform) this operation created."), identityId)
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

            if item.kind == .shieldedSpend {
                Text(String(localized: "Restored wallets can't always recover the operation type. This entry was reconstructed from on-chain note data.",
                    comment: "Home › Shielded activity › details: note on an entry rebuilt after a wallet restore. Note = an encrypted Shielded payment record."))
                    .font(.caption)
                    .foregroundColor(.dash.tertiaryText)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                    .padding(.top, 16)
            }

            Spacer(minLength: 24)
        }
    }

    @ViewBuilder private var standardLines: some View {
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
        if item.internalMoveRoute == nil, let source = item.sentSourceText {
            infoRow(String(localized: "From", comment: "Home › Shielded activity › details: row label, a preposition: the balance the funds moved from."), source)
        }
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
            // just "your Platform balance"; so does a Sent row to
            // the wallet's own address.
            if !item.isExternalDestination, let address = item.destinationAddress {
                copyableRow(String(localized: "Address",
                    comment: "Home › Shielded activity › operation details: title of the row with the receiving Dash address, which can be copied. A noun."), address)
            }
        }
        infoRow(String(localized: "Status", comment: "Home › Shielded activity › details: row label, a noun: the state of the operation (e.g. Confirmed)."), item.detailsStatusText)
        if let fee = item.feeDuffs, fee > 0 {
            amountRow(String(localized: "Network fee", comment: "Home › Shielded activity › details: row label: the fee paid to the network for this operation."), fee)
        }
    }

    @ViewBuilder
    private func ownTransferLines(_ ownTransfer: ShieldedOwnTransferPresentation) -> some View {
        ForEach(ownTransfer.detailLines, id: \.label) { line in
            switch line.value {
            case let .text(text):
                infoRow(line.label, text)
            case let .dashAmount(duffs):
                amountRow(line.label, duffs)
            }
        }
        // A settled transfer keeps the Status line every shielded sheet shows; a pending one already has it.
        if ownTransfer.trailingStatusText == nil {
            infoRow(String(localized: "Status", comment: "Home › Shielded activity › details: row label, a noun: the state of the operation (e.g. Confirmed)."), item.detailsStatusText)
        }
    }

    @ViewBuilder
    private func amountRow(_ label: String, _ duffs: UInt64) -> some View {
        HStack {
            Text(label)
                .font(.footnote)
                .foregroundColor(.dash.tertiaryText)
            Spacer()
            DashAmount(amount: Int64(clamping: duffs), font: .footnote, showDirection: false)
        }
        .padding(.vertical, 10)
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

// MARK: - Own-transfer pairing

/// One history row as the pairing sees it: plain values, no SDK or SwiftData types.
struct ShieldedPairingRow: Equatable {
    let entryId: Data
    let accountIndex: UInt32
    let kind: ShieldedActivityItem.Kind
    let direction: ShieldedActivityItem.Direction
    let status: ShieldedActivityItem.Status
    /// The row's amount, or the one its notes add up to when the SDK stored 0.
    let amount: UInt64
    let fee: UInt64?
    let counterparty: Data
    let noteCmxs: [Data]
    /// Rebuilt by a sync, not recorded when it was sent: the SDK can fold several payments of one sync chunk into
    /// one such Sent row, with the first recipient as its counterparty.
    var isScanDerived = false
}

enum ShieldedOwnTransferFee: Equatable {
    case known(UInt64)
    case notKnown
}

enum ShieldedPairedRowKind: Equatable {
    case ownTransfer(from: UInt32, to: UInt32, amount: UInt64, fee: ShieldedOwnTransferFee, pending: Bool)
    case sent
    case received
    case other(ShieldedActivityItem.Kind)
}

/// What an own-transfer History row and its details sheet draw, built from the paired row kind.
struct ShieldedOwnTransferPresentation: Equatable {
    enum DetailValue: Equatable {
        case text(String)
        case dashAmount(duffs: UInt64)
    }

    struct DetailLine: Equatable {
        let label: String
        let value: DetailValue
    }

    let title: String
    let detailsText: String
    let amountDuffs: UInt64
    let showsDirectionSign: Bool
    let amountAccessorySystemImage: String?
    let trailingStatusText: String?
    let detailLines: [DetailLine]

    private static let shieldedAccount: UInt32 = 0

    init?(kind: ShieldedPairedRowKind) {
        switch kind {
        case let .ownTransfer(from, to, amount, fee, pending):
            let internalTransfer = String(
                localized: "Internal Transfer", comment: "Transaction within the wallet, transfer of own funds")
            let source = Self.accountName(from)
            let target = Self.accountName(to)
            let feeValue: DetailValue
            switch fee {
            case let .known(credits):
                feeValue = .dashAmount(duffs: ShieldedActivityItem.feeDuffs(fromCredits: credits))
            case .notKnown:
                feeValue = .text(String(localized: "Not known", comment: "A value that could not be recovered"))
            }
            let confirming = pending
                ? String(localized: "Confirming", comment: "Own transfer submitted, outcome not known yet") : nil
            title = internalTransfer
            if from == Self.shieldedAccount {
                detailsText = String(
                    localized: "Shielded → Identity Shielded", comment: "Own funds between shielded balances")
            } else {
                detailsText = String(
                    localized: "Identity Shielded → Shielded", comment: "Own funds between shielded balances")
            }
            amountDuffs = ShieldedActivityItem.duffs(fromCredits: amount)
            showsDirectionSign = false
            amountAccessorySystemImage = "arrow.triangle.2.circlepath"
            trailingStatusText = confirming
            var lines = [
                DetailLine(label: String(localized: "Type", comment: ""), value: .text(internalTransfer)),
                DetailLine(label: String(localized: "From", comment: ""), value: .text(source)),
                DetailLine(label: String(localized: "To", comment: ""), value: .text(target)),
                DetailLine(
                    label: String(localized: "Transfer fee", comment: "Fee of an own shielded transfer"),
                    value: feeValue),
            ]
            if let confirming {
                lines.append(DetailLine(label: String(localized: "Status", comment: ""), value: .text(confirming)))
            }
            detailLines = lines
        case .sent, .received, .other:
            return nil
        }
    }

    private static func accountName(_ account: UInt32) -> String {
        account == shieldedAccount
            ? String(localized: "Shielded", comment: "Home › Shielded activity › Internal Transfer details: From or To value, names the private Shielded balance, not Identity Shielded. Adjective used as a name; keep it short.")
            : String(localized: "Identity Shielded", comment: "The identity's own shielded balance")
    }
}

struct ShieldedPairedRow: Equatable {
    let entryId: Data
    let accountIndex: UInt32
    let kind: ShieldedPairedRowKind
}

/// Folds the two legs of a transfer between the user's own Shielded and Identity Shielded accounts into one row.
enum ShieldedOwnTransferPairing {
    static let shieldedAccount: UInt32 = 0

    /// One question for the ownership check: does `account` own `address`?
    struct OwnershipQuestion: Hashable {
        let account: UInt32
        let address: Data
    }

    /// The ownership questions `pair` asks for `rows`, each once: so a caller can answer them all in one go.
    static func ownershipQuestions(
        rows: [ShieldedPairingRow], activeIdentityAccount: UInt32?, walletIdentityAccounts: [UInt32] = []
    ) -> [OwnershipQuestion] {
        let paired = commitmentPairs(rows).pairedSent
        let identities = identityAccounts(rows, active: activeIdentityAccount, wallet: walletIdentityAccounts)
        var seen = Set<OwnershipQuestion>()
        var questions: [OwnershipQuestion] = []
        for row in rows where row.kind == .sent && !row.isScanDerived && paired[RowKey(row)] == nil {
            questions += otherSideQuestions(row, identityAccounts: identities).filter { seen.insert($0).inserted }
        }
        return questions
    }

    /// The identity accounts an own transfer may have gone to or come from: every identity account with rows in
    /// this read, the wallet's identities' and the active identity's, whichever identity is main now.
    static func identityAccounts(
        _ rows: [ShieldedPairingRow], active: UInt32?, wallet: [UInt32]
    ) -> [UInt32] {
        var accounts = Set(rows.map(\.accountIndex).filter { $0 != shieldedAccount })
        accounts.formUnion(wallet)
        if let active { accounts.insert(active) }
        return accounts.sorted()
    }

    /// A Sent row is an own transfer when its other side is Shielded (for an identity account's row) or any
    /// identity account of the wallet (for Shielded's row), whatever identity is active (AC-13, AC-16).
    private static func otherSideQuestions(
        _ row: ShieldedPairingRow, identityAccounts: [UInt32]
    ) -> [OwnershipQuestion] {
        if row.accountIndex == shieldedAccount {
            return identityAccounts.map { OwnershipQuestion(account: $0, address: row.counterparty) }
        }
        return [OwnershipQuestion(account: shieldedAccount, address: row.counterparty)]
    }

    /// - Parameter owns: whether the account owns the address; `nil` when that could not be answered.
    static func pair(
        rows: [ShieldedPairingRow], activeIdentityAccount: UInt32?, walletIdentityAccounts: [UInt32] = [],
        owns: (UInt32, Data) -> Bool?
    ) -> [ShieldedPairedRow] {
        let (pairedSent, hiddenReceived) = commitmentPairs(rows)
        let identities = identityAccounts(rows, active: activeIdentityAccount, wallet: walletIdentityAccounts)

        var result: [ShieldedPairedRow] = []
        for row in rows {
            switch row.kind {
            case .sent:
                let sent = sentRow(row, pairedTo: pairedSent[RowKey(row)], identityAccounts: identities, owns: owns)
                if let sent { result.append(sent) }
            case .received:
                if !hiddenReceived.contains(RowKey(row)) {
                    result.append(ShieldedPairedRow(
                        entryId: row.entryId, accountIndex: row.accountIndex, kind: .received))
                }
            case .shield, .shieldFromAssetLock, .unshield, .withdrawal, .identityCreate, .shieldedSpend,
                 .shieldFromIdentity, .identityTopUp:
                result.append(ShieldedPairedRow(
                    entryId: row.entryId, accountIndex: row.accountIndex, kind: .other(row.kind)))
            }
        }
        return result
    }

    /// A row's identity: rows of different accounts can share an `entryId`.
    private struct RowKey: Hashable {
        let entryId: Data
        let accountIndex: UInt32

        init(_ row: ShieldedPairingRow) {
            entryId = row.entryId
            accountIndex = row.accountIndex
        }
    }

    /// Pairing by commitments: a received row whose notes all belong to one non-failed Sent row of another
    /// account, with exactly one of the two accounts Shielded, when the received rows of that Sent row add up to
    /// its whole amount (ADR-0108). A Sent row that paid more than its received rows hold also paid someone else
    /// (the SDK folds several payments of one sync chunk into one row): it stays a Sent row and they stay listed.
    /// Sent rows are indexed by commitment once, so a received row is checked only against the Sent rows that
    /// hold its first note.
    private static func commitmentPairs(
        _ rows: [ShieldedPairingRow]
    ) -> (pairedSent: [RowKey: UInt32], hiddenReceived: Set<RowKey>) {
        var pairedSent: [RowKey: UInt32] = [:] // sent row -> received account
        var hiddenReceived = Set<RowKey>()
        let sentRows = rows.filter { $0.kind == .sent && $0.status != .failed }
        let sentNotes = sentRows.map { Set($0.noteCmxs) }
        var sentByCmx: [Data: [Int]] = [:]
        for (index, sent) in sentRows.enumerated() {
            for cmx in Set(sent.noteCmxs) { sentByCmx[cmx, default: []].append(index) }
        }
        // Each received row's Sent row: one of another account, exactly one of the two Shielded, holding all its notes.
        var receivedBySent: [Int: [ShieldedPairingRow]] = [:]
        for received in rows where received.kind == .received {
            guard let first = received.noteCmxs.first else { continue }
            let notes = Set(received.noteCmxs)
            let match = (sentByCmx[first] ?? []).first {
                (sentRows[$0].accountIndex == shieldedAccount) != (received.accountIndex == shieldedAccount)
                    && notes.isSubset(of: sentNotes[$0])
            }
            if let match { receivedBySent[match, default: []].append(received) }
        }
        // A Sent row pairs when its received rows account for its whole amount: several own transfers a sync folded
        // into one Sent row pair with all their received rows; a Sent row that also paid someone else does not.
        for (index, received) in receivedBySent {
            let (total, overflow) = received.reduce((UInt64(0), false)) { partial, row in
                let next = partial.0.addingReportingOverflow(row.amount)
                return (next.partialValue, partial.1 || next.overflow)
            }
            // One own transfer row names one destination: received rows of two accounts stay listed.
            guard !overflow, total == sentRows[index].amount, let first = received.first,
                  received.allSatisfy({ $0.accountIndex == first.accountIndex }) else { continue }
            pairedSent[RowKey(sentRows[index])] = first.accountIndex
            received.forEach { hiddenReceived.insert(RowKey($0)) }
        }
        return (pairedSent, hiddenReceived)
    }

    /// A Sent row as History lists it: an own transfer when a commitment or the ownership fallback finds the
    /// other side; `nil` for a rejected own transfer (AC-16); a plain Sent row otherwise, a failed one included.
    /// The fallback is not asked for a row a sync rebuilt: its counterparty is only its first recipient, and an
    /// owned first recipient does not make the row's whole amount an own transfer.
    private static func sentRow(
        _ row: ShieldedPairingRow, pairedTo: UInt32?, identityAccounts: [UInt32], owns: (UInt32, Data) -> Bool?
    ) -> ShieldedPairedRow? {
        let plain = ShieldedPairedRow(entryId: row.entryId, accountIndex: row.accountIndex, kind: .sent)
        // The other side the ownership check finds: an identity account for Shielded's row, Shielded otherwise.
        let owned = pairedTo ?? (row.isScanDerived ? nil : otherSideQuestions(row, identityAccounts: identityAccounts)
            .first { owns($0.account, $0.address) == true }?.account)
        switch row.status {
        case .failed:
            return owned == nil ? plain : nil
        case .pending, .confirmed, .unknown:
            guard let to = owned else { return plain }
            let fee = row.fee.map(ShieldedOwnTransferFee.known) ?? .notKnown
            // An outcome not known yet is pending (AC-10): a submitted transfer, and one whose recovery was
            // stopped without a proven outcome (owner, 2026-12-20).
            let pending: Bool
            switch row.status {
            case .pending, .unknown: pending = true
            case .confirmed, .failed: pending = false
            }
            return ShieldedPairedRow(
                entryId: row.entryId, accountIndex: row.accountIndex,
                kind: .ownTransfer(from: row.accountIndex, to: to, amount: row.amount, fee: fee, pending: pending))
        }
    }
}

// MARK: - Contact names

/// The contact a shielded Sent row's address paid: whom History names on the row, by identity, so two contacts with
/// the same name are never one (pay-contact-from-profile ADR-0001).
struct ShieldedContactAttribution: Equatable {
    let contactIdentityId: Data
    let name: String
}

/// Two reads of the same row compare equal while nothing shown of it changed, so an unchanged pass republishes nothing.
extension ShieldedActivityItem: Equatable {}

/// What History names a shielded Sent row by, read once per pass (pay-any-username AC-11, AC-12).
struct ShieldedHistoryNaming: Equatable {
    /// The one established contact of the active identity that publishes each address.
    var contacts: [Data: ShieldedContactAttribution] = [:]
    /// The established contacts' names, by identity.
    var listedNames: [Data: String] = [:]
    /// The wallet's username payments on the running network, whichever identity made them.
    var records: [UsernamePaymentRecord] = []

    /// False once the wallet's records could not be read: a row without one may have paid someone else.
    var guessesFromContacts = true

    /// Every address a row could be named for: what the read asks the wallet's accounts about.
    var addresses: Set<Data> { Set(contacts.keys).union(records.map(\.recipientAddress)) }

    /// Whom `row` paid: the recipient of its payment record, as the contact list names them now or by the name they
    /// were paid under; without one, the sole contact publishing the address. A row rebuilt by sync, and one to the
    /// wallet's own address, name no one.
    func attribution(for row: UsernamePaymentRow) -> ShieldedContactAttribution? {
        guard !row.isOwnAddress, !row.isRebuiltBySync else { return nil }
        guard let record = row.namingRecord(in: records) else {
            return guessesFromContacts ? contacts[row.address] : nil
        }
        return ShieldedContactAttribution(
            contactIdentityId: record.recipientIdentityId,
            name: listedNames[record.recipientIdentityId] ?? record.name)
    }
}

/// Which contact publishes a shielded address: the established contacts of the active identity by the address their
/// profile publishes, as the contact list last remembered it. An address two contacts publish names neither. A
/// recorded username payment names its row before this (`ShieldedHistoryNaming`), and the read names no one for an
/// address any account of the wallet, the paying one included, answers it owns (`ownershipQuestions`).
enum ShieldedHistoryContactNames {
    private static let addressLength = 43

    /// What the names read from one established contact: its name and its shielded address.
    struct ContactFacts: Equatable {
        let name: String
        let shieldedAddress: Data?
    }

    #if DASHPAY
    /// What the names read from the contact list, by contact: a contact-list change that leaves it equal changes no
    /// name, so History need not be read again for it.
    static func facts(_ contacts: [ContactItem]) -> [Data: ContactFacts] {
        Dictionary(
            contacts.filter { $0.relationship == .established }.map {
                ($0.contactIdentityId, ContactFacts(name: $0.displayTitle, shieldedAddress: $0.shieldedAddress))
            },
            uniquingKeysWith: { first, _ in first })
    }

    static func byAddress(_ contacts: [ContactItem]) -> [Data: ShieldedContactAttribution] {
        var attributions: [Data: ShieldedContactAttribution] = [:]
        var shared: Set<Data> = []
        for contact in contacts where contact.relationship == .established {
            guard let address = contact.shieldedAddress, address.count == addressLength else { continue }
            if attributions[address] != nil { shared.insert(address) }
            attributions[address] = ShieldedContactAttribution(
                contactIdentityId: contact.contactIdentityId, name: contact.displayTitle)
        }
        for address in shared { attributions[address] = nil }
        return attributions
    }

    /// The contacts the list has a name or a username for. One it knows only by identity id must not replace the
    /// name a payment was recorded with.
    private static func listedNames(_ contacts: [ContactItem]) -> [Data: String] {
        facts(contacts.filter { $0.displayTitleIsName || $0.username?.isEmpty == false }).mapValues(\.name)
    }

    static func naming(_ contacts: [ContactItem], records: [UsernamePaymentRecord]) -> ShieldedHistoryNaming {
        ShieldedHistoryNaming(
            contacts: byAddress(contacts), listedNames: listedNames(contacts), records: records)
    }
    #endif

    /// Whether a named Sent row's recipient is the wallet's own: each address in `namedAddresses` a Sent row paid,
    /// asked of every account of the wallet (Shielded and each identity account, the paying one included). A
    /// payment from one identity's Identity Shielded to another's is never paired, so its Received row may not be
    /// read yet while only this check knows the address is the wallet's own (AC-17).
    static func ownershipQuestions(
        rows: [ShieldedPairingRow], namedAddresses: Set<Data>, activeIdentityAccount: UInt32?,
        walletIdentityAccounts: [UInt32]
    ) -> [ShieldedOwnTransferPairing.OwnershipQuestion] {
        let named = rows.filter { $0.kind == .sent && namedAddresses.contains($0.counterparty) }
        guard !named.isEmpty else { return [] }
        let accounts = [ShieldedOwnTransferPairing.shieldedAccount] + ShieldedOwnTransferPairing.identityAccounts(
            rows, active: activeIdentityAccount, wallet: walletIdentityAccounts)
        return named.flatMap { row in
            accounts.map { ShieldedOwnTransferPairing.OwnershipQuestion(account: $0, address: row.counterparty) }
        }
    }
}

// MARK: - Previews

private extension ShieldedActivityItem {
    /// Fixed mock item for previews: no SDK row, no singletons.
    init(
        previewOwnTransfer kind: ShieldedPairedRowKind, status: Status = .confirmed
    ) {
        entryId = Data([0xAB, 0xCD])
        accountIndex = 0
        self.kind = .sent
        direction = .outgoing
        self.status = status
        let presentation = ShieldedOwnTransferPresentation(kind: kind)
        ownTransfer = presentation
        amountDuffs = presentation?.amountDuffs ?? 0
        feeDuffs = nil
        date = Date(timeIntervalSince1970: 1_780_000_000)
        hasKnownDate = true
        minNotePosition = nil
        memoText = nil
        createdIdentityIdHex = nil
        destinationAddress = nil
        isExternalDestination = false
        isAwaitingTransparentReceipt = false
        contactName = nil
        contactIdentityId = nil
    }

    /// Fixed mock Sent row for previews: a payment to `contactName` (nil: an unnamed address) from `account`.
    init(previewSentTo contactName: String?, account: UInt32 = 0, status: Status = .confirmed) {
        entryId = Data([0xAB, 0xCE])
        accountIndex = account
        kind = .sent
        direction = .outgoing
        self.status = status
        ownTransfer = nil
        self.contactName = contactName
        contactIdentityId = contactName == nil ? nil : Data(repeating: 0xC1, count: 32)
        amountDuffs = 25_000_000
        feeDuffs = 114_140
        date = Date(timeIntervalSince1970: 1_780_000_000)
        hasKnownDate = true
        minNotePosition = nil
        memoText = nil
        createdIdentityIdHex = nil
        destinationAddress = "dash1z7qpq9shieldedrecipientaddressforpreviews0000000000000000000000"
        isExternalDestination = true
        isAwaitingTransparentReceipt = false
    }
}

private enum OwnTransferPreviewData {
    static let identityAccount: UInt32 = 0x4000_0000

    static let toIdentity = ShieldedPairedRowKind.ownTransfer(
        from: 0, to: identityAccount, amount: 10_000_000, fee: .known(1_141_400), pending: false)
    static let toShielded = ShieldedPairedRowKind.ownTransfer(
        from: identityAccount, to: 0, amount: 10_000_000, fee: .known(1_141_400), pending: false)
    static let pending = ShieldedPairedRowKind.ownTransfer(
        from: 0, to: identityAccount, amount: 10_000_000, fee: .known(1_141_400), pending: true)
    static let feeNotKnown = ShieldedPairedRowKind.ownTransfer(
        from: 0, to: identityAccount, amount: 10_000_000, fee: .notKnown, pending: false)
}

private func ownTransferRowPreview(
    _ kind: ShieldedPairedRowKind, status: ShieldedActivityItem.Status = .confirmed
) -> some View {
    ShieldedActivityHistoryRow(
        item: ShieldedActivityItem(previewOwnTransfer: kind, status: status),
        icon: AnyView(Image(systemName: "shield.fill")), onSelect: {})
        .padding()
}

#Preview("Row - own transfer") { ownTransferRowPreview(OwnTransferPreviewData.toIdentity) }
#Preview("Row - reverse") { ownTransferRowPreview(OwnTransferPreviewData.toShielded) }
#Preview("Row - pending") { ownTransferRowPreview(OwnTransferPreviewData.pending, status: .pending) }
#Preview("Row - fee not known") { ownTransferRowPreview(OwnTransferPreviewData.feeNotKnown) }

#Preview("Details - own transfer") {
    ShieldedActivityDetailsView(item: ShieldedActivityItem(previewOwnTransfer: OwnTransferPreviewData.toIdentity))
}
#Preview("Details - reverse") {
    ShieldedActivityDetailsView(item: ShieldedActivityItem(previewOwnTransfer: OwnTransferPreviewData.toShielded))
}
#Preview("Details - pending") {
    ShieldedActivityDetailsView(
        item: ShieldedActivityItem(
            previewOwnTransfer: OwnTransferPreviewData.pending, status: .pending))
}
#Preview("Row - sent to a contact") {
    ShieldedActivityHistoryRow(
        item: ShieldedActivityItem(previewSentTo: "Alexandria Montgomery-Wellington"),
        icon: AnyView(Image(systemName: "shield.fill")), onSelect: {})
        .padding()
}
#Preview("Row - sent to a contact, pending") {
    ShieldedActivityHistoryRow(
        item: ShieldedActivityItem(previewSentTo: "Alice", status: .pending),
        icon: AnyView(Image(systemName: "shield.fill")), onSelect: {})
        .padding()
}
#Preview("Row - sent to a contact, failed") {
    ShieldedActivityHistoryRow(
        item: ShieldedActivityItem(previewSentTo: "Alice", status: .failed),
        icon: AnyView(Image(systemName: "shield.fill")), onSelect: {})
        .padding()
}
#Preview("Details - sent to a contact from Identity Shielded") {
    ShieldedActivityDetailsView(item: ShieldedActivityItem(previewSentTo: "Alice", account: 0x4000_0000))
}
#Preview("Details - sent to a contact with a long name") {
    ShieldedActivityDetailsView(
        item: ShieldedActivityItem(previewSentTo: "Alexandria Montgomery-Wellington of the Northern Shores"))
}
#Preview("Details - sent to an unnamed address") {
    ShieldedActivityDetailsView(item: ShieldedActivityItem(previewSentTo: nil))
}
#Preview("Details - fee not known") {
    ShieldedActivityDetailsView(item: ShieldedActivityItem(previewOwnTransfer: OwnTransferPreviewData.feeNotKnown))
}
