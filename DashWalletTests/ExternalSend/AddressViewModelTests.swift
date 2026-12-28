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

@testable import dashpay
import XCTest

/// The Address screen's ViewModel (SCR-02; AC-02, AC-03, AC-13, AC-13b): only the edges are faked
/// (the pasteboard, the Identity ID lookup); the parser and the ViewModel are the real ones.
@MainActor
final class AddressViewModelTests: XCTestCase {
    private typealias Network = WalletEnvironment.NetworkKind

    // MARK: - Fixtures (real checksums, as in DestinationParserTests)

    private static let hash20 = Data((1 ... 20).map { UInt8($0) })
    private static let p2pkhScript = Data([0x76, 0xa9, 0x14] + hash20 + [0x88, 0xac])

    private func core(_ network: Network) -> String {
        let payment: PaymentNetwork = network == .mainnet ? .mainnet : .testnet
        return ScriptAddressCodec.address(forScript: Self.p2pkhScript, network: payment) ?? ""
    }

    private func identityID() -> String {
        ScriptAddressCodec.base58Encode(Data((1 ... 32).map { UInt8($0 * 3) })) ?? ""
    }

    private let network: Network = .testnet

    // MARK: - Fakes

    private final class FakePasteboard: ClipboardReading {
        var content: String?
        /// The user declines the paste prompt: the read returns nothing although the clipboard holds text.
        var declines = false
        private(set) var readCount = 0

        func readString() -> String? {
            readCount += 1
            return declines ? nil : content
        }

        var hasContent: Bool { content != nil }
    }

    /// Main-actor isolated, like the test: a call checks its gate and registers its continuation in one step, so the
    /// test never sees a gap between the two.
    @MainActor
    private final class FakeLookup: IdentityLooking {
        var results: [IdentityLookupResult] = []
        /// When true, `lookup` suspends until `resume(_:)`, so the `checking` state can be observed.
        var suspends = false
        private(set) var lookedUp: [(id: String, network: Network)] = []
        private var pending: CheckedContinuation<IdentityLookupResult, Never>?

        /// The test gave up waiting: a lookup that starts late answers at once instead of suspending for good, and one
        /// already suspended is answered.
        var isAbandoned = false {
            didSet { if isAbandoned { resume(.couldNotCheck) } }
        }

        func lookup(id: String, network: Network) async -> IdentityLookupResult {
            lookedUp.append((id, network))
            if suspends, !isAbandoned {
                return await withCheckedContinuation { pending = $0 }
            }
            return results.isEmpty ? .couldNotCheck : results.removeFirst()
        }

        func resume(_ result: IdentityLookupResult) {
            pending?.resume(returning: result)
            pending = nil
        }

        var isWaiting: Bool { pending != nil }
    }

    private let pasteboard = FakePasteboard()
    private let lookup = FakeLookup()
    private let protocolVersion = FakeProtocolVersion()
    private var handed: [(Destination, IdentityRecipient?)] = []

    private func makeVM(network: Network? = nil) -> AddressViewModel {
        let vm = AddressViewModel(network: network ?? self.network, identityLookup: lookup, pasteboard: pasteboard,
                                  protocolVersion: protocolVersion)
        vm.onResolved = { [unowned self] destination, recipient in handed.append((destination, recipient)) }
        return vm
    }

    private struct LookupNeverSuspended: Error {}

    /// Throws when the lookup did not suspend in time, so the test stops before it awaits a lookup nothing resumes.
    private func waitUntilLookupSuspended() async throws {
        for _ in 0 ..< 1000 where !lookup.isWaiting { await Task.yield() }
        guard lookup.isWaiting else {
            lookup.isAbandoned = true
            XCTFail("the lookup was never started")
            throw LookupNeverSuspended()
        }
    }

    // MARK: - default / AC-03 (no clipboard read before the tap)

    func testDefaultStateReadsNoClipboardAndDisablesContinue() {
        pasteboard.content = core(network)
        let vm = makeVM()
        XCTAssertEqual(vm.state, .initial)
        XCTAssertEqual(vm.text, "")
        XCTAssertFalse(vm.canContinue)
        XCTAssertEqual(pasteboard.readCount, 0, "AC-03: nothing reads the clipboard before the tap")
    }

    func testTypingAndClearingNeverReadsTheClipboard() {
        pasteboard.content = core(network)
        let vm = makeVM()
        vm.setText("abc")
        vm.setText("")
        vm.clear()
        XCTAssertEqual(pasteboard.readCount, 0)
    }

    // MARK: - clipboard

    private func found(_ vm: AddressViewModel, file: StaticString = #filePath,
                       line: UInt = #line) -> (destination: Destination, shown: String)? {
        guard case .found(let destination, let shown) = vm.clipboard else {
            XCTFail("expected a destination on the clipboard row, got \(vm.clipboard)", file: file, line: line)
            return nil
        }
        return (destination, shown)
    }

    func testShowClipboardReadsOnceAndShowsTheDestinationFound() {
        let address = core(network)
        pasteboard.content = "pay me at \(address) thanks"
        let vm = makeVM()
        vm.showClipboard()
        XCTAssertEqual(pasteboard.readCount, 1, "exactly one read, inside the tap")
        guard let row = found(vm) else { return }
        XCTAssertEqual(row.destination.type, .coreAddress)
        XCTAssertEqual(row.destination.text, address)
        XCTAssertEqual(row.shown, address)
        XCTAssertEqual(vm.text, "", "showing is not filling")
        XCTAssertEqual(vm.state, .initial)
    }

    // MARK: - checks (one holder at a time)

