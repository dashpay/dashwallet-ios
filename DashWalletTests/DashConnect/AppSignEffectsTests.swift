import SwiftDashSDK
import XCTest
@testable import dashpay

final class AppSignEffectsTests: XCTestCase {
    private typealias Wallet = ManagedPlatformWallet

    private static let someone = Data(repeating: 0x55, count: 32)
    private static let contract = Data(repeating: 0xC0, count: 32)

    /// Transitions written by Platform's own serialization (the JS SDK's), for
    /// the identity of the DIP's vectors.
    private enum Bytes {
        static let withdrawal = Data(hex: "050112da8c5025bda98d7aa169fcabdc07236bc7686346f76dd1008137fc7a5a1d3efc1dcd65009000011976a914111111111111111111111111111111111111111188ac07000000")!
        static let withdrawalToPayout = Data(hex: "050112da8c5025bda98d7aa169fcabdc07236bc7686346f76dd1008137fc7a5a1d3efd0000048c27395000010000fb012cfb012c0000")!
        /// Of key 300: a budget of 0.2 DASH and an expiry, or one of them.
        static let keyLimits = Data(hex: "170012da8c5025bda98d7aa169fcabdc07236bc7686346f76dd1008137fc7a5a1d3e09fb012c01fd00000004a817c80001fd000001a2ce8bd400000000")!
        static let keyBudget = Data(hex: "170012da8c5025bda98d7aa169fcabdc07236bc7686346f76dd1008137fc7a5a1d3e09fb012c01fd00000004a817c80000000000")!
        static let keyExpiry = Data(hex: "170012da8c5025bda98d7aa169fcabdc07236bc7686346f76dd1008137fc7a5a1d3e09fb012c0001fd000001a2ce8bd400000000")!
        static let toAddresses = Data(hex: "090012da8c5025bda98d7aa169fcabdc07236bc7686346f76dd1008137fc7a5a1d3e02002222222222222222222222222222222222222222fc05f5e100013333333333333333333333333333333333333333fc0001117007000000")!
    }

    private func effects(
        _ kind: Wallet.ParsedStateTransitionKind, transition: Data = Data([2]), signedBy level: SecurityLevel = .critical,
        keys: [UInt32: AppSignIdentityKey] = [:], feeIncrease: UInt16 = 0
    ) -> AppSignEffects {
        let summary = Wallet.ParsedStateTransition(
            kindName: "x", ownerId: Self.someone, isSigned: false, userFeeIncrease: feeIncrease, complete: true,
            serialized: transition, details: nil, kind: kind)
        let review = AppTransitionReview(
            ownerId: Self.someone, transitionHash: Data(count: 32),
            signingKey: .init(id: 1, purpose: .authentication, securityLevel: level, keyType: .ecdsaSecp256k1), summary: summary)
        return AppSignEffects(review, transition: transition, isMainnet: false, identityKeys: keys)
    }

    private func key(
        _ purpose: KeyPurpose, _ level: SecurityLevel, bounds: Wallet.ContractBounds? = nil, budget: UInt64? = nil,
        expiresAt: UInt64? = nil
    ) -> Wallet.IdentityPubkey {
        .init(keyId: 9, keyType: .ecdsaSecp256k1, purpose: purpose, securityLevel: level, pubkeyBytes: Data(count: 33),
              contractBounds: bounds, totalBudget: budget, expiresAt: expiresAt)
    }

    private func adding(_ key: Wallet.IdentityPubkey) -> Wallet.ParsedStateTransitionKind {
        .identityUpdate(.init(identityId: Self.someone, addPublicKeys: [key], disablePublicKeyIds: []))
    }

    private func document(_ action: String, amount: UInt64? = nil, details: String? = nil) -> Wallet.ParsedStateTransitionKind {
        .batch(.init(ownerId: Self.someone, transitions: [.document(.init(
            dataContractId: Self.contract, documentType: "domain", documentId: Self.someone, action: action, amount: amount,
            recipientId: nil, complete: details == nil, details: details))]))
    }

