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

/// The one pair policy (ADR-0062, ADR-0041): for every source and destination type it answers the route or the
/// unavailable reason, the starting source (AC-10, AC-14) and the Confirm warnings (AC-16, AC-17, AC-18).
final class SendPairPolicyTests: XCTestCase {
    private let ownID = "own-current-identity-id"
    private let otherID = "someone-elses-identity-id"

    private struct PairCase {
        let name: String
        let source: SendSource
        let destination: Destination
        let expected: SendPairDecision

        init(_ name: String, _ source: SendSource, _ destination: Destination, _ expected: SendPairDecision) {
            self.name = name
            self.source = source
            self.destination = destination
            self.expected = expected
        }
    }


    private var facts: SendPairFacts { SendPairFacts(ownIdentityID: ownID, ownIdentityHasUsername: true) }

    private func destination(_ kind: Destination.Kind, text: String = "dest", script: Bool = false) -> Destination {
        Destination(type: kind, text: text, isScriptForm: script)
    }

    private func decide(_ source: SendSource, _ destination: Destination) -> SendPairDecision {
        SendPairPolicy.decide(source: source, destination: destination, facts: facts)
    }

    // MARK: - AC-06: every source x destination pair

    func testAllSixteenPairsGiveARouteOrAReason() {
        let core = destination(.coreAddress)
        let shielded = destination(.shieldedAddress)
        let platform = destination(.platformAddress)
        let ownIdentity = destination(.identityID, text: ownID)
        let otherIdentity = destination(.identityID, text: otherID)

        let table: [PairCase] = [
            PairCase("core -> core", .core, core, .route(.coreToCore)),
            PairCase("core -> shielded", .core, shielded, .route(.coreToShielded)),
            PairCase("core -> platform", .core, platform, .route(.coreToPlatform)),
            PairCase("core -> own identity (top-up)", .core, ownIdentity, .route(.coreToIdentity)),
            PairCase("core -> other identity", .core, otherIdentity, .route(.coreToIdentity)),

            PairCase("shielded -> core", .shielded, core, .route(.shieldedToCore)),
            PairCase("shielded -> shielded", .shielded, shielded, .route(.shieldedToShielded)),
            PairCase("shielded -> platform", .shielded, platform, .route(.shieldedToPlatform)),
            PairCase("shielded -> own identity", .shielded, ownIdentity, .route(.shieldedToIdentity)),
            PairCase("shielded -> other identity", .shielded, otherIdentity, .route(.shieldedToIdentity)),

            PairCase("platform -> core", .platform, core, .route(.platformToCore)),
            PairCase("platform -> shielded", .platform, shielded, .route(.platformToShielded)),
            PairCase("platform -> platform", .platform, platform, .route(.platformToPlatform)),
            PairCase("platform -> own identity", .platform, ownIdentity, .route(.platformToIdentity)),
            PairCase("platform -> other identity", .platform, otherIdentity, .route(.platformToIdentity)),

            PairCase("identity -> core", .identity, core, .route(.identityToCore)),
            PairCase("identity -> shielded (ADR-0041)", .identity, shielded, .unavailable(.notSupportedYet)),
            PairCase("identity -> platform", .identity, platform, .route(.identityToPlatform)),
            PairCase("identity -> own identity", .identity, ownIdentity, .unavailable(.identityToOwnIdentity)),
            PairCase("identity -> other identity", .identity, otherIdentity, .route(.identityToIdentity))
        ]

        for row in table {
            XCTAssertEqual(decide(row.source, row.destination), row.expected, row.name)
        }
    }

    /// Core pays someone else's key-form Platform address through a lock that records it (dashpay/platform#5930); the
    /// SDK's external funding takes no script-form recipient.
    func testCorePaysOnlyAKeyFormPlatformAddress() {
        XCTAssertEqual(decide(.core, destination(.platformAddress, script: false)), .route(.coreToPlatform))
        XCTAssertEqual(decide(.core, destination(.platformAddress, script: true)), .unavailable(.coreToPlatformAddress))
        XCTAssertEqual(UnavailableReason.coreToPlatformAddress.localizedMessage,
                       "Core can't pay this kind of Platform address")
    }

