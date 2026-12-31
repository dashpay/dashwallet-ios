//
//  Created by PT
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

// MARK: - ShortcutActionType

@objc(DWShortcutActionType)
enum ShortcutActionType: Int {
    case secureWallet = 1
    case scanToPay
    case payToAddress
    case buySellDash
    case payWithNFC
    case localCurrency
    case importPrivateKey
    case switchToTestnet
    case switchToMainnet
    case reportAnIssue
    case createUsername
    case receive
    case explore
    case spend
    case send
    case atm
    case sendToContact
    // Raw values persist in DWGlobalOptions.shortcuts, so every case below
    // is pinned. 18 is retired and must never be reused: saved bars may
    // still hold it, and `restoredBar` maps it to a live action on load.
    case coinbase = 19
    case uphold = 20
    case topper = 21
    // Appended last: inserting mid-enum would silently remap saved
    // configurations.
    case getTestDash = 22
    case switchWallet = 23
    case dashDEX = 24
    /// Evonode owners: epoch day + blocks proposed this epoch, opens the
    /// masternode list. Opt-in only — offered in the customization picker
    /// while the wallet has active evonodes, never placed by default.
    case nodes = 25
}

extension ShortcutActionType {
    /// The raw value of a retired shortcut that saved bars may still hold.
    static let retiredRawValue = 18

    /// The bar a saved configuration shows. Restoring doesn't write the saved
    /// config, so an action that is unavailable now comes back once its gate
    /// passes again — until the user changes any slot: the customization
    /// sheet then saves the bar as shown, fallbacks included. An unknown raw
    /// value drops its slot; a short bar makes the caller fall back to the
    /// default bar.
    ///
    /// Availability fallbacks:
    /// - the faucet becomes Spend off testnet (no mainnet faucet exists);
    /// - Switch Wallet becomes Receive while the device has one wallet;
    /// - Dash DEX becomes Spend unless it is offered (mainnet with SwapKit
    ///   configured — mirrors `customizableActions` and
    ///   `ServiceDataProvider.shouldShow`);
    /// - Nodes becomes Spend (the faucet on testnet) while the active wallet
    ///   runs no evonodes, e.g. after a wallet switch.
    ///
    /// A retired slot is filled last, with the first candidate the bar
    /// doesn't show yet — Spend (the faucet on testnet), then
    /// `retiredReplacements` — so it never adds a duplicate of a shown button.
    /// The fallbacks above don't check for duplicates. With a four-slot bar
    /// the eight candidates can't run out; if they ever did, the slot drops.
    static func restoredBar(saved rawValues: [Int],
                            isTestnet: Bool,
                            canSwitchWallet: Bool,
                            hasEvonodes: Bool,
                            isDashDEXAvailable: Bool) -> [ShortcutActionType] {
        var shown: [ShortcutActionType] = []
        var retiredSlots: [Int] = []
        for rawValue in rawValues {
            if rawValue == retiredRawValue {
                retiredSlots.append(shown.count)
                continue
            }
            guard var type = ShortcutActionType(rawValue: rawValue) else { continue }
            if type == .getTestDash && !isTestnet {
                type = .spend
            }
            if type == .switchWallet && !canSwitchWallet {
                type = .receive
            }
            if type == .dashDEX && !isDashDEXAvailable {
                type = .spend
            }
            if type == .nodes && !hasEvonodes {
                type = isTestnet ? .getTestDash : .spend
            }
            shown.append(type)
        }
        let candidates = [isTestnet ? ShortcutActionType.getTestDash : .spend] + retiredReplacements
        for (offset, slot) in retiredSlots.enumerated() {
            guard let replacement = candidates.first(where: { !shown.contains($0) }) else { break }
            shown.insert(replacement, at: slot + offset)
        }
        return shown
    }

    /// Fallbacks for a retired entry after Spend (the faucet on testnet),
    /// all offered on every network.
    private static let retiredReplacements: [ShortcutActionType] = [
        .explore, .receive, .send, .scanToPay, .payToAddress, .buySellDash, .atm,
    ]
}

