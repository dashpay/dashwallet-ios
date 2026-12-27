//
//  AppLoggerTests.swift
//  DashWalletTests
//
//  What an `AppLogger` line puts into the exported file log: numbers and
//  Bool as is, other values only when marked public, errors as type and
//  code only.
//

import Combine
import Moya
import SQLite
@testable import SwiftDashSDK
import XCTest
@testable import dashpay

private enum SampleError: Error {
    case failed(path: String)
}

/// Records the flag and text of every log message that holds `marker`, in order; with no
/// marker, of every message.
final class CapturingLogger: DDAbstractLogger, @unchecked Sendable {
    private let marker: String
    private let lock = NSLock()
    private var captured: [DDLogFlag] = []
    private var capturedTexts: [String] = []

    init(marker: String = "") {
        self.marker = marker
        super.init()
    }

    var flags: [DDLogFlag] {
        lock.lock()
        defer { lock.unlock() }
        return captured
    }

    var texts: [String] {
        lock.lock()
        defer { lock.unlock() }
        return capturedTexts
    }

    @objc(logMessage:)
    func log(message logMessage: DDLogMessage) {
        guard marker.isEmpty || logMessage.message.contains(marker) else { return }
        lock.lock()
        captured.append(logMessage.flag)
        capturedTexts.append(logMessage.message)
        lock.unlock()
    }
}

private enum StoreError: Error {
    case error(message: String, code: Int32)
}

private final class SampleResponse {
    let statusCode: Int
    let body = "token=secret"

    init(statusCode: Int) {
        self.statusCode = statusCode
    }
}

private enum ClientError: Error {
    case statusCode(SampleResponse)
}

/// Answers every quote with a provider error and records the origin each request carried.
private final class FailingQuoteProvider: SwapProvider {
    private(set) var origins: [SwapActionOrigin] = []
    /// The code the quote fails with.
    var code: String? = "noRoutesFound"
    var priceUSD = "2"

    var displayName: String { "Failing" }
    var routeAvailabilityChanges: AnyPublisher<SwapDirection, Never> { Empty().eraseToAnyPublisher() }

    func fetchPools() async throws -> [SwapPool] {
        SwapCryptoCurrency.supportedCoins.map { SwapPool(asset: $0.swapAsset, status: "available", assetPriceUSD: priceUSD) }
    }
    func fetchInboundAddresses() async throws -> [SwapInboundAddress] { [] }
    func validateAddress(destination: String, toAsset: String) async -> String? { nil }
    func fetchQuote(
        dashSatoshis: Int64, toAsset: String, destination: String, origin: SwapActionOrigin
    ) async throws -> SwapQuoteResult {
        origins.append(origin)
        return SwapQuoteResult(
            error: code, expectedAmountOut: nil, fees: nil, inboundAddress: nil, memo: nil, executionNetwork: nil)
    }
    func validateBuyOrder(sellAsset: String, sellAmount: String, refundAddress: String) async throws {
        throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "someNewCode"])
    }
    func fetchSwapStatus(txid: String, depositAddress: String?) async throws -> SwapStatusResult {
        throw SwapProviderError.unsupportedBuyOrder
    }
}

private final class OnlineStatus: NetworkStatusProviding {
    var currentStatus: NetworkStatus { .online }
    var isOnline: Bool { true }
    var statusPublisher: AnyPublisher<NetworkStatus, Never> { Empty().eraseToAnyPublisher() }
}

final class AppLoggerTests: XCTestCase {
    func testLiteralIsKept() {
        let message: AppLogMessage = "plain line"
        XCTAssertEqual(message.text, "plain line")
    }

    func testNumbersAndBoolArePublicByDefault() {
        let count = 3
        let fee: UInt64 = 226
        let ratio = 0.5
        let done = true
        let message: AppLogMessage = "count=\(count) fee=\(fee) ratio=\(ratio) done=\(done)"
        XCTAssertEqual(message.text, "count=3 fee=226 ratio=0.5 done=true")
    }

    func testStringIsPrivateByDefault() {
        let address = "yXabc"
        let message: AppLogMessage = "to \(address)"
        XCTAssertEqual(message.text, "to <private>")
    }

    func testOptionalIsPrivateByDefault() {
        let name: String? = "alice"
        let message: AppLogMessage = "name=\(name)"
        XCTAssertEqual(message.text, "name=<private>")
    }

    func testPublicStringIsKept() {
        let network = "testnet"
        let message: AppLogMessage = "on \(network, privacy: .public)"
        XCTAssertEqual(message.text, "on testnet")
    }

    func testPrivateNumberIsRedacted() {
        let balance = 150_000
        let message: AppLogMessage = "balance=\(balance, privacy: .private)"
        XCTAssertEqual(message.text, "balance=<private>")
    }

    func testErrorIsWrittenAsTypeAndCodeOnly() {
        let error: Error = SampleError.failed(path: "/var/mobile/secret.sqlite")
        let message: AppLogMessage = "failed: \(error)"
        XCTAssertFalse(message.text.contains("secret"))
        XCTAssertEqual(message.text, "failed: \(AppLogMessage.errorSummary(error))")
        XCTAssertTrue(message.text.hasPrefix("failed: SampleError.failed "))
    }

    func testNSErrorIsWrittenAsDomainAndCode() {
        let error = NSError(domain: NSCocoaErrorDomain, code: 134_110,
                            userInfo: [NSFilePathErrorKey: "/var/mobile/secret.sqlite"])
        let message: AppLogMessage = "\(error)"
        XCTAssertEqual(message.text, "NSError NSCocoaErrorDomain #134110")
    }

    func testWrappedErrorsAreSummarizedToo() {
        enum Envelope: Error { case transferFailed(Error) }
        let error: Error = Envelope.transferFailed(SampleError.failed(path: "/var/mobile/secret"))
        let summary = AppLogMessage.errorSummary(error)
        XCTAssertTrue(summary.hasPrefix("Envelope.transferFailed "))
        XCTAssertTrue(summary.contains(" ← SampleError.failed "))
        XCTAssertFalse(summary.contains("secret"))
    }

    func testUnderlyingNSErrorIsSummarizedToo() {
        let underlying = NSError(domain: NSPOSIXErrorDomain, code: 28)
        let error = NSError(domain: NSCocoaErrorDomain, code: 134_110,
                            userInfo: [NSUnderlyingErrorKey: underlying])
        XCTAssertEqual(AppLogMessage.errorSummary(error),
                       "NSError NSCocoaErrorDomain #134110 ← NSError NSPOSIXErrorDomain #28")
    }

    func testCaseNameSkipsPayloadAndCustomDescriptions() {
        enum Plain { case idle, failed(String) }
        enum Described: CustomStringConvertible {
            case secret
            var description: String { "leaked" }
        }
        XCTAssertEqual(AppLogMessage.caseName(of: Plain.idle), "idle")
        XCTAssertEqual(AppLogMessage.caseName(of: Plain.failed("/var/mobile/x")), "failed")
        XCTAssertNil(AppLogMessage.caseName(of: Described.secret))
        XCTAssertNil(AppLogMessage.caseName(of: "not an enum"))
    }

    func testErrorLineIsInTheExportedFileWhenTheCallReturns() throws {
        let marker = UUID().uuidString
        AppLogger(category: "app-logger-test").error("export check \(marker, privacy: .public)")

        let files = DWLogger.sharedInstance().logFiles()
        let contents = try files.map { try String(contentsOf: $0, encoding: .utf8) }
        let line = contents.joined().split(separator: "\n").first { $0.contains(marker) }
        XCTAssertNotNil(line)
        XCTAssertTrue(line?.contains("app-logger-test - ERROR export check") ?? false)
    }

    func testPayloadCodeIsKeptWithoutItsMessage() {
        let summary = AppLogMessage.errorSummary(StoreError.error(message: "UNIQUE constraint failed: orders.id", code: 19))
        XCTAssertTrue(summary.hasSuffix(" code=19"))
        XCTAssertFalse(summary.contains("UNIQUE"))
    }

    func testSQLiteFailureSummaryKeepsTheResultCodeWithoutItsMessageOrPath() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("summary-\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let db = try SQLite.Connection(path)

        XCTAssertThrowsError(try db.prepare("SELECT * FROM missing_table")) { error in
            let summary = AppLogMessage.errorSummary(error)
            XCTAssertTrue(summary.hasPrefix("Result.error"), summary)
            XCTAssertTrue(summary.hasSuffix(" code=1"), summary)
            XCTAssertFalse(summary.contains("no such table"), summary)
            XCTAssertFalse(summary.contains("missing_table"), summary)
            XCTAssertFalse(summary.contains(path), summary)
        }
    }

    func testPayloadStatusCodeIsKeptWithoutTheBody() {
        let summary = AppLogMessage.errorSummary(ClientError.statusCode(SampleResponse(statusCode: 401)))
        XCTAssertTrue(summary.hasSuffix(" statusCode=401"))
        XCTAssertFalse(summary.contains("secret"))
    }

    func testOptionalErrorIsWrittenAsTypeAndCodeOnly() {
        let error: Error? = SampleError.failed(path: "/var/mobile/secret.sqlite")
        let message: AppLogMessage = "failed: \(error)"
        XCTAssertEqual(message.text, "failed: \(AppLogMessage.errorSummary(SampleError.failed(path: "")))")
        let none: Error? = nil
        let empty: AppLogMessage = "failed: \(none)"
        XCTAssertEqual(empty.text, "failed: nil")
    }

    func testPrivateErrorIsRedacted() {
        let error: Error = SampleError.failed(path: "x")
        let message: AppLogMessage = "\(error, privacy: .private)"
        XCTAssertEqual(message.text, "<private>")
    }

    // An error whose static type is erased (held in
    // `Any` or an optional) is still written as its summary, never as text.
    func testErasedErrorIsWrittenAsItsSummary() {
        let error = SampleError.failed(path: "/var/mobile/secret.sqlite")
        let summary = AppLogMessage.errorSummary(error)
        let erased: Any = error
        let optional: Error? = error
        let none: Error? = nil

        let publicErased: AppLogMessage = "\(erased, privacy: .public)"
        let publicOptional: AppLogMessage = "\(optional, privacy: .public)"
        let publicNone: AppLogMessage = "\(none, privacy: .public)"
        let defaultErased: AppLogMessage = "\(erased)"
        let privateOptional: AppLogMessage = "\(optional, privacy: .private)"

        XCTAssertEqual(publicErased.text, summary)
        XCTAssertEqual(publicOptional.text, summary)
        XCTAssertEqual(publicNone.text, "nil")
        XCTAssertEqual(defaultErased.text, "<private>")
        XCTAssertEqual(privateOptional.text, "<private>")
    }

    // The file has no level column, so warning, error and
    // fault lines carry a text tag, written once; a fault is in the file
    // when the call returns.
    func testEachLevelIsWrittenOnceWithItsTag() throws {
        let marker = UUID().uuidString
        let logger = AppLogger(category: "app-logger-test")
        logger.info("info \(marker, privacy: .public)")
        logger.notice("notice \(marker, privacy: .public)")
        logger.warning("warning \(marker, privacy: .public)")
        logger.error("error \(marker, privacy: .public)")
        logger.fault("fault \(marker, privacy: .public)")

        // Read right after the fault call, with no flush line in between.
        let files = DWLogger.sharedInstance().logFiles()
        let lines = try files.map { try String(contentsOf: $0, encoding: .utf8) }
            .joined(separator: "\n").split(separator: "\n").filter { $0.contains(marker) }
        for expected in [
            "app-logger-test - info \(marker)",
            "app-logger-test - notice \(marker)",
            "app-logger-test - WARNING warning \(marker)",
            "app-logger-test - ERROR error \(marker)",
            "app-logger-test - FAULT fault \(marker)",
        ] {
            XCTAssertEqual(lines.filter { $0.hasSuffix(expected) }.count, 1, "\(expected) in \(lines)")
        }
        XCTAssertEqual(lines.count, 5, "\(lines)")
    }

    // Debug lines exist in developer builds only. The log level is a
    // compile-time constant of DWLogger.h, so the release side is checked in
    // the source: the release level is Info, and a debug call goes through
    // CocoaLumberjack's debug flag, which Info does not include.
    func testDebugLineIsWrittenInThisDebugBuildOnly() throws {
        let marker = UUID().uuidString
        AppLogger(category: "app-logger-test").debug("debug \(marker, privacy: .public)")
        XCTAssertEqual(try exportedLines(matching: marker).count, 1)

        let header = try sourceText("DashWallet/Sources/Infrastructure/DWLogger.h")
        let release = try XCTUnwrap(
            header.range(of: "#else\nstatic const DDLogLevel ddLogLevel = DDLogLevelInfo;"))
        XCTAssertNotNil(header.range(
            of: "#ifdef DEBUG\nstatic const DDLogLevel ddLogLevel", range: header.startIndex..<release.lowerBound))
        XCTAssertTrue(header.contains("#define DWLogDebug(className, frmt, ...) DDLogDebug("))
        let implementation = try sourceText("DashWallet/Sources/Infrastructure/DWLogger.m")
        XCTAssertTrue(implementation.contains(
            "+ (void)logDebug:(NSString *)message className:(NSString *)className {\n    DWLogDebug("))
    }

    // Each level reaches CocoaLumberjack with its own flag. A
    // debug line carries the debug flag, which the release level (Info, see
    // above) leaves out; written through the info flag it would be in a
    // release build's file.
    func testEachLevelReachesTheLogWithItsFlag() {
        let marker = UUID().uuidString
        let capture = CapturingLogger(marker: marker)
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }

        let logger = AppLogger(category: "app-logger-test")
        logger.debug("debug \(marker, privacy: .public)")
        logger.info("info \(marker, privacy: .public)")
        logger.notice("notice \(marker, privacy: .public)")
        logger.warning("warning \(marker, privacy: .public)")
        logger.error("error \(marker, privacy: .public)")
        logger.fault("fault \(marker, privacy: .public)")
        DDLog.flushLog()

