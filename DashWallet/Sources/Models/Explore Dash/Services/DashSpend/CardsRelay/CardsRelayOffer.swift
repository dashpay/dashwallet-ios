//
//  CardsRelayOffer.swift
//  DashWallet
//
//  Copyright © 2026 Dash Core Group. All rights reserved.
//
//  Licensed under the MIT License (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//  https://opensource.org/licenses/MIT
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

import Foundation

/// What a CardsRelay card offers for an amount: whether it can be ordered, which fixed denominations to show, the
/// range limits and the savings figure. A card with any savings figure of 90% or more is unsupported, and so is a
/// range whose minimum would cost $0.00. A pure value built from one merchant; every amount question is answered here.
struct CardsRelayOffer {
    /// A savings figure at or above this (90%) on the card, a denomination or a range band makes the card unsupported.
    static let unsupportedSavingsBasisPoints = 9000

    enum Outcome: Equatable {
        case orderableFixed, orderableRange, unavailable, soldOut
        case unsupported(Unsupported)
    }

    enum Unsupported: Equatable {
        case unknownCardType, invalidRange
        /// A savings figure of 90% or more (9000 basis points) on the card, a denomination or a range band: the
        /// price cannot be shown, so the whole card is not offered.
        case invalidSavings
    }

    enum UnavailableReason: Equatable {
        case disabled, noCardId
    }

    enum DenominationState: Equatable {
        case choosable, soldOut
        /// Not a whole dollar, not above zero (or unreadable): listed by CardsRelay, never offered.
        case leftOut
    }

    struct Denomination: Equatable {
        let amount: CardsRelayAmount
        let state: DenominationState
    }

    enum CardType: Equatable {
        case fixed, range
    }

    struct LogSummary: Equatable {
        let cardType: CardType?
        let listedCount: Int
        let choosableCount: Int
        let soldOutCount: Int
        let leftOutCount: Int
        let bandCount: Int
        let outcome: Outcome
    }

    static let noCardId = CardsRelayOffer(outcome: .unavailable, unavailableReason: .noCardId, source: nil,
                                          lowestSavingsBasisPoints: 0)

    let outcome: Outcome
    let unavailableReason: UnavailableReason?
    /// Fixed cards only, left-out ones included; empty otherwise. One row per face value: listings of the same
    /// decimal value («25» and «25.00») merge into one row at the first listing's position, in CardsRelay's order.
    /// The row is choosable if any of its listings is, else sold out if any is, else left out, and its `amount` is the
    /// text of the first listing in that state: stock and orders go by the text, so a choosable row never names a
    /// sold-out listing. A listing whose amount does not parse is not merged: it stays as its own left-out row.
    let denominations: [Denomination]
    /// Inclusive; `nil` unless the outcome is `.orderableRange`.
    let rangeMinimum: Decimal?
    let rangeMaximum: Decimal?

    private let source: CardsRelayDenominations?
    private let lowestSavingsBasisPoints: Int
    /// Orderable and sold-out fixed cards only: each merged row's savings, the lowest figure among its listings.
    /// Empty for every other offer, a disabled or unsupported fixed card included.
    private let fixedSavingsByValue: [Decimal: Int]

    private init(outcome: Outcome, unavailableReason: UnavailableReason?, source: CardsRelayDenominations?,
                 lowestSavingsBasisPoints: Int, denominations: [Denomination] = [],
                 fixedSavingsByValue: [Decimal: Int] = [:],
                 rangeMinimum: Decimal? = nil, rangeMaximum: Decimal? = nil) {
        self.outcome = outcome
        self.unavailableReason = unavailableReason
        self.source = source
        self.lowestSavingsBasisPoints = lowestSavingsBasisPoints
        self.denominations = denominations
        self.fixedSavingsByValue = fixedSavingsByValue
        self.rangeMinimum = rangeMinimum
        self.rangeMaximum = rangeMaximum
    }

