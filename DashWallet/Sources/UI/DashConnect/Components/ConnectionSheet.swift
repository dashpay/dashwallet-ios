//
//  ConnectionSheet.swift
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

import DashUIKit
import SwiftUI

/// One connection: its status, the app and identity, what the app was
/// given, and the action that fits its status.
struct ConnectionSheet: View {
    let item: ConnectionSheetItem
    /// `nil` while it is read, or when it could not be read (`detailsFailed`,
    /// which with details shown says a refresh of them failed).
    let details: ConnectionDetails?
    let detailsFailed: Bool
    /// What the app was given; `nil` while unknown.
    let granted: [String]?
    /// What it was not given.
    let withheld: [String]
    /// Each key with what is left of its budget; `nil` while unknown or not
    /// read.
    let funding: [(title: String, value: String)]?
    /// Platform could not be read for it.
    let fundingFailed: Bool
    /// When the connection was made.
    let connectedAt: Date?
    let isBusy: Bool
    /// What the last action from this sheet ended in.
    let message: ConnectionsScreenMessage?
    let onClose: () -> Void
    /// Confirmed.
    let onDisconnect: () -> Void
    /// Hides a Refused connection: no PIN, nothing written to Platform.
    let onRemove: () -> Void
    /// Whether a row's Disconnect opened the sheet, so it asks at once;
    /// `false` also when it cannot ask (the view model then says why).
    let takeDisconnectQuestion: () -> Bool
    /// Whether the sheet's own Disconnect may ask now.
    let disconnectQuestion: () -> Bool
    /// Reconnect: scans the app's new code.
    let onScan: () -> Void
    let onShowFundingLimitsInfo: () -> Void

