//
//  Created by Claude Code
//  Copyright © 2026 Dash Core Group. All rights reserved.
//
//  Licensed under the MIT License (the "License");
//  you may not use this file except in compliance with the License.
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

import DashUIKit
import SwiftDashSDK
import SwiftUI

/// Confirm-and-submit sheet for unbanning a PoSe-banned masternode: shows
/// what will be re-asserted, collects the evonode P2P port (and, when the
/// node pays an operator reward, the payout address), and walks the guided
/// shielded top-up when the wallet has no spendable DASH for the fee.
struct UnbanMasternodeSheet: View {
    @StateObject private var viewModel: MasternodeUnbanViewModel
    @Environment(\.dismiss) private var dismiss
    /// Called after a successful submit so the presenting detail screen can
    /// refresh its status badge.
    let onSubmitted: () -> Void

    init(record: PlatformMasternode, keySource: UnbanOperatorKeySource, onSubmitted: @escaping () -> Void) {
        _viewModel = StateObject(wrappedValue: MasternodeUnbanViewModel(record: record, keySource: keySource))
        self.onSubmitted = onSubmitted
    }

    var body: some View {
        DashUIKit.BottomSheet(
            title: String(localized: "Unban masternode",
                comment: "Masternodes › Unban sheet: sheet title, a verb phrase. Unban = make a masternode the network banned valid again."),
            showBackButton: .constant(false),
            background: Color(UIColor.systemGroupedBackground)
        ) {
            List {
                overviewSection
                if viewModel.isEvonode {
                    p2pPortSection
                }
                if viewModel.payoutAddressRequired {
                    payoutSection
                }
                fundingSection
                reviewToggleSection
                previewSection
                submitSection
            }
            .onAppear { viewModel.resumePendingIfAny() }
        }
    }

    private var overviewSection: some View {
        Section {
            MasternodeDetailRow(
                label: String(localized: "Masternode", comment: "Tools › Masternodes › Unban masternode: row title; the value is the name of the masternode to unban. A noun."),
                value: viewModel.record.label ?? viewModel.record.displayTitle)
            if let service = viewModel.record.serviceAddress {
                MasternodeDetailRow(
                    label: String(localized: "Service",
                        comment: "Masternodes › Unban sheet: row title; the value is the node's IP address and port. Service = where the node serves."),
                    value: service)
            }
            MasternodeCopyRow(label: "proTxHash", value: viewModel.record.proTxHashHex)
        } footer: {
            Text(String(
                localized: "Unbanning broadcasts a provider update signed with the operator key, re-asserting the service address shown above. The masternode returns to the valid list within a few blocks.",
                comment: "Masternodes › Unban sheet: note. Provider update = a transaction that updates a masternode's registration; operator = who runs it."))
        }
    }

    private var p2pPortSection: some View {
        Section {
            TextField("26656" as String, text: $viewModel.p2pPortText)
                .keyboardType(.numberPad)
        } header: {
            Text(String(localized: "Platform P2P port",
                comment: "Masternodes › Unban sheet: section title above the port number field. P2P = peer-to-peer, keep it; port = a network port number."))
        } footer: {
            Text(String(
                localized: "The masternode list doesn't carry an evonode's Platform P2P port, so it must be confirmed here. 26656 is the standard port — change it only if this node uses another.",
                comment: "Masternodes › Unban sheet: note under the port field. 26656 is a port number, keep it."))
        }
    }

    private var payoutSection: some View {
        Section {
            TextField(
                String(localized: "Operator payout address",
                    comment: "Masternodes › Unban sheet: placeholder of the field for the address that receives the operator's share of the masternode's rewards."),
                text: $viewModel.payoutAddressText)
                .font(.system(.footnote, design: .monospaced))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
        } header: {
            Text(String(localized: "Operator payout address",
                comment: "Masternodes › Unban sheet: section title above the field for the address that receives the operator's share of the masternode's rewards."))
        } footer: {
            Text(String(
                localized: "This masternode pays an operator reward, and the update replaces its payout address on-chain — confirm the address the operator reward should keep paying.",
                comment: "Masternodes › Unban sheet: note under the operator payout address field. On-chain = recorded in the blockchain."))
        }
    }

