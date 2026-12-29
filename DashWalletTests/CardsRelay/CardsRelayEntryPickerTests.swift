//
//  CardsRelayEntryPickerTests.swift
//  DashWalletTests
//
//  AC-05: one CardsRelay entry per merchant, picked enabled first, then range before fixed,
//  then the lowest savings, then the first in explore order. AC-12: the picker reports what it
//  dropped (the kind kept and the count) so the log line can be written.
//

import XCTest
@testable import dashpay

final class CardsRelayEntryPickerTests: XCTestCase {

    private typealias Info = ExplorePointOfUse.Merchant.GiftCardProviderInfo

    private enum Card: CaseIterable {
        case fixed
        case range

        var denominationsType: String {
            switch self {
            case .fixed: return "fixed"
            case .range: return "min-max"
            }
        }
    }

    private enum Mark: CaseIterable {
        case enabled
        case disabled
        case unreadable

        var isEnabled: Bool? {
            switch self {
            case .enabled: return true
            case .disabled: return false
            case .unreadable: return nil
            }
        }
    }

    func testMajorRangeIsARangeAndBeatsFixed() {
        let fixed = entry("fixed", .fixed, .enabled, savings: 100)
        let major = Info(providerId: "CardsRelay", savingsPercentage: 900, denominationsType: "min-max-major",
                         sourceId: "major", isEnabled: true)

        XCTAssertEqual(CardsRelayEntryPicker.pick(from: [fixed, major])?.kept.sourceId, "major")
    }

    /// Entries are told apart by `sourceId`.
    private func entry(_ id: String, _ card: Card, _ mark: Mark, savings: Int = 500) -> Info {
        Info(providerId: "CardsRelay", savingsPercentage: savings, denominationsType: card.denominationsType,
             sourceId: id, isEnabled: mark.isEnabled)
    }

    private func kept(_ entries: [Info]) -> String? {
        CardsRelayEntryPicker.pick(from: entries)?.kept.sourceId
    }

    // MARK: - One entry

    func testOneEntryIsKeptWithoutNote() throws {
        let result = try XCTUnwrap(CardsRelayEntryPicker.pick(from: [entry("a", .fixed, .disabled)]))
        XCTAssertEqual(result.kept.sourceId, "a")
        XCTAssertNil(result.note)
    }

    func testNoEntriesKeepsNothing() {
        XCTAssertNil(CardsRelayEntryPicker.pick(from: []))
    }

    // MARK: - Two entries, every combination of card type and enabled

    /// Lower rank wins: enabled before disabled, then range before fixed.
    private func rank(_ card: Card, enabled: Bool) -> Int {
        switch (enabled, card) {
        case (true, .range): return 0
        case (true, .fixed): return 1
        case (false, .range): return 2
        case (false, .fixed): return 3
        }
    }

    func testTwoEntriesEveryCombinationOfCardTypeAndEnabled() throws {
        for cardA in Card.allCases {
            for enabledA in [true, false] {
                for cardB in Card.allCases {
                    for enabledB in [true, false] {
                        let a = entry("a", cardA, enabledA ? .enabled : .disabled)
                        let b = entry("b", cardB, enabledB ? .enabled : .disabled)
                        let rankA = rank(cardA, enabled: enabledA)
                        let rankB = rank(cardB, enabled: enabledB)
                        let expected = rankB < rankA ? "b" : "a" // equal rank: the first

                        let result = try XCTUnwrap(CardsRelayEntryPicker.pick(from: [a, b]))
                        let label = "\(cardA)/\(enabledA) then \(cardB)/\(enabledB)"
                        XCTAssertEqual(result.kept.sourceId, expected, label)
                        let note = try XCTUnwrap(result.note, label)
                        XCTAssertEqual(note.droppedCount, 1, label)
                        let keptCard = expected == "a" ? cardA : cardB
                        let keptEnabled = expected == "a" ? enabledA : enabledB
                        XCTAssertEqual(note.keptKind, keptCard == .range ? .range : .fixed, label)
                        XCTAssertEqual(note.keptIsEnabled, keptEnabled, label)
                    }
                }
            }
        }
    }

