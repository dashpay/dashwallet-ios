//
//  AppSignDescription.swift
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

import Foundation
import SwiftDashSDK

/// A `dashpay://sign` request in plain words, for its approval sheet. What
/// the words do not cover is in `decodedFields`, which the sheet has to show.
struct AppSignDescription: Equatable {
    struct Line: Equatable {
        let title: String
        let value: String
        /// The whole value, for the user to copy, when `value` is shortened.
        var whole: String?
        /// The amount `value` shows in DASH.
        var credits: UInt64?
        /// The identity `value` is the id of.
        var identity: Data?
    }

    /// One thing the request does: a key added, a document changed.
    struct Action: Equatable {
        let title: String
        let lines: [Line]
    }

    /// The decoded fields of one action, or of the whole transition when it
    /// has no `title`.
    struct Fields: Equatable {
        let title: String?
        let lines: [String]
    }

    /// What approving does, in one line.
    let title: String
    let actions: [Action]
    let decodedFields: [Fields]
    /// Whether `actions` say everything the request asks for.
    let isComplete: Bool
    /// Whether the request may be approved from what is on the sheet: the
    /// words say it all, or there are decoded fields for what they do not.
    /// Not when it turns off a key that nothing is known of.
    let canBeShown: Bool
    /// Percentage the app added to the processing fee; 0 for none.
    let feeIncrease: UInt16

    /// `identityKeys` are the keys of the identity that signs, to describe
    /// the ones the request turns off or gives new limits. `moves` are the
    /// credits it sends away and `keyLimits` the limits it gives, for the kinds
    /// the SDK only decodes.
    init(
        _ summary: ManagedPlatformWallet.ParsedStateTransition,
        identityKeys: [UInt32: AppSignIdentityKey] = [:], moves: [AppSignMove] = [], keyLimits: AppSignKeyLimits? = nil
    ) {
        var fields: [Fields] = []
        switch summary.kind {
        case .creditTransfer(let transfer):
            let amount = PlatformCreditsFormatter.dashString(transfer.amount)
            title = String(
                localized: "Send \(amount)",
                comment: "DashConnect › Sign a request: the sheet's title and the title of an action, a verb: credits go to another identity or address. %@ = an amount with its unit, e.g. 0.5 DASH")
            actions = [Action(
                title: String(localized: "Send from your identity balance", comment: "DashConnect sign: a credit transfer"),
                lines: [
                    Self.amountLine(Self.amountTitle, transfer.amount),
                    Self.identityLine(Self.recipientTitle, transfer.recipientId),
                ])]
        case .identityUpdate(let update):
            title = String(localized: "Change your identity's keys", comment: "DashConnect sign: the sheet's title")
            actions = update.addPublicKeys.map(Self.added) + update.disablePublicKeyIds.map {
                Self.turnedOff($0, key: identityKeys[$0])
            }
        case .batch(let batch):
            actions = batch.transitions.map(Self.action)
            title = actions.count == 1
                ? actions[0].title
                : String(localized: "Approve these actions", comment: "DashConnect sign: the sheet's title over a list of what the request does")
            for (index, row) in batch.transitions.enumerated() {
                guard !row.complete || row.details != nil else { continue }
                fields.append(Fields(
                    title: actions.count == 1 ? nil : "\(index + 1). \(actions[index].title)",
                    lines: AppSignDecodedText.lines(row.details ?? "")))
            }
        case .dataContractCreate(let contract):
            title = String(localized: "Create a data contract", comment: "DashConnect sign: the sheet's title")
            actions = [Self.contract(contract, title: String(
                localized: "New data contract",
                comment: "DashConnect › Sign a request: heading over the details of a data contract that the request creates"))]
        case .dataContractUpdate(let contract):
            title = String(localized: "Change a data contract", comment: "DashConnect sign: the sheet's title")
            actions = [Self.contract(contract, title: String(
                localized: "Changed data contract",
                comment: "DashConnect › Sign a request: heading over the details of a data contract that the request changes. Changed: an adjective"))]
        case .other where !moves.isEmpty:
            title = Self.title(of: moves)
            actions = moves.map(Self.action)
        case .other:
            if let keyLimits {
                let change = Self.limited(keyLimits, key: identityKeys[keyLimits.keyId])
                title = change.title
                actions = [change]
            } else {
                title = String(localized: "Sign a request", comment: "DashConnect sign: the sheet's title for a request the wallet has no words for")
                actions = [Action(
                    title: String(
                        localized: "This wallet has no description for this kind of request. Read its decoded fields before you approve.",
                        comment: "DashConnect › Sign a request: warning in place of a description. Decoded fields = the raw content shown below"),
                    lines: [Line(
                        title: String(localized: "Kind", comment: "DashConnect sign: the technical name of a request's kind"),
                        value: AppSignText.escaped(summary.kindName))])]
            }
        }
        if let details = summary.details {
            fields.append(Fields(title: nil, lines: AppSignDecodedText.lines(details)))
        }
        decodedFields = fields
        isComplete = summary.complete
        let isCovered = summary.complete || summary.details?.isEmpty == false
        switch summary.kind {
        case .batch(let batch):
            canBeShown = batch.transitions.allSatisfy { $0.complete || $0.details?.isEmpty == false }
        case .identityUpdate(let update):
            canBeShown = isCovered && update.disablePublicKeyIds.allSatisfy { identityKeys[$0] != nil }
        case .creditTransfer, .dataContractCreate, .dataContractUpdate, .other:
            canBeShown = isCovered
        }
        feeIncrease = summary.userFeeIncrease
    }

