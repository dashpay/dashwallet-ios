@testable import dashpay
import XCTest

/// The pure pairing of own-transfer rows: `ShieldedOwnTransferPairing.pair` over app-side value rows.
final class ShieldedOwnTransferPairingTests: XCTestCase {
    private let shielded: UInt32 = 0
    private let identity: UInt32 = 0x4000_0000
    private let otherIdentity: UInt32 = 0x4000_0001
    private let identityAddress = Data(repeating: 0x17, count: 43)
    private let strangerAddress = Data(repeating: 0x05, count: 43)

    private func cmx(_ byte: UInt8) -> Data { Data(repeating: byte, count: 32) }

    private func row(
        id: UInt8, account: UInt32, kind: ShieldedActivityItem.Kind, status: ShieldedActivityItem.Status = .confirmed,
        cmxs: [UInt8], counterparty: Data = Data(), amount: UInt64 = 1_000_000_000, fee: UInt64? = 114_140_000,
        scanDerived: Bool = false
    ) -> ShieldedPairingRow {
        ShieldedPairingRow(
            entryId: cmx(id), accountIndex: account, kind: kind,
            direction: kind == .received ? .incoming : .outgoing, status: status,
            amount: amount, fee: fee, counterparty: counterparty, noteCmxs: cmxs.map(cmx), isScanDerived: scanDerived)
    }

    private func pair(
        _ rows: [ShieldedPairingRow], active: UInt32? = 0x4000_0000, wallet: [UInt32] = [],
        owns: @escaping (UInt32, Data) -> Bool? = { _, _ in nil }
    ) -> [ShieldedPairedRow] {
        ShieldedOwnTransferPairing.pair(
            rows: rows, activeIdentityAccount: active, walletIdentityAccounts: wallet, owns: owns)
    }

    private func ids(_ rows: [ShieldedPairedRow]) -> [Data] { rows.map(\.entryId) }

    private struct OwnTransfer {
        let from: UInt32
        let to: UInt32
        let amount: UInt64
        let fee: ShieldedOwnTransferFee
        let pending: Bool
    }

    private func ownTransfer(_ row: ShieldedPairedRow?) -> OwnTransfer? {
        guard let row else { return nil }
        switch row.kind {
        case let .ownTransfer(from, to, amount, fee, pending):
            return OwnTransfer(from: from, to: to, amount: amount, fee: fee, pending: pending)
        case .sent, .received, .other:
            return nil
        }
    }

    private func isPlainSent(_ row: ShieldedPairedRow?) -> Bool {
        guard let row else { return false }
        switch row.kind {
        case .sent: return true
        case .ownTransfer, .received, .other: return false
        }
    }

    private func isPlainReceived(_ row: ShieldedPairedRow?) -> Bool {
        guard let row else { return false }
        switch row.kind {
        case .received: return true
        case .ownTransfer, .sent, .other: return false
        }
    }

    // MARK: AC-11

    func testShieldedToIdentityPairByCommitmentsBecomesOneRowAndHidesTheReceived() {
        let result = pair([
            row(id: 1, account: shielded, kind: .sent, cmxs: [1, 2], counterparty: identityAddress),
            row(id: 2, account: identity, kind: .received, cmxs: [1])
        ])
        XCTAssertEqual(ids(result), [cmx(1)])
        let transfer = ownTransfer(result.first)
        XCTAssertEqual(transfer?.from, shielded)
        XCTAssertEqual(transfer?.to, identity)
        XCTAssertEqual(transfer?.amount, 1_000_000_000)
        XCTAssertEqual(transfer?.fee, .known(114_140_000))
        XCTAssertEqual(transfer?.pending, false)
    }

    func testIdentityToShieldedPairByCommitmentsBecomesOneRowTheReverseWay() {
        let result = pair([
            row(id: 3, account: identity, kind: .sent, cmxs: [4, 3], counterparty: Data(repeating: 9, count: 43)),
            row(id: 4, account: shielded, kind: .received, cmxs: [3])
        ])
        XCTAssertEqual(ids(result), [cmx(3)])
        XCTAssertEqual(ownTransfer(result.first)?.from, identity)
        XCTAssertEqual(ownTransfer(result.first)?.to, shielded)
    }