    init(merchant: CardsRelayMerchant) {
        let lowest = merchant.lowestSavingsBasisPoints
        let source = merchant.denominations
        guard merchant.isEnabled else {
            self.init(outcome: .unavailable, unavailableReason: .disabled, source: source,
                      lowestSavingsBasisPoints: lowest)
            return
        }
        if Self.hasInvalidSavings(source, lowest: lowest) {
            self.init(outcome: .unsupported(.invalidSavings), unavailableReason: nil, source: source,
                      lowestSavingsBasisPoints: lowest)
            return
        }
        switch source {
        case .fixed(let listed):
            let merged = Self.mergedDenominations(listed, lowest: lowest)
            let orderable = merged.rows.contains { $0.state == .choosable }
            self.init(outcome: orderable ? .orderableFixed : .soldOut, unavailableReason: nil, source: source,
                      lowestSavingsBasisPoints: lowest, denominations: merged.rows,
                      fixedSavingsByValue: merged.savings)
        case let .range(min, max, _):
            if let low = min.decimal, let high = max.decimal, Self.hasAtMostTwoDecimals(low),
               Self.hasAtMostTwoDecimals(high), low > 0, low <= high {
                let candidate = CardsRelayOffer(outcome: .orderableRange, unavailableReason: nil, source: source,
                                                lowestSavingsBasisPoints: lowest, rangeMinimum: low,
                                                rangeMaximum: high)
                if candidate.roundedPrice(for: low) > 0 {
                    self = candidate
                } else {
                    self.init(outcome: .unsupported(.invalidRange), unavailableReason: nil, source: source,
                              lowestSavingsBasisPoints: lowest)
                }
            } else {
                self.init(outcome: .unsupported(.invalidRange), unavailableReason: nil, source: source,
                          lowestSavingsBasisPoints: lowest)
            }
        case .unrecognised:
            self.init(outcome: .unsupported(.unknownCardType), unavailableReason: nil, source: source,
                      lowestSavingsBasisPoints: lowest)
        }
    }

    /// The one merge every reader of the fixed list uses: the rows (choosable values, prices, pruning, log counts) and
    /// each row's savings, the lowest figure among its listings (a listing's own figure, else the card's `lowest`).
    private static func mergedDenominations(_ listed: [CardsRelayFixedDenomination],
                                            lowest: Int) -> (rows: [Denomination], savings: [Decimal: Int]) {
        var rows: [[(amount: CardsRelayAmount, state: DenominationState)]] = []
        var rowOfValue: [Decimal: Int] = [:]
        var savings: [Decimal: Int] = [:]
        for listing in listed {
            let state = Self.state(of: listing)
            if let value = listing.amount.decimal {
                let figure = listing.savingsBasisPoints ?? lowest
                savings[value] = min(savings[value] ?? figure, figure)
            }
            if let value = listing.amount.decimal, let index = rowOfValue[value] {
                rows[index].append((listing.amount, state))
            } else {
                if let value = listing.amount.decimal { rowOfValue[value] = rows.count }
                rows.append([(listing.amount, state)])
            }
        }
        let merged = rows.compactMap { listings -> Denomination? in
            let shown = listings.first { $0.state == .choosable } ?? listings.first { $0.state == .soldOut }
                ?? listings.first
            return shown.map { Denomination(amount: $0.amount, state: $0.state) }
        }
        return (merged, savings)
    }

    /// Counts describe CardsRelay's listing whatever the outcome, a disabled or unsupported fixed card included: they
    /// are per row after the merge, `listedCount` is the number of rows, one per face value, and the choosable (in
    /// stock), sold-out and left-out counts add up to it. Whether the card can be ordered is `outcome`.
    var logSummary: LogSummary {
        let cardType: CardType?
        var rows: [Denomination] = []
        var bandCount = 0
        switch source {
        case .fixed(let listed):
            cardType = .fixed
            rows = Self.mergedDenominations(listed, lowest: lowestSavingsBasisPoints).rows
        case .range(_, _, let bands):
            cardType = .range
            bandCount = bands.count
        case .unrecognised, nil: cardType = nil
        }
        return LogSummary(cardType: cardType, listedCount: rows.count,
                          choosableCount: rows.filter { $0.state == .choosable }.count,
                          soldOutCount: rows.filter { $0.state == .soldOut }.count,
                          leftOutCount: rows.filter { $0.state == .leftOut }.count,
                          bandCount: bandCount, outcome: outcome)
    }

