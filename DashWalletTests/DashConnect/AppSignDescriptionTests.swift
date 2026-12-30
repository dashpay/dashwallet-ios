import SwiftDashSDK
import XCTest
@testable import dashpay

final class AppSignDescriptionTests: XCTestCase {
    private typealias Wallet = ManagedPlatformWallet

    private let contract = Data(repeating: 0xC0, count: 32)
    private let someone = Data(repeating: 0x55, count: 32)

    private func summary(
        _ kind: Wallet.ParsedStateTransitionKind, name: String = "x", complete: Bool = true, details: String? = nil,
        feeIncrease: UInt16 = 0
    ) -> Wallet.ParsedStateTransition {
        .init(kindName: name, ownerId: someone, isSigned: false, userFeeIncrease: feeIncrease, complete: complete,
              serialized: Data([1]), details: details, kind: kind)
    }

    private func key(
        _ id: UInt32, _ purpose: KeyPurpose = .authentication, _ level: SecurityLevel = .high, bounds: Wallet.ContractBounds? = nil,
        budget: UInt64? = nil, expiresAt: UInt64? = nil
    ) -> Wallet.IdentityPubkey {
        .init(keyId: id, keyType: .ecdsaSecp256k1, purpose: purpose, securityLevel: level, pubkeyBytes: Data(count: 33),
              contractBounds: bounds, totalBudget: budget, expiresAt: expiresAt)
    }

    private func values(_ action: AppSignDescription.Action) -> String { action.lines.map(\.value).joined(separator: "|") }

    func testACreditTransferShowsItsAmountAndWholeRecipient() {
        let description = AppSignDescription(
            summary(.creditTransfer(.init(identityId: contract, recipientId: someone, amount: 1_500_000_000)), feeIncrease: 7))
        XCTAssertTrue(description.title.contains(PlatformCreditsFormatter.dashString(1_500_000_000)))
        XCTAssertTrue(values(description.actions[0]).contains(someone.toBase58String()))
        XCTAssertTrue(description.isComplete)
        XCTAssertTrue(description.canBeShown)
        XCTAssertEqual(description.feeIncrease, 7)
        XCTAssertEqual(description.decodedFields, [])
    }

    func testAnIdentityUpdateShowsEveryKeyWithItsLimits() {
        let update = Wallet.ParsedIdentityUpdateTransition(
            identityId: someone,
            addPublicKeys: [
                key(4, bounds: .singleContractDocumentType(id: contract, documentTypeName: "post"), budget: 1_000_000_000, expiresAt: 1_800_000_000_000),
                key(5, .encryption, .medium), key(6, bounds: .contractGroup(id: contract)), key(7, bounds: .singleContract(id: contract)),
            ],
            disablePublicKeyIds: [2, 9])
        let description = AppSignDescription(summary(.identityUpdate(update)), identityKeys: [
            2: AppSignIdentityKey(purpose: .transfer, securityLevel: .critical, bounds: nil, totalBudget: nil, expiresAt: nil),
        ])
        XCTAssertEqual(description.actions.count, 6)
        for text in ["\"post\"", contract.toBase58String(), PlatformCreditsFormatter.dashString(1_000_000_000), "2027",
                     AppSignDescription.name(of: SecurityLevel.high)] {
            XCTAssertTrue(values(description.actions[0]).contains(text), text)
        }
        XCTAssertTrue(description.actions[4].title.contains("2"))
        XCTAssertTrue(values(description.actions[4]).contains(AppSignDescription.name(of: SecurityLevel.critical)))
        XCTAssertFalse(description.canBeShown, "nothing is known of key 9")
    }

    func testAnAddedKeyShowsItsTypeItselfAndWhetherItIsReadOnly() {
        func lines(_ type: KeyType, _ bytes: Data, readOnly: Bool) -> [AppSignDescription.Line] {
            AppSignDescription(summary(.identityUpdate(.init(identityId: someone, addPublicKeys: [.init(
                keyId: 4, keyType: type, purpose: .authentication, securityLevel: .high, pubkeyBytes: bytes, readOnly: readOnly)],
                disablePublicKeyIds: [])))).actions[0].lines
        }
        let bytes = Data((0 ..< 33).map { UInt8($0) })
        let short = lines(.ecdsaSecp256k1, bytes, readOnly: false)
        XCTAssertTrue(short.map(\.value).contains(KeyType.ecdsaSecp256k1.name))
        let shown = short.first { $0.value == bytes.hexEncodedString() }
        XCTAssertNotNil(shown, "the whole key")
        XCTAssertNil(shown?.whole)

        let long = Data((0 ..< 1312).map { UInt8($0 % 251) })
        let shortened = lines(.mlDsa65, long, readOnly: false).first { $0.whole != nil }
        XCTAssertEqual(shortened?.whole, long.hexEncodedString(), "what is copied is the whole key")
        XCTAssertLessThan(shortened?.value.count ?? .max, 80)

        let readOnly = lines(.ecdsaSecp256k1, bytes, readOnly: true)
        let changed = zip(short, readOnly).filter { $0 != $1 }
        XCTAssertEqual(short.count, readOnly.count)
        XCTAssertEqual(changed.count, 1, "one line says whether it is read-only")
        XCTAssertEqual(changed.first?.0.title, changed.first?.1.title)
    }