    func testReceivedCoveringEveryNoteOfTheSentRowStillPairs() {
        let result = pair([
            row(id: 1, account: shielded, kind: .sent, cmxs: [1, 2]),
            row(id: 2, account: identity, kind: .received, cmxs: [2, 1])
        ])
        XCTAssertEqual(ids(result), [cmx(1)])
        XCTAssertNotNil(ownTransfer(result.first))
    }

    func testFeeIsKnownWhenTheRowRecordedOneEvenIfZero() {
        let result = pair([
            row(id: 1, account: shielded, kind: .sent, cmxs: [1], fee: 0),
            row(id: 2, account: identity, kind: .received, cmxs: [1])
        ])
        XCTAssertEqual(ownTransfer(result.first)?.fee, .known(0))
    }

    func testFeeIsNotKnownForARowRebuiltWithoutTheAppsOwnRecord() {
        let result = pair(
            [row(id: 1, account: shielded, kind: .sent, cmxs: [], counterparty: identityAddress, fee: nil)],
            owns: { account, address in account == 0x4000_0000 && address == self.identityAddress })
        XCTAssertEqual(ownTransfer(result.first)?.fee, .notKnown)
    }

    func testPendingMarkFollowsTheSentRowsPendingStatus() {
        let pending = pair([
            row(id: 1, account: shielded, kind: .sent, status: .pending, cmxs: [1]),
            row(id: 2, account: identity, kind: .received, cmxs: [1])
        ])
        XCTAssertEqual(ownTransfer(pending.first)?.pending, true)
        let confirmed = pair([
            row(id: 1, account: shielded, kind: .sent, status: .confirmed, cmxs: [1]),
            row(id: 2, account: identity, kind: .received, cmxs: [1])
        ])
        XCTAssertEqual(ownTransfer(confirmed.first)?.pending, false)
    }

    func testPairingByCommitmentsNeedsNoOwnershipAnswer() {
        let result = pair(
            [
                row(id: 1, account: shielded, kind: .sent, cmxs: [1], counterparty: identityAddress),
                row(id: 2, account: identity, kind: .received, cmxs: [1])
            ],
            owns: { _, _ in
                XCTFail("ownership asked although the received side pairs by commitments")
                return nil
            })
        XCTAssertNotNil(ownTransfer(result.first))
    }

    func testRowOrderIsKeptAndOnlyThePairedReceivedIsHidden() {
        let result = pair([
            row(id: 9, account: shielded, kind: .received, cmxs: [9]),
            row(id: 1, account: shielded, kind: .sent, cmxs: [1, 2]),
            row(id: 2, account: identity, kind: .received, cmxs: [1]),
            row(id: 5, account: shielded, kind: .sent, cmxs: [5], counterparty: strangerAddress)
        ])
        XCTAssertEqual(ids(result), [cmx(9), cmx(1), cmx(5)])
        XCTAssertTrue(isPlainReceived(result[0]))
        XCTAssertNotNil(ownTransfer(result[1]))
        XCTAssertTrue(isPlainSent(result[2]))
    }

    // MARK: AC-12

    func testSomeoneElsesPaymentToTheIdentityIsReceivedAndNeverMerged() {
        let result = pair([
            row(id: 1, account: shielded, kind: .sent, cmxs: [1, 2], counterparty: identityAddress),
            row(id: 2, account: identity, kind: .received, cmxs: [8])
        ])
        XCTAssertEqual(result.count, 2)
        XCTAssertTrue(isPlainSent(result.first { $0.entryId == cmx(1) }))
        XCTAssertTrue(isPlainReceived(result.first { $0.entryId == cmx(2) }))
    }

    func testAReceivedRowAloneIsReceived() {
        let result = pair([row(id: 2, account: identity, kind: .received, cmxs: [8])])
        XCTAssertEqual(result.count, 1)
        XCTAssertTrue(isPlainReceived(result.first))
    }

    func testReceivedCoveredOnlyPartlyBySentNotesIsNotPaired() {
        let result = pair([
            row(id: 1, account: shielded, kind: .sent, cmxs: [1, 2]),
            row(id: 2, account: identity, kind: .received, cmxs: [1, 8])
        ])
        XCTAssertEqual(result.count, 2)
        XCTAssertTrue(isPlainSent(result.first { $0.entryId == cmx(1) }))
        XCTAssertTrue(isPlainReceived(result.first { $0.entryId == cmx(2) }))
    }