    static func amountLine(_ title: String, _ credits: UInt64) -> Line {
        Line(title: title, value: PlatformCreditsFormatter.dashString(credits), credits: credits)
    }

    private static func identityLine(_ title: String, _ id: Data) -> Line {
        Line(title: title, value: id.toBase58String(), identity: id)
    }

    /// The identities on the other side, each once.
    var identities: [Data] {
        actions.flatMap(\.lines).compactMap(\.identity).reduce(into: []) { found, id in
            if !found.contains(id) { found.append(id) }
        }
    }

    // MARK: - Moving credits

    private static func title(of moves: [AppSignMove]) -> String {
        let amount = PlatformCreditsFormatter.dashString(moves.reduce(0) { $0.addingClamped($1.credits) })
        switch moves[0].destination {
        case .identity, .platformAddress:
            return String(
                localized: "Send \(amount)",
                comment: "DashConnect › Sign a request: the sheet's title and the title of an action, a verb: credits go to another identity or address. %@ = an amount with its unit, e.g. 0.5 DASH")
        case .coreAddress, .registeredPayout:
            return String(
                localized: "Withdraw \(amount)",
                comment: "DashConnect › Sign a request: title of an action, a verb: credits leave the identity for a Dash address. %@ = an amount with its unit, e.g. 0.5 DASH")
        case .shielded:
            return String(
                localized: "Move \(amount) to a shielded address",
                comment: "DashConnect › Sign a request: title of an action, a verb: credits move to the private Shielded balance of someone. %@ = an amount with its unit, e.g. 0.5 DASH")
        }
    }

    private static func action(_ move: AppSignMove) -> Action {
        let recipient: Line?
        switch move.destination {
        case .identity(let id):
            recipient = identityLine(recipientTitle, id)
        case .platformAddress(let address), .coreAddress(let address):
            recipient = Line(title: recipientTitle, value: address)
        case .registeredPayout:
            recipient = Line(title: recipientTitle, value: String(
                localized: "The payout address registered for this identity",
                comment: "DashConnect sign: a withdrawal that names no address of its own"))
        case .shielded:
            recipient = Line(title: recipientTitle, value: String(
                localized: "A shielded address the wallet cannot see",
                comment: "DashConnect sign: the recipient is encrypted in the request"))
        }
        return Action(
            title: String(localized: "Send from your identity balance", comment: "DashConnect sign: a credit transfer"),
            lines: [amountLine(amountTitle, move.credits), recipient].compactMap { $0 })
    }

    // MARK: - Keys

    private static func added(_ key: ManagedPlatformWallet.IdentityPubkey) -> Action {
        Action(
            title: String(
                localized: "Add key \(String(key.keyId))",
                comment: "DashConnect › Sign a request: title of an action: a public key is added to the identity. %@ = the key's number"),
            lines: keyLines(
                purpose: key.purpose, level: key.securityLevel, bounds: key.contractBounds,
                totalBudget: key.totalBudget, expiresAt: key.expiresAt)
                + [
                    Line(title: String(localized: "Key type", comment: "DashConnect sign: a key's algorithm"), value: key.keyType.name),
                    publicKeyLine(key.pubkeyBytes),
                    Line(
                        title: String(localized: "Read-only", comment: "Identities: a public key's flag"),
                        value: key.readOnly ? String(localized: "Yes", comment: "") : String(localized: "No", comment: "")),
                ])
    }

