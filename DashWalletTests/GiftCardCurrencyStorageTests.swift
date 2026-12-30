//
//  GiftCardCurrencyStorageTests.swift
//  DashWalletTests
//
//  The currency a saved gift card's price is in. A card saved before the column existed has
//  none and is in USD; a stored currency is never put back to NULL or replaced.
//

import SQLite
import XCTest
@testable import dashpay

final class GiftCardCurrencyStorageTests: XCTestCase {

    private let txId = Data(repeating: 0xC1, count: 32)

    /// The gift cards table as it was before cards had a currency.
    private func makeLegacyConnection() throws -> Connection {
        let connection = try Connection(.inMemory)
        try AddGiftCardsTable().migrateDatabase(connection)
        try AddProviderToGiftCardsTable().migrateDatabase(connection)
        try AddRedeemUrlChallengeToGiftCardsTable().migrateDatabase(connection)
        return connection
    }

    private func makeConnection() throws -> Connection {
        let connection = try makeLegacyConnection()
        try AddCurrencyToGiftCardsTable().migrateDatabase(connection)
        return connection
    }

    private func insertLegacyCard(into connection: Connection) throws {
        try connection.run(GiftCard.table.insert(
            GiftCard.txId <- txId,
            GiftCard.merchantName <- "Test Merchant",
            GiftCard.price <- "25",
            GiftCard.note <- "order-1",
            GiftCard.provider <- "CTX"))
    }

    private func card(price: Decimal = 25, currency: String?) -> GiftCard {
        GiftCard(txId: txId, merchantName: "Test Merchant", merchantUrl: nil, price: price,
                 note: "order-1", provider: "CTX", currency: currency)
    }

    private func storedCurrency(in connection: Connection) throws -> String? {
        try connection.scalar(GiftCard.table.filter(GiftCard.txId == txId).select(GiftCard.currency))
    }

    func testACardSavedBeforeTheMigrationKeepsItsRowAndHasNoCurrency() async throws {
        let connection = try makeLegacyConnection()
        try insertLegacyCard(into: connection)

        try AddCurrencyToGiftCardsTable().migrateDatabase(connection)

        let saved = await GiftCardsDAOImpl(connection: { connection }).get(byTxId: txId)
        XCTAssertEqual(saved?.merchantName, "Test Merchant")
        XCTAssertEqual(saved?.price, 25)
        XCTAssertNil(saved?.currency)
        XCTAssertEqual(GiftCardCurrency.ofSavedCard(saved?.currency), "USD")
    }

    /// A row read from a table that has no currency column yet still decodes.
    func testARowWithoutTheColumnIsReadWithoutACurrency() throws {
        let connection = try makeLegacyConnection()
        try insertLegacyCard(into: connection)

        let rows = try connection.prepare(GiftCard.table).map { GiftCard(row: $0) }

        XCTAssertEqual(rows.map(\.price), [25])
        XCTAssertEqual(rows.map(\.currency), [nil])
    }

    /// Only a missing column leads to a write without the currency: a write that failed for another reason is not
    /// retried without it, as that would put the stored currency back to NULL.
    func testAWriteThatFailsForAnotherReasonKeepsTheStoredCurrency() async throws {
        let connection = try makeConnection()
        let dao = GiftCardsDAOImpl(connection: { connection })
        await dao.create(dto: card(currency: "GBP"))
        // A failure that a write carrying a currency meets, and a write without one would not: SQLite's generic
        // error (as for the missing column), for another reason.
        try connection.run("""
            CREATE TRIGGER refuse_a_currency BEFORE INSERT ON gift_cards WHEN NEW.currency IS NOT NULL
            BEGIN SELECT abs(-9223372036854775808); END
            """)

        await dao.update(dto: card(price: 30, currency: nil))

        XCTAssertEqual(try storedCurrency(in: connection), "GBP")
        XCTAssertEqual(try connection.scalar(GiftCard.table.filter(GiftCard.txId == txId).select(GiftCard.price)), "25")
    }

    func testACardIsSavedWhenTheCurrencyMigrationDidNotRun() async throws {
        let connection = try makeLegacyConnection()
        let dao = GiftCardsDAOImpl(connection: { connection })

        await dao.create(dto: card(currency: "GBP"))

        let rows = try connection.prepare(GiftCard.table).map { GiftCard(row: $0) }
        XCTAssertEqual(rows.map(\.note), ["order-1"])
        XCTAssertEqual(rows.map(\.price), [25])
    }