    func testReceivedWithoutNotesIsNotPaired() {
        let result = pair([
            row(id: 1, account: shielded, kind: .sent, cmxs: [1, 2]),
            row(id: 2, account: identity, kind: .received, cmxs: [])
        ])
        XCTAssertEqual(result.count, 2)
        XCTAssertTrue(isPlainReceived(result.first { $0.entryId == cmx(2) }))
    }

    func testReceivedOfTheSameAccountAsTheSentRowIsNotPaired() {
        let result = pair([
            row(id: 1, account: shielded, kind: .sent, cmxs: [1, 2]),
            row(id: 3, account: shielded, kind: .received, cmxs: [1])
        ])
        XCTAssertEqual(result.count, 2)
        XCTAssertTrue(isPlainSent(result.first { $0.entryId == cmx(1) }))
        XCTAssertTrue(isPlainReceived(result.first { $0.entryId == cmx(3) }))
    }

    func testReceivedOfANonActiveIdentityWithoutAMatchStaysReceived() {
        let result = pair([row(id: 2, account: otherIdentity, kind: .received, cmxs: [8])])
        XCTAssertEqual(result.count, 1)
        XCTAssertTrue(isPlainReceived(result.first))
    }

    func testPairingByCommitmentsSurvivesAChangeOfTheActiveIdentity() {
        let rows = [
            row(id: 1, account: shielded, kind: .sent, cmxs: [1, 2]),
            row(id: 2, account: identity, kind: .received, cmxs: [1])
        ]
        for active in [otherIdentity, nil] as [UInt32?] {
            let result = pair(rows, active: active)
            XCTAssertEqual(ids(result), [cmx(1)])
            XCTAssertEqual(ownTransfer(result.first)?.to, identity)
        }
    }

    // MARK: AC-13

    func testRecipientOfTheActiveIdentityMakesARebuiltSentRowAnOwnTransfer() {
        var asked: [UInt32] = []
        let result = pair(
            [row(id: 1, account: shielded, kind: .sent, cmxs: [], counterparty: identityAddress)],
            owns: { account, address in
                asked.append(account)
                return account == 0x4000_0000 && address == self.identityAddress
            })
        XCTAssertEqual(ids(result), [cmx(1)])
        XCTAssertEqual(ownTransfer(result.first)?.from, shielded)
        XCTAssertEqual(ownTransfer(result.first)?.to, identity)
        XCTAssertEqual(asked, [identity], "only the active identity's account is asked")
    }

    func testAnOwnershipErrorLeavesAPlainSentRow() {
        let result = pair(
            [row(id: 1, account: shielded, kind: .sent, cmxs: [], counterparty: identityAddress)],
            owns: { _, _ in nil })
        XCTAssertEqual(result.count, 1)
        XCTAssertTrue(isPlainSent(result.first))
    }

    func testARecipientThatIsNotOwnedLeavesAPlainSentRow() {
        let result = pair(
            [row(id: 1, account: shielded, kind: .sent, cmxs: [], counterparty: strangerAddress)],
            owns: { _, _ in false })
        XCTAssertTrue(isPlainSent(result.first))
    }

    // AC-13: a transfer to any identity of the wallet is an own transfer, the main one or not.
    func testRecipientOfAnotherIdentityOfTheWalletIsAnOwnTransferToIt() {
        let result = pair(
            [row(id: 1, account: shielded, kind: .sent, cmxs: [], counterparty: identityAddress)],
            wallet: [identity, otherIdentity],
            owns: { account, _ in account == self.otherIdentity })
        XCTAssertEqual(ownTransfer(result.first)?.from, shielded)
        XCTAssertEqual(ownTransfer(result.first)?.to, otherIdentity)
    }

    func testWithNoActiveIdentityAndNoIdentityAccountInTheReadOrWalletOwnershipIsNotAsked() {
        let result = pair(
            [row(id: 1, account: shielded, kind: .sent, cmxs: [], counterparty: identityAddress)],
            active: nil,
            owns: { _, _ in
                XCTFail("ownership asked with no active identity")
                return true
            })
        XCTAssertTrue(isPlainSent(result.first))
    }

