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

#if DASHPAY
/// The contact profile's Pay (pay-contact-from-profile AC-01…AC-05, AC-07): the pay choice, then the profile's Core
/// payment, the Send flow over the profile, or the Core payment «Pay via Core» opens; the profile stays open under
/// each of them and closes for a contact gone from the list only once the last is over.
@MainActor
final class ContactProfilePayViewModelTests: XCTestCase {
    private let alice = ContactItem.fixture(idByte: 0xC1, relationship: .established, username: "alice",
                                            createdAt: Date(timeIntervalSince1970: 1))
    private var logged: [String] = []

    /// The active identity's established contacts, as the profile's Pay steps read them.
    @MainActor
    private final class Contacts: EstablishedContactChecking {
        var held: [ContactItem] = []

        func contact(contactIdentityId: Data) -> ContactItem? {
            held.first { $0.contactIdentityId == contactIdentityId }
        }
    }

    private let contacts = Contacts()

    /// The profile reads the profile asks for, by contact.
    @MainActor
    private final class Profiles: ContactProfileRefreshing {
        private(set) var reads: [Data] = []
        var onRead: (() -> Void)?

        func refresh(contactIdentityId: Data) async {
            reads.append(contactIdentityId)
            onRead?()
        }
    }

    private let profiles = Profiles()

    // MARK: - The contact's profile (MO-1237 AC-3)

    /// The profile's opening reads the contact's profile fresh once, through the one refresher; a second appearance
    /// of the same profile reads nothing. Its Pay opens the pay choice, which reads it again on its own opening
    /// (`ContactPayChoiceViewModelTests.testEachOpeningReadsTheContactsProfileOnce`).
    func testTheProfilesOpeningReadsTheContactsProfileOnce() async {
        let vm = makeViewModel()
        let read = expectation(description: "the profile is read")
        profiles.onRead = { read.fulfill() }
        vm.profileOpened()
        await fulfillment(of: [read], timeout: 2)
        profiles.onRead = nil
        vm.profileOpened()
        let turned = expectation(description: "the main queue turned")
        DispatchQueue.main.async { turned.fulfill() }
        await fulfillment(of: [turned], timeout: 2)
        XCTAssertEqual(profiles.reads, [alice.contactIdentityId])
    }

    private func makeViewModel() -> ContactProfilePayViewModel {
        contacts.held = [alice]
        return ContactProfilePayViewModel(contact: alice, profiles: profiles, contacts: contacts,
                                          log: { [weak self] in self?.logged.append($0) })
    }

    private func target() throws -> ContactTarget { try XCTUnwrap(ContactTarget(contact: alice)) }

    // MARK: - Who gets Pay (AC-02)

    /// The profile's action area, decided in one place for every relationship: Pay only for an established contact
    /// whose Core payment channel works; the others keep what the profile shows today (Accept and Ignore,
    /// «Contact Request Pending», the cannot-be-paid notice). The view draws only from this answer (re-review P7).
    func testTheProfilesActionsFollowTheRelationship() {
        let incoming = ContactItem.fixture(idByte: 1, relationship: .incoming, createdAt: Date())
        let outgoing = ContactItem.fixture(idByte: 2, relationship: .outgoing, createdAt: Date())
        let incomingBroken = ContactItem.fixture(idByte: 5, relationship: .incoming, createdAt: Date(),
                                                 paymentChannelBroken: true)
        let broken = ContactItem.fixture(idByte: 3, relationship: .established, createdAt: Date(),
                                         paymentChannelBroken: true)
        let payable = ContactItem.fixture(idByte: 4, relationship: .established, createdAt: Date())
        typealias Actions = ContactProfilePayViewModel.Actions
        XCTAssertEqual(ContactProfilePayViewModel.actions(for: incoming), Actions.acceptOrIgnore, "incoming request")
        XCTAssertEqual(ContactProfilePayViewModel.actions(for: incomingBroken), Actions.acceptOrIgnore,
                       "incoming request, channel flag set")
        XCTAssertEqual(ContactProfilePayViewModel.actions(for: outgoing), Actions.requestPending, "outgoing request")
        XCTAssertEqual(ContactProfilePayViewModel.actions(for: broken), Actions.cannotBePaid,
                       "established, channel broken")
        XCTAssertEqual(ContactProfilePayViewModel.actions(for: payable), Actions.pay, "established, channel works")
    }