    /// A check's end leaves the field to its contents: an empty field can never continue; a filled one can. The
    /// caller goes on from a check with what it fetched, so the clipboard row is not offered again.
    func testACheckEndsInTheStateTheContentsGive() {
        let vm = makeVM()
        let empty = vm.beginChecking()
        XCTAssertEqual(vm.state, .checking)
        XCTAssertTrue(vm.isFieldReadOnly)
        vm.endChecking(empty)
        XCTAssertEqual(vm.state, .initial)
        XCTAssertFalse(vm.canContinue)

        pasteboard.content = "dash:?r=https://merchant.example/pay/1"
        vm.showClipboard()
        guard case .found = vm.clipboard else { return XCTFail("no clipboard suggestion: \(vm.clipboard)") }
        vm.endChecking(vm.beginChecking())
        XCTAssertEqual(vm.state, .initial)
        XCTAssertEqual(vm.clipboard, .button)

        vm.setText(core(network))
        vm.endChecking(vm.beginChecking())
        XCTAssertEqual(vm.state, .entered, "a filled field can continue again")
    }

    /// An end that no longer holds the field (ended already, or begun for older contents) changes nothing.
    func testAStaleCheckEndChangesNothing() async {
        let vm = makeVM()
        vm.setText(core(network))
        let check = vm.beginChecking()
        vm.endChecking(check)
        vm.setText("not an address")
        await vm.continueTapped()
        XCTAssertEqual(vm.state, .invalid(.invalid))
        vm.endChecking(check)
        XCTAssertEqual(vm.state, .invalid(.invalid))

        let old = vm.beginChecking()
        vm.setText(core(network))
        vm.endChecking(old)
        XCTAssertEqual(vm.state, .entered)
    }

    /// The newest check holds the field, whichever order the ends arrive in.
    func testTheNewestCheckHoldsTheField() {
        let vm = makeVM()
        vm.setText(core(network))
        let first = vm.beginChecking()
        let second = vm.beginChecking()
        vm.endChecking(first)
        XCTAssertEqual(vm.state, .checking, "the newer check still runs")
        vm.endChecking(second)
        XCTAssertEqual(vm.state, .entered)

        let older = vm.beginChecking()
        let newer = vm.beginChecking()
        vm.endChecking(newer)
        XCTAssertEqual(vm.state, .entered)
        vm.endChecking(older)
        XCTAssertEqual(vm.state, .entered, "the older end changes nothing")
    }

    /// Ends across contents, in either order: a check begun for older contents decides nothing.
    func testChecksAcrossContentsEndInEitherOrder() throws {
        let vm = makeVM()
        vm.setText("dash:?r=https://merchant.example/pay/1")
        let typed = vm.beginChecking()
        vm.show(try XCTUnwrap(scanned("dash:?r=https://merchant.example/pay/2")))
        XCTAssertEqual(vm.state, .initial, "new contents are not held by the old check")
        let scannedCheck = vm.beginChecking()
        vm.endChecking(scannedCheck)
        XCTAssertEqual(vm.state, .initial)
        XCTAssertFalse(vm.canContinue, "an empty field never continues")
        vm.endChecking(typed)
        XCTAssertEqual(vm.state, .initial)
    }

    /// New contents are not held by a check of the old ones: an edit can always continue.
    func testNewContentsAreNotHeldByACheckOfTheOldOnes() throws {
        let vm = makeVM()
        vm.setText("dash:?r=https://merchant.example/pay/1")
        let check = vm.beginChecking()
        vm.show(try XCTUnwrap(scanned(core(network))))
        XCTAssertEqual(vm.state, .entered)
        XCTAssertTrue(vm.canContinue)
        vm.endChecking(check)
        XCTAssertEqual(vm.state, .entered)
    }

    /// A caller's check begun during a lookup takes the field over: the lookup reports nothing, and Continue looks
    /// up again once the check ends.
    func testACheckBegunDuringALookupTakesTheFieldOver() async throws {
        let id = identityID()
        let recipient = IdentityRecipient(id: id, username: "alice", isOwnCurrentIdentity: false)
        lookup.suspends = true
        let vm = makeVM()
        vm.setText(id)
        let task = Task { await vm.continueTapped() }
        try await waitUntilLookupSuspended()
        let check = vm.beginChecking()
        lookup.resume(.found(recipient))
        await task.value
        XCTAssertTrue(handed.isEmpty)
        XCTAssertEqual(vm.state, .checking)
        vm.endChecking(check)
        XCTAssertEqual(vm.state, .entered)
        lookup.suspends = false
        lookup.results = [.found(recipient)]
        await vm.continueTapped()
        XCTAssertEqual(lookup.lookedUp.count, 2)
        XCTAssertEqual(handed.count, 1)
    }

    /// A check begun before a scanned Identity is not the scan's: its end leaves the lookup running. One lookup, one
    /// hand-on.
    func testACheckEndingDuringAScannedLookupLeavesItRunning() async throws {
        let id = identityID()
        let recipient = IdentityRecipient(id: id, username: "alice", isOwnCurrentIdentity: false)
        lookup.suspends = true
        let vm = makeVM()
        let check = vm.beginChecking()
        let destination = try XCTUnwrap(scanned(id))
        let task = Task { await vm.handleScanned(destination) }
        try await waitUntilLookupSuspended()
        vm.endChecking(check)
        XCTAssertEqual(vm.state, .checking, "the lookup still runs")
        XCTAssertFalse(vm.canContinue)
        await vm.continueTapped()
        lookup.resume(.found(recipient))
        await task.value
        XCTAssertEqual(lookup.lookedUp.count, 1)
        XCTAssertEqual(handed.count, 1)
    }

    // MARK: - one hand-on

    func testASecondContinueHandsOnNothingUntilAddressIsShownAgain() async {
        let vm = makeVM()
        vm.setText(core(network))
        await vm.continueTapped()
        await vm.continueTapped()
        XCTAssertEqual(handed.count, 1)
        vm.reopen()
        await vm.continueTapped()
        XCTAssertEqual(handed.count, 2)
    }

    /// A request link handed on waits for the caller's check; a second Continue before it begins hands on nothing.
    func testASecondContinueOnARequestLinkBeforeTheCheckHandsOnNothing() async {
        let vm = makeVM()
        vm.setText("dash:?r=https://merchant.example/pay/1")
        await vm.continueTapped()
        await vm.continueTapped()
        XCTAssertEqual(handed.count, 1)
    }

