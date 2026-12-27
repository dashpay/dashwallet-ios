@testable import dashpay
import SwiftDashSDK
import SwiftData
import XCTest

#if targetEnvironment(simulator)
/// The per-scope ownership cache and History's read of shielded rows: rows of the SDK's real schema
/// are projected, paired by `ShieldedOwnTransferPairing`, and ownership answers come from the cache.
@MainActor
final class ShieldedAddressOwnershipTests: XCTestCase {
    private let shielded: UInt32 = 0
    private let identity: UInt32 = 0x4000_0000
    private let otherIdentity: UInt32 = 0x4000_0001
    private let walletId = Data(repeating: 0x71, count: 32)
    private let addressA = Data(repeating: 0x17, count: 43)
    private let addressB = Data(repeating: 0x05, count: 43)
    private let manager = NSObject()
    private let otherManager = NSObject()

    /// The open wallet: no identity in it, ownership needs none.
    private func scope(
        wallet: UInt8 = 0x71, network: String = "testnet", manager: NSObject? = nil
    ) -> ShieldedOwnershipScope {
        ShieldedOwnershipScope(
            walletId: Data(repeating: wallet, count: 32), network: network,
            managerInstance: ObjectIdentifier(manager ?? self.manager))
    }

    private struct Call: Equatable {
        let scope: ShieldedOwnershipScope
        let account: UInt32
        let address: Data
    }

    private final class FakeSDK: ShieldedAddressOwnershipSDKCalling {
        var calls: [Call] = []
        var answer: (UInt32, Data) throws -> Bool? = { _, _ in false }

        func isOwn(scope: ShieldedOwnershipScope, account: UInt32, address: Data) throws -> Bool? {
            calls.append(Call(scope: scope, account: account, address: address))
            return try answer(account, address)
        }
    }

    private struct Boom: Error {}

    private func assertOwns(_ got: Bool?, _ expected: Bool?, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(got, expected, file: file, line: line)
    }

    /// The production read: one question through `answer(_:)`.
    private func owns(_ cache: ShieldedAddressOwnership, account: UInt32, address: Data) -> Bool? {
        let question = ShieldedOwnTransferPairing.OwnershipQuestion(account: account, address: address)
        return cache.answer([question])[question]
    }

    // MARK: - Cache and its failed-query log line

    func testAnswerIsAskedOncePerAddressAndAccountInAScope() {
        let sdk = FakeSDK()
        sdk.answer = { _, _ in true }
        let cache = ShieldedAddressOwnership(sdk: sdk)
        cache.setScope(scope())
        assertOwns(owns(cache, account: identity, address: addressA), true)
        assertOwns(owns(cache, account: identity, address: addressA), true)
        XCTAssertEqual(sdk.calls.count, 1)
        XCTAssertEqual(sdk.calls.first, Call(scope: scope(), account: identity, address: addressA))
    }

    func testNoIsCachedToo() {
        let sdk = FakeSDK()
        let cache = ShieldedAddressOwnership(sdk: sdk)
        cache.setScope(scope())
        assertOwns(owns(cache, account: identity, address: addressA), false)
        assertOwns(owns(cache, account: identity, address: addressA), false)
        XCTAssertEqual(sdk.calls.count, 1)
    }

    func testAccountAndAddressAreSeparateKeys() {
        let sdk = FakeSDK()
        let cache = ShieldedAddressOwnership(sdk: sdk)
        cache.setScope(scope())
        _ = owns(cache, account: identity, address: addressA)
        _ = owns(cache, account: shielded, address: addressA)
        _ = owns(cache, account: identity, address: addressB)
        XCTAssertEqual(sdk.calls.count, 3)
    }

    func testAnErrorIsNotAskedAgainBeforeAnEventThatCanAnswerIt() {
        let sdk = FakeSDK()
        sdk.answer = { _, _ in throw Boom() }
        let cache = ShieldedAddressOwnership(sdk: sdk)
        cache.setScope(scope())
        XCTAssertNil(owns(cache, account: identity, address: addressA))
        sdk.answer = { _, _ in true }
        XCTAssertNil(owns(cache, account: identity, address: addressA), "a rebuild asks nothing")
        XCTAssertNil(owns(cache, account: identity, address: addressB), "nor any other question")
        XCTAssertEqual(sdk.calls.count, 1)
        cache.askAgain()
        assertOwns(owns(cache, account: identity, address: addressA), true)
        XCTAssertEqual(sdk.calls.count, 2)
    }

    func testAnUnknownAnswerIsNotAskedAgainBeforeAnEventThatCanAnswerIt() {
        let sdk = FakeSDK()
        sdk.answer = { _, _ in nil }
        let cache = ShieldedAddressOwnership(sdk: sdk)
        cache.setScope(scope())
        XCTAssertNil(owns(cache, account: identity, address: addressA))
        sdk.answer = { _, _ in true }
        XCTAssertNil(owns(cache, account: identity, address: addressA))
        XCTAssertEqual(sdk.calls.count, 1)
        cache.askAgain()
        assertOwns(owns(cache, account: identity, address: addressA), true)
    }