    /// A public key in full, which tells it from any other; the post-quantum
    /// ones are thousands of characters, and are shortened.
    private static func publicKeyLine(_ key: Data) -> Line {
        let title = String(
            localized: "Public key",
            comment: "Identities › Key details and DashConnect › Sign a request: label of the key itself, shown as text")
        let hex = key.hexEncodedString()
        guard key.count > 64 else { return Line(title: title, value: hex) }
        return Line(title: title, value: DashConnectIdentifierFormatting.truncateMiddle(hex, prefix: 32, suffix: 32), whole: hex)
    }

    private static func turnedOff(_ id: UInt32, key: AppSignIdentityKey?) -> Action {
        Action(
            title: String(
                localized: "Turn off key \(String(id))",
                comment: "DashConnect › Sign a request: title of an action, a verb: a key of the identity stops working for good. %@ = the key's number"),
            lines: key.map {
                keyLines(
                    purpose: $0.purpose, level: $0.securityLevel, bounds: $0.bounds,
                    totalBudget: $0.totalBudget, expiresAt: $0.expiresAt)
            } ?? [])
    }

    /// New limits, each with the one it replaces when the wallet knows that.
    private static func limited(_ limits: AppSignKeyLimits, key: AppSignIdentityKey?) -> Action {
        let unchanged = String(
            localized: "Stays as it is",
            comment: "DashConnect › Sign a request: in place of a new spending limit or expiry of a key that the request does not change")
        var lines = key.map { scopeLines(purpose: $0.purpose, level: $0.securityLevel, bounds: $0.bounds) } ?? []
        lines.append(budgetLine(limits.totalBudget, none: unchanged))
        if limits.totalBudget != nil, let current = key?.totalBudget {
            lines.append(amountLine(String(
                localized: "Current spending limit",
                comment: "DashConnect › Sign a request: label of the amount a key may spend in total until now, under the higher one that the request gives it"), current))
        }
        lines.append(expiryLine(limits.expiresAt.map(dateAndTime) ?? unchanged))
        if limits.expiresAt != nil, let current = key?.expiresAt {
            lines.append(Line(
                title: String(
                    localized: "Current expiry",
                    comment: "DashConnect › Sign a request: label of the date on which a key stops working until now, under the later one that the request gives it"),
                value: dateAndTime(current)))
        }
        return Action(
            title: String(
                localized: "Change the limits of key \(String(limits.keyId))",
                comment: "DashConnect › Sign a request: title of an action, a verb: a key of the identity may spend more, or works for longer. %@ = the key's number"),
            lines: lines)
    }

    private static func keyLines(
        purpose: KeyPurpose, level: SecurityLevel, bounds: ManagedPlatformWallet.ContractBounds?,
        totalBudget: UInt64?, expiresAt: UInt64?
    ) -> [Line] {
        scopeLines(purpose: purpose, level: level, bounds: bounds) + [
            budgetLine(totalBudget, none: String(
                localized: "No limit", comment: "DashConnect connection sheet: a key with no spending limit")),
            expiryLine(expiresAt.map { DashConnectPermissionText.expiryFormatter.string(from: date($0)) }
                ?? String(localized: "Never", comment: "DashConnect sign: a key without an expiry")),
        ]
    }

    private static func budgetLine(_ credits: UInt64?, none: String) -> Line {
        Line(
            title: String(localized: "Spending limit", comment: "DashConnect sign: a key's budget"),
            value: credits.map(PlatformCreditsFormatter.dashString) ?? none, credits: credits)
    }

    private static func expiryLine(_ value: String) -> Line {
        Line(title: String(localized: "Expires", comment: "DashConnect sign: when a key stops working"), value: value)
    }