    private func token(_ action: String, amount: UInt64? = nil) -> Wallet.ParsedStateTransitionKind {
        .batch(.init(ownerId: Self.someone, transitions: [.token(.init(
            dataContractId: Self.contract, tokenId: Self.someone, tokenContractPosition: 0, action: action, amount: amount,
            recipientId: nil, tokenCount: nil, complete: true, details: nil))]))
    }

    // MARK: - Reading the transition

    func testAWithdrawalReadsItsAmountAndAddress() {
        XCTAssertEqual(
            AppSignTransitionReader.moves(in: Bytes.withdrawal, isMainnet: false),
            [AppSignMove(
                destination: .coreAddress(ScriptAddressCodec.address(
                    forScript: Data(hex: "76a914111111111111111111111111111111111111111188ac")!, network: .testnet)!),
                credits: 500_000_000, coreFeeDuffs: 144 * 190)])
        XCTAssertEqual(
            AppSignTransitionReader.moves(in: Bytes.withdrawalToPayout, isMainnet: false),
            [AppSignMove(destination: .registeredPayout, credits: 5_000_000_000_000, coreFeeDuffs: 190)])
    }

    func testATransferToAddressesReadsEachOfThem() {
        XCTAssertEqual(AppSignTransitionReader.moves(in: Bytes.toAddresses, isMainnet: false), [
            AppSignMove(destination: .platformAddress("tdash1kq3zyg3zyg3zyg3zyg3zyg3zyg3zyg3zygepghrz"), credits: 100_000_000),
            AppSignMove(destination: .platformAddress("tdash1sqenxvenxvenxvenxvenxvenxvenxvenxvygt89h"), credits: 70_000),
        ])
    }

    /// The history reads what was signed: the same bytes with a signature.
    func testASignedCreditTransferReadsItsRecipient() {
        let head = Data([7, 0]) + Self.someone + Self.contract + Data([0xFC, 0, 0, 0x4E, 0x20, 5, 0, 3])
        let expected = [AppSignMove(destination: .identity(Self.contract), credits: 20_000)]
        XCTAssertEqual(AppSignTransitionReader.moves(in: head + Data([0]), isMainnet: false), expected)
        XCTAssertEqual(AppSignTransitionReader.moves(in: head + Data([65]) + Data(count: 65), isMainnet: false), expected)
        XCTAssertNil(AppSignTransitionReader.moves(in: head + Data([65]) + Data(count: 64), isMainnet: false))
    }

    /// What does not read is not a request for nothing: it takes the PIN.
    func testWhatDoesNotReadIsUnknown() {
        for bytes in [Data(), Bytes.withdrawal.dropLast(), Bytes.withdrawal + [0], Bytes.toAddresses.dropLast(20), Data([5, 9])] {
            XCTAssertNil(AppSignTransitionReader.moves(in: Data(bytes), isMainnet: false))
        }
        let unknown = effects(.other, transition: Data(Bytes.withdrawal.dropLast()))
        XCTAssertNil(unknown.spentCredits)
        XCTAssertNil(unknown.neededCredits)
        XCTAssertEqual(unknown.authorization(topUpDuffs: 0), .pin)
    }