    /// Contents handed on stay handed on through the caller's check, whose end opens the next screen: Continue is off
    /// until Address is shown again or the field is edited.
    func testContentsHandedOnGoOnAgainOnlyAfterReopenOrAnEdit() async {
        let vm = makeVM()
        vm.setText("dash:?r=https://merchant.example/pay/1")
        await vm.continueTapped()
        XCTAssertFalse(vm.canContinue)
        vm.endChecking(vm.beginChecking())
        XCTAssertEqual(vm.state, .entered)
        XCTAssertFalse(vm.canContinue, "the fetch's end opened the next screen")
        await vm.continueTapped()
        XCTAssertEqual(handed.count, 1)
        vm.reopen()
        XCTAssertTrue(vm.canContinue)
        await vm.continueTapped()
        XCTAssertEqual(handed.count, 2)
        vm.setText(core(network))
        XCTAssertTrue(vm.canContinue, "an edit gives the field back")
        await vm.continueTapped()
        XCTAssertEqual(handed.count, 3)
    }

    /// Clearing drops the link an empty field holds (a scanned request without an address).
    func testClearingAnEmptyFieldDropsTheLinkItHolds() async throws {
        let vm = makeVM()
        vm.show(try XCTUnwrap(scanned("dash:?r=https://merchant.example/pay/1")))
        vm.clear()
        vm.setText(core(network))
        await vm.continueTapped()
        XCTAssertNil(handed.last?.0.paymentRequestURL)
    }

    func testAFoundIdentityGoesOnOnce() async {
        let id = identityID()
        let recipient = IdentityRecipient(id: id, username: "alice", isOwnCurrentIdentity: false)
        lookup.results = [.found(recipient), .found(recipient)]
        let vm = makeVM()
        vm.setText(id)
        await vm.continueTapped()
        await vm.continueTapped()
        XCTAssertEqual(lookup.lookedUp.count, 1)
        XCTAssertEqual(handed.count, 1)
    }

    // MARK: - Return

    /// The same link pasted with two line breaks is an edit, not Return: it stays broken and the parser refuses it.
    func testALinkPastedWithTwoBreaksIsAnEdit() async {
        let address = core(network)
        let vm = makeVM()
        vm.setText("dash:\(address)?amount=10")
        vm.setText("dash:\(address)?amount=1\n\n0")
        XCTAssertEqual(vm.text, "dash:\(address)?amount=1\n\n0")
        await vm.continueTapped()
        guard case .invalid = vm.state else { return XCTFail("expected .invalid, got \(vm.state)") }
    }

    /// Deleting the line break of a link pasted broken across lines is an edit: it repairs the link.
    func testDeletingALinksLineBreakRepairsIt() async {
        let address = core(network)
        let vm = makeVM()
        vm.setText("dash:\(address)?amount=1\n0")
        vm.setText("dash:\(address)?amount=10")
        XCTAssertEqual(vm.text, "dash:\(address)?amount=10")
        await vm.continueTapped()
        XCTAssertEqual(handed.last?.0.amountDuffs, 1_000_000_000)
    }

    /// What the clipboard held is not offered again after Address handed a destination on: Back shows the button.
    /// Return closes the keyboard and is no edit: the link the field holds keeps its terms.
    func testReturnKeepsTheLinkTheFieldHolds() async {
        let address = core(network)
        pasteboard.content = "dash:\(address)?amount=2&label=Shop"
        let vm = makeVM()
        vm.showClipboard()
        vm.fillFromClipboard()
        vm.isFieldFocused = true
        vm.setText(vm.text + "\n")
        XCTAssertFalse(vm.isFieldFocused)
        await vm.continueTapped()
        XCTAssertEqual(handed.last?.0.amountDuffs, 200_000_000)
        XCTAssertEqual(handed.last?.0.label, "Shop")
    }

    /// Return in the middle of a link is no edit either.
    func testReturnInsideALinkKeepsIt() async {
        let address = core(network)
        pasteboard.content = "dash:\(address)?amount=2&label=Shop"
        let vm = makeVM()
        vm.showClipboard()
        vm.fillFromClipboard()
        let link = vm.text
        vm.setText(link.replacingOccurrences(of: "&label", with: "\n&label"))
        XCTAssertEqual(vm.text, link)
        await vm.continueTapped()
        XCTAssertEqual(handed.last?.0.amountDuffs, 200_000_000)
        XCTAssertEqual(handed.last?.0.label, "Shop")
    }


    func testHandingOnPutsTheClipboardRowBackToItsButton() async {
        pasteboard.content = core(network)
        let vm = makeVM()
        vm.setText(core(network))
        vm.showClipboard()
        await vm.continueTapped()
        XCTAssertEqual(handed.count, 1)
        XCTAssertEqual(vm.clipboard, .button)
    }

    func testTappingTheClipboardDestinationFillsTheField() {
        let address = core(network)
        pasteboard.content = address
        let vm = makeVM()
        vm.showClipboard()
        vm.fillFromClipboard()
        XCTAssertEqual(vm.text, address)
        XCTAssertEqual(vm.state, .entered)
        XCTAssertEqual(vm.clipboard, .button, "the row goes back to its button once the field is filled")
        XCTAssertTrue(vm.canContinue)
        XCTAssertTrue(handed.isEmpty, "a tap fills; Continue goes on")
    }

    /// SCR-02, AC-03: the row shows the whole link, a tap fills the field with it, and Continue goes on with it whole.
    func testAClipboardPaymentRequestLinkIsShownWholeAndFillsTheField() async {
        let link = "dash:?r=https%3A%2F%2Fmerchant.example%2Fpr"
        pasteboard.content = link
        let vm = makeVM()
        vm.showClipboard()
        guard let row = found(vm) else { return }
        XCTAssertEqual(row.destination.type, .paymentRequest)
        XCTAssertEqual(row.shown, link)
        vm.fillFromClipboard()
        XCTAssertEqual(vm.text, link)
        XCTAssertTrue(handed.isEmpty)
        XCTAssertTrue(vm.canContinue)
        await vm.continueTapped()
        XCTAssertEqual(handed.count, 1)
        XCTAssertEqual(handed.first?.0, row.destination)
        XCTAssertNil(handed.first?.1)
    }

