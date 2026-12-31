//
//  Created by Roman Chornyi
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

#if DASHPAY
import Combine
import Foundation

/// Platform's two name reads.
@MainActor
protocol UsernameLookup {
    /// Registered names beginning with `prefix`, in Platform's order.
    func findUsernames(prefix: String, limit: UInt32) async throws -> [UsernameSearch.Found]
    func resolveUsername(_ username: String) async throws -> Data?
}

extension SwiftDashSDKContactsService: UsernameLookup {
    func findUsernames(prefix: String, limit: UInt32) async throws -> [UsernameSearch.Found] {
        try await searchUsernames(prefix: prefix, limit: limit)
            .map { UsernameSearch.Found(identityId: $0.identityId, username: $0.fullName) }
    }
}

/// The search of all registered usernames on Send to username (pay-any-username AC-01, AC-02).
@MainActor
final class UsernameSearch: ObservableObject {
    struct Found: Hashable {
        let identityId: Data
        /// The full name, «alice.dash».
        let username: String
    }

    enum State: Equatable {
        /// Fewer than `minimumLength` characters: nothing is searched.
        case idle
        case searching
        /// `hasMore`: Platform holds more users than one page.
        case results([Found], hasMore: Bool)
        case empty
        /// A request threw or the deadline passed; never shown as «no username found».
        case failed
    }

    static let minimumLength = 3
    static let pause: TimeInterval = 0.3
    static let deadline: TimeInterval = 30
    static let pageSize = 20

    @Published private(set) var state: State = .idle

    private let lookup: UsernameLookup
    private let ownIdentityId: @MainActor () -> Data?
    private let normalize: @MainActor (String) -> String?
    private let sleep: (TimeInterval) async -> Void
    /// The trimmed text the state answers for.
    private var query = ""
    /// Bumped for every new search: an answer of an earlier one is dropped.
    private var generation = 0
    private var searchTask: Task<Void, Never>?

    /// `normalize` is Platform's own label normalisation (letter case and look-alike characters).
    init(
        lookup: UsernameLookup, ownIdentityId: @escaping @MainActor () -> Data?,
        normalize: @escaping @MainActor (String) -> String?,
        sleep: @escaping (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    ) {
        self.lookup = lookup
        self.ownIdentityId = ownIdentityId
        self.normalize = normalize
        self.sleep = sleep
    }

    /// The payer's typed text changed: an earlier text's results are dropped at once.
    func update(text: String) {
        let typed = Self.label(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard typed != query else { return }
        query = typed
        start(after: Self.pause)
    }

    /// «Try again»: the same text, with no pause.
    func retry() {
        start(after: nil)
    }

    private func start(after pause: TimeInterval?) {
        searchTask?.cancel()
        generation += 1
        guard query.count >= Self.minimumLength else {
            state = .idle
            return
        }
        state = .searching
        searchTask = Task { [weak self, query, generation, sleep] in
            if let pause { await sleep(pause) }
            guard !Task.isCancelled else { return }
            await self?.search(query, generation: generation)
        }
    }

    private func search(_ query: String, generation: Int) async {
        // One line per search sent and one for how it ended, without the text (spec §6).
        DWLogger.log("Username search: sent")
        let outcome = await read(query)
        guard generation == self.generation else {
            DWLogger.log("Username search: superseded")
            return
        }
        switch outcome {
        case .failed(let reason):
            state = .failed
            DWLogger.log("Username search: failed, \(reason)")
        case .answered(let answer):
            let rows = rows(of: answer.found, exact: answer.exact)
            let hasMore = answer.found.count > Self.pageSize
            state = rows.isEmpty && !hasMore ? .empty : .results(rows, hasMore: hasMore)
            DWLogger.log("Username search: results count=\(rows.count) more=\(hasMore)")
        }
    }

    private struct Answer {
        /// The row of the registered name that is exactly the typed one; nil when nobody else holds it.
        let exact: Found?
        let found: [Found]
    }

    private enum Outcome {
        case answered(Answer)
        case failed(String)
    }

    /// The reads within one deadline. The SDK calls cannot be cancelled: a late answer is dropped.
    private func read(_ query: String) async -> Outcome {
        let race = Race()
        return await withCheckedContinuation { continuation in
            race.continuation = continuation
            race.timer = Task { [sleep] in
                await sleep(Self.deadline)
                race.finish(.failed("deadline reached"))
            }
            Task { [weak self, lookup] in
                do {
                    async let owner = lookup.resolveUsername(query)
                    async let found = lookup.findUsernames(prefix: query, limit: UInt32(Self.pageSize + 1))
                    let (ownerId, page) = try await (owner, found)
                    guard let self else { return }
                    let exact = try exactRow(of: ownerId, query: query, in: page)
                    race.finish(.answered(Answer(exact: exact, found: page)))
                } catch {
                    race.finish(.failed("\(AppLogMessage.errorSummary(error))"))
                }
            }
        }
    }

    private struct NameNotFound: Error {}

    /// The row of `owner`'s name that is the typed one, as the page holds it: the typed text may differ in look-alike
    /// characters, so it is never shown as the name. The exact name sorts first among the names it begins, so a page
    /// without it is a failed read.
    private func exactRow(of owner: Data?, query: String, in found: [Found]) throws -> Found? {
        guard let owner, owner != ownIdentityId(), normalize(query) != nil else { return nil }
        guard let row = Self.registered(query, of: owner, in: found, normalize: normalize) else {
            throw NameNotFound()
        }
        return row
    }

    /// The row of `found` that is `owner`'s name Platform reads as `typed`.
    static func registered(
        _ typed: String, of owner: Data, in found: [Found], normalize: (String) -> String?
    ) -> Found? {
        guard let wanted = normalize(label(typed)) else { return nil }
        return found.first { $0.identityId == owner && normalize(label($0.username)) == wanted }
    }

    /// `owner`'s registered spelling of `typed`, «alice.dash»; nil when Platform holds no such name for it.
    static func registeredName(
        for typed: String, of owner: Data, lookup: UsernameLookup, normalize: (String) -> String?
    ) async throws -> String? {
        let page = try await lookup.findUsernames(prefix: label(typed), limit: UInt32(pageSize + 1))
        return registered(typed, of: owner, in: page, normalize: normalize)?.username
    }

    /// The first of the answer and the deadline resumes the read; the other is dropped.
    @MainActor
    private final class Race {
        var continuation: CheckedContinuation<Outcome, Never>?
        var timer: Task<Void, Never>?

        func finish(_ outcome: Outcome) {
            guard let continuation else { return }
            self.continuation = nil
            timer?.cancel()
            continuation.resume(returning: outcome)
        }
    }

    /// One page without the payer's own names, the exact name first, also when it is past the page shown.
    private func rows(of found: [Found], exact: Found?) -> [Found] {
        let own = ownIdentityId()
        var rows = found.prefix(Self.pageSize).filter { $0.identityId != own }
        guard let exact else { return rows }
        rows.removeAll { $0 == exact }
        return [exact] + rows
    }

    /// `name` without its «.dash».
    private static func label(_ name: String) -> String {
        name.lowercased().hasSuffix(".dash") ? String(name.dropLast(5)) : name
    }
}
#endif
