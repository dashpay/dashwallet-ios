//
//  RawTransactionView.swift
//  DashWallet
//

import SwiftUI
import DashUIKit
import UIKit

// MARK: - RawTransactionViewModel

/// Loads and holds the consensus-decoded transaction for the inspector.
@MainActor
final class RawTransactionViewModel: ObservableObject {
    enum State {
        case loading
        case loaded(RawTransactionDetails)
        /// Row missing or bytes unparseable — shown honestly, never guessed.
        case unavailable
    }

    @Published private(set) var state: State = .loading

    private let txidWire: Data

    init(txidWire: Data) {
        self.txidWire = txidWire
    }

    func load() {
        guard case .loading = state else { return }
        if let details = RawTransactionInspector.load(txidWire: txidWire) {
            state = .loaded(details)
        } else {
            state = .unavailable
        }
    }

    func copyToPasteboard(_ value: String) {
        UIPasteboard.general.string = value
    }
}

// MARK: - RawTransactionView

/// Full transaction inspector: every consensus field of the stored raw
/// transaction — version/type, locktime, all inputs (outpoints, scriptSigs,
/// sequences), all outputs (values, addresses, OP_RETURN contents, scripts),
/// the DIP-2 special payload when present, and the raw hex. Every hex blob
/// is tap-to-copy.
struct RawTransactionView: View {
    @StateObject private var viewModel: RawTransactionViewModel
    @State private var copiedFeedback = false

    init(txidWire: Data) {
        _viewModel = StateObject(wrappedValue: RawTransactionViewModel(txidWire: txidWire))
    }