    @State private var showsGranted = false
    @State private var showsWithheld = false
    @State private var isConfirmingDisconnect = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                DashUIKit.NavigationBarElement.close.button(action: onClose)
            }
            .padding(.horizontal, 20)
            .padding(.top, 10)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    header
                    statusCard
                    detailsCard
                    if details == nil {
                        detailsPlaceholder
                    } else if detailsFailed {
                        Text(String(
                            localized: "The details of this connection could not be read again and may be out of date.",
                            comment: "DashConnect connection sheet: a refresh of details already shown failed"))
                            .dashFont(.footnote)
                            .foregroundColor(Color.dash.secondaryText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    limitsCard
                    if let granted {
                        DashConnectCollapsibleCard(title: grantedTitle, isExpanded: $showsGranted) {
                            ForEach(Array(granted.enumerated()), id: \.offset) {
                                PermissionRow(icon: .custom("dashconnect.check.circle", maxHeight: 18), text: $0.element)
                            }
                        }
                        DashConnectCollapsibleCard(title: withheldTitle, isExpanded: $showsWithheld) {
                            ForEach(withheld, id: \.self) {
                                PermissionRow(icon: .custom("dashconnect.xmark.circle", maxHeight: 18), text: $0)
                            }
                        }
                    }
                }
                .padding(.horizontal, 40)
                .padding(.vertical, 20)
            }

            if let message {
                Text(message.text)
                    .dashFont(.footnote)
                    .foregroundColor(message.kind == .error ? Color.dash.red : Color.dash.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 40)
                    .padding(.top, 12)
            }

            action
                .padding(.horizontal, 40)
                .padding(.top, 20)
                .padding(.bottom, 20)
        }
        .background(Color.dash.secondaryBackground)
        // On the whole sheet: a status change while it asks does not take
        // the question with it; confirming checks what holds then.
        .confirmationDialog(
            String(localized: "Disconnect \(item.name)?",
                comment: "DashConnect › connection details sheet: title of the question asked before disconnecting. %@ = the app's name."),
            isPresented: $isConfirmingDisconnect,
            titleVisibility: .visible
        ) {
            Button(String(localized: "Disconnect",
                comment: "DashConnect › Connections: button, a verb, that ends an app's connection and turns off its keys."), role: .destructive, action: onDisconnect)
            Button(String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), role: .cancel) {}
        } message: {
            Text(String(
                localized: "Its keys are turned off on Platform for good. To connect again, the app asks with a new code.",
                comment: "DashConnect: what a disconnect does, in its confirmation"))
        }
        // After the sheet's own transition: a dialog asked for while it
        // slides in may not show.
        .task {
            do { try await Task.sleep(nanoseconds: 450_000_000) } catch { return }
            // The user may have asked from the sheet's own button meanwhile.
            guard !isConfirmingDisconnect, takeDisconnectQuestion() else { return }
            ask()
        }
    }

    // MARK: - Sections

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.name)
                .dashFont(.title1)
                .foregroundColor(Color.dash.primaryText)
            if !item.url.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "globe")
                        .scaledSystemFont(size: 16, relativeTo: .callout)
                        .foregroundColor(Color.dash.blue)
                        .accessibilityHidden(true)
                    Text(item.url)
                        .dashFont(.headline)
                        .foregroundColor(Color.dash.blue)
                }
            }
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(String(localized: "Status", comment: "DashConnect › connection details sheet: label above the connection's status (e.g. active). Status is a noun."))
                .dashFont(.caption1)
                .foregroundColor(Color.dash.tertiaryText)
            HStack(spacing: 6) {
                Circle()
                    .fill(ConnectionStatusBadge.dotColor(for: item.status))
                    .frame(width: 8, height: 8)
                Text(statusText)
                    .dashFont(.callout)
                    .foregroundColor(Color.dash.primaryText)
            }
        }
        .accessibilityElement(children: .combine)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(6)
        .background(isLive ? Color.dash.green.opacity(0.05) : Color.dash.gray300Alpha10)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var detailsCard: some View {
        VStack(spacing: 2) {
            DashConnectDetailLine(title: String(localized: "App ID",
                comment: "DashConnect › approval and connection details sheets: label of the row with the app's ID on Dash Platform, a long code."), value: item.id)
            if let username = details?.username, !username.isEmpty {
                DashConnectDetailLine(title: String(localized: "Username",
                    comment: "Label of a row or field with a DashPay username, the user's name on Dash Platform. A noun."), value: username)
            }
            if let identityId = details?.identityId {
                DashConnectDetailLine(
                    title: String(localized: "Identity",
                        comment: "DashConnect › connection details sheet: row title above the user's identity ID. Identity = the user's account on Dash Platform."),
                    value: DashConnectIdentifierFormatting.truncateMiddle(identityId))
            }
        }
        .padding(6)
        .background(Color.dash.gray300Alpha10)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    /// While the details are read, or when they could not be.
    @ViewBuilder
    private var detailsPlaceholder: some View {
        if detailsFailed {
            Text(String(
                localized: "The details of this connection could not be read.",
                comment: "DashConnect › connection details sheet: message when the connection's details could not be loaded."))
                .dashFont(.footnote)
                .foregroundColor(Color.dash.secondaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            // The app declares its own `ProgressView: UIView`.
            SwiftUI.ProgressView()
                .frame(maxWidth: .infinity)
                .accessibilityLabel(Text(String(
                    localized: "Reading the details of this connection",
                    comment: "DashConnect › connection details sheet: VoiceOver label of the spinner while the connection's details load.")))
        }
    }

    @ViewBuilder
    private var limitsCard: some View {
        let access = details?.access(shownAs: item.status)
        if access != nil || item.disconnectedAt != nil || connectedAt != nil {
            VStack(alignment: .leading, spacing: 2) {
                if let access {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(String(localized: "Identity funding limits",
                                comment: "DashConnect › connection details sheet: label above the most the app may spend from the identity's Platform balance."))
                                .dashFont(.footnote)
                                .foregroundColor(Color.dash.tertiaryText)
                            Button(action: onShowFundingLimitsInfo) {
                                InfoRoundIcon(size: 13, color: Color.dash.gray300Alpha90)
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .frame(width: 18, height: 18)
                            .accessibilityLabel(Text(String(
                                localized: "What are identity funding limits?",
                                comment: "DashConnect: title of the info sheet about identity funding limits, and VoiceOver label of the button that opens it.")))
                        }
                        Text(fundingLimitText(access))
                            .dashFont(.subhead)
                            .foregroundColor(Color.dash.primaryText)
                    }
                    .padding(.leading, 14)
                    .padding(.vertical, 8)
                }
                if let funding, !funding.isEmpty, item.connection != nil {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "Funding left", comment: "DashConnect › connection details sheet: label above how much of each app key's spending budget is left."))
                            .dashFont(.footnote)
                            .foregroundColor(Color.dash.tertiaryText)
                        ForEach(Array(funding.enumerated()), id: \.offset) { _, line in
                            Text(String(localized: "\(line.title): \(line.value)",
                                comment: "DashConnect › connected app sheet › Funding left: first %@ = a key's name (e.g. App key), second %@ = what is left of its budget."))
                                .dashFont(.subhead)
                                .foregroundColor(Color.dash.primaryText)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .padding(.leading, 14)
                    .padding(.vertical, 8)
                }
                if fundingFailed, item.connection != nil {
                    Text(String(
                        localized: "What is left of the keys' budgets could not be read.",
                        comment: "DashConnect › connection details sheet: message when how much of each app key's spending budget is left could not be loaded."))
                        .dashFont(.footnote)
                        .foregroundColor(Color.dash.tertiaryText)
                        .padding(.leading, 14)
                        .padding(.vertical, 8)
                }
                if let connectedAt {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "Connected", comment: "DashConnect › connection details sheet: label above the date the connection was made. A past participle."))
                            .dashFont(.footnote)
                            .foregroundColor(Color.dash.tertiaryText)
                        Text(Self.dateFormatter.string(from: connectedAt))
                            .dashFont(.subhead)
                            .foregroundColor(Color.dash.primaryText)
                    }
                    .accessibilityElement(children: .combine)
                    .padding(.leading, 14)
                    .padding(.vertical, 8)
                }
                if let date = dateLine {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(date.title)
                            .dashFont(.footnote)
                            .foregroundColor(Color.dash.tertiaryText)
                        Text(Self.dateFormatter.string(from: date.date))
                            .dashFont(.subhead)
                            .foregroundColor(Color.dash.primaryText)
                    }
                    .accessibilityElement(children: .combine)
                    .padding(.leading, 14)
                    .padding(.vertical, 8)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.dash.gray300Alpha20, lineWidth: 2))
        }
    }

    /// Every action the table allows: an expired connection's keys stay on
    /// Platform until a disconnect, or a renewal of the same connection,
    /// turns them off, so it offers both.
    private var action: some View {
        let actions = AppConnect.StateActions.row(for: item.status).actions
        return VStack(spacing: 10) {
            if actions.contains(.reconnect) {
                reconnectButton
            }
            if actions.contains(.disconnect) {
                disconnectButton
            }
            if actions.contains(.remove) {
                DashUIKit.DashButton(
                    text: String(localized: "Remove",
                        comment: "DashConnect › Connections: button, a verb, that takes a refused connection off the list; nothing changes on the network."),
                    isEnabled: !isBusy, fillsWidth: true, size: .large, style: .tintedGray, action: onRemove)
            }
        }
    }

    private var reconnectButton: some View {
        DashUIKit.DashButton(
            text: String(localized: "Reconnect",
                comment: "DashConnect › Connections: button, a verb, that connects an app again by scanning its new QR code; on a list row and the details sheet."),
            isEnabled: !isBusy, fillsWidth: true, size: .large, style: .filledBlue, action: onScan)
    }

    private var disconnectButton: some View {
        DashUIKit.DashButton(
            text: String(localized: "Disconnect", comment: "DashConnect › Connections: button, a verb, that ends an app's connection and turns off its keys."),
            // Enabled even when what it does is not known: the tap reads it
            // again, or says why it cannot ask.
            isEnabled: !isBusy, isLoading: isBusy, fillsWidth: true, size: .large, style: .tintedRed,
            action: askToDisconnect)
    }

    /// Only when the view model lets it ask.
    private func askToDisconnect() {
        guard disconnectQuestion() else { return }
        ask()
    }

    private func ask() {
        // A question that did not show leaves the flag set: it is turned
        // off first, so the button always asks.
        guard isConfirmingDisconnect else {
            isConfirmingDisconnect = true
            return
        }
        isConfirmingDisconnect = false
        Task { @MainActor in isConfirmingDisconnect = true }
    }

    // MARK: - Text

    /// The connection's record is active.
    private var isLive: Bool { item.status == .active }

    /// The status name from the state-to-actions table (ADR-0019).
    private var statusText: String {
        ConnectionStatusBadge.label(for: item.status)
    }

    private var isPast: Bool { item.status == .disconnected || item.status == .expired }

    private var grantedTitle: String {
        String(
            format: isPast
                ? String(localized: "See what you allowed %@ to do",
                    comment: "DashConnect › connection details sheet, a connection that ended: title of a list of what the app was allowed to do. %@ = the app's name.")
                : String(localized: "See what %@ will be able to do",
                    comment: "DashConnect › approval and connection details sheets: title of a list of what the app can do. %@ = the app's name."),
            item.name)
    }

    private var withheldTitle: String {
        String(
            format: isPast
                ? String(
                    localized: "See what %@ did NOT have access to",
                    comment: "DashConnect › connection details sheet, a connection that ended: title of a list of what the app could not do. %@ = the app's name. NOT is stressed.")
                : String(
                    localized: "See what %@ will NOT have access to",
                    comment: "DashConnect › approval and connection details sheets: title of a list of what the app cannot do. %@ = the app's name. NOT is stressed."),
            item.name)
    }

    private func fundingLimitText(_ access: ConnectionAccess) -> String {
        if access.hasUnlimitedKey {
            return String(localized: "No limit", comment: "DashConnect connection sheet: a key with no spending limit")
        }
        guard let budget = access.budgetLimit else {
            return String(localized: "Not known",
                comment: "DashConnect › connection details sheet: value shown when the identity funding limit cannot be read. An adjective, like 'unknown'.")
        }
        return String(localized: "Maximum of \(PlatformCreditsFormatter.dashString(budget))",
            comment: "DashConnect › approval sheet and connection details sheet: a spending limit. %@ = an amount with unit (e.g. 0.5 DASH).")
    }

    private var dateLine: (title: String, date: Date)? {
        if let disconnectedAt = item.disconnectedAt {
            return (String(localized: "Connection disconnected",
                comment: "DashConnect › connection details sheet: label above the date the user ended the connection."), disconnectedAt)
        }
        guard let expiresAt = details?.access(shownAs: item.status)?.expiresAt else { return nil }
        // Expired once Platform's proved block time is past every key of
        // the connection the row follows.
        return item.status == .expired
            ? (String(localized: "Connection expired", comment: "DashConnect › connection details sheet: label above the date an expired connection ended."), expiresAt)
            : (String(localized: "Connection expiry", comment: "DashConnect connection sheet: the date its keys expire"), expiresAt)
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()
}

