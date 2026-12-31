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

    /// A request's sender gets the pay choice of someone who is not a contact, a contact gets the contact's.
    func testARequestsProfileOpensThePayChoiceOfANonContact() {
        let reader = ContactRecipientReader()
        let profiles = ContactProfileRefresher()
        let sender = ContactItem.fixture(
            idByte: 0xC7, relationship: .incoming, username: "sam", createdAt: Date(timeIntervalSince1970: 1))
        let friend = ContactItem.fixture(
            idByte: 0xC8, relationship: .established, username: "ann", createdAt: Date(timeIntervalSince1970: 1))
        XCTAssertNil(ContactProfilePayViewModel.payChoice(for: sender, reader: reader, profiles: profiles).contact)
        XCTAssertEqual(
            ContactProfilePayViewModel.payChoice(for: friend, reader: reader, profiles: profiles).contact, friend)
    }

    /// The profile's opening reads the contact's profile fresh once, through the one refresher; a second appearance
    /// of the same profile reads nothing. Its Pay opens the pay choice, which reads it again on its own opening
    /// (`ContactPayChoiceViewModelTests.testEachOpeningReadsTheContactsProfileOnce`).
    func testTheProfilesOpeningReadsTheContactsProfileOnce() async {
        let vm = makeViewModel()
        let read = expectation(description: "the profile is read")
        profiles.onRead = { read.fulfill() }
        vm.profileOpened()
        await fulfillment(of: [read], timeout: 2)
        let again = expectation(description: "a second read")
        again.isInverted = true
        profiles.onRead = { again.fulfill() }
        vm.profileOpened()
        await fulfillment(of: [again], timeout: 0.5)
        XCTAssertEqual(profiles.reads, [alice.contactIdentityId])
    }

    private func makeViewModel() -> ContactProfilePayViewModel {
        contacts.held = [alice]
        return ContactProfilePayViewModel(contact: alice, profiles: profiles, contacts: contacts,
                                          log: { [weak self] in self?.logged.append($0) })
    }

    /// The Send flow's two reports, as the profile's Pay hands them to its presenter.
    @discardableResult
    private func ended(_ viewModel: ContactProfilePayViewModel, _ finish: ExternalSendFlow.Finish?,
                       _ host: UsernamePayPresenter.SendHost) -> UsernamePayPresenter.AfterSendEnd {
        viewModel.presenter.sendEnded(finish, contact: alice, host: host)
    }

    @discardableResult
    private func settled(_ viewModel: ContactProfilePayViewModel, _ host: UsernamePayPresenter.SendHost,
                         listed: Bool) -> Bool {
        viewModel.presenter.sendSettled(host: host, mayClose: viewModel.mayClose(contactListed: listed))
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
        XCTAssertEqual(ContactProfilePayViewModel.actions(for: broken), Actions.payShieldedOnly,
                       "established, channel broken")
        XCTAssertEqual(ContactProfilePayViewModel.actions(for: payable), Actions.pay, "established, channel works")
    }

    // MARK: - Routing

    /// pay-any-username AC-08: a request's profile, received or sent, and the Add contact preview offer Pay.
    func testARequestsProfileAndTheAddContactPreviewOfferPay() {
        for relationship in [ContactRelationship.incoming, .outgoing] {
            let request = ContactItem.fixture(idByte: 0xB2, relationship: relationship, username: "bob",
                                              createdAt: Date(timeIntervalSince1970: 1))
            XCTAssertTrue(ContactProfilePayViewModel.offersPayUnderRequest(request), "\(relationship)")
            let viewModel = ContactProfilePayViewModel(contact: request, profiles: profiles, log: { _ in })
            XCTAssertTrue(viewModel.tapPay(), "a request is not an established contact and is still paid")
        }
        let unnamed = ContactItem.fixture(idByte: 0xB2, relationship: .incoming, username: nil,
                                          createdAt: Date(timeIntervalSince1970: 1))
        XCTAssertFalse(ContactProfilePayViewModel.offersPayUnderRequest(unnamed))
        for collision in [AddContactScreen.Collision.none, .theyAskedUs, .alreadyRequested, .missingDashPayKeys] {
            XCTAssertTrue(AddContactPreviewSheet.offersPay(collision), "\(collision)")
        }
        XCTAssertFalse(AddContactPreviewSheet.offersPay(.established))
        XCTAssertFalse(AddContactPreviewSheet.offersPay(.isSelf))
    }

    /// pay-any-username AC-08: Accept's or Ignore's PIN and error never come up over what Pay opened.
    func testPayWaitsForAnAcceptOrIgnoreToEnd() {
        let viewModel = makeViewModel()
        XCTAssertTrue(viewModel.beginAnswer())
        XCTAssertFalse(viewModel.beginAnswer(), "one at a time")
        XCTAssertFalse(viewModel.tapPay())
        XCTAssertEqual(viewModel.presented, .none)
        viewModel.endAnswer()
        XCTAssertTrue(viewModel.tapPay())
    }

    /// pay-any-username AC-09: an alert raised under the profile's own Pay would close what Pay opened.
    func testAnErrorWaitsForWhatPayOpened() {
        let viewModel = makeViewModel()
        XCTAssertTrue(viewModel.mayShowError)
        _ = viewModel.tapPay()
        XCTAssertFalse(viewModel.mayShowError)
        viewModel.presenter.closePayChoice()
        XCTAssertTrue(viewModel.mayShowError)
    }

    /// pay-any-username AC-08: without the username a request's profile says why there is no Pay.
    func testARequestWithoutAUsernameSaysWhyThereIsNoPay() {
        func request(_ relationship: ContactRelationship, _ username: String?) -> ContactItem {
            .fixture(idByte: 0xB2, relationship: relationship, username: username,
                     createdAt: Date(timeIntervalSince1970: 1))
        }
        for relationship in [ContactRelationship.incoming, .outgoing] {
            XCTAssertEqual(ContactProfilePayViewModel.payUnderRequest(request(relationship, "bob")), .pay)
            XCTAssertEqual(ContactProfilePayViewModel.payUnderRequest(request(relationship, nil)), .usernameNotKnown)
            XCTAssertEqual(ContactProfilePayViewModel.payUnderRequest(request(relationship, "")), .usernameNotKnown)
        }
        XCTAssertEqual(ContactProfilePayViewModel.payUnderRequest(request(.established, nil)), .none)
    }

    /// An Accept started on a list row has its PIN still to come when the profile is opened.
    func testPayWaitsForAnAnswerStartedElsewhere() {
        let answering = CurrentValueSubject<Set<Data>, Never>([])
        let contact = ContactItem.fixture(idByte: 0xB2, relationship: .incoming, username: "bob",
                                          createdAt: Date(timeIntervalSince1970: 1))
        let viewModel = ContactProfilePayViewModel(
            contact: contact, profiles: profiles, answering: answering.eraseToAnyPublisher(), log: { _ in })
        answering.value = [contact.contactIdentityId]
        XCTAssertTrue(viewModel.isAnswering)
        XCTAssertFalse(viewModel.tapPay())
        answering.value = [Data(repeating: 9, count: 32)]
        XCTAssertFalse(viewModel.isAnswering)
        XCTAssertTrue(viewModel.tapPay())
    }

    // MARK: - A wallet or network change (pay-any-username AC-09, spec §6.1)

    func testAScopeChangeClosesTheProfileEvenUnderAPaymentsDetails() {
        let scope = FakeScope()
        let viewModel = ContactProfilePayViewModel(
            contact: alice, profiles: profiles, contacts: contacts, scope: scope.watch, log: { _ in })
        viewModel.isShowingDetails = true
        XCTAssertFalse(viewModel.mayClose(contactListed: false), "the contact alone does not close the details")
        scope.signal()
        XCTAssertFalse(viewModel.isScopeLost, "a write that changed another network's wallet")

        scope.move()

        XCTAssertTrue(viewModel.isScopeLost)
        XCTAssertTrue(viewModel.mayClose(contactListed: true))
        XCTAssertFalse(viewModel.mayShowError)
    }

    /// The details under a preview close with the wallet, and stay through a stop (AC-15).
    func testAPersonsDetailsCloseOnlyWithTheScope() {
        let scope = FakeScope()
        let store = ShieldedContactPayments()
        let person = PersonPaymentsViewModel(
            identityId: alice.contactIdentityId, contactPayments: store, scope: scope.watch)
        store.clear()
        scope.signal()
        XCTAssertEqual(person.scopeMoves, 0)
        scope.move()
        XCTAssertEqual(person.scopeMoves, 1)
        scope.move()
        XCTAssertEqual(person.scopeMoves, 2, "details opened after the first change close on the next one too")
    }

    /// A stop and start of the same wallet empties History's rows; it is not another wallet (AC-08, AC-15).
    func testARuntimeStopKeepsTheProfileOpen() {
        let store = ShieldedContactPayments()
        let viewModel = ContactProfilePayViewModel(
            contact: alice, profiles: profiles, contactPayments: store, contacts: contacts, log: { _ in })
        viewModel.isShowingDetails = true

        store.clear()

        XCTAssertFalse(viewModel.isScopeLost)
        XCTAssertFalse(viewModel.mayClose(contactListed: true))
    }

    // MARK: - An answered request (AC-08)

    /// While the stored rows still read incoming, an accepted sender is a contact and an ignored one is not listed.
    func testAnAnsweredRequestIsNotListedAsPending() {
        typealias Service = SwiftDashSDKContactsService
        let accepted = Service.Answer.accepted(Date(timeIntervalSince1970: 1))
        XCTAssertEqual(Service.listedRelationship(.incoming, answer: accepted), .established)
        XCTAssertNil(Service.listedRelationship(.incoming, answer: .ignored))
        XCTAssertEqual(Service.listedRelationship(.incoming, answer: nil), .incoming)
        XCTAssertEqual(Service.listedRelationship(.outgoing, answer: accepted), .outgoing)
        XCTAssertEqual(Service.listedRelationship(.established, answer: .ignored), .established)
    }

    // MARK: - A list's row (AC-08)

    func testAListsRowWaitsWhileAnotherScreenAnswers() {
        let answering = CurrentValueSubject<Set<Data>, Never>([])
        let lists = ContactsViewModel(answering: answering.eraseToAnyPublisher())
        XCTAssertFalse(lists.isProcessing(alice.contactIdentityId))
        answering.value = [alice.contactIdentityId]
        XCTAssertTrue(lists.isProcessing(alice.contactIdentityId))
    }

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
        viewModel.presenter.chooseCore()
        XCTAssertEqual(viewModel.presented, .corePayment(presetDuffs: nil))
    }

    func testShieldedOpensTheSendFlow() {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        XCTAssertNotNil(viewModel.presenter.chooseShielded())
        XCTAssertEqual(viewModel.presented, .sendHost)
    }

    func testClosingThePayChoiceLeavesTheProfileWithNothingOpen() {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        viewModel.presenter.closePayChoice()
        XCTAssertEqual(viewModel.presented, .none)
        XCTAssertFalse(viewModel.isCoveringProfile)
    }

    func testAChoiceOutsideThePayChoiceDoesNothing() {
        let viewModel = makeViewModel()
        viewModel.presenter.chooseCore()
        XCTAssertNil(viewModel.presenter.chooseShielded())
        XCTAssertEqual(viewModel.presented, .none)
    }

    // MARK: - The Send flow's ends (AC-03, AC-05)

    func testPayViaCoreOpensTheProfilesCorePaymentWithTheAmount() throws {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        let host = try XCTUnwrap(viewModel.presenter.chooseShielded())
        _ = ended(viewModel, .payViaCore(try target(), duffs: 1_000_000), host)
        XCTAssertEqual(viewModel.presented, .corePayment(presetDuffs: 1_000_000))
    }

    func testPayViaCoreAfterMaxOpensTheCorePaymentWithNoAmount() throws {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        let host = try XCTUnwrap(viewModel.presenter.chooseShielded())
        _ = ended(viewModel, .payViaCore(try target(), duffs: nil), host)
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
            let host = try XCTUnwrap(viewModel.presenter.chooseShielded())
            _ = ended(viewModel, end, host)
            XCTAssertEqual(viewModel.presented, .none, "\(String(describing: end))")
        }
    }

    /// AC-07: back from the Core payment «Pay via Core» opened lands on the profile, not on the pay choice.
    func testBackFromTheCorePaymentLandsOnTheProfile() throws {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        let host = try XCTUnwrap(viewModel.presenter.chooseShielded())
        _ = ended(viewModel, .payViaCore(try target(), duffs: 1_000_000), host)
        viewModel.coreDismissed()
        XCTAssertEqual(viewModel.presented, .none)
    }

    // MARK: - Hold-open (AC-04)

    func testAContactGoneWhileAnythingIsOpenClosesNothing() throws {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        XCTAssertFalse(viewModel.shouldClose(contactListed: false), "pay choice")
        let host = try XCTUnwrap(viewModel.presenter.chooseShielded())
        XCTAssertFalse(viewModel.shouldClose(contactListed: false), "Send flow")
        _ = ended(viewModel, .payViaCore(try target(), duffs: nil), host)
        _ = settled(viewModel, host, listed: true)
        XCTAssertFalse(viewModel.shouldClose(contactListed: false), "Core payment")
        viewModel.coreDismissed()
        XCTAssertTrue(viewModel.shouldClose(contactListed: false), "the last one is over")
    }

    /// Back on the profile under the result's Toast: Pay opens again at once (AC-01), while a gone contact's profile
    /// waits for the Toast to leave before it closes (AC-04; re-review P1).
    func testPayOpensUnderTheResultAndTheGoneContactCloseWaitsForIt() throws {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        let host = try XCTUnwrap(viewModel.presenter.chooseShielded())
        _ = ended(viewModel, .success(.toast(message: "Sent"), txidWire: nil, callbackURL: nil), host)
        XCTAssertFalse(viewModel.isCoveringProfile)
        XCTAssertFalse(viewModel.shouldClose(contactListed: false), "the Toast is still on the profile")
        _ = settled(viewModel, host, listed: true)
        XCTAssertTrue(viewModel.shouldClose(contactListed: false), "the Toast left")
        XCTAssertTrue(viewModel.tapPay())
        XCTAssertEqual(viewModel.presented, .payChoice)
    }

    func testPayTappedUnderTheResultOpensThePayChoice() throws {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        let host = try XCTUnwrap(viewModel.presenter.chooseShielded())
        _ = ended(viewModel, .toast(title: "Send in progress", message: "Wait"), host)
        XCTAssertTrue(viewModel.tapPay(), "the Toast does not hold Pay")
        XCTAssertEqual(viewModel.presented, .payChoice)
    }

    /// A report from an earlier Send host changes nothing for the one open now: neither its late end nor its
    /// Toast leaving uncovers the profile or lets a gone contact's profile close under the newer result.
    func testAnEarlierHostsReportsDoNotReachTheLaterOne() throws {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        let first = try XCTUnwrap(viewModel.presenter.chooseShielded())
        _ = ended(viewModel, .success(.toast(message: "Sent"), txidWire: nil, callbackURL: nil), first)
        _ = viewModel.tapPay()
        let second = try XCTUnwrap(viewModel.presenter.chooseShielded())
        XCTAssertNotEqual(first, second)
        _ = ended(viewModel, nil, first)
        XCTAssertEqual(viewModel.presented, .sendHost, "the first host's late end left the second open")
        _ = settled(viewModel, first, listed: true)
        _ = ended(viewModel, .toast(title: "Send in progress", message: "Wait"), second)
        XCTAssertFalse(viewModel.shouldClose(contactListed: false), "the second host's Toast is on the profile")
        _ = settled(viewModel, second, listed: true)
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
        XCTAssertTrue(core.presenter.chooseCore(), "choice Core")
        XCTAssertEqual(core.presented, .corePayment(presetDuffs: nil))

        let shielded = makeViewModel()
        _ = shielded.tapPay()
        contacts.held = []
        XCTAssertNotNil(shielded.presenter.chooseShielded(), "choice Shielded")
        XCTAssertEqual(shielded.presented, .sendHost)

        let payViaCore = makeViewModel()
        _ = payViaCore.tapPay()
        let host = try XCTUnwrap(payViaCore.presenter.chooseShielded())
        contacts.held = []
        XCTAssertEqual(ended(payViaCore, .payViaCore(try target(), duffs: 1_000), host), .openCorePayment,
                       "«Pay via Core» opens the Core payment with the amount")
        XCTAssertEqual(payViaCore.presented, .corePayment(presetDuffs: 1_000))

        XCTAssertFalse(logged.contains { $0.hasPrefix("Contact profile: refused") }, "\(logged)")
    }

    /// The Toast left by a Send whose contact went away holds no Pay: the tap is refused, not opened.
    func testPayUnderTheToastOfAGoneContactIsRefused() throws {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        let host = try XCTUnwrap(viewModel.presenter.chooseShielded())
        contacts.held = []
        _ = ended(viewModel, .success(.toast(message: "Sent"), txidWire: nil, callbackURL: nil), host)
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
            let host = try XCTUnwrap(viewModel.presenter.chooseShielded())
            XCTAssertEqual(ended(viewModel, end, host), .nothing, "\(String(describing: end))")
        }
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        let host = try XCTUnwrap(viewModel.presenter.chooseShielded())
        XCTAssertEqual(ended(viewModel, .payViaCore(try target(), duffs: 1_000), host), .openCorePayment)
    }

    /// `onSettled` closes a gone contact's profile once its Toast left, and nothing else: not a listed contact's,
    /// not one with something still open over it, not another host's result.
    func testTheHostSettlingClosesOnlyAGoneContactsUncoveredProfile() throws {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        let first = try XCTUnwrap(viewModel.presenter.chooseShielded())
        _ = ended(viewModel, .success(.toast(message: "Sent"), txidWire: nil, callbackURL: nil), first)
        XCTAssertFalse(settled(viewModel, first, listed: true), "a listed contact stays")

        _ = viewModel.tapPay()
        let second = try XCTUnwrap(viewModel.presenter.chooseShielded())
        _ = ended(viewModel, .toast(title: "Send in progress", message: "Wait"), second)
        _ = viewModel.tapPay()
        XCTAssertFalse(settled(viewModel, second, listed: false), "the pay choice is open")
        viewModel.presenter.closePayChoice()
        XCTAssertTrue(viewModel.shouldClose(contactListed: false))
        XCTAssertTrue(settled(viewModel, second, listed: false), "gone, nothing over it, Toast left")
    }

    func testAListedContactNeverClosesTheProfile() {
        let viewModel = makeViewModel()
        XCTAssertFalse(viewModel.shouldClose(contactListed: true))
    }

    /// pay-any-username AC-09: an Accept or Ignore that finishes under something Pay opened closes the profile only
    /// once that is gone.
    func testAFinishedRequestActionWaitsForThePayChoice() {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        XCTAssertFalse(viewModel.operationFinished(accepted: false, contactListed: true))
        viewModel.presenter.closePayChoice()
        XCTAssertTrue(viewModel.shouldClose(contactListed: true))
    }

    func testAFinishedRequestActionWaitsForThePaymentsResult() throws {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        let host = try XCTUnwrap(viewModel.presenter.chooseShielded())
        XCTAssertFalse(viewModel.operationFinished(accepted: false, contactListed: true))
        _ = ended(viewModel, .toast(title: "Send in progress", message: "Wait"), host)
        XCTAssertFalse(viewModel.shouldClose(contactListed: true), "the result is still on the screen")
        XCTAssertTrue(settled(viewModel, host, listed: true))
    }

    func testAFinishedRequestActionClosesAnUncoveredProfileAtOnce() {
        XCTAssertTrue(makeViewModel().operationFinished(accepted: false, contactListed: true))
    }

    /// pay-any-username AC-15: an Accept that finishes while the payer reads a payment's details leaves the profile
    /// open, then and after the details close.
    func testAnAcceptFinishedUnderAPaymentsDetailsKeepsTheProfile() {
        let viewModel = makeViewModel()
        viewModel.isShowingDetails = true
        XCTAssertFalse(viewModel.operationFinished(accepted: true, contactListed: true))
        viewModel.isShowingDetails = false
        XCTAssertFalse(viewModel.shouldClose(contactListed: true))
    }

    /// An Ignore, and a contact gone from the list, close the profile once the details are left, not under them.
    func testACloseWaitsForThePaymentsDetails() {
        let viewModel = makeViewModel()
        viewModel.isShowingDetails = true
        XCTAssertFalse(viewModel.operationFinished(accepted: false, contactListed: true))
        XCTAssertFalse(viewModel.shouldClose(contactListed: false), "gone from the list")
        viewModel.isShowingDetails = false
        XCTAssertTrue(viewModel.shouldClose(contactListed: true))
    }

    // MARK: - Logging (spec §6)

    func testEachStepLogsItsOutcomeClassOnly() throws {
        let viewModel = makeViewModel()
        _ = viewModel.tapPay()
        let host = try XCTUnwrap(viewModel.presenter.chooseShielded())
        _ = ended(viewModel, .payViaCore(try target(), duffs: 123_456_789), host)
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

private final class FakeScope {
    private var revision = 0
    private let changes = PassthroughSubject<Void, Never>()

    var watch: SelectedWalletScopeWatch {
        SelectedWalletScopeWatch(
            current: { [unowned self] in SelectedWalletScope(network: .testnet, revision: revision) },
            changes: changes.eraseToAnyPublisher())
    }

    func signal() { changes.send() }

    func move() {
        revision += 1
        changes.send()
    }
}
#endif
