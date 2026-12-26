//
//  MerchantQueryPerformanceCardsRelayTests.swift
//  DashWalletTests
//

import XCTest
@testable import dashpay

/// Branch-only half of the speed check (ADR-0109): every provider filter combination that includes
/// the CardsRelay option. Run it with `MerchantQueryPerformanceTests` (same harness, same database).
///
/// Develop counterpart of each row (ADR-0109: all provider options checked = no restriction):
/// - `online[ctx+piggy+cr]` and `online[dash+ctx+piggy+cr]` pair with `online[ctx+piggy]` / `online[dash+ctx+piggy]`
/// - `online[X+cr]` pairs with `online[X]` for X in dash, ctx, piggy, dash+ctx, dash+piggy, ctx+piggy
/// - `online[cr]` alone has no develop twin: compare it with the single-provider rows `online[ctx]` / `online[piggy]`
final class MerchantQueryPerformanceCardsRelayTests: XCTestCase {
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

    func testProviderFilterCombinationsWithCardsRelay() throws {
        var options: [(String, PointOfUseListFilters.SpendingOptions)] = [("dash", .dash), ("ctx", .ctx)]
        // Not wrapped in `PIGGYCARDS_ENABLED`: the test target does not define it, the dashpay host app does.
        options.append(("piggy", .piggyCards))
        options.append(("cr", .cardsRelay))
        for combo in MerchantQueryPerfHarness.nonEmptySubsets(options) where combo.contains(where: { $0.0 == "cr" }) {
            let name = "online[" + combo.map { $0.0 }.joined(separator: "+") + "]"
            let methods = combo.map { $0.1 }
            try harness.measure(name) { done in
                self.harness.dao.onlineMerchants(query: nil, onlineOnly: false, userPoint: nil, sortBy: nil,
                                                 paymentMethods: methods, denominationType: nil, completion: done)
            }
        }
    }
}