    func testANewCardStoresItsCurrencyAndItsPrice() async throws {
        let connection = try makeConnection()
        let dao = GiftCardsDAOImpl(connection: { connection })
        let price = try XCTUnwrap(Decimal(string: "25.5"))

        await dao.create(dto: card(price: price, currency: "GBP"))

        XCTAssertEqual(try storedCurrency(in: connection), "GBP")
        let saved = await dao.get(byTxId: txId)
        XCTAssertEqual(saved?.currency, "GBP")
        XCTAssertEqual(saved?.price, price)
    }

    func testAWriteWithoutACurrencyNeverClearsAStoredOne() async throws {
        let connection = try makeConnection()
        let dao = GiftCardsDAOImpl(connection: { connection })
        await dao.create(dto: card(currency: "GBP"))

        await dao.update(dto: card(currency: nil))
        XCTAssertEqual(try storedCurrency(in: connection), "GBP")

        try await dao.updateCardDetails(txId: txId, number: "0000", pin: nil, barcodeValue: "0000", barcodeFormat: "CODE128")
        await dao.updateRedeemUrl(txId: txId, url: "https://provider.invalid/redeem", challenge: nil)

        XCTAssertEqual(try storedCurrency(in: connection), "GBP")
        let saved = await dao.get(byTxId: txId)
        XCTAssertEqual(saved?.currency, "GBP")
    }

    /// The cards list (`observeAll`) shows the currency the row kept, not the currency-less write.
    func testTheCardsListShowsTheCurrencyAWriteWithoutOneKept() async throws {
        let connection = try makeConnection()
        // The DAO loads every card in the background when it starts; wait for that load, seen by a card
        // only it can show, so it cannot replace the list after the writes below.
        let otherTxId = Data(repeating: 0xC2, count: 32)
        try connection.run(GiftCard.table.insert(
            GiftCard.txId <- otherTxId,
            GiftCard.merchantName <- "Other Merchant",
            GiftCard.price <- "10",
            GiftCard.provider <- "CTX"))
        let dao = GiftCardsDAOImpl(connection: { connection })
        let loaded = expectation(description: "the initial load published")
        let load = dao.observeAll().first { $0.contains { $0.txId == otherTxId } }.sink { _ in loaded.fulfill() }
        await fulfillment(of: [loaded], timeout: 5)
        load.cancel()

        await dao.create(dto: card(currency: "GBP"))
        await dao.update(dto: card(currency: nil))

        var shown: [GiftCard] = []
        let observation = dao.observeAll().sink { shown = $0 }
        observation.cancel()
        XCTAssertEqual(shown.first { $0.txId == txId }?.currency, "GBP")
    }

    func testAWriteWithoutACurrencyLeavesALegacyCardWithoutOne() async throws {
        let connection = try makeConnection()
        try insertLegacyCard(into: connection)
        let dao = GiftCardsDAOImpl(connection: { connection })

        await dao.update(dto: card(currency: nil))

        XCTAssertNil(try storedCurrency(in: connection))
    }

    func testBackfillGivesALegacyCardItsCurrency() async throws {
        let connection = try makeConnection()
        try insertLegacyCard(into: connection)
        let dao = GiftCardsDAOImpl(connection: { connection })

        await dao.backfillCurrency(txId: txId, currency: "USD")

        XCTAssertEqual(try storedCurrency(in: connection), "USD")
        let saved = await dao.get(byTxId: txId)
        XCTAssertEqual(saved?.currency, "USD")
    }

    func testBackfillNeverReplacesAStoredCurrency() async throws {
        let connection = try makeConnection()
        let dao = GiftCardsDAOImpl(connection: { connection })
        await dao.create(dto: card(currency: "GBP"))

        await dao.backfillCurrency(txId: txId, currency: "USD")

        XCTAssertEqual(try storedCurrency(in: connection), "GBP")
    }

    /// Its version was set aside on develop before the CardsRelay migrations; the manager runs every
    /// version not applied yet, so a database already past those still gets it.
    func testTheMigrationIsRegisteredInVersionOrderUnderItsOwnVersion() {
        let versions = DatabaseConnection.migrations().map(\.version)
        XCTAssertEqual(versions.filter { $0 == AddCurrencyToGiftCardsTable().version }.count, 1)
        XCTAssertEqual(Array(versions.suffix(3)), [AddCurrencyToGiftCardsTable().version,
                                                   AddCardsRelayOrdersTable().version,
                                                   AddCardsRelayOrderReadsTable().version])
    }
}
