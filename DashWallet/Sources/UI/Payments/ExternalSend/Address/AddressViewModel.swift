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
    /// Whether the clipboard holds text or a URL, without reading it (no paste prompt).
    var hasContent: Bool { get }
}

/// Reads `UIPasteboard.general`. Only `AddressViewModel.showClipboard()` calls it, inside the tap, so the
/// system paste notice never appears before the user asks. A paste the user declines reads as nil.
struct LiveClipboard: ClipboardReading {
    /// One read, so one paste prompt: the first text item wherever it sits among the items (`string` reads the first
    /// item only), else the first URL item (an app's Copy Link may put a link as a URL only).
    func readString() -> String? {
        let pasteboard = UIPasteboard.general
        if pasteboard.hasStrings { return pasteboard.strings?.first }
        if pasteboard.hasURLs { return pasteboard.urls?.first?.absoluteString }
        return nil
    }

    var hasContent: Bool { UIPasteboard.general.hasStrings || UIPasteboard.general.hasURLs }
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
        /// The network does not credit this type of Platform address, or its version could not be read (ADR-0102).
        case refused(PlatformRecipientPolicy.Refusal)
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
    /// The check that holds the field read-only: the newest one begun for its current contents; nil when none.
    private var check: Int?
    private var lastCheck = 0
    /// The contents were handed on (`onResolved`), and neither `reopen()` nor new contents came since.
    @Published private(set) var isHandedOn = false
    /// The destination a scan, a link or the clipboard put in the field, whole: Continue and Retry go on with it,
    /// its amount, label, message and request kept (an Identity is checked first). Any edit of the field drops it.
    private var fieldLink: Destination?

    /// The destination (and, for an Identity ID, the recipient found on Platform) the flow continues with.
    var onResolved: ((Destination, IdentityRecipient?) -> Void)?
    private var isClosed = false

    private let network: WalletEnvironment.NetworkKind
    private let identityLookup: IdentityLooking
    private let pasteboard: ClipboardReading
    private let protocolVersion: ProtocolVersionReading

    init(network: WalletEnvironment.NetworkKind, identityLookup: IdentityLooking,
         pasteboard: ClipboardReading = LiveClipboard(),
         protocolVersion: ProtocolVersionReading = LiveProtocolVersion()) {
        self.network = network
        self.identityLookup = identityLookup
        self.pasteboard = pasteboard
        self.protocolVersion = protocolVersion
    }

    var canContinue: Bool { state == .entered && !isHandedOn }
    var isFieldReadOnly: Bool { state == .checking }
    /// The check gave no answer, so the same contents can be checked again.
    var canRetry: Bool { state == .checkFailed || state == .refused(.versionUnknown) }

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
        // Only an edit is an edit: Return (one line break wherever the cursor is), or a write of the same text (focus,
        // an input method's commit), keeps the link the field holds, its state and the clipboard row.
        let current = text.components(separatedBy: .newlines)
        let isReturn = lines.count == current.count + 1 && lines.joined() == current.joined()
        guard edited != text, !isReturn else {
            // The field may still draw what was typed (a line break): it draws `text` again.
            objectWillChange.send()
            return
        }
        replaceText(with: edited)
    }

    /// Puts `newText` in the field as new contents: any link, check or clipboard row of the old ones is gone.
    private func replaceText(with newText: String) {
        text = newText
        fieldLink = nil
        clipboard = .button
        isHandedOn = false
        release()
    }

    /// Makes the field read-only for a new check of its current contents; a check holding it is taken over. The
    /// clipboard row goes back to its button: the field cannot be filled while it is checked.
    private func takeField() -> Int {
        clipboard = .button
        lastCheck += 1
        check = lastCheck
        state = .checking
        return lastCheck
    }

    /// Gives the field back: its contents decide its state.
    private func release() {
        check = nil
        state = contentsState
    }

    /// False when `token` no longer holds the field (new contents or a newer check): its end changes nothing.
    private func giveBack(_ token: Int) -> Bool {
        guard check == token else { return false }
        release()
        return true
    }

    /// The field's state from its contents alone: an empty field can never continue.
    private var contentsState: State { text.isEmpty ? .initial : .entered }

    func clear() {
        replaceText(with: "")
    }

    // MARK: - Clipboard

    func showClipboard() {
        guard !isFieldReadOnly else { return }
        guard let content = pasteboard.readString() else {
            // Content the clipboard holds but the read did not return is a paste the user declined: nothing is said
            // about what the clipboard holds.
            clipboard = pasteboard.hasContent ? .button : .nothing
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

    /// Contents handed on go on once: Continue is off until `reopen()` or new contents.
    func continueTapped() async {
        guard canContinue, !isClosed else { return }
        await resolveField()
    }

    func retry() async {
        guard canRetry, !isClosed else { return }
        await resolveField()
    }

    /// Makes the field read-only for a check of its current contents and returns the check. The clipboard row goes
    /// back to its button. A check begun while another holds the field takes it over.
    func beginChecking() -> Int {
        takeField()
    }

    /// Ends `check`. If it still holds the field, the field's contents decide its state again; otherwise nothing
    /// changes.
    func endChecking(_ check: Int) {
        _ = giveBack(check)
    }

    /// Lets the contents handed on go on again; the holder calls it when Address shows them again.
    func reopen() {
        isHandedOn = false
    }

    /// For a destination a scan or a link already parsed. An Identity ID or a Platform address is put in the field and
    /// checked here, with the link's amount kept.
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
        guard !isClosed, !isHandedOn else { return }
        isHandedOn = true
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
            await proceedUnlessRefused(destination)
            return
        }
        let lookup = takeField()
        let result = await identityLookup.lookup(id: destination.text, network: network)
        // A lookup whose hold was taken (new contents, a newer check) reports nothing; a cancelled one is no answer.
        guard !isClosed, giveBack(lookup), !Task.isCancelled else { return }
        switch result {
        case .found(let recipient):
            handOn(destination, recipient)
        case .notFound:
            state = .notFound
        case .couldNotCheck:
            state = .checkFailed
        }
    }

    /// Hands `destination` on unless the network does not credit its type of address (`SendPairPolicy
    /// .recipientRefusal`): then the refusal shows here, before the amount. A version not known yet, or one below the
    /// protocol a post-quantum address needs, is asked of the network once more first: the network may have moved on.
    /// A version past the classical addresses never goes back, so that refusal is not asked again. A payment request
    /// is paid to the address it carries, so the link's own is not judged.
    private func proceedUnlessRefused(_ destination: Destination) async {
        guard !SendPairPolicy.isPaymentRequest(destination),
              let known = SendPairPolicy.recipientRefusal(
                  destination, verifiedVersion: protocolVersion.verifiedVersion) else {
            handOn(destination, nil)
            return
        }
        guard known != .retired else {
            state = .refused(known)
            return
        }
        let check = takeField()
        await protocolVersion.refresh()
        guard !isClosed, giveBack(check), !Task.isCancelled else { return }
        if let refusal = SendPairPolicy.recipientRefusal(destination, verifiedVersion: protocolVersion.verifiedVersion) {
            state = .refused(refusal)
        } else {
            handOn(destination, nil)
        }
    }
}
