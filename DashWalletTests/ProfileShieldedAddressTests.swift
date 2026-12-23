@testable import dashpay
import XCTest

final class ProfileShieldedAddressTests: XCTestCase {
    // MARK: - Short form (AC-07, OD-32)

    func testShortFormOfATestnetAddressKeepsThePrefixThroughTheOneSixCharactersAndTheLastSix() {
        let address = "tdash1zq8k3mabcdefghijklmnopqrstuvwxyzx7a2lw"
        XCTAssertEqual(ProfileShieldedAddress.shortForm(address), "tdash1zq8k3m…x7a2lw")
    }

    func testShortFormOfAMainnetAddressKeepsThePrefixThroughTheOneSixCharactersAndTheLastSix() {
        let address = "dash1qqqqqq0000000000000000000000000000zzzzzz"
        XCTAssertEqual(ProfileShieldedAddress.shortForm(address), "dash1qqqqqq…zzzzzz")
    }

    func testAnAddressWithoutTheSeparatorHasNoShortForm() {
        XCTAssertNil(ProfileShieldedAddress.shortForm("tdashzq8k3mabcdefghijklmnopx7a2lw"))
    }

    func testAnAddressShorterThanThePrefixAndTwelveCharactersHasNoShortForm() {
        XCTAssertNil(ProfileShieldedAddress.shortForm("tdash1zq8k3mx7a2l"))
        XCTAssertNil(ProfileShieldedAddress.shortForm(""))
    }

    func testAnAddressOfExactlyThePrefixAndTwelveCharactersShowsAllOfThem() {
        XCTAssertEqual(ProfileShieldedAddress.shortForm("tdash1abcdefghijkl"), "tdash1abcdef…ghijkl")
    }

    // MARK: - Equality (AC-08 compares byte for byte)

    func testAnotherAddressIsEqualOnlyForTheSameBytes() {
        let first = ShieldedAddressReading(address: .other(Data(repeating: 1, count: 43)),
                                           profileExists: true, hasOtherFields: true)
        let same = ShieldedAddressReading(address: .other(Data(repeating: 1, count: 43)),
                                          profileExists: true, hasOtherFields: true)
        var bytes = Data(repeating: 1, count: 43)
        bytes[42] = 2
        let otherBytes = ShieldedAddressReading(address: .other(bytes), profileExists: true, hasOtherFields: true)
        XCTAssertEqual(first, same)
        XCTAssertNotEqual(first, otherBytes)
        XCTAssertNotEqual(first.address, .own)
        XCTAssertNotEqual(first.address, ShieldedAddressReading.Address.none)
    }

    func testTheShieldedAddressStateIgnoresTheOtherFieldsButTheReadingDoesNot() {
        let withName = ShieldedAddressReading(address: .own, profileExists: true, hasOtherFields: true)
        let alone = ShieldedAddressReading(address: .own, profileExists: true, hasOtherFields: false)
        XCTAssertNotEqual(withName, alone)
        XCTAssertEqual(withName.address, alone.address)
    }

    // MARK: - Unknown is its own case

    func testAnUnknownReadIsNeitherAReadingNorUnsupportedNorNotReady() {
        let results: [ProfileShieldedAddressReadResult] = [
            .reading(ShieldedAddressReading(address: .none, profileExists: false, hasOtherFields: false)),
            .unsupported,
            .notReady,
            .notKnown,
        ]
        XCTAssertEqual(results.filter { $0 == .notKnown }.count, 1)
        XCTAssertNil(ProfileShieldedAddressReadResult.notKnown.reading)
        XCTAssertNil(ProfileShieldedAddressReadResult.notReady.reading)
        XCTAssertNil(ProfileShieldedAddressReadResult.unsupported.reading)
        XCTAssertEqual(results[0].reading?.address, ShieldedAddressReading.Address.none)
    }

    // MARK: - Intent

    func testAnIntentCarriesTheDecidedScopeAndState() {
        let scope = IdentityShieldedScope(walletId: Data(repeating: 7, count: 32), network: "1",
                                          identityId: Data(repeating: 9, count: 32), identityIndex: 1,
                                          managerInstance: ObjectIdentifier(NSObject.self))
        let decided = ShieldedAddressReading(address: .other(Data([1, 2, 3])), profileExists: true,
                                             hasOtherFields: true)
        let intent = ProfileShieldedAddressIntent(action: .replace, scope: scope, decided: decided)
        XCTAssertEqual(intent.action, .replace)
        XCTAssertEqual(intent.scope, scope)
        XCTAssertEqual(intent.decided, decided)
    }
}