    // A row merged by the ownership answer stays merged after Set as Main Identity, while its received half
    // is not scanned yet (a pending transfer, the first one to that identity: no row of its account in the read).
    func testPairedOnlyByOwnershipStaysMergedWhenTheActiveIdentityChanges() {
        let sent = row(id: 1, account: shielded, kind: .sent, status: .pending, cmxs: [], counterparty: identityAddress)
        let owns: (UInt32, Data) -> Bool? = { account, _ in account == self.identity }
        let before = pair([sent], active: identity, wallet: [identity, otherIdentity], owns: owns)
        XCTAssertEqual(ownTransfer(before.first)?.to, identity)
        let after = pair([sent], active: otherIdentity, wallet: [identity, otherIdentity], owns: owns)
        XCTAssertEqual(ownTransfer(after.first)?.to, identity)
        XCTAssertEqual(ownTransfer(after.first)?.pending, true)
    }

    func testRecipientInShieldedMakesARebuiltSentRowOfTheActiveIdentityAnOwnTransferTheReverseWay() {
        // AC-13: the other side may be Shielded; before account 0 has scanned the note,
        // the identity's Sent row is checked against account 0.
        let shieldedAddress = Data(repeating: 0x21, count: 43)
        var asked: [UInt32] = []
        let result = pair(
            [row(id: 1, account: identity, kind: .sent, cmxs: [], counterparty: shieldedAddress)],
            owns: { account, address in
                asked.append(account)
                return account == 0 && address == shieldedAddress
            })
        XCTAssertEqual(ownTransfer(result.first)?.from, identity)
        XCTAssertEqual(ownTransfer(result.first)?.to, shielded)
        XCTAssertEqual(asked, [shielded], "only Shielded is asked for the identity's Sent row")
    }

    func testASentRowOfAnotherIdentityOfTheWalletToShieldedIsAnOwnTransfer() {
        var asked: [UInt32] = []
        let result = pair(
            [row(id: 1, account: otherIdentity, kind: .sent, cmxs: [], counterparty: identityAddress)],
            owns: { account, _ in
                asked.append(account)
                return account == self.shielded
            })
        XCTAssertEqual(asked, [shielded], "only Shielded is asked for an identity account's Sent row")
        XCTAssertEqual(ownTransfer(result.first)?.from, otherIdentity)
        XCTAssertEqual(ownTransfer(result.first)?.to, shielded)
    }

    // MARK: Row status

    // AC-10 (owner, 2026-12-20): an outcome not known, recovery stopped included, is pending.
    func testAnUnknownStatusIsPendingAndStaysVisible() {
        let result = pair([
            row(id: 1, account: shielded, kind: .sent, status: .unknown, cmxs: [1]),
            row(id: 2, account: identity, kind: .received, cmxs: [1])
        ])
        XCTAssertEqual(ids(result), [cmx(1)])
        XCTAssertEqual(ownTransfer(result.first)?.pending, true)
    }

    // MARK: Ownership questions, asked all at once

    private typealias Question = ShieldedOwnTransferPairing.OwnershipQuestion

    func testOwnershipQuestionsOfUnpairedSentRowsAreAskedOnceAndShieldedsRowsAskEveryIdentityAccountOfTheRead() {
        let rows = [
            row(id: 1, account: shielded, kind: .sent, cmxs: [1], counterparty: identityAddress),
            row(id: 2, account: identity, kind: .received, cmxs: [1]),
            row(id: 3, account: shielded, kind: .sent, cmxs: [3], counterparty: strangerAddress),
            row(id: 4, account: shielded, kind: .sent, cmxs: [4], counterparty: strangerAddress),
            row(id: 5, account: identity, kind: .sent, status: .failed, cmxs: [5], counterparty: identityAddress),
            row(id: 6, account: otherIdentity, kind: .sent, cmxs: [6], counterparty: identityAddress),
        ]
        let walletIdentity: UInt32 = 0x4000_0002
        let questions = ShieldedOwnTransferPairing.ownershipQuestions(
            rows: rows, activeIdentityAccount: identity, walletIdentityAccounts: [walletIdentity])
        XCTAssertEqual(questions, [
            Question(account: identity, address: strangerAddress),
            Question(account: otherIdentity, address: strangerAddress),
            Question(account: walletIdentity, address: strangerAddress),
            Question(account: shielded, address: identityAddress),
        ], "the paired row 1 asks nothing; rows 3 and 4 ask each identity account once; rows 5 and 6 ask Shielded")
        XCTAssertEqual(
            ShieldedOwnTransferPairing.ownershipQuestions(rows: rows, activeIdentityAccount: nil),
            [
                Question(account: identity, address: strangerAddress),
                Question(account: otherIdentity, address: strangerAddress),
                Question(account: shielded, address: identityAddress),
            ],
            "with no active identity the identity accounts of the read are still asked")
    }

