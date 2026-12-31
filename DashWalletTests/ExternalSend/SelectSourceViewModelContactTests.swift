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
/// SCR-05 for a contact (AC-05, AC-09): only the two shielded sources, selectable; Identity Shielded's state when it is
/// not read, Shielded's when it is held; no amounts.
@MainActor
final class SelectSourceViewModelContactTests: XCTestCase {
    private struct Identity: CurrentIdentityReading {
        let identity: SelectSourceIdentity?

        func currentIdentity() async -> SelectSourceIdentity? { identity }
    }

    private var payer: SelectSourceIdentity? = SelectSourceIdentity(id: "own", username: "me")

    private var identityShielded: IdentityShieldedState = .available(5_000_000)
    private var shieldedHeld = false

    private func contactDestination() throws -> Destination {
        let contact = ContactItem.fixture(idByte: 0xC1, relationship: .established, username: "alice",
                                          createdAt: Date(timeIntervalSince1970: 1))
        return Destination(contact: try XCTUnwrap(ContactTarget(contact: contact)))
    }

    private func makeVM(_ destination: Destination, selected: SendSource = .shielded) async -> SelectSourceViewModel {
        let state = identityShielded
        let held = shieldedHeld
        let vm = SelectSourceViewModel(destination: destination, selected: selected,
                                       currentIdentity: Identity(identity: payer),
                                       identityShieldedState: { state },
                                       isShieldedHeld: { held })
        await vm.load()
        return vm
    }

    func testAContactListsOnlyTheShieldedSources() async throws {
        let vm = await makeVM(try contactDestination())
        XCTAssertEqual(vm.rows.map(\.source), [.shielded, .identityShielded])
        XCTAssertTrue(vm.rows.allSatisfy(\.isSelectable))
        XCTAssertEqual(vm.rows.first { $0.source == .identityShielded }?.title, "Identity Shielded")
    }

    func testIdentityShieldedShowsItsStateWhenNotReadAndNeverAnAmount() async throws {
        let available = await makeVM(try contactDestination())
        XCTAssertNil(available.rows.first { $0.source == .identityShielded }?.statusText)
        identityShielded = .syncing
        let syncing = await makeVM(try contactDestination())
        XCTAssertEqual(syncing.rows.first { $0.source == .identityShielded }?.statusText, "Syncing")
        identityShielded = .unknown
        let unknown = await makeVM(try contactDestination())
        XCTAssertEqual(unknown.rows.first { $0.source == .identityShielded }?.statusText, "Unknown")
        XCTAssertTrue(unknown.rows.first { $0.source == .identityShielded }?.isSelectable ?? false)
    }

    /// A held Shielded is Syncing, as a held Identity Shielded is.
    func testAHeldShieldedShowsSyncingLikeAHeldIdentityShielded() async throws {
        let notHeld = await makeVM(try contactDestination())
        XCTAssertNil(notHeld.rows.first { $0.source == .shielded }?.statusText)
        shieldedHeld = true
        identityShielded = .held(expected: 5_000_000)
        let vm = await makeVM(try contactDestination())
        XCTAssertEqual(vm.rows.first { $0.source == .shielded }?.statusText, "Syncing")
        XCTAssertEqual(vm.rows.first { $0.source == .identityShielded }?.statusText, "Syncing")
    }

    /// AC-06: a payer with no identity, or an identity with no username, pays from Shielded only.
    func testAPayerWithoutAUsernameIsOfferedShieldedOnly() async throws {
        for without in [nil, SelectSourceIdentity(id: "own", username: nil)] {
            payer = without
            let vm = await makeVM(try contactDestination())
            XCTAssertEqual(vm.rows.map(\.source), [.shielded], "\(String(describing: without))")
            XCTAssertTrue(vm.rows.first?.isSelectable ?? false)
        }
    }

    func testATapOnASourceNotListedDoesNothing() async throws {
        let vm = await makeVM(try contactDestination())
        var picked: [SendSource] = []
        vm.onPick = { source, _ in picked.append(source) }
        vm.tap(.core)
        XCTAssertEqual(vm.selected, .shielded)
        XCTAssertTrue(picked.isEmpty)
        XCTAssertNil(vm.toastMessage)
        vm.tap(.identityShielded)
        XCTAssertEqual(picked, [.identityShielded])
    }

    func testIdentityShieldedIsAbsentForEveryOtherDestination() async {
        for kind in [Destination.Kind.coreAddress, .shieldedAddress, .platformAddress, .identityID] {
            let vm = await makeVM(Destination(type: kind, text: "dest"), selected: .core)
            XCTAssertFalse(vm.rows.contains { $0.source == .identityShielded }, "\(kind)")
        }
    }
}
#endif