    func testAClipboardDashLinkIsShownWholeAndContinueKeepsItsTerms() async {
        let address = core(network)
        let link = "dash:\(address)?amount=1.5&label=Shop"
        pasteboard.content = "  \(link)\n"
        let vm = makeVM()
        vm.showClipboard()
        guard let row = found(vm) else { return }
        XCTAssertEqual(row.shown, link, "the whole link, not its bare address")
        vm.fillFromClipboard()
        XCTAssertEqual(vm.text, link)
        XCTAssertTrue(handed.isEmpty)
        await vm.continueTapped()
        XCTAssertEqual(handed.first?.0, row.destination)
        XCTAssertEqual(handed.first?.0.amountDuffs, 150_000_000)
        XCTAssertEqual(handed.first?.0.label, "Shop")
    }

    /// A link put in the field from the clipboard stays there, so Continue after Back goes on with it whole again.
    func testAClipboardLinkStaysInTheFieldAndContinueHandsItOnWhole() async {
        let address = core(network)
        pasteboard.content = "dash:\(address)?amount=2&label=Shop"
        let vm = makeVM()
        vm.showClipboard()
        vm.fillFromClipboard()
        await vm.continueTapped()
        vm.reopen()
        await vm.continueTapped()
        XCTAssertEqual(handed.count, 2)
        XCTAssertEqual(handed.last?.0.amountDuffs, 200_000_000)
        XCTAssertEqual(handed.last?.0.label, "Shop")

        vm.setText(address)
        await vm.continueTapped()
        XCTAssertNil(handed.last?.0.amountDuffs, "an edit drops the link")
    }

    func testClipboardWithNoDestinationFillsNothingAndOffersTheButtonAgain() {
        pasteboard.content = "just some words"
        let vm = makeVM()
        vm.showClipboard()
        XCTAssertEqual(vm.clipboard, .nothing)
        XCTAssertEqual(vm.text, "")
        XCTAssertFalse(vm.canContinue)

        let address = core(network)
        pasteboard.content = address
        vm.showClipboard()
        XCTAssertEqual(pasteboard.readCount, 2, "Show clipboard reads again after nothing was found")
        XCTAssertEqual(found(vm)?.shown, address)
    }

    /// Showing the clipboard does not change whether the field can continue.
    func testShowingTheClipboardKeepsATypedAddressAbleToContinue() async {
        let address = core(network)
        for content in [nil, "just some words", core(network)] as [String?] {
            pasteboard.content = content
            let vm = makeVM()
            vm.setText(address)
            vm.showClipboard()
            XCTAssertEqual(vm.state, .entered, "clipboard \(content ?? "empty")")
            XCTAssertTrue(vm.canContinue, "clipboard \(content ?? "empty")")
            await vm.continueTapped()
            XCTAssertEqual(handed.last?.0.text, address, "clipboard \(content ?? "empty")")
        }
    }

    /// AC-13b: showing the clipboard over a field in error keeps the error and its Try again.
    func testShowingTheClipboardKeepsTheFieldsErrorAndTryAgain() async {
        pasteboard.content = core(network)

        let invalid = makeVM()
        invalid.setText("not an address")
        await invalid.continueTapped()
        invalid.showClipboard()
        XCTAssertEqual(invalid.state, .invalid(.invalid))
        XCTAssertFalse(invalid.canContinue)

        lookup.results = [.notFound]
        let notFound = makeVM()
        notFound.setText(identityID())
        await notFound.continueTapped()
        notFound.showClipboard()
        XCTAssertEqual(notFound.state, .notFound)

        let recipient = IdentityRecipient(id: identityID(), username: "alice", isOwnCurrentIdentity: false)
        lookup.results = [.couldNotCheck, .found(recipient)]
        let failed = makeVM()
        failed.setText(identityID())
        await failed.continueTapped()
        failed.showClipboard()
        XCTAssertEqual(failed.state, .checkFailed)
        guard case .found = failed.clipboard else { return XCTFail("expected the clipboard row, got \(failed.clipboard)") }
        await failed.retry()
        XCTAssertEqual(handed.last?.1, recipient, "Try again still works with the clipboard row shown")
    }

    /// A declined paste says nothing about the clipboard: the button stays, with no "nothing found".
    func testADeclinedPasteKeepsTheButton() {
        pasteboard.content = core(network)
        pasteboard.declines = true
        let vm = makeVM()
        vm.showClipboard()
        XCTAssertEqual(vm.clipboard, .button)
    }

    func testEmptyClipboardIsNothing() {
        pasteboard.content = nil
        let vm = makeVM()
        vm.showClipboard()
        XCTAssertEqual(vm.clipboard, .nothing)
        XCTAssertEqual(vm.text, "")
    }

    func testClipboardAddressOfAnotherNetworkIsNotOffered() {
        pasteboard.content = core(.mainnet)
        let vm = makeVM(network: .testnet)
        vm.showClipboard()
        XCTAssertEqual(vm.clipboard, .nothing)
    }

    /// The field is read-only while it is checked: the clipboard can be neither read nor put in it.
    func testTheClipboardRowDoesNothingWhileTheFieldIsChecked() async throws {
        let id = identityID()
        lookup.suspends = true
        pasteboard.content = core(network)
        let vm = makeVM()
        vm.setText(id)
        vm.showClipboard()
        let task = Task { await vm.continueTapped() }
        try await waitUntilLookupSuspended()
        vm.fillFromClipboard()
        XCTAssertEqual(vm.text, id)
        let reads = pasteboard.readCount
        vm.showClipboard()
        XCTAssertEqual(pasteboard.readCount, reads)
        lookup.resume(.notFound)
        await task.value
        XCTAssertEqual(vm.state, .notFound)
    }

    // MARK: - entered / invalid (AC-02)

    func testTypingEnablesContinue() {
        let vm = makeVM()
        vm.setText(core(network))
        XCTAssertEqual(vm.state, .entered)
        XCTAssertTrue(vm.canContinue)
        XCTAssertTrue(handed.isEmpty, "typing alone hands nothing on")
    }

