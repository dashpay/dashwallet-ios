//
//  VotingFilter.swift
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
import SwiftDashSDK

// MARK: - ContestSort

/// The order of contests inside each "Voting ends …" day of the voting list.
///
/// A contest's date is its first request's: voting ends a fixed period after
/// it, so the date orders follow `endTime`.
enum ContestSort: String, CaseIterable, Identifiable {
    case dateNewToOld
    case dateOldToNew
    case votesHighToLow
    case votesLowToHigh

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dateNewToOld: return String(localized: "Date: New to old", comment: "Username voting › Filters › Sort by: option, newest requests first.")
        case .dateOldToNew: return String(localized: "Date: Old to new", comment: "Username voting › Filters › Sort by: option, oldest requests first.")
        case .votesHighToLow: return String(localized: "Votes: High to low", comment: "Username voting › Filters › Sort by: option, most votes first.")
        case .votesLowToHigh: return String(localized: "Votes: Low to high", comment: "Username voting › Filters › Sort by: option, fewest votes first.")
        }
    }
}

// MARK: - VotingTypeFilter

/// Which names the list keeps, by this wallet's own vote or by the tallies.
enum VotingTypeFilter: String, CaseIterable, Identifiable {
    case all
    /// This wallet's last vote on the name is towards one of its contenders.
    case approved
    /// This wallet has no vote on the name.
    case notVoted
    /// Anyone has voted to block the name.
    case hasBlockedVotes

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return String(localized: "All",
            comment: "Username voting › Filters: option, show requests of every kind. Keep it short.")
        case .approved: return String(localized: "I have approved", comment: "Username voting › Filters › Type: option, usernames the user voted to approve.")
        case .notVoted: return String(localized: "I have not voted", comment: "Username voting › Filters › Type: option, usernames the user has not voted on.")
        case .hasBlockedVotes: return String(localized: "Has blocked votes", comment: "Username voting › Filters › Type: option, usernames with any votes to block them.")
        }
    }

    /// Whether the type depends on this wallet's own votes.
    var readsMyVotes: Bool {
        switch self {
        case .approved, .notVoted: return true
        case .all, .hasBlockedVotes: return false
        }
    }

    /// Whether `contest` passes, given the choices this wallet holds on it;
    /// `nil` when those are not known, which the types by my vote leave out.
    func includes(_ contest: DPNSContest, myChoices: Set<VoteChoice>?) -> Bool {
        switch self {
        case .all:
            return true
        case .approved:
            return myChoices?.contains { choice in
                if case .towards = choice { return true }
                return false
            } ?? false
        case .notVoted:
            // No record, or abstain only: neither blocks nor approves.
            return myChoices?.allSatisfy { $0 == .abstain } ?? false
        case .hasBlockedVotes:
            return contest.lockVotes > 0
        }
    }
}

// MARK: - VotingFilter

/// What the voting list shows and in which order.
struct VotingFilter: Equatable {
    var sort: ContestSort
    var type: VotingTypeFilter
    /// Only names requested by more than one identity.
    var onlyDuplicates: Bool
    /// Only the requests whose requester published a link, as Android: a name
    /// stays when one of its requests has a link, and shows only those.
    var onlyWithLinks = false

    /// The header's name for what the list holds: the type, and the
    /// duplicates switch when it is on (the bottom bar names the order).
    var title: String {
        guard onlyDuplicates else { return type.title }
        return String(localized: "\(type.title) · only duplicates",
            comment: "Username voting: name of the active filter. %@ = the filter type (e.g. I have not voted); only duplicates = only usernames asked for by several people.")
    }

    /// Everything, oldest request first.
    static let `default` = VotingFilter(sort: .dateOldToNew, type: .all, onlyDuplicates: false)

    /// `contests` narrowed by type, duplicates and links, then ordered.
    /// `myChoices` gives this wallet's choices on a contest, `nil` when they
    /// are unknown; `hasLink` whether a request has a link, read only for
    /// ``onlyWithLinks``. With links, a kept contest carries only its linked
    /// requests, while "duplicates" still counts every request (AC-07b).
    ///
    /// Every order is stable: names that tie keep the order `contests` came
    /// in. A contest whose end is unknown goes last in both date orders.
    func apply(
        to contests: [DPNSContest],
        myChoices: (String) -> Set<VoteChoice>?,
        hasLink: (DPNSContest, DPNSContender) -> Bool = { _, _ in false }
    ) -> [DPNSContest] {
        let kept: [DPNSContest] = contests.compactMap { contest in
            guard !onlyDuplicates || contest.contenders.count > 1,
                  type.includes(contest, myChoices: type.readsMyVotes ? myChoices(contest.normalizedLabel) : nil)
            else { return nil }
            guard onlyWithLinks else { return contest }
            let linked = contest.contenders.filter { hasLink(contest, $0) }
            guard !linked.isEmpty else { return nil }
            return DPNSContest(
                normalizedLabel: contest.normalizedLabel, endTime: contest.endTime, hasWinner: contest.hasWinner,
                abstainVotes: contest.abstainVotes, lockVotes: contest.lockVotes, contenders: linked,
                requestedLabels: contest.requestedLabels)
        }
        switch sort {
        case .dateOldToNew:
            return Self.stableSorted(kept) { Self.ends($0, before: $1) }
        case .dateNewToOld:
            return Self.stableSorted(kept) { Self.ends($1, before: $0, unknownLast: false) }
        case .votesHighToLow:
            return Self.stableSorted(kept) { $0.totalVotes > $1.totalVotes }
        case .votesLowToHigh:
            return Self.stableSorted(kept) { $0.totalVotes < $1.totalVotes }
        }
    }

    /// Whether `lhs` ends before `rhs`. An unknown end counts as the latest
    /// when `unknownLast`, as the earliest otherwise, so a reversed comparison
    /// still puts it last.
    private static func ends(_ lhs: DPNSContest, before rhs: DPNSContest, unknownLast: Bool = true) -> Bool {
        switch (lhs.endTime, rhs.endTime) {
        case let (lhs?, rhs?): return lhs < rhs
        case (_?, nil): return unknownLast
        case (nil, _?): return !unknownLast
        case (nil, nil): return false
        }
    }

    private static func stableSorted(
        _ contests: [DPNSContest],
        by areInIncreasingOrder: (DPNSContest, DPNSContest) -> Bool
    ) -> [DPNSContest] {
        contests.enumerated()
            .sorted { lhs, rhs in
                if areInIncreasingOrder(lhs.element, rhs.element) { return true }
                if areInIncreasingOrder(rhs.element, lhs.element) { return false }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }
}