    // «Unknown» means the SDK has not bound the account; its other addresses are not asked while it holds.
    func testAnAccountThatAnswersUnknownIsAskedOnceForAllItsAddresses() {
        let sdk = FakeSDK()
        sdk.answer = { account, _ in account == self.identity ? nil : false }
        let cache = ShieldedAddressOwnership(sdk: sdk)
        cache.setScope(scope())
        let questions = [addressA, addressB].flatMap { address in
            [identity, otherIdentity].map {
                ShieldedOwnTransferPairing.OwnershipQuestion(account: $0, address: address)
            }
        }
        let first = cache.answer(questions)
        XCTAssertEqual(sdk.calls.filter { $0.account == identity }.count, 1, "the unbound account is asked once")
        XCTAssertEqual(sdk.calls.filter { $0.account == otherIdentity }.count, 2, "a bound account answers each")
        XCTAssertEqual(first.count, 2)
        _ = cache.answer(questions)
        XCTAssertEqual(sdk.calls.filter { $0.account == identity }.count, 1, "not asked again while it holds")

        cache.askAgain()
        sdk.answer = { _, _ in false }
        _ = cache.answer(questions)
        XCTAssertEqual(sdk.calls.filter { $0.account == identity }.count, 3, "after an event each address is asked")
    }

    // A failed query names its source the way every Identity Shielded line does, and the error's type and
    // case, never Platform's text.
    func testAFailedQueryLogsTheAccountKindAndTheErrorCase() {
        let sdk = FakeSDK()
        sdk.answer = { _, _ in throw PlatformWalletError.invalidHandle("raw platform text") }
        let cache = ShieldedAddressOwnership(sdk: sdk)
        cache.setScope(scope())
        let capture = CapturingLogger(marker: "ownership query failed")
        DDLog.add(capture, with: .all)
        _ = owns(cache, account: identity, address: addressA)
        cache.askAgain()  // the same failure again logs nothing more
        _ = owns(cache, account: 0, address: addressA)
        DDLog.flushLog()
        DDLog.remove(capture)
        XCTAssertEqual(capture.texts.count, 1, "\(capture.texts)")
        let line = capture.texts.first ?? ""
        XCTAssertTrue(line.contains("\(IdentityShieldedLog.source(identity)) "), line)
        XCTAssertTrue(line.contains("invalidHandle"), line)
        XCTAssertFalse(line.contains("raw platform text"), line)
    }

    func testAReplacedOrMissingManagerIsLoggedAsSkippedNotFailed() {
        let sdk = FakeSDK()
        sdk.answer = { _, _ in throw SwiftDashSDKIdentityShieldedCalls.CallError.managerChanged }
        let cache = ShieldedAddressOwnership(sdk: sdk)
        cache.setScope(scope())
        let capture = CapturingLogger(marker: "ownership query")
        DDLog.add(capture, with: .all)
        _ = owns(cache, account: identity, address: addressA)
        sdk.answer = { _, _ in throw SwiftDashSDKIdentityShieldedCalls.CallError.noManager }
        cache.askAgain()
        _ = owns(cache, account: identity, address: addressA)
        DDLog.flushLog()
        DDLog.remove(capture)
        XCTAssertEqual(capture.texts.filter { $0.contains("skipped") }.count, 2, "\(capture.texts)")
        XCTAssertTrue(capture.texts.contains { $0.contains("reason=manager changed") }, "\(capture.texts)")
        XCTAssertTrue(capture.texts.contains { $0.contains("reason=no manager") }, "\(capture.texts)")
        XCTAssertFalse(capture.texts.contains { $0.contains("failed") }, "\(capture.texts)")
    }

    func testAKnownAnswerOutlivesAnEvent() {
        let sdk = FakeSDK()
        sdk.answer = { _, _ in true }
        let cache = ShieldedAddressOwnership(sdk: sdk)
        cache.setScope(scope())
        _ = owns(cache, account: identity, address: addressA)
        cache.askAgain()
        XCTAssertFalse(cache.recheck(liveScope: { _ in self.scope() }), "nothing held: a pass asks nothing")
        assertOwns(owns(cache, account: identity, address: addressA), true)
        XCTAssertEqual(sdk.calls.count, 1)
    }

    // A sync pass answers nothing by itself: it rechecks one question per hold and asks History to read again
    // only when a hold ended.
    func testAPassRechecksOnlyTheHeldQuestionsAndReportsWhenAHoldEnds() {
        let sdk = FakeSDK()
        sdk.answer = { _, _ in nil }
        let cache = ShieldedAddressOwnership(sdk: sdk)
        cache.setScope(scope())
        _ = cache.answer([Question(account: identity, address: addressA),
                          Question(account: identity, address: addressB)])
        XCTAssertEqual(sdk.calls.count, 1)
        for _ in 0..<10 {
            XCTAssertFalse(cache.recheck(liveScope: { _ in self.scope() }), "still unbound: History is not read again")
        }
        XCTAssertEqual(sdk.calls.count, 11, "one call per pass for the held account")
        sdk.answer = { _, _ in true }
        XCTAssertTrue(cache.recheck(liveScope: { _ in self.scope() }), "the account answers: History reads again")
        XCTAssertFalse(cache.hasUnanswered)
        XCTAssertFalse(cache.recheck(liveScope: { _ in self.scope() }))
        XCTAssertEqual(sdk.calls.count, 12, "nothing held: no call")
        assertOwns(owns(cache, account: identity, address: addressA), true)
    }

    func testAPersistentFailureLogsOncePerReasonAndItsEndLogsOnce() {
        let sdk = FakeSDK()
        sdk.answer = { _, _ in throw Boom() }
        let cache = ShieldedAddressOwnership(sdk: sdk)
        cache.setScope(scope())
        let capture = CapturingLogger(marker: "IDENTITY-SHIELDED ownership")
        DDLog.add(capture, with: .all)
        _ = owns(cache, account: identity, address: addressA)
        for _ in 0..<10 { XCTAssertFalse(cache.recheck(liveScope: { _ in self.scope() })) }
        sdk.answer = { _, _ in throw PlatformWalletError.invalidHandle("raw") }
        XCTAssertFalse(cache.recheck(liveScope: { _ in self.scope() }))
        sdk.answer = { _, _ in true }
        XCTAssertTrue(cache.recheck(liveScope: { _ in self.scope() }))
        DDLog.flushLog()
        DDLog.remove(capture)
        let failed = capture.texts.filter { $0.contains("query failed") }
        XCTAssertEqual(failed.count, 2, "one per reason: \(capture.texts)")
        XCTAssertEqual(capture.texts.filter { $0.contains("answered again") }.count, 1, "\(capture.texts)")
    }