    func testClearingTheFieldReturnsToDefault() {
        let vm = makeVM()
        vm.setText(core(network))
        vm.clear()
        XCTAssertEqual(vm.text, "")
        XCTAssertEqual(vm.state, .initial)
        XCTAssertFalse(vm.canContinue)
    }

    // MARK: - Return in the field

    /// The field wraps to a second line, so Return reaches it as a newline: it ends editing instead.
    func testReturnEndsEditingAndLeavesNoNewline() {
        let vm = makeVM()
        let address = core(network)
        vm.isFieldFocused = true
        vm.setText(address)
        XCTAssertTrue(vm.isFieldFocused, "typing keeps the keyboard up")
        vm.setText(address + "\n")
        XCTAssertEqual(vm.text, address)
        XCTAssertFalse(vm.isFieldFocused)
        XCTAssertEqual(vm.state, .entered)
    }

    func testReturnInAnEmptyFieldEndsEditingAndLeavesItEmpty() {
        let vm = makeVM()
        vm.isFieldFocused = true
        vm.setText("\n")
        XCTAssertEqual(vm.text, "")
        XCTAssertEqual(vm.state, .initial)
        XCTAssertFalse(vm.isFieldFocused)
    }

    /// Address must not leave the screen with the keyboard up: SwiftUI then keeps the keyboard inset stale and the
    /// next keyboard covers Continue when the user comes back.
    func testHandingTheDestinationOnEndsEditingFirst() async {
        let vm = makeVM()
        var focusedWhenHandedOn = true
        vm.onResolved = { [unowned vm] _, _ in focusedWhenHandedOn = vm.isFieldFocused }
        vm.isFieldFocused = true
        vm.setText(core(network))
        await vm.continueTapped()
        XCTAssertFalse(focusedWhenHandedOn, "the keyboard is down before the flow moves on")
    }

    func testHandingAnIdentityOnEndsEditingFirst() async {
        lookup.results = [.found(IdentityRecipient(id: identityID(), username: "alice", isOwnCurrentIdentity: false))]
        let vm = makeVM()
        var focusedWhenHandedOn = true
        vm.onResolved = { [unowned vm] _, _ in focusedWhenHandedOn = vm.isFieldFocused }
        vm.isFieldFocused = true
        vm.setText(identityID())
        await vm.continueTapped()
        XCTAssertFalse(focusedWhenHandedOn, "the keyboard is down before the flow moves on")
    }

    func testPastedTextWithLineBreaksIsEnteredWithoutThem() {
        let vm = makeVM()
        let address = core(network)
        vm.isFieldFocused = true
        vm.setText(address + "\r\n")
        XCTAssertEqual(vm.text, address)
        XCTAssertFalse(vm.isFieldFocused)
        vm.setText(String(address.prefix(10)) + "\n" + String(address.dropFirst(10)))
        XCTAssertEqual(vm.text, address)
    }

    /// A link pasted with a line break inside its query keeps it, so the parser refuses it: joined up, `amount=1` and
    /// `0` would read as 10 DASH.
    func testAPastedLinkKeepsItsInteriorLineBreakAndIsInvalid() async {
        let vm = makeVM()
        vm.isFieldFocused = true
        vm.setText("dash:\(core(network))?amount=1\n0")
        XCTAssertFalse(vm.isFieldFocused)
        XCTAssertEqual(vm.text, "dash:\(core(network))?amount=1\n0")
        await vm.continueTapped()
        XCTAssertEqual(vm.state, .invalid(.invalid))
        XCTAssertTrue(handed.isEmpty)
        vm.setText("dash:\(core(network))?amount=1\n")
        XCTAssertEqual(vm.text, "dash:\(core(network))?amount=1", "Return after a link only ends editing")
    }

    /// A link typed into the field keeps the space between two words of its label: each edit reaches `setText` on
    /// its own, and the one ending in a space is not trimmed.
    func testTypingALinkKeepsTheSpaceBetweenTheWordsOfItsLabel() async {
        let vm = makeVM()
        let link = "dash:\(core(network))?amount=1&label=Coffee Shop"
        for character in link {
            vm.setText(vm.text + String(character))
        }
        XCTAssertEqual(vm.text, link)
        await vm.continueTapped()
        XCTAssertEqual(handed.last?.0.label, "Coffee Shop")
    }

    /// A `dashwallet://pay=` link is read as a scan reads it, whether it is pasted, shown from the clipboard or typed.
    func testADashwalletPayLinkIsReadOnEveryPath() async {
        let address = core(network)
        let link = "dashwallet://pay=\(address)&amount=1&sender=v4v.app"
        pasteboard.content = link
        let vm = makeVM()
        vm.showClipboard()
        XCTAssertEqual(found(vm)?.destination.amountDuffs, 100_000_000)
        vm.fillFromClipboard()
        await vm.continueTapped()
        XCTAssertEqual(handed.last?.0.text, address)
        XCTAssertNil(handed.last?.0.callbackScheme, "a link the wallet read names no app to call back")

        let typed = makeVM()
        typed.setText(link)
        await typed.continueTapped()
        XCTAssertEqual(handed.last?.0.text, address)
        XCTAssertEqual(handed.last?.0.amountDuffs, 100_000_000)
    }

    /// Show clipboard offers a complete link whose label has a space, with its terms.
    func testShowClipboardOffersACompleteLinkWithASpacedLabel() {
        pasteboard.content = "dash:\(core(network))?label=Coffee Shop&amount=1"
        let vm = makeVM()
        vm.showClipboard()
        guard let row = found(vm) else { return }
        XCTAssertEqual(row.destination.label, "Coffee Shop")
        XCTAssertEqual(row.destination.amountDuffs, 100_000_000)
    }

    func testGarbageIsInvalidAndCannotContinue() async {
        let vm = makeVM()
        vm.setText("not-an-address")
        await vm.continueTapped()
        XCTAssertEqual(vm.state, .invalid(.invalid))
        XCTAssertFalse(vm.canContinue)
        XCTAssertTrue(handed.isEmpty, "AC-02: nothing invalid reaches the next step")
        XCTAssertTrue(lookup.lookedUp.isEmpty)
    }