    /// The Platform transfer's FFI takes only P2PKH outputs (`p2shNotSupported`); the unshield and the identity
    /// credit transfer hand the address to Rust as it is, which takes P2SH.
    func testScriptFormPlatformAddressIsPayableFromShieldedAndIdentityOnly() {
        let script = destination(.platformAddress, script: true)
        XCTAssertEqual(decide(.shielded, script), .route(.shieldedToPlatform))
        XCTAssertEqual(decide(.platform, script), .unavailable(.platformToScriptFormPlatformAddress))
        XCTAssertEqual(decide(.identity, script), .route(.identityToPlatform))
    }

    // MARK: - The address families by protocol version (ADR-0102)

    private func platformDestinations(
    ) -> (key: Destination, script: Destination, pqKey: Destination, pqScript: Destination) {
        func platform(_ text: String, script: Bool) -> Destination {
            destination(.platformAddress, text: text, script: script)
        }
        return (platform(PlatformAddressSample.p2pkh(isMainnet: false), script: false),
                platform(PlatformAddressSample.p2sh(isMainnet: false), script: true),
                platform(PlatformAddressSample.p2pqkh(isMainnet: false), script: false),
                platform(PlatformAddressSample.p2pqsh(isMainnet: false), script: true))
    }

    private func facts(version: UInt32?) -> SendPairFacts {
        SendPairFacts(ownIdentityID: ownID, ownIdentityHasUsername: true, verifiedProtocolVersion: version)
    }

    /// An address of the family the network does not credit is refused from every source, with the one reason.
    func testAPlatformAddressTheNetworkDoesNotCreditIsRefusedFromEverySource() {
        let (key, script, pqKey, pqScript) = platformDestinations()
        let table: [(Destination, UInt32?, PlatformRecipientPolicy.Refusal)] = [
            (pqKey, nil, .versionUnknown), (pqKey, 15, .notActiveYet), (pqScript, nil, .versionUnknown),
            (pqScript, 15, .notActiveYet), (key, 16, .retired), (key, 17, .retired), (script, 16, .retired)
        ]
        for (destination, version, refusal) in table {
            for source in SendSource.allCases {
                XCTAssertEqual(
                    SendPairPolicy.decide(source: source, destination: destination, facts: facts(version: version)),
                    .unavailable(.platformRecipient(refusal)),
                    "\(source) \(destination.text) at \(String(describing: version))")
            }
            XCTAssertEqual(UnavailableReason.platformRecipient(refusal).localizedMessage, refusal.localizedDescription)
        }
    }

    /// The routes of an address the network credits: Core pays the key forms only, Platform every form but P2SH.
    func testAPlatformAddressTheNetworkCreditsIsPaidByTheRoutesThatTakeItsForm() {
        let (key, script, pqKey, pqScript) = platformDestinations()
        let table: [(Destination, UInt32?, core: SendPairDecision, platform: SendPairDecision)] = [
            (key, nil, .route(.coreToPlatform), .route(.platformToPlatform)),
            (key, 15, .route(.coreToPlatform), .route(.platformToPlatform)),
            (script, 15, .unavailable(.coreToPlatformAddress), .unavailable(.platformToScriptFormPlatformAddress)),
            (pqKey, 16, .route(.coreToPlatform), .route(.platformToPlatform)),
            (pqScript, 16, .unavailable(.coreToPlatformAddress), .route(.platformToPlatform))
        ]
        for (destination, version, core, platform) in table {
            func decide(_ source: SendSource) -> SendPairDecision {
                SendPairPolicy.decide(source: source, destination: destination, facts: facts(version: version))
            }
            XCTAssertEqual(decide(.core), core, destination.text)
            XCTAssertEqual(decide(.platform), platform, destination.text)
            XCTAssertEqual(decide(.shielded), .route(.shieldedToPlatform), destination.text)
            XCTAssertEqual(decide(.identity), .route(.identityToPlatform), destination.text)
        }
    }

    /// The version never touches the other destinations.
    func testTheProtocolVersionDecidesNothingForTheOtherDestinations() {
        for kind in [Destination.Kind.coreAddress, .shieldedAddress, .identityID] {
            for version in [nil, 15, 16] as [UInt32?] {
                XCTAssertNil(SendPairPolicy.recipientRefusal(destination(kind), verifiedVersion: version))
            }
        }
    }

