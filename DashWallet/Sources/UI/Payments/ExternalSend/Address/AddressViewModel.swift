//
//  Created by Roman Chornyi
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

import Combine
import Foundation
import UIKit

/// The one place the Address screen reads the clipboard. Faked in tests.
protocol ClipboardReading {
    func readString() -> String?
}

/// Reads `UIPasteboard.general`. Only `AddressViewModel.showClipboard()` calls it, inside the tap, so the
/// system paste notice never appears before the user asks.
struct LiveClipboard: ClipboardReading {
    func readString() -> String? {
        UIPasteboard.general.string
    }
}

/// SCR-02 Address: enter, paste on tap or scan a destination. Everything invalid or unknown stops here;
/// a valid destination (plus the recipient, for an Identity ID) goes to `onResolved`.
@MainActor
final class AddressViewModel: ObservableObject {
    enum State: Equatable {
        case initial
        /// A destination was found on the clipboard after the Show clipboard tap.
        case clipboard(Destination)
        case clipboardNone
        case entered
        case invalid(DestinationParseError)
        case checking
        case notFound
        case checkFailed
    }

    @Published private(set) var state: State = .initial
    @Published private(set) var text = ""
    /// The field's keyboard focus, two-way with the field.
    @Published var isFieldFocused = false
    private var stateBeforeChecking: State = .initial
    /// The field's state under the clipboard row: showing the clipboard changes nothing about the field.
    private var stateBeforeClipboard: State = .initial
    /// The destination a scan, a link or the clipboard put in the field, whole: Continue and Retry go on with it,
    /// its amount, label, message and request kept (an Identity is checked first). Any edit of the field drops it.
    private var fieldLink: Destination?

    /// The destination (and, for an Identity ID, the recipient found on Platform) the flow continues with.
    var onResolved: ((Destination, IdentityRecipient?) -> Void)?
    private var isClosed = false

    private let network: WalletEnvironment.NetworkKind
    private let identityLookup: IdentityLooking
    private let pasteboard: ClipboardReading

    init(network: WalletEnvironment.NetworkKind, identityLookup: IdentityLooking,
         pasteboard: ClipboardReading = LiveClipboard()) {
        self.network = network
        self.identityLookup = identityLookup
        self.pasteboard = pasteboard
    }

    var canContinue: Bool {
        switch state {
        case .clipboard, .clipboardNone: stateBeforeClipboard == .entered
        case .initial, .entered, .invalid, .checking, .notFound, .checkFailed: state == .entered
        }
    }
    var isFieldReadOnly: Bool { state == .checking }

    #if DEBUG
    /// Lets a SwiftUI preview show a state without driving the lookup or the clipboard.
    func setPreviewState(_ newState: State) {
        state = newState
    }
    #endif

    // MARK: - Field

    /// The field wraps to a second line, so Return reaches it as a line break: a line break ends editing. It is
    /// dropped from an address, typed or pasted, but a line break inside a pasted payment link stays, so the parser
    /// refuses a link broken across lines instead of reading its query joined up (`amount=1` and `0` as `amount=10`).
    /// A link keeps its spaces as typed (`label=Coffee ` on the way to `label=Coffee Shop`); the parser trims the ends
    /// when the link is read.
    func setText(_ newText: String) {
        let lines = newText.components(separatedBy: .newlines)
        if lines.count > 1 {
            isFieldFocused = false
        }
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        text = DestinationParser.startsWithPaymentScheme(trimmed)
            ? newText.trimmingCharacters(in: .newlines) : lines.joined()
        fieldLink = nil
        state = text.isEmpty ? .initial : .entered
    }

    func clear() {
        setText("")
    }

    // MARK: - Clipboard

    func showClipboard() {
        let found = pasteboard.readString().flatMap { DestinationParser.find(in: $0, network: network) }
        switch state {
        case .clipboard, .clipboardNone: break
        case .initial, .entered, .invalid, .checking, .notFound, .checkFailed: stateBeforeClipboard = state
        }
        state = found.map { .clipboard($0) } ?? .clipboardNone
    }

    /// A payment-request link has no address to put in the field, so it goes on at once.
    func fillFromClipboard() {
        guard case .clipboard(let found) = state else { return }
        // A link's amount, label, message and request URL live outside its address text, so a link is handed
        // on whole rather than reduced to the address in the field.
        let isLink = found.type == .paymentRequest || found.amountDuffs != nil || found.label != nil
            || found.message != nil || found.paymentRequestURL != nil
        if isLink, found.type == .identityID {
            // An Identity is checked on Continue, as a typed one is.
            show(found)
        } else if isLink {
            show(found)
            handOn(found, nil)
        } else {
            setText(found.text)
        }
    }

    // MARK: - Continue

    func continueTapped() async {
        guard canContinue else { return }
        await resolveField()
    }

    func retry() async {
        guard state == .checkFailed else { return }
        await resolveField()
    }

    /// The flow is fetching a payment request for what was entered or scanned.
    func beginChecking() {
        stateBeforeChecking = state
        state = .checking
    }

    /// The fetch is over: a filled field can continue again; an empty one (a scanned or clipboard link) returns to
    /// the state it was in, so Continue never goes on for an empty field.
    func endChecking() {
        guard state == .checking else { return }
        state = text.isEmpty ? stateBeforeChecking : .entered
    }

    /// For a scanned code, after the scanner closed. False when the code is not valid here; an Identity ID is
    /// accepted and checked on this screen.
    func handleScanned(_ scanned: String) async -> Bool {
        guard case .success(let destination) = DestinationParser.parse(
            ParsedPaymentURI.paymentString(for: scanned), network: network) else { return false }
        await handleScanned(destination)
        return true
    }

    /// For a destination a scan or a link already parsed. An Identity ID is put in the field and checked here, with
    /// the link's amount kept.
    func handleScanned(_ destination: Destination) async {
        show(destination)
        await proceed(with: destination)
    }

    /// Puts a destination that a scan, a link or the clipboard opened in the field, so Back shows it and Continue
    /// goes on with it whole. A payment request without an address leaves the field empty: no earlier entry stays.
    func show(_ destination: Destination) {
        setText(destination.text)
        fieldLink = destination
    }

    private func resolveField() async {
        if let fieldLink {
            await proceed(with: fieldLink)
        } else {
            await resolve(text)
        }
    }

    private func resolve(_ input: String) async {
        switch DestinationParser.parse(input, network: network) {
        case .failure(let error):
            state = .invalid(error)
        case .success(let destination):
            await proceed(with: destination)
        }
    }

    /// The keyboard goes down before the flow moves on: a SwiftUI page pushed over while the keyboard is up keeps a
    /// stale keyboard inset, and the next keyboard on Address then covers Continue.
    private func handOn(_ destination: Destination, _ recipient: IdentityRecipient?) {
        isFieldFocused = false
        onResolved?(destination, recipient)
    }

    /// The flow left Address (back or close): a lookup still running reports nothing.
    func close() {
        isClosed = true
    }

    private func proceed(with destination: Destination) async {
        guard destination.type == .identityID else {
            handOn(destination, nil)
            return
        }
        state = .checking
        let result = await identityLookup.lookup(id: destination.text, network: network)
        guard !isClosed else { return }
        switch result {
        case .found(let recipient):
            state = .entered
            handOn(destination, recipient)
        case .notFound:
            state = .notFound
        case .couldNotCheck:
            state = .checkFailed
        }
    }
}