    func testAddressOfAnotherNetworkIsInvalidWithTheWrongNetworkReason() async {
        let vm = makeVM(network: .testnet)
        vm.setText(core(.mainnet))
        await vm.continueTapped()
        XCTAssertEqual(vm.state, .invalid(.wrongNetwork))
        XCTAssertFalse(vm.canContinue)
        XCTAssertTrue(handed.isEmpty)
    }

    func testEditingAfterInvalidClearsTheErrorAndReenablesContinue() async {
        let vm = makeVM()
        vm.setText("not-an-address")
        await vm.continueTapped()
        vm.setText(core(network))
        XCTAssertEqual(vm.state, .entered)
        XCTAssertTrue(vm.canContinue)
    }

    // MARK: - Continue hands the destination on

    func testContinueOnACoreAddressHandsTheDestinationOn() async {
        let address = core(network)
        let vm = makeVM()
        vm.setText("  \(address)\n")
        await vm.continueTapped()
        XCTAssertEqual(handed.count, 1)
        XCTAssertEqual(handed.first?.0.type, .coreAddress)
        XCTAssertEqual(handed.first?.0.text, address)
        XCTAssertNil(handed.first?.1, "no recipient for a plain address")
        XCTAssertTrue(lookup.lookedUp.isEmpty, "no Platform lookup for an address")
    }

    func testContinueUsesTheNetworkItWasGiven() async {
        let vm = makeVM(network: .mainnet)
        vm.setText(core(.mainnet))
        await vm.continueTapped()
        XCTAssertEqual(handed.first?.0.type, .coreAddress)
    }

    func testContinueOnADashLinkKeepsTheAmount() async {
        let vm = makeVM()
        vm.setText("dash:\(core(network))?amount=1.5")
        await vm.continueTapped()
        XCTAssertEqual(handed.first?.0.type, .coreAddress)
        XCTAssertEqual(handed.first?.0.amountDuffs, 150_000_000)
    }

    func testContinueOnAPaymentRequestLinkHandsTheRequestOn() async {
        let vm = makeVM()
        vm.setText("dash:?r=https://merchant.example/pay/1")
        await vm.continueTapped()
        XCTAssertEqual(handed.first?.0.type, .paymentRequest)
        XCTAssertEqual(handed.first?.0.paymentRequestURL, URL(string: "https://merchant.example/pay/1"))
        XCTAssertTrue(lookup.lookedUp.isEmpty)
    }

    // MARK: - Identity ID (AC-13, AC-13b)

    func testIdentityIDGoesThroughCheckingThenHandsOnTheRecipient() async throws {
        let id = identityID()
        let recipient = IdentityRecipient(id: id, username: "alice", isOwnCurrentIdentity: false)
        lookup.suspends = true
        let vm = makeVM()
        vm.setText(id)
        let task = Task { await vm.continueTapped() }
        try await waitUntilLookupSuspended()
        XCTAssertEqual(vm.state, .checking)
        XCTAssertFalse(vm.canContinue, "Continue is a loading button while checking")
        XCTAssertTrue(vm.isFieldReadOnly)
        lookup.resume(.found(recipient))
        await task.value
        XCTAssertEqual(lookup.lookedUp.first?.id, id)
        XCTAssertEqual(lookup.lookedUp.first?.network, network)
        XCTAssertEqual(handed.count, 1)
        XCTAssertEqual(handed.first?.0.type, .identityID)
        XCTAssertEqual(handed.first?.1, recipient)
    }

    /// The holder went back or closed while the identity was looked up: its answer reaches nothing.
    func testALookupThatFinishesAfterAddressClosedHandsNothingOn() async throws {
        let id = identityID()
        lookup.suspends = true
        let vm = makeVM()
        vm.setText(id)
        let task = Task { await vm.continueTapped() }
        try await waitUntilLookupSuspended()
        vm.close()
        lookup.resume(.found(IdentityRecipient(id: id, username: "alice", isOwnCurrentIdentity: false)))
        await task.value
        XCTAssertTrue(handed.isEmpty)
    }

    /// Nothing is handed on once Address closed, whatever the destination.
    func testContinueAfterAddressClosedHandsNothingOn() async throws {
        let vm = makeVM()
        vm.setText(core(network))
        vm.close()
        await vm.continueTapped()
        await vm.handleScanned(try XCTUnwrap(scanned(core(network))))
        XCTAssertTrue(handed.isEmpty)
    }

    /// A lookup reports only for what the field still holds: a destination a scan or a link put in the field while
    /// it ran decides the field, not the older answer.
    func testALookupForContentsTheFieldNoLongerHoldsReportsNothing() async throws {
        let id = identityID()
        lookup.suspends = true
        let vm = makeVM()
        vm.setText(id)
        let task = Task { await vm.continueTapped() }
        try await waitUntilLookupSuspended()
        let address = core(network)
        vm.show(try XCTUnwrap(scanned(address)))
        lookup.resume(.found(IdentityRecipient(id: id, username: "alice", isOwnCurrentIdentity: false)))
        await task.value
        XCTAssertTrue(handed.isEmpty, "the old Identity is not handed on")
        XCTAssertEqual(vm.text, address)
        XCTAssertEqual(vm.state, .entered)
    }

    /// A cancelled lookup is not a failed check: it changes nothing.
    func testACancelledLookupReportsNothing() async throws {
        let id = identityID()
        lookup.suspends = true
        let vm = makeVM()
        vm.setText(id)
        let task = Task { await vm.continueTapped() }
        try await waitUntilLookupSuspended()
        task.cancel()
        lookup.resume(.couldNotCheck)
        await task.value
        XCTAssertEqual(vm.state, .entered, "not a failed check, and the field can continue again")
        XCTAssertTrue(handed.isEmpty)
    }