    func testPairAsksOnlyTheQuestionsOwnershipQuestionsListed() {
        let rows = [
            row(id: 1, account: shielded, kind: .sent, cmxs: [1], counterparty: identityAddress),
            row(id: 2, account: identity, kind: .received, cmxs: [1]),
            row(id: 3, account: shielded, kind: .sent, cmxs: [3], counterparty: strangerAddress),
            row(id: 5, account: identity, kind: .sent, status: .failed, cmxs: [5], counterparty: identityAddress),
        ]
        var asked: [Question] = []
        _ = pair(rows, owns: { account, address in
            asked.append(Question(account: account, address: address))
            return nil
        })
        let listed = ShieldedOwnTransferPairing.ownershipQuestions(rows: rows, activeIdentityAccount: identity)
        XCTAssertEqual(Set(asked), Set(listed))
    }

    // MARK: AC-16

    func testAFailedWithdrawalIsPassedThroughUnchanged() {
        let result = pair([row(id: 1, account: shielded, kind: .withdrawal, status: .failed, cmxs: [])])
        XCTAssertEqual(result, [ShieldedPairedRow(entryId: cmx(1), accountIndex: shielded, kind: .other(.withdrawal))])
    }

    func testFailedSentRowIsLeftOutEntirely() {
        let failed = row(
            id: 1, account: shielded, kind: .sent, status: .failed, cmxs: [1], counterparty: identityAddress)
        let result = pair([failed], owns: { _, _ in true })
        XCTAssertTrue(result.isEmpty)
    }

    func testFailedSentRowDoesNotHideAReceivedRow() {
        let result = pair([
            row(id: 1, account: shielded, kind: .sent, status: .failed, cmxs: [1, 2]),
            row(id: 2, account: identity, kind: .received, cmxs: [1])
        ])
        XCTAssertEqual(ids(result), [cmx(1), cmx(2)], "a failed payment nobody owns stays listed, as today")
        XCTAssertEqual(result.first?.kind, .sent)
        XCTAssertTrue(isPlainReceived(result.last))
    }

    func testAFailedSentRowToSomeoneElseIsListedAsAPlainSentRow() {
        let failed = row(
            id: 1, account: shielded, kind: .sent, status: .failed, cmxs: [1], counterparty: identityAddress)
        let result = pair([failed], owns: { _, _ in false })
        XCTAssertEqual(result, [ShieldedPairedRow(entryId: cmx(1), accountIndex: shielded, kind: .sent)])
    }

    func testFailedSentRowDoesNotPairWhileAConfirmedOneDoes() {
        let result = pair([
            row(id: 1, account: shielded, kind: .sent, status: .failed, cmxs: [1]),
            row(id: 5, account: shielded, kind: .sent, cmxs: [1, 2]),
            row(id: 2, account: identity, kind: .received, cmxs: [1])
        ])
        XCTAssertEqual(ids(result), [cmx(1), cmx(5)])
        XCTAssertEqual(result.first?.kind, .sent)
        XCTAssertNotNil(ownTransfer(result.last))
    }

    // MARK: A Sent row that also paid someone else (the SDK folds one sync chunk's payments into one row)

    func testASentRowThatPaidMoreThanTheReceivedRowIsNotAnOwnTransfer() {
        let sent = row(id: 1, account: shielded, kind: .sent, cmxs: [1, 2, 3], counterparty: strangerAddress,
                       amount: 3_000_000_000, scanDerived: true)
        let received = row(id: 2, account: identity, kind: .received, cmxs: [1], amount: 1_000_000_000, scanDerived: true)
        let result = pair([sent, received], owns: { _, _ in true })
        XCTAssertTrue(isPlainSent(result.first { $0.entryId == cmx(1) }), "the external payment stays Sent")
        XCTAssertTrue(isPlainReceived(result.first { $0.entryId == cmx(2) }), "the own leg stays listed")
    }

    func testTwoOwnTransfersASyncFoldedIntoOneSentRowPairWithBothReceivedRows() {
        let sent = row(id: 1, account: shielded, kind: .sent, cmxs: [1, 2, 3], counterparty: identityAddress,
                       amount: 3_000_000_000, scanDerived: true)
        let first = row(id: 2, account: identity, kind: .received, cmxs: [1], amount: 1_000_000_000, scanDerived: true)
        let second = row(id: 3, account: identity, kind: .received, cmxs: [2], amount: 2_000_000_000, scanDerived: true)
        let result = pair([sent, first, second])
        XCTAssertEqual(result.count, 1, "both received rows fold into the one own transfer")
        XCTAssertEqual(ownTransfer(result.first)?.amount, 3_000_000_000)
    }

