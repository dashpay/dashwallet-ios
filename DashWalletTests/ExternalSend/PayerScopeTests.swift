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

/// The state a username payment is reviewed in (ADR-0132): wallet, network, manager, the active identity if there
/// is one, and whether that identity has a registered username.
final class PayerScopeTests: XCTestCase {
    private final class Manager {}

    private let manager = Manager()
    private let wallet = Data(repeating: 1, count: 32)
    private let identity = Data(repeating: 2, count: 32)

    private func inputs(_ candidates: [IdentityShieldedIdentityCandidate])
        -> PlatformAddressSyncCoordinator.IdentityShieldedScopeInputs {
        .init(walletId: wallet, network: "1", managerInstance: ObjectIdentifier(manager), candidates: candidates)
    }

    private func candidate(isRegistered: Bool = true, isMain: Bool = true) -> IdentityShieldedIdentityCandidate {
        .init(identityId: identity, identityIndex: 0, isRegistered: isRegistered, isMain: isMain)
    }

    private func scope(identityId: Data?, hasUsername: Bool?) -> PayerScope {
        PayerScope(walletId: wallet, network: "1", managerInstance: ObjectIdentifier(manager),
                   identityId: identityId, hasUsername: hasUsername)
    }

    func testWithoutAnIdentityTheScopeHasNone() {
        XCTAssertEqual(PayerScope.resolve(inputs: inputs([]), snapshotIdentityId: nil, usernames: [],
                                          namesAreLoaded: true),
                       scope(identityId: nil, hasUsername: false))
    }

    func testAnIdentityThatIsNotTheActiveOneIsNotThePayers() {
        for inactive in [candidate(isRegistered: false), candidate(isMain: false)] {
            XCTAssertEqual(
                PayerScope.resolve(inputs: inputs([inactive]), snapshotIdentityId: identity, usernames: ["alice"],
                                   namesAreLoaded: true),
                scope(identityId: nil, hasUsername: false))
        }
    }

    /// An identity whose name was never registered, and one whose name is still in a vote: the snapshot's usernames
    /// hold neither.
    func testAnIdentityWithoutARegisteredNameHasNoUsername() {
        XCTAssertEqual(PayerScope.resolve(inputs: inputs([candidate()]), snapshotIdentityId: identity, usernames: [],
                                          namesAreLoaded: true),
                       scope(identityId: identity, hasUsername: false))
    }

    func testARegisteredNameGivesAUsername() {
        XCTAssertEqual(
            PayerScope.resolve(inputs: inputs([candidate()]), snapshotIdentityId: identity, usernames: ["alice"],
                               namesAreLoaded: true),
            scope(identityId: identity, hasUsername: true))
    }

    func testNamesOfAnotherIdentityDoNotCount() {
        XCTAssertEqual(
            PayerScope.resolve(inputs: inputs([candidate()]), snapshotIdentityId: Data(repeating: 9, count: 32),
                               usernames: ["alice"], namesAreLoaded: true),
            scope(identityId: identity, hasUsername: nil))
    }

    /// Names not read yet, and a snapshot of another identity, say nothing about the payer's username.
    func testAnUnreadNameIsNotNoName() {
        XCTAssertEqual(
            PayerScope.resolve(inputs: inputs([candidate()]), snapshotIdentityId: identity, usernames: [],
                               namesAreLoaded: false),
            scope(identityId: identity, hasUsername: nil))
    }

    func testWithoutAWalletNetworkOrManagerThereIsNoScope() {
        XCTAssertNil(PayerScope.resolve(inputs: nil, snapshotIdentityId: identity, usernames: ["alice"],
                                        namesAreLoaded: true))
    }

    func testScopesAreEqualOnlyWhenAllFiveFieldsAre() {
        let base = scope(identityId: identity, hasUsername: false)
        let other = Manager()
        let manager = ObjectIdentifier(self.manager)
        let changed: [PayerScope] = [
            PayerScope(walletId: Data(repeating: 3, count: 32), network: "1", managerInstance: manager,
                       identityId: identity, hasUsername: false),
            PayerScope(walletId: wallet, network: "0", managerInstance: manager,
                       identityId: identity, hasUsername: false),
            PayerScope(walletId: wallet, network: "1", managerInstance: ObjectIdentifier(other),
                       identityId: identity, hasUsername: false),
            scope(identityId: nil, hasUsername: false),
            scope(identityId: identity, hasUsername: true),
        ]
        XCTAssertEqual(base, scope(identityId: identity, hasUsername: false))
        for scope in changed {
            XCTAssertNotEqual(base, scope)
        }
    }
    /// What is known of the payer's username, from the identity snapshot alone, and what follows from it.
    func testThePayersUsernameIsKnownOrNotFromTheSnapshot() {
        func known(context: Bool = true, loading: Bool = false, names: Bool = true, identity: Bool = true,
                   owns: Bool = false) -> PayerUsername {
            .of(contextReady: context, isLoading: loading, namesAreLoaded: names, hasIdentity: identity,
                ownsUsername: owns)
        }
        XCTAssertEqual(known(context: false, owns: true), .unknown)
        XCTAssertEqual(known(loading: true), .unknown)
        XCTAssertEqual(known(names: false), .unknown)
        XCTAssertEqual(known(names: false, owns: true), .registered)
        XCTAssertEqual(known(), PayerUsername.none)
        XCTAssertEqual(known(names: false, identity: false), PayerUsername.none)
        XCTAssertEqual(known(owns: true), .registered)
        let all: [PayerUsername] = [.unknown, .none, .registered]
        XCTAssertEqual(all.map(\.offersCore), [false, false, true])
        XCTAssertEqual(all.map(\.listsContacts), [true, false, true])
    }
}