    /// With no source that can pay, Send starts on the pinned source or Core and says nothing changed.
    func testARefusedRecipientStartsWithoutAChangeOfSource() {
        let refused = platformDestinations().key
        for pinned in [nil, .core, .platform, .identity] as [SendSource?] {
            let starting = SendPairPolicy.startingSource(
                destination: refused, balances: balances(1, 2, 3), pinned: pinned, facts: facts(version: 16))
            XCTAssertEqual(starting, StartingSource(source: pinned ?? .core, sourceChanged: false))
        }
    }

    /// A read keeps the facts it does not know: the version and the Current identity are kept apart.
    func testAReadReplacesOnlyTheFactsItKnows() {
        let known = facts(version: 15)
        let newVersion = known.adopted(SendPairFacts(read: .unknown, verifiedProtocolVersion: 16))
        XCTAssertEqual(newVersion.verifiedProtocolVersion, 16)
        XCTAssertEqual(newVersion.ownIdentityID, ownID)
        XCTAssertTrue(newVersion.isIdentityKnown)
        let newIdentity = known.adopted(SendPairFacts(read: .known(nil)))
        XCTAssertEqual(newIdentity.verifiedProtocolVersion, 15)
        XCTAssertNil(newIdentity.ownIdentityID)
    }

    // MARK: - Payment requests are Core-only (BIP70 hands the signed Core transaction to the merchant)

    private var paymentRequestDestinations: [(String, Destination)] {
        [
            ("payment-request kind", destination(.paymentRequest, text: "")),
            ("core address with a request URL",
             Destination(type: .coreAddress, text: "dest",
                         paymentRequestURL: URL(string: "https://merchant.example/pr")))
        ]
    }

    func testPaymentRequestIsPayableFromCore() {
        for (name, dest) in paymentRequestDestinations {
            XCTAssertEqual(decide(.core, dest), .route(.coreToCore), name)
        }
    }

    func testPaymentRequestIsUnavailableFromShieldedPlatformAndIdentity() {
        for (name, dest) in paymentRequestDestinations {
            for source in [SendSource.shielded, .platform, .identity] {
                XCTAssertEqual(decide(source, dest), .unavailable(.paymentRequestCoreOnly), "\(name) from \(source)")
            }
        }
    }

    /// O75: only Core → Core calls back the app that opened a link, so a link that requires its callback is paid
    /// from Core only; an optional callback leaves every source open. Dropping the payment request keeps the rule.
    func testALinkRequiringItsCallbackIsPayableOnlyFromCore() {
        let required = Destination(type: .coreAddress, text: "dest", callbackScheme: "myapp", isCallbackRequired: true)
        let optional = Destination(type: .coreAddress, text: "dest", callbackScheme: "myapp")
        let requestDropped = Destination(type: .coreAddress, text: "dest",
                                         paymentRequestURL: URL(string: "https://merchant.example/pr"),
                                         callbackScheme: "myapp", isCallbackRequired: true).droppingPaymentRequest()
        for dest in [required, requestDropped] {
            XCTAssertEqual(decide(.core, dest), .route(.coreToCore))
            for source in [SendSource.shielded, .platform, .identity] {
                XCTAssertEqual(decide(source, dest), .unavailable(.linkRequirementCoreOnly), "\(source)")
            }
        }
        XCTAssertNil(requestDropped.paymentRequestURL)
        XCTAssertEqual(decide(.shielded, optional), .route(.shieldedToCore))
    }

    func testCoreAddressWithoutRequestURLStaysPayableFromEverySource() {
        XCTAssertEqual(decide(.shielded, destination(.coreAddress)), .route(.shieldedToCore))
    }

    func testPaymentRequestStartsFromCoreEvenWithoutACoreBalance() {
        for (name, dest) in paymentRequestDestinations {
            XCTAssertEqual(start(dest, balances(0, 5, 5)).source, .core, name)
            let pinned = start(dest, balances(0, 5, 5), pinned: .shielded)
            XCTAssertEqual(pinned.source, .core, name)
            XCTAssertTrue(pinned.sourceChanged, name)
        }
    }