    func testABatchKeepsItsOrderAndTheFieldsOfIncompleteRows() {
        let create = Wallet.ParsedBatchedTransition.document(.init(
            dataContractId: contract, documentType: "preorder", documentId: someone, action: "Create", amount: nil, recipientId: nil,
            complete: false, details: "data: {\"salt\": bytes32 abc}"))
        let send = Wallet.ParsedBatchedTransition.token(.init(
            dataContractId: contract, tokenId: someone, tokenContractPosition: 0, action: "Transfer", amount: 250, recipientId: someone,
            tokenCount: nil, complete: true, details: nil))
        let one = AppSignDescription(summary(.batch(.init(ownerId: someone, transitions: [create])), complete: false))
        XCTAssertEqual(one.title, one.actions[0].title)
        XCTAssertTrue(one.title.contains("\"preorder\""))
        XCTAssertNil(one.decodedFields[0].title)

        let two = AppSignDescription(summary(.batch(.init(ownerId: someone, transitions: [send, create])), complete: false))
        XCTAssertFalse(two.actions.map(\.title).contains(two.title))
        XCTAssertTrue(values(two.actions[0]).contains("250"))
        XCTAssertEqual(two.decodedFields.map(\.lines), [["data: {\"salt\": bytes32 abc}"]])
        XCTAssertTrue(two.decodedFields[0].title?.hasPrefix("2.") == true)
        XCTAssertTrue(two.canBeShown)
        XCTAssertFalse(two.isComplete)
    }

    func testAPurchaseShowsItsPriceInDash() {
        let description = AppSignDescription(summary(.batch(.init(ownerId: someone, transitions: [.token(.init(
            dataContractId: contract, tokenId: someone, tokenContractPosition: 0, action: "DirectPurchase", amount: 200_000_000_000,
            recipientId: nil, tokenCount: 40, complete: true, details: nil))]))))
        XCTAssertTrue(values(description.actions[0]).contains(PlatformCreditsFormatter.dashString(200_000_000_000)))
        XCTAssertTrue(values(description.actions[0]).contains("40"))
    }

    /// Registering a contested name sets 0.2 DASH aside.
    func testAContestedNameShowsWhatItSetsAside() {
        func lines(_ details: String) -> [AppSignDescription.Line] {
            AppSignDescription(summary(.batch(.init(ownerId: someone, transitions: [.document(.init(
                dataContractId: contract, documentType: "domain", documentId: someone, action: "Create", amount: nil, recipientId: nil,
                complete: false, details: details))])), complete: false)).actions[0].lines
        }
        let shown = lines("data: {}\nprefunded voting balance: 20000000000 credits for index \"parentNameAndLabel\"")
        XCTAssertEqual(shown.compactMap(\.credits), [20_000_000_000])
        XCTAssertEqual(shown.first?.value, PlatformCreditsFormatter.dashString(20_000_000_000))
        XCTAssertEqual(lines("data: {}").compactMap(\.credits), [])
    }

    func testARowWithoutItsFieldsCannotBeShown() {
        let row = Wallet.ParsedBatchedTransition.document(.init(
            dataContractId: contract, documentType: "a", documentId: someone, action: "Create", amount: nil, recipientId: nil,
            complete: false, details: nil))
        XCTAssertFalse(AppSignDescription(summary(.batch(.init(ownerId: someone, transitions: [row])), complete: false)).canBeShown)
    }

    func testAKindWithoutWordsShowsItsNameAndFields() {
        let description = AppSignDescription(summary(.other, name: "Vote\u{202E}", complete: false, details: "Vote { a: 1 }"))
        XCTAssertEqual(description.actions[0].lines[0].value, "Vote\\u{202e}")
        XCTAssertEqual(description.decodedFields, [.init(title: nil, lines: ["Vote { a: 1 }"])])
        XCTAssertFalse(description.isComplete)
    }