    func testAPassWithAnotherLiveManagerDropsTheHeldCacheAndReadsAgain() {
        let sdk = FakeSDK()
        sdk.answer = { _, _ in throw SwiftDashSDKIdentityShieldedCalls.CallError.managerChanged }
        let cache = ShieldedAddressOwnership(sdk: sdk)
        cache.setScope(scope())
        _ = owns(cache, account: identity, address: addressA)
        let replaced = NSObject()
        let live = ShieldedOwnershipScope(walletId: walletId, network: "testnet",
                                          managerInstance: ObjectIdentifier(replaced))
        XCTAssertTrue(cache.recheck(liveScope: { _ in live }))
        XCTAssertFalse(cache.hasUnanswered)
        sdk.answer = { _, _ in true }
        XCTAssertEqual(cache.answer([Question(account: identity, address: addressA)], scope: live).count, 1)
        XCTAssertEqual(sdk.calls.last?.scope, live, "asked on the new manager")
    }

    func testANonAnswerIsNeverCachedAsNotOwn() {
        let sdk = FakeSDK()
        sdk.answer = { _, _ in nil }
        let cache = ShieldedAddressOwnership(sdk: sdk)
        cache.setScope(scope())
        XCTAssertNil(owns(cache, account: identity, address: addressA))
        sdk.answer = { _, _ in throw Boom() }
        cache.askAgain()
        XCTAssertNil(owns(cache, account: identity, address: addressA))
        sdk.answer = { _, _ in true }
        cache.askAgain()
        assertOwns(owns(cache, account: identity, address: addressA), true)
    }

    // An unbound account holds only its own questions; a bound account of the same read is still asked.
    func testAnUnboundAccountHoldsOnlyItsOwnQuestions() {
        let sdk = FakeSDK()
        sdk.answer = { account, _ in account == self.identity ? nil : true }
        let cache = ShieldedAddressOwnership(sdk: sdk)
        cache.setScope(scope())
        _ = owns(cache, account: identity, address: addressA)
        let answers = cache.answer([Question(account: identity, address: addressB),
                                    Question(account: otherIdentity, address: addressB)])
        XCTAssertEqual(answers, [Question(account: otherIdentity, address: addressB): true])
        XCTAssertEqual(sdk.calls.filter { $0.account == identity }.count, 1)
    }

    func testAScopeChangeAsksAFailedQuestionAgain() {
        let sdk = FakeSDK()
        sdk.answer = { _, _ in throw Boom() }
        let cache = ShieldedAddressOwnership(sdk: sdk)
        cache.setScope(scope())
        _ = owns(cache, account: identity, address: addressA)
        sdk.answer = { _, _ in true }
        cache.setScope(scope(manager: otherManager))
        assertOwns(owns(cache, account: identity, address: addressA), true)
    }

    func testScopeChangeDropsTheCache() {
        let changed = [
            scope(wallet: 0x72), scope(network: "mainnet"), scope(manager: otherManager),
        ]
        for next in changed {
            let sdk = FakeSDK()
            let cache = ShieldedAddressOwnership(sdk: sdk)
            cache.setScope(scope())
            _ = owns(cache, account: identity, address: addressA)
            cache.setScope(next)
            _ = owns(cache, account: identity, address: addressA)
            XCTAssertEqual(sdk.calls.map(\.scope), [scope(), next])
        }
    }

    func testSettingTheSameScopeKeepsTheCache() {
        let sdk = FakeSDK()
        let cache = ShieldedAddressOwnership(sdk: sdk)
        cache.setScope(scope())
        _ = owns(cache, account: identity, address: addressA)
        cache.setScope(scope())
        _ = owns(cache, account: identity, address: addressA)
        XCTAssertEqual(sdk.calls.count, 1)
    }

    func testScopeLostAndRestoredAsksAgain() {
        let sdk = FakeSDK()
        let cache = ShieldedAddressOwnership(sdk: sdk)
        cache.setScope(scope())
        _ = owns(cache, account: identity, address: addressA)
        cache.setScope(nil)
        cache.setScope(scope())
        _ = owns(cache, account: identity, address: addressA)
        XCTAssertEqual(sdk.calls.count, 2)
    }

    func testNoScopeMeansNoSDKCall() {
        let sdk = FakeSDK()
        sdk.answer = { _, _ in true }
        let cache = ShieldedAddressOwnership(sdk: sdk)
        XCTAssertNil(owns(cache, account: identity, address: addressA))
        cache.setScope(scope())
        cache.setScope(nil)
        XCTAssertNil(owns(cache, account: identity, address: addressA))
        XCTAssertEqual(sdk.calls.count, 0)
    }

    func testEmptyCounterpartyIsNeverQueried() {
        let sdk = FakeSDK()
        sdk.answer = { _, _ in true }
        let cache = ShieldedAddressOwnership(sdk: sdk)
        cache.setScope(scope())
        let answer = owns(cache, account: identity, address: Data())
        XCTAssertTrue(answer == nil || answer == .some(false))
        XCTAssertEqual(sdk.calls.count, 0)
    }

    // MARK: - A read's questions answered at once

    private typealias Question = ShieldedOwnTransferPairing.OwnershipQuestion