        XCTAssertEqual(capture.flags, [.debug, .info, .info, .warning, .error, .error])
    }

    // A consensus rejection adds its code and kind, never Platform's text.
    func testConsensusRejectionAddsItsCodeAndKind() {
        let error = PlatformWalletError.consensusRejection(
            PlatformConsensusError(code: 10534, kind: .basic), "asset lock transaction has too many inputs")
        let summary = AppLogMessage.errorSummary(error)
        XCTAssertTrue(summary.contains("consensus code=10534 kind=basic"), summary)
        XCTAssertFalse(summary.contains("asset lock transaction"), summary)
    }

    // An SDK consensus rejection keeps its code and
    // kind too, at the top and when wrapped; App Connect lines write the kind.
    func testSDKConsensusRejectionAddsItsCodeAndKind() {
        enum Envelope: Error { case wrap(Error) }
        let sdkError = SDKError.consensusRejection(
            PlatformConsensusError(code: 40100, kind: .state), "identity 9f3b… nonce is out of range")
        for error in [sdkError as Error, Envelope.wrap(sdkError)] {
            let summary = AppLogMessage.errorSummary(error)
            XCTAssertTrue(summary.contains("consensus code=40100 kind=state"), summary)
            XCTAssertFalse(summary.contains("nonce"), summary)
        }
        let walletError = PlatformWalletError.consensusRejection(
            PlatformConsensusError(code: 10534, kind: .basic), "too many inputs")
        XCTAssertTrue(
            AppLogMessage.errorSummary(Envelope.wrap(walletError)).contains("consensus code=10534 kind=basic"))

        let appConnect = AppConnectWriteExecutor.logDescription(of: sdkError)
        XCTAssertTrue(appConnect.contains("code=40100 kind=state"), appConnect)
        XCTAssertFalse(appConnect.contains("nonce"), appConnect)
    }

    // The error and up to three wrapped errors; the fourth is dropped.
    func testWrappedChainDeeperThanThreeIsCutAtThree() {
        enum Envelope: Error { case wrap(Error) }
        let innermost = SampleError.failed(path: "x")
        let error: Error = Envelope.wrap(Envelope.wrap(Envelope.wrap(Envelope.wrap(innermost))))
        let summary = AppLogMessage.errorSummary(error)
        XCTAssertEqual(summary.components(separatedBy: " ← ").count, 4, summary)
        XCTAssertFalse(summary.contains("SampleError"), summary)
    }

    // The Error summary itself carries the keychain
    // status, at the top and when wrapped, so every line that writes the
    // error tells two keychain failures apart.
    func testKeychainFailuresShowTheirStatusInTheSummary() {
        typealias CleanupError = SwiftDashSDKKeyMigrator.LegacyMnemonicCleanupError
        let notAvailable: Error = WalletStorageError.keychainError(-25291)
        let locked: Error = WalletStorageError.keychainError(-25308)
        let wrapped: Error = SwiftDashSDKHost.HostError.mnemonicPersistenceFailed(locked)
        let legacy: Error = CleanupError.keychainRead(errSecItemNotFound)

        XCTAssertTrue(AppLogMessage.errorSummary(notAvailable).hasSuffix(" status=-25291"))
        XCTAssertTrue(AppLogMessage.errorSummary(locked).hasSuffix(" status=-25308"))
        let wrappedSummary = AppLogMessage.errorSummary(wrapped)
        XCTAssertTrue(wrappedSummary.hasSuffix(" status=-25308"), wrappedSummary)
        XCTAssertTrue(AppLogMessage.errorSummary(legacy).hasSuffix(" status=-25300"))
        XCTAssertFalse(AppLogMessage.errorSummary(WalletStorageError.mnemonicNotFound).contains("status="))
        XCTAssertFalse(AppLogMessage.errorSummary(CleanupError.mnemonicRead).contains("status="))

        // The KEYMIG line writes the status once, through the summary.
        let line = SwiftDashSDKKeyMigrator.enumerationFailedLine(legacy, during: "launch probe").text
        let legacySummary = AppLogMessage.errorSummary(legacy)
        XCTAssertEqual(line, "🔑 KEYMIG :: DashSync mnemonic enumeration failed during launch probe: \(legacySummary)")
        XCTAssertEqual(line.components(separatedBy: "status=").count, 2, line)
    }

    // Keychain lines that wrote a code list or only a
    // count write the error summary, which carries the status.
    func testKeychainLinesWithoutTheSummaryNowWriteIt() throws {
        let host = "DashWallet/Sources/Infrastructure/SwiftDashSDK/SwiftDashSDKHost.swift"
        let fragments = ["HOST wallet-presence keychain read failed", "HOST mnemonic keychain enumeration failed"]
        for fragment in fragments {
            let line = try sourceLine(host, containing: fragment)
            XCTAssertTrue(writesErrorSummary(line), line)
        }
        let skip = try sourceText("DashWallet/Sources/UI/Menu/Security/RecoveryPhraseFlow.swift")
        XCTAssertTrue(skip.contains("skippedErrors.map(AppLogMessage.errorSummary)"))
        for path in [host, "DashWallet/Sources/UI/Menu/Security/Wallets/WalletsViewModel.swift",
                     "DashWallet/Sources/Infrastructure/SwiftDashSDK/SwiftDashSDKKeyMigrator.swift"] {
            XCTAssertFalse(try sourceText(path).contains("keychainStatus(of:"), path)
        }
    }

    // A Financial amount (a balance or a payment amount) is written as
    // <private>; fees and counts stay visible.

    #if DASHPAY
    func testPayToContactAmountIsRedactedInTheExportedFile() async throws {
        // Unique per run: the simulator keeps the log files between runs.
        let amount = UInt64.random(in: 100_000_000_000...999_999_999_999)
        let contactId = Data(UUID().uuidString.utf8)
        let recipient = ContactPaymentRecipient(
            identityId: contactId, displayName: "c", walletId: Data(repeating: 0xEE, count: 32),
            ownerIdentityId: Data(repeating: 0xDD, count: 32), network: .testnet)
        // A contact with an unknown earlier outcome is refused right after
        // the line is written, before any PIN prompt.
        WalletSendService.shared.unknownContactPaymentOutcomes.record(
            scope: .init(recipient), contactIdentityId: contactId)

        try await assertRedactedInExport(":: pay-to-contact preparing — <private> duffs", amounts: [amount]) {
            _ = try? await WalletSendService.shared.prepareContactPayment(
                contactIdentityId: contactId, amount: amount, recipient: recipient)
        }
        XCTAssertFalse(try exportedLines(matching: "pay-to-contact preparing").contains { $0.contains(String(amount)) })
    }

    /// Lines no unit test can drive without a new seam (SDK host, SPV
    /// callbacks): checked in the source instead (owner decision, 2026-11-18).
    func testWalletAndSendAmountsAreMarkedPrivate() throws {
        let send = "DashWallet/Sources/Models/Transactions/WalletSendService.swift"
        let state = "DashWallet/Sources/Infrastructure/SwiftDashSDK/SwiftDashSDKWalletState.swift"
        try assertPrivate(
            "DashWallet/Sources/Infrastructure/SwiftDashSDK/SwiftDashSDKCoinJoinBalanceReader.swift",
            line: "CJBAL :: coinjoin spendable balance", values: ["total"])
        try assertPrivate(send, line: "preparing CoinJoin sweep", values: ["amount", "Double(amount) / 1e8"])
        try assertPrivate(send, line: "sweep returned no transactions for", values: ["amount"])
        try assertPrivate(send, line: "post-sweep CoinJoin balance", values: ["post", "amount"])
        try assertPrivate(
            "DashWallet/Sources/Infrastructure/SwiftDashSDK/Identity/DWCurrentUserIdentityInfo.swift",
            line: "refreshed identity balance", values: ["balance"])
        try assertPrivate(state, line: "platformPaymentCredits=\\(", values: ["total"])
        try assertPrivate(state, line: "pooledSpendableDuffs=\\(", values: ["duffs"])
        try assertPrivate(state, line: "coinJoinBalanceDuffs=\\(", values: ["duffs"])

        let watch = try sourceLine(
            "DashWallet/Sources/AppleWatch/DWPhoneWCSessionManager.m", containing: "watch requested a qr code")
        XCTAssertFalse(watch.contains("amount"), watch)
    }

    /// Each route writes its line, then stops at the missing SDK wallet in
    /// the test host or, when an earlier test left one there, at the
    /// authorizer, which always refuses: no route can spend, and none waits
    /// for a PIN prompt.
    @MainActor
    func testShieldedTransferAmountsAreRedactedInTheExportedFile() async throws {
        let suiteName = "AppLoggerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        func coordinator() -> ShieldedTransferCoordinator {
            ShieldedTransferCoordinator(
                failureStore: AssetLockFailureStore(defaults: defaults),
                authorize: { throw DWIdentityAuthorizer.AuthError.failed })
        }
        func randomAmount() -> UInt64 { UInt64.random(in: 100_000_000_000...999_999_999_999) }

        let shield = randomAmount()
        try await assertRedactedInExport(
            ":: shield route amount=<private> credits external=false", amounts: [shield]) {
            await coordinator().performShield(amountCredits: shield)
        }
        let withdraw = randomAmount()
        try await assertRedactedInExport(
            ":: withdraw route amount=<private> credits external=false", amounts: [withdraw]) {
            await coordinator().performWithdraw(amountCredits: withdraw)
        }
        let unshield = randomAmount()
        try await assertRedactedInExport(
            ":: unshield route amount=<private> credits external=false", amounts: [unshield]) {
            await coordinator().performUnshield(amountCredits: unshield)
        }
        let transfer = randomAmount()
        try await assertRedactedInExport(":: shielded→shielded send amount=<private> credits", amounts: [transfer]) {
            await coordinator().performShieldedTransfer(
                amountCredits: transfer, recipientRaw43: Data(repeating: 1, count: 43))
        }
        let recipient = randomAmount()
        let lock = recipient + 1_000_000
        try await assertRedactedInExport(
            ":: core→platform fund route recipient=<private> lock=<private>", amounts: [recipient, lock]) {
            await coordinator().performFundPlatform(recipientAmountDuffs: recipient, lockValueDuffs: lock, maxFeeDuffs: 30_000)
        }
        let assetLock = randomAmount()
        try await assertRedactedInExport(":: asset-lock route funding=bip44 external=false", amounts: [assetLock]) {
            await coordinator().performAssetLock(funding: .bip44(recipientAmountDuffs: assetLock, maxFeeDuffs: 30_000))
        }
    }

    /// Lines past an SDK wallet or a Platform address sync in the test host.
    /// The invitation status line carries no amount at all.
    func testPlatformAndCoinJoinAmountsAreMarkedPrivate() throws {
        let platform = "DashWallet/Sources/Infrastructure/SwiftDashSDK/PlatformAddressSyncCoordinator.swift"
        try assertPrivate(platform, line: "PLATFORM-SEND :: →", values: ["amount"])
        try assertPrivate(platform, line: "PLATFORM-WITHDRAW :: amount=", values: ["amountCredits"])
        try assertPrivate(platform, line: "PLATFORM-FUND :: core → platform recipient=",
                          values: ["recipientAmountDuffs", "lockValueDuffs"])
        try assertPrivate(
            "DashWallet/Sources/Models/CoinJoin/CoinJoinRecovery.swift",
            line: "CJRECOV :: sweep prompt deferred at", values: ["balanceDuffs"])
    }

    /// Written before the coordinator runs, so also for a name that is never
    /// registered (a cancelled PIN, an abandoned sheet): no username, requested
    /// or companion, may reach the export from these lines.
    func testRegistrationBridgeLinesWriteNoUsername() throws {
        let text = try sourceText(
            "DashWallet/Sources/Infrastructure/SwiftDashSDK/Identity/DWIdentityRegistrationBridge.swift")
        let lines = text.split(separator: "\n").filter { $0.contains("IDENT-BRIDGE ::") }
        XCTAssertGreaterThanOrEqual(lines.count, 5)
        for line in lines {
            for name in ["username", "temporary", "temporaryUsername"] {
                XCTAssertFalse(line.contains("\\(\(name), privacy: .public)"), String(line))
                XCTAssertFalse(line.contains("\\(\(name) ?? "), String(line))
            }
        }
    }

    /// The coordinator's entry lines also run before authorization (start,
    /// retry, purchase, a rejected pairing), so they write no name either;
    /// its lines after authorization keep the label.
    func testRegistrationCoordinatorLinesBeforeAuthorizationWriteNoUsername() throws {
        let coordinator = "DashWallet/Sources/Infrastructure/SwiftDashSDK/Identity/DWIdentityRegistrationCoordinator.swift"
        for fragment in [
            "IDENT-COORD :: startCreateUsername", "IDENT-COORD :: invalid temporary username pairing",
            "IDENT-COORD :: retry", "IDENT-COORD :: startPurchaseUsername",
        ] {
            let line = try sourceLine(coordinator, containing: fragment)
            for name in ["username", "name", "temporaryUsername"] {
                XCTAssertFalse(line.contains("\\(\(name), privacy: .public)"), line)
                XCTAssertFalse(line.contains("\\(\(name) ?? "), line)
            }
        }
    }

    /// `logSweepBroadcast` already writes each accepted chunk's txid; the
    /// bookkeeping line only says how many were recorded.
    func testSweepRecordLineWritesTheCountOnly() throws {
        let line = try sourceLine(
            "DashWallet/Sources/Models/Transactions/WalletSendService.swift",
            containing: "sweep txid(s) in CoinJoinWithdrawalStore")
        XCTAssertFalse(line.contains("hexes"), line)
        XCTAssertFalse(line.contains("joined("), line)
    }

    /// Written only while an SDK wallet is bound, so a source check rather
    /// than an export test.
    func testAssetLockInputLineWritesNoAmount() throws {
        let line = try sourceLine(
            "DashWallet/Sources/Infrastructure/SwiftDashSDK/AssetLockInputPolicy.swift",
            containing: "ASSET-LOCK-INPUTS :: amount=")
        XCTAssertTrue(line.contains(#""<private>""#), line)
        XCTAssertFalse(line.contains("amountDuffs.map"), line)
        XCTAssertFalse(line.contains("String.init"), line)
    }

    /// The SPV and Platform address coordinators keep an English reason for
    /// their last error, which a failed network switch writes to the export.
    func testCoordinatorErrorLogReasonsHoldNoErrorText() throws {
        for path in [
            "DashWallet/Sources/Infrastructure/SwiftDashSDK/SwiftDashSDKSPVCoordinator.swift",
            "DashWallet/Sources/Infrastructure/SwiftDashSDK/PlatformAddressSyncCoordinator.swift",
        ] {
            let lines = try sourceText(path).components(separatedBy: "\n")
            var reasons: [String] = []
            for (index, line) in lines.enumerated() {
                guard let range = line.range(of: #"(\blog:|LogReason =)\s*"#, options: .regularExpression) else { continue }
                var reason = String(line[range.upperBound...])
                // The value can start on the next line.
                if reason.trimmingCharacters(in: .whitespaces).isEmpty, index + 1 < lines.count {
                    reason = lines[index + 1]
                }
                reasons.append(reason)
            }
            XCTAssertGreaterThan(reasons.count, 3, path)
            for reason in reasons {
                XCTAssertFalse(reason.contains("String(describing:"), "\(path): \(reason)")
                XCTAssertFalse(reason.contains("localizedDescription"), "\(path): \(reason)")
                XCTAssertFalse(reason.contains("errorMessage"), "\(path): \(reason)")
                // Only an Error summary may be interpolated: `\(error)` here
                // is plain string interpolation and writes the error's text.
                XCTAssertEqual(
                    reason.components(separatedBy: #"\("#).count,
                    reason.components(separatedBy: #"\(AppLogMessage.errorSummary("#).count,
                    "\(path): \(reason)")
            }
        }
    }

    /// Lines written after a PIN prompt or an SDK fee estimate.
    func testTransferWithdrawalAndPurchaseAmountsAreMarkedPrivate() throws {
        let shielded = "DashWallet/Sources/UI/Payments/InternalTransfer/Shielded/ShieldedTransferCoordinator.swift"
        try assertPrivate(shielded, line: "fee-on-top lock recipient=", values: ["recipientAmountDuffs", "lockDuffs"])
        try assertPrivate(shielded, line: "platform→core withdraw route amount=", values: ["amountCredits"])
        try assertPrivate(shielded, line: "platform→platform send amount=", values: ["amountCredits"])
        try assertPrivate(
            "DashWallet/Sources/UI/Menu/Tools/Masternode Withdrawal/EvonodeWithdrawalViewModel.swift",
            line: "EVONODE :: withdrawing", values: ["credits"])
        try assertPrivate(
            "DashWallet/Sources/Infrastructure/SwiftDashSDK/UsernameMarketplaceService.swift",
            line: "MARKET :: purchased", values: ["expectedPriceCredits"])
    }

    /// Identity-registration lines keep the #1155 values except Financial
    /// amounts; the coordinator needs a live identity to reach them.
    func testIdentityRegistrationAmountsAreMarkedPrivate() throws {
        let coordinator = "DashWallet/Sources/Infrastructure/SwiftDashSDK/Identity/DWIdentityRegistrationCoordinator.swift"
        try assertPrivate(coordinator, line: ") identityFundingDuffs=", values: ["requiredIdentityFundingDuffs"])
        try assertPrivate(coordinator, line: "IDENT-COORD :: PP inputs=", values: ["targetCredits"])
        try assertPrivate(
            coordinator, line: "IDENT-COORD :: existing identity requiredCredits=",
            values: ["requiredCredits", "heldCredits", "topUpDuffs"])
        // Whether a top-up was authorized is not an amount: `none` stays visible.
        let existing = try sourceLine(coordinator, containing: "IDENT-COORD :: existing identity requiredCredits=")
        XCTAssertTrue(
            existing.contains(
                #"authorized=\(plan.authorizedDuffs == nil ? "none" : AppLogMessage.redacted, privacy: .public)"#),
            existing)
        try assertPrivate(coordinator, line: "IDENT-COORD :: shielded create denomination=", values: ["denomination"])
        try assertPrivate(coordinator, line: "IDENT-COORD :: existing identity topped up by", values: ["topUpDuffs"])
        try assertPrivate(coordinator, line: "IDENT-COORD :: startPurchaseUsername", values: ["priceCredits"])
        try assertPrivate(coordinator, line: "IDENT-COORD :: purchase top-up shortfallDuffs=", values: ["shortfallDuffs"])
        try assertPrivate(coordinator, line: "IDENT-COORD :: purchased", values: ["priceCredits"])
    }

    // Across every app log line, a public wallet, identity or contact
    // id is an Identifier prefix, and an address, a destination, a profile
    // field or the invitation scope key is never public (a masternode's
    // `displayName` is its type and index; a gift-card provider's is its fixed
    // brand name, "CTX" or "PiggyCards"). The lines sit past
    // an SDK wallet or identity in the test host, so the rule is checked in
    // the source.
    func testIdsArePrefixesAndAddressesProfileFieldsAndScopeKeyAreNeverPublic() throws {
        let publicValue = try NSRegularExpression(
            pattern: #"\\\(((?:[^()]|\((?:[^()]|\([^()]*\))*\))*?), privacy: \.public\)"#)
        func matches(_ pattern: String, _ text: String) -> Bool {
            text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        var violations: [String] = []
        for (path, text) in try appSources() {
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let line = String(line)
                let range = NSRange(line.startIndex..., in: line)
                let values = publicValue.matches(in: line, range: range)
                    .compactMap { Range($0.range(at: 1), in: line).map { String(line[$0]) } }
                for value in values {
                    let isFlagOrCount = matches(#"count|isEmpty|!= nil|== nil"#, value)
                    let isId = matches(#"wallet_?id|identity_?id|contact_?id|recipientId|base58"#, value)
                    let isSensitive = matches(
                        #"address(?!Index)|destination|storageKey|(?<!node\.)(?<!provider\.)displayName|publicMessage|avatarUrl"#, value)
                    if isId, !value.contains("prefix("), !isFlagOrCount {
                        violations.append("\(path):\(index + 1) full id: \(value)")
                    }
                    if isSensitive, !isFlagOrCount {
                        violations.append("\(path):\(index + 1) public: \(value)")
                    }
                }
            }
        }
        XCTAssertEqual(violations, [])
    }

    // The line families support searches by tag keep it; lines that
    // had no tag on develop (955db4018) are listed.
    func testMarkerLineFamiliesKeepTheirTags() throws {
        struct Family {
            let path: String
            let tags: [String]
            var untagged: [String] = []
        }
        let sdk = "DashWallet/Sources/Infrastructure/SwiftDashSDK/"
        let families = [
            Family(path: sdk + "Identity/DWIdentityRegistrationCoordinator.swift", tags: ["🪪 IDENT-COORD ::"],
                   untagged: ["DPNS completed in original context", "Legacy contest ownership is still unknown"]),
            Family(path: sdk + "SwiftDashSDKTransactionSender.swift", tags: ["💸 TXSEND ::"]),
            Family(path: sdk + "SwiftDashSDKSPVCoordinator.swift", tags: ["🛰️ SPVCOORD ::", "🛰️ SPV-RESYNC ::"]),
            Family(path: sdk + "SwiftDashSDKKeyMigrator.swift", tags: ["🔑 KEYMIG ::"]),
        ]
        let call = try NSRegularExpression(pattern: #"\b[Ll]ogger\.(?:info|debug|notice|warning|error|fault)\(\s*""#)
        for family in families {
            let text = try sourceText(family.path)
            let starts = call.matches(in: text, range: NSRange(text.startIndex..., in: text))
                .compactMap { Range($0.range, in: text).map { String(text[$0.upperBound...].prefix(60)) } }
            XCTAssertGreaterThan(starts.count, 10, family.path)
            let offTag = starts.filter { start in
                !family.tags.contains { start.hasPrefix($0) } && !family.untagged.contains { start.hasPrefix($0) }
            }
            XCTAssertEqual(offTag, [], family.path)
        }
        // Identity registration keeps the #1155 values that are not amounts.
        let identity = try sourceText(families[0].path)
        XCTAssertTrue(identity.contains(#"IDENT-COORD :: contested=\(isContestedSubmission, privacy: .public) "#
            + #"label=\(username, privacy: .public)""#))
        XCTAssertTrue(identity.contains(#"source=\(plan.source.logLabel, privacy: .public)""#))
    }

    // A refused or unconfirmed broadcast keeps the full txid and the
    // network's reason as returned.
    func testBroadcastLinesKeepTheFullTxidAndTheReason() {
        let txid = String(repeating: "ab", count: 32)
        let hash = String(repeating: "cd", count: 32)
        let reason = "mandatory-script-verify-flag-failed (Signature must be zero for failed CHECK(MULTI)SIG operation)"
        XCTAssertEqual(
            SwiftDashSDKTransactionSender.broadcastLine(.rejected(txid: txid, reason: reason), displayHash: hash).text,
            "💸 TXSEND :: broadcast rejected — sdkTxid=\(txid) txHash=\(hash) reason=\(reason)")
        let unknown = CoreTransactionBroadcastOutcome.unknown(txid: txid, reason: "timeout")
        XCTAssertEqual(
            SwiftDashSDKTransactionSender.broadcastLine(unknown, displayHash: hash).text,
            "💸 TXSEND :: broadcast unknown — sdkTxid=\(txid) txHash=\(hash) reason=timeout")
        XCTAssertEqual(
            SwiftDashSDKTransactionSender.broadcastLine(.accepted(txid: txid), displayHash: hash).text,
            "💸 TXSEND :: broadcast accepted — sdkTxid=\(txid) txHash=\(hash)")
    }

    func testFeesAndFlagsStayVisible() throws {
        let line = try sourceLine(
            "DashWallet/Sources/Models/Transactions/WalletSendService.swift",
            containing: "pay-to-contact prepared, fee")
        XCTAssertTrue(line.contains("\\(payment.feeDuffs, privacy: .public)"), line)
        // `external` says whose address is paid, not an amount.
        let withdraw = try sourceLine(
            "DashWallet/Sources/UI/Payments/InternalTransfer/Shielded/ShieldedTransferCoordinator.swift",
            containing: "platform→core withdraw route amount=")
        XCTAssertTrue(withdraw.contains("external=\\(destinationOverride != nil)"), withdraw)
    }

    // MARK: - Helpers

    /// Lines of the exported log files that contain `fragment`, read after a
    /// synchronous error line so every earlier line is in the file.
    private func exportedLines(matching fragment: String) throws -> [Substring] {
        AppLogger(category: "app-logger-test").error("flush \(UUID().uuidString, privacy: .public)")
        let files = DWLogger.sharedInstance().logFiles()
        let contents = try files.map { try String(contentsOf: $0, encoding: .utf8) }
        return contents.joined(separator: "\n").split(separator: "\n").filter { $0.contains(fragment) }
    }

    /// `run` writes exactly one `expected` line, and no
    /// exported line holds any of `amounts` (each is unique per run, so any
    /// line of the flow that wrote it shows up, not only `expected`).
    private func assertRedactedInExport(
        _ expected: String, amounts: [UInt64],
        file: StaticString = #filePath, line: UInt = #line,
        run: () async -> Void
    ) async throws {
        // Counted as written, not in the rolling files, where rotation can
        // drop an older matching line while `run` is going.
        let capture = CapturingLogger(marker: expected)
        DDLog.add(capture, with: .all)
        await run()
        DDLog.flushLog()
        DDLog.remove(capture)
        XCTAssertEqual(capture.flags.count, 1, expected, file: file, line: line)
        for amount in amounts {
            let leaks = try exportedLines(matching: String(amount))
            XCTAssertTrue(leaks.isEmpty, "\(amount) written: \(leaks)", file: file, line: line)
        }
    }

    // A name that may never have been submitted
    // stays out of the Log export — the form and marketplace checks, the
    // contest bookmark made before the write, and its reconciliation.
    func testLinesAboutANameNotSubmittedYetWriteNoName() throws {
        let sdk = "DashWallet/Sources/Infrastructure/SwiftDashSDK/"
        let precheck = try sourceLine(
            sdk + "UsernameMarketplaceService.swift", containing: "MARKET :: contest precheck unavailable")
        XCTAssertFalse(precheck.contains("\\(label"), precheck)

        let bookmarks = try sourceText(sdk + "Identity/DWContestedNameStatusService.swift")
            .split(separator: "\n").map(String.init)
            .filter { $0.contains("CONTEST-SVC :: recordSubmission") || $0.contains("CONTEST-SVC :: clearPending") }
        XCTAssertEqual(bookmarks.count, 3)
        for line in bookmarks {
            XCTAssertFalse(line.contains("\\(canonical"), line)
            XCTAssertFalse(line.contains("canonicalLabel(label)"), line)
        }

        let coordinator = try sourceText(sdk + "Identity/DWIdentityRegistrationCoordinator.swift")
            .split(separator: "\n").map(String.init)
        let provisional = ["lookup failed (retry on next trigger)", "not visible yet after an unknown result", "was never submitted"]
        for fragment in provisional {
            let lines = coordinator.filter { $0.contains("IDENT-COORD :: provisional") && $0.contains(fragment) }
            XCTAssertEqual(lines.count, 1, fragment)
            for line in lines { XCTAssertFalse(line.contains("\\(label"), line) }
        }
    }

    // The username form's legacy lines write no draft
    // name, no required cost, no spendable balance and no error text.
    func testUsernameFormLinesWriteNoNameCostOrBalance() throws {
        let text = try sourceText("DashWallet/Sources/UI/DashPay/Setup/CreateUsername/CreateUsernameViewModel.swift")
        let start = try XCTUnwrap(text.range(of: "\"CreateUsername: checking"))
        let end = try XCTUnwrap(text.range(of: "judging", range: start.upperBound..<text.endIndex))
        let check = String(text[start.lowerBound..<end.upperBound])
        for value in ["\\(username)", "\\(requiredCost)", "\\(coreSpendableDuffs)"] {
            XCTAssertFalse(check.contains(value), check)
        }
        let path = "DashWallet/Sources/UI/DashPay/Setup/CreateUsername/CreateUsernameViewModel.swift"
        let refused = try sourceLine(path, containing: "refused over the asset-lock input limit")
        XCTAssertFalse(refused.contains("\\(submittedUsername)"), refused)
        for fragment in ["\"CreateUsername: purchase failed", "\"CreateUsername: invitation claim refused"] {
            let line = try sourceLine(path, containing: fragment)
            XCTAssertTrue(writesErrorSummary(line), line)
            XCTAssertFalse(line.contains("localizedDescription") || line.contains("String(describing: error)"), line)
        }
        let contest = try sourceLine(path, containing: "is in an active vote")
        XCTAssertFalse(contest.contains("\\(username)"), contest)
        let failed = try sourceLine(path, containing: "\"CreateUsername: registration failed")
        XCTAssertFalse(failed.contains("\\(username)"), failed)
        XCTAssertFalse(failed.contains("\\(raw)"), failed)
        XCTAssertTrue(writesErrorSummary(failed), failed)
    }

    // Legacy DWLogger / DWLog lines take a finished
    // string, so no privacy marker applies; none of them may write a balance,
    // a payment amount or an address.
    func testLegacyDirectLinesWriteNoAmount() throws {
        let sources = "DashWallet/Sources/"
        struct Check {
            let path: String
            let fragment: String
            let forbidden: [String]
        }
        let swap = "UI/Swap/SwapFlowCoordinator.swift"
        let checks = [
            Check(path: "UI/Home/Views/HomeViewModel.swift", fragment: "sweep dialog check",
                  forbidden: ["\\(balance)", "kOneDash"]),
            Check(path: "UI/Home/HomeViewController.swift", fragment: "sweep invoked from Home popup",
                  forbidden: ["\\(amount)"]),
            Check(path: "UI/Menu/Settings/SettingsMenuViewModel.swift", fragment: "sweep invoked from Settings menu",
                  forbidden: ["\\(coinJoinLeftoverFormatted)"]),
            Check(path: "UI/Menu/Tools/ToolsMenuViewModel.swift", fragment: "sweep invoked from Tools menu",
                  forbidden: ["\\(coinJoinLeftoverFormatted)"]),
            Check(path: "UI/Home/Views/CoinJoinMoveFunds/CoinJoinMoveFundsViewModel.swift",
                  fragment: "\"CoinJoin UTXOs n=", forbidden: ["totalDuffs"]),
            Check(path: "UI/Payments/Receive/Models/DWReceiveModel.m", fragment: "DWReceiveModel: Received",
                  forbidden: ["total"]),
            Check(path: swap, fragment: "Swap: Buy receive", forbidden: ["sellAmount", "depositAddress"]),
        ]
        for check in checks {
            let line = try sourceLine(sources + check.path, containing: check.fragment)
            for value in check.forbidden {
                XCTAssertFalse(line.contains(value), "\(check.path): \(line)")
            }
        }
    }

    // No gift-card log line writes a price, a quote, a card value or the
    // order's payment note, also for a purchase the buyer declines. The rule
    // over every DWLogger call of the DashSpend views and services; the
    // events themselves stay logged.
    func testGiftCardLinesWriteNoAmount() throws {
        let folders = ["DashWallet/Sources/UI/Explore Dash/Views/DashSpend/",
                       "DashWallet/Sources/Models/Explore Dash/Services/DashSpend/"]
        let forbidden = ["amount", "price", "value", "duff", "fiat", "note", "requested", "confirmed", "quote"]
        var calls: [String] = []
        for (path, text) in try appSources() where folders.contains(where: { path.hasPrefix($0) }) {
            var rest = text[...]
            while let start = rest.range(of: "DWLogger.log") {
                var depth = 0
                var end = start.upperBound
                for index in rest[start.upperBound...].indices {
                    if rest[index] == "(" { depth += 1 }
                    if rest[index] == ")" { depth -= 1 }
                    end = rest.index(after: index)
                    if depth == 0, rest[index] == ")" { break }
                }
                calls.append("\(path): \(rest[start.lowerBound..<end])")
                rest = rest[end...]
            }
        }
        let offenders = calls.filter { call in
            call.components(separatedBy: "\\(").dropFirst()
                .map { $0.prefix(while: { $0 != ")" }).lowercased() }
                .contains { name in forbidden.contains { name.contains($0) } }
        }
        XCTAssertEqual(offenders, [], offenders.joined(separator: "\n"))
        for event in ["Gift card price changed", "Gift card price change accepted",
                      "Attempting to purchase gift card", "Gift card saved"] {
            XCTAssertTrue(calls.contains { $0.contains(event) }, event)
        }
    }

    // A purchase that fails outside DashSpend's own errors (build, sign, auth) writes the
    // Error summary: the wallet's text can name the available and required amounts.
    func testGiftCardPurchaseFailureWritesTheErrorSummary() throws {
        let line = try sourceLine("DashWallet/Sources/UI/Explore Dash/Views/DashSpend/DashSpendPayViewModel.swift",
                                  containing: "\"Gift card purchase failed with error")
        XCTAssertTrue(writesErrorSummary(line), line)
        XCTAssertFalse(line.contains("localizedDescription"), line)
    }

    /// Marker lines keep their tag on the legacy logger (support greps them
    /// as before) and carry the Error summary captured with the error (AC-08).
    func testMarkerLinesStayOnTheLegacyLoggerWithTheErrorSummary() throws {
        let markers = [
            ("DashWallet/Sources/Infrastructure/SwiftDashSDK/Identity/DWCurrentUserIdentityInfo.swift",
             #"DWLogger.log("\(logTag) failed after \(elapsedMs())ms: \(AppLogMessage.errorSummary(error))")"#),
            ("DashWallet/Sources/Infrastructure/SwiftDashSDK/AssetLockRecoveryService.swift",
             #"DWLogger.log("LOCK-RETRY bulk aborted — authentication failed: \(AppLogMessage.errorSummary(error))")"#),
        ]
        for (path, call) in markers {
            XCTAssertTrue(try sourceText(path).contains(call), "\(path): \(call)")
        }
        // The shielded refresh failure line writes the summary taken where the error was caught.
        let shield = try sourceText("DashWallet/Sources/Infrastructure/SwiftDashSDK/PlatformAddressSyncCoordinator.swift")
        XCTAssertNotNil(shield.range(
            of: #"DWLogger\.log\(\s*"🛡️ SHIELD-TX-REFRESH \[\\\(refreshID\)\] failed in .*: \\\(errorDescription\)"\)"#,
            options: .regularExpression))
        XCTAssertTrue(shield.contains("errorDescription: AppLogMessage.errorSummary(error)"))
    }

    // The kept SHIELD-TX-REFRESH failure line carries the Error
    // summary of the snapshot build, not the error's description.
    func testShieldRefreshFailureCarriesTheErrorSummary() throws {
        let text = try sourceText("DashWallet/Sources/Infrastructure/SwiftDashSDK/PlatformAddressSyncCoordinator.swift")
        XCTAssertFalse(text.contains("errorDescription: String(describing: error)"))
        XCTAssertTrue(text.contains("errorDescription: AppLogMessage.errorSummary(error)"))
    }

    // No legacy DWLogger line writes an address.
    // The rule over every call, not a list of lines.
    func testLegacyDirectLinesWriteNoAddress() throws {
        let marker = "DWLogger.log("
        var offenders: [String] = []
        for (path, text) in try appSources() {
            var rest = text[...]
            while let start = rest.range(of: marker) {
                let tail = rest[start.upperBound...]
                let end = tail.range(of: "\")\n")?.upperBound ?? tail.endIndex
                let call = String(tail[..<end])
                let interpolations = call.components(separatedBy: "\\(").dropFirst()
                let names = interpolations.map { $0.prefix(while: { $0 != ")" }).lowercased() }
                if names.contains(where: { $0.contains("address") }) {
                    offenders.append("\(path): \(call.prefix(160))")
                }
                rest = tail[end...]
            }
        }
        XCTAssertEqual(offenders, [], offenders.joined(separator: "\n"))
    }

    // A failed part of a sweep keeps its txid and the
    // network's reason; any other failure is its Error summary only.
    func testSweepPartFailureKeepsTheTxidAndTheReason() {
        typealias SendError = SwiftDashSDKTransactionSender.SendError
        let txid = String(repeating: "ab", count: 32)
        let rejected = SwiftDashSDKTransactionSender.sweepChunkFailureLine(
            label: "coinjoin sweep", index: 1,
            error: SendError.transactionRejected(txid: txid, reason: "insufficient fee")).text
        XCTAssertEqual(
            rejected, "💸 TXSEND :: coinjoin sweep chunk 2 rejected — txid=\(txid) reason=insufficient fee")
        let unknown = SwiftDashSDKTransactionSender.sweepChunkFailureLine(
            label: "coinjoin sweep", index: 0,
            error: SendError.transactionStatusUnknown(txid: txid, reason: "timeout")).text
        XCTAssertEqual(unknown, "💸 TXSEND :: coinjoin sweep chunk 1 unknown — txid=\(txid) reason=timeout")
    }

    func testOtherSweepPartFailureWritesOnlyItsErrorSummary() {
        let error = SampleError.failed(path: "/var/mobile/secret")
        let line = SwiftDashSDKTransactionSender.sweepChunkFailureLine(
            label: "coinjoin sweep", index: 0, error: error).text
        XCTAssertEqual(
            line,
            "💸 TXSEND :: coinjoin sweep chunk 1 failed to broadcast, continuing: \(AppLogMessage.errorSummary(error))")
        XCTAssertFalse(line.contains("txid="), line)
    }

    // The recovery tap line writes the phase by case name only.
    func testShieldedRecoveryTapLineWritesThePhaseCaseName() throws {
        let line = try sourceLine(
            "DashWallet/Sources/UI/Payments/InternalTransfer/Shielded/ShieldedRecoverySheet.swift",
            containing: "recovery tap ignored phase")
        XCTAssertFalse(line.contains("String(describing:"), line)
        XCTAssertTrue(line.contains("AppLogMessage.caseName(of:"), line)
    }

    // Three direct lines next to fixed AppLogger
    // lines wrote the error's description; they write its summary.
    func testLegacyErrorLinesNextToFixedLinesWriteTheSummary() throws {
        let lines = [
            ("DashWallet/Sources/Infrastructure/SwiftDashSDK/Identity/DWCurrentUserIdentityInfo.swift",
             "failed after \\(elapsedMs())ms:"),
            ("DashWallet/Sources/Infrastructure/SwiftDashSDK/AssetLockRecoveryService.swift",
             "LOCK-RETRY bulk aborted"),
            ("DashWallet/Sources/Models/SwapKit/SwapKitSwapProvider.swift", "SwapKit: track request failed"),
        ]
        for (path, fragment) in lines {
            let line = try sourceLine(path, containing: fragment)
            XCTAssertTrue(writesErrorSummary(line), line)
            XCTAssertFalse(line.contains("String(describing:"), line)
            XCTAssertFalse(line.contains("localizedDescription"), line)
            XCTAssertFalse(line.contains("authFailureMessage"), line)
        }
    }

    // One consensus extractor; no other copy matches
    // the rejection case by hand.
    func testConsensusRejectionIsExtractedInOnePlace() throws {
        let dataSource = try sourceText("DashWallet/Sources/Models/DashConnect/PlatformDashConnectDataSource.swift")
        XCTAssertTrue(dataSource.contains("PlatformRefusal.consensusError(in: error)"))
        // The one top-level switch lives in PlatformRefusal.
        for (path, text) in try appSources() where !path.hasSuffix("/PlatformRefusal.swift") {
            XCTAssertFalse(text.contains("case let error as SDKError: error.consensusError"), path)
            XCTAssertFalse(text.contains("SwiftDashSDKErrorDetail.consensusRejection"), path)
        }
        let store = try sourceText("DashWallet/Sources/Infrastructure/SwiftDashSDK/AssetLockFailureStore.swift")
        XCTAssertFalse(store.contains("case .consensusRejection(let consensus"))
        let logger = try sourceText("DashWallet/Sources/Infrastructure/AppLogger.swift")
        XCTAssertFalse(logger.contains("case .consensusRejection(let consensus"))
    }

    // Every unreadable recovery phrase reaches the
    // log with its summary, also when none is readable and the screen ends
    // with the generic error.
    func testUnreadableRecoveryPhrasesWriteTheirStatusEvenWhenNoneIsReadable() throws {
        let unreadable = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let readable = Data(repeating: 0x5A, count: 32)
        let marker = unreadable.prefix(4).map { String(format: "%02x", $0) }.joined()
        let capture = CapturingLogger(marker: marker)
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }

        XCTAssertThrowsError(try RecoveryPhraseInventory.collectReadableEntries(
            walletIds: [unreadable],
            loadEntry: { _ in throw WalletStorageError.keychainError(-25308) }))
        _ = try RecoveryPhraseInventory.collectReadableEntries(
            walletIds: [readable, unreadable],
            loadEntry: { walletId in
                guard walletId == readable else { throw WalletStorageError.keychainError(-25293) }
                return RecoveryPhraseInventoryEntry(
                    walletId: readable, canonicalWalletId: readable, normalizedMnemonic: "", network: .mainnet)
            })
        DDLog.flushLog()

        XCTAssertEqual(capture.texts.count, 2, "\(capture.texts)")
        XCTAssertTrue(capture.texts.first.map { $0.contains("status=-25308") } ?? false, "\(capture.texts)")
        XCTAssertTrue(capture.texts.last.map { $0.contains("status=-25293") } ?? false, "\(capture.texts)")
        let flow = try sourceText("DashWallet/Sources/UI/Menu/Security/RecoveryPhraseFlow.swift")
        XCTAssertEqual(flow.components(separatedBy: "unreadable recovery-phrase").count - 1, 1)
    }

    // The other readers of every stored recovery
    // phrase write the summary of each one they cannot read.
    func testOtherRecoveryPhraseInventoryReadersWriteTheReadFailure() throws {
        let coordinator = try sourceText(
            "DashWallet/Sources/UI/Setup/WalletRecovery/KeychainWalletRecoveryCoordinator.swift")
        let catchBlock = try XCTUnwrap(coordinator.components(separatedBy: "} catch {").dropFirst().first {
            $0.contains("presentInventoryReadFailure(from: host")
        })
        let beforeAlert = try XCTUnwrap(catchBlock.components(separatedBy: "presentInventoryReadFailure").first)
        XCTAssertTrue(beforeAlert.contains("logger.error(") && beforeAlert.contains("\\(error)"), beforeAlert)

        let host = try sourceText("DashWallet/Sources/Infrastructure/SwiftDashSDK/SwiftDashSDKHost.swift")
        let start = try XCTUnwrap(host.range(of: "static func persistedMnemonics()"))
        let body = String(host[start.lowerBound...].prefix(1500))
        XCTAssertFalse(body.contains("try? storage.retrieveMnemonic"), body)
        XCTAssertTrue(body.contains("AppLogMessage.errorSummary"), body)
    }

    // The recovery harness compiles the
    // production logger without SwiftDashSDK, so AppLogger names no SDK type;
    // SDK error detail comes through `AppLogErrorDetail`. A write decision
    // reads `PlatformRefusal`'s consensus extractor, never the log formatter.
    func testAppLoggerNamesNoSDKTypeAndNoCallerReadsItsConsensusExtractor() throws {
        let logger = try sourceText("DashWallet/Sources/Infrastructure/AppLogger.swift")
        for name in ["import SwiftDashSDK", "PlatformConsensusError", "SDKError", "PlatformWalletError",
                     "WalletStorageError", "SwiftDashSDKKeyMigrator"] {
            XCTAssertFalse(logger.contains(name), name)
        }
        for (path, text) in try appSources() {
            XCTAssertFalse(text.contains("AppLogMessage.consensusError"), path)
        }
        let callers = [
            "DashWallet/Sources/Models/DashConnect/PlatformDashConnectDataSource.swift",
            "DashWallet/Sources/Models/DashConnect/AppConnectWriteExecutor.swift",
            "DashWallet/Sources/Infrastructure/SwiftDashSDK/AssetLockFailureStore.swift",
        ]
        for path in callers {
            XCTAssertTrue(try sourceText(path).contains("PlatformRefusal.consensusError(in:"), path)
        }
    }

    // App Connect preview lines, written before the
    // Wallet user approved the request, name no contract.
    func testAppConnectPreviewLinesWriteNoContractId() throws {
        let path = "DashWallet/Sources/Models/DashConnect/PlatformDashConnectDataSource.swift"
        let fragments = [
            "app metadata resolution failed",
        ]
        for fragment in fragments {
            let line = try sourceLine(path, containing: fragment)
            XCTAssertFalse(line.contains("\\(id"), line)
            XCTAssertFalse(line.contains("\\(contractId"), line)
            XCTAssertFalse(line.contains("\\(position"), line)
        }
    }

    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    // A Moya target's path embeds addresses, signatures, txids and delete
    // tokens, so no line interpolates it: network lines name the endpoint case.
    func testNoLineInterpolatesAMoyaTargetPath() throws {
        let hits = try appSources().flatMap { path, text in
            text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
                .filter { $0.element.contains("\\(target.path") }
                .map { "\(path):\($0.offset + 1): \($0.element)" }
        }
        XCTAssertEqual(hits, [])
    }

    // A response body decoded into a String is never written to a log line:
    // it can quote the request's addresses, card ids and amounts.
    func testNoLogLineWritesADecodedResponseBody() throws {
        var hits: [String] = []
        for (path, text) in try appSources() {
            hits += try Self.bodyLeaks(in: text).map { "\(path):\($0)" }
        }
        XCTAssertEqual(hits, [])
    }

    /// What the scan above finds: each way a decoded body can reach a log call.
    func testTheBodyScanFindsEachLeakingForm() throws {
        let leaks = [
            #"let body = String(data: data, encoding: .utf8); logger.error("x \(body, privacy: .public)")"#,
            #"let body = String(decoding: data, as: UTF8.self); DWLogger.log("x \(body)")"#,
            "guard let body = String(data: data, encoding: .utf8) else { return }\nlogger.error(\n    \"x \\(body)\")",
            #"logger.error("x \(String(data: data, encoding: .utf8) ?? "", privacy: .public)")"#,
            "origin.log(\n    \"x \\(String(decoding: data, as: UTF8.self), privacy: .public)\",\n    to: logger)",
            #"DWLogger.logError("x " + String(data: data, encoding: .utf8)!)"#,
            #"if let body = String(bytes: data, encoding: .utf8) { logger.warning("x \(body.prefix(80))") }"#,
            "let line: AppLogMessage =\n    \"x \\(String(decoding: data, as: UTF8.self))\"",
            "if let body = data.flatMap({ String(data: $0, encoding: .utf8) }) { logger.error(\"x \\(body, privacy: .public)\") }",
            "let body = data.flatMap { String(data: $0, encoding: .utf8) }\nlogger.error(\"x \\(body ?? \"\", privacy: .public)\")",
            "let body = data\n    .flatMap { String(data: $0, encoding: .utf8) }\nDWLogger.log(\"x \" + body!)",
            #"let body = (String(data: data, encoding: .utf8) ?? "").prefix(200); DWLogger.log("x \(body)")"#,
            #"let body = data.isEmpty ? "" : String(decoding: data, as: UTF8.self); DWLogger.log("x \(body)")"#,
            "let body =\n    String(data: data, encoding: .utf8)\nDWLogger.log(\"x \\(body ?? \"\")\")",
            #"let body = String.init(data: data, encoding: .utf8); DWLogger.log("x \(body)")"#,
            "var body = \"\"\nbody = String(decoding: data, as: UTF8.self)\nDWLogger.log(\"x \\(body)\")",
        ]
        for leak in leaks {
            XCTAssertEqual(try Self.bodyLeaks(in: leak + "\n").count, 1, leak)
        }
        let decoded = "let body = String(data: data, encoding: .utf8)\n"
        let allowed = [
            #"logger.error("x \(data.count)")"#,
            #"logger.error("x \(data.count) bytes, body not logged")"#,
            #"logger.error("x \(body.count) \(body?.count ?? 0) \(body.isEmpty)")"#,
            #"logger.error("x \(body == nil) \(response.body)")"#,
        ]
        for line in allowed {
            XCTAssertEqual(try Self.bodyLeaks(in: decoded + line + "\n"), [], line)
        }
    }

    /// The log calls of `text` that write a string decoded from bytes: "line: call". A name is a
    /// body when the expression bound or assigned to it holds a decoding.
    private static func bodyLeaks(in text: String) throws -> [String] {
        let decoding = #"String(\.init)?\((data|decoding|bytes):"#
        let binding = try NSRegularExpression(pattern: #"\b(\w+)(?:: *[\w.<>\[\]]+\??)?\s*=(?!=)\s*"#)
        let ns = text as NSString
        let names = binding.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match -> String? in
            let expression = expression(in: ns, from: match.range.location + match.range.length)
            return expression.range(of: decoding, options: .regularExpression) == nil ? nil : ns.substring(with: match.range(at: 1))
        }
        let harmless = #"(?!\??\.(count|isEmpty)\b)(?! *[!=]= *nil)(?!:)"#
        let leak = ([decoding] + Set(names).map { #"(?<![\w.])(self[?!]?\.)?\#($0)\b"# + harmless }).joined(separator: "|")
        return try logCalls(in: text, includingLegacy: true)
            .filter { call in
                (interpolations(of: call.source) + [outsideStrings(call.source)])
                    .contains { $0.range(of: leak, options: .regularExpression) != nil }
            }
            .map { "\($0.line): \($0.source)" }
    }

    /// The expression that starts at `start`: to the end of its line, or further while a bracket is
    /// open or the next line continues it. A brace belongs to it only after `map` or `flatMap`.
    private static func expression(in text: NSString, from start: Int) -> String {
        var depth = 0
        var end = start
        scan: while end < text.length {
            let character = text.substring(with: NSRange(location: end, length: 1))
            switch character {
            case "(", "[": depth += 1
            case ")", "]", "}":
                if depth == 0 { break scan }
                depth -= 1
            case "{":
                let before = text.substring(with: NSRange(location: start, length: end - start))
                if depth == 0, before.range(of: #"[mM]ap *$"#, options: .regularExpression) == nil { break scan }
                depth += 1
            case ",", ";":
                if depth == 0 { break scan }
            case "\n":
                let rest = text.substring(with: NSRange(location: end, length: min(200, text.length - end)))
                if depth == 0, rest.range(of: #"^\s*(\.|\?|:|\+)"#, options: .regularExpression) == nil { break scan }
            default: break
            }
            end += 1
        }
        return text.substring(with: NSRange(location: start, length: end - start))
    }

    /// `call` without its string literals and what they interpolate.
    private static func outsideStrings(_ call: String) -> String {
        var code = ""
        var open: [Character] = []
        var escaped = false
        for character in call {
            if open.isEmpty, character != "\"" { code.append(character) }
            if open.last == "\"" {
                if escaped {
                    escaped = false
                    if character == "(" { open.append("(") }
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    open.removeLast()
                }
            } else if character == "\"" {
                open.append("\"")
            } else if character == "(", !open.isEmpty {
                open.append("(")
            } else if character == ")", !open.isEmpty {
                open.removeLast()
            }
        }
        return code
    }

    func testTheAddressCheckLineNeverCarriesAProvidersMessage() throws {
        let line = try XCTUnwrap(sourceText("DashWallet/Sources/Models/SwapKit/SwapKitSwapProvider.swift")
            .components(separatedBy: "\n").first { $0.contains("\"SwapKit: address check for") })
        XCTAssertTrue(line.contains("logCode(of: response.error ?? response.providerErrors?.first?.errorCode)"), line)
        XCTAssertFalse(line.contains("providerErrorMessage"), line)
    }

    // Server or system text reaches these lines only as a code, a summary or
    // the outcome's case.
    func testServerAndSystemTextIsWrittenAsCodes() throws {
        let check = try sourceLine(
            "DashWallet/Sources/Models/SwapKit/SwapKitSwapProvider.swift", containing: "\"SwapKit: address check for")
        XCTAssertTrue(check.contains("SwapKitErrorCopy.logCode(of:"), check)

        let trust = try sourceLine(
            "DashWallet/Sources/Models/PaymentProtocol/PaymentRequestVerifier.swift",
            containing: "BIP70: certificate trust failed")
        XCTAssertTrue(trust.contains("AppLogMessage.errorSummary("), trust)
        XCTAssertFalse(trust.contains("String(describing:"), trust)

        let faucet = try sourceText("DashWallet/Sources/UI/Home/HomeViewController+Shortcuts.swift")
        XCTAssertFalse(faucet.contains("reason: message)"), "faucet passes the server's rate-limit text")
        XCTAssertFalse(faucet.contains("reason: reason)"), "faucet passes the SDK's failure text")

        let compatibility = try sourceText(
            "DashWallet/Sources/Infrastructure/SwiftDashSDK/WalletProtocolCompatibilityController.swift")
        XCTAssertFalse(compatibility.contains("failed: \\(error)"), "protocol outcome interpolates a raw error")
    }

    // Objective-C log lines write an NSError as its domain and code: `%@`
    // writes its full description.
    func testObjectiveCLogLinesWriteNoErrorDescription() throws {
        let sources = repositoryRoot.appendingPathComponent("DashWallet/Sources")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { ["m", "mm"].contains($0.pathExtension) } ?? []
        XCTAssertGreaterThan(files.count, 10)
        let rawError = try NSRegularExpression(pattern: #"DD?W?Log\w*\(@".*%@.*",.*\berror\)\s*;"#)
        var hits: [String] = []
        for url in files {
            let text = try String(contentsOf: url, encoding: .utf8)
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let line = String(line)
                if rawError.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                    hits.append("\(url.lastPathComponent):\(index + 1)")
                }
            }
        }
        XCTAssertEqual(hits, [])
    }

    /// A source line writes the Error summary: explicitly, or through an
    /// AppLogger call whose `\(error)` interpolation renders it.
    private func writesErrorSummary(_ line: String) -> Bool {
        line.contains("AppLogMessage.errorSummary(error)")
            || ((line.contains("logger.") || line.contains(": AppLogMessage = ")) && line.contains("\\(error)"))
    }

    // MARK: Identifiers, search strings and the clock-skew line (AC-03, AC-09, AC-10)

    func testIdentifiersOnAnErrorLineStayInFullNextToTheErrorSummary() {
        // A production failure line: a stored transaction whose bytes do not decode.
        let row = PersistentTransaction(txid: Data(repeating: 0xab, count: 32), transactionData: Data([0x01]), firstSeen: 1)
        let capture = CapturingLogger(marker: "OBSERVER :: decode failed for")
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }

        XCTAssertNil(ObservedTransaction(row: row, walletId: Data(repeating: 1, count: 32), network: .testnet))
        DDLog.flushLog()

        XCTAssertEqual(capture.flags, [.error], "\(capture.texts)")
        let line = capture.texts.first ?? ""
        XCTAssertTrue(line.contains("decode failed for \(String(repeating: "ab", count: 32)): "), line)
        XCTAssertFalse(line.contains("<private>"), line)
        // Next to it, the error as its summary and nothing after it.
        XCTAssertThrowsError(try TransactionDecoder.decode(row.transactionData, network: .testnet)) { error in
            XCTAssertTrue(line.hasSuffix(": \(AppLogMessage.errorSummary(error))"), line)
        }
    }

    /// AppLogger redacts an interpolation by default, so an identifier that
    /// moved from the legacy logger without naming its privacy would vanish
    /// from the export. In the files whose lines moved, every value names it, except the listed ones.
    func testEveryValueOnAnAppLoggerLineNamesItsPrivacy() throws {
        var hits: [String] = []
        for path in Self.movedFiles {
            let text = try sourceText("DashWallet/Sources/" + path)
            hits += try Self.identifierLeaks(in: text, file: (path as NSString).lastPathComponent).map { "\(path):\($0)" }
        }
        XCTAssertEqual(hits, [], """
        Name each value's privacy (.public to keep it in the export, as before the move). A number or a Bool \
        goes to publicByDefault or publicByDefaultInFile, a value redacted on purpose to redactedInFile.
        """)
    }

    /// What the scan above finds: each way a value on a moved line can be hidden, or an identifier
    /// shortened.
    func testTheIdentifierScanFindsAHiddenOrShortenedIdentifier() throws {
        let leaks = [
            #"logger.error("x \(order.id, privacy: .private): \(error)")"#,
            #"logger.error("x \(txId.hexEncodedString()): \(error)")"#,
            #"logger.warning("x \(metadata.txHash.hexEncodedString()): \(error)")"#,
            #"logger.error("x \(id): \(error)")"#,
            #"logger.error("x \(cast.normalizedLabel) not sent")"#,
            #"logger.error("x \(txid.prefix(8), privacy: .public)")"#,
            #"logger.error("x \(order.id.prefix(8), privacy: .public)")"#,
            #"logger.error("x \(String(txIdHex.prefix(8)), privacy: .public)")"#,
            #"origin.log("x \(order.id, privacy: .private)", to: logger)"#,
            #"Self.logger.error("x \(username, privacy: .private)")"#,
            #"let line: AppLogMessage = "x \(cardId)""#,
            #"logger.error("COINJOIN-SHIELD :: \(message)")"#,
            #"logger.error("x \(attempt) not sent: no votes left (\(casts.count) cast)")"#,
            #"logger.error("x \(Self.logName(node)) failed")"#,
            #"logger.error("x failed: \(coinJoinSweepLogLine(for: error))")"#,
            "logger.error(\n    \"x \\(iconUrl): \\(error)\")",
            #"logger.error("COINJOIN-SHIELD :: \(message, privacy: .private)")"#,
            #"logger.error("x \(attempt, privacy: .private) not sent")"#,
            #"logger.error("x \(depositAddress, privacy: .private)")"#,
            #"dwRecoverLogger.error("x \(phraseId): \(error)")"#,
            #"Self.mnemonicLogger.error("x \(phraseId): \(error)")"#,
        ]
        for leak in leaks {
            XCTAssertEqual(try Self.identifierLeaks(in: leak + "\n").count, 1, leak)
        }
        let allowed = [
            #"logger.error("x \(order.id, privacy: .public) \(txId.hexEncodedString(), privacy: .public): \(error)")"#,
            #"logger.error("x \(identityId.map { String(format: "%02x", $0) }.joined().prefix(8), privacy: .public)")"#,
            #"logger.info("x \(walletId.prefix(8), privacy: .public)")"#,
            #"logger.info("contested=\(Service.isContestedLabel(username))")"#,
        ]
        for line in allowed {
            XCTAssertEqual(try Self.identifierLeaks(in: line + "\n"), [], line)
        }
        let redacted = #"logger.info("x \(amount, privacy: .private)")"# + "\n"
        XCTAssertEqual(try Self.identifierLeaks(in: redacted, file: "WalletSendService.swift"), [])
    }

    /// The interpolations of `text`'s AppLogger calls that hide or shorten what the line had: one
    /// that names no privacy and is not on the allow-list, an unlisted `.private`, or an
    /// identifier cut short. "line: value".
    private static func identifierLeaks(in text: String, file: String = "") throws -> [String] {
        try logCalls(in: text, includingLegacy: false).flatMap { call in
            interpolations(of: call.source)
                .filter { hidesAValue($0, file: file) || shortensAnIdentifier($0) }
                .map { "\(call.line): \($0)" }
        }
    }

    /// AppLogger writes a value that names no privacy as `<private>`, unless it is an error, a
    /// number or a Bool. The source does not say a value's type, so those are listed: by shape
    /// where the name is always a number or a Bool, by file where it is not.
    private static let publicByDefault = [
        #"^(error|firstError|secondError)$"#, #"^[\w.]+\.count$"#, #"^(\w+\.)?statusCode$"#, #"^ms$"#, #"^has[A-Z]\w*$"#,
        #"^[\w.]+ != nil$"#, #"\.isContestedLabel\("#, #"(Index|Vout|Millis|FailCount)$"#, #"^vout$"#,
    ]
    private static let publicByDefaultInFile: [String: Set<String>] = [
        "GiftCardDetailsViewModel.swift": ["attempt"],
        "DWAvatarUploadClient.swift": ["attemptsRemaining"],
        "MasternodeVoteCaster.swift": ["castCount"],
        "PaymentRequestVerifier.swift": ["createStatus"],
        "MerchantDAO.swift": ["failedMerchants"],
        "NotificationPermissionCoordinator.swift": ["failure", "granted"],
        "TimeUtils.swift": ["skew"],
    ]
    private static let identifier = #"(?i)txid|txHash|address|username|cardId|orderId|identityId|merchantId|\.id\b|^id\b|label\b"#
    /// Values redacted on purpose: an address and the amounts.
    private static let redactedInFile: [String: Set<String>] = [
        "WalletSendService.swift": ["destination", "amount", "Double(amount) / 1e8", "post"],
        "BIP70PaymentService.swift": ["prepared.fee", "confirmation.estimatedFee"],
        "DWIdentityRegistrationCoordinator.swift": [
            "requiredIdentityFundingDuffs", "targetCredits", "requiredCredits", "heldCredits", "topUpDuffs",
            "priceCredits", "shortfallDuffs", "denomination",
        ],
    ]

    private static func hidesAValue(_ value: String, file: String) -> Bool {
        let parts = value.components(separatedBy: ", privacy: ")
        let isRedactedOnPurpose = redactedInFile[file]?.contains(parts[0]) ?? false
        if value.contains("privacy:") {
            return value.contains("privacy: .private") && !isRedactedOnPurpose
        }
        return !publicByDefault.contains { value.range(of: $0, options: .regularExpression) != nil }
            && !(publicByDefaultInFile[file]?.contains(value) ?? false)
            && !isRedactedOnPurpose
    }

    /// The files whose lines moved to AppLogger, and those whose logger is named otherwise.
    private static let movedFiles = [
        "Infrastructure/Database/DatabaseConnection.swift",
        "Infrastructure/Networking/DWAvatarUploadClient.swift",
        "Infrastructure/Networking/HTTPClient.swift",
        "Infrastructure/Notifications/BackgroundRefreshCoordinator.swift",
        "Infrastructure/Notifications/NotificationDispatcher.swift",
        "Infrastructure/Notifications/NotificationPermissionCoordinator.swift",
        "Infrastructure/Notifications/NotifiedEventStore.swift",
        "Infrastructure/Notifications/Producers/InactivityReminderScheduler.swift",
        "Infrastructure/SwiftDashSDK/Identity/DWIdentityRegistrationCoordinator.swift",
        "Infrastructure/SwiftDashSDK/Masternodes/EvonodeEpochBlocksMonitor.swift",
        "Infrastructure/SwiftDashSDK/SwiftDashSDKHost.swift",
        "Infrastructure/SwiftDashSDK/SwiftDashSDKWalletRuntime.swift",
        "Infrastructure/SwiftDashSDK/Voting/MasternodeVoteCaster.swift",
        "Infrastructure/SwiftDashSDK/WalletLocalStoreResetter.swift",
        "Models/Coinbase/Accounts/Account/CBAccount.swift",
        "Models/Coinbase/Infrastructure/Currency Exchanger/CoinbaseRatesProvider.swift",
        "Models/DashConnect/PlatformDashConnectDataSource.swift",
        "Models/Explore Dash/ExploreDash.swift",
        "Models/Explore Dash/Infrastructure/DAO Impl/AtmDAO.swift",
        "Models/Explore Dash/Infrastructure/DAO Impl/MerchantDAO.swift",
        "Models/Explore Dash/Infrastructure/Database Connection/ExploreDatabaseConnection.swift",
        "Models/Explore Dash/Model/DAO/GiftCardsDAO.swift",
        "Models/Explore Dash/Services/DashSpend/CTX/CTXSpendTokenService.swift",
        "Models/Explore Dash/Services/DashSpend/GiftCardPaymentGuard.swift",
        "Models/Explore Dash/Services/DashSpend/PiggyCards/PiggyCardsRepository.swift",
        "Models/Explore Dash/Services/DashSpend/PiggyCards/PiggyCardsTokenService.swift",
        "Models/Explore Dash/Services/ExploreDatabaseSyncManager.swift",
        "Models/Explore Dash/Services/GeoRestrictionService.swift",
        "Models/Maya/MayaAPIService.swift",
        "Models/PaymentProtocol/BIP70PaymentService.swift",
        "Models/PaymentProtocol/PaymentRequestVerifier.swift",
        "Models/Swap/DAO/SwapOrdersDAO.swift",
        "Models/Swap/ExchangeAddressProvider.swift",
        "Models/Swap/SwapKitErrorCopy.swift",
        "Models/Swap/SwapProvider.swift",
        "Models/Swap/SwapTrackingService.swift",
        "Models/SwapKit/SwapKitSwapProvider.swift",
        "Models/Taxes/Address/DAO/AddressUserInfoDAO.swift",
        "Models/Transactions/WalletSendService.swift",
        "Models/Tx Metadata/DAO/IconBitmapDAO.swift",
        "Models/Tx Metadata/DAO/TransactionMetadataDAO.swift",
        "Models/Uphold/Topper.swift",
        "Models/Voting/VoteHistoryDAO.swift",
        "UI/DashConnect/ConnectionsViewModel.swift",
        "UI/DashPay/Setup/CreateUsername/CreateUsernameViewModel.swift",
        "UI/DashPay/Voting/Store/VotingStore.swift",
        "UI/Explore Dash/Merchants & ATMs/Details/POIDetailsViewController.swift",
        "UI/Explore Dash/Views/DashSpend/DashSpendPayScreen.swift",
        "UI/Explore Dash/Views/DashSpend/DashSpendPayViewModel.swift",
        "UI/Explore Dash/Views/DashSpend/GiftCardDetails/GiftCardDetailsViewModel.swift",
        "UI/Home/HomeViewController+Shortcuts.swift",
        "UI/Home/Tx Metadata/CustomIconMetadataProvider.swift",
        "UI/Home/Views/CoinJoinMoveFunds/CoinJoinMoveFundsViewModel.swift",
        "UI/Home/Views/HomeViewModel.swift",
        "UI/Menu/Security/Wallets/IdentitiesViewModel.swift",
        "UI/Menu/Security/Wallets/WalletsViewModel.swift",
        "UI/Menu/Settings/SettingsMenuViewModel.swift",
        "UI/Menu/Tools/MasternodesScreen.swift",
        "UI/Menu/Tools/Tracked Masternodes/TrackedMasternodeDetailScreen.swift",
        "UI/Menu/Tools/ZenLedger/ZenLedgerInfoSheet.swift",
        "UI/Payments/InternalTransfer/CoreCoinConsolidationViewModel.swift",
        "UI/Setup/RecoverWallet/DWRecoverModel+Mnemonic.swift",
        "UI/Setup/SecureWallet/Seed/DWPreviewSeedPhraseModel+Mnemonic.swift",
        "UI/Swap/Convert/SwapConvertViewModel.swift",
        "UI/Swap/EnterAddress/EnterAddressHostingController.swift",
        "UI/Swap/OrderPreview/OrderPreviewViewModel.swift",
        "UI/Swap/SelectCoin/SelectCoinViewModel.swift",
        "UI/SwiftUI Components/QR/Scanner/QRCaptureView.swift",
        "UI/Uphold/Portal/UpholdPortalModel.swift",
        "Utils/TimeUtils.swift",
    ]

    /// Each log call of `text`: its line and its whole source, over as many lines as it takes.
    private static func logCalls(in text: String, includingLegacy: Bool) throws -> [(line: Int, source: String)] {
        let start = try NSRegularExpression(
            pattern: #"\b(?!DWLogger\b)(?:\w*[lL]ogger|origin)\.(?:debug|info|notice|warning|error|fault|log)\(|: AppLogMessage =\s"#
                + (includingLegacy ? #"|\bDWLogger\.log\w*\("# : ""))
        let ns = text as NSString
        return start.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            let lineStart = ns.substring(with: ns.lineRange(for: match.range))
            if lineStart.trimmingCharacters(in: .whitespaces).hasPrefix("//") { return nil }
            let begin = match.range.location + match.range.length
            let isCall = ns.character(at: begin - 1) == 0x28
            var end = begin
            var open = [isCall ? "(" : "="]
            while end < ns.length, let top = open.last {
                let character = ns.substring(with: NSRange(location: end, length: 1))
                if top == "\"" {
                    if character == "\\" {
                        end += 1
                        if end < ns.length, ns.character(at: end) == 0x28 { open.append("(") }
                    } else if character == "\"" {
                        open.removeLast()
                        if open == ["="] { open = [] }
                    }
                } else if character == "\"" {
                    open.append("\"")
                } else if character == "(" {
                    open.append("(")
                } else if character == ")" {
                    open.removeLast()
                }
                end += 1
            }
            let line = ns.substring(to: match.range.location).components(separatedBy: "\n").count
            return (line, ns.substring(with: NSRange(location: match.range.location, length: min(end, ns.length) - match.range.location)))
        }
    }

    /// The values `\(…)` of a log call, outermost only.
    private static func interpolations(of call: String) -> [String] {
        var values: [String] = []
        var rest = call[...]
        while let begin = rest.range(of: "\\(") {
            var depth = 1
            var end = begin.upperBound
            while end < rest.endIndex, depth > 0 {
                if rest[end] == "(" { depth += 1 }
                if rest[end] == ")" { depth -= 1 }
                end = rest.index(after: end)
            }
            values.append(String(rest[begin.upperBound ..< rest.index(before: end)]))
            rest = rest[end...]
        }
        return values
    }

    /// Only a wallet, identity or contact id is written as its prefix (AC-03).
    private static func shortensAnIdentifier(_ value: String) -> Bool {
        value.contains(".prefix(") && value.range(of: identifier, options: .regularExpression) != nil
            && value.range(of: "walletId|identityId|contactId", options: [.regularExpression, .caseInsensitive]) == nil
    }

    /// Searches support ran on the legacy lines before the move: each still
    /// finds its line, now after the level prefix and category.
    func testMovedLinesKeepTheirPreChangeSearchStrings() throws {
        let searches: [(path: String, search: String)] = [
            ("DashWallet/Sources/Infrastructure/Notifications/NotifiedEventStore.swift", "NotifiedEventStore: markIfNew("),
            ("DashWallet/Sources/Infrastructure/SwiftDashSDK/Masternodes/EvonodeEpochBlocksMonitor.swift",
             "EvonodeEpochBlocksMonitor: fetch failed: "),
            ("DashWallet/Sources/Models/Explore Dash/Services/DashSpend/CTX/CTXSpendTokenService.swift", "CTXSpend: Token refresh failed: "),
            ("DashWallet/Sources/Models/Explore Dash/Services/GeoRestrictionService.swift", "GeoRestrictionService: IP geolocation error: "),
            ("DashWallet/Sources/Models/PaymentProtocol/BIP70PaymentService.swift", "BIP70: background broadcast of "),
            ("DashWallet/Sources/Models/Swap/DAO/SwapOrdersDAO.swift", "SwapOrdersDAO: create failed: "),
            ("DashWallet/Sources/Models/Swap/ExchangeAddressProvider.swift", "Maya Uphold: Failed to create card for "),
            ("DashWallet/Sources/Models/Swap/SwapTrackingService.swift", "SwapTrackingService: poll error for "),
            ("DashWallet/Sources/Models/SwapKit/SwapKitSwapProvider.swift", "SwapKit: classification fetch failed: "),
            ("DashWallet/Sources/Utils/TimeUtils.swift", "CoinJoin: timeskew: "),
            // A cancel keeps the line's wording; only its level differs.
            ("DashWallet/Sources/Models/Transactions/WalletSendService.swift", "\\(place, privacy: .public) failed: "),
            ("DashWallet/Sources/UI/Explore Dash/Views/DashSpend/DashSpendPayViewModel.swift", "Gift card purchase failed with error: "),
            ("DashWallet/Sources/UI/DashPay/Voting/Store/VotingStore.swift", "Voting: Quick voting stopped before sending: "),
            ("DashWallet/Sources/Infrastructure/Networking/HTTPClient.swift", "HTTPClient failure: "),
            // The provider is still written by its display name ("CTX"), not its case name.
            ("DashWallet/Sources/UI/Explore Dash/Views/DashSpend/DashSpendPayViewModel.swift",
             "DashSpend updateMerchantInfo failed for provider \\(provider.displayName"),
        ]
        for (path, search) in searches {
            XCTAssertTrue(try sourceText(path).contains(search), "\(path): \(search)")
        }
    }

    func testClockSkewLineIsInfoLevelWithTheSkewAndItsTimeSource() {
        let capture = CapturingLogger(marker: "CoinJoin: timeskew:")
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }

        TimeUtils.logTimeSkew(currentMillis: 1_700_000_003_000, networkMillis: 1_700_000_000_000, skew: 3, source: "time.example.org")
        DDLog.flushLog()

        XCTAssertEqual(capture.flags, [.info])
        XCTAssertTrue(capture.texts.first?.contains(
            "CoinJoin: timeskew: 1700000003000-1700000000000 = 3.0 s; source: time.example.org") ?? false,
            "\(capture.texts)")
    }

    /// The measurement writes that line before it returns the skew (it needs the network, so the
    /// call is checked in the source).
    func testTheClockSkewMeasurementWritesItsLine() throws {
        let source = try sourceText("DashWallet/Sources/Utils/TimeUtils.swift")
        let call = "logTimeSkew(currentMillis: currentTimeMillis, networkMillis: networkTime!, skew: newSkew, source: timeSource)"
        XCTAssertTrue(source.contains("        " + call + "\n        return newSkew\n"))
    }

    // MARK: The level of a failure line (ADR-0085)

    /// A failure of an action the user started (a tap) is an error; a failure on a repeating,
    /// background or best-effort path is a warning. Each row: the logger call that writes every
    /// line of `path` holding `fragment`, on that line or the line before.
    func testFailureLinesUseTheLevelOfTheirOrigin() throws {
        let error = "logger.error("
        let warning = "logger.warning("
        let failure = "logFailure("
        let sources = "DashWallet/Sources/"
        let sdk = sources + "Infrastructure/SwiftDashSDK/"
        let dashSpend = sources + "UI/Explore Dash/Views/DashSpend/"
        let moveFunds = sources + "UI/Home/Views/CoinJoinMoveFunds/CoinJoinMoveFundsViewModel.swift"
        let combine = sources + "UI/Payments/InternalTransfer/CoreCoinConsolidationViewModel.swift"
        let uphold = sources + "Models/Swap/ExchangeAddressProvider.swift"
        let caster = sdk + "Voting/MasternodeVoteCaster.swift"
        let avatar = sources + "Infrastructure/Networking/DWAvatarUploadClient.swift"
        let dashConnect = sources + "Models/DashConnect/PlatformDashConnectDataSource.swift"
        let votingStore = sources + "UI/DashPay/Voting/Store/VotingStore.swift"
        let cardsRelay = sources + "Models/Explore Dash/Services/DashSpend/CardsRelay/"
        let poiDetails = sources + "UI/Explore Dash/Merchants & ATMs/Details/Views/POIDetailsViewModel.swift"
        let rows: [(path: String, fragment: String, expected: String)] = [
            // A: AppLogger warnings on a user path.
            (sdk + "Identity/DWIdentityRegistrationCoordinator.swift", "IDENT-COORD :: shielded create unconfirmed", error),
            // B: legacy lines of a failed user action.
            (sources + "Models/Coinbase/Accounts/Account/CBAccount.swift",
             "Tranfer from coinbase: transferToWallet - failure - statusCode - 400", error),
            (sources + "UI/DashPay/Setup/CreateUsername/CreateUsernameViewModel.swift",
             "CreateUsername: invitation refused before the claim", error),
            (sources + "UI/DashPay/Setup/CreateUsername/CreateUsernameViewModel.swift",
             "CreateUsername: registration refused over the asset-lock input limit", error),
            (dashSpend + "DashSpendPayViewModel.swift", "Gift card purchase ended: the higher price was accepted", error),
            (dashSpend + "DashSpendPayViewModel.swift", "Gift card purchase stopped: the confirmed rate went stale", error),
            (dashSpend + "DashSpendPayViewModel.swift", "Gift card payment unacknowledged, recording the order", error),
            (dashSpend + "DashSpendPayViewModel.swift", "Gift card payment status unknown, recording the order", error),
            (dashSpend + "DashSpendPayScreen.swift", "Gift card purchase pending network confirmation", error),
            (dashSpend + "DashSpendPayScreen.swift", "DashSpendPayViewModel.logPurchaseFailure(error)", "func showPurchaseError("),
            (sources + "UI/Home/Views/HomeViewModel.swift", "HomeViewModel: sweep (home popup)\"", "logCoinJoinSweepFailure("),
            (sources + "UI/Menu/Settings/SettingsMenuViewModel.swift", "SettingsMenuViewModel: sweep\"", "logCoinJoinSweepFailure("),
            (sources + "UI/Menu/Tools/ToolsMenuViewModel.swift", "ToolsMenuViewModel: sweep\"", "logCoinJoinSweepFailure("),
            (sources + "UI/Menu/Security/Wallets/WalletsViewModel.swift", " switch FAILED after ", error),
            (sources + "UI/Menu/Security/Wallets/WalletsViewModel.swift", " add FAILED after ", error),
            (sources + "UI/Menu/Security/Wallets/WalletsViewModel.swift", " remove FAILED after ", error),
            (uphold, "Maya Uphold: No access token available", "origin.log("),
            (uphold, "Maya Uphold: Fetch cards failed (HTTP", "origin.log("),
            (uphold, "Maya Uphold: Create card failed with status", "origin.log("),
            (uphold, "Maya Uphold: Address creation failed (HTTP", "origin.log("),
            (sdk + "SwiftDashSDKWalletRuntime.swift", "] FAILED after ", error),
            (moveFunds, "move to wallet — refused, a committed Shielded lock", failure),
            (moveFunds, "move to wallet — sweep failed", failure),
            (moveFunds, "CoinJoin UTXOs could not be read, or the active wallet changed; stopping", failure),
            (moveFunds, "or its CoinJoin UTXOs can't be read; stopping", failure),
            (moveFunds, "move to Shielded — authorization failed", failure),
            (moveFunds, "the active wallet changed, or CoinJoin UTXOs could not be read\"", failure),
            (moveFunds, "no unused CoinJoin address for the consolidation", failure),
            (moveFunds, "consolidation outcome unknown", failure),
            (moveFunds, "consolidation failed, nothing accepted", failure),
            (moveFunds, "partial consolidation, stopping before the drain", failure),
            (moveFunds, "consolidation produced no transaction", failure),
            (moveFunds, "preparation refused, chain not synced", failure),
            (moveFunds, "resume refused, the active wallet changed", failure),
            (moveFunds, "logger.error(\"🛡️ COINJOIN-SHIELD ::", error),
            (combine, "\"refused — the active wallet changed", failure),
            (combine, "\"authorization failed", failure),
            (combine, "the active wallet changed, or its coins could not be read", failure),
            (combine, "no receive address for the consolidation", failure),
            (combine, "consolidation outcome unknown", failure),
            (combine, "consolidation failed, nothing accepted", failure),
            (combine, "logger.error(\"🔒 COMBINE-COINS ::", error),
            (sources + "UI/Menu/Security/Wallets/IdentitiesViewModel.swift", "IdentitiesViewModel: main name not set", error),
            (sources + "UI/Menu/Security/Wallets/IdentitiesViewModel.swift", "IdentitiesViewModel: main name save failed", error),
            (sources + "UI/DashConnect/ConnectionsViewModel.swift", "DASHCONNECT :: approval refused:", error),
            (sources + "Models/PaymentProtocol/PaymentRequestVerifier.swift", "BIP70: certificate trust failed", error),
            (sources + "Models/Swap/SwapKitErrorCopy.swift", "SwapKit: unmapped swap error for", "origin.log("),
            (caster, "not sent: stopped", "logger.info("),
            (caster, "not sent: voting ended", "logger.info("),
            (caster, "not sent: vote count unreadable", error),
            (caster, "not sent: no votes left", "logger.info("),
            (caster, "not sent: no voting key", error),
            (caster, " failed: \\(String(describing: type(of: error))", error),
            (caster, " refused: \\(String(describing: refusal)", "logger.info("),
            (caster, "Voting: history write failed on", error),
            (avatar, "AvatarUpload: no Imgur CLIENT_ID in this build", error),
            (avatar, "AvatarUpload: Imgur rejected the upload", error),
            (avatar, "AvatarUpload: POST /3/upload failed", error),
            (sources + "Models/Explore Dash/Services/DashSpend/GiftCardPaymentGuard.swift",
             "Gift card payment refused: the provider requested no Dash", error),
            (sources + "Models/Explore Dash/Services/DashSpend/PiggyCards/PiggyCardsRepository.swift",
             "PiggyCards payment refused: the payment address is not valid", error),
            (sdk + "WalletLocalStoreResetter.swift", "STORE-RESET FAILED recording rescan intent", error),
            (sdk + "WalletLocalStoreResetter.swift", "STORE-RESET FAILED at ", error),
            (sources + "UI/Home/HomeViewController+Shortcuts.swift", "Faucet: falling back to web", error),
            // The response publish runs inside the user's approval.
            (dashConnect, "DashConnect: publish failed for good", error),
            (dashConnect, "DASHCONNECT :: response lookup failed", error),
            (dashConnect, "                    Self.logAuthorizationFailure(error)", "logAuthorizationFailure("),
            // SwapKit's quote lines take the level of the request's origin (Submit/Retry or refresh).
            (sources + "Models/SwapKit/SwapKitSwapProvider.swift", "SwapKit: rejecting over-length memo", "origin.log("),
            (sources + "Models/SwapKit/SwapKitSwapProvider.swift", "SwapKit: quote/swap failed", "origin.log("),
            (sources + "UI/Swap/OrderPreview/OrderPreviewViewModel.swift", "\"Swap: conversion failed for", "origin.log("),
            (sources + "UI/Swap/OrderPreview/OrderPreviewViewModel.swift", "SwapKitErrorCopy.message(for: message", "origin: origin"),
            (sources + "UI/Swap/Buy/EnterAmount/BuyEnterAmountViewModel.swift", "SwapKitErrorCopy.message(for: raw", "origin: .userAction"),
            (sources + "UI/Swap/Convert/SwapConvertViewModel.swift", "SwapKitErrorCopy.message(for: apiError", "origin: .refresh"),
            // The address check runs from the user's Continue only.
            (sources + "Models/SwapKit/SwapKitSwapProvider.swift", "SwapKit: address validation request failed", error),
            (sources + "Models/Maya/MayaAPIService.swift", "Maya: Address validation request failed", error),
            (sources + "Models/SwapKit/SwapKitSwapProvider.swift", "SwapKitErrorCopy.message(for: code, coin: coin", "origin: .userAction"),
            (sources + "Models/SwapKit/SwapKitSwapProvider.swift", "SwapKitErrorCopy.message(for: \"validation_error\"", "origin: .userAction"),
            (sources + "Models/Coinbase/Accounts/Account/CBAccount.swift",
             "transferToWallet - failure - \\(error)", error),
            (sources + "UI/DashPay/Setup/CreateUsername/CreateUsernameViewModel.swift",
             "CreateUsername: invitation claim refused", error),
            (sources + "UI/DashPay/Setup/CreateUsername/CreateUsernameViewModel.swift",
             "CreateUsername: purchase failed", error),
            (sources + "UI/DashPay/Setup/CreateUsername/CreateUsernameViewModel.swift",
             "CreateUsername: registration failed", error),
            (sources + "UI/Explore Dash/Views/DashSpend/DashSpendPayViewModel.swift",
             "Gift card purchase not opened", error),
            (sources + "UI/Menu/Settings/SettingsMenuViewModel.swift",
             "SettingsMenuViewModel: network switch failed", error),
            (sources + "UI/Menu/Tools/ZenLedger/ZenLedgerInfoSheet.swift",
             "ZenLedger error: ", error),
            (sources + "UI/Swap/EnterAddress/EnterAddressHostingController.swift",
             "Maya: Coinbase login failed", error),
            (sources + "UI/SwiftUI Components/QR/Scanner/QRCaptureView.swift",
             "QR Scanner: Torch toggle failed", error),
            (sources + "UI/Explore Dash/Merchants & ATMs/Details/POIDetailsViewController.swift",
             "PiggyCards: Token refresh failed with error", error),
            (sources + "Models/Uphold/Topper.swift",
             "Topper: failed to generate a JWT token", error),
            (sources + "Models/PaymentProtocol/BIP70PaymentService.swift",
             "BIP70: background broadcast of ", error),
            (uphold, "Maya Uphold: Failed to fetch/decode cards", "origin.log("),
            (uphold, "Maya Uphold: Failed to create card for", "origin.log("),
            (uphold, "Maya Uphold: Failed to create address on card", "origin.log("),
            (uphold, "Maya Coinbase: Direct lookup failed for", "origin.log("),
            (uphold, "Maya Coinbase: Account list fallback failed for", "origin.log("),
            (uphold, "fetchAndCacheUpholdAddress(for: coin, origin: ", ".refresh"),
            (uphold, "createAndCacheCoinbaseAddress(for: coin, origin: ", ".refresh"),
            (sources + "UI/Swap/EnterAddress/EnterAddressViewModel.swift",
             "addressProvider.fetchAndCacheUpholdAddress(for: coin", "origin: .userAction"),
            (sources + "UI/Swap/EnterAddress/EnterAddressViewModel.swift",
             "addressProvider.createAndCacheCoinbaseAddress(for: coin", "origin: .userAction"),
            // A database query outside the database swap is an error on any path (AC-01): every DAO line.
            (sources + "Models/Explore Dash/Model/DAO/GiftCardsDAO.swift",
             " failed: \\(error)", error),
            (sources + "Models/Tx Metadata/DAO/TransactionMetadataDAO.swift",
             " failed: \\(error)", error),
            (sources + "Models/Tx Metadata/DAO/IconBitmapDAO.swift",
             " failed: \\(error)", error),
            (sources + "Models/Swap/DAO/SwapOrdersDAO.swift",
             " failed: \\(error)", error),
            (sources + "Models/Voting/VoteHistoryDAO.swift",
             " failed: \\(error)", error),
            (sources + "Models/Taxes/Address/DAO/AddressUserInfoDAO.swift",
             " failed: \\(error)", error),
            (sources + "Models/Explore Dash/Infrastructure/DAO Impl/AtmDAO.swift",
             " failed: \\(error)", error),
            (sources + "Models/Explore Dash/Infrastructure/DAO Impl/MerchantDAO.swift",
             " failed: \\(error)", error),
            (sources + "Infrastructure/Database/DatabaseConnection.swift", "DatabaseConnection: \\(error)", error),
            // Opening Tools → Extended public key is a user action.
            (sources + "UI/Menu/Tools/ExtendedKeys/ExtendedPublicKeysModel.swift",
             "Extended public keys: BIP44 account 0 xpub read failed", error),
            (sources + "Infrastructure/Notifications/NotifiedEventStore.swift", " failed: \\(error)", error),
            (sources + "Models/Explore Dash/Infrastructure/Database Connection/ExploreDatabaseConnection.swift",
             "ExploreDatabaseConnection: connect failed", error),
            (sources + "Models/Explore Dash/ExploreDash.swift", "ExploreDash: configure failed", error),
            (sources + "Models/Swap/SwapTrackingService.swift", " late payout not saved", error),
            (sources + "Models/Swap/SwapTrackingService.swift", " wallet evidence not saved", error),
            (sources + "Models/Swap/SwapTrackingService.swift", " payout hash not saved", error),
            (sources + "UI/Home/Views/HomeViewModel.swift", "SwiftDashSDKWalletSource: ranged fetch failed", error),
            (sources + "UI/Home/Views/HomeViewModel.swift", "SwiftDashSDKWalletSource: filter-gate probe failed", error),
            (sources + "UI/Home/Views/HomeViewModel.swift", "HomeViewModel: PersistentTransaction fetch failed", error),
            // A failed read here falls back to the full wallet pass.
            (sources + "UI/Home/Views/HomeViewModel.swift", "SwiftDashSDKWalletSource: scoped fetch failed", warning),
            (sources + "UI/Home/Views/HomeViewModel.swift", "SwiftDashSDKWalletSource: timeline page fetch failed", warning),
            (sources + "UI/Home/Views/HomeViewModel.swift", "SwiftDashSDKWalletSource: timeline delta fetch failed", warning),
            // Best-effort seeding of test merchants, in Debug and TestFlight builds only.
            (sources + "Models/Explore Dash/Infrastructure/Database Connection/ExploreDatabaseConnection.swift",
             "Error adding PiggyCards test merchants", warning),
            // A swap failure shown on screen writes a line whatever its code: the copy logs only unmapped ones.
            (sources + "UI/Swap/Buy/EnterAmount/BuyEnterAmountViewModel.swift", "Swap: buy validation failed for ", error),
            (sources + "UI/Swap/Buy/RefundAddress/RefundAddressViewModel.swift", "Swap: buy order failed for ", error),
            (sources + "UI/Swap/Buy/RefundAddress/RefundAddressViewModel.swift", "Swap: buy order not created for ", error),
            // C: repeating, background and best-effort failures.
            (sources + "UI/Swap/Buy/EnterAmount/BuyEnterAmountViewModel.swift", "Swap: buy rate not loaded for ", warning),
            (sources + "UI/Swap/Convert/SwapConvertViewModel.swift", "Swap: quote request failed on the amount screen", warning),
            (sources + "UI/Swap/Convert/SwapConvertViewModel.swift", "Swap: rate not loaded on the amount screen", warning),
            (sources + "Models/Maya/MayaAPIService.swift", "Maya: address check for ", "logger.info("),
            (sources + "UI/Swap/Convert/SwapConvertViewModel.swift", "Swap: quote without an output amount", warning),
            (sources + "Models/SwapKit/SwapKitSwapProvider.swift", "SwapKit: prices not loaded", warning),
            (sources + "Models/Explore Dash/Services/DashSpend/CTX/CTXSpendTokenService.swift", "CTXSpend: Token refresh failed", warning),
            (sources + "Models/Uphold/Topper.swift", "Failed to get supported assets from Topper", warning),
            (sources + "Models/Uphold/Topper.swift", "Failed to decode supported assets from Topper", warning),
            (sources + "Models/Uphold/Topper.swift", "Topper: request failed", warning),
            (sources + "Models/Uphold/Topper.swift", "Topper: failed to decode JSON", warning),
            (dashSpend + "DashSpendPayViewModel.swift", "DashSpend updateMerchantInfo failed for provider", warning),
            (sources + "Models/Explore Dash/Services/ExploreDatabaseSyncManager.swift", "failed to open DB archive", warning),
            (sources + "Infrastructure/Notifications/NotificationDispatcher.swift", "NotificationDispatcher: failed to post", warning),
            (dashSpend + "GiftCardDetails/GiftCardDetailsViewModel.swift", "DashSpend: CTX gift card details not saved", error),
            (dashSpend + "GiftCardDetails/GiftCardDetailsViewModel.swift", "DashSpend: Failed to fetch gift card info", warning),
            (sdk + "SwiftDashSDKHost.swift", "DashPay unlock FAILED", warning),
            (sdk + "SwiftDashSDKHost.swift", " re-unlock failed", warning),
            (sources + "UI/Home/Tx Metadata/CustomIconMetadataProvider.swift", "Failed to fetch icon from URL", warning),
            (sources + "UI/Uphold/Portal/UpholdPortalModel.swift", "Error obtaining capabilities", warning),
            (dashSpend + "GiftCardDetails/GiftCardDetailsViewModel.swift", "DashSpend: Failed to fetch PiggyCards order status", warning),
            (avatar, "AvatarUpload: DELETE /3/image failed", warning),
            (sources + "Models/Explore Dash/Services/GeoRestrictionService.swift",
             "GeoRestrictionService: IP geolocation request failed", warning),
            (dashConnect, "DashConnect: response lookup failed", warning),
            (dashConnect, "DashConnect: response not deleted, its values not encoded", warning),
            (sources + "Models/SwapKit/SwapKitSwapProvider.swift", "SwapKit: route check ", warning),
            // A refused address is an answer, not a failure (a guard refusal).
            (sources + "Models/SwapKit/SwapKitSwapProvider.swift", "SwapKit: address check for ", "logger.info("),
            (sources + "Models/Swap/SwapTrackingService.swift", "the orders could not all be read — polling", warning),
            (sources + "Models/Swap/SwapTrackingService.swift", "not let go on a second look", warning),
            (dashSpend + "GiftCardDetails/GiftCardDetailsViewModel.swift", "Failed to create image from data for tx icon", warning),
            (sources + "UI/Home/Tx Metadata/CustomIconMetadataProvider.swift", "CustomIconMetadataProvider: Invalid icon URL", warning),
            (sources + "UI/Home/Tx Metadata/CustomIconMetadataProvider.swift",
             "CustomIconMetadataProvider: Failed to create image from data", warning),
            (sources + "UI/Swap/SelectCoin/SelectCoinViewModel.swift", "failed to load — ", warning),
            (votingStore, "Voting: contest list load failed", warning),
            (votingStore, " unreadable (", warning),
            (sources + "UI/Menu/Tools/MasternodesScreen.swift", "claimable balance (wallet): read failed", warning),
            (sources + "UI/Menu/Tools/Tracked Masternodes/TrackedMasternodeDetailScreen.swift",
             "claimable balance (tracked): read failed", warning),
            (sources + "Models/Explore Dash/Services/DashSpend/PiggyCards/PiggyCardsTokenService.swift",
             "PiggyCards: Token refresh failed\"", warning),
            (sources + "Models/Explore Dash/Services/DashSpend/PiggyCards/PiggyCardsTokenService.swift",
             "PiggyCards: Auto-login failed", warning),
            // CardsRelay sign-in: Log Out and sign-in are user actions; the sweeps, the state refresh and the check on
            // appear are background paths.
            (cardsRelay + "CardsRelayRepository.swift", "call=logout outcome=\\(outcome", error),
            (cardsRelay + "CardsRelayRepository.swift", "call=login outcome=storeUnreadable", error),
            (cardsRelay + "CardsRelayRepository.swift", "call=readState outcome=storeUnreadable", warning),
            (cardsRelay + "KeychainCardsRelaySessionStore.swift", "install sweep failed", warning),
            (cardsRelay + "KeychainCardsRelaySessionStore.swift", "sweep item failed", warning),
            (poiDetails, "call=checkSession outcome=unexpectedError", warning),
            (poiDetails, "call=logout outcome=failed", error),
        ]
        for row in rows {
            let lines = try sourceText(row.path).components(separatedBy: "\n")
            let hits = lines.indices.filter { lines[$0].contains(row.fragment) }
            XCTAssertFalse(hits.isEmpty, "\(row.path): no line holds \(row.fragment)")
            for index in hits {
                let call = lines[index] + (index > 0 ? lines[index - 1] : "")
                XCTAssertTrue(call.contains(row.expected), "\(row.path):\(index + 1) not \(row.expected) \(lines[index])")
            }
        }
        // A row above is satisfied by any hit: each DAO keeps all its failure lines.
        let failureLines = [
            // updateCardDetails throws its failure to GiftCardDetailsViewModel, which logs it.
            "Models/Explore Dash/Model/DAO/GiftCardsDAO.swift": 5,
            "Models/Tx Metadata/DAO/TransactionMetadataDAO.swift": 7,
            "Models/Tx Metadata/DAO/IconBitmapDAO.swift": 4,
            "Models/Swap/DAO/SwapOrdersDAO.swift": 6,
            "Models/Voting/VoteHistoryDAO.swift": 3,
            "Models/Taxes/Address/DAO/AddressUserInfoDAO.swift": 4,
            "Models/Explore Dash/Infrastructure/DAO Impl/AtmDAO.swift": 2,
            "Models/Explore Dash/Infrastructure/DAO Impl/MerchantDAO.swift": 4,
            "Infrastructure/Notifications/NotifiedEventStore.swift": 7,
        ]
        for (path, count) in failureLines {
            let lines = try sourceText(sources + path).components(separatedBy: "\n")
            XCTAssertEqual(lines.filter { $0.contains("logger.error(") && $0.contains(" failed: \\(error)") }.count, count, path)
        }
        // The approval line names the error's case without rendering the error.
        let connections = try sourceText(sources + "UI/DashConnect/ConnectionsViewModel.swift")
        XCTAssertFalse(connections.contains("String(describing: error)"))
        XCTAssertTrue(connections.contains("AppLogMessage.caseName(of: error)"))
    }

    /// Submit and Retry are the user's taps: their failure is an error. The refresh the screen
    /// runs on appear is a warning. Each quote request names its origin to the provider.
    @MainActor
    func testOrderPreviewFailureLevelFollowsItsOrigin() async {
        let provider = FailingQuoteProvider()
        let model = OrderPreviewViewModel(
            coin: SwapCryptoCurrency.supportedCoins[0], address: "bc1qxhgnnp745zryn2ud8hm6k3mygkkpkm35020js0",
            dashSatoshis: 100_000_000, fromDashAmount: "1", fromFiatAmount: "1", cryptoFiatRate: 1,
            fiatCurrencyCode: "USD",
            initialQuote: SwapQuoteResult(
                error: nil, expectedAmountOut: nil, fees: nil, inboundAddress: nil, memo: nil, executionNetwork: nil),
            swapProvider: provider, networkStatus: OnlineStatus())
        let capture = CapturingLogger(marker: "Swap: conversion failed for")
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }

        await model.onAppearLoad()
        _ = await model.retryQuote()
        DDLog.flushLog()

        XCTAssertEqual(capture.flags, [.warning, .error], "\(capture.texts)")
        XCTAssertEqual(provider.origins, [.refresh, .userAction])
    }

    /// The user's tap on the expired quote refreshes it: a failure there is an error, while the
    /// same refresh on appear stays a warning. Both the plain and the target-amount paths.
    @MainActor
    func testTappedQuoteRefreshFailureIsAnErrorAndTheAutomaticOneAWarning() async {
        for target in [nil, Decimal(1)] as [Decimal?] {
            let provider = FailingQuoteProvider()
            let model = OrderPreviewViewModel(
                coin: SwapCryptoCurrency.supportedCoins[0], address: "bc1qxhgnnp745zryn2ud8hm6k3mygkkpkm35020js0",
                dashSatoshis: 100_000_000, fromDashAmount: "1", fromFiatAmount: "1", cryptoFiatRate: 1,
                fiatCurrencyCode: "USD", targetReceiveAmount: target,
                initialQuote: SwapQuoteResult(
                    error: nil, expectedAmountOut: nil, fees: nil, inboundAddress: nil, memo: nil, executionNetwork: nil),
                swapProvider: provider, networkStatus: OnlineStatus())
            let capture = CapturingLogger(marker: "Swap: conversion failed for")
            DDLog.add(capture, with: .all)

            await model.onAppearLoad()
            model.remainingSubmitSeconds = 0
            await model.handlePrimaryAction()
            DDLog.flushLog()
            DDLog.remove(capture)

            XCTAssertEqual(capture.flags, [.warning, .error], "target \(String(describing: target)): \(capture.texts)")
            XCTAssertEqual(provider.origins, [.refresh, .userAction], "target \(String(describing: target))")
        }
    }

    /// The screen hands its origin on to the unmapped-code line, for a quote answer and for the
    /// error the converge path throws.
    @MainActor
    func testOrderPreviewHandsItsOriginToTheUnmappedCodeLine() async {
        for target in [nil, Decimal(1)] as [Decimal?] {
            let provider = FailingQuoteProvider()
            provider.code = "someNewCode"
            let model = OrderPreviewViewModel(
                coin: SwapCryptoCurrency.supportedCoins[0], address: "bc1qxhgnnp745zryn2ud8hm6k3mygkkpkm35020js0",
                dashSatoshis: 100_000_000, fromDashAmount: "1", fromFiatAmount: "1", cryptoFiatRate: 1,
                fiatCurrencyCode: "USD", targetReceiveAmount: target,
                initialQuote: SwapQuoteResult(
                    error: nil, expectedAmountOut: nil, fees: nil, inboundAddress: nil, memo: nil, executionNetwork: nil),
                swapProvider: provider, networkStatus: OnlineStatus())
            let capture = CapturingLogger(marker: "SwapKit: unmapped swap error for")
            DDLog.add(capture, with: .all)

            await model.onAppearLoad()
            model.remainingSubmitSeconds = 0
            await model.handlePrimaryAction()
            _ = await model.retryQuote()
            DDLog.flushLog()
            DDLog.remove(capture)

            XCTAssertEqual(capture.flags, [.warning, .error, .error], "target \(String(describing: target)): \(capture.texts)")
        }
    }

    /// The same Uphold lookup runs on its own when the screen opens and after the user's login:
    /// its failure takes the level of whoever asked. Without a token it fails before the network.
    /// With one it would send that session's token, so it is skipped.
    func testAnUpholdLookupFailureTakesItsOriginsLevel() async throws {
        try XCTSkipUnless(
            KeychainStore.string(account: "DW_UPHOLD_ACCESS_TOKEN") == nil, "the test host holds an Uphold session")
        let capture = CapturingLogger(marker: "Maya Uphold: No access token available for fetching cards")
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }

        _ = await ExchangeAddressProvider().fetchUpholdCards(origin: .refresh)
        _ = await ExchangeAddressProvider().fetchUpholdCards(origin: .userAction)
        DDLog.flushLog()

        XCTAssertEqual(capture.flags, [.warning, .error], "\(capture.texts)")
    }

    /// Buy's Continue is the user's tap: an unmapped code there is an error.
    @MainActor
    func testBuyContinueHandsTheUsersOriginToTheUnmappedCodeLine() async {
        let model = BuyEnterAmountViewModel(
            coin: SwapCryptoCurrency.supportedCoins[0], swapProvider: FailingQuoteProvider(), networkStatus: OnlineStatus())
        let capture = CapturingLogger(marker: "SwapKit: unmapped swap error for")
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }

        for _ in 0 ..< 100 where model.isLoading || model.statusMessage == nil && model.cryptoAmountString.isEmpty {
            try? await _Concurrency.Task.sleep(for: .milliseconds(10))
            model.setInput("1")
        }
        await model.attemptContinue { _, _ in XCTFail("the order was refused") }
        DDLog.flushLog()

        XCTAssertEqual(capture.flags, [.error], "\(capture.texts)")
    }

    /// A DashConnect approval stopped by a failure is an error; the user's cancelled PIN is an
    /// info line.
    @MainActor
    func testApprovalStoppedIsAnErrorUnlessTheUserCancelled() {
        let capture = CapturingLogger(marker: "DASHCONNECT :: approval stopped:")
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }

        ConnectionsViewModel.logApprovalStopped(DashConnectPlatformError.authorizationCancelled)
        ConnectionsViewModel.logApprovalStopped(DashConnectPlatformError.approvalOutOfDate)
        ConnectionsViewModel.logApprovalStopped(DashConnectPlatformError.networkRefused(code: 10_212), offersTopUp: true)
        DDLog.flushLog()

        XCTAssertEqual(capture.flags, [.info, .error, .error], "\(capture.texts)")
        guard capture.texts.count == 3 else { return }
        XCTAssertTrue(capture.texts[0].hasSuffix("approval stopped: authorizationCancelled"), "\(capture.texts)")
        XCTAssertTrue(capture.texts[1].hasSuffix("ERROR 🔗 DASHCONNECT :: approval stopped: approvalOutOfDate"), "\(capture.texts)")
        XCTAssertTrue(capture.texts[2].hasSuffix("approval stopped: networkRefused 10212, top-up offered"), "\(capture.texts)")
    }

    /// The authorization line under it: the user's cancelled PIN is info, anything else an error,
    /// both with the same wording.
    @MainActor
    func testDashConnectAuthorizationFailureIsAnErrorUnlessTheUserCancelled() {
        let capture = CapturingLogger(marker: "DASHCONNECT :: authorization failed — ")
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }

        PlatformDashConnectDataSource.logAuthorizationFailure(DashConnectPlatformError.authorizationCancelled)
        PlatformDashConnectDataSource.logAuthorizationFailure(DashConnectPlatformError.authorizationFailed)
        DDLog.flushLog()

        XCTAssertEqual(capture.flags, [.info, .error], "\(capture.texts)")
        XCTAssertTrue(capture.texts.first?.hasSuffix("authorizationCancelled") ?? false, "\(capture.texts)")
    }

    /// A cancelled PIN is info on the sweep and gift card lines, in each form the payment reports
    /// it; any other failure is an error.
    @MainActor
    func testACancelledPINIsInfoOnTheSweepAndGiftCardLines() {
        let domain = "org.dashfoundation.dash.wallet-send-service"
        let walletCancel = NSError(domain: domain, code: 1)
        let rejected = NSError(domain: domain, code: 9)
        XCTAssertTrue(WalletSendService.isAuthenticationCancelledError(walletCancel))
        XCTAssertTrue(WalletSendService.isBroadcastRejectedError(rejected))
        for (marker, wording, log) in [
            ("TestScreen: sweep", " failed: ", { WalletSendService.logCoinJoinSweepFailure($0, at: "TestScreen: sweep", to: AppLogger(category: "test")) }),
            ("Gift card purchase", " failed with error: ", { DashSpendPayViewModel.logPurchaseFailure($0) }),
        ] as [(String, String, (Error) -> Void)] {
            let capture = CapturingLogger(marker: marker)
            DDLog.add(capture, with: .all)
            log(walletCancel)
            log(BIP70Error.authCancelled)
            log(DashSpendError.authenticationCancelled)
            log(rejected)
            DDLog.flushLog()
            DDLog.remove(capture)

            XCTAssertEqual(capture.flags, [.info, .info, .info, .error], "\(capture.texts)")
            // Only the level tells a cancel from a failure: a search on the wording finds both (AC-09).
            XCTAssertEqual(capture.texts.filter { $0.contains(marker + wording) }.count, 4, "\(capture.texts)")
            XCTAssertEqual(capture.texts.filter { $0.contains(AppLogMessage.redacted) }, [])
            if marker == "TestScreen: sweep" {
                let expected = marker + wording + WalletSendService.coinJoinSweepLogLine(for: rejected)
                XCTAssertTrue(capture.texts.last?.hasSuffix(expected) ?? false, "\(capture.texts)")
            }
        }
    }

    /// An unmapped SwapKit error is logged at the level of the request it answers.
    func testUnmappedSwapErrorTakesItsOriginsLevel() {
        let capture = CapturingLogger(marker: "SwapKit: unmapped swap error for")
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }

        for origin in [SwapActionOrigin.refresh, .userAction] {
            _ = SwapKitErrorCopy.message(for: "someNewCode", coin: SwapCryptoCurrency.supportedCoins[0], origin: origin)
        }
        DDLog.flushLog()

        XCTAssertEqual(capture.flags, [.warning, .error], "\(capture.texts)")
        XCTAssertTrue(capture.texts.first?.contains("code: someNewCode") ?? false, "\(capture.texts)")
    }

    /// The address check runs from the user's Continue: a request that fails is an error.
    @MainActor
    func testAFailedAddressCheckIsAnError() async {
        let stub = MoyaProvider<SwapKitEndpoint>(
            endpointClosure: { target in
                Endpoint(
                    url: target.baseURL.appendingPathComponent(target.path).absoluteString,
                    sampleResponseClosure: { .networkResponse(500, Data()) },
                    method: target.method, task: target.task, httpHeaderFields: target.headers)
            },
            stubClosure: MoyaProvider.immediatelyStub)
        let provider = SwapKitSwapProvider(api: SwapKitAPIService(provider: stub))
        let capture = CapturingLogger(marker: "SwapKit: address validation request failed")
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }

        let message = await provider.validateAddress(destination: "bc1qxhgnnp745zryn2ud8hm6k3mygkkpkm35020js0", toAsset: "BTC.BTC")
        DDLog.flushLog()

        XCTAssertNotNil(message)
        XCTAssertEqual(capture.flags, [.error], "\(capture.texts)")
    }

    private func stub<T: TargetType>(_ status: Int, _ body: String) -> MoyaProvider<T> {
        MoyaProvider<T>(
            endpointClosure: { target in
                Endpoint(
                    url: target.baseURL.appendingPathComponent(target.path).absoluteString,
                    sampleResponseClosure: { .networkResponse(status, Data(body.utf8)) },
                    method: target.method, task: target.task, httpHeaderFields: target.headers)
            },
            stubClosure: MoyaProvider.immediatelyStub)
    }

    /// Only 400, 404 and 422 are a verdict on the address. Any other status is an error with its
    /// status, even when its body is a decodable refusal or has no error at all.
    @MainActor
    func testAnAddressCheckTheServerFailedIsAnErrorWithItsStatusNotARefusal() async {
        let refusal = #"{"error":"invalidDestinationAddress"}"#
        for (status, body) in [(400, refusal), (404, refusal), (422, refusal),
                               (401, refusal), (429, refusal), (500, refusal), (503, "{}")] {
            let verdict = [400, 404, 422].contains(status)
            let maya = CapturingLogger(marker: "Maya: address check")
            let swapKit = CapturingLogger(marker: "SwapKit: address")
            DDLog.add(maya, with: .all)
            DDLog.add(swapKit, with: .all)
            let mayaAnswer = await MayaAPIService(provider: stub(status, body)).validateAddress(destination: "x", toAsset: "BTC.BTC")
            _ = await SwapKitSwapProvider(api: SwapKitAPIService(provider: stub(status, body)))
                .validateAddress(destination: "x", toAsset: "BTC.BTC")
            DDLog.flushLog()
            DDLog.remove(maya)
            DDLog.remove(swapKit)

            XCTAssertEqual(mayaAnswer, body == "{}" ? nil : "invalidDestinationAddress", "the screen's answer is unchanged")
            for lines in [maya, swapKit] {
                XCTAssertEqual(lines.flags, [verdict ? .info : .error], "\(status) \(lines.texts)")
                if !verdict {
                    XCTAssertTrue(lines.texts.first?.contains("statusCode=\(status)") ?? false, "\(lines.texts)")
                    XCTAssertFalse(lines.texts.first?.contains("refused") ?? true, "\(lines.texts)")
                }
            }
        }
    }

    /// The re-check of a no-route goes through the same line as the first check.
    func testTheAddressReCheckLogsThroughTheSameFailureLine() throws {
        let text = try sourceText("DashWallet/Sources/Models/SwapKit/SwapKitSwapProvider.swift")
        XCTAssertEqual(text.components(separatedBy: "addressCheckAnswer(from: error").count - 1, 2)
        XCTAssertFalse(text.contains("return decodedQuoteResponse(from: error)"))
    }

    /// A pool without a price leaves the same line as pools that did not load.
    @MainActor
    func testAnAmountScreenRateWithoutAPriceIsAWarning() async {
        let capture = CapturingLogger(marker: "Swap: rate not loaded on the amount screen")
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }
        let provider = FailingQuoteProvider()
        provider.priceUSD = "0"

        let model = SwapConvertViewModel(
            coin: SwapCryptoCurrency.supportedCoins[0], address: "x", swapProvider: provider, networkStatus: OnlineStatus())
        for _ in 0 ..< 100 where capture.flags.isEmpty {
            try? await _Concurrency.Task.sleep(for: .milliseconds(10))
            DDLog.flushLog()
        }

        withExtendedLifetime(model) {
            XCTAssertEqual(capture.flags, [.warning], "\(capture.texts)")
            XCTAssertTrue(capture.texts.first?.contains("RateError.unavailable") ?? false, "\(capture.texts)")
        }
    }

    /// A price request that fails leaves its cause: the pools come back without prices.
    @MainActor
    func testAFailedPriceRequestIsAWarningWithItsStatus() async throws {
        let prices = MoyaProvider<SwapKitEndpoint>(
            endpointClosure: { target in
                let response: EndpointSampleResponse
                if case .getPrices = target {
                    response = .networkResponse(429, Data())
                } else {
                    response = .networkResponse(200, Data(#"["BTC.BTC"]"#.utf8))
                }
                return Endpoint(
                    url: target.baseURL.appendingPathComponent(target.path).absoluteString,
                    sampleResponseClosure: { response },
                    method: target.method, task: target.task, httpHeaderFields: target.headers)
            },
            stubClosure: MoyaProvider.immediatelyStub)
        let capture = CapturingLogger(marker: "SwapKit: prices not loaded")
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }

        _ = try? await SwapKitSwapProvider(api: SwapKitAPIService(provider: prices)).fetchPools()
        DDLog.flushLog()

        XCTAssertEqual(capture.flags, [.warning], "\(capture.texts)")
        XCTAssertTrue(capture.texts.first?.contains("statusCode=429") ?? false, "\(capture.texts)")
    }

    /// SwapKit's quote failure line takes the level of the request's origin.
    @MainActor
    func testSwapKitQuoteFailureLevelFollowsItsOrigin() {
        let capture = CapturingLogger(marker: "SwapKit: quote/swap failed")
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }

        let provider = SwapKitSwapProvider()
        _ = provider.errorResult("noRoutesFound", origin: .refresh)
        _ = provider.errorResult("noRoutesFound", origin: .userAction)
        DDLog.flushLog()

        XCTAssertEqual(capture.flags, [.warning, .error], "\(capture.texts)")
    }

    /// The origin a caller hands to `fetchQuote` reaches SwapKit's failure line: the request
    /// runs against a stubbed API that has no route for the asset.
    @MainActor
    func testSwapKitFetchQuotePassesItsOriginToTheFailureLine() async throws {
        let stub = MoyaProvider<SwapKitEndpoint>(
            endpointClosure: { target in
                let response: EndpointSampleResponse
                if case .quote = target {
                    response = .networkResponse(200, Data(#"{"routes":[]}"#.utf8))
                } else {
                    response = .networkResponse(500, Data())
                }
                return Endpoint(
                    url: target.baseURL.appendingPathComponent(target.path).absoluteString,
                    sampleResponseClosure: { response },
                    method: target.method, task: target.task, httpHeaderFields: target.headers)
            },
            stubClosure: MoyaProvider.immediatelyStub)
        let provider = SwapKitSwapProvider(api: SwapKitAPIService(provider: stub))
        let capture = CapturingLogger(marker: "SwapKit: quote/swap failed")
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }

        let refreshed = try await provider.fetchQuote(
            dashSatoshis: 100_000_000, toAsset: "BTC.BTC", destination: "bc1qxhgnnp745zryn2ud8hm6k3mygkkpkm35020js0",
            origin: .refresh)
        let submitted = try await provider.fetchQuote(
            dashSatoshis: 100_000_000, toAsset: "BTC.BTC", destination: "bc1qxhgnnp745zryn2ud8hm6k3mygkkpkm35020js0",
            origin: .userAction)
        DDLog.flushLog()

        XCTAssertNotNil(refreshed.error)
        XCTAssertNotNil(submitted.error)
        XCTAssertEqual(capture.flags, [.warning, .error], "\(capture.texts)")
    }
    #endif

    private func sourceText(_ path: String) throws -> String {
        try String(contentsOf: repositoryRoot.appendingPathComponent(path), encoding: .utf8)
    }

    /// Every Swift file under `DashWallet/Sources`, by repository path.
    private func appSources() throws -> [(String, String)] {
        let sources = repositoryRoot.appendingPathComponent("DashWallet/Sources")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        XCTAssertGreaterThan(files.count, 100)
        return try files.map { url in
            (url.path.replacingOccurrences(of: repositoryRoot.path + "/", with: ""),
             try String(contentsOf: url, encoding: .utf8))
        }
    }

    /// The one line of a repository source file that contains `fragment`.
    private func sourceLine(_ path: String, containing fragment: String) throws -> String {
        let text = try sourceText(path)
        let matches = text.split(separator: "\n").filter { $0.contains(fragment) }
        XCTAssertEqual(matches.count, 1, "\(path): \(fragment)")
        return matches.first.map(String.init) ?? ""
    }

    private func assertPrivate(
        _ path: String, line fragment: String, values: [String],
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let source = try sourceLine(path, containing: fragment)
        for value in values {
            XCTAssertTrue(
                source.contains("\\(\(value), privacy: .private)"),
                "\(value) is not private: \(source)", file: file, line: line)
        }
    }
}