    // MARK: - New limits of a key

    private func limits(_ limits: AppSignKeyLimits?, keys: [UInt32: AppSignIdentityKey] = [:]) -> AppSignDescription {
        AppSignDescription(
            summary(.other, name: "IdentityKeyLimitsUpdate", complete: false, details: "V0(IdentityKeyLimitsUpdateTransitionV0 { key_id: 7 })"),
            identityKeys: keys, keyLimits: limits)
    }

    func testNewLimitsAreShownNextToTheOldOnes() {
        let key = AppSignIdentityKey(
            purpose: .authentication, securityLevel: .high, bounds: .singleContract(id: contract), totalBudget: 100_000_000_000, expiresAt: 1_790_000_000_000)
        let both = limits(.init(keyId: 7, totalBudget: 500_000_000_000, expiresAt: 1_830_199_986_935), keys: [7: key])
        XCTAssertEqual(both.actions.map(\.title), [both.title])
        XCTAssertTrue(both.title.contains("7"))
        XCTAssertTrue(both.actions[0].lines.contains { $0.value.contains(contract.toBase58String()) })
        XCTAssertEqual(both.actions[0].lines.compactMap(\.credits), [500_000_000_000, 100_000_000_000], "new, then current")
        XCTAssertEqual(
            both.actions[0].lines.suffix(2).map(\.value),
            [AppSignDescription.dateAndTime(1_830_199_986_935), AppSignDescription.dateAndTime(1_790_000_000_000)])
        XCTAssertFalse(both.isComplete, "its decoded fields still have to be read")
        XCTAssertEqual(both.decodedFields.count, 1)
        XCTAssertTrue(both.canBeShown)
    }

    func testALimitThatStaysIsSaidToStay() {
        let unchanged = String(localized: "Stays as it is", comment: "")
        let budget = limits(.init(keyId: 7, totalBudget: 500_000_000_000, expiresAt: nil))
        XCTAssertEqual(budget.actions[0].lines.map(\.value), [PlatformCreditsFormatter.dashString(500_000_000_000), unchanged], "the key is not known")
        let expiry = limits(.init(keyId: 7, totalBudget: nil, expiresAt: 1_830_199_986_935))
        XCTAssertEqual(expiry.actions[0].lines.map(\.value), [unchanged, AppSignDescription.dateAndTime(1_830_199_986_935)])
    }

    /// Bytes the wallet does not read keep the words for an unknown kind.
    func testLimitsThatDoNotReadLeaveTheFieldsToSayIt() {
        let unknown = limits(nil)
        XCTAssertEqual(unknown.actions[0].lines.map(\.value), ["IdentityKeyLimitsUpdate"])
        XCTAssertEqual(unknown.decodedFields.count, 1)
    }

    // MARK: - Laying out decoded fields

    func testLayingOutFieldsBreaksLinesAndChangesNothingElse() {
        let text = "Update { id: Identifier(abc), name: \"a, {b\\\" c\", list: [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17], inner: Some(Inner { long_field_name: 1, other_field_name: 2 }) }"
        let lines = AppSignDecodedText.lines(text)
        XCTAssertEqual(lines, [
            "Update {",
            "  id: Identifier(abc),",
            "  name: \"a, {b\\\" c\",",
            "  list: [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17],",
            "  inner: Some(",
            "    Inner {",
            "      long_field_name: 1,",
            "      other_field_name: 2",
            "    }",
            "  )",
            "}",
        ])
        XCTAssertEqual(lines.joined().filter { $0 != " " }, text.filter { $0 != " " })
    }

    func testBracketsThatDoNotMatchLoseNothing() {
        for text in ["a) } ]", "{ ( [ x: \"", "\"unterminated { x: 1, y: 2 }", "}{", "\\"] {
            XCTAssertEqual(AppSignDecodedText.lines(text).joined().filter { $0 != " " }, text.filter { $0 != " " })
        }
    }

    func testALargeDumpIsLaidOutQuickly() {
        let numbers = "A { data: [" + (0 ..< 200_000).map { String($0 % 256) }.joined(separator: ", ") + "] }"
        let started = Date()
        let lines = AppSignDecodedText.lines(numbers)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        XCTAssertTrue(lines.allSatisfy { $0.count <= AppSignDecodedText.maxLineLength })
        XCTAssertEqual(lines.joined().filter { $0 != " " }, numbers.filter { $0 != " " })
    }
}
