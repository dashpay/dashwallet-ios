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
import Foundation
import SwiftDashSDK

/// Whether a contact who is paid privately can be paid now, and the read a tap runs before the payment opens. The
/// contact's profile and the contact picker share it, so both decide the same way.
@MainActor
final class ContactPrivatePayModel: ObservableObject {
    enum Offer: Equatable {
        case pay
        /// The requests were not read to the end, so the address held may not be the current one.
        case notRead
        case noAddress

        /// Why the payment is not offered; nil when it is.
        var message: String? {
            switch self {
            case .pay: return nil
            case .notRead: return ContactPaymentRefusal.requestsNotRead.localizedMessage
            case .noAddress: return ContactPaymentRefusal.noAddress.localizedMessage
            }
        }
    }

    @Published private(set) var offer: Offer = .notRead
    @Published private(set) var isReading = false

    private let contactId: Data
    private let addresses: ContactRequestAddressReading
    private let readRequests: @MainActor () async -> KeyExchangeRead?
    /// What the last read that ended left.
    private var lastRead: KeyExchangeRead?
    /// The read of this model failed and none has ended since: `lastRead` tells of an older one.
    private var ownReadFailed = false
    private var cancellables: Set<AnyCancellable> = []

    convenience init(contactId: Data) {
        let service = SwiftDashSDKContactsService.shared
        self.init(
            contactId: contactId,
            addresses: LiveContactRequestAddressReader(),
            reads: service.keyExchangeReads,
            contactsChanged: NotificationCenter.default
                .publisher(for: SwiftDashSDKContactsService.contactsDidChangeNotification)
                .map { _ in () }
                .eraseToAnyPublisher(),
            readRequests: { await service.syncNow() })
    }

    init(
        contactId: Data,
        addresses: ContactRequestAddressReading,
        reads: AnyPublisher<KeyExchangeRead?, Never>,
        contactsChanged: AnyPublisher<Void, Never>,
        readRequests: @escaping @MainActor () async -> KeyExchangeRead?
    ) {
        self.contactId = contactId
        self.addresses = addresses
        self.readRequests = readRequests
        reads
            .sink { [weak self] read in
                self?.lastRead = read
                self?.ownReadFailed = false
                self?.decide()
            }
            .store(in: &cancellables)
        contactsChanged
            .sink { [weak self] in self?.decide() }
            .store(in: &cancellables)
    }

    /// Reads the contact requests once more. `offer` then says what the read left.
    func readAgain() async {
        guard !isReading else { return }
        isReading = true
        defer { isReading = false }
        // Set after the read: one that ended publishes itself first, one that failed publishes nothing.
        ownReadFailed = await readRequests() == nil
        decide()
    }

    /// Reads the requests once more and returns the address the payment goes to, in its display form; nil when the
    /// contact cannot be paid now, which `offer` explains.
    func addressToPay() async -> String? {
        guard !isReading else { return nil }
        await readAgain()
        guard offer == .pay, case .address(let raw43) = addresses.privateAddress(of: contactId) else { return nil }
        return Bech32m.shieldedDisplayAddress(raw43: raw43, mainnet: WalletEnvironment.isMainnet)
    }

    private func decide() {
        let decided = decidedOffer()
        if offer != decided { offer = decided }
    }

    private func decidedOffer() -> Offer {
        guard lastRead == .complete, !ownReadFailed else { return .notRead }
        switch addresses.privateAddress(of: contactId) {
        case .address: return .pay
        case .none: return .noAddress
        case .notKnown: return .notRead
        }
    }
}

extension ContactTarget {
    init(_ contact: ContactItem) {
        self.init(identityId: contact.contactIdentityId, username: contact.username, name: contact.displayTitle)
    }
}