    func testTheNewLimitsOfAKeyReadAsPlatformDecodesThem() throws {
        let (budget, expiry): (UInt64, UInt64) = (20_000_000_000, 1_798_761_600_000)
        for (bytes, limits) in [
            (Bytes.keyLimits, AppSignKeyLimits(keyId: 300, totalBudget: budget, expiresAt: expiry)),
            (Bytes.keyBudget, .init(keyId: 300, totalBudget: budget, expiresAt: nil)),
            (Bytes.keyExpiry, .init(keyId: 300, totalBudget: nil, expiresAt: expiry)),
        ] {
            XCTAssertEqual(AppSignTransitionReader.keyLimits(in: bytes), limits)
            XCTAssertEqual(effects(.other, transition: bytes).keyLimits, limits)
            let parsed = try Wallet.parseStateTransition(bytes)
            XCTAssertEqual(parsed.kindName, "IdentityKeyLimitsUpdate")
            let fields = try XCTUnwrap(parsed.details)
            XCTAssertTrue(fields.contains("key_id: 300"), fields)
            XCTAssertTrue(fields.contains("total_budget: \(limits.totalBudget.map { "Some(\($0))" } ?? "None")"), fields)
            XCTAssertTrue(fields.contains("expires_at: \(limits.expiresAt.map { "Some(\($0))" } ?? "None")"), fields)
        }
    }

    func testLimitsThatDoNotReadAreNotGuessed() {
        var optionOfTwo = Bytes.keyLimits
        optionOfTwo[38] = 2
        var newerVersion = Bytes.keyLimits
        newerVersion[1] = 1
        for bytes in [
            Data(), Data(Bytes.keyLimits.dropLast()), Bytes.keyLimits + [0], Data(Bytes.keyLimits.prefix(45)), optionOfTwo, newerVersion,
            Bytes.withdrawal, Bytes.toAddresses,
        ] {
            XCTAssertNil(AppSignTransitionReader.keyLimits(in: bytes))
        }
    }

    // MARK: - Risk

    func testWhatIsCriticalAndWhatIsHigh() {
        let master = AppSignIdentityKey(purpose: .authentication, securityLevel: .master, bounds: nil, totalBudget: nil, expiresAt: nil)
        let bounds = Wallet.ContractBounds.singleContract(id: Self.contract)
        let table: [(Wallet.ParsedStateTransitionKind, AppSignRisk.Level, String)] = [
            (adding(key(.authentication, .master)), .critical, "master"),
            (adding(key(.transfer, .critical)), .critical, "transfer"),
            (adding(key(.authentication, .critical)), .critical, "critical"),
            (adding(key(.authentication, .critical, expiresAt: 1)), .critical, "an expiry limits nothing it can do"),
            (adding(key(.authentication, .critical, bounds: bounds)), .normal, "bound"),
            (adding(key(.transfer, .critical, bounds: bounds, budget: 1)), .normal, "bound, with a budget"),
            (adding(key(.authentication, .high)), .normal, "high key"),
            (document("Transfer"), .high, "gift"), (document("UpdatePrice", amount: 5), .high, "sale"),
            (document("Create"), .normal, "create"), (document("Purchase", amount: 5), .normal, "purchase"),
            (document("Surprise"), .high, "unknown document action"),
            (token("Transfer"), .normal, "send"), (token("DirectPurchase", amount: 5), .normal, "buy"), (token("Claim"), .normal, "claim"),
            (token("Surprise"), .high, "unknown token action"),
            (.dataContractCreate(.init(contractId: Self.contract, ownerId: Self.someone, documentTypeNames: [])), .normal, "create contract"),
            (.dataContractUpdate(.init(contractId: Self.contract, ownerId: Self.someone, documentTypeNames: [])), .high, "update contract"),
            (.creditTransfer(.init(identityId: Self.someone, recipientId: Self.contract, amount: 1)), .normal, "transfer credits"),
        ] + ["Mint", "Burn", "Freeze", "Unfreeze", "DestroyFrozenFunds", "EmergencyAction", "ConfigUpdate", "SetPriceForDirectPurchase"]
            .map { (token($0), .high, $0) }
        for (kind, level, name) in table {
            let effects = effects(kind)
            XCTAssertEqual(effects.risk.level, level, name)
            if level != .normal { XCTAssertEqual(effects.authorization(topUpDuffs: 5), .pin, name) }
        }
        let off = effects(.identityUpdate(.init(identityId: Self.someone, addPublicKeys: [], disablePublicKeyIds: [0])), keys: [0: master])
        XCTAssertEqual(off.risk, AppSignRisk(reasons: [.turnsOffMasterKey]))
        XCTAssertEqual(off.risk.level, .high)
        XCTAssertEqual(effects(.other, transition: Bytes.withdrawal).risk.level, .normal)
        XCTAssertEqual(effects(.other, transition: Bytes.toAddresses).risk.level, .normal)
        // Its recipient is encrypted: the wallet cannot tell its own address.
        let shield = effects(.other, transition: Data([21, 0]) + Self.someone + Data([100]) + Data(count: 9))
        XCTAssertEqual(shield.risk, AppSignRisk(reasons: [.shieldsToUnknownAddress]))
        XCTAssertEqual(shield.spentCredits, 100)
    }