    func testASentRowFoldedOverTwoIdentitiesIsNotOneOwnTransfer() {
        let sent = row(id: 1, account: shielded, kind: .sent, cmxs: [1, 2], counterparty: identityAddress,
                       amount: 3_000_000_000, scanDerived: true)
        let first = row(id: 2, account: identity, kind: .received, cmxs: [1], amount: 1_000_000_000, scanDerived: true)
        let second = row(id: 3, account: otherIdentity, kind: .received, cmxs: [2], amount: 2_000_000_000,
                         scanDerived: true)
        let result = pair([sent, first, second])
        XCTAssertEqual(result.count, 3, "one row cannot name two destinations: all stay listed")
        XCTAssertTrue(isPlainSent(result.first { $0.entryId == cmx(1) }))
    }

    func testARebuiltSentRowWithAnOwnedFirstRecipientIsNotAnOwnTransferByOwnershipAlone() {
        let sent = row(id: 1, account: shielded, kind: .sent, cmxs: [1, 2], counterparty: identityAddress,
                       amount: 3_000_000_000, scanDerived: true)
        let result = pair([sent], owns: { _, _ in true })
        XCTAssertTrue(isPlainSent(result.first))
        XCTAssertTrue(ShieldedOwnTransferPairing.ownershipQuestions(
            rows: [sent], activeIdentityAccount: identity).isEmpty, "nothing is asked for a rebuilt row")
    }

    func testARecordedSentRowStillPairsByOwnership() {
        let sent = row(id: 1, account: shielded, kind: .sent, cmxs: [1], counterparty: identityAddress)
        let result = pair([sent], owns: { account, address in account == self.identity && address == self.identityAddress })
        XCTAssertEqual(ownTransfer(result.first)?.to, identity)
    }

    func testAReceivedRowWithTheSentRowsWholeAmountPairs() {
        let sent = row(id: 1, account: shielded, kind: .sent, cmxs: [1, 2], counterparty: identityAddress,
                       amount: 1_000_000_000, scanDerived: true)
        let received = row(id: 2, account: identity, kind: .received, cmxs: [1], amount: 1_000_000_000, scanDerived: true)
        let result = pair([sent, received])
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(ownTransfer(result.first)?.amount, 1_000_000_000)
    }

    // MARK: Rows of different accounts sharing an entry id

    func testOnlyTheReceivedRowThatPairedIsHidden() {
        // One entry id on two identity accounts: only the identity account's row whose notes the Sent row holds pairs.
        let sent = row(id: 1, account: shielded, kind: .sent, cmxs: [1, 2], counterparty: identityAddress)
        let paired = row(id: 9, account: identity, kind: .received, cmxs: [1])
        let unrelated = row(id: 9, account: otherIdentity, kind: .received, cmxs: [7])
        let result = pair([sent, paired, unrelated])
        XCTAssertEqual(ownTransfer(result.first { $0.entryId == cmx(1) })?.to, identity)
        XCTAssertTrue(result.contains { $0.entryId == cmx(9) && $0.accountIndex == otherIdentity && isPlainReceived($0) },
                      "the unrelated payment stays in History")
        XCTAssertFalse(result.contains { $0.entryId == cmx(9) && $0.accountIndex == identity })
    }

    func testAPairOnOneAccountIsNotAppliedToAnotherAccountsSentRow() {
        // Two Sent rows share an entry id: only the one holding the received notes is an own transfer.
        let sentShielded = row(id: 1, account: shielded, kind: .sent, cmxs: [1, 2], counterparty: identityAddress)
        let sentIdentity = row(id: 1, account: otherIdentity, kind: .sent, cmxs: [5], counterparty: strangerAddress)
        let received = row(id: 2, account: identity, kind: .received, cmxs: [1])
        let result = pair([sentShielded, sentIdentity, received])
        XCTAssertEqual(ownTransfer(result.first { $0.accountIndex == shielded })?.to, identity)
        XCTAssertTrue(isPlainSent(result.first { $0.accountIndex == otherIdentity }))
    }
}