    var body: some View {
        Group {
            switch viewModel.state {
            case .loading:
                SwiftUI.ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .unavailable:
                unavailableBody
            case .loaded(let details):
                loadedBody(details)
            }
        }
        .background(Color.dash.primaryBackground)
        .onAppear { viewModel.load() }
        .overlay(alignment: .bottom) {
            if copiedFeedback {
                Text(String(localized: "Copied", comment: "Shown after something is copied to the clipboard. A past participle: it has been copied."))
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(Color.dash.whiteText)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.dash.black.opacity(0.75)))
                    .padding(.bottom, 24)
                    .transition(.opacity)
            }
        }
    }

    private var unavailableBody: some View {
        VStack(spacing: 8) {
            Image(systemName: "doc.questionmark")
                .font(.system(size: 34))
                .foregroundColor(Color.dash.secondaryText)
            Text(String(localized: "Raw transaction unavailable", comment: "Transaction details › Raw transaction: title shown when the transaction's raw data is not available."))
                .font(.subheadline)
                .foregroundColor(.dash.secondaryText)
            Text(String(localized: "This transaction's raw bytes are not stored on this device.",
                comment: "Transaction details › Raw transaction: text under 'Raw transaction unavailable'."))
                .font(.caption)
                .foregroundColor(.dash.tertiaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func loadedBody(_ details: RawTransactionDetails) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                overviewCard(details)

                sectionHeader(String(format: String(localized: "Inputs (%d)",
                    comment: "Transaction details › Raw transaction: section header of the inputs (the coins spent). %d = the number of inputs."), details.inputs.count))
                ForEach(details.inputs, id: \.index) { input in
                    inputCard(input)
                }

                sectionHeader(String(format: String(localized: "Outputs (%d)",
                    comment: "Transaction details › Raw transaction: section header of the outputs (where coins go). %d = the number of outputs."), details.outputs.count))
                ForEach(details.outputs, id: \.index) { output in
                    outputCard(output)
                }

                if let payload = details.extraPayload {
                    sectionHeader(String(localized: "Special payload",
                        comment: "Transaction details › Raw transaction: section header of the extra data that special Dash transactions carry (e.g. a masternode registration)."))
                    payloadCard(details: details, payload: payload)
                }

                sectionHeader(String(localized: "Raw transaction",
                    comment: "Transaction details › Raw transaction: screen title and section header of the transaction's raw data in hexadecimal."))
                hexCard(details.rawHex)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
    }

    // MARK: - Cards

    private func overviewCard(_ details: RawTransactionDetails) -> some View {
        card {
            copyableRow(label: String(localized: "Transaction ID",
                comment: "Transaction details › Raw transaction: row label of the transaction's ID (its hash)."), value: details.txidDisplayHex, monospaced: true)
            divider
            plainRow(label: String(localized: "Version",
                comment: "Transaction details › Raw transaction: row label of the transaction format's version number, a noun."), value: "\(details.version)")
            if let typeName = details.typeName {
                divider
                plainRow(label: String(localized: "Type",
                    comment: "Raw transaction details: row title; the value is the transaction's type (e.g. ProUpServTx). A noun."), value: "\(typeName) (\(details.typeRaw))")
            }
            divider
            plainRow(label: String(localized: "Size", comment: "Transaction details › Raw transaction: row label of the transaction's size in bytes, a noun."),
                     value: String(localized: "\(details.sizeBytes) bytes",
                comment: "Transaction details › Raw transaction: value of the Size row. %lld = the size of the transaction in bytes."))
            divider
            plainRow(label: String(localized: "Locktime",
                comment: "Raw transaction: row label of the lock time, a technical field (earliest block or time to mine it)."), value: "\(details.lockTime)")
            if let height = details.blockHeight {
                divider
                plainRow(label: String(localized: "Block height", comment: "Row label of a block height, the number of the block in the blockchain."), value: "\(height)")
            }
            if let fee = details.feeDuffs {
                divider
                plainRow(label: String(localized: "Network fee",
                    comment: "Raw transaction: row label of the fee paid to the Dash network for this transaction."), value: fee.formattedDashAmountWithoutCurrencySymbol)
            }
        }
    }

    private func inputCard(_ input: RawTransactionDetails.Input) -> some View {
        card {
            if input.isCoinbase {
                plainRow(label: String(format: String(localized: "Input %d",
                    comment: "Transaction details › Raw transaction: title of an input's card. %d = the input's number (from 0)."), input.index),
                         value: String(localized: "Coinbase (new coins)",
                             comment: "Transaction details › Raw transaction: value for an input that spends no earlier coin and creates new coins (the miner's reward)."))
            } else {
                copyableRow(
                    label: String(format: String(localized: "Input %d — outpoint",
                        comment: "Raw transaction: title of an input's card; outpoint = the earlier output it spends. %d = input number (from 0)."), input.index),
                    value: "\(input.prevTxidDisplayHex):\(input.prevVout)",
                    monospaced: true)
            }
            if let address = input.address {
                divider
                copyableRow(label: String(localized: "Address",
                    comment: "Transaction details › raw transaction: title of the row with the Dash address of an input or output. A noun."), value: address, monospaced: true)
            }
            if let amount = input.amountDuffs {
                divider
                plainRow(label: String(localized: "Amount",
                    comment: "Transaction details › Raw transaction: input row title, a noun: the Dash the input spends."), value: amount.formattedDashAmountWithoutCurrencySymbol)
            }
            divider
            plainRow(label: String(localized: "Sequence", comment: "Transaction details › Raw transaction: row label of an input's sequence number, a technical field."),
                     value: String(format: "0x%08x", input.sequence))
            if !input.scriptSig.isEmpty {
                divider
                copyableRow(label: String(localized: "Script signature",
                    comment: "Transaction details › Raw transaction: row label of an input's script signature (scriptSig), a technical field."),
                            value: input.scriptSig.map { String(format: "%02x", $0) }.joined(),
                            monospaced: true)
            }
        }
    }

    private func outputCard(_ output: RawTransactionDetails.Output) -> some View {
        card {
            plainRow(label: String(format: String(localized: "Output %d",
                comment: "Transaction details › Raw transaction: title of an output's card. %d = the output's number (from 0)."), output.index),
                     value: output.valueDuffs.formattedDashAmountWithoutCurrencySymbol)
            switch output.kind {
            case .standard(let address):
                divider
                copyableRow(label: String(localized: "Address",
                    comment: "Transaction details › raw transaction: title of the row with the Dash address of an input or output. A noun."), value: address, monospaced: true)
            case .opReturn(let data):
                divider
                copyableRow(label: "OP_RETURN",
                            value: data.map { String(format: "%02x", $0) }.joined(),
                            monospaced: true)
                if let text = Self.printableASCII(data) {
                    divider
                    plainRow(label: String(localized: "As text",
                        comment: "Transaction details › Raw transaction: row label of an output's data shown as readable text."), value: text)
                }
            case .nonStandard:
                divider
                plainRow(label: String(localized: "Script type", comment: "Transaction details › Raw transaction: row label of the kind of an output's script, a technical field."),
                         value: String(localized: "Non-standard",
                             comment: "Transaction details › Raw transaction: value of 'Script type' for an output whose script is not of a standard kind, an adjective."))
            }
            divider
            copyableRow(label: String(localized: "Script", comment: "Transaction details › Raw transaction: row label of an output's script (scriptPubKey), a technical field."),
                        value: output.scriptPubKey.map { String(format: "%02x", $0) }.joined(),
                        monospaced: true)
        }
    }

    private func payloadCard(details: RawTransactionDetails, payload: Data) -> some View {
        card {
            if let typeName = details.typeName {
                plainRow(label: String(localized: "Type",
                    comment: "Raw transaction details: row title; the value is the transaction's type (e.g. ProUpServTx). A noun."), value: typeName)
                divider
            }
            plainRow(label: String(localized: "Size", comment: "Transaction details › Raw transaction: row label of the special data's size in bytes, a noun."),
                     value: String(localized: "\(payload.count) bytes",
                comment: "Transaction details › Raw transaction: value of the Size row of the special transaction's payload (its extra data). %lld = the size in bytes."))
            ForEach(Array(details.payloadFields.enumerated()), id: \.offset) { _, field in
                divider
                plainRow(label: field.label, value: field.value)
            }
            divider
            copyableRow(label: String(localized: "Payload hex", comment: "Transaction details › Raw transaction: row label of the special data in hexadecimal."),
                        value: payload.map { String(format: "%02x", $0) }.joined(),
                        monospaced: true)
        }
    }

    private func hexCard(_ hex: String) -> some View {
        card {
            Button(action: { copy(hex) }) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(String(localized: "Tap to copy", comment: "Transaction details › Raw transaction: hint above the raw hexadecimal data, a tap copies it."))
                            .font(.caption)
                            .foregroundColor(.dash.secondaryText)
                        Spacer()
                        Image(systemName: "doc.on.doc")
                            .font(.caption)
                            .foregroundColor(.dash.blue)
                    }
                    Text(hex)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.dash.primaryText)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Row pieces

    private func card(@ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.dash.gray300.opacity(0.3))
            .frame(height: 1)
    }

    private func plainRow(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption)
                .foregroundColor(.dash.secondaryText)
            Text(value)
                .font(.footnote)
                .foregroundColor(.dash.primaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func copyableRow(label: String, value: String, monospaced: Bool) -> some View {
        Button(action: { copy(value) }) {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(label)
                        .font(.caption)
                        .foregroundColor(.dash.secondaryText)
                    Spacer()
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10))
                        .foregroundColor(.dash.blue)
                }
                Text(value)
                    .font(monospaced ? .system(size: 12, design: .monospaced) : .footnote)
                    .foregroundColor(.dash.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.footnote.weight(.semibold))
            .foregroundColor(.dash.secondaryText)
            .padding(.top, 4)
    }

    // MARK: - Actions

    private func copy(_ value: String) {
        viewModel.copyToPasteboard(value)
        withAnimation { copiedFeedback = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            withAnimation { copiedFeedback = false }
        }
    }

    /// The data rendered as ASCII when every byte is printable — shown for
    /// OP_RETURN payloads that are actually text. Nil otherwise (no lossy
    /// best-effort rendering of binary data).
    static func printableASCII(_ data: Data) -> String? {
        guard !data.isEmpty, data.allSatisfy({ $0 >= 0x20 && $0 < 0x7f }) else { return nil }
        return String(bytes: data, encoding: .ascii)
    }
}