private enum ConnectionSheetPreview {
    static let appId = "AyWK6nDVfb8d1ZmkM5MmZZrThbUyWyso1aMeGuuVSfxf"

    static func item(_ status: ConnectionStatus, name: String = "Yappr") -> ConnectionSheetItem {
        ConnectionSheetItem(
            id: appId, name: name, url: "yap.pr", status: status,
            connection: DAppConnection(
                id: appId, name: name, url: "yap.pr", status: status, updatedAt: Date(timeIntervalSince1970: 1_793_000_000)),
            entry: nil, scope: nil)
    }

    static var disconnected: ConnectionSheetItem {
        ConnectionSheetItem(
            id: appId, name: "Yappr", url: "yap.pr", status: .disconnected, connection: nil,
            entry: DisconnectedConnection(
                id: appId, name: "Yappr", url: "yap.pr", identityId: details.identityId, username: "alice",
                disconnectedAt: Date(timeIntervalSince1970: 1_794_000_000), access: details.access,
                connectedAt: Date(timeIntervalSince1970: 1_793_000_000)),
            scope: nil)
    }

    /// One key the app was given, as Platform shows it.
    static let key = AppConnect.PlatformKey(
        id: 10, purpose: .authentication, securityLevel: .high, keyType: .ecdsaSecp256k1,
        data: Data(repeating: 3, count: 33), readOnly: false,
        bound: .documentType(contractId: Data(repeating: 1, count: 32), name: "post"), boundKnown: true,
        totalBudget: 1_000_000_000, expiresAt: 1_794_000_000_000, disabledAt: nil)