    func testAnotherIdentityOfTheSameWalletCountsAsSomeoneElses() {
        // Not the Current identity, even if the wallet owns it: Core pays it as someone else's (dashpay/platform#5931).
        let sibling = destination(.identityID, text: "second-identity-of-this-wallet")
        XCTAssertEqual(decide(.core, sibling), .route(.coreToIdentity))
        XCTAssertEqual(decide(.platform, sibling), .route(.platformToIdentity))
    }

    /// A link that requires InstantSend is paid from Core only: no other route is locked by it.
    func testALinkThatRequiresInstantSendIsPaidFromCoreOnly() {
        let dest = Destination(type: .coreAddress, text: "dest", isInstantSendRequired: true)
        XCTAssertEqual(decide(.core, dest), .route(.coreToCore))
        for source in [SendSource.platform, .shielded] {
            XCTAssertEqual(decide(source, dest), .unavailable(.linkRequirementCoreOnly), "\(source)")
        }
    }

    /// The holder's own Current identity and someone else's are the same route.
    func testPlatformPaysTheOwnAndSomeoneElsesIdentity() {
        XCTAssertEqual(decide(.platform, destination(.identityID, text: ownID)), .route(.platformToIdentity))
        XCTAssertEqual(decide(.platform, destination(.identityID, text: otherID)), .route(.platformToIdentity))
    }

    func testWithoutACurrentIdentityEveryIdentityIDIsSomeoneElses() {
        let noOwn = SendPairFacts(ownIdentityID: nil, ownIdentityHasUsername: false)
        let dest = destination(.identityID, text: ownID)
        XCTAssertEqual(SendPairPolicy.decide(source: .core, destination: dest, facts: noOwn),
                       .route(.coreToIdentity))
        XCTAssertEqual(SendPairPolicy.decide(source: .platform, destination: dest, facts: noOwn),
                       .route(.platformToIdentity))
    }

    /// AC-07: without a Current identity the Identity source cannot pay anything, whatever reads the decision
    /// (Select source, the starting source, a pin).
    func testWithoutACurrentIdentityTheIdentitySourceIsUnavailableForEveryDestination() {
        let noOwn = SendPairFacts(ownIdentityID: nil, ownIdentityHasUsername: false)
        let destinations = [destination(.coreAddress), destination(.shieldedAddress), destination(.platformAddress),
                            destination(.platformAddress, script: true), destination(.identityID, text: ownID),
                            destination(.identityID, text: otherID)]
        for dest in destinations {
            XCTAssertEqual(SendPairPolicy.decide(source: .identity, destination: dest, facts: noOwn),
                           .unavailable(.noCurrentIdentity), "\(dest)")
        }
        XCTAssertEqual(UnavailableReason.noCurrentIdentity.localizedMessage, "There is no identity to pay from")
    }

    /// A Current identity without a username cannot pay (Identity is a DashPay source), with the same reason as no
    /// identity, for every reader of the decision; it is still the holder's own identity as a destination.
    func testACurrentIdentityWithoutAUsernameCannotPayButIsStillTheHoldersOwn() {
        let noName = SendPairFacts(identity: SelectSourceIdentity(id: ownID, username: nil))
        XCTAssertEqual(noName, SendPairFacts(identity: SelectSourceIdentity(id: ownID, username: "")))
        for dest in [destination(.coreAddress), destination(.platformAddress), destination(.identityID, text: otherID)] {
            XCTAssertEqual(SendPairPolicy.decide(source: .identity, destination: dest, facts: noName),
                           .unavailable(.noCurrentIdentity), "\(dest)")
        }
        XCTAssertEqual(SendPairPolicy.decide(source: .core, destination: destination(.identityID, text: ownID),
                                             facts: noName), .route(.coreToIdentity))
    }

    func testAnIdentityPinWithoutACurrentIdentityIsReplacedAndFlagged() {
        let result = SendPairPolicy.startingSource(destination: destination(.coreAddress), balances: balances(9, 2, 5),
                                                   pinned: .identity, facts: SendPairFacts(ownIdentityID: nil, ownIdentityHasUsername: false))
        XCTAssertEqual(result.source, .core)
        XCTAssertTrue(result.sourceChanged)
    }

    func testIdentityToShieldedStaysUnavailableForEveryShieldedAddress() {
        // ADR-0041: no call site, whatever the SDK can do.
        for text in ["a", "b", "own-current-identity-id"] {
            XCTAssertEqual(decide(.identity, destination(.shieldedAddress, text: text)),
                           .unavailable(.notSupportedYet), text)
        }
    }