    func testAReadsQuestionsAreAnsweredInOneCallEachAskedOnceAndCached() {
        let sdk = FakeSDK()
        sdk.answer = { account, _ in account == self.identity }
        let cache = ShieldedAddressOwnership(sdk: sdk)
        cache.setScope(scope())
        let questions = [Question(account: identity, address: addressA), Question(account: shielded, address: addressB)]
        XCTAssertEqual(cache.answer(questions), [questions[0]: true, questions[1]: false])
        XCTAssertEqual(cache.answer(questions), [questions[0]: true, questions[1]: false])
        XCTAssertEqual(sdk.calls.count, 2, "each question reaches the SDK once")
    }

    func testAfterAnSDKErrorTheRestOfTheReadIsNotAsked() {
        let sdk = FakeSDK()
        sdk.answer = { _, _ in throw Boom() }
        let cache = ShieldedAddressOwnership(sdk: sdk)
        cache.setScope(scope())
        let questions = [Question(account: identity, address: addressA), Question(account: identity, address: addressB)]
        XCTAssertEqual(cache.answer(questions), [:])
        XCTAssertEqual(sdk.calls.count, 1, "one failing read costs one call")
        _ = cache.answer(questions)
        XCTAssertEqual(sdk.calls.count, 1, "and its rebuilds none")
        cache.askAgain()
        _ = cache.answer(questions)
        XCTAssertEqual(sdk.calls.count, 2, "after an event it is asked again")
    }

    func testWithoutAScopeAReadAsksNothing() {
        let sdk = FakeSDK()
        let cache = ShieldedAddressOwnership(sdk: sdk)
        XCTAssertEqual(cache.answer([Question(account: identity, address: addressA)]), [:])
        XCTAssertEqual(sdk.calls.count, 0)
    }

    // MARK: - History read over the real row schema

    private func cmx(_ byte: UInt8) -> Data { Data(repeating: byte, count: 32) }

    private func insert(
        _ context: ModelContext, wallet: Data? = nil, id: UInt8, account: UInt32, kind: ShieldedActivityItem.Kind,
        status: ShieldedActivityItem.Status = .confirmed, cmxs: [UInt8] = [], counterparty: Data = Data(),
        hasFee: Bool = true, amount: UInt64 = 1_000_000_000, createdAtMs: UInt64 = 1_800_000_000_000,
        minNotePosition: UInt64? = nil
    ) {
        context.insert(PersistentShieldedActivity(
            walletId: wallet ?? walletId, accountIndex: account, entryId: cmx(id),
            kindTag: kind.rawValue, direction: kind == .received ? 0 : 1, status: status.rawValue,
            amount: amount, fee: hasFee ? 114_140_000 : 0, hasFee: hasFee,
            blockHeight: 0, hasBlockHeight: false, createdAtMs: createdAtMs,
            minNotePosition: minNotePosition ?? 0, hasMinNotePosition: minNotePosition != nil,
            identityId: Data(), counterparty: counterparty, memo: Data(),
            noteCmxs: cmxs.reduce(into: Data()) { $0.append(cmx($1)) },
            spentNullifiers: Data()))
    }

    private func read(
        _ seed: (ModelContext) -> Void, active: UInt32? = 0x4000_0000, wallet: [UInt32] = [],
        owns: @escaping (UInt32, Data) -> Bool? = { _, _ in nil }
    ) throws -> [ShieldedPairedRow] {
        let container = try ShieldedWithdrawalHistoryFixture.makeContainer()
        let context = ModelContext(container)
        seed(context)
        try context.save()
        return SwiftDashSDKWalletSource.pairedShieldedActivity(
            container: container, walletId: walletId, activeIdentityAccount: active, walletIdentityAccounts: wallet,
            owns: owns)
    }

    private func isOwnTransfer(
        _ row: ShieldedPairedRow?, from: UInt32, to: UInt32, fee: ShieldedOwnTransferFee
    ) -> Bool {
        guard let row else { return false }
        switch row.kind {
        case let .ownTransfer(f, t, _, rowFee, _): return f == from && t == to && rowFee == fee
        case .sent, .received, .other: return false
        }
    }

    private func kindIs(_ row: ShieldedPairedRow?, _ expected: ShieldedPairedRowKind) -> Bool { row?.kind == expected }

    func testOwnTransferFromShieldedReadsAsOneRow() throws {
        let rows = try read {
            self.insert($0, id: 0x11, account: self.shielded, kind: .sent, cmxs: [0xA1], counterparty: self.addressA)
            self.insert($0, id: 0x11, account: self.identity, kind: .received, cmxs: [0xA1])
        }
        XCTAssertEqual(rows.count, 1)
        XCTAssertTrue(isOwnTransfer(rows.first, from: shielded, to: identity, fee: .known(114_140_000)))
    }

    // A restored Sent row keeps amount 0; History reads its amount from its notes. The pairing must see that amount.
    func testARestoredSentRowWithAZeroStoredAmountPairsAndShowsTheAmountItsNotesAddUpTo() throws {
        let value: UInt64 = 250_000_000
        let rows = try read {
            self.insert($0, id: 0x14, account: self.shielded, kind: .sent, cmxs: [0xB1], counterparty: self.addressA,
                        amount: 0)
            $0.insert(PersistentShieldedOutgoingNote(
                walletId: self.walletId, accountIndex: self.shielded, cmx: self.cmx(0xB1), recipient: self.addressA,
                value: value, memo: Data(), blockHeight: 0))
            self.insert($0, id: 0x14, account: self.identity, kind: .received, cmxs: [0xB1], amount: value)
        }
        XCTAssertEqual(rows.count, 1)
        guard case let .ownTransfer(from, to, amount, _, _)? = rows.first?.kind else {
            return XCTFail("not paired: \(rows)")
        }
        XCTAssertEqual(from, shielded)
        XCTAssertEqual(to, identity)
        XCTAssertEqual(amount, value, "the stored zero was shown")
    }