    // MARK: - Routing

    func testPayOpensThePayChoice() {
        let viewModel = makeViewModel()
        XCTAssertTrue(viewModel.tapPay())
        XCTAssertEqual(viewModel.presented, .payChoice)
    }

    func testASecondPayWhileSomethingIsOpenOpensNothing() {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        XCTAssertFalse(viewModel.tapPay())
        XCTAssertEqual(viewModel.presented, .payChoice)
    }

    func testCoreOpensTheProfilesCorePaymentWithNoAmount() {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        viewModel.chooseCore()
        XCTAssertEqual(viewModel.presented, .corePayment(presetDuffs: nil))
    }

    func testShieldedOpensTheSendFlow() {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        XCTAssertNotNil(viewModel.chooseShielded())
        XCTAssertEqual(viewModel.presented, .sendHost)
    }

    func testClosingThePayChoiceLeavesTheProfileWithNothingOpen() {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        viewModel.closePayChoice()
        XCTAssertEqual(viewModel.presented, .none)
        XCTAssertFalse(viewModel.isCoveringProfile)
    }

    func testAChoiceOutsideThePayChoiceDoesNothing() {
        let viewModel = makeViewModel()
        viewModel.chooseCore()
        XCTAssertNil(viewModel.chooseShielded())
        XCTAssertEqual(viewModel.presented, .none)
    }

    // MARK: - The Send flow's ends (AC-03, AC-05)

    func testPayViaCoreOpensTheProfilesCorePaymentWithTheAmount() throws {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        let host = try XCTUnwrap(viewModel.chooseShielded())
        _ = viewModel.sendEnded(.payViaCore(try target(), duffs: 1_000_000), host: host)
        XCTAssertEqual(viewModel.presented, .corePayment(presetDuffs: 1_000_000))
    }

    func testPayViaCoreAfterMaxOpensTheCorePaymentWithNoAmount() throws {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        let host = try XCTUnwrap(viewModel.chooseShielded())
        _ = viewModel.sendEnded(.payViaCore(try target(), duffs: nil), host: host)
        XCTAssertEqual(viewModel.presented, .corePayment(presetDuffs: nil))
    }

    func testEveryOtherEndLandsOnTheProfile() throws {
        let ends: [ExternalSendFlow.Finish?] = [
            nil, .closed, .backToMenu, .toast(title: "Send in progress", message: "Wait"),
            .success(.toast(message: "Sent"), txidWire: nil, callbackURL: nil),
            .success(.transactionDetails, txidWire: Data([1]), callbackURL: nil),
        ]
        for end in ends {
            let viewModel = makeViewModel()
            _ = viewModel.tapPay()
            let host = try XCTUnwrap(viewModel.chooseShielded())
            _ = viewModel.sendEnded(end, host: host)
            XCTAssertEqual(viewModel.presented, .none, "\(String(describing: end))")
        }
    }

    /// AC-07: back from the Core payment «Pay via Core» opened lands on the profile, not on the pay choice.
    func testBackFromTheCorePaymentLandsOnTheProfile() throws {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        let host = try XCTUnwrap(viewModel.chooseShielded())
        _ = viewModel.sendEnded(.payViaCore(try target(), duffs: 1_000_000), host: host)
        viewModel.coreDismissed()
        XCTAssertEqual(viewModel.presented, .none)
    }

    // MARK: - Hold-open (AC-04)

    func testAContactGoneWhileAnythingIsOpenClosesNothing() throws {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        XCTAssertFalse(viewModel.shouldClose(contactListed: false), "pay choice")
        let host = try XCTUnwrap(viewModel.chooseShielded())
        XCTAssertFalse(viewModel.shouldClose(contactListed: false), "Send flow")
        _ = viewModel.sendEnded(.payViaCore(try target(), duffs: nil), host: host)
        _ = viewModel.sendSettled(host: host, contactListed: true)
        XCTAssertFalse(viewModel.shouldClose(contactListed: false), "Core payment")
        viewModel.coreDismissed()
        XCTAssertTrue(viewModel.shouldClose(contactListed: false), "the last one is over")
    }