    /// Signed basis points for `amount`, never clamped. Fixed: `fixedSavingsByValue[amount]`, else the card's lowest.
    /// Range: the lowest figure among the bands covering `amount`, else the card's lowest. No shape: the card's lowest.
    func savingsBasisPoints(for amount: Decimal) -> Int {
        switch source {
        case .fixed:
            return fixedSavingsByValue[amount] ?? lowestSavingsBasisPoints
        case .range(_, _, let bands):
            let covering = bands.filter { band in
                guard let low = band.min.decimal, let high = band.max.decimal else { return false }
                return low <= amount && amount <= high
            }
            return covering.map(\.basisPoints).min() ?? lowestSavingsBasisPoints
        case .unrecognised, nil:
            return lowestSavingsBasisPoints
        }
    }

    /// What the buyer pays for a card of face value `amount`: the amount less its savings, rounded half away from zero
    /// to 2 places. `nil` when the amount cannot be chosen on this offer (not a choosable denomination, outside the
    /// inclusive range limits, or a range amount with more than 2 decimals), when the amount is not above zero, or when the rounded price is not above zero.
    func price(for amount: Decimal) -> Decimal? {
        guard amount > 0 else { return nil }
        switch outcome {
        case .orderableFixed:
            guard choosableValues.contains(amount) else { return nil }
        case .orderableRange:
            guard let low = rangeMinimum, let high = rangeMaximum, low <= amount, amount <= high,
                  Self.hasAtMostTwoDecimals(amount) else { return nil }
        case .unavailable, .soldOut, .unsupported:
            return nil
        }
        let rounded = roundedPrice(for: amount)
        return rounded > 0 ? rounded : nil
    }

    private func roundedPrice(for amount: Decimal) -> Decimal {
        Self.roundedPrice(amount, basisPoints: savingsBasisPoints(for: amount))
    }

    private static func roundedPrice(_ amount: Decimal, basisPoints: Int) -> Decimal {
        var price = amount * (1 - Decimal(basisPoints) / 10000)
        var rounded = Decimal()
        NSDecimalRound(&rounded, &price, 2, .plain)
        return rounded
    }

    private static func hasInvalidSavings(_ source: CardsRelayDenominations, lowest: Int) -> Bool {
        let limit = unsupportedSavingsBasisPoints
        switch source {
        case .fixed(let listed):
            return lowest >= limit || listed.contains { ($0.savingsBasisPoints ?? 0) >= limit }
        case .range(_, _, let bands):
            return lowest >= limit || bands.contains { $0.basisPoints >= limit }
        case .unrecognised:
            // Reported as an unknown card type, whatever its savings.
            return false
        }
    }

    /// `cart` (face value to count) reduced to the entries whose face value is a choosable denomination of this offer.
    /// Counts are unchanged; an offer without choosable denominations keeps nothing.
    func keepingChoosable(_ cart: [Decimal: Int]) -> [Decimal: Int] {
        let choosable = choosableValues
        return cart.filter { choosable.contains($0.key) }
    }

    private var choosableValues: Set<Decimal> {
        Set(denominations.filter { $0.state == .choosable }.compactMap(\.amount.decimal))
    }

    private static func state(of denomination: CardsRelayFixedDenomination) -> DenominationState {
        guard isListable(denomination.amount) else { return .leftOut }
        return (denomination.stock ?? 0) > 0 ? .choosable : .soldOut
    }

    /// A whole dollar amount above zero.
    private static func isListable(_ amount: CardsRelayAmount) -> Bool {
        guard let value = amount.decimal else { return false }
        return value > 0 && isWhole(value)
    }

    private static func isWhole(_ value: Decimal) -> Bool {
        hasAtMost(0, decimalsIn: value)
    }

    /// By value, not by spelling: 500.500 has one decimal. The most a range order can carry.
    private static func hasAtMostTwoDecimals(_ value: Decimal) -> Bool {
        hasAtMost(2, decimalsIn: value)
    }

    private static func hasAtMost(_ places: Int, decimalsIn value: Decimal) -> Bool {
        var source = value
        var rounded = Decimal()
        NSDecimalRound(&rounded, &source, places, .down)
        return rounded == value
    }
}
