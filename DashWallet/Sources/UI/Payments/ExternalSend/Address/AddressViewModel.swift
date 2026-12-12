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
    /// Whether the clipboard holds text, without reading it (no paste prompt).
    var hasStrings: Bool { get }
}

/// Reads `UIPasteboard.general`. Only `AddressViewModel.showClipboard()` calls it, inside the tap, so the
/// system paste notice never appears before the user asks. A paste the user declines reads as nil.
struct LiveClipboard: ClipboardReading {
    func readString() -> String? {
        // The first text item, wherever it sits among the items: `string` reads the first item only.
        UIPasteboard.general.strings?.first
    }

    var hasStrings: Bool { UIPasteboard.general.hasStrings }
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
    /// Request fetches begun (`beginChecking`) for the field's current contents and not ended.
    private var currentFetches = 0
    /// Fetches begun for contents the field no longer holds and not ended: their ends decide nothing.
    private var staleFetches = 0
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
        let edited = DestinationParser.startsWithPaymentScheme(trimmed)
            ? newText.trimmingCharacters(in: .newlines) : lines.joined()
        // Only an edit is an edit: Return (a line break wherever the cursor is), or a write of the same text (focus, an
        // input method's commit), keeps the link the field holds, its state and the clipboard row.
        let current = text.components(separatedBy: .newlines)
        let isReturn = lines.count > current.count && lines.joined() == current.joined()
        guard edited != text, !isReturn else { return }
        replaceText(with: edited)
    }

    /// Puts `newText` in the field as new contents: any link, lookup answer or clipboard row of the old ones is gone.
    private func replaceText(with newText: String) {
        text = newText
        fieldLink = nil
        fieldGeneration += 1
        lookupGeneration = nil
        clipboard = .button
        // New contents are not checked yet: a fetch begun for the old ones does not hold them (`beginChecking` after
        // them does).
        staleFetches += currentFetches
        currentFetches = 0
        state = contentsState
    }

    /// A request fetch or an Identity lookup for the field's contents is running.
    private var isChecking: Bool { currentFetches > 0 || lookupGeneration != nil }

    /// The field's state from its contents alone: an empty field can never continue.
    private var contentsState: State { text.isEmpty ? .initial : .entered }

    func clear() {
        setText("")
    }

    // MARK: - Clipboard

    func showClipboard() {
        guard !isFieldReadOnly else { return }
        guard let content = pasteboard.readString() else {
            // Text the clipboard holds but the read did not return is a paste the user declined: nothing is said
            // about what the clipboard holds.
            clipboard = pasteboard.hasStrings ? .button : .nothing
            return
        }
        let found = DestinationParser.findMatch(in: content, network: network)
        clipboard = found.map { .found($0.destination, text: $0.text) } ?? .nothing
    }

    /// Fills the field with what the clipboard row shows (SCR-02, AC-03); Continue goes on with it. A link stays a
    /// link in the field, and Continue goes on with it whole: its amount, label, message and request are kept.
    func fillFromClipboard() {
        guard !isFieldReadOnly, case .found(let found, let shown) = clipboard else { return }
        replaceText(with: shown)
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

    /// The caller is fetching a payment request for the field's contents: the field is read-only until the last fetch
    /// and lookup end. The caller goes on from here with what it fetches, so the clipboard row is not offered again
    /// when Back returns to Address.
    func beginChecking() {
        currentFetches += 1
        clipboard = .button
        state = .checking
    }

    /// The fetch is over: once nothing else is checked, a filled field can continue again and an empty one (a scanned
    /// link) cannot. A fetch for contents the field no longer holds decides nothing.
    func endChecking() {
        // Which fetch ended is not known: a stale one is taken first, so the field may stay checking a little longer,
        // never shorter.
        if staleFetches > 0 {
            staleFetches -= 1
        } else if currentFetches > 0 {
            currentFetches -= 1
        } else {
            return
        }
        if !isChecking, state == .checking { state = contentsState }
    }

    /// For a destination a scan or a link already parsed. An Identity ID is put in the field and checked here, with
    /// the link's amount kept.
    func handleScanned(_ destination: Destination) async {
        show(destination)
        await proceed(with: destination)
    }

    /// Puts a destination that a scan or a link opened in the field, so Back shows it and Continue
    /// goes on with it whole. A payment request without an address leaves the field empty: no earlier entry stays.
    func show(_ destination: Destination) {
        replaceText(with: destination.text)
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
        state = .checking
        let result = await identityLookup.lookup(id: destination.text, network: network)
        // A lookup started for contents the field no longer holds reports nothing: the field's current contents
        // decide its state.
        guard !isClosed, lookupGeneration == generation else { return }
        lookupGeneration = nil
        // A cancelled lookup is no answer, and a fetch for these contents still running keeps the field read-only:
        // the field can be checked again once nothing runs. A fetch for older contents decides nothing.
        guard !Task.isCancelled, currentFetches == 0 else {
            state = isChecking ? .checking : contentsState
            return
        }
        switch result {
        case .found(let recipient):
            state = contentsState
            handOn(destination, recipient)
        case .notFound:
            state = .notFound
        case .couldNotCheck:
            state = .checkFailed
        }
    }
}