    // MARK: - A contact paid privately (ADR-0129)

    private var contact: Destination {
        destination(.dashPayContact(ContactTarget(identityId: Data([7]), username: "bob", name: "Bob")))
    }

    /// Every other source gives the one reason, an Identity that could not pay anyone included.
    func testOnlyShieldedPaysAContact() {
        let everyone = [facts, SendPairFacts(ownIdentityID: ownID, ownIdentityHasUsername: false),
                        SendPairFacts(ownIdentityID: nil, ownIdentityHasUsername: false)]
        for facts in everyone {
            for source in SendSource.allCases {
                XCTAssertEqual(
                    SendPairPolicy.decide(source: source, destination: contact, facts: facts),
                    source == .shielded ? .route(.shieldedToContact) : .unavailable(.onlyShieldedPaysContact), "\(source)")
            }
        }
    }

    func testAPaymentToAContactStartsFromShieldedWhateverTheBalances() {
        for balances in [balances(9, 0, 9), balances(0, 0, 0), balances(nil, nil, nil), balances(1, 1, 1)] {
            let start = start(contact, balances)
            XCTAssertEqual(start.source, .shielded, "\(balances)")
            XCTAssertFalse(start.sourceChanged, "\(balances)")
        }
    }

    /// Nothing of the payment becomes public, so Confirm says about it what it says about a Shielded address.
    func testAPaymentToAContactIsNotSaidToBecomePublic() {
        for isMax in [false, true] {
            XCTAssertEqual(warnings(.shielded, contact, isMax: isMax),
                           warnings(.shielded, destination(.shieldedAddress), isMax: isMax))
            XCTAssertFalse(warnings(.shielded, contact, isMax: isMax).contains(.shieldedMadePublic))
        }
    }

    func testUnavailableReasonsAreDistinctAndCarryText() {
        let reasons: [UnavailableReason] = [.coreToPlatformAddress,
                                            .platformToScriptFormPlatformAddress, .identityToOwnIdentity,
                                            .notSupportedYet, .paymentRequestCoreOnly, .linkRequirementCoreOnly,
                                            .noCurrentIdentity, .onlyShieldedPaysContact]
        XCTAssertEqual(Set(reasons).count, 8)
        XCTAssertEqual(Set(reasons.map(\.localizedMessage)).count, 8)
        for reason in reasons {
            XCTAssertFalse(reason.localizedMessage.isEmpty, "\(reason)")
        }
    }

    // MARK: - AC-10: starting source

    private func balances(_ core: UInt64?, _ shielded: UInt64?, _ platform: UInt64?) -> SendBalances {
        SendBalances(core: core, shielded: shielded, platform: platform)
    }

    private func start(_ dest: Destination, _ balances: SendBalances, pinned: SendSource? = nil) -> StartingSource {
        SendPairPolicy.startingSource(destination: dest, balances: balances, pinned: pinned, facts: facts)
    }

    func testBalanceOfIdentityIsNilNotZero() {
        let all = balances(1, 2, 3)
        XCTAssertEqual(all.balance(of: .core), 1)
        XCTAssertEqual(all.balance(of: .shielded), 2)
        XCTAssertEqual(all.balance(of: .platform), 3)
        XCTAssertNil(all.balance(of: .identity))
    }

    func testStartingSourceFollowsCoreShieldedPlatformOrder() {
        let dest = destination(.shieldedAddress)
        XCTAssertEqual(start(dest, balances(1, 1, 1)).source, .core)
        XCTAssertEqual(start(dest, balances(0, 1, 1)).source, .shielded)
        XCTAssertEqual(start(dest, balances(0, 0, 1)).source, .platform)
    }

    func testStartingSourceSkipsASourceThatCannotPayTheDestination() {
        // Core holds the most but cannot pay a script-form Platform address; only Shielded can.
        let dest = destination(.platformAddress, script: true)
        XCTAssertEqual(start(dest, balances(9, 3, 5)).source, .shielded)
        XCTAssertEqual(start(destination(.identityID, text: ownID), balances(0, 0, 5)).source, .platform)
    }