extension ShortcutActionType {
    /// The features available for shortcut bar customization. Computed
    /// (not stored) because entries follow runtime state: Dash DEX appears
    /// only on a configured mainnet, the faucet only while the wallet is on
    /// testnet, Switch Wallet only while the current network has more than
    /// one wallet to switch among, and Nodes only while the wallet runs
    /// evonodes.
    @MainActor
    static var customizableActions: [ShortcutActionType] {
        var actions: [ShortcutActionType] = [
            .buySellDash, .explore, .spend, .atm, .receive,
            .send, .scanToPay, .payToAddress,
            .coinbase, .uphold, .topper
        ]
        // Dash DEX swaps real assets, so it's offered only on mainnet and only when
        // the SwapKit API key is configured. Mirrors the gated Buy & Sell portal card.
        if WalletEnvironment.isMainnet && SwapKitConstants.isConfigured {
            actions.append(.dashDEX)
        }
        if WalletEnvironment.isTestnet {
            actions.insert(.getTestDash, at: 0)
        }
        if WalletsViewModel.switchableWalletCount > 1 {
            actions.append(.switchWallet)
        }
        // Nodes only means something to a wallet that runs evonodes; it is
        // not offered while the evonodes cannot be read.
        if let evonodes = try? EvonodeEpochBlocksMonitor.activeEvonodeProTxHashes(), !evonodes.isEmpty {
            actions.append(.nodes)
        }
        return actions
    }

    var iconName: String {
        switch self {

        case .secureWallet:
            return "shortcut-bar-backup"
        case .scanToPay:
            return "shortcut-bar-scan-qr"
        case .payToAddress:
            return "shortcut-bar-send-address"
        case .buySellDash:
            return "shortcut-bar-buy-sell"
        case .payWithNFC:
            return "shortcut_payWithNFC"
        case .localCurrency:
            return "shortcut_localCurrency"
        case .importPrivateKey:
            return "shortcut_importPrivateKey"
        case .switchToTestnet, .switchToMainnet:
            return "shortcut_switchNetwork"
        case .reportAnIssue:
            return "shortcut_reportAnIssue"
        case .createUsername:
            fatalError("Image not found for shortcut type: \(self)")
        case .receive:
            return "shortcut-bar-receive"
        case .explore:
            return "shortcut-bar-explore"
        case .spend:
            return "shortcut-bar-spend"
        case .send:
            return "shortcut-bar-send"
        case .atm:
            return "shortcut-bar-atm"
        case .sendToContact:
            return "shortcut-bar-send-contact"
        case .coinbase:
            return "shortcut-bar-coinbase"
        case .uphold:
            return "shortcut-bar-uphold"
        case .topper:
            return "shortcut-bar-topper"
        case .getTestDash:
            return "shortcut_getTestDash"
        case .switchWallet:
            // Reuses the network-switch glyph (circular arrows) — same
            // "switch" metaphor, no dedicated asset yet.
            return "shortcut_switchNetwork"
        case .dashDEX:
            return "shortcut-dash-dex"
        case .nodes:
            // Static stand-in (picker rows, UIKit paths); the shortcut bar
            // renders the live `NodesShortcutIcon` instead.
            return "masternode-keys"
        }
    }