    /// A budget counts credits, not tokens, and may be set to a number that limits nothing.
    func testNeitherABudgetNorAnExpiryLimitsAKeyForEveryContract() {
        for purpose in [KeyPurpose.authentication, .transfer] {
            for budget in [1, UInt64.max] {
                let added = effects(adding(key(purpose, .critical, budget: budget, expiresAt: 1)))
                XCTAssertEqual(added.risk, AppSignRisk(reasons: [.addsUnlimitedKey]), "\(purpose), \(budget)")
                XCTAssertEqual(added.authorization(topUpDuffs: 0), .pin)
            }
        }
    }

    func testAMasterKeyIsInvolvedWhenItSignsToo() {
        let kind = adding(key(.encryption, .medium))
        XCTAssertTrue(effects(kind, signedBy: .master).involvesMasterKey)
        XCTAssertFalse(effects(kind).involvesMasterKey)
        XCTAssertTrue(effects(adding(key(.authentication, .master))).involvesMasterKey)
    }

    // MARK: - What it spends

    func testWhatARequestSpendsCountsAsAPayment() {
        let fee = effects(document("Purchase", amount: 0)).estimatedFeeCredits / 1_000
        XCTAssertEqual(effects(document("Purchase", amount: 1_500)).authorization(topUpDuffs: 0), .payment(duffs: 2 + fee), "rounded up")
        XCTAssertEqual(effects(document("Purchase", amount: 2_000)).authorization(topUpDuffs: 7), .payment(duffs: 9 + fee))
        XCTAssertEqual(effects(token("DirectPurchase", amount: 3_000)).spentCredits, 3_000)
        XCTAssertEqual(effects(token("Transfer", amount: 3_000)).spentCredits, 0, "tokens are not credits")
        XCTAssertEqual(effects(document("Create")).authorization(topUpDuffs: 0), .payment(duffs: 0))
        XCTAssertEqual(effects(.other, transition: Bytes.toAddresses).spentCredits, 100_070_000)
        XCTAssertEqual(effects(.other, transition: Data([8, 0]) + Self.someone).spentCredits, 0, "a vote")
    }

    /// The app can raise the fee to 656 times the usual one.
    func testAFeeTheAppRaisedCountsAsAPayment() {
        XCTAssertEqual(effects(document("Create")).authorization(topUpDuffs: 5), .payment(duffs: 5), "the usual fee does not")
        for feeIncrease in [1, UInt16.max] {
            let raised = effects(document("Create"), feeIncrease: feeIncrease)
            let fee = raised.estimatedFeeCredits
            XCTAssertEqual(raised.authorization(topUpDuffs: 5), .payment(duffs: fee / 1_000 + (fee % 1_000 == 0 ? 0 : 1) + 5))
        }
        XCTAssertGreaterThan(effects(document("Create"), feeIncrease: .max).estimatedFeeCredits, 13_000_000_000, "0.13 DASH")
    }

    func testAContestedNameSpendsItsVotingFund() {
        let details = "data: {\"label\": \"prefunded voting balance: 9 credits\"}\nprefunded voting balance: 20000000000 credits for index \"parentNameAndLabel\""
        XCTAssertEqual(effects(document("Create", details: details)).spentCredits, 20_000_000_000)
    }