    /// A second Continue while the Identity is checked does nothing: one lookup, one hand-on.
    func testASecondContinueWhileCheckingStartsNoSecondLookup() async throws {
        let id = identityID()
        let recipient = IdentityRecipient(id: id, username: "alice", isOwnCurrentIdentity: false)
        lookup.suspends = true
        let vm = makeVM()
        vm.setText(id)
        let first = Task { await vm.continueTapped() }
        try await waitUntilLookupSuspended()
        await vm.continueTapped()
        lookup.resume(.found(recipient))
        await first.value
        XCTAssertEqual(lookup.lookedUp.count, 1)
        XCTAssertEqual(handed.count, 1)
    }

    func testFoundIdentityWithoutUsernameStillContinues() async {
        let id = identityID()
        let recipient = IdentityRecipient(id: id, username: nil, isOwnCurrentIdentity: false)
        lookup.results = [.found(recipient)]
        let vm = makeVM()
        vm.setText(id)
        await vm.continueTapped()
        XCTAssertEqual(handed.first?.1, recipient)
        XCTAssertNil(handed.first?.1?.username)
    }

    func testOwnCurrentIdentityIsHandedOnFlagged() async {
        let id = identityID()
        let recipient = IdentityRecipient(id: id, username: "me", isOwnCurrentIdentity: true)
        lookup.results = [.found(recipient)]
        let vm = makeVM()
        vm.setText(id)
        await vm.continueTapped()
        XCTAssertEqual(handed.first?.1?.isOwnCurrentIdentity, true)
    }

    func testIdentityNotFoundBlocksContinueUntilEdited() async {
        lookup.results = [.notFound]
        let vm = makeVM()
        vm.setText(identityID())
        await vm.continueTapped()
        XCTAssertEqual(vm.state, .notFound)
        XCTAssertFalse(vm.canContinue)
        XCTAssertFalse(vm.isFieldReadOnly)
        XCTAssertTrue(handed.isEmpty)
        vm.setText(core(network))
        XCTAssertEqual(vm.state, .entered)
        XCTAssertTrue(vm.canContinue)
    }

    func testCouldNotCheckIsNotNotFoundAndRetryRunsTheLookupAgain() async {
        let id = identityID()
        let recipient = IdentityRecipient(id: id, username: nil, isOwnCurrentIdentity: false)
        lookup.results = [.couldNotCheck, .found(recipient)]
        let vm = makeVM()
        vm.setText(id)
        await vm.continueTapped()
        XCTAssertEqual(vm.state, .checkFailed)
        XCTAssertFalse(vm.canContinue)
        XCTAssertTrue(handed.isEmpty)
        await vm.retry()
        XCTAssertEqual(lookup.lookedUp.count, 2)
        XCTAssertEqual(lookup.lookedUp.last?.id, id)
        XCTAssertEqual(handed.first?.1, recipient)
    }

    func testRetryThatFailsAgainStaysCheckFailed() async {
        lookup.results = [.couldNotCheck, .couldNotCheck]
        let vm = makeVM()
        vm.setText(identityID())
        await vm.continueTapped()
        await vm.retry()
        XCTAssertEqual(vm.state, .checkFailed)
        XCTAssertTrue(handed.isEmpty)
    }

    // MARK: - scan

    /// The destination a scan builds. A code the parser refuses never reaches Address (`DestinationParserTests`; the
    /// scanner's own refusals are tested with `ScanInput` in the flow's part of the stack).
    private func scanned(_ text: String) -> Destination? {
        guard case .success(let destination) = DestinationParser.parse(text, network: network) else { return nil }
        return destination
    }

    func testScannedAddressIsHandedOn() async throws {
        let address = core(network)
        let vm = makeVM()
        await vm.handleScanned(try XCTUnwrap(scanned(address)))
        XCTAssertEqual(handed.first?.0.text, address)
    }

    func testScannedIdentityIDFillsTheFieldAndGoesThroughChecking() async throws {
        let id = identityID()
        lookup.suspends = true
        let vm = makeVM()
        let destination = try XCTUnwrap(scanned(id))
        let task = Task { await vm.handleScanned(destination) }
        try await waitUntilLookupSuspended()
        XCTAssertEqual(vm.text, id)
        XCTAssertEqual(vm.state, .checking)
        lookup.resume(.notFound)
        await task.value
        XCTAssertEqual(vm.state, .notFound)
        XCTAssertTrue(handed.isEmpty)
    }

    func testScannedIdentityIDThatCannotBeCheckedOffersRetry() async throws {
        lookup.results = [.couldNotCheck]
        let vm = makeVM()
        await vm.handleScanned(try XCTUnwrap(scanned(identityID())))
        XCTAssertEqual(vm.state, .checkFailed)
    }

    // MARK: - Identity links (dashpay/dashwallet-ios#1383)

    func testAnIdentityLinkTypedInTheFieldIsCheckedAndKeepsItsAmount() async {
        let id = identityID()
        let recipient = IdentityRecipient(id: id, username: "alice", isOwnCurrentIdentity: false)
        lookup.results = [.found(recipient)]
        let vm = makeVM()
        vm.setText("dash:\(id)?amount=0.1")
        await vm.continueTapped()
        XCTAssertEqual(lookup.lookedUp.map(\.id), [id])
        XCTAssertEqual(handed.first?.0.type, .identityID)
        XCTAssertEqual(handed.first?.0.amountDuffs, 10_000_000)
        XCTAssertEqual(handed.first?.1, recipient)
    }

    func testAClipboardIdentityLinkIsCheckedBeforeItIsHandedOnAndKeepsItsAmount() async {
        let id = identityID()
        let recipient = IdentityRecipient(id: id, username: "alice", isOwnCurrentIdentity: false)
        lookup.results = [.found(recipient)]
        pasteboard.content = "dash:\(id)?amount=0.1"
        let vm = makeVM()
        vm.showClipboard()
        vm.fillFromClipboard()
        XCTAssertTrue(handed.isEmpty, "an Identity is never handed on before it is checked")
        XCTAssertEqual(vm.text, "dash:\(id)?amount=0.1")
        await vm.continueTapped()
        XCTAssertEqual(lookup.lookedUp.map(\.id), [id])
        XCTAssertEqual(handed.first?.0.amountDuffs, 10_000_000)
        XCTAssertEqual(handed.first?.1, recipient)
    }