    /// Core pays someone else's Identity ID (dashpay/platform#5931), so a funded Core is picked first.
    func testStartingSourcePicksAFundedCoreForSomeoneElsesIdentity() {
        XCTAssertEqual(start(destination(.identityID, text: otherID), balances(9, 0, 5)).source, .core)
    }

    /// Only Shielded among the auto-picked sources can pay a script-form Platform address.
    func testStartingSourceSkipsCoreAndPlatformForAScriptFormPlatformAddress() {
        let dest = destination(.platformAddress, script: true)
        XCTAssertEqual(start(dest, balances(9, 0, 0)).source, .shielded)
        XCTAssertEqual(start(dest, balances(9, 0, 4)).source, .shielded)
        XCTAssertEqual(start(dest, balances(9, 3, 4)).source, .shielded)
    }

    /// Core pays a key-form Platform address (dashpay/platform#5930), so a funded Core is picked and a pin kept.
    func testStartingSourcePicksAFundedCoreForAKeyFormPlatformAddress() {
        let dest = destination(.platformAddress)
        XCTAssertEqual(start(dest, balances(9, 3, 4)).source, .core)
        XCTAssertEqual(start(dest, balances(0, 3, 4)).source, .shielded)
        let pinned = start(dest, balances(9, 0, 4), pinned: .core)
        XCTAssertEqual(pinned.source, .core)
        XCTAssertFalse(pinned.sourceChanged)
    }

    func testStartingSourceNeverPicksIdentity() {
        for kind in [Destination.Kind.coreAddress, .shieldedAddress, .platformAddress, .identityID] {
            for b in [balances(0, 0, 0), balances(1, 0, 0), balances(0, 1, 0), balances(0, 0, 1), balances(5, 5, 5)] {
                XCTAssertNotEqual(start(destination(kind, text: otherID), b).source, .identity, "\(kind) \(b)")
            }
        }
    }

    func testNoBalanceAnywherePicksTheFirstSourceThatCanPay() {
        let zero = balances(0, 0, 0)
        XCTAssertEqual(start(destination(.coreAddress), zero).source, .core)
        XCTAssertEqual(start(destination(.shieldedAddress), zero).source, .core)
        XCTAssertEqual(start(destination(.identityID, text: ownID), zero).source, .core)
        XCTAssertEqual(start(destination(.identityID, text: otherID), zero).source, .core)
        XCTAssertEqual(start(destination(.platformAddress), zero).source, .core)
        // Core cannot pay this one, so the first that can is Shielded, at 0.
        XCTAssertEqual(start(destination(.platformAddress, script: true), zero).source, .shielded)
    }

    /// An unreadable balance is unknown: never taken for a funded source, and not skipped as an empty one, so with
    /// nothing read as funded the order decides.
    func testStartingSourceTreatsAnUnreadableBalanceAsUnknown() {
        let dest = destination(.shieldedAddress)
        XCTAssertEqual(start(dest, balances(nil, 4, 0)).source, .shielded)
        XCTAssertEqual(start(dest, balances(nil, 0, 7)).source, .platform)
        XCTAssertEqual(start(dest, balances(nil, 0, 0)).source, .core)
        XCTAssertEqual(start(dest, balances(nil, nil, nil)).source, .core)
        XCTAssertNil(balances(nil, 1, 2).balance(of: .core))
    }

    func testStartingSourceWithoutPinIsNeverFlaggedAsChanged() {
        XCTAssertFalse(start(destination(.coreAddress), balances(1, 1, 1)).sourceChanged)
    }

    // MARK: - AC-14: pinned source

    func testPinnedSourceThatCanPayIsKept() {
        let dest = destination(.coreAddress)
        let result = start(dest, balances(1, 9, 9), pinned: .platform)
        XCTAssertEqual(result.source, .platform)
        XCTAssertFalse(result.sourceChanged)
    }

    func testPinnedCoreWithAScriptFormPlatformAddressIsReplacedAndFlagged() {
        let dest = destination(.platformAddress, script: true)
        let result = start(dest, balances(9, 2, 5), pinned: .core)
        XCTAssertEqual(result.source, .shielded)
        XCTAssertTrue(result.sourceChanged)
        XCTAssertNotEqual(result.source, .identity)
    }