    func testReverseOwnTransferReadsAsIdentityToShielded() throws {
        let rows = try read {
            self.insert($0, id: 0x12, account: self.identity, kind: .sent, cmxs: [0xA2], counterparty: self.addressB)
            self.insert($0, id: 0x12, account: self.shielded, kind: .received, cmxs: [0xA2])
        }
        XCTAssertEqual(rows.count, 1)
        XCTAssertTrue(isOwnTransfer(rows.first, from: identity, to: shielded, fee: .known(114_140_000)))
    }

    func testPaymentBySomeoneElseReadsAsReceived() throws {
        let rows = try read {
            self.insert($0, id: 0x13, account: self.identity, kind: .received, cmxs: [0xA3])
        }
        XCTAssertEqual(rows.count, 1)
        XCTAssertTrue(kindIs(rows.first, .received))
    }

    func testRowRebuiltFromASyncIsPlainUntilOwnershipIsKnown() throws {
        let seed: (ModelContext) -> Void = {
            self.insert($0, id: 0x14, account: self.shielded, kind: .sent, counterparty: self.addressA, hasFee: false)
        }
        XCTAssertTrue(kindIs(try read(seed, owns: { _, _ in nil }).first, .sent), "an unknown answer stays a plain row")
        XCTAssertTrue(kindIs(try read(seed, owns: { _, _ in false }).first, .sent))
        let own = try read(seed, owns: { account, address in account == 0x4000_0000 && address == self.addressA })
        XCTAssertTrue(isOwnTransfer(own.first, from: shielded, to: identity, fee: .notKnown))
    }

    // A row a sync rebuilt (createdAtMs 0) may hold several payments: the ownership of its first recipient alone does
    // not make it an own transfer, and its received rows pair it only for its whole amount.
    func testARebuiltSentRowPairsOnlyThroughReceivedRowsForItsWholeAmount() throws {
        let owns: (UInt32, Data) -> Bool? = { _, _ in true }
        let alone = try read({
            self.insert($0, id: 0x21, account: self.shielded, kind: .sent, counterparty: self.addressA,
                        hasFee: false, createdAtMs: 0)
        }, owns: owns)
        XCTAssertTrue(kindIs(alone.first, .sent), "no ownership fallback for a rebuilt row")

        let mixed = try read({
            self.insert($0, id: 0x22, account: self.shielded, kind: .sent, cmxs: [0xB1, 0xB2], counterparty: self.addressA,
                        hasFee: false, amount: 3_000_000_000, createdAtMs: 0)
            self.insert($0, id: 0x23, account: self.identity, kind: .received, cmxs: [0xB1], createdAtMs: 0)
        }, owns: owns)
        XCTAssertEqual(mixed.count, 2, "it also paid someone else: both rows stay")

        let whole = try read({
            self.insert($0, id: 0x24, account: self.shielded, kind: .sent, cmxs: [0xC1], counterparty: self.addressA,
                        hasFee: false, createdAtMs: 0)
            self.insert($0, id: 0x25, account: self.identity, kind: .received, cmxs: [0xC1], createdAtMs: 0)
        })
        XCTAssertEqual(whole.count, 1)
        XCTAssertTrue(isOwnTransfer(whole.first, from: shielded, to: identity, fee: .notKnown))
    }

    // A later sync dates the row it rebuilt (a creation time) and keeps its note position: it is still rebuilt.
    func testARowALaterSyncRebuiltAndDatedGetsNoOwnershipFallback() throws {
        let rows = try read({
            self.insert($0, id: 0x26, account: self.shielded, kind: .sent, cmxs: [0xD1, 0xD2], counterparty: self.addressA,
                        hasFee: false, amount: 3_000_000_000, minNotePosition: 7)
            self.insert($0, id: 0x27, account: self.identity, kind: .received, cmxs: [0xD1], minNotePosition: 8)
        }, owns: { _, _ in true })
        XCTAssertEqual(rows.count, 2, "it also paid someone else: both rows stay")
        XCTAssertFalse(rows.contains { self.isOwnTransfer($0, from: self.shielded, to: self.identity, fee: .notKnown) })
    }

    func testAnotherIdentityOfTheWalletIsAskedAndItsOwnTransferIsOneRow() throws {
        // A Sent row of Shielded to an identity that is not the main one, whose account holds no row in the read
        // (its received half not scanned yet): the wallet's identity accounts are asked as well.
        let rows = try read({
            self.insert($0, id: 0x16, account: self.shielded, kind: .sent, counterparty: self.addressB)
        }, wallet: [identity, otherIdentity], owns: { account, address in
            account == self.otherIdentity && address == self.addressB
        })
        XCTAssertTrue(isOwnTransfer(rows.first, from: shielded, to: otherIdentity, fee: .known(114_140_000)))
    }