    var title: String {
        switch self {
        case .secureWallet:
            return String(localized: "Backup",
                                     comment: "Translate it as short as possible! (24 symbols max)")
        case .scanToPay:
            return String(localized: "Scan QR",
                                     comment: "Home › shortcut bar: button, a verb phrase: open the camera to scan a QR code. Very short, 24 characters max.")
        case .payToAddress:
            return String(localized: "Send to Address",
                                     comment: "Translate it as short as possible! (24 symbols max)")
        case .buySellDash:
            return String(localized: "Buy & Sell",
                                     comment: "Translate it as short as possible! (24 symbols max)")
        case .payWithNFC:
            return String(localized: "Send with NFC",
                                     comment: "Translate it as short as possible! (24 symbols max)")
        case .localCurrency:
            return String(localized: "Local Currency",
                                     comment: "Home › shortcut bar: button that opens the local currency choice. Keep it as short as possible, 24 characters at most.")
        case .importPrivateKey:
            return String(localized: "Import Private Key",
                                     comment: "Translate it as short as possible! (24 symbols max)")
        case .switchToTestnet:
            return String(localized: "Switch to Testnet",
                                     comment: "Translate it as short as possible! (24 symbols max)")
        case .switchToMainnet:
            return String(localized: "Switch to Mainnet",
                                     comment: "Translate it as short as possible! (24 symbols max)")
        case .reportAnIssue:
            return String(localized: "Report an Issue",
                                     comment: "Translate it as short as possible! (24 symbols max)")
        case .createUsername:
            return String(localized: "Join Evolution", comment: "Translate it as short as possible! (24 symbols max)")
        case .receive:
            return String(localized: "Receive",
                comment: "Button, tab and shortcut label, a verb: receive Dash (show an address or QR code to get paid). Keep it short: 24 characters max.")
        case .explore:
            return String(localized: "Explore",
                comment: "Home › shortcut bar: button that opens the Explore section (merchants, ATMs, usernames). Translate it as short as possible! (24 symbols max)")
        case .spend:
            return String(localized: "Spend", comment: "Translate it as short as possible! (24 symbols max)")
        case .send:
            return String(localized: "Send", comment: "Home › shortcut bar: button, a verb: send Dash. Translate it as short as possible (24 characters max).")
        case .atm:
            return String(localized: "ATM", comment: "Translate it as short as possible! (24 symbols max)")
        case .sendToContact:
            return String(localized: "Send to Contact", comment: "Translate it as short as possible! (24 symbols max)")
        case .coinbase:
            return String(localized: "Coinbase", comment: "Buy & Sell Dash and the Home shortcut bar: name of the Coinbase exchange service. Brand name, keep as is.")
        case .uphold:
            return String(localized: "Uphold",
                comment: "Uphold, an exchange: Buy & Sell Dash item, alert title and Home shortcut label. Brand name, keep as is. 24 characters max.")
        case .topper:
            return String(localized: "Topper",
                comment: "Topper, a service for buying Dash: Buy & Sell Dash item and Home shortcut label. Brand name, keep as is. 24 characters max.")
        case .getTestDash:
            return String(localized: "1 tDash", comment: "Translate it as short as possible! (24 symbols max)")
        case .switchWallet:
            return String(localized: "Switch Wallet",
                comment: "Switch wallet alert and sheet title, and a Home shortcut label, a verb phrase: open another wallet on this device. Keep it short: 24 characters max.")
        case .dashDEX:
            return String(localized: "Dash DEX",
                comment: "Name of the in-app coin swap service: portal title and Home shortcut label. Product name, usually kept as is. Keep it short: 24 characters max.")
        case .nodes:
            return String(localized: "Nodes",
                comment: "Home shortcut bar: label of the shortcut to the user's masternodes (Dash network servers). Noun, plural. Keep it short: 24 characters max.")
        }
    }

    /// Compact label for the home-screen shortcut bar, where four items share
    /// a row and long titles truncate. The full `title` is still used where
    /// there is room, e.g. the shortcut customization sheet.
    var shortTitle: String {
        switch self {
        case .payToAddress:
            return String(localized: "Address",
                comment: "Home › shortcut bar: short label of the button that sends Dash to an address. A noun. Keep it as short as possible, 24 characters at most.")
        default:
            return title
        }
    }
}

// MARK: - ShortcutAction

@objc(DWShortcutAction)
class ShortcutAction: NSObject {
    @objc
    let type: ShortcutActionType

    @objc
    let enabled: Bool

    init(type: ShortcutActionType, enabled: Bool = true) {
        self.type = type
        self.enabled = enabled
    }

    @objc
    static func action(type: ShortcutActionType) -> ShortcutAction {
        ShortcutAction(type: type, enabled: true)
    }

    @objc
    static func action(type: ShortcutActionType, enabled: Bool) -> ShortcutAction {
        ShortcutAction(type: type, enabled: enabled)
    }
}

extension ShortcutAction {
    var title: String {
        type.title
    }

    var icon: UIImage {
        guard let image = UIImage(named: type.iconName) else {
            fatalError("Image not found for shortcut type: \(self)")
        }
        return image
    }

    var alpha: CGFloat {
        enabled ? 1 : 0.4
    }

    var showsGradientLayer: Bool {
        false
    }

    var textColor: UIColor {
        .dw_darkTitle()
    }
}