    func testEnabledFixedBeatsDisabledRange() {
        XCTAssertEqual(kept([entry("range", .range, .disabled), entry("fixed", .fixed, .enabled)]), "fixed")
    }

    func testEnabledEntryWinsEvenWithHigherSavings() {
        let list = [entry("low", .range, .disabled, savings: 100), entry("high", .fixed, .enabled, savings: 900)]
        XCTAssertEqual(kept(list), "high")
    }

    func testRangeBeatsFixedEvenWithHigherSavings() {
        let list = [entry("fixed", .fixed, .enabled, savings: 100), entry("range", .range, .enabled, savings: 900)]
        XCTAssertEqual(kept(list), "range")
    }

    // MARK: - Unreadable enabled mark

    func testUnreadableMarkLosesToEnabledEntry() {
        XCTAssertEqual(kept([entry("unknown", .range, .unreadable), entry("on", .fixed, .enabled)]), "on")
    }

    func testUnreadableMarkCountsAsDisabledForTheRangeOrder() {
        // Both count as disabled, so the card type decides.
        XCTAssertEqual(kept([entry("off", .fixed, .disabled), entry("unknown", .range, .unreadable)]), "unknown")
        XCTAssertEqual(kept([entry("unknown", .fixed, .unreadable), entry("off", .range, .disabled)]), "off")
    }

    func testKeptUnreadableEntryIsReportedAsNotEnabled() throws {
        let result = try XCTUnwrap(CardsRelayEntryPicker.pick(from: [entry("u", .range, .unreadable), entry("d", .fixed, .disabled)]))
        XCTAssertEqual(result.kept.sourceId, "u")
        XCTAssertEqual(result.note?.keptIsEnabled, false)
    }

    // MARK: - Two entries of one card type

    func testTwoEnabledRangeEntriesKeepTheLowestSavings() {
        XCTAssertEqual(kept([entry("500", .range, .enabled, savings: 500), entry("300", .range, .enabled, savings: 300)]), "300")
        XCTAssertEqual(kept([entry("300", .range, .enabled, savings: 300), entry("500", .range, .enabled, savings: 500)]), "300")
    }

    func testTwoFixedEntriesKeepTheLowestSavings() {
        XCTAssertEqual(kept([entry("500", .fixed, .enabled, savings: 500), entry("300", .fixed, .enabled, savings: 300)]), "300")
    }

    func testIdenticalEntriesKeepTheFirst() {
        XCTAssertEqual(kept([entry("first", .range, .enabled), entry("second", .range, .enabled)]), "first")
    }

    // MARK: - Three entries

    func testThreeEntriesKeepOneAndNoteTwoDropped() throws {
        let list = [entry("a", .fixed, .enabled), entry("b", .range, .enabled, savings: 400), entry("c", .range, .enabled, savings: 200)]
        let result = try XCTUnwrap(CardsRelayEntryPicker.pick(from: list))
        XCTAssertEqual(result.kept.sourceId, "c")
        XCTAssertEqual(result.note?.droppedCount, 2)
        XCTAssertEqual(result.note?.keptKind, .range)
        XCTAssertEqual(result.note?.keptIsEnabled, true)
    }

    // MARK: - Stability

    func testSameInputGivesTheSameEntryEveryTime() {
        let list = [entry("a", .fixed, .enabled), entry("b", .range, .enabled), entry("c", .range, .enabled)]
        let first = kept(list)
        for _ in 0..<20 {
            XCTAssertEqual(kept(list), first)
        }
        XCTAssertEqual(first, "b")
    }

    func testTrueTieKeepsTheFirstInTheGivenOrder() {
        let a = entry("a", .range, .enabled, savings: 300)
        let b = entry("b", .range, .enabled, savings: 300)
        XCTAssertEqual(kept([a, b]), "a")
        XCTAssertEqual(kept([b, a]), "b")
    }
}
