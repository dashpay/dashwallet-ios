//
//  AssetLockDiagnosticsTests.swift
//  DashWalletTests
//
//  What a diagnostic export says about tracked asset locks, and what the app
//  remembers about a lock's last failed retry. Ticket 32104: a CoinJoin →
//  Shielded lock with 121 inputs was refused by Platform on every retry
//  (consensus 10534, too many inputs), and five log exports contained no line
//  about it — the txid, the input count and the error reached support only
//  when the user pasted the alert text.
//

import Foundation
import SwiftData
import SwiftDashSDK
import XCTest
@testable import dashpay

@MainActor
final class AssetLockDiagnosticsTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "AssetLockDiagnosticsTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testIdentityResumeUncertaintyPreservesEarlierFailure() async throws {
        let store = AssetLockFailureStore(defaults: defaults)
        let previous = store.record(txidWire: txidWire, vout: 1, error: PlatformWalletError.walletOperation("earlier refusal"))
        let service = AssetLockRecoveryService(failureStore: store)
        let errors: [Error] = [
            SDKError.stateTransitionResultUnconfirmed("unknown"),
            PlatformWalletError.transactionBroadcastUnconfirmed("unknown"),
            PlatformWalletError.shieldedSpendUnconfirmed("unknown"),
        ]
        for error in errors {
            let outcome = try await service.identityTopUpResumeOutcome(txidWire: txidWire, vout: 1, walletIdHex: "wallet-a") { throw error }
            XCTAssertEqual(outcome, .submittedAwaitingSync)
            XCTAssertEqual(store.failure(txidWire: txidWire, vout: 1), previous)
        }
        let completed = try await service.identityTopUpResumeOutcome(txidWire: txidWire, vout: 1, walletIdHex: "wallet-a") {}
        XCTAssertEqual(completed, .completed)
    }

    func testIdentityResumeConsumedReportIsScopedAndOnlyExplicitlyRechecked() async throws {
        let failures = AssetLockFailureStore(defaults: defaults)
        let previous = failures.record(txidWire: txidWire, vout: 1, error: PlatformWalletError.walletOperation("earlier"))
        let probes = AssetLockProbeStore(defaults: defaults)
        let service = AssetLockRecoveryService(failureStore: failures, probeStore: probes)
        let outcome = try await service.identityTopUpResumeOutcome(
            txidWire: txidWire, vout: 1, walletIdHex: "wallet-a"
        ) { throw PlatformWalletError.assetLockAlreadyConsumed("unverified") }
        XCTAssertEqual(outcome, .completionUnconfirmed)
        XCTAssertEqual(failures.failure(txidWire: txidWire, vout: 1), previous)
        XCTAssertTrue(probes.contains(txidWire, vout: 1, walletIdHex: "wallet-a"))
        XCTAssertFalse(probes.contains(txidWire, vout: 2, walletIdHex: "wallet-a"))
        XCTAssertFalse(probes.contains(txidWire, vout: 1, walletIdHex: "wallet-b"))
        let skipped = try await service.identityTopUpResumeOutcome(
            txidWire: txidWire, vout: 1, walletIdHex: "wallet-a", retryUnverifiedConsumption: false
        ) { XCTFail("Automatic recovery retried a probed outpoint") }
        XCTAssertEqual(skipped, .completionUnconfirmed)
        var rechecked = false
        let explicit = try await service.identityTopUpResumeOutcome(
            txidWire: txidWire, vout: 1, walletIdHex: "wallet-a", retryUnverifiedConsumption: true
        ) { rechecked = true }
        XCTAssertTrue(rechecked)
        XCTAssertEqual(explicit, .completed)
    }

    /// A resume failure Rust classed `.maybeSent`, or gave no class, may have
    /// consumed the lock: it waits for sync, and is not recorded as a failure.
    func testIdentityResumeWithAnUnknownResultWaitsForSync() async throws {
        let store = AssetLockFailureStore(defaults: defaults)
        let service = AssetLockRecoveryService(failureStore: store)
        // Only a transition the network accepted is "submitted"; the others
        // may have been.
        let cases: [(PlatformWalletError, AssetLockRecoveryService.Outcome)] = [
            (.walletOperation("timed out", payment: .maybeSent), .mayHaveBeenSubmitted),
            (.walletOperation("no class"), .mayHaveBeenSubmitted),
            (.transactionBroadcastUnconfirmed("lost acknowledgement", payment: .maybeSent), .submittedAwaitingSync),
        ]
        for (index, (failure, expected)) in cases.enumerated() {
            let outcome = try await service.identityTopUpResumeOutcome(
                txidWire: txidWire, vout: UInt32(10 + index), walletIdHex: "wallet-a") { throw failure }
            XCTAssertEqual(outcome, expected, "\(failure)")
            XCTAssertNil(store.failure(txidWire: txidWire, vout: UInt32(10 + index)), "\(failure)")
        }
    }

    func testIdentityResumeDefiniteFailureIsRecordedAndRethrown() async {
        let store = AssetLockFailureStore(defaults: defaults)
        let service = AssetLockRecoveryService(failureStore: store)
        do {
            _ = try await service.identityTopUpResumeOutcome(txidWire: txidWire, vout: 1, walletIdHex: "wallet-a") {
                // Rust refused the resume and the lock is still held.
                throw PlatformWalletError.walletOperation(
                    "definite refusal",
                    payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false))
            }
            XCTFail("Expected refusal")
        } catch PlatformWalletError.walletOperation(let message, _) {
            XCTAssertEqual(message, "definite refusal")
        } catch {
            XCTFail("Changed the definite error: \(error)")
        }
        XCTAssertNotNil(store.failure(txidWire: txidWire, vout: 1))
    }

    // MARK: fixtures

    /// Wire-order txid 0x01, 0x02, … 0x20 — display order is the reverse.
    private let txidWire = Data((1...32).map { UInt8($0) })
    private var txidDisplay: String {
        (1...32).reversed().map { String(format: "%02x", $0) }.joined()
    }

    /// A consensus-encoded DIP-2 type-8 (asset lock) transaction with
    /// `inputCount` inputs, one output and a two-byte payload.
    private func assetLockTransaction(inputCount: UInt8) -> Data {
        var bytes = Data()
        let versionField: UInt32 = 3 | (8 << 16)
        withUnsafeBytes(of: versionField.littleEndian) { bytes.append(contentsOf: $0) }
        bytes.append(inputCount) // varint < 0xfd
        for index in 0..<inputCount {
            bytes.append(Data(repeating: index, count: 32)) // prev txid
            withUnsafeBytes(of: UInt32(0).littleEndian) { bytes.append(contentsOf: $0) } // prev vout
            bytes.append(0) // empty scriptSig
            withUnsafeBytes(of: UInt32.max.littleEndian) { bytes.append(contentsOf: $0) } // sequence
        }
        bytes.append(1) // one output
        withUnsafeBytes(of: UInt64(250_000_000).littleEndian) { bytes.append(contentsOf: $0) }
        bytes.append(1)
        bytes.append(0x6a) // OP_RETURN
        withUnsafeBytes(of: UInt32(0).littleEndian) { bytes.append(contentsOf: $0) } // locktime
        bytes.append(2) // payload length
        bytes.append(contentsOf: [0x01, 0x00])
        return bytes
    }

    private func record(
        outPointHex: String? = nil,
        statusRaw: Int = 5,
        fundingTypeRaw: Int = 5,
        transactionBytes: Data = Data(),
        lastFailure: AssetLockFailureRecord? = nil
    ) -> AssetLockDiagnosticRecord {
        AssetLockDiagnosticRecord(
            outPointHex: outPointHex ?? "\(txidDisplay):0",
            fundingTypeRaw: fundingTypeRaw,
            statusRaw: statusRaw,
            amountDuffs: 250_000_000,
            createdAt: Date(timeIntervalSince1970: 1_755_820_800), // 2025-08-22T00:00:00Z
            updatedAt: Date(timeIntervalSince1970: 1_755_907_200), // 2025-08-23T00:00:00Z
            transactionBytes: transactionBytes,
            lastFailure: lastFailure)
    }

    // MARK: summary section

    func testSectionSaysUnavailableWhenTheCaptureCouldNotRun() {
        let lines = DiagnosticLogExporter.assetLockSection(nil)
        XCTAssertEqual(lines.count, 2)
        // "Unavailable" must never read as "this wallet has no stuck locks".
        XCTAssertTrue(lines[1].contains("unavailable"))
        XCTAssertFalse(lines[1].contains("none"))
    }

    func testSectionSaysNoneWhenNothingIsTracked() {
        XCTAssertEqual(DiagnosticLogExporter.assetLockSection([]).last, "  none")
    }

    func testRestoredLockPrintsExplorerTxidStatusNameInputsSizeAndLastFailure() {
        let transaction = assetLockTransaction(inputCount: 121)
        let error = PlatformWalletError.assetLockTooManyInputs("too many inputs: 121 (max 100)")
        let failure = AssetLockFailureRecord.describe(
            error, at: Date(timeIntervalSince1970: 1_761_782_400)) // 2025-10-30T00:00:00Z
        let text = DiagnosticLogExporter
            .assetLockSection([record(transactionBytes: transaction, lastFailure: failure)])
            .joined(separator: "\n")

        // Display order: what a block explorer shows and support searches for.
        XCTAssertTrue(text.contains("\(txidDisplay):0"))
        XCTAssertFalse(text.contains(txidWire.map { String(format: "%02x", $0) }.joined()))
        XCTAssertTrue(text.contains("type=5 (assetLockShieldedAddressTopUp)"))
        // RecoveredFromChain (a restore) is in the section, by number and name.
        XCTAssertTrue(text.contains("status=5 (recoveredFromChain)"))
        // The archive holds no Financial amount, the manifest included.
        XCTAssertTrue(text.contains("amount=<private>"))
        XCTAssertFalse(text.contains("250000000"))
        XCTAssertTrue(text.contains("created=2025-08-22T00:00:00Z"))
        XCTAssertTrue(text.contains("updated=2025-08-23T00:00:00Z"))
        XCTAssertTrue(text.contains("inputs=121 outputs=1 size=\(transaction.count) bytes"))
        XCTAssertTrue(text.contains(
            "last failure (2025-10-30T00:00:00Z): case=assetLockTooManyInputs "
                + "error=\(AppLogMessage.errorSummary(error)) detail=too many inputs: <n> (max <n>)"), text)
    }

    /// A shielded build's fee shortfall names the lock value in the SDK's
    /// text; neither the retry line nor `summary.txt` writes it.
    func testWalletDetailWritesNoAmount() {
        let error = PlatformWalletError.walletOperation(
            "Shielded build error: fee 30000000 exceeds asset lock value 25000000.")
        let failure = AssetLockFailureRecord.describe(error)
        let line = failure.logDescription
        let text = DiagnosticLogExporter
            .assetLockSection([record(lastFailure: failure)])
            .joined(separator: "\n")
        for output in [line, text] {
            XCTAssertFalse(output.contains("25000000"), output)
            XCTAssertFalse(output.contains("30000000"), output)
            XCTAssertTrue(output.contains(
                "detail=Shielded build error: fee <n> exceeds asset lock value <n>."), output)
        }
    }

    /// The retry writes its line before the UI shows the failure, so a long
    /// SDK text is cut to the limit and a digit after a non-ASCII letter is
    /// still masked.
    func testWrittenDetailIsBoundedAndMasksEveryDigit() {
        let long = AssetLockFailureRecord.maskingNumbers(in: String(repeating: "a", count: 1_000_000))
        XCTAssertEqual(long.count, AssetLockFailureRecord.writtenDetailLimit + 1)
        XCTAssertTrue(long.hasSuffix("…"))
        XCTAssertEqual(AssetLockFailureRecord.maskingNumbers(in: "naïve42 and 7"), "naï<n> and <n>")
    }

    func testFailureStoredBeforeTheSummaryExistedIsWrittenByItsCaseAlone() throws {
        let stored = Data(
            #"{"errorCase":"assetLockTooManyInputs","detail":"too many inputs: 121 (max 100)","recordedAt":0}"#.utf8)
        let record = try JSONDecoder().decode(AssetLockFailureRecord.self, from: stored)
        XCTAssertEqual(record.logDescription, "case=assetLockTooManyInputs")
    }

    func testMissingTransactionBytesAreReportedAsUnknownNotZero() {
        let text = DiagnosticLogExporter.assetLockSection([record()]).joined(separator: "\n")
        XCTAssertTrue(text.contains("inputs=? size=? (transaction bytes not stored locally)"))
        XCTAssertFalse(text.contains("inputs=0"))
        XCTAssertTrue(text.contains("last failure: none recorded"))
    }

    func testUnparseableTransactionBytesKeepTheirSizeButNoInputCount() {
        let garbage = Data([0x03, 0x00])
        let text = DiagnosticLogExporter
            .assetLockSection([record(transactionBytes: garbage)])
            .joined(separator: "\n")
        XCTAssertTrue(text.contains("inputs=? size=2 bytes (stored transaction bytes did not parse)"))
    }

    func testEveryLockGetsItsOwnBlock() {
        let lines = DiagnosticLogExporter.assetLockSection([
            record(statusRaw: 2, fundingTypeRaw: 1),
            record(statusRaw: 3, fundingTypeRaw: 4),
        ])
        // Header + four lines per lock.
        XCTAssertEqual(lines.count, 1 + 2 * 4)
        XCTAssertTrue(lines[1].contains("type=1 (identityTopUp)"))
        XCTAssertTrue(lines[1].contains("status=2 (instantSendLocked)"))
        XCTAssertTrue(lines[5].contains("type=4 (assetLockAddressTopUp)"))
        XCTAssertTrue(lines[5].contains("status=3 (chainLocked)"))
    }

    func testUnknownDiscriminantsStayNumericAndAreNotGuessed() {
        XCTAssertEqual(DiagnosticLogExporter.assetLockStatusName(99), "unknown")
        XCTAssertEqual(DiagnosticLogExporter.assetLockStatusName(-1), "unknown")
        XCTAssertEqual(DiagnosticLogExporter.fundingTypeName(42), "unknown")
        XCTAssertEqual(DiagnosticLogExporter.assetLockStatusName(6), "drainCompleted")
    }

    func testMalformedStoredOutPointIsPrintedAsStoredNeverWithAMadeUpVout() {
        for malformed in [txidDisplay, "\(txidDisplay):x", ":3", "\(txidDisplay):1:2"] {
            let line = DiagnosticLogExporter.assetLockSection([record(outPointHex: malformed)])[1]
            XCTAssertTrue(
                line.hasPrefix("  \(malformed) (stored outpoint did not parse)  "),
                "unexpected line for \(malformed): \(line)")
        }
        let wellFormed = DiagnosticLogExporter.assetLockSection([record(outPointHex: "\(txidDisplay):4")])[1]
        XCTAssertTrue(wellFormed.hasPrefix("  \(txidDisplay):4  type="))
    }

    // MARK: capture from the SDK store

    /// In-memory, without CloudKit: the dashpay host's iCloud entitlement
    /// otherwise turns the default configuration into a CloudKit store that
    /// refuses the schema (see `PlatformBalanceReaderTests`).
    private func makeContainer() throws -> ModelContainer {
        let configuration = ModelConfiguration(
            schema: DashModelContainer.schema,
            isStoredInMemoryOnly: true,
            cloudKitDatabase: .none)
        return try ModelContainer(for: DashModelContainer.schema, configurations: [configuration])
    }

    func testCaptureReturnsTheRestoredLockWithItsStoredFailure() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let walletId = Data(repeating: 0xA1, count: 32)
        let otherWalletId = Data(repeating: 0xB2, count: 32)
        let restoredOutPoint = "\(txidDisplay):0"
        func lock(_ outPointHex: String, wallet: Data, statusRaw: Int) -> PersistentAssetLock {
            PersistentAssetLock(
                outPointHex: outPointHex,
                walletId: wallet,
                transactionBytes: Data(),
                fundingTypeRaw: 5,
                identityIndexRaw: -1,
                amountDuffs: 250_000_000,
                statusRaw: statusRaw)
        }
        context.insert(lock(restoredOutPoint, wallet: walletId, statusRaw: 5))
        context.insert(lock("\(String(repeating: "ab", count: 32)):1", wallet: walletId, statusRaw: 4))
        context.insert(lock("\(String(repeating: "cd", count: 32)):0", wallet: otherWalletId, statusRaw: 1))
        try context.save()

        let store = AssetLockFailureStore(defaults: defaults)
        let failure = store.record(
            txidWire: txidWire,
            vout: 0,
            error: PlatformWalletError.assetLockTooManyInputs("too many inputs: 121 (max 100)"))

        let captured = try XCTUnwrap(DiagnosticLogExporter.captureAssetLocks(
            walletId: walletId, context: context, failureStore: store))

        // The consumed row and the other wallet's row are left out.
        XCTAssertEqual(captured.map(\.outPointHex), [restoredOutPoint])
        XCTAssertEqual(captured.first?.statusRaw, 5)
        XCTAssertEqual(captured.first?.lastFailure, failure)
    }

    func testConsumedIsTheStatusTheSectionLeavesOut() {
        XCTAssertEqual(DiagnosticLogExporter.consumedAssetLockStatus, 4)
    }

    // MARK: describing a failure

    func testPlatformErrorIsNamedByItsTypedCase() {
        let record = AssetLockFailureRecord.describe(
            PlatformWalletError.assetLockTooManyInputs("too many inputs: 121 (max 100)"))
        XCTAssertEqual(record.errorCase, "assetLockTooManyInputs")
        XCTAssertEqual(record.detail, "too many inputs: 121 (max 100)")
    }

    func testConsensusRejectionCarriesItsCodeIntoTheDetail() {
        let error = PlatformWalletError.consensusRejection(
            PlatformConsensusError(code: 10534, kind: .basic),
            "asset lock transaction has too many inputs")
        let record = AssetLockFailureRecord.describe(error)
        XCTAssertEqual(record.errorCase, "consensusRejection")
        // "10534" is what support greps for.
        XCTAssertTrue(record.detail.contains("code=10534"), record.detail)
        XCTAssertTrue(record.detail.contains("asset lock transaction has too many inputs"))
        // What is written: the consensus code and kind, not Platform's text.
        XCTAssertTrue(record.logDescription.contains("consensus code=10534 kind="), record.logDescription)
        XCTAssertFalse(record.logDescription.contains("asset lock transaction"), record.logDescription)
    }

    func testCoordinatorEnvelopeIsUnwrappedToThePlatformError() {
        let error = ShieldedTransferCoordinator.CoordinatorError.transferFailed(
            PlatformWalletError.assetLockTooManyInputs("too many inputs: 121 (max 100)"))
        XCTAssertEqual(AssetLockFailureRecord.describe(error).errorCase, "assetLockTooManyInputs")
    }

    func testRecoveryServiceFailureIsUnwrappedThroughBothEnvelopes() {
        // What the tx-detail and bulk retries actually catch for a type-5 lock:
        // the service's text-only failure, carrying the coordinator's typed one.
        let error = AssetLockRecoveryService.RecoveryError.failed(
            "Couldn't complete the transfer",
            underlying: ShieldedTransferCoordinator.CoordinatorError.transferFailed(
                PlatformWalletError.assetLockTooManyInputs("too many inputs: 121 (max 100)")))
        let record = AssetLockFailureRecord.describe(error)
        XCTAssertEqual(record.errorCase, "assetLockTooManyInputs")
        XCTAssertEqual(record.detail, "too many inputs: 121 (max 100)")
    }

    /// The SDK's catch-all wallet error has one summary for every cause; its
    /// detail tells two stuck locks apart.
    func testWalletOperationFailuresAreToldApartByTheirDetail() {
        let first = AssetLockFailureRecord.describe(PlatformWalletError.walletOperation("first cause"))
        let second = AssetLockFailureRecord.describe(PlatformWalletError.walletOperation("second cause"))
        XCTAssertEqual(first.summary, second.summary)
        XCTAssertTrue(first.logDescription.hasSuffix(" detail=first cause"), first.logDescription)
        XCTAssertTrue(second.logDescription.hasSuffix(" detail=second cause"), second.logDescription)
    }

    /// Only a wallet error's curated detail is written: a recipient mismatch
    /// writes its fixed sentence, an app error and Platform's consensus text
    /// write none.
    func testOnlyTheCuratedWalletDetailIsWritten() {
        let mismatch = AssetLockFailureRecord.describe(
            PlatformWalletError.assetLockRecipientMismatch("addr-A addr-B"))
        XCTAssertTrue(mismatch.logDescription.hasSuffix(
            " detail=\(AssetLockFailureRecord.recipientMismatchDetail)"), mismatch.logDescription)
        XCTAssertFalse(mismatch.logDescription.contains("addr-A"), mismatch.logDescription)
        let appError = AssetLockFailureRecord.describe(
            AssetLockRecoveryService.RecoveryError.failed("Network unreachable"))
        XCTAssertFalse(appError.logDescription.contains("detail="), appError.logDescription)
        let consensus = AssetLockFailureRecord.describe(PlatformWalletError.consensusRejection(
            PlatformConsensusError(code: 10534, kind: .basic), "asset lock transaction has too many inputs"))
        XCTAssertFalse(consensus.logDescription.contains("detail="), consensus.logDescription)
    }

    func testAppErrorIsNamedByTypeAndCase() {
        let record = AssetLockFailureRecord.describe(AssetLockRecoveryService.RecoveryError.notReady)
        XCTAssertEqual(record.errorCase, "RecoveryError.notReady")
        XCTAssertEqual(record.detail, "Wallet is not ready")

        let bare = AssetLockFailureRecord.describe(
            AssetLockRecoveryService.RecoveryError.failed("Network unreachable"))
        XCTAssertEqual(bare.errorCase, "RecoveryError.failed")
        XCTAssertEqual(bare.detail, "Network unreachable")
    }

    /// A Swift struct error: its first mirror child is the stored property
    /// `code`, which is not a case name.
    private struct SampleStructError: LocalizedError {
        let code: Int
        var errorDescription: String? { "sample failure \(code)" }
    }

    func testNonEnumErrorsAreNamedByTheirTypeAlone() {
        let structError = AssetLockFailureRecord.describe(SampleStructError(code: 7))
        XCTAssertEqual(structError.errorCase, "SampleStructError")
        XCTAssertEqual(structError.detail, "sample failure 7")

        // An NSError's description is its whole domain/userInfo dump; it
        // belongs in the detail, never in the searchable case.
        let nsError = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorNotConnectedToInternet,
            userInfo: [NSLocalizedDescriptionKey: "The Internet connection appears to be offline."])
        let record = AssetLockFailureRecord.describe(nsError)
        XCTAssertEqual(record.errorCase, "NSError")
        XCTAssertEqual(record.detail, "The Internet connection appears to be offline.")
    }

    // MARK: failure store

    func testOutPointKeyMatchesThePersistentAssetLockForm() {
        // `PersistentAssetLock.outPointHex` is `<display hex>:<vout>`.
        XCTAssertEqual(AssetLockFailureStore.outPointKey(txidWire: txidWire, vout: 3), "\(txidDisplay):3")
    }

    func testRecordedFailureSurvivesANewStoreInstance() {
        let date = Date(timeIntervalSince1970: 1_761_782_400)
        AssetLockFailureStore(defaults: defaults).record(
            txidWire: txidWire, vout: 0,
            error: PlatformWalletError.assetLockTooManyInputs("too many inputs: 121 (max 100)"),
            at: date)

        // The summary reads it on a later launch, without re-running a retry.
        let reloaded = AssetLockFailureStore(defaults: defaults)
        let stored = reloaded.failure(txidWire: txidWire, vout: 0)
        XCTAssertEqual(stored?.errorCase, "assetLockTooManyInputs")
        XCTAssertEqual(stored?.recordedAt, date)
        XCTAssertEqual(reloaded.allFailures().keys.sorted(), ["\(txidDisplay):0"])
        XCTAssertNil(reloaded.failure(txidWire: txidWire, vout: 1))
    }

    func testLaterFailureReplacesTheEarlierOneForTheSameLock() {
        let store = AssetLockFailureStore(defaults: defaults)
        store.record(txidWire: txidWire, vout: 0, error: AssetLockRecoveryService.RecoveryError.notReady,
                     at: Date(timeIntervalSince1970: 1))
        store.record(txidWire: txidWire, vout: 0,
                     error: PlatformWalletError.assetLockTooManyInputs("too many inputs"),
                     at: Date(timeIntervalSince1970: 2))
        XCTAssertEqual(store.allFailures().count, 1)
        XCTAssertEqual(store.failure(txidWire: txidWire, vout: 0)?.errorCase, "assetLockTooManyInputs")
    }

    func testStoreKeepsOnlyTheNewestEntriesPastItsLimit() {
        let store = AssetLockFailureStore(defaults: defaults, limit: 3)
        for index in 0..<5 {
            store.record(
                AssetLockFailureRecord(errorCase: "unknown", detail: "\(index)",
                                       recordedAt: Date(timeIntervalSince1970: TimeInterval(index))),
                forOutPointKey: "lock\(index):0")
        }
        XCTAssertEqual(store.allFailures().keys.sorted(), ["lock2:0", "lock3:0", "lock4:0"])
        // The cap holds on disk too, not only in the cache.
        XCTAssertEqual(AssetLockFailureStore(defaults: defaults, limit: 3).allFailures().count, 3)
    }

    func testDefaultLimitCoversARestoredWalletsWorkingSet() {
        XCTAssertEqual(AssetLockFailureStore.defaultLimit, 50)
    }

    func testBoundedLeavesASmallMapUntouched() {
        let one = ["a:0": AssetLockFailureRecord(errorCase: "x", detail: "y", recordedAt: Date())]
        XCTAssertEqual(AssetLockFailureStore.bounded(one, limit: 50), one)
    }

    func testWipeForgetsEveryFailure() {
        let store = AssetLockFailureStore(defaults: defaults)
        store.record(txidWire: txidWire, vout: 0, error: AssetLockRecoveryService.RecoveryError.notReady)
        store.resetForWipe()
        XCTAssertTrue(store.allFailures().isEmpty)
        XCTAssertTrue(AssetLockFailureStore(defaults: defaults).allFailures().isEmpty)
    }

    // MARK: export content rule

    func testTrackedLocksAloneMakeAnExportWorthWriting() {
        // The support email attaches app logs loose, so with no SDK session
        // on disk the summary is the only thing its zip can carry.
        XCTAssertTrue(DiagnosticLogExporter.hasContentToExport(
            sessionCount: 0, appLogCount: 0, assetLocks: [record()]))
        XCTAssertTrue(DiagnosticLogExporter.hasContentToExport(
            sessionCount: 1, appLogCount: 0, assetLocks: nil))
        XCTAssertTrue(DiagnosticLogExporter.hasContentToExport(
            sessionCount: 0, appLogCount: 1, assetLocks: []))
    }

    func testNoLogsAndNoLocksIsStillNothingToExport() {
        XCTAssertFalse(DiagnosticLogExporter.hasContentToExport(
            sessionCount: 0, appLogCount: 0, assetLocks: []))
        XCTAssertFalse(DiagnosticLogExporter.hasContentToExport(
            sessionCount: 0, appLogCount: 0, assetLocks: nil))
    }

    // MARK: coordinator resume

    func testRefusalBeforeTheResumeCallKeepsTheStoredPlatformFailure() async {
        // A random outpoint has no SDK row, so whatever the test host's wallet
        // state, the resume stops before the PIN prompt: no manager/wallet, or
        // no drain-row identity for the lock.
        let store = AssetLockFailureStore(defaults: defaults)
        let coordinator = ShieldedTransferCoordinator(failureStore: store)
        let txid = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let platformFailure = store.record(
            txidWire: txid,
            vout: 7,
            error: PlatformWalletError.assetLockTooManyInputs("too many inputs: 121 (max 100)"),
            at: Date(timeIntervalSince1970: 1_755_820_800))

        await coordinator.resumeAssetLock(outPointTxidWire: txid, outPointVout: 7)

        guard case .failed = coordinator.phase, coordinator.lastFailure != nil else {
            return XCTFail("expected a refused resume, got \(coordinator.phase)")
        }
        // The refusal says nothing about the lock, so the reason it is stuck
        // stays what Platform said.
        XCTAssertEqual(store.failure(txidWire: txid, vout: 7), platformFailure)
    }

    func testRefusalBeforeTheResumeCallStoresNothingForAnUntriedLock() async {
        let store = AssetLockFailureStore(defaults: defaults)
        let coordinator = ShieldedTransferCoordinator(failureStore: store)
        let txid = Data((0..<32).map { _ in UInt8.random(in: 0...255) })

        await coordinator.resumeAssetLock(outPointTxidWire: txid, outPointVout: 2)

        guard case .failed = coordinator.phase else {
            return XCTFail("expected a refused resume, got \(coordinator.phase)")
        }
        // Refused before a recipient was decided: no source, and nothing
        // reported as added to the Shielded balance.
        XCTAssertNil(coordinator.lastResumeRecipientSource)
        XCTAssertFalse(coordinator.resumePaidOwnBalanceWithoutRecord)
        XCTAssertNil(store.failure(txidWire: txid, vout: 2))
        XCTAssertTrue(store.allFailures().isEmpty)
    }

    func testRecordFailureStoresTheErrorForTheOutPoint() {
        let store = AssetLockFailureStore(defaults: defaults)
        let recorded = AssetLockRetryLog.recordFailure(
            PlatformWalletError.assetLockTooManyInputs("too many inputs: 121 (max 100)"),
            event: "resume",
            txidWire: txidWire,
            vout: 0,
            fundingTypeRaw: 5,
            statusBeforeRaw: 5,
            store: store)
        XCTAssertEqual(store.failure(txidWire: txidWire, vout: 0), recorded)
        XCTAssertEqual(recorded.errorCase, "assetLockTooManyInputs")
    }

    // MARK: retry log line

    func testRetryLogLineCarriesTxidTypeStatusAndResult() {
        let line = AssetLockRetryLog.line(
            prefix: AssetLockRetryLog.lockRetryPrefix,
            event: "single",
            txidWire: txidWire,
            vout: 0,
            fundingTypeRaw: 5,
            statusBeforeRaw: 5,
            result: "FAILED case=assetLockTooManyInputs")
        XCTAssertEqual(
            line,
            "🔁 LOCK-RETRY :: single txid=\(txidDisplay):0 "
                + "type=5 (assetLockShieldedAddressTopUp) statusBefore=5 (recoveredFromChain) "
                + "FAILED case=assetLockTooManyInputs")
    }

    /// A failed retry reaches the exported file as the typed case, the Error
    /// summary and the wallet error's detail; a refusal with no wallet error
    /// underneath writes no text.
    func testFailedRetryLinesKeepTheWalletDetailAndRefusalsNoText() throws {
        // The simulator keeps log files between runs: a txid of this run
        // only matches the lines this run wrote.
        let runTxidWire = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
        let runTxid = runTxidWire.reversed().map { String(format: "%02x", $0) }.joined()
        // Letters only: the written detail masks every word holding a digit.
        let marker = String((0..<16).map { _ in "abcdefghijklmnopqrstuvwxyz".randomElement()! })
        let error = PlatformWalletError.assetLockTooManyInputs("too many inputs \(marker) value 25000000")
        let refusal = AssetLockRecoveryService.RecoveryError.failed("refused \(marker)")
        let store = AssetLockFailureStore(defaults: defaults)
        AssetLockRetryLog.logFailure(
            error, event: "single", txidWire: runTxidWire, vout: 0, fundingTypeRaw: 5, statusBeforeRaw: 5)
        AssetLockRetryLog.recordFailure(
            error, event: "single", txidWire: runTxidWire, vout: 1, fundingTypeRaw: 5, statusBeforeRaw: 5,
            store: store)
        AssetLockRetryLog.logRefusal(
            refusal, event: "single", txidWire: runTxidWire, vout: 2, fundingTypeRaw: 5, statusBeforeRaw: 5)

        let files = DWLogger.sharedInstance().logFiles()
        let lines = try files.map { try String(contentsOf: $0, encoding: .utf8) }
            .joined(separator: "\n").split(separator: "\n")
        let failed = "FAILED case=assetLockTooManyInputs error=\(AppLogMessage.errorSummary(error)) "
            + "detail=too many inputs \(marker) value <n>"
        XCTAssertFalse(lines.contains { $0.contains(marker) && $0.contains("25000000") })
        let refused = "outcome=refused case=RecoveryError.failed error=\(AppLogMessage.errorSummary(refusal))"
        XCTAssertEqual(lines.filter { $0.contains(marker) }.count, 2, "\(lines.filter { $0.contains(marker) })")
        for (vout, result) in [(0, failed), (1, failed), (2, refused)] {
            XCTAssertEqual(
                lines.filter { $0.contains("txid=\(runTxid):\(vout) ") && $0.hasSuffix(result) }.count, 1,
                "\(vout) \(result)")
        }
    }

    func testBulkPassLineCarriesTheCountAndOutcome() {
        XCTAssertEqual(
            AssetLockRetryLog.bulkLine(count: 3, result: "outcome=cancelled before the first lock"),
            "🔁 LOCK-RETRY :: bulk count=3 outcome=cancelled before the first lock")
    }

    func testRetryLogLineSaysUnknownWhenTheStatusBeforeWasNotRead() {
        let line = AssetLockRetryLog.line(
            prefix: AssetLockRetryLog.shieldPrefix,
            event: "resume",
            txidWire: txidWire,
            vout: 1,
            fundingTypeRaw: 5,
            statusBeforeRaw: nil,
            result: "outcome=completed")
        XCTAssertTrue(line.hasPrefix("🛡️ SHIELD-TX :: resume txid=\(txidDisplay):1 "))
        XCTAssertTrue(line.contains("statusBefore=unknown outcome=completed"))
    }
}
