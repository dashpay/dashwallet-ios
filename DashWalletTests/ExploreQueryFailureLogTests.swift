//
//  ExploreQueryFailureLogTests.swift
//  DashWalletTests
//

import MapKit
import SQLite
import SQLite3
import XCTest
@testable import dashpay

/// A failed Explore query is a Transient failure only on the in-memory stand-in
/// used during the database swap (a warning, written without holding up the
/// caller). On the downloaded database it is an error, written before the call
/// returns. Either line names the failed operation and writes the error as its
/// Error summary (AC-01, AC-06).
final class ExploreQueryFailureLogTests: XCTestCase {
    private var databaseURL: URL!
    private var logsDirectory: URL!
    private var fileLogger: DDFileLogger!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let id = UUID().uuidString
        databaseURL = FileManager.default.temporaryDirectory.appendingPathComponent("explore-query-failure-\(id).sqlite")
        logsDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("explore-query-failure-logs-\(id)")
    }

    override func tearDownWithError() throws {
        if let fileLogger {
            DDLog.remove(fileLogger)
        }
        try? FileManager.default.removeItem(at: databaseURL)
        try? FileManager.default.removeItem(at: logsDirectory)
        try super.tearDownWithError()
    }

    func testQueryFailureOnTheDownloadedDatabaseIsAnErrorInTheLogFileWhenTheCallReturns() throws {
        let connection = ExploreDatabaseConnection()
        // An on-disk database without Explore's tables: every query fails.
        connection.db = try Connection(databaseURL.path)
        attachFileLogger(level: .info)

        let items: [AtmTestRow] = try connection.execute(query: "SELECT * FROM missing_table", operation: "atm items")

        // No flush: an error line is written before the call returns.
        let line = try XCTUnwrap(logLines().first { $0.contains("ExploreDatabaseConnection: query failed") })
        XCTAssertEqual(items.count, 0)
        XCTAssertTrue(line.contains("explore-database-connection - ERROR ExploreDatabaseConnection: query failed (atm items): Result.error"), line)
        XCTAssertTrue(line.contains("code=1"), line)
        XCTAssertFalse(line.contains("no such table"), line)
        XCTAssertFalse(line.contains("missing_table"), line)
        XCTAssertFalse(line.contains(databaseURL.lastPathComponent), line)
    }

    func testQueryFailureOnTheInMemoryStandInIsAWarningInTheLogFileOnAReleaseLevelFilter() throws {
        let connection = ExploreDatabaseConnection()
        try connection.useInMemoryStandIn()
        attachFileLogger(level: .info)

        let items: [AtmTestRow] = try connection.execute(query: "SELECT * FROM missing_table", operation: "merchant territories")
        DDLog.flushLog()

        let lines = try logLines().filter { $0.contains("ExploreDatabaseConnection: query failed") }
        XCTAssertEqual(items.count, 0)
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines.first?.contains(
            "explore-database-connection - WARNING ExploreDatabaseConnection: query failed on the in-memory stand-in (merchant territories): Result.error"
        ) ?? false, lines.first ?? "")
        XCTAssertFalse(lines.first?.contains("no such table") ?? true)
    }

    /// `abs` of the smallest integer fails when the row is read, after the statement was prepared.
    func testAFailureWhileReadingRowsIsTheFailureLineNotATrap() throws {
        let connection = ExploreDatabaseConnection()
        connection.db = try Connection(databaseURL.path)
        try connection.db.execute("""
            CREATE TABLE numbers (n INTEGER);
            INSERT INTO numbers VALUES (1), (-9223372036854775808);
            CREATE VIEW failing AS SELECT abs(n) AS value FROM numbers;
            """)
        attachFileLogger(level: .info)

        let typed: [AtmTestRow] = try connection.execute(query: Table("failing"), operation: "typed rows")
        let text: [AtmTestRow] = try connection.execute(query: "SELECT * FROM failing", operation: "text rows")

        XCTAssertEqual(typed.count + text.count, 0)
        let lines = try logLines().filter { $0.contains("ExploreDatabaseConnection: query failed") }
        XCTAssertEqual(lines.count, 2, "\(lines)")
        XCTAssertTrue(lines.first?.contains("ERROR ExploreDatabaseConnection: query failed (typed rows): Result.error") ?? false, "\(lines)")
        XCTAssertTrue(lines.last?.contains("ERROR ExploreDatabaseConnection: query failed (text rows): Result.error") ?? false, "\(lines)")
    }

    /// Reads that forward their failure or fall back still leave a line: the count in each of its
    /// branches, the schema check and a missing connection.
    func testAFailedCountSchemaCheckOrMissingConnectionLeavesALine() throws {
        let connection = ExploreDatabaseConnection()
        connection.db = try Connection(databaseURL.path)
        attachFileLogger(level: .info)
        let dao = MerchantDAO(dbConnection: connection)
        let corner = CLLocationCoordinate2D(latitude: 1, longitude: 1)
        let bounds = ExploreMapBounds(rect: MKMapRect(origin: MKMapPoint(corner), size: MKMapSize(width: 1000, height: 1000)))
        func count(_ bounds: ExploreMapBounds?, _ point: CLLocationCoordinate2D?) {
            let done = expectation(description: "count")
            dao.allLocationsCount(for: "m", in: bounds, userPoint: point) { result in
                if case .success = result { XCTFail("the count succeeded") }
                done.fulfill()
            }
            wait(for: [done], timeout: 5)
        }

        count(nil, nil)
        count(bounds, nil)
        count(bounds, corner)
        let failed = try logLines().filter {
            $0.contains("ERROR ExploreDatabaseConnection: query failed (merchant location count): Result.error")
        }
        XCTAssertEqual(failed.count, 3, "\(failed)")

        connection.db = nil
        count(nil, nil)
        let typed: [AtmTestRow] = try connection.execute(query: Table("t"), operation: "typed rows")
        let text: [AtmTestRow] = try connection.execute(query: "SELECT 1", operation: "text rows")
        XCTAssertEqual(typed.count + text.count, 0)

        let unreadable = databaseURL.appendingPathExtension("bad")
        try Data(repeating: 0x41, count: 4096).write(to: unreadable)
        defer { try? FileManager.default.removeItem(at: unreadable) }
        XCTAssertTrue(ExploreDatabaseConnection.hasOutdatedSchema(at: unreadable))
        DDLog.flushLog()

        let lines = try logLines()
        for operation in ["merchant location count", "typed rows", "text rows"] {
            XCTAssertEqual(lines.filter { $0.contains("WARNING ExploreDatabaseConnection: no connection (\(operation))") }.count, 1, operation)
        }
        XCTAssertEqual(lines.filter { $0.contains("WARNING ExploreDatabaseConnection: schema not read: Result.error") }.count, 1)
    }

    /// The rows of every query behind a failure line are read with the throwing iterator:
    /// `Statement`'s and `AnySequence<Row>`'s own iteration traps on a read error, so its line
    /// is never written.
    func testNoDAOReadsRowsWithATrappingIterator() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("DashWallet/Sources/Models")
        let files = [
            "Explore Dash/Infrastructure/Database Connection/ExploreDatabaseConnection.swift",
            "Explore Dash/Infrastructure/DAO Impl/MerchantDAO.swift",
            "Explore Dash/Infrastructure/DAO Impl/AtmDAO.swift",
            "Explore Dash/Model/DAO/GiftCardsDAO.swift",
            "Tx Metadata/DAO/IconBitmapDAO.swift",
            "Tx Metadata/DAO/TransactionMetadataDAO.swift",
            "Taxes/Address/DAO/AddressUserInfoDAO.swift",
            "Swap/DAO/SwapOrdersDAO.swift",
            "Voting/VoteHistoryDAO.swift",
        ]
        let trapping = try NSRegularExpression(pattern:
            #"in (try )?(db|connection|self\.db)\.prepare\(|\.prepare\([^\n]*\)\.(map|compactMap|forEach|makeIterator)|in (rows|statement|items) \{|\.makeIterator\(\)"#)
        for file in files {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            let hit = trapping.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
            XCTAssertNil(hit, "\(file): \(hit.flatMap { Range($0.range, in: text) }.map { String(text[$0]) } ?? "")")
        }
    }

    /// Through a DAO: the failed query gives one failure line, naming the operation.
    func testAFailedDAOQueryWritesExactlyOneFailureLineNamingTheOperation() throws {
        let connection = ExploreDatabaseConnection()
        connection.db = try Connection(databaseURL.path)
        attachFileLogger(level: .info)
        let done = expectation(description: "items")

        // An error line is on disk before the call that writes it returns: no flush.
        let dao = AtmDAO(dbConnection: connection)
        dao.items(filters: [:], offset: nil) { _ in done.fulfill() }
        withExtendedLifetime(dao) { wait(for: [done], timeout: 5) }

        let lines = try logLines().filter { $0.contains("ExploreDatabaseConnection: ") || $0.contains("AtmDAO: ") }
        XCTAssertEqual(lines.count, 1, "\(lines)")
        XCTAssertTrue(lines.first?.contains("ERROR ExploreDatabaseConnection: query failed (atm items): Result.error") ?? false, "\(lines)")
        XCTAssertFalse(lines.first?.contains("no such table") ?? true)
    }

    /// The wallet database's DAOs: each failed query writes one error line with the operation and
    /// the error's summary. The shared connection points at an empty database for the test.
    func testEachFailedWalletDAOQueryWritesOneErrorLine() async throws {
        let walletDatabase = DatabaseConnection.shared.db
        defer { DatabaseConnection.shared.db = walletDatabase }
        let giftCards = GiftCardsDAOImpl()
        let icons = IconBitmapDAOImpl()
        let metadata = TransactionMetadataDAOImpl()
        // Two of them start loading their cache when made, in a task this test cannot await. A read
        // on the wallet's own database gives that load time, but does not wait for it.
        _ = await giftCards.all()
        _ = await icons.getBitmap(id: Data([1]))
        DatabaseConnection.shared.db = try Connection(databaseURL.path)
        let id = Data(repeating: 0xab, count: 32)

        let operations: [(name: String, run: () async -> Void)] = [
            ("GiftCardsDAO: get failed: ", { _ = await giftCards.get(byTxId: id) }),
            ("IconBitmapDAO: getBitmap failed: ", { _ = await icons.getBitmap(id: id) }),
            ("TransactionMetadataDAO: get failed: ", { _ = metadata.get(by: id, walletId: nil, ignoreCache: true) }),
        ]
        for operation in operations {
            let capture = CapturingLogger(marker: operation.name)
            DDLog.add(capture, with: .all)
            await operation.run()
            DDLog.flushLog()
            DDLog.remove(capture)

            XCTAssertEqual(capture.flags, [.error], "\(operation.name) \(capture.texts)")
            let line = capture.texts.first ?? ""
            XCTAssertTrue(line.contains(operation.name + "Result.error"), line)
            XCTAssertTrue(line.contains("code=1"), line)
            XCTAssertFalse(line.contains("no such table"), line)
        }
    }

    // MARK: Gift-card enrichment: one warning per results page (AC-05)

    func testFailingPageWritesOneWarningWithTheFailedCountAndTheErrorSummary() throws {
        let connection = ExploreDatabaseConnection()
        // No gift_card_providers table: the provider query fails for every gift-card merchant.
        connection.db = try Connection(databaseURL.path)
        let page = (1...3).map { giftCardMerchant(id: $0) } + [cashMerchant(id: 4)]

        let lines = try enrichmentLines { _ = MerchantDAO(dbConnection: connection).enrichedWithGiftCardProviders(page) }

        XCTAssertEqual(lines.count, 1, "\(lines)")
        XCTAssertEqual(lines.first?.flag, DDLogFlag.warning)
        let text = lines.first?.text ?? ""
        XCTAssertTrue(text.contains("MerchantDAO: gift card providers not fetched for 3 merchant(s); first: Result.error"), text)
        XCTAssertTrue(text.contains("code=1"), text)
        XCTAssertFalse(text.contains("no such table"), text)
    }

    /// The summary on the page's line is the first failure in page order, not a later one.
    /// The two merchants fail to prepare with different codes: an authorizer denies one
    /// (SQLITE_AUTH, 23) and breaks on the other (SQLITE_ERROR, 1).
    func testThePageLineCarriesTheFirstFailureInPageOrder() throws {
        let db = try Connection(databaseURL.path)
        try db.execute("""
            CREATE TABLE gift_card_providers (merchantId TEXT, provider TEXT, savingsPercentage INTEGER,
            denominationsType TEXT, sourceId TEXT, active INTEGER)
            """)
        let connection = ExploreDatabaseConnection()
        connection.db = db
        let page = [giftCardMerchant(id: 1), giftCardMerchant(id: 2)]
        let deny = Int32(SQLITE_DENY), malfunction: Int32 = 99

        for (answers, firstCode, laterCode) in [([deny, malfunction], "code=23", "code=1"), ([malfunction, deny], "code=1", "code=23")] {
            PrepareAuthorizer.answers = answers
            sqlite3_set_authorizer(db.handle, PrepareAuthorizer.callback, nil)
            defer { sqlite3_set_authorizer(db.handle, nil, nil) }

            let lines = try enrichmentLines { _ = MerchantDAO(dbConnection: connection).enrichedWithGiftCardProviders(page) }

            XCTAssertEqual(lines.count, 1, "\(lines)")
            let text = lines.first?.text ?? ""
            XCTAssertTrue(text.contains("not fetched for 2 merchant(s); first: Result.error"), text)
            XCTAssertNotNil(text.range(of: firstCode + #"\b"#, options: .regularExpression), text)
            XCTAssertNil(text.range(of: laterCode + #"\b"#, options: .regularExpression), text)
        }
    }

    func testCleanPageWritesNoEnrichmentLine() throws {
        let connection = ExploreDatabaseConnection()
        let db = try Connection(databaseURL.path)
        try db.execute("""
            CREATE TABLE gift_card_providers (merchantId TEXT, provider TEXT, savingsPercentage INTEGER,
            denominationsType TEXT, sourceId TEXT, active INTEGER)
            """)
        connection.db = db
        let page = (1...3).map { giftCardMerchant(id: $0) }

        let lines = try enrichmentLines { _ = MerchantDAO(dbConnection: connection).enrichedWithGiftCardProviders(page) }

        XCTAssertEqual(lines.count, 0, "\(lines)")
    }

    func testMissingConnectionWritesOneSeparateWarningPerPage() throws {
        let connection = ExploreDatabaseConnection()
        connection.db = nil
        let page = (1...3).map { giftCardMerchant(id: $0) }

        let lines = try enrichmentLines { _ = MerchantDAO(dbConnection: connection).enrichedWithGiftCardProviders(page) }

        XCTAssertEqual(lines.map { $0.flag }, [DDLogFlag.warning])
        XCTAssertTrue(lines.first?.text.contains("MerchantDAO: database connection is nil; gift card providers not attached") ?? false)
    }

    func testFailedEnrichmentOnATemporaryExploreDatabaseWritesOneWarningLineInTheLogFile() throws {
        let connection = ExploreDatabaseConnection()
        connection.db = try Connection(databaseURL.path)
        attachFileLogger(level: .info)
        let page = (1...5).map { giftCardMerchant(id: $0) }

        _ = MerchantDAO(dbConnection: connection).enrichedWithGiftCardProviders(page)
        DDLog.flushLog()

        let lines = try logLines().filter { $0.contains("MerchantDAO:") }
        XCTAssertEqual(lines.count, 1, "\(lines)")
        XCTAssertTrue(lines.first?.contains("WARNING MerchantDAO: gift card providers not fetched for 5 merchant(s)") ?? false)
    }

    private func enrichmentLines(_ body: () -> Void) throws -> [(flag: DDLogFlag, text: String)] {
        let capture = CapturingLogger(marker: "MerchantDAO:")
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }
        body()
        DDLog.flushLog()
        return Array(zip(capture.flags, capture.texts)).map { (flag: $0.0, text: $0.1) }
    }

    private func giftCardMerchant(id: Int64) -> ExplorePointOfUse {
        place(id: id, merchant: ExplorePointOfUse.Merchant(
            merchantId: "merchant-\(id)", paymentMethod: .giftCard, type: .online, deeplink: nil,
            savingsBasisPoints: 0, denominationsType: "range", denominations: [], redeemType: "online",
            giftCardProviders: []))
    }

    private func cashMerchant(id: Int64) -> ExplorePointOfUse {
        place(id: id, merchant: ExplorePointOfUse.Merchant(
            merchantId: "merchant-\(id)", paymentMethod: .dash, type: .physical, deeplink: nil,
            savingsBasisPoints: 0, denominationsType: nil, denominations: [], redeemType: nil,
            giftCardProviders: []))
    }

    private func place(id: Int64, merchant: ExplorePointOfUse.Merchant) -> ExplorePointOfUse {
        ExplorePointOfUse(
            id: id, name: "Place \(id)", category: .merchant(merchant), active: true, city: nil, territory: nil,
            address1: nil, address2: nil, address3: nil, address4: nil, latitude: nil, longitude: nil,
            website: nil, phone: nil, logoLocation: nil, coverImage: nil, source: nil)
    }

    /// A file logger of its own, in a per-test directory, at the level a
    /// release build logs at (debug lines dropped).
    private func attachFileLogger(level: DDLogLevel) {
        let manager = DDLogFileManagerDefault(logsDirectory: logsDirectory.path)
        let logger = DDFileLogger(logFileManager: manager)
        DDLog.add(logger, with: level)
        fileLogger = logger
    }

    private func logLines() throws -> [String] {
        try fileLogger.logFileManager.sortedLogFilePaths
            .map { try String(contentsOfFile: $0, encoding: .utf8) }
            .joined(separator: "\n")
            .components(separatedBy: "\n")
    }
}

private struct AtmTestRow: RowDecodable {
    init(row: Row) {}
}

/// Answers each statement's prepare with the next of `answers` (one per SELECT).
private enum PrepareAuthorizer {
    static var answers: [Int32] = []

    static let callback: @convention(c) (
        UnsafeMutableRawPointer?, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?
    ) -> Int32 = { _, action, _, _, _, _ in
        guard action == SQLITE_SELECT, !answers.isEmpty else { return SQLITE_OK }
        return answers.removeFirst()
    }
}