    func testPinnedPlatformWithSomeoneElsesIdentityIDIsKept() {
        let result = start(destination(.identityID, text: otherID), balances(0, 2, 9), pinned: .platform)
        XCTAssertEqual(result.source, .platform)
        XCTAssertFalse(result.sourceChanged)
    }

    func testPinnedCoreWithScriptFormPlatformAddressIsReplacedAndFlagged() {
        let dest = destination(.platformAddress, script: true)
        let result = start(dest, balances(9, 2, 0), pinned: .core)
        XCTAssertEqual(result.source, .shielded)
        XCTAssertTrue(result.sourceChanged)
    }

    func testPinnedSourceWithZeroBalanceThatCanPayIsKept() {
        let result = start(destination(.coreAddress), balances(5, 0, 0), pinned: .shielded)
        XCTAssertEqual(result.source, .shielded)
        XCTAssertFalse(result.sourceChanged)
    }

    // MARK: - AC-16, AC-17: Confirm warnings per pair

    private func warnings(_ source: SendSource, _ dest: Destination, isMax: Bool = false) -> [ConfirmWarning] {
        SendPairPolicy.warnings(source: source, destination: dest, isMax: isMax)
    }

    private var allAvailablePairs: [(SendSource, Destination)] {
        [
            (.core, destination(.coreAddress)), (.core, destination(.shieldedAddress)),
            (.core, destination(.identityID, text: ownID)),
            (.shielded, destination(.coreAddress)), (.shielded, destination(.shieldedAddress)),
            (.shielded, destination(.platformAddress)), (.shielded, destination(.identityID, text: otherID)),
            (.platform, destination(.coreAddress)), (.platform, destination(.shieldedAddress)),
            (.platform, destination(.platformAddress)), (.platform, destination(.identityID, text: ownID)),
            (.identity, destination(.coreAddress)), (.identity, destination(.platformAddress)),
            (.identity, destination(.identityID, text: otherID))
        ]
    }

    func testNoPairListsAWithdrawalDelayNotice() {
        for (source, dest) in allAvailablePairs {
            let label = "\(source) -> \(dest.type)"
            XCTAssertFalse(warnings(source, dest).contains { "\($0)" == "withdrawalDelay" }, label)
            XCTAssertFalse(warnings(source, dest, isMax: true).contains { "\($0)" == "withdrawalDelay" },
                           "\(label) Max")
        }
    }

    func testShieldedPublicWarningIsListedForExactlyShieldedToNonShielded() {
        for (source, dest) in allAvailablePairs {
            let expected = source == .shielded && dest.type != .shieldedAddress
            XCTAssertEqual(warnings(source, dest).contains(.shieldedMadePublic), expected, "\(source) -> \(dest.type)")
        }
    }

    func testShieldedToShieldedHasNoPublicWarning() {
        let list = warnings(.shielded, destination(.shieldedAddress))
        XCTAssertFalse(list.contains(.shieldedMadePublic))
    }

    /// Owner review O7: Shielded → Core says "not instant" in place of Processing time, then the public notice.
    func testShieldedToCoreListsExactlyNotInstantAndPublic() {
        XCTAssertEqual(warnings(.shielded, destination(.coreAddress)), [.shieldedNotInstant, .shieldedMadePublic])
        XCTAssertEqual(warnings(.shielded, destination(.coreAddress), isMax: true),
                       [.shieldedNotInstant, .shieldedMadePublic])
    }

    func testNotInstantOnExactlyShieldedToCore() {
        for (source, dest) in allAvailablePairs {
            let expected = source == .shielded && dest.type == .coreAddress
            XCTAssertEqual(warnings(source, dest).contains(.shieldedNotInstant), expected, "\(source) -> \(dest.type)")
        }
    }

    // MARK: - AC-18: the current Send's warnings keep exactly their conditions
    //
    // Source of the conditions: Pay/SendScreen.swift (confirm sheet) infoTitle/infoBody, lines 1552-1590, and
    // SendViewModel.Route (lines 34-50: the 8 routes among Core, Shielded and Platform). The sheet shows ONE card,
    // chosen in this priority: Core drain (Core -> Shielded Max, `coreShieldedDrain != nil`), then Shielded -> Core
    // and Platform -> Core ("Processing time"; since #1549 the Platform one has no full-balance variant), else the
    // wrong-address reminder. So the legacy warnings are mutually exclusive
    // (wrong-address vs processing/emptying). The wrong-address card is the `default:` branch, so it also applies to
    // pairs the old Send never had; those get no other legacy warning.