    private static func date(_ milliseconds: UInt64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1000)
    }

    static func dateAndTime(_ milliseconds: UInt64) -> String {
        date(milliseconds).formatted(date: .abbreviated, time: .shortened)
    }

    private static func scopeLines(
        purpose: KeyPurpose, level: SecurityLevel, bounds: ManagedPlatformWallet.ContractBounds?
    ) -> [Line] {
        [
            Line(title: String(localized: "Key use", comment: "DashConnect sign: a key's purpose"), value: name(of: purpose)),
            Line(title: String(
                localized: "Security level",
                comment: "DashConnect › Sign a request: label of a key's security level, e.g. Critical or High"), value: name(of: level)),
            Line(title: String(localized: "Works for", comment: "DashConnect sign: what a key is limited to"), value: text(of: bounds)),
        ]
    }

    static func name(of purpose: KeyPurpose) -> String {
        switch purpose {
        case .authentication: return String(localized: "Authentication", comment: "DashConnect sign: what a key is for")
        case .encryption: return String(localized: "Encryption", comment: "DashConnect sign: what a key is for")
        case .decryption: return String(localized: "Decryption", comment: "DashConnect sign: what a key is for")
        case .transfer: return String(localized: "Transfer of credits", comment: "DashConnect sign: what a key is for")
        case .system: return String(localized: "System", comment: "DashConnect sign: what a key is for")
        case .voting: return String(localized: "Voting", comment: "DashConnect sign: what a key is for")
        case .owner: return String(localized: "Masternode owner", comment: "DashConnect sign: what a key is for")
        }
    }

    static func name(of level: SecurityLevel) -> String {
        switch level {
        case .master: return String(localized: "Master", comment: "DashConnect sign: a key's security level")
        case .critical: return String(localized: "Critical", comment: "DashConnect sign: a key's security level")
        case .high: return String(localized: "High", comment: "DashConnect sign: a key's security level")
        case .medium: return String(localized: "Medium", comment: "DashConnect sign: a key's security level")
        }
    }

    private static func text(of bounds: ManagedPlatformWallet.ContractBounds?) -> String {
        switch bounds {
        case nil:
            return String(localized: "Everything your identity can do at this level", comment: "DashConnect sign: a key with no bounds")
        case .singleContract(let id):
            return String(
                localized: "The contract \(id.toBase58String())",
                comment: "DashConnect › Sign a request: what a key is limited to. Contract = a data contract on Dash Platform. %@ = its id")
        case .singleContractDocumentType(let id, let name):
            return String(
                localized: "\"\(AppSignText.escaped(name))\" documents of the contract \(id.toBase58String())",
                comment: "DashConnect › Sign a request: what a key is limited to. %@ = the technical name of the document type, %@ = the id of a data contract")
        case .contractGroup(let id):
            return String(
                localized: "Every contract in the group \(id.toBase58String()), also ones added later",
                comment: "DashConnect › Sign a request: what a key is limited to. Contract = a data contract. %@ = the id of the contract group")
        }
    }

    // MARK: - Documents and tokens

    private static func action(_ row: ManagedPlatformWallet.ParsedBatchedTransition) -> Action {
        switch row {
        case .document(let document): return action(document)
        case .token(let token): return action(token)
        }
    }

    private static func action(_ document: ManagedPlatformWallet.ParsedBatchedTransition.Document) -> Action {
        let type = AppSignText.escaped(document.documentType)
        let votingFund = AppSignFeeEstimate.votingFund(in: document.details)
        let title: String
        var recipientTitle = Self.recipientTitle
        switch document.action {
        case "Create":
            title = String(
                localized: "Create a \"\(type)\" document",
                comment: "DashConnect › Sign a request: title of an action, a verb. %@ = the technical name of the document type, e.g. \"domain\"")
        case "Replace":
            title = String(
                localized: "Change a \"\(type)\" document",
                comment: "DashConnect › Sign a request: title of an action, a verb. %@ = the technical name of the document type, e.g. \"domain\"")
        case "Delete", "IndexOnlyDelete":
            title = String(
                localized: "Delete a \"\(type)\" document",
                comment: "DashConnect › Sign a request: title of an action, a verb. %@ = the technical name of the document type, e.g. \"domain\"")
        case "Transfer":
            title = String(
                localized: "Give away a \"\(type)\" document",
                comment: "DashConnect › Sign a request: title of an action, a verb: the document gets a new owner, without a price. %@ = the technical name of the document type, e.g. \"domain\"")
            recipientTitle = String(localized: "New owner", comment: "DashConnect sign: who gets a document")
        case "Purchase":
            title = String(
                localized: "Buy a \"\(type)\" document",
                comment: "DashConnect › Sign a request: title of an action, a verb. %@ = the technical name of the document type, e.g. \"domain\"")
        case "UpdatePrice":
            title = String(
                localized: "Set the price of a \"\(type)\" document",
                comment: "DashConnect › Sign a request: title of an action, a verb: the price at which others can buy it. %@ = the technical name of the document type, e.g. \"domain\"")
        default:
            title = String(
                localized: "\(AppSignText.escaped(document.action)) a \"\(type)\" document",
                comment: "DashConnect › Sign a request: title of an action. %@ = the technical name of the action, in English, %@ = the technical name of the document type")
        }
        return Action(title: title, lines: [
            document.amount.map { amountLine(String(
                localized: "Price",
                comment: "DashConnect › Sign a request: label of an amount, a noun: what a document costs"), $0) },
            votingFund == 0 ? nil : amountLine(String(
                localized: "Set aside for the vote, at most",
                comment: "DashConnect › Sign a request: label of an amount: the most credits that creating a document can put aside for a vote on it, e.g. on who gets a username. The real amount can be lower"), votingFund),
            document.recipientId.map { identityLine(recipientTitle, $0) },
            Line(title: contractTitle, value: document.dataContractId.toBase58String()),
            Line(title: String(localized: "Document", comment: "DashConnect sign: a document's id"), value: document.documentId.toBase58String()),
        ].compactMap { $0 })
    }

    private static func action(_ token: ManagedPlatformWallet.ParsedBatchedTransition.Token) -> Action {
        let title: String
        var recipientTitle = Self.recipientTitle
        var amountIsPrice = false
        let frozenTitle = String(
            localized: "Identity",
            comment: "DashConnect › Sign a request: label of the ID of the identity whose tokens are frozen. Identity = an account on Dash Platform.")
        switch token.action {
        case "Transfer":
            title = String(
                localized: "Send tokens",
                comment: "DashConnect › Sign a request: title of an action, a verb: tokens go to another identity")
        case "Burn":
            title = String(
                localized: "Destroy your tokens",
                comment: "DashConnect › Sign a request: title of an action, a verb: the user's own tokens are burned, removed for good")
        case "Mint":
            title = String(
                localized: "Create new tokens",
                comment: "DashConnect › Sign a request: title of an action, a verb: tokens are minted")
        case "Freeze":
            title = String(
                localized: "Freeze an identity's tokens",
                comment: "DashConnect › Sign a request: title of an action, a verb: the identity can no longer move its tokens")
            recipientTitle = frozenTitle
        case "Unfreeze":
            title = String(
                localized: "Unfreeze an identity's tokens",
                comment: "DashConnect › Sign a request: title of an action, a verb: the identity can move its frozen tokens again")
            recipientTitle = frozenTitle
        case "DestroyFrozenFunds":
            title = String(
                localized: "Destroy an identity's frozen tokens",
                comment: "DashConnect › Sign a request: title of an action, a verb: tokens frozen before are removed for good")
            recipientTitle = frozenTitle
        case "Claim":
            title = String(
                localized: "Claim tokens",
                comment: "DashConnect › Sign a request: title of an action, a verb: the identity collects tokens that are set aside for it")
        case "EmergencyAction":
            title = String(localized: "Pause or resume a token", comment: "DashConnect sign: a token's emergency action")
        case "ConfigUpdate":
            title = String(
                localized: "Change a token's settings",
                comment: "DashConnect › Sign a request: title of an action, a verb: the rules of a token on Dash Platform change")
        case "DirectPurchase":
            title = String(
                localized: "Buy tokens",
                comment: "DashConnect › Sign a request: title of an action, a verb: the identity buys tokens with its credits")
            amountIsPrice = true
        case "SetPriceForDirectPurchase":
            title = String(
                localized: "Set a token's price",
                comment: "DashConnect › Sign a request: title of an action, a verb: the price at which others can buy the token")
        default:
            title = String(
                localized: "Token action \(AppSignText.escaped(token.action))",
                comment: "DashConnect › Sign a request: title of an action the wallet has no words for. %@ = the technical name of the action, in English")
        }
        return Action(title: title, lines: [
            token.tokenCount.map { Line(title: amountTitle, value: units($0)) },
            token.amount.map {
                amountIsPrice
                    ? amountLine(String(
                        localized: "Total price",
                        comment: "DashConnect › Sign a request: label of an amount: what all the tokens cost together"), $0)
                    : Line(title: amountTitle, value: units($0))
            },
            token.recipientId.map { identityLine(recipientTitle, $0) },
            Line(title: String(localized: "Token", comment: "DashConnect sign: a token's id"), value: token.tokenId.toBase58String()),
            Line(title: contractTitle, value: token.dataContractId.toBase58String()),
        ].compactMap { $0 })
    }

    private static func contract(
        _ contract: ManagedPlatformWallet.ParsedDataContractTransition, title: String
    ) -> Action {
        Action(title: title, lines: [
            Line(title: contractTitle, value: contract.contractId.toBase58String()),
            contract.documentTypeNames.isEmpty ? nil : Line(
                title: String(
                    localized: "Document types",
                    comment: "DashConnect › Sign a request: label of a list of document types in a data contract, a noun"),
                value: contract.documentTypeNames.map(AppSignText.escaped).joined(separator: ", ")),
        ].compactMap { $0 })
    }

    /// A token amount as Platform counts it: how many decimals the token
    /// shows is not part of the request.
    private static func units(_ count: UInt64) -> String {
        String(
            localized: "\(String(count)) of the token's smallest units",
            comment: "DashConnect › Sign a request: an amount of a token whose decimals are not known. %@ = a whole number")
    }

    private static var amountTitle: String { String(localized: "Amount", comment: "") }
    private static var recipientTitle: String { String(localized: "To", comment: "DashConnect sign: who receives it") }
    private static var contractTitle: String { String(localized: "Contract", comment: "DashConnect sign: a data contract's id") }
}

