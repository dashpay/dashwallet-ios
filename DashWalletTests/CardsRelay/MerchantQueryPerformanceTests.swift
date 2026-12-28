//
//  MerchantQueryPerformanceTests.swift
//  DashWalletTests
//

import SQLite
import XCTest
@testable import dashpay

/// Timing harness for the merchant list and search speed target (ADR-0109): the median time of a
/// page of results. The same file runs on develop and on the branch in the same simulator, so it
/// uses only symbols both trees have. It reads the explore database from `MO1185_EXPLORE_DB`
/// (skips when absent) and appends one `PERF` line per query to `MO1185_PERF_OUT`.
final class MerchantQueryPerformanceTests: XCTestCase {
    private var harness: MerchantQueryPerfHarness!

    override func setUpWithError() throws {
        try super.setUpWithError()
        harness = try MerchantQueryPerfHarness()
    }

    override func tearDown() {
        harness?.restoreDefaults()
        harness = nil
        super.tearDown()
    }

    func testSearchByName() throws {
        try harness.measure("search[a]") { done in
            self.harness.dao.onlineMerchants(query: "a", onlineOnly: false, userPoint: nil, sortBy: nil,
                                             paymentMethods: nil, denominationType: nil, completion: done)
        }
        try harness.measure("search[Amazon]") { done in
            self.harness.dao.onlineMerchants(query: "Amazon", onlineOnly: false, userPoint: nil, sortBy: nil,
                                             paymentMethods: nil, denominationType: nil, completion: done)
        }
    }

    func testUnfilteredLists() throws {
        try harness.measure("online[none]") { done in
            self.harness.dao.onlineMerchants(query: nil, onlineOnly: false, userPoint: nil, sortBy: nil,
                                             paymentMethods: nil, denominationType: nil, completion: done)
        }
        try harness.measure("all[none]") { done in
            self.harness.dao.allMerchants(by: nil, in: nil, userPoint: nil, paymentMethods: nil, sortBy: nil,
                                          territory: nil, denominationType: nil, completion: done)
        }
    }

    func testProviderFilterCombinations() throws {
        var options: [(String, PointOfUseListFilters.SpendingOptions)] = [("dash", .dash), ("ctx", .ctx)]
        // Not wrapped in `PIGGYCARDS_ENABLED`: the test target does not define it, the dashpay host app does.
        options.append(("piggy", .piggyCards))
        for combo in MerchantQueryPerfHarness.nonEmptySubsets(options) {
            let name = "online[" + combo.map { $0.0 }.joined(separator: "+") + "]"
            let methods = combo.map { $0.1 }
            try harness.measure(name) { done in
                self.harness.dao.onlineMerchants(query: nil, onlineOnly: false, userPoint: nil, sortBy: nil,
                                                 paymentMethods: methods, denominationType: nil, completion: done)
            }
        }
    }
}

// MARK: - MerchantQueryPerfHarness

/// Opens the prepared database on testnet and times one page of a DAO call.
final class MerchantQueryPerfHarness {
    typealias Page = PaginationResult<ExplorePointOfUse>
    typealias Done = (Swift.Result<Page, Error>) -> Void

    static let warmUpRuns = 2
    static let timedRuns = 10

    let dao: MerchantDAO
    private let connection: ExploreDatabaseConnection
    private let outPath: String?
    private let savedChain: Any?
    private let savedRestricted: Any?
    private static let chainKey = "CURRENT_CHAIN_TYPE_KEY"
    private static let restrictedKey = "geo_restriction_piggycards_restricted"

    init() throws {
        let env = ProcessInfo.processInfo.environment
        guard let dbPath = env["MO1185_EXPLORE_DB"], !dbPath.isEmpty else {
            throw XCTSkip("MO1185_EXPLORE_DB is not set; the prepared testnet explore database is not available.")
        }
        outPath = env["MO1185_PERF_OUT"]
        let defaults = UserDefaults.standard
        savedChain = defaults.object(forKey: Self.chainKey)
        savedRestricted = defaults.object(forKey: Self.restrictedKey)
        defaults.set(1, forKey: Self.chainKey) // testnet
        defaults.set(false, forKey: Self.restrictedKey)

        connection = ExploreDatabaseConnection()
        connection.db = try Connection(dbPath, readonly: true)
        dao = MerchantDAO(dbConnection: connection)
        Self.settleProcessOnce()
    }

    /// The host app's own start (geo check, wallet setup) competes for the CPU in the first seconds of the test
    /// process; whichever class runs first would pay for it. Wait once per process before any timing.
    private static var processSettled = false
    private static func settleProcessOnce() {
        guard !processSettled else { return }
        processSettled = true
        Thread.sleep(forTimeInterval: 15)
    }

    func restoreDefaults() {
        let defaults = UserDefaults.standard
        for (key, value) in [(Self.chainKey, savedChain), (Self.restrictedKey, savedRestricted)] {
            if let value {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
    }

    /// 2 warm-up runs, then 10 timed runs; appends the median.
    func measure(_ name: String, file: StaticString = #filePath, line: UInt = #line,
                 call: (@escaping Done) -> Void) throws {
        var samples: [Double] = []
        for run in 0..<(Self.warmUpRuns + Self.timedRuns) {
            let finished = XCTestExpectation(description: name)
            var failure: Error?
            let start = CFAbsoluteTimeGetCurrent()
            var end = start
            call { result in
                end = CFAbsoluteTimeGetCurrent()
                if case .failure(let error) = result { failure = error }
                finished.fulfill()
            }
            let outcome = XCTWaiter().wait(for: [finished], timeout: 120)
            XCTAssertEqual(outcome, .completed, "\(name) did not finish", file: file, line: line)
            XCTAssertNil(failure, "\(name) failed", file: file, line: line)
            if run >= Self.warmUpRuns { samples.append((end - start) * 1000) }
        }
        append(String(format: "PERF %@ median_ms=%.2f runs=%d", name, Self.median(samples), samples.count))
    }

    static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let mid = sorted.count / 2
        return sorted.count % 2 == 0 ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }

    static func nonEmptySubsets<T>(_ items: [T]) -> [[T]] {
        (1..<(1 << items.count)).map { mask in items.indices.filter { mask & (1 << $0) != 0 }.map { items[$0] } }
    }

    private func append(_ text: String) {
        guard let outPath, let data = (text + "\n").data(using: .utf8) else { return }
        if let handle = FileHandle(forWritingAtPath: outPath) {
            handle.seekToEndOfFile()
            handle.write(data)
            handle.closeFile()
        } else {
            FileManager.default.createFile(atPath: outPath, contents: data)
        }
    }
}