    static let details = ConnectionDetails(
        appId: appId, identityId: "5DbLwAxEWR695MsqP4KybNQD5n7CUDWydJYNg63FzUo8", username: "alice",
        basis: ConnectionBasis(
            snapshot: AppConnect.IdentitySnapshot(
                identityId: Data(repeating: 2, count: 32), revision: 3, keys: [key], platformTime: 1_793_500_000_000),
            intents: [], followedIntentIds: [], unrecorded: [key], administeredGroups: []),
        connectedAt: Date(timeIntervalSince1970: 1_793_000_000))

    /// What the sheet of a row with `status` lists as the app's access.
    static func granted(_ status: ConnectionStatus) -> [String]? {
        details.access(shownAs: status).map { DashConnectPermissionText.granted($0.granted, appLabel: "Yappr") }
    }

    static func sheet(
        _ item: ConnectionSheetItem,
        details: ConnectionDetails?,
        detailsFailed: Bool = false,
        granted: [String]? = nil,
        funding: [(title: String, value: String)]? = nil,
        fundingFailed: Bool = false,
        isBusy: Bool = false,
        message: ConnectionsScreenMessage? = nil
    ) -> ConnectionSheet {
        ConnectionSheet(
            item: item, details: details, detailsFailed: detailsFailed, granted: granted,
            withheld: DashConnectPermissionText.withheld, funding: funding, fundingFailed: fundingFailed,
            connectedAt: details?.connectedAt, isBusy: isBusy, message: message, onClose: {}, onDisconnect: {}, onRemove: {},
            takeDisconnectQuestion: { false }, disconnectQuestion: { false }, onScan: {}, onShowFundingLimitsInfo: {})
    }
}