/// Lays out the SDK's one-line rendering of decoded fields for reading. It
/// only breaks lines and indents: every character of the fields but the
/// spaces around the breaks stays.
enum AppSignDecodedText {
    /// Longer lines are cut into several, so that a view never lays out one
    /// huge text.
    static let maxLineLength = 1000
    private static let indent = "  "

    static func lines(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: true)
            .flatMap { layOut(Array(AppSignText.escaped(String($0)).unicodeScalars)) }
            .flatMap(chunks)
    }

    /// Breaks after an opening bracket and each comma directly inside it,
    /// unless the group holds no quotes, fields or groups of its own (a list
    /// of numbers) or is short.
    private static func layOut(_ text: [Unicode.Scalar]) -> [String] {
        let breaking = breakingGroups(text)
        var lines: [String] = []
        var line = ""
        var groups: [Bool] = []
        var isQuoted = false
        var index = 0
        var depth = 0
        var isLineStart = true
        func endLine() {
            while line.last == " " { line.removeLast() }
            if !isLineStart { lines.append(line) }
            line = String(repeating: indent, count: min(depth, 12))
            isLineStart = true
        }
        func append(_ scalar: Unicode.Scalar) {
            line.unicodeScalars.append(scalar)
            isLineStart = false
        }
        while index < text.count {
            let scalar = text[index]
            if isQuoted {
                append(scalar)
                if scalar == "\\", index + 1 < text.count {
                    index += 1
                    append(text[index])
                } else if scalar == "\"" {
                    isQuoted = false
                }
            } else {
                switch scalar {
                case "\"":
                    isQuoted = true
                    append(scalar)
                case "{", "[", "(":
                    append(scalar)
                    groups.append(breaking.contains(index))
                    if groups.last == true {
                        depth += 1
                        endLine()
                    }
                case "}", "]", ")":
                    if groups.popLast() == true {
                        depth -= 1
                        endLine()
                    }
                    append(scalar)
                case ",":
                    append(scalar)
                    if groups.last == true { endLine() }
                case " " where isLineStart:
                    break
                default:
                    append(scalar)
                }
            }
            index += 1
        }
        endLine()
        return lines
    }

    /// Where the groups open that are laid out over several lines.
    private static func breakingGroups(_ text: [Unicode.Scalar]) -> Set<Int> {
        var breaking = Set<Int>()
        var open: [(start: Int, isStructured: Bool)] = []
        var isQuoted = false
        var index = 0
        while index < text.count {
            let scalar = text[index]
            if isQuoted {
                if scalar == "\\" { index += 1 } else if scalar == "\"" { isQuoted = false }
            } else if scalar == "\"" {
                isQuoted = true
                if !open.isEmpty { open[open.count - 1].isStructured = true }
            } else if scalar == ":", !open.isEmpty {
                open[open.count - 1].isStructured = true
            } else if ["{", "[", "("].contains(scalar) {
                if !open.isEmpty { open[open.count - 1].isStructured = true }
                open.append((index, false))
            } else if ["}", "]", ")"].contains(scalar), let group = open.popLast(),
                      group.isStructured, index - group.start > 40 {
                breaking.insert(group.start)
            }
            index += 1
        }
        return breaking
    }

    private static func chunks(_ line: String) -> [String] {
        guard line.utf8.count > maxLineLength else { return [line] }
        var chunks: [String] = []
        var rest = Substring(line)
        while !rest.isEmpty {
            chunks.append(String(rest.prefix(maxLineLength)))
            rest = rest.dropFirst(maxLineLength)
        }
        return chunks
    }
}