    /// Back on the profile under the result's Toast: Pay opens again at once (AC-01), while a gone contact's profile
    /// waits for the Toast to leave before it closes (AC-04; re-review P1).
    func testPayOpensUnderTheResultAndTheGoneContactCloseWaitsForIt() throws {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        let host = try XCTUnwrap(viewModel.chooseShielded())
        _ = viewModel.sendEnded(.success(.toast(message: "Sent"), txidWire: nil, callbackURL: nil), host: host)
        XCTAssertFalse(viewModel.isCoveringProfile)
        XCTAssertFalse(viewModel.shouldClose(contactListed: false), "the Toast is still on the profile")
        _ = viewModel.sendSettled(host: host, contactListed: true)
        XCTAssertTrue(viewModel.shouldClose(contactListed: false), "the Toast left")
        XCTAssertTrue(viewModel.tapPay())
        XCTAssertEqual(viewModel.presented, .payChoice)
    }

    func testPayTappedUnderTheResultOpensThePayChoice() throws {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        let host = try XCTUnwrap(viewModel.chooseShielded())
        _ = viewModel.sendEnded(.toast(title: "Send in progress", message: "Wait"), host: host)
        XCTAssertTrue(viewModel.tapPay(), "the Toast does not hold Pay")
        XCTAssertEqual(viewModel.presented, .payChoice)
    }

    /// A report from an earlier Send host changes nothing for the one open now: neither its late end nor its
    /// Toast leaving uncovers the profile or lets a gone contact's profile close under the newer result.
    func testAnEarlierHostsReportsDoNotReachTheLaterOne() throws {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        let first = try XCTUnwrap(viewModel.chooseShielded())
        _ = viewModel.sendEnded(.success(.toast(message: "Sent"), txidWire: nil, callbackURL: nil), host: first)
        _ = viewModel.tapPay()
        let second = try XCTUnwrap(viewModel.chooseShielded())
        XCTAssertNotEqual(first, second)
        _ = viewModel.sendEnded(nil, host: first)
        XCTAssertEqual(viewModel.presented, .sendHost, "the first host's late end left the second open")
        _ = viewModel.sendSettled(host: first, contactListed: true)
        _ = viewModel.sendEnded(.toast(title: "Send in progress", message: "Wait"), host: second)
        XCTAssertFalse(viewModel.shouldClose(contactListed: false), "the second host's Toast is on the profile")
        _ = viewModel.sendSettled(host: second, contactListed: true)
        XCTAssertTrue(viewModel.shouldClose(contactListed: false))
    }

    /// A Pay tap that opens nothing (something Pay opened is still up) says so in the log (spec §6).
    func testARefusedPayTapIsLogged() {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        logged = []
        XCTAssertFalse(viewModel.tapPay())
        XCTAssertEqual(logged, ["Contact profile: Pay refused, pay choice open"])
    }

    // MARK: - A contact gone from the list (re-review Q2)

    /// Only the Pay tap checks that the contact is still established: a gone contact's tap is refused and logged.
    func testAGoneContactsPayTapIsRefused() {
        let viewModel = makeViewModel()
        contacts.held = []
        XCTAssertFalse(viewModel.tapPay())
        XCTAssertEqual(viewModel.presented, .none)
        XCTAssertEqual(logged, ["Contact profile: refused, contact not established (Pay)"])
    }

    /// A contact gone after Pay opened the choice closes nothing (AC-02): the choice's Core and Shielded and
    /// «Pay via Core» open their step, whose Core payment or Continue/Confirm refuses with today's text (AC-02,
    /// AC-06), never a choice that closes on nothing.
    func testTheLaterPayStepsOpenForAContactGoneMeanwhile() throws {
        let core = makeViewModel()
        _ = core.tapPay()
        contacts.held = []
        XCTAssertTrue(core.chooseCore(), "choice Core")
        XCTAssertEqual(core.presented, .corePayment(presetDuffs: nil))

        let shielded = makeViewModel()
        _ = shielded.tapPay()
        contacts.held = []
        XCTAssertNotNil(shielded.chooseShielded(), "choice Shielded")
        XCTAssertEqual(shielded.presented, .sendHost)

        let payViaCore = makeViewModel()
        _ = payViaCore.tapPay()
        let host = try XCTUnwrap(payViaCore.chooseShielded())
        contacts.held = []
        XCTAssertEqual(payViaCore.sendEnded(.payViaCore(try target(), duffs: 1_000), host: host), .openCorePayment,
                       "«Pay via Core» opens the Core payment with the amount")
        XCTAssertEqual(payViaCore.presented, .corePayment(presetDuffs: 1_000))

        XCTAssertFalse(logged.contains { $0.hasPrefix("Contact profile: refused") }, "\(logged)")
    }