    // AC-10 through the real read: a pending own transfer is one row that says it is still confirming.
    func testAPendingOwnTransferReadThroughTheSchemaIsOneConfirmingRow() throws {
        let container = try ShieldedWithdrawalHistoryFixture.makeContainer()
        let context = ModelContext(container)
        insert(context, id: 0x31, account: shielded, kind: .sent, status: .pending, cmxs: [0xB1, 0xB2],
               counterparty: addressA)
        insert(context, id: 0x32, account: identity, kind: .received, status: .pending, cmxs: [0xB1])
        try context.save()
        let items = SwiftDashSDKWalletSource.fetchShieldedActivity(
            container: container, walletId: walletId, activeIdentityAccount: identity)
        XCTAssertEqual(items.count, 1, "the received half is folded into the own transfer")
        XCTAssertNotNil(items.first?.ownTransfer)
        XCTAssertEqual(items.first?.trailingStatusText, "Confirming")

        let settled = try ShieldedWithdrawalHistoryFixture.makeContainer()
        let settledContext = ModelContext(settled)
        insert(settledContext, id: 0x31, account: shielded, kind: .sent, cmxs: [0xB1, 0xB2], counterparty: addressA)
        insert(settledContext, id: 0x32, account: identity, kind: .received, cmxs: [0xB1])
        try settledContext.save()
        let settledItems = SwiftDashSDKWalletSource.fetchShieldedActivity(
            container: settled, walletId: walletId, activeIdentityAccount: identity)
        XCTAssertNotEqual(settledItems.first?.trailingStatusText, "Confirming")
    }

    func testAFailedOwnTransferRowIsLeftOut() throws {
        let rows = try read({
            self.insert(
                $0, id: 0x17, account: self.shielded, kind: .sent, status: .failed, cmxs: [0xA7],
                counterparty: self.addressA)
        }, owns: { account, address in account == self.identity && address == self.addressA })
        XCTAssertEqual(rows.count, 0)
    }

    // MARK: - What History lists (`fetchShieldedActivity`)

    private func history(
        _ seed: (ModelContext) -> Void, active: UInt32? = 0x4000_0000,
        owns: @escaping (UInt32, Data) -> Bool? = { _, _ in nil }
    ) throws -> [ShieldedActivityItem] {
        let container = try ShieldedWithdrawalHistoryFixture.makeContainer()
        let context = ModelContext(container)
        seed(context)
        try context.save()
        return SwiftDashSDKWalletSource.fetchShieldedActivity(
            container: container, walletId: walletId, activeIdentityAccount: active, owns: owns)
    }

    func testAHistoryReadAsksEveryOwnershipQuestionInOneCall() throws {
        let container = try ShieldedWithdrawalHistoryFixture.makeContainer()
        let context = ModelContext(container)
        insert(context, id: 0x51, account: shielded, kind: .sent, cmxs: [0xD1], counterparty: addressA)
        insert(context, id: 0x52, account: shielded, kind: .sent, cmxs: [0xD2], counterparty: addressB)
        insert(context, id: 0x53, account: identity, kind: .sent, cmxs: [0xD3], counterparty: addressA)
        insert(context, id: 0x54, account: shielded, kind: .sent, cmxs: [0xD4], counterparty: addressA)
        try context.save()
        var calls: [[Question]] = []
        let items = SwiftDashSDKWalletSource.fetchShieldedActivity(
            container: container, walletId: walletId, activeIdentityAccount: identity,
            answering: { questions in
                calls.append(questions)
                return [Question(account: self.identity, address: self.addressA): true]
            })
        XCTAssertEqual(calls.count, 1, "one call, so one main-thread hop, per read")
        XCTAssertEqual(Set(calls.first ?? []), [
            Question(account: identity, address: addressA), Question(account: identity, address: addressB),
            Question(account: shielded, address: addressA),
        ])
        XCTAssertEqual(items.filter { $0.ownTransfer != nil }.count, 2, "rows 0x51 and 0x54 pay the identity")
    }

    func testAFailedOwnTransferLeavesNoHistoryItem() throws {
        // AC-16: rejected for certain, no money moved, no History row; the identity's account owns the recipient.
        let items = try history({
            self.insert(
                $0, id: 0x41, account: self.shielded, kind: .sent, status: .failed, cmxs: [0xC1],
                counterparty: self.addressA)
        }, owns: { account, address in account == self.identity && address == self.addressA })
        XCTAssertEqual(items.count, 0)
    }

    func testAFailedReverseOwnTransferLeavesNoHistoryItem() throws {
        let items = try history({
            self.insert(
                $0, id: 0x42, account: self.identity, kind: .sent, status: .failed, cmxs: [0xC2],
                counterparty: self.addressB)
        }, owns: { account, address in account == self.shielded && address == self.addressB })
        XCTAssertEqual(items.count, 0)
    }

    func testAFailedTransferToAnIdentityThatIsNoLongerMainLeavesNoHistoryItem() throws {
        // The main identity is now otherIdentity; the rejected transfer went to identity, whose account holds rows.
        var asked: [Question] = []
        let items = try history({
            self.insert($0, id: 0x44, account: self.identity, kind: .received, cmxs: [0xC4])
            self.insert(
                $0, id: 0x45, account: self.shielded, kind: .sent, status: .failed, cmxs: [0xC5],
                counterparty: self.addressA)
        }, active: otherIdentity, owns: { account, address in
            asked.append(Question(account: account, address: address))
            return account == self.identity && address == self.addressA
        })
        XCTAssertEqual(items.map(\.entryId), [cmx(0x44)], "only the payment received stays")
        XCTAssertTrue(asked.contains(Question(account: identity, address: addressA)))
    }

    func testAFailedTransferFromAnIdentityThatIsNoLongerMainLeavesNoHistoryItem() throws {
        let items = try history({
            self.insert(
                $0, id: 0x46, account: self.identity, kind: .sent, status: .failed, cmxs: [0xC6],
                counterparty: self.addressB)
        }, active: otherIdentity, owns: { account, address in account == self.shielded && address == self.addressB })
        XCTAssertEqual(items.count, 0)
    }

