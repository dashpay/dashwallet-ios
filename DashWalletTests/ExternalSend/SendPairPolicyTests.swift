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
import SwiftDashSDK
import XCTest

/// The one pair policy (ADR-0062, ADR-0041): for every source and destination type it answers the route or the
/// unavailable reason, the starting source (AC-10, AC-14) and the Confirm warnings (AC-16, AC-17, AC-18).
final class SendPairPolicyTests: XCTestCase {
    private let ownID = "own-current-identity-id"
    private let otherID = "someone-elses-identity-id"
    /// The raw Orchard address of the wallet's bound Shielded account.
    private let ownShieldedRaw43 = Data(repeating: 0x5a, count: 43)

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


    private var facts: SendPairFacts { SendPairFacts(ownIdentityID: ownID, ownShieldedRaw43: ownShieldedRaw43) }

    /// A Shielded address as the holder types it: the DIP-0018 bech32m form of `raw43`.
    private func shieldedText(_ raw43: Data, mainnet: Bool = false) throws -> String {
        try XCTUnwrap(Bech32m.encode(hrp: Bech32m.platformHrp(mainnet: mainnet), data: Data([0x10]) + raw43))
    }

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
            PairCase("core -> platform", .core, platform, .unavailable(.coreToPlatformAddress)),
            PairCase("core -> own identity (top-up)", .core, ownIdentity, .route(.coreToIdentity)),
            PairCase("core -> other identity", .core, otherIdentity, .unavailable(.coreToOtherIdentity)),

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
            PairCase("identity -> shielded (ADR-0012)", .identity, shielded, .route(.identityToShielded)),
            PairCase("identity -> platform", .identity, platform, .route(.identityToPlatform)),
            PairCase("identity -> own identity", .identity, ownIdentity, .unavailable(.identityToOwnIdentity)),
            PairCase("identity -> other identity", .identity, otherIdentity, .route(.identityToIdentity))
        ]

        for row in table {
            XCTAssertEqual(decide(row.source, row.destination), row.expected, row.name)
        }
    }

    /// Until dashpay/platform#5824, Core pays no Platform address, in either form.
    func testCoreToAnyPlatformAddressIsUnavailable() {
        for script in [false, true] {
            XCTAssertEqual(decide(.core, destination(.platformAddress, script: script)),
                           .unavailable(.coreToPlatformAddress), "script: \(script)")
        }
        XCTAssertEqual(UnavailableReason.coreToPlatformAddress.localizedMessage, "Core can't pay a Platform address yet")
    }

    /// The Platform transfer's FFI takes only P2PKH outputs (`p2shNotSupported`); the unshield and the identity
    /// credit transfer hand the address to Rust as it is, which takes P2SH.
    func testScriptFormPlatformAddressIsPayableFromShieldedAndIdentityOnly() {
        let script = destination(.platformAddress, script: true)
        XCTAssertEqual(decide(.shielded, script), .route(.shieldedToPlatform))
        XCTAssertEqual(decide(.platform, script), .unavailable(.platformToScriptFormPlatformAddress))
        XCTAssertEqual(decide(.identity, script), .route(.identityToPlatform))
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
                XCTAssertEqual(decide(source, dest), .unavailable(.paymentRequestCoreOnly), "\(source)")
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
        // Not the Current identity, even if the wallet owns it: Core cannot pay it.
        let sibling = destination(.identityID, text: "second-identity-of-this-wallet")
        XCTAssertEqual(decide(.core, sibling), .unavailable(.coreToOtherIdentity))
        XCTAssertEqual(decide(.platform, sibling), .route(.platformToIdentity))
    }

    /// The holder's own Current identity and someone else's are the same route.
    func testPlatformPaysTheOwnAndSomeoneElsesIdentity() {
        XCTAssertEqual(decide(.platform, destination(.identityID, text: ownID)), .route(.platformToIdentity))
        XCTAssertEqual(decide(.platform, destination(.identityID, text: otherID)), .route(.platformToIdentity))
    }

    func testWithoutACurrentIdentityEveryIdentityIDIsSomeoneElses() {
        let noOwn = SendPairFacts(ownIdentityID: nil)
        let dest = destination(.identityID, text: ownID)
        XCTAssertEqual(SendPairPolicy.decide(source: .core, destination: dest, facts: noOwn),
                       .unavailable(.coreToOtherIdentity))
        XCTAssertEqual(SendPairPolicy.decide(source: .platform, destination: dest, facts: noOwn),
                       .route(.platformToIdentity))
    }

    /// AC-07: without a Current identity the Identity source cannot pay anything, whatever reads the decision
    /// (Select source, the starting source, a pin).
    func testWithoutACurrentIdentityTheIdentitySourceIsUnavailableForEveryDestination() {
        let noOwn = SendPairFacts(ownIdentityID: nil)
        let destinations = [destination(.coreAddress), destination(.shieldedAddress), destination(.platformAddress),
                            destination(.platformAddress, script: true), destination(.identityID, text: ownID),
                            destination(.identityID, text: otherID)]
        for dest in destinations {
            XCTAssertEqual(SendPairPolicy.decide(source: .identity, destination: dest, facts: noOwn),
                           .unavailable(.noCurrentIdentity), "\(dest)")
        }
        XCTAssertEqual(UnavailableReason.noCurrentIdentity.localizedMessage, "There is no identity to pay from")
    }

    func testAnIdentityPinWithoutACurrentIdentityIsReplacedAndFlagged() {
        let result = SendPairPolicy.startingSource(destination: destination(.coreAddress), balances: balances(9, 2, 5),
                                                   pinned: .identity, facts: SendPairFacts(ownIdentityID: nil))
        XCTAssertEqual(result.source, .core)
        XCTAssertTrue(result.sourceChanged)
    }

    // MARK: - ADR-0012: Identity to someone else's Shielded address

    func testIdentityPaysSomeoneElsesShieldedAddressThroughTheRecipientShield() throws {
        let other = try shieldedText(Data(repeating: 0x11, count: 43))
        XCTAssertEqual(decide(.identity, destination(.shieldedAddress, text: other)), .route(.identityToShielded))
    }

    func testIdentityToShieldedIsUnavailableWithoutABoundShieldedAccount() throws {
        let unbound = SendPairFacts(ownIdentityID: ownID, ownShieldedRaw43: nil)
        let other = try shieldedText(Data(repeating: 0x11, count: 43))
        XCTAssertEqual(SendPairPolicy.decide(source: .identity, destination: destination(.shieldedAddress, text: other),
                                             facts: unbound),
                       .unavailable(.identityWithoutShieldedAccount))
        // The other sources do not need the account to pay a Shielded address.
        XCTAssertEqual(SendPairPolicy.decide(source: .platform, destination: destination(.shieldedAddress, text: other),
                                             facts: unbound),
                       .route(.platformToShielded))
    }

    func testIdentityToTheWalletsOwnShieldedAddressIsUnavailableInEitherCase() throws {
        let own = try shieldedText(ownShieldedRaw43)
        XCTAssertEqual(decide(.identity, destination(.shieldedAddress, text: own)),
                       .unavailable(.identityToOwnShieldedAddress))
        XCTAssertEqual(decide(.identity, destination(.shieldedAddress, text: own.uppercased())),
                       .unavailable(.identityToOwnShieldedAddress))
        // Only the Identity source refuses it.
        XCTAssertEqual(decide(.shielded, destination(.shieldedAddress, text: own)), .route(.shieldedToShielded))
    }

    func testIdentityToShieldedRouteSpendsTheIdentityWithAnEstimatedAmountIndependentFee() {
        XCTAssertEqual(SendRoute.identityToShielded.source, .identity)
        XCTAssertFalse(SendRoute.identityToShielded.isFeeExact, "Confirm shows the fee as \"~\"")
        XCTAssertTrue(SendRoute.identityToShielded.hasAmountIndependentFee)
    }

    func testPinnedIdentityKeepsSomeoneElsesShieldedAddressAndIsReplacedForItsOwn() throws {
        let other = start(destination(.shieldedAddress, text: try shieldedText(Data(repeating: 0x11, count: 43))),
                          balances(9, 9, 9), pinned: .identity)
        XCTAssertEqual(other, StartingSource(source: .identity, sourceChanged: false))

        let own = start(destination(.shieldedAddress, text: try shieldedText(ownShieldedRaw43)), balances(0, 4, 9),
                        pinned: .identity)
        XCTAssertEqual(own, StartingSource(source: .shielded, sourceChanged: true))
    }

    func testPinnedIdentityWithoutABoundShieldedAccountIsReplaced() throws {
        let dest = destination(.shieldedAddress, text: try shieldedText(Data(repeating: 0x11, count: 43)))
        let result = SendPairPolicy.startingSource(
            destination: dest, balances: balances(0, 0, 9), pinned: .identity,
            facts: SendPairFacts(ownIdentityID: ownID, ownShieldedRaw43: nil))
        XCTAssertEqual(result, StartingSource(source: .platform, sourceChanged: true))
    }

    func testUnavailableReasonsAreDistinctAndCarryText() {
        let reasons: [UnavailableReason] = [.coreToOtherIdentity, .coreToPlatformAddress,
                                            .platformToScriptFormPlatformAddress, .identityToOwnIdentity,
                                            .identityWithoutShieldedAccount, .identityToOwnShieldedAddress,
                                            .paymentRequestCoreOnly, .noCurrentIdentity,
                                            .onlyShieldedPaysContact, .identityShieldedPaysOnlyContacts]
        XCTAssertEqual(Set(reasons).count, reasons.count)
        XCTAssertEqual(Set(reasons.map(\.localizedMessage)).count, reasons.count)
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
        // Core holds the most but cannot pay someone else's Identity ID; Shielded and Platform can.
        let dest = destination(.identityID, text: otherID)
        XCTAssertEqual(start(dest, balances(9, 0, 5)).source, .platform)
        XCTAssertEqual(start(dest, balances(9, 3, 5)).source, .shielded)
        XCTAssertEqual(start(destination(.identityID, text: ownID), balances(0, 0, 5)).source, .platform)
    }

    /// Only Shielded among the auto-picked sources can pay a script-form Platform address.
    func testStartingSourceSkipsCoreAndPlatformForAScriptFormPlatformAddress() {
        let dest = destination(.platformAddress, script: true)
        XCTAssertEqual(start(dest, balances(9, 0, 0)).source, .shielded)
        XCTAssertEqual(start(dest, balances(9, 0, 4)).source, .shielded)
        XCTAssertEqual(start(dest, balances(9, 3, 4)).source, .shielded)
    }

    /// Core cannot pay a Platform address (dashpay/platform#5824), so a funded Core is skipped for one.
    func testStartingSourceSkipsCoreForAPlatformAddress() {
        let dest = destination(.platformAddress)
        XCTAssertEqual(start(dest, balances(9, 0, 4)).source, .platform)
        XCTAssertEqual(start(dest, balances(9, 3, 4)).source, .shielded)
        let pinned = start(dest, balances(9, 0, 4), pinned: .core)
        XCTAssertEqual(pinned.source, .platform)
        XCTAssertTrue(pinned.sourceChanged)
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
        // Core cannot pay these, so the first that can is Shielded, at 0.
        XCTAssertEqual(start(destination(.identityID, text: otherID), zero).source, .shielded)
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

    func testPinnedCoreWithSomeoneElsesIdentityIDIsReplacedAndFlagged() {
        let dest = destination(.identityID, text: otherID)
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
            (.identity, destination(.coreAddress)), (.identity, destination(.shieldedAddress)),
            (.identity, destination(.platformAddress)), (.identity, destination(.identityID, text: otherID))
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
    // and Platform -> Core ("Processing time"; the Platform one has a full-balance variant, `isFullPlatformWithdrawal`,
    // SendViewModel.swift:1416), else the wrong-address reminder. So the legacy warnings are mutually exclusive
    // (wrong-address vs processing/emptying). The wrong-address card is the `default:` branch, so it also applies to
    // pairs the old Send never had; those get no other legacy warning.

    private let legacy: Set<ConfirmWarning> = [
        .wrongAddressReminder, .processingTime, .fullPlatformWithdrawal, .emptyingCoreBalance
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

    func testPlatformToCoreListsProcessingTimeAndAtMaxTheFullWithdrawal() {
        XCTAssertEqual(warnings(.platform, destination(.coreAddress)), [.processingTime])
        XCTAssertEqual(warnings(.platform, destination(.coreAddress), isMax: true),
                       [.processingTime, .fullPlatformWithdrawal])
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

    /// Max on Platform → Core withdraws the whole balance (the executor's `fullBalance`), though its amount is the
    /// balance less the fee.
    func testFullPlatformWithdrawalOnlyOnAMaxPlatformToCore() {
        let core = destination(.coreAddress)
        XCTAssertTrue(warnings(.platform, core, isMax: true).contains(.fullPlatformWithdrawal))
        XCTAssertTrue(warnings(.platform, core, isMax: true).contains(.processingTime))
        XCTAssertFalse(warnings(.platform, core).contains(.fullPlatformWithdrawal))
        for (source, dest) in allAvailablePairs where !(source == .platform && dest.type == .coreAddress) {
            let label = "\(source) -> \(dest.type)"
            XCTAssertFalse(warnings(source, dest, isMax: true).contains(.fullPlatformWithdrawal), label)
        }
    }

    /// Max on Core → Shielded drains the wallet (the executor's whole-wallet drain), though its amount is the balance
    /// less the fee.
    func testEmptyingCoreWarningOnlyOnAMaxCoreToShielded() {
        // The current Send's "Sends all eligible Transparent funds" is the Core -> Shielded drain only.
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

    // MARK: - Contact payment (pay-contact-shielded AC-05, AC-09)

    #if DASHPAY
    private func contact(username: String? = "alice", alias: String? = nil) -> ContactItem {
        ContactItem.fixture(idByte: 0xc1, relationship: .established, username: username, alias: alias,
                            createdAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    private func contactDestination() throws -> Destination {
        Destination(contact: try XCTUnwrap(ContactTarget(contact: contact())))
    }

    func testAContactTargetIsMadeOnlyFromAContactWithAUsername() throws {
        XCTAssertNil(ContactTarget(contact: contact(username: nil)))
        XCTAssertNil(ContactTarget(contact: contact(username: "")))
        let target = try XCTUnwrap(ContactTarget(contact: contact(alias: "Alice B.")))
        XCTAssertEqual(target.identityId, Data(repeating: 0xc1, count: 32))
        XCTAssertEqual(target.username, "alice")
        XCTAssertEqual(target.name, "Alice B.")
        let destination = Destination(contact: target)
        XCTAssertEqual(destination.type, .dashPayContact(target))
        XCTAssertEqual(destination.text, "alice")
        XCTAssertNil(destination.amountDuffs)
        XCTAssertNil(destination.paymentRequestURL)
        XCTAssertFalse(destination.isCallbackRequired)
    }

    func testOnlyAShieldedBalancePaysAContact() throws {
        let destination = try contactDestination()
        XCTAssertEqual(decide(.shielded, destination), .route(.shieldedToContact))
        XCTAssertEqual(decide(.identityShielded, destination), .route(.identityShieldedToContact))
        for source in [SendSource.core, .platform, .identity] {
            XCTAssertEqual(decide(source, destination), .unavailable(.onlyShieldedPaysContact), "\(source)")
        }
        XCTAssertEqual(UnavailableReason.onlyShieldedPaysContact.localizedMessage,
                       "Only a Shielded balance can make a shielded payment to a contact")
    }

    func testIdentityShieldedNeedsACurrentIdentity() throws {
        let noIdentity = SendPairFacts(ownIdentityID: nil, ownShieldedRaw43: ownShieldedRaw43)
        XCTAssertEqual(SendPairPolicy.decide(source: .identityShielded, destination: try contactDestination(),
                                             facts: noIdentity),
                       .unavailable(.noCurrentIdentity))
    }

    /// A contact is offered only the sources that can pay it.
    func testAContactIsOfferedOnlyTheShieldedSources() throws {
        let destination = try contactDestination()
        for source in SendSource.allCases {
            let expected: Bool
            switch source {
            case .shielded, .identityShielded: expected = true
            case .core, .platform, .identity: expected = false
            }
            XCTAssertEqual(SendPairPolicy.offers(source, for: destination), expected, "\(source)")
        }
    }
    #endif

    /// Identity Shielded is a source for a contact payment only: for every other destination it is not listed, so
    /// #1358's routes and Select source stay as they were.
    func testIdentityShieldedIsNotOfferedForAnyOtherDestination() throws {
        let others = [destination(.coreAddress), destination(.shieldedAddress), destination(.platformAddress),
                      destination(.identityID, text: otherID), destination(.identityID, text: ownID),
                      destination(.paymentRequest, text: "")]
        for dest in others {
            XCTAssertFalse(SendPairPolicy.offers(.identityShielded, for: dest), "\(dest.type)")
            // A payment request meets its own refusal first: only Core pays one.
            let expected: UnavailableReason = dest.type == .paymentRequest
                ? .paymentRequestCoreOnly : .identityShieldedPaysOnlyContacts
            XCTAssertEqual(decide(.identityShielded, dest), .unavailable(expected), "\(dest.type)")
            for source in [SendSource.core, .shielded, .platform, .identity] {
                XCTAssertTrue(SendPairPolicy.offers(source, for: dest), "\(source) -> \(dest.type)")
            }
        }
    }

    func testTheContactRoutesSpendAShieldedBalanceAtTheExactFee() {
        XCTAssertEqual(SendRoute.shieldedToContact.source, .shielded)
        XCTAssertEqual(SendRoute.identityShieldedToContact.source, .identityShielded)
        XCTAssertTrue(SendRoute.shieldedToContact.isFeeExact)
        XCTAssertTrue(SendRoute.identityShieldedToContact.isFeeExact)
    }

    func testSendBalancesHoldNoIdentityShieldedBalance() {
        XCTAssertNil(balances(1, 2, 3).balance(of: .identityShielded))
    }

    #if DASHPAY
    func testAShieldedPaymentToAContactMakesNothingPublic() throws {
        let destination = try contactDestination()
        for source in [SendSource.shielded, .identityShielded] {
            for isMax in [false, true] {
                XCTAssertFalse(warnings(source, destination, isMax: isMax).contains(.shieldedMadePublic),
                               "\(source)")
            }
        }
    }

    func testAContactNeverStartsFromCorePlatformOrIdentity() throws {
        let destination = try contactDestination()
        let start = self.start(destination, balances(100, 0, 100))
        XCTAssertEqual(start.source, .shielded)
        XCTAssertEqual(self.start(destination, balances(100, 0, 100), pinned: .core).source, .shielded)
    }
    #endif
}
