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
/// system paste notice never appears before the user asks. A paste the user declines reads as nothing.
struct LiveClipboard: ClipboardReading {
    func readString() -> String? {
        UIPasteboard.general.string
    }
}

/// SCR-02 Address: enter, paste on tap or scan a destination. Everything invalid or unknown stops here;
/// a valid destination (plus the recipient, for an Identity ID) goes to `onResolved`.
@MainActor
final class AddressViewModel: ObservableObject {
    /// The field's state.
    enum State: Equatable {
        case initial
        case entered
        case invalid(DestinationParseError)
        case checking
        case notFound
        case checkFailed
    }

    /// The row under the field. It is apart from the field's state: showing the clipboard changes nothing about the
    /// field, its error or its Try again.
    enum Clipboard: Equatable {
        /// The Show clipboard button.
        case button
        /// What the Show clipboard tap found: the destination and the text it was read from, shown whole.
        case found(Destination, text: String)
        /// The tap found nothing to send to; the button stays, so the clipboard can be read again.
        case nothing
    }

    @Published private(set) var state: State = .initial
    @Published private(set) var clipboard: Clipboard = .button
    @Published private(set) var text = ""
    /// The field's keyboard focus, two-way with the field.
    @Published var isFieldFocused = false
    /// How many request fetches the flow has begun and not ended (`beginChecking` / `endChecking`).
    private var checkingDepth = 0
    /// Counts the field's contents: a lookup reports only for the contents it was started for.
    private var fieldGeneration = 0
    /// The field contents (`fieldGeneration`) an Identity lookup is running for; nil when none is.
    private var lookupGeneration: Int?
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

    var canContinue: Bool { state == .entered }
    var isFieldReadOnly: Bool { state == .checking }

    #if DEBUG
    /// Lets a SwiftUI preview show a state without driving the lookup or the clipboard.
    func setPreviewState(_ newState: State) {
        state = newState
    }

    /// Lets a SwiftUI preview show the clipboard row without reading a clipboard.
    func setPreviewClipboard(_ newClipboard: Clipboard) {
        clipboard = newClipboard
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
        fieldGeneration += 1
        lookupGeneration = nil
        clipboard = .button
        settle()
    }

    /// The one place the field leaves checking: it stays checking while a request fetch or an Identity lookup for its
    /// contents runs; then its contents decide, and an empty field can never continue.
    private func settle() {
        if checkingDepth > 0 || lookupGeneration != nil {
            state = .checking
        } else {
            state = text.isEmpty ? .initial : .entered
        }
    }

    func clear() {
        setText("")
    }

    // MARK: - Clipboard

    func showClipboard() {
        guard !isFieldReadOnly else { return }
        let found = pasteboard.readString().flatMap { DestinationParser.findMatch(in: $0, network: network) }
        clipboard = found.map { .found($0.destination, text: $0.text) } ?? .nothing
    }

    /// Fills the field with what the clipboard row shows (SCR-02, AC-03); Continue goes on with it. A link stays a
    /// link in the field, and Continue goes on with it whole: its amount, label, message and request are kept.
    func fillFromClipboard() {
        guard !isFieldReadOnly, case .found(let found, let shown) = clipboard else { return }
        setText(shown)
        fieldLink = found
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

    /// The flow is fetching a payment request for what was entered or scanned. Fetches may overlap, with each other
    /// and with an Identity lookup: the field stays checking until the last of them ends.
    func beginChecking() {
        checkingDepth += 1
        settle()
    }

    /// The fetch is over: once nothing else is checked, a filled field can continue again and an empty one (a scanned
    /// link) cannot.
    func endChecking() {
        guard checkingDepth > 0 else { return }
        checkingDepth -= 1
        settle()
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
        guard !isClosed else { return }
        isFieldFocused = false
        // What the clipboard held is not offered again when Back returns to Address: the tap reads it afresh.
        clipboard = .button
        onResolved?(destination, recipient)
    }

    /// The flow left Address (back or close): nothing is handed on after it, and a lookup still running reports
    /// nothing.
    func close() {
        isClosed = true
    }

    private func proceed(with destination: Destination) async {
        guard destination.type == .identityID else {
            handOn(destination, nil)
            return
        }
        let generation = fieldGeneration
        lookupGeneration = generation
        settle()
        let result = await identityLookup.lookup(id: destination.text, network: network)
        // A lookup started for contents the field no longer holds reports nothing: the field's current contents
        // decide its state.
        guard !isClosed, lookupGeneration == generation else { return }
        lookupGeneration = nil
        settle()
        // A cancelled lookup is no answer, and a request fetch still running keeps the field checking: the field can
        // continue again once it ends.
        guard !Task.isCancelled, checkingDepth == 0 else { return }
        switch result {
        case .found(let recipient):
            handOn(destination, recipient)
        case .notFound:
            state = .notFound
        case .couldNotCheck:
            state = .checkFailed
        }
    }
}
