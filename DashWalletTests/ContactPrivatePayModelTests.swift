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

import Combine
import SwiftDashSDK
import XCTest
@testable import dashpay

/// When a contact who is paid privately can be paid (ADR-0129): what the profile and the picker offer, and what a tap
/// reads before the payment opens.
@MainActor
final class ContactPrivatePayModelTests: XCTestCase {
    private final class FakeAddresses: ContactRequestAddressReading {
        var held = ContactPrivateAddress.address(Data(repeating: 7, count: 43))

        func privateAddress(of _: Data) -> ContactPrivateAddress { held }
    }

    private let addresses = FakeAddresses()
    private let reads = CurrentValueSubject<KeyExchangeRead?, Never>(nil)
    private let contactsChanged = PassthroughSubject<Void, Never>()
    /// What a read of the model's own leaves, published first as the service does; nil when it fails.
    private var nextRead: KeyExchangeRead?
    private var readCount = 0
    /// Awaited inside a read, to hold it.
    private var suspension: (() async -> Void)?

    private func makeModel() -> ContactPrivatePayModel {
        ContactPrivatePayModel(
            contactId: Data([1]), addresses: addresses, reads: reads.eraseToAnyPublisher(),
            contactsChanged: contactsChanged.eraseToAnyPublisher(),
            readRequests: { [unowned self] in
                readCount += 1
                await suspension?()
                if let nextRead { reads.send(nextRead) }
                return nextRead
            })
    }

    func testAContactIsOfferedAPaymentOnlyWithAnAddressFromACompleteRead() {
        let someAddress = ContactPrivateAddress.address(Data(repeating: 7, count: 43))
        let table: [(KeyExchangeRead?, ContactPrivateAddress, ContactPrivatePayModel.Offer)] = [
            (.complete, someAddress, .pay), (.complete, .none, .noAddress), (.complete, .notKnown, .notRead),
            (nil, someAddress, .notRead), (.unsettled(.blocked), someAddress, .notRead),
            (.keyUnavailable, someAddress, .notRead), (.notActive, someAddress, .notRead),
            (.unsettled(.readAgain), .none, .notRead),
        ]
        for (read, address, offer) in table {
            reads.value = read
            addresses.held = address
            XCTAssertEqual(makeModel().offer, offer, "\(String(describing: read)) \(address)")
        }
        XCTAssertNil(ContactPrivatePayModel.Offer.pay.message)
        XCTAssertEqual(ContactPrivatePayModel.Offer.notRead.message, ContactPaymentRefusal.requestsNotRead.localizedMessage)
        XCTAssertEqual(ContactPrivatePayModel.Offer.noAddress.message, ContactPaymentRefusal.noAddress.localizedMessage)
    }

    func testTheOfferFollowsTheReadsAndTheContacts() {
        let model = makeModel()
        reads.send(.complete)
        XCTAssertEqual(model.offer, .pay)
        addresses.held = .none
        contactsChanged.send()
        XCTAssertEqual(model.offer, .noAddress)
        reads.send(.unsettled(.blocked))
        XCTAssertEqual(model.offer, .notRead)
    }

    func testATapReadsTheRequestsAgainAndPaysTheAddressTheReadLeft() async {
        reads.value = .complete
        let model = makeModel()
        let new = Data(repeating: 9, count: 43)
        suspension = { [unowned self] in addresses.held = .address(new) }
        nextRead = .complete

        let address = await model.addressToPay()

        XCTAssertEqual(readCount, 1)
        XCTAssertEqual(address, Bech32m.shieldedDisplayAddress(raw43: new, mainnet: WalletEnvironment.isMainnet))
        XCTAssertFalse(model.isReading)
    }

    /// The read before it was complete, and its record stays: the address held may still be an old one.
    func testATapWhoseOwnReadFailsPaysNothingUntilALaterReadEnds() async {
        reads.value = .complete
        let model = makeModel()
        XCTAssertEqual(model.offer, .pay)
        nextRead = nil

        let address = await model.addressToPay()

        XCTAssertNil(address)
        XCTAssertEqual(model.offer, .notRead)
        contactsChanged.send()
        XCTAssertEqual(model.offer, .notRead, "the contacts were republished, nothing was read")
        reads.send(.complete)
        XCTAssertEqual(model.offer, .pay)
    }

    func testATapThatLeavesRequestsUnreadOrFindsNoAddressPaysNothing() async {
        reads.value = .complete
        let model = makeModel()
        nextRead = .unsettled(.readAgain)
        let unread = await model.addressToPay()
        XCTAssertNil(unread)
        XCTAssertEqual(model.offer, .notRead)

        nextRead = .complete
        addresses.held = .none
        let none = await model.addressToPay()
        XCTAssertNil(none)
        XCTAssertEqual(model.offer, .noAddress)
    }

    func testTryAgainOffersThePaymentOnceTheReadIsComplete() async {
        let model = makeModel()
        nextRead = .complete
        await model.readAgain()
        XCTAssertEqual(model.offer, .pay)
    }

    func testASecondTapWhileReadingDoesNothing() async {
        reads.value = .complete
        let model = makeModel()
        nextRead = .complete
        var release: CheckedContinuation<Void, Never>?
        suspension = { await withCheckedContinuation { release = $0 } }
        let first = Task { await model.addressToPay() }
        while release == nil { await Task.yield() }
        XCTAssertTrue(model.isReading)
        let second = await model.addressToPay()
        XCTAssertNil(second)
        release?.resume()
        let address = await first.value
        XCTAssertNotNil(address)
        XCTAssertEqual(readCount, 1)
    }

    // MARK: Which request's address it is

    /// The wallet keeps the two addresses apart; the latest request decides, also when it gives none.
    func testTheLatestRequestGivesTheAddress() throws {
        let (privately, publicly) = (Data([1]), Data([2]))
        func address(_ receivedPrivately: Bool, _ ofPrivate: Data?, _ ofPublic: Data?) -> Data? {
            LiveContactRequestAddressReader.latestAddress(
                receivedPrivately: receivedPrivately, ofPrivateRequest: ofPrivate, ofPublicRequest: { ofPublic })
        }
        XCTAssertEqual(address(true, privately, publicly), privately)
        XCTAssertEqual(address(false, privately, publicly), publicly)
        XCTAssertNil(address(true, nil, publicly), "the public request's address is older")
        XCTAssertNil(address(false, privately, nil))
        XCTAssertNil(address(false, nil, nil))
    }
}