    private let legacy: Set<ConfirmWarning> = [
        .wrongAddressReminder, .processingTime, .emptyingCoreBalance
    ]

    private func legacyWarnings(_ source: SendSource, _ dest: Destination, isMax: Bool = false) -> Set<ConfirmWarning> {
        Set(warnings(source, dest, isMax: isMax)).intersection(legacy)
    }

    func testWrongAddressReminderIsTheDefaultForEveryPairExceptWithdrawalsToCoreAndTheCoreDrain() {
        for (source, dest) in allAvailablePairs {
            let isWithdrawalToCore = dest.type == .coreAddress && source != .core
            let label = "\(source) -> \(dest.type)"
            XCTAssertEqual(warnings(source, dest).contains(.wrongAddressReminder), !isWithdrawalToCore, label)
        }
    }

    func testWrongAddressReminderIsDroppedOnTheCoreDrainOnly() {
        let shielded = destination(.shieldedAddress)
        XCTAssertFalse(warnings(.core, shielded, isMax: true).contains(.wrongAddressReminder))
        XCTAssertTrue(warnings(.core, shielded).contains(.wrongAddressReminder))
        // Max to another destination is not the drain.
        XCTAssertTrue(warnings(.core, destination(.coreAddress), isMax: true).contains(.wrongAddressReminder))
    }

    /// Shielded → Core tells the delay with its "not instant" notice instead (owner review O7).
    func testProcessingTimeOnExactlyPlatformToCore() {
        for (source, dest) in allAvailablePairs {
            let expected = dest.type == .coreAddress && source == .platform
            XCTAssertEqual(warnings(source, dest).contains(.processingTime), expected, "\(source) -> \(dest.type)")
        }
    }

    func testWrongAddressAndProcessingTimeAreNeverListedTogether() {
        for (source, dest) in allAvailablePairs {
            let list = warnings(source, dest)
            let label = "\(source) -> \(dest.type)"
            XCTAssertFalse(list.contains(.wrongAddressReminder) && list.contains(.processingTime), label)
        }
    }

    func testIdentityToCoreListsNoWarning() {
        XCTAssertEqual(warnings(.identity, destination(.coreAddress)), [])
    }

    /// Max on Platform → Core is an ordinary chosen-amount withdrawal (#1549): the same warning as any amount.
    func testPlatformToCoreListsProcessingTimeAtAnyAmount() {
        XCTAssertEqual(warnings(.platform, destination(.coreAddress)), [.processingTime])
        XCTAssertEqual(warnings(.platform, destination(.coreAddress), isMax: true), [.processingTime])
    }

    func testNewPairsListNoLegacyWarningOtherThanTheDefaultReminder() {
        let newPairs: [(SendSource, Destination)] = allAvailablePairs.filter { source, dest in
            source == .identity || dest.type == .identityID
        }
        XCTAssertFalse(newPairs.isEmpty)
        for (source, dest) in newPairs {
            let extra = legacyWarnings(source, dest, isMax: true).subtracting([.wrongAddressReminder])
            XCTAssertTrue(extra.isEmpty, "\(source) -> \(dest.type)")
        }
    }

    /// Max on Core → Shielded drains the wallet (the executor's whole-wallet drain), though its amount is the balance
    /// less the fee.
    func testEmptyingCoreWarningOnlyOnAMaxCoreToShielded() {
        // The current Send's "Sends all eligible Core funds" is the Core -> Shielded drain only.
        let shielded = destination(.shieldedAddress)
        XCTAssertTrue(warnings(.core, shielded, isMax: true).contains(.emptyingCoreBalance))
        XCTAssertFalse(warnings(.core, shielded).contains(.emptyingCoreBalance))
        // Replaces the wrong-address card in the current Send.
        XCTAssertFalse(warnings(.core, shielded, isMax: true).contains(.wrongAddressReminder))
        for (source, dest) in allAvailablePairs where !(source == .core && dest.type == .shieldedAddress) {
            let label = "\(source) -> \(dest.type)"
            XCTAssertFalse(warnings(source, dest, isMax: true).contains(.emptyingCoreBalance), label)
        }
    }
}