    func testAContractThatChargesForAnActionTakesThePin() {
        XCTAssertEqual(effects(document("Create", details: "action fees: Fees { x: 1 }")).authorization(topUpDuffs: 0), .pin)
    }

    func testTheFeeGrowsWithTheRaiseAndTheKind() {
        let transfer = Wallet.ParsedStateTransitionKind.creditTransfer(.init(identityId: Self.someone, recipientId: Self.contract, amount: 1))
        let fee = effects(transfer).estimatedFeeCredits
        XCTAssertEqual(effects(transfer, feeIncrease: 100).estimatedFeeCredits, fee * 2)
        XCTAssertGreaterThanOrEqual(effects(.other, transition: Bytes.withdrawal).estimatedFeeCredits, 400_000_000)
        let contract = Wallet.ParsedDataContractTransition(contractId: Self.contract, ownerId: Self.someone, documentTypeNames: ["a", "b"])
        XCTAssertGreaterThanOrEqual(effects(.dataContractUpdate(contract)).estimatedFeeCredits, 14_000_000_000, "registered again")
    }

    func testAShieldsFeeIsTheSdksForItsActions() {
        let shield = Data([21, 0]) + Self.someone + Data([100, 4]) + Data(count: 9)
        XCTAssertEqual(AppSignTransitionReader.shieldActions(in: shield), 4)
        XCTAssertNil(AppSignTransitionReader.shieldActions(in: Bytes.withdrawal))
        XCTAssertGreaterThanOrEqual(effects(.other, transition: shield).estimatedFeeCredits, 300_000_000, "without the SDK's answer")
        var asked: [Int] = []
        let review = AppTransitionReview(
            ownerId: Self.someone, transitionHash: Data(count: 32),
            signingKey: .init(id: 1, purpose: .transfer, securityLevel: .critical, keyType: .ecdsaSecp256k1),
            summary: .init(kindName: "x", ownerId: Self.someone, isSigned: false, userFeeIncrease: 0, complete: false,
                           serialized: shield, details: "x", kind: .other))
        let effects = AppSignEffects(review, transition: shield, isMainnet: false, identityKeys: [:], shieldFee: {
            asked.append($0)
            return 900_000_000
        })
        XCTAssertEqual(asked, [4])
        XCTAssertEqual(effects.neededCredits, 900_000_100)
    }

    // MARK: - The top-up

    func testATopUpCoversTheShortfallAndPlatformsMinimum() {
        XCTAssertEqual(AppSignTopUp.netCredits(shortfall: 1, estimatedFee: 0), 50_000_000)
        XCTAssertEqual(AppSignTopUp.netCredits(shortfall: 1_000_000_000, estimatedFee: 100_000_000), 1_010_000_000)
        let net: UInt64 = 1_000_000_000
        let core = AppSignTopUp(from: .core, netCredits: net), shielded = AppSignTopUp(from: .shielded, netCredits: net)
        XCTAssertGreaterThan(core.amountDuffs * 1000, net, "the top-up's own fee comes out of it")
        XCTAssertGreaterThan(AppSignTopUp(from: .core, netCredits: 50_000_000).amountDuffs, 50_500, "the SDK's smallest lock")
        XCTAssertGreaterThan(shielded.amountDuffs, core.amountDuffs)
        XCTAssertGreaterThan(AppSignTopUp(from: .platform, netCredits: .max).amountDuffs, UInt64.max / 1001, "no overflow")
        XCTAssertEqual(core.amountDuffs % 10_000, 0, "no more digits than the estimate means")
        XCTAssertEqual([0, 1, 10_000_000, 10_000_001].map(AppSignTopUp.roundedUp), [0, 10_000_000, 10_000_000, 20_000_000])
    }
}