#Preview("Loading") {
    ConnectionSheetPreview.sheet(ConnectionSheetPreview.item(.active), details: nil)
}

#Preview("Loaded") {
    ConnectionSheetPreview.sheet(
        ConnectionSheetPreview.item(.active), details: ConnectionSheetPreview.details,
        granted: ConnectionSheetPreview.granted(.active),
        funding: [(title: "App key", value: "0.004 DASH left of 0.01 DASH")])
}

#Preview("Details failed") {
    ConnectionSheetPreview.sheet(ConnectionSheetPreview.item(.active), details: nil, detailsFailed: true)
}

#Preview("Confirming, funding not read") {
    ConnectionSheetPreview.sheet(
        ConnectionSheetPreview.item(.confirming), details: ConnectionSheetPreview.details, fundingFailed: true)
}

#Preview("Not delivered, disconnecting") {
    ConnectionSheetPreview.sheet(
        ConnectionSheetPreview.item(.undelivered, name: "A Very Long Application Name That Wraps"),
        details: ConnectionSheetPreview.details, isBusy: true)
}

#Preview("Error message") {
    ConnectionSheetPreview.sheet(
        ConnectionSheetPreview.item(.active), details: ConnectionSheetPreview.details,
        message: ConnectionsScreenMessage(kind: .error, text: "Could not disconnect: the network did not answer."))
}

#Preview("Disconnected") {
    ConnectionSheetPreview.sheet(
        ConnectionSheetPreview.disconnected, details: ConnectionSheetPreview.details,
        granted: ConnectionSheetPreview.granted(.disconnected))
}

#Preview("Expired") {
    ConnectionSheetPreview.sheet(
        ConnectionSheetPreview.item(.expired), details: ConnectionSheetPreview.details,
        granted: ConnectionSheetPreview.granted(.expired))
}