    func testAScannedIdentityLinkKeepsItsAmountThroughARetry() async throws {
        let id = identityID()
        let recipient = IdentityRecipient(id: id, username: "alice", isOwnCurrentIdentity: false)
        lookup.results = [.couldNotCheck, .found(recipient)]
        let vm = makeVM()
        await vm.handleScanned(try XCTUnwrap(scanned("dash:\(id)?amount=0.1")))
        XCTAssertEqual(vm.text, id)
        XCTAssertEqual(vm.state, .checkFailed)
        await vm.retry()
        XCTAssertEqual(handed.first?.0.amountDuffs, 10_000_000)
        XCTAssertEqual(handed.first?.1, recipient)
    }

    func testEditingTheFieldAfterAnIdentityLinkDropsTheLinksAmount() async {
        let id = identityID()
        let recipient = IdentityRecipient(id: id, username: "alice", isOwnCurrentIdentity: false)
        lookup.results = [.found(recipient)]
        pasteboard.content = "dash:\(id)?amount=0.1"
        let vm = makeVM()
        vm.showClipboard()
        vm.fillFromClipboard()
        vm.setText(id)
        await vm.continueTapped()
        XCTAssertNil(handed.first?.0.amountDuffs, "the field is what the user typed now")
    }

    // MARK: - A Platform address the network does not credit (ADR-0102)

    private let classical = PlatformAddressSample.p2pkh(isMainnet: false)
    private let postQuantum = PlatformAddressSample.p2pqkh(isMainnet: false)

    func testAPlatformAddressTheNetworkCreditsGoesOnWithoutAskingIt() async {
        for (address, version) in [(classical, nil), (classical, 15), (postQuantum, 16)] as [(String, UInt32?)] {
            protocolVersion.verifiedVersion = version
            handed = []
            let vm = makeVM()
            vm.setText(address)
            await vm.continueTapped()
            XCTAssertEqual(handed.first?.0.text, address)
            XCTAssertEqual(protocolVersion.refreshes, 0, "\(address) at \(String(describing: version))")
        }
    }

    /// From protocol 16 a classical address is refused on the field, before the amount, typed or scanned; an edit
    /// lifts the refusal.
    func testARetiredAddressStopsOnAddress() async throws {
        protocolVersion.verifiedVersion = 16
        let typed = makeVM()
        typed.setText(classical)
        await typed.continueTapped()
        let linked = makeVM()
        await linked.handleScanned(try XCTUnwrap(scanned("dash:\(classical)?amount=0.1")))
        for vm in [typed, linked] {
            XCTAssertEqual(vm.state, .refused(.retired))
            XCTAssertFalse(vm.canContinue)
            XCTAssertFalse(vm.canRetry, "the network does not go back")
            XCTAssertFalse(vm.isFieldReadOnly)
            vm.setText(postQuantum)
            XCTAssertEqual(vm.state, .entered)
        }
        XCTAssertTrue(handed.isEmpty)
        XCTAssertEqual(protocolVersion.refreshes, 0)
    }

    /// A post-quantum address with a version that does not allow it yet is judged by a fresh answer of the network.
    func testAPostQuantumAddressAsksTheNetworkBeforeItIsRefused() async {
        let table: [(before: UInt32?, after: UInt32?, AddressViewModel.State?)] = [
            (nil, nil, .refused(.versionUnknown)), (nil, 15, .refused(.notActiveYet)), (15, 15, .refused(.notActiveYet)),
            (nil, 16, nil), (15, 16, nil)
        ]
        for (before, after, refused) in table {
            protocolVersion.verifiedVersion = before
            protocolVersion.afterRefresh = [after]
            handed = []
            let asked = protocolVersion.refreshes
            let vm = makeVM()
            vm.setText(postQuantum)
            await vm.continueTapped()
            let name = "\(String(describing: before)) then \(String(describing: after))"
            XCTAssertEqual(protocolVersion.refreshes, asked + 1, name)
            if let refused { XCTAssertEqual(vm.state, refused, name) }
            XCTAssertEqual(handed.count, refused == nil ? 1 : 0, name)
        }
    }

    /// Only a version the network did not give offers Try again, which asks it once more.
    func testAnUnknownVersionOffersTryAgainThatGoesOnWithTheWholeLink() async throws {
        protocolVersion.afterRefresh = [nil, 16]
        let vm = makeVM()
        await vm.handleScanned(try XCTUnwrap(scanned("dash:\(postQuantum)?amount=0.1")))
        XCTAssertEqual(vm.state, .refused(.versionUnknown))
        XCTAssertTrue(vm.canRetry)
        XCTAssertTrue(handed.isEmpty)
        await vm.retry()
        XCTAssertEqual(handed.first?.0.text, postQuantum)
        XCTAssertEqual(handed.first?.0.amountDuffs, 10_000_000, "the link's amount is kept")
        XCTAssertFalse(vm.canRetry)
    }

    /// The field is held while the network is asked; an answer for contents that are gone reports nothing.
    func testAnAnswerForAnEarlierAddressReportsNothing() async {
        protocolVersion.suspends = true
        protocolVersion.afterRefresh = [16]
        let vm = makeVM()
        vm.setText(postQuantum)
        let asking = Task { await vm.continueTapped() }
        for _ in 0 ..< 1000 where !protocolVersion.isWaiting { await Task.yield() }
        XCTAssertEqual(vm.state, .checking)
        XCTAssertTrue(vm.isFieldReadOnly)
        vm.clear()
        protocolVersion.release()
        await asking.value
        XCTAssertEqual(vm.state, .initial)
        XCTAssertTrue(handed.isEmpty)
    }

    /// A payment request is paid to the address it carries: the link's own address is not judged.
    func testALinkWithAPaymentRequestIsNotJudgedByItsAddress() async throws {
        protocolVersion.verifiedVersion = 16
        let vm = makeVM()
        await vm.handleScanned(Destination(type: .platformAddress, text: classical,
                                           paymentRequestURL: URL(string: "https://merchant.example/pr")))
        XCTAssertEqual(handed.count, 1)
    }
}