    func testAFailedOwnTransferLeavesNoHistoryItemBeforeAnIdentityIsActive() throws {
        // No Identity Shielded scope (launch, or no main identity): the cache answers from the open wallet.
        let sdk = FakeSDK()
        sdk.answer = { account, address in account == self.identity && address == self.addressA }
        let cache = ShieldedAddressOwnership(sdk: sdk)
        cache.setScope(scope())
        let items = try history({
            self.insert($0, id: 0x47, account: self.identity, kind: .received, cmxs: [0xC7])
            self.insert(
                $0, id: 0x48, account: self.shielded, kind: .sent, status: .failed, cmxs: [0xC8],
                counterparty: self.addressA)
        }, active: nil, owns: { self.owns(cache, account: $0, address: $1) })
        XCTAssertEqual(items.map(\.entryId), [cmx(0x47)])
        XCTAssertEqual(sdk.calls.first?.scope, scope())
    }

    // MARK: - The ownership scope a History read sets and asks in

    func testTheReadSetsTheOwnershipScopeOfTheWalletItReads() {
        // The wallet, network and manager History reads are the ones ownership asks about.
        let sdk = FakeSDK()
        sdk.answer = { _, _ in true }
        let cache = ShieldedAddressOwnership(sdk: sdk)
        let question = Question(account: identity, address: addressA)
        XCTAssertEqual(cache.answer([question], scope: scope()), [question: true])
        XCTAssertEqual(cache.answer([question], scope: scope(wallet: 0x72)), [question: true])
        XCTAssertEqual(sdk.calls.map(\.scope), [scope(), scope(wallet: 0x72)], "another wallet drops the cache")
        XCTAssertEqual(cache.answer([question], scope: nil), [:], "no open wallet: nothing is asked")
        XCTAssertEqual(sdk.calls.count, 2)
    }

    func testTheLiveReadAsksAFailedQuestionAgainWhenAPassRecheckEndsTheHold() throws {
        // History's production answering: the read's wallet scopes the cache; a failed question holds until a
        // pass's recheck answers it, and only then does History read again (AC-16).
        let container = try ShieldedWithdrawalHistoryFixture.makeContainer()
        let context = ModelContext(container)
        insert(context, id: 0x60, account: identity, kind: .received, cmxs: [0xE0])
        insert(context, id: 0x61, account: shielded, kind: .sent, status: .failed, cmxs: [0xE1], counterparty: addressA)
        try context.save()
        let sdk = FakeSDK()
        var failing = true
        sdk.answer = { account, address in
            if failing { throw Boom() }
            return account == self.identity && address == self.addressA
        }
        let cache = ShieldedAddressOwnership(sdk: sdk)
        var scopedWallets: [Data] = []
        let answering = SwiftDashSDKWalletSource.ownershipAnswering(
            walletId: walletId, cache: cache,
            scope: { wallet in scopedWallets.append(wallet); return self.scope() })
        func read() -> [ShieldedActivityItem] {
            SwiftDashSDKWalletSource.fetchShieldedActivity(
                container: container, walletId: walletId, activeIdentityAccount: nil, answering: answering)
        }

        XCTAssertEqual(Set(read().map(\.entryId)), [cmx(0x60), cmx(0x61)], "the question failed: the row stays for now")
        failing = false
        XCTAssertEqual(read().count, 2, "held: not asked again")
        XCTAssertEqual(sdk.calls.count, 1)
        XCTAssertTrue(cache.recheck(liveScope: { _ in self.scope() }), "the pass's recheck ends the hold")
        XCTAssertEqual(read().map(\.entryId), [cmx(0x60)], "read again: the rejected own transfer leaves History")
        XCTAssertEqual(sdk.calls.count, 2)
        XCTAssertEqual(Set(scopedWallets), [walletId], "the cache is scoped to the wallet the read is of")
    }

    func testTheLiveOwnershipScopeIsTheReadsWalletOnTheRunningNetworkAndManager() {
        // What production builds from the host: no manager or no network asks nothing.
        let built = SwiftDashSDKWalletSource.ownershipScope(walletId: walletId, manager: manager, network: .testnet)
        XCTAssertEqual(built, ShieldedOwnershipScope(
            walletId: walletId, network: IdentityShieldedScope.networkKey(.testnet),
            managerInstance: ObjectIdentifier(manager)))
        XCTAssertNotEqual(built, SwiftDashSDKWalletSource.ownershipScope(
            walletId: walletId, manager: manager, network: .mainnet), "a network switch is another scope")
        XCTAssertNotEqual(built, SwiftDashSDKWalletSource.ownershipScope(
            walletId: walletId, manager: otherManager, network: .testnet), "a new manager is another scope")
        XCTAssertNil(SwiftDashSDKWalletSource.ownershipScope(walletId: walletId, manager: nil, network: .testnet))
        XCTAssertNil(SwiftDashSDKWalletSource.ownershipScope(walletId: walletId, manager: manager, network: nil))
    }

    // MARK: - What History lists (`fetchShieldedActivity`), continued