    /// The Toast left by a Send whose contact went away holds no Pay: the tap is refused, not opened.
    func testPayUnderTheToastOfAGoneContactIsRefused() throws {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        let host = try XCTUnwrap(viewModel.chooseShielded())
        contacts.held = []
        _ = viewModel.sendEnded(.success(.toast(message: "Sent"), txidWire: nil, callbackURL: nil), host: host)
        XCTAssertFalse(viewModel.tapPay())
        XCTAssertEqual(viewModel.presented, .none)
    }

    // MARK: - What the profile does on the host's two reports (re-review Q3)

    /// `onEnd` opens the profile's Core payment only after «Pay via Core»; every other end opens nothing.
    func testOnlyPayViaCoreOpensTheCorePaymentOnTheHostsEnd() throws {
        let ends: [ExternalSendFlow.Finish?] = [
            nil, .closed, .backToMenu, .toast(title: "Send in progress", message: "Wait"),
            .success(.toast(message: "Sent"), txidWire: nil, callbackURL: nil),
        ]
        for end in ends {
            let viewModel = makeViewModel()
            _ = viewModel.tapPay()
            let host = try XCTUnwrap(viewModel.chooseShielded())
            XCTAssertEqual(viewModel.sendEnded(end, host: host), .nothing, "\(String(describing: end))")
        }
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        let host = try XCTUnwrap(viewModel.chooseShielded())
        XCTAssertEqual(viewModel.sendEnded(.payViaCore(try target(), duffs: 1_000), host: host), .openCorePayment)
    }

    /// `onSettled` closes a gone contact's profile once its Toast left, and nothing else: not a listed contact's,
    /// not one with something still open over it, not another host's result.
    func testTheHostSettlingClosesOnlyAGoneContactsUncoveredProfile() throws {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        let first = try XCTUnwrap(viewModel.chooseShielded())
        _ = viewModel.sendEnded(.success(.toast(message: "Sent"), txidWire: nil, callbackURL: nil), host: first)
        XCTAssertFalse(viewModel.sendSettled(host: first, contactListed: true), "a listed contact stays")

        _ = viewModel.tapPay()
        let second = try XCTUnwrap(viewModel.chooseShielded())
        _ = viewModel.sendEnded(.toast(title: "Send in progress", message: "Wait"), host: second)
        _ = viewModel.tapPay()
        XCTAssertFalse(viewModel.sendSettled(host: second, contactListed: false), "the pay choice is open")
        viewModel.closePayChoice()
        XCTAssertTrue(viewModel.shouldClose(contactListed: false))
        XCTAssertTrue(viewModel.sendSettled(host: second, contactListed: false), "gone, nothing over it, Toast left")
    }

    func testAListedContactNeverClosesTheProfile() {
        let viewModel = makeViewModel()
        XCTAssertFalse(viewModel.shouldClose(contactListed: true))
    }

    // MARK: - Logging (spec §6)

    func testEachStepLogsItsOutcomeClassOnly() throws {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        let host = try XCTUnwrap(viewModel.chooseShielded())
        _ = viewModel.sendEnded(.payViaCore(try target(), duffs: 123_456_789), host: host)
        viewModel.coreDismissed()
        XCTAssertEqual(logged.count, 4, "\(logged)")
        for line in logged {
            XCTAssertTrue(line.hasPrefix("Contact profile:"), line)
            for secret in ["alice", "123456789", "1.23456789", alice.contactIdentityId.hexEncodedString()] {
                XCTAssertFalse(line.contains(secret), "\(secret) in \(line)")
            }
        }
    }
}
#endif