    @ViewBuilder
    private var fundingSection: some View {
        switch viewModel.phase {
        case .needsFunds:
            Section(String(localized: "Network fee",
                comment: "Tools › Unban masternode sheet: section title when the wallet has no Dash to pay the network fee. Fee = the charge for sending a transaction.")) {
                Text(String(
                    localized: "The wallet has no spendable DASH for the network fee.",
                    comment: "Masternodes › Unban sheet: text in the Network fee section when the wallet has no Dash to pay the fee of the unban transaction."))
                    .font(.caption)
                    .foregroundColor(Color.dash.secondaryText)
                if viewModel.canTopUp {
                    Button {
                        Task { await viewModel.topUpFromShielded() }
                    } label: {
                        Label(
                            String(localized: "Move \(viewModel.topUpAmountText) from shielded balance",
                                comment: "Masternodes › Unban sheet: button that moves Dash from the shielded (private) balance. %@ = the amount with its currency."),
                            systemImage: "shield.lefthalf.filled")
                            .foregroundColor(Color.dash.blue)
                    }
                    Text(String(
                        localized: "The transfer settles through the network's withdrawal queue — usually a few minutes. You can close this sheet and come back; the unban resumes where it left off.",
                        comment: "Masternodes › Unban sheet: note under the button that moves Dash from the shielded (private) balance to pay the fee."))
                        .font(.caption)
                        .foregroundColor(Color.dash.secondaryText)
                } else if let heldReason = viewModel.shieldedHoldReason {
                    // A transfer holds Shielded: the top-up comes back once a sync finds its notes (AC-17).
                    Text(heldReason.heldBannerText)
                        .font(.caption)
                        .foregroundColor(Color.dash.secondaryText)
                } else {
                    Text(String(
                        localized: "Receive some DASH to this wallet, or fund its shielded balance, then return here.",
                        comment: "Masternodes › Unban sheet: text when there is no Dash to move either. Shielded balance = the wallet's private balance."))
                        .font(.caption)
                        .foregroundColor(Color.dash.secondaryText)
                }
            }
        case .toppingUp:
            Section(String(localized: "Network fee",
                comment: "Tools › Unban masternode: section title while the network fee moves from the Shielded balance. Fee = the charge for a transaction.")) {
                HStack(spacing: 8) {
                    SwiftUI.ProgressView().scaleEffect(0.8)
                    Text(String(localized: "Moving funds from the shielded balance…",
                        comment: "Masternodes › Unban sheet: status next to a spinner while Dash moves from the shielded (private) balance to pay the fee."))
                        .foregroundColor(Color.dash.secondaryText)
                }
            }
        case .waitingForFunds:
            Section(String(localized: "Network fee",
                comment: "Tools › Unban masternode sheet: section title while funds for the network fee are arriving. Fee = the charge for sending a transaction.")) {
                HStack(spacing: 8) {
                    SwiftUI.ProgressView().scaleEffect(0.8)
                    Text(String(localized: "Funds are on the way…",
                        comment: "Masternodes › Unban sheet: status next to a spinner while the moved Dash is on its way to the wallet."))
                        .foregroundColor(Color.dash.secondaryText)
                }
                Text(String(
                    localized: "The withdrawal settles through the network's withdrawal queue — usually a few minutes. You can close this sheet; \"Complete unban\" appears on the masternode until it's done.",
                    comment: "Masternodes › Unban sheet: note while the moved Dash is on its way. Complete unban = a button's title, translate as there."))
                    .font(.caption)
                    .foregroundColor(Color.dash.secondaryText)
            }
        default:
            EmptyView()
        }
    }

    /// Opt-in review (off by default): with it on, Unban builds and signs
    /// the transaction and shows it instead of sending it.
    @ViewBuilder
    private var reviewToggleSection: some View {
        if viewModel.preview == nil {
            Section {
                Toggle(
                    String(localized: "Review transaction first",
                        comment: "Masternodes › Unban sheet: title of a switch: show the signed transaction for checking before it is sent."),
                    isOn: $viewModel.reviewBeforeBroadcast)
            } footer: {
                Text(String(
                    localized: "Build and sign the transaction and show it here, so you can check it before it's broadcast.",
                    comment: "Masternodes › Unban sheet: text under the Review transaction first switch. Broadcast = sent to the Dash network."))
            }
        }
    }