    func testAFailedPaymentToSomeoneElseIsListedAsFailed() throws {
        let items = try history({
            self.insert(
                $0, id: 0x43, account: self.shielded, kind: .sent, status: .failed, cmxs: [0xC3],
                counterparty: self.addressA)
        }, owns: { _, _ in false })
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.status, .failed)
        XCTAssertNil(items.first?.ownTransfer)
    }

    func testAFoldedPairIsOneHistoryItemDrawnAsTheOwnTransfer() throws {
        let items = try history {
            self.insert($0, id: 0x44, account: self.shielded, kind: .sent, cmxs: [0xC4], counterparty: self.addressA)
            self.insert($0, id: 0x44, account: self.identity, kind: .received, cmxs: [0xC4])
        }
        XCTAssertEqual(items.count, 1)
        XCTAssertNotNil(items.first?.ownTransfer)
    }

    func testAnOwnTransferIsFilteredLikeEverySelfTransfer() throws {
        let items = try history {
            self.insert($0, id: 0x47, account: self.shielded, kind: .sent, cmxs: [0xC7], counterparty: self.addressA)
            self.insert($0, id: 0x47, account: self.identity, kind: .received, cmxs: [0xC7])
            self.insert($0, id: 0x48, account: self.shielded, kind: .sent, cmxs: [0xC8], counterparty: self.addressB)
        }
        let own = try XCTUnwrap(items.first { $0.ownTransfer != nil })
        let paid = try XCTUnwrap(items.first { $0.ownTransfer == nil })
        XCTAssertEqual(HomeViewModel.shieldedFilterCategories(of: own), [.shieldedSent, .shieldedReceived])
        XCTAssertEqual(HomeViewModel.shieldedFilterCategories(of: paid), [.shieldedSent])
    }

    func testAnOwnTransferWithAnUnknownStatusIsPendingNotConfirmed() throws {
        // AC-10 (owner, 2026-12-20): an outcome not known, recovery stopped included, is marked pending.
        let items = try history {
            self.insert(
                $0, id: 0x45, account: self.shielded, kind: .sent, status: .unknown, cmxs: [0xC5],
                counterparty: self.addressA)
            self.insert($0, id: 0x45, account: self.identity, kind: .received, cmxs: [0xC5])
        }
        let item = try XCTUnwrap(items.first)
        XCTAssertNotNil(item.ownTransfer)
        XCTAssertEqual(item.trailingStatusText, "Confirming")
        XCTAssertEqual(item.detailsStatusText, "Confirming")
        let confirmed = try history {
            self.insert($0, id: 0x46, account: self.shielded, kind: .sent, cmxs: [0xC6], counterparty: self.addressA)
            self.insert($0, id: 0x46, account: self.identity, kind: .received, cmxs: [0xC6])
        }
        XCTAssertEqual(confirmed.first?.detailsStatusText, "Confirmed")
    }

    func testATransferBetweenTwoIdentityAccountsIsNotFoldedIntoAnOwnTransfer() throws {
        // ADR-0108: an own transfer is Shielded <-> Identity Shielded; exactly one side is account 0.
        let items = try history {
            self.insert(
                $0, id: 0x47, account: self.identity, kind: .sent, cmxs: [0xC7], counterparty: self.addressB)
            self.insert($0, id: 0x47, account: self.otherIdentity, kind: .received, cmxs: [0xC7])
        }
        XCTAssertTrue(items.allSatisfy { $0.ownTransfer == nil }, "never labelled Shielded <-> Identity Shielded")
    }

    // MARK: - The paired read (`pairedShieldedActivity`): wallet rows and the ownership cache

    func testMergedRowsStayMergedWhenOwnershipIsLaterUnknown() throws {
        let rows = try read({
            self.insert($0, id: 0x11, account: self.shielded, kind: .sent, cmxs: [0xA1], counterparty: self.addressA)
            self.insert($0, id: 0x11, account: self.identity, kind: .received, cmxs: [0xA1])
        }, owns: { _, _ in nil })
        XCTAssertEqual(rows.count, 1)
        XCTAssertTrue(isOwnTransfer(rows.first, from: shielded, to: identity, fee: .known(114_140_000)))
    }

    func testReadsEveryAccountOfTheWalletOnly() throws {
        let rows = try read {
            self.insert($0, id: 0x21, account: self.shielded, kind: .received, cmxs: [0xB1])
            self.insert($0, id: 0x22, account: self.identity, kind: .received, cmxs: [0xB2])
            self.insert($0, id: 0x23, account: self.otherIdentity, kind: .received, cmxs: [0xB3])
            self.insert(
                $0, wallet: Data(repeating: 0x72, count: 32), id: 0x24, account: self.shielded, kind: .received,
                cmxs: [0xB4])
        }
        XCTAssertEqual(Set(rows.map(\.entryId)), [cmx(0x21), cmx(0x22), cmx(0x23)])
    }

    func testNoOpenWalletMeansNoOwnershipCall() throws {
        let sdk = FakeSDK()
        sdk.answer = { _, _ in true }
        let cache = ShieldedAddressOwnership(sdk: sdk)
        cache.setScope(nil)
        let rows = try read({
            self.insert($0, id: 0x14, account: self.shielded, kind: .sent, counterparty: self.addressA, hasFee: false)
        }, active: nil, owns: { self.owns(cache, account: $0, address: $1) })
        XCTAssertEqual(sdk.calls.count, 0)
        XCTAssertTrue(kindIs(rows.first, .sent))
    }

    func testHistoryReadsAskTheSDKOncePerAddressPerScope() throws {
        let sdk = FakeSDK()
        sdk.answer = { account, _ in account == 0x4000_0000 }
        let cache = ShieldedAddressOwnership(sdk: sdk)
        cache.setScope(scope())
        let seed: (ModelContext) -> Void = {
            self.insert($0, id: 0x14, account: self.shielded, kind: .sent, counterparty: self.addressA, hasFee: false)
            self.insert($0, id: 0x15, account: self.shielded, kind: .sent, counterparty: self.addressB, hasFee: false)
        }
        let owns: (UInt32, Data) -> Bool? = { self.owns(cache, account: $0, address: $1) }
        _ = try read(seed, owns: owns)
        _ = try read(seed, owns: owns)
        XCTAssertEqual(sdk.calls.count, 2, "one query per unpaired recipient address, then answered from the cache")
        XCTAssertEqual(Set(sdk.calls.map(\.address)), [addressA, addressB])
    }
}
#endif
