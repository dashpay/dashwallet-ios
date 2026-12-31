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
struct ShieldedActivityItem: Identifiable, Equatable {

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
    /// Exact fee in duffs, when the entry recorded one.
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
    /// Created identity id (hex) for `identityCreate` entries.
    let createdIdentityIdHex: String?
    /// Decoded destination, when the entry's counterparty names one:
    /// the Base58Check Core address for a withdrawal, the bech32m
    /// Platform address for an unshield. Nil for other kinds and for
    /// undecodable counterparties.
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
    /// Tells which saved payment this entry is.
    let match: ShieldedPaymentMatch
    /// The gift card this entry paid; `nil` for any other entry.
    let purchase: CardsRelayShieldedPayments.Purchase?

    var id: String {
        Self.id(entryId: entryId, accountIndex: accountIndex)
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
        purchase: CardsRelayShieldedPayments.Purchase? = nil
    ) {
        self.purchase = purchase
        self.destinationAddress = destinationAddress
        self.isExternalDestination = isExternalDestination
        let storedStatus = Status(rawValue: row.status) ?? .unknown
        let awaitingReceipt = isAwaitingTransparentReceipt && (storedStatus == .pending || storedStatus == .confirmed)
        self.isAwaitingTransparentReceipt = awaitingReceipt
        let effectiveKind = kindOverride ?? Kind(rawValue: row.kindTag) ?? .shieldedSpend
        match = ShieldedPaymentMatch(row)
        entryId = row.entryId
        accountIndex = row.accountIndex
        kind = effectiveKind
        direction = Direction(rawValue: row.direction) ?? .selfTransfer
        status = awaitingReceipt ? .pending : storedStatus
        amountDuffs = (amountCreditsOverride ?? row.amount) / 1000
        feeDuffs = row.hasFee ? row.fee / 1000 : nil
        blockHeight = row.hasBlockHeight ? row.blockHeight : nil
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
        if let purchase {
            return String(localized: "Gift card · \(purchase.merchantName)",
                comment: "Home › transaction list: title of a transaction that bought a DashSpend gift card. %@ = the merchant's name (e.g. Amazon).")
        }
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
    /// transfer rows' "Transparent → Shielded" wording. The memo wins
    /// when present (it's the sender's message, strictly more useful).
    /// A gift card purchase names neither its memo nor the address.
    var detailsText: String? {
        if purchase != nil {
            return String(localized: "Shielded",
                comment: "Home › Shielded activity: Type value of a row; names the private Shielded balance the funds were sent from. Keep it short.")
        }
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
        case .received, .identityCreate, .shieldedSpend:
            return String(localized: "Shielded",
                comment: "Home › Shielded activity: Type value of a row and its details; names the private Shielded balance the funds belong to. Used as a name; keep it short.")
        }
    }

    /// An address shortened to row-pill size: its first and last six characters.
    static func shortAddress(_ address: String) -> String {
        String(address.prefix(6)) + "…" + String(address.suffix(6))
    }

    /// What a tap on a gift card purchase opens.
    var giftCardPurchase: GiftCardPurchaseKey? { purchase.map { .shieldedOrder($0.orderId) } }

    /// The merchant's icon of a gift card purchase; `nil` also when the merchant has none.
    var merchantIconUrl: URL? { GiftCardMerchantIcon.url(purchase?.merchantIconUrl) }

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
        case .received, .identityCreate, .shieldedSpend: return nil
        }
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
    let badge: DashIconSource?
    let onSelect: () -> Void

    var body: some View {
        DashUIKit.TransactionView(
            iconView: icon,
            secondaryIcon: badge,
            title: item.title,
            subtitle: item.shortTimeString,
            details: item.detailsText,
            dashAmount: item.signedDashAmount,
            amountSign: item.showsDirectionSign ? .always : .none,
            amountAccessorySystemImage: item.showsDirectionSign ? nil : "arrow.triangle.2.circlepath",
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
                .padding(.top, 12)

            DashAmount(amount: item.signedDashAmount, font: .title2, showDirection: item.showsDirectionSign)
                .padding(.top, 4)
            Text(item.fiatAmount)
                .font(.footnote)
                .foregroundColor(.dash.tertiaryText)
                .padding(.top, 2)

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

// MARK: - Previews

private struct ShieldedRowsPreview: View {
    let purchase: CardsRelayShieldedPayments.Purchase?

    private func item(_ status: ShieldedActivityItem.Status, entry: UInt8) -> ShieldedActivityItem {
        ShieldedActivityItem(row: PersistentShieldedActivity(
            walletId: Data(), accountIndex: 0, entryId: Data([entry]), kindTag: ShieldedActivityItem.Kind.sent.rawValue,
            direction: ShieldedActivityItem.Direction.outgoing.rawValue, status: status.rawValue,
            amount: 50_000_000_000, fee: 0, hasFee: false, blockHeight: 0, hasBlockHeight: false,
            createdAtMs: 1_713_657_600_000, identityId: Data(), counterparty: Data(), memo: Data(), noteCmxs: Data(),
            spentNullifiers: Data()), purchase: purchase)
    }

    /// As the home screen draws them: the gift card stands for a merchant without an icon.
    private var icon: AnyView {
        guard purchase != nil else { return AnyView(Image(systemName: "shield.fill")) }
        return AnyView(Image("image.explore.dash.wts.payment.gift-card").resizable().scaledToFit())
    }

    var body: some View {
        VStack(spacing: 0) {
            ForEach([item(.confirmed, entry: 0), item(.pending, entry: 1), item(.failed, entry: 2)]) { item in
                ShieldedActivityHistoryRow(
                    item: item, icon: icon,
                    badge: purchase == nil ? item.secondarySystemIcon.map { .system($0) } : nil) {}
            }
        }
        .padding()
        .background(Color.dash.primaryBackground)
    }
}

#Preview("Sent") { ShieldedRowsPreview(purchase: nil) }

#Preview("Gift card") {
    ShieldedRowsPreview(purchase: .init(orderId: "ord_preview", merchantName: "Mock Number", merchantIconUrl: nil))
}

#Preview("Gift card, long merchant name") {
    ShieldedRowsPreview(purchase: .init(
        orderId: "ord_preview", merchantName: "The Mock Number Department Store and Garden Centre",
        merchantIconUrl: nil))
}