    @ViewBuilder
    private var previewSection: some View {
        if let preview = viewModel.preview {
            Section {
                MasternodeDetailRow(
                    label: String(localized: "Network fee",
                        comment: "Tools › Unban masternode sheet: label of the row with the network fee of the unban transaction. Fee = the charge for sending a transaction."),
                    value: preview.feeDuffs.formattedDashAmount)
                MasternodeDetailRow(
                    label: String(localized: "Size", comment: "Tools › Unban masternode sheet: label of the row with the transaction's size in bytes. Noun."),
                    value: String(localized: "\(preview.sizeBytes) bytes",
                        comment: "Masternodes › Unban sheet: value of the Size row of the transaction. %lld = the transaction's size in bytes."))
                MasternodeDetailRow(
                    label: String(localized: "Inputs", comment: "Masternodes › Unban sheet: row title, a noun: how many inputs (spent coins) the transaction has."),
                    value: "\(preview.inputCount)")
                ForEach(Array(preview.outputs.enumerated()), id: \.offset) { _, output in
                    MasternodeDetailRow(
                        label: String(
                            localized: "Change (transaction output)", defaultValue: "Change",
                            comment: "Masternode unban: an output of the unban transaction that returns change to the wallet"),
                        value: "\(output.amountDuffs.formattedDashAmount) → \(output.address)")
                }
            } header: {
                Text(String(localized: "Transaction",
                    comment: "Tools › Masternodes › Unban masternode: header of the section that lists the inputs and outputs of the unban transaction. A noun."))
            } footer: {
                Text(String(
                    localized: "This is the signed transaction, exactly as it will be broadcast.",
                    comment: "Masternodes › Unban sheet: note under the transaction preview. Broadcast = sent to the Dash network."))
            }

            Section(String(localized: "Provider update payload",
                comment: "Masternodes › Unban sheet: section title. Provider update = the transaction that updates a masternode; payload = its data.")) {
                ForEach(preview.payloadFields, id: \.label) { field in
                    MasternodeCopyRow(label: field.label, value: field.value)
                }
            }

            Section {
                DisclosureGroup(String(localized: "Raw transaction",
                    comment: "Tools › Unban masternode sheet: title of a section that expands to show the transaction as hexadecimal code.")) {
                    Text(preview.rawHex)
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
        }
    }

    @ViewBuilder
    private var submitSection: some View {
        Section {
            switch viewModel.phase {
            case .submitted(let txidHex):
                Label(
                    String(localized: "Unban submitted", comment: "Masternodes › Unban sheet: status after the unban transaction was sent to the network."),
                    systemImage: "checkmark.circle.fill")
                    .foregroundColor(.green)
                MasternodeCopyRow(label: "txid", value: txidHex)
                Text(String(
                    localized: "The masternode should return to the valid list within a few blocks. Refresh its details in a few minutes.",
                    comment: "Masternodes › Unban sheet: note after the unban transaction was sent. Valid list = the network's list of masternodes in good standing."))
                    .font(.caption)
                    .foregroundColor(Color.dash.secondaryText)
                Button(String(localized: "Done",
                    comment: "Tools › Unban masternode sheet: button after the transaction was submitted; closes the sheet. Adjective/interjection, finished.")) {
                    onSubmitted()
                    dismiss()
                }
            case .submitting:
                HStack(spacing: 8) {
                    SwiftUI.ProgressView().scaleEffect(0.8)
                    Text(String(localized: "Broadcasting…",
                        comment: "Masternodes › Unban sheet: label of the main button while the transaction is sent to the network, next to a spinner."))
                }
                .frame(maxWidth: .infinity)
            case .previewing:
                Button {
                    Task { await viewModel.broadcastReviewed() }
                } label: {
                    Text(String(localized: "Broadcast", comment: "Masternodes › Unban sheet: button, a verb: send the reviewed transaction to the Dash network."))
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity)
                }
                Button(role: .destructive) {
                    viewModel.discardReviewed()
                } label: {
                    Text(String(localized: "Discard", comment: "Masternodes › Unban sheet: destructive button, a verb: throw away the reviewed transaction without sending it."))
                        .frame(maxWidth: .infinity)
                }
            default:
                Button {
                    Task { await viewModel.submit() }
                } label: {
                    Text(String(localized: "Unban",
                        comment: "Masternodes › Unban sheet: main button, a verb: build, sign and send the unban transaction. Unban = make the masternode valid again."))
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity)
                }
                .disabled(!viewModel.canSubmit)
            }
        } footer: {
            if let error = viewModel.errorText {
                Text(error).foregroundColor(.red)
            }
        }
    }
}
