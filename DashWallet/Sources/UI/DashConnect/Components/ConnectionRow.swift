//
//  ConnectionRow.swift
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

/// One app on the Connections page: its name and website, which open the
/// connection's sheet, and the action its status allows (ADR-0019).
/// Disconnect opens the sheet too, which asks first; Remove takes a Refused
/// row off the list without a PIN; Reconnect opens the scanner for a new
/// request.
struct ConnectionRow: View {
    let item: ConnectionSheetItem
    let onOpen: () -> Void
    let onDisconnect: () -> Void
    let onRemove: () -> Void
    let onReconnect: () -> Void

    /// What a row offers, read from the state-to-actions table.
    static func actions(for status: ConnectionStatus) -> Set<AppConnect.RowAction> {
        AppConnect.StateActions.row(for: status).actions
    }

    var body: some View {
        HStack(spacing: 20) {
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name)
                        .dashFont(.callout)
                        .foregroundStyle(Color.dash.primaryText)
                        .lineLimit(1)

                    if !item.url.isEmpty {
                        Text(item.url)
                            .dashFont(.caption1)
                            .foregroundStyle(Color.dash.tertiaryText)
                            .lineLimit(1)
                    }

                    // Only a Disconnected row carries the mark (ADR-0019 badge unchanged).
                    if item.status == .disconnected, item.entry?.responseMayRemain == true {
                        Text(String(
                            localized: "Response may still be on Platform",
                            comment: "DashConnect: on a disconnected app's row whose response the wallet has not seen deleted yet"))
                            .dashFont(.caption1)
                            .foregroundStyle(Color.dash.orange)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 14)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)

            action
        }
        .padding(.trailing, 14)
    }

    /// One button: Reconnect where the table allows it (a disconnected app,
    /// and an expired one as in Figma, whose sheet offers Disconnect too),
    /// else Disconnect, else Remove.
    @ViewBuilder
    private var action: some View {
        let actions = Self.actions(for: item.status)
        if actions.contains(.reconnect) {
            DashUIKit.DashButton(
                text: String(localized: "Reconnect",
                    comment: "DashConnect › Connections: button, a verb, that connects an app again by scanning its new QR code; on a list row and the details sheet."),
                size: .small, style: .tintedBlue, action: onReconnect)
                .fixedSize()
                .accessibilityLabel(Text(String(localized: "Reconnect \(item.name)",
                    comment: "DashConnect › Connections screen: VoiceOver label of a list row's Reconnect button. %@ = the app's name.")))
        } else if actions.contains(.disconnect) {
            disconnectButton
        } else if actions.contains(.remove) {
            removeButton
        }
    }

    private var disconnectButton: some View {
        DashUIKit.DashButton(
            text: String(localized: "Disconnect", comment: "DashConnect › Connections: button, a verb, that ends an app's connection and turns off its keys."),
            size: .small, style: .tintedGray, action: onDisconnect)
            .fixedSize()
            .accessibilityLabel(Text(String(localized: "Disconnect \(item.name)",
                comment: "DashConnect › Connections screen: VoiceOver label of a list row's Disconnect button. %@ = the app's name.")))
    }

    private var removeButton: some View {
        DashUIKit.DashButton(
            text: String(localized: "Remove", comment: "DashConnect › Connections: button, a verb, that takes a refused connection off the list; nothing changes on the network."),
            size: .small, style: .tintedGray, action: onRemove)
            .fixedSize()
            .accessibilityLabel(Text(String(localized: "Remove",
                comment: "DashConnect › Connections: button, a verb, that takes a refused connection off the list; nothing changes on the network.")))
    }
}

private func previewItem(
    _ id: String, name: String = "Example App", url: String = "example.org", _ status: ConnectionStatus
) -> ConnectionSheetItem {
    ConnectionSheetItem(id: id, name: name, url: url, status: status, connection: nil, entry: nil, scope: nil)
}

#Preview("Statuses") {
    VStack(spacing: 2) {
        ForEach(ConnectionStatus.allCases, id: \.self) { status in
            ConnectionRow(item: previewItem("\(status)", status), onOpen: {}, onDisconnect: {}, onRemove: {}, onReconnect: {})
        }
    }
    .background(Color.dash.secondaryBackground)
}

#Preview("Long name, no website") {
    ConnectionRow(
        item: previewItem("long", name: "A Very Long Application Name That Does Not Fit On One Line", url: "", .active),
        onOpen: {}, onDisconnect: {}, onRemove: {}, onReconnect: {})
    .background(Color.dash.secondaryBackground)
}

#Preview("Disconnected, response may remain") {
    ConnectionRow(
        item: disconnectedItem("disconnected", name: "Example App"),
        onOpen: {}, onDisconnect: {}, onRemove: {}, onReconnect: {})
    .background(Color.dash.secondaryBackground)
}

#Preview("Disconnected, response may remain, long name") {
    ConnectionRow(
        item: disconnectedItem(
            "disconnected-long", name: String(repeating: "Extremely Long Application Name ", count: 4)),
        onOpen: {}, onDisconnect: {}, onRemove: {}, onReconnect: {})
    .background(Color.dash.secondaryBackground)
}

/// A Disconnected row as the page lists it: from its entry, whose response
/// may still be on Platform.
private func disconnectedItem(_ id: String, name: String) -> ConnectionSheetItem {
    var entry = DisconnectedConnection(
        id: id, name: name, url: "example.org", identityId: nil, username: nil,
        disconnectedAt: Date(timeIntervalSince1970: 1_754_232_520), access: nil)
    entry.responseMayRemain = true
    return ConnectionSheetItem(
        id: id, name: name, url: entry.url, status: .disconnected, connection: nil, entry: entry, scope: nil)
}

#Preview("Refused") {
    ConnectionRow(item: previewItem("refused", .refused), onOpen: {}, onDisconnect: {}, onRemove: {}, onReconnect: {})
    .background(Color.dash.secondaryBackground)
}
