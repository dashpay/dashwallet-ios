//
//  CardsRelayOrderWait.swift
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

import Combine
import Foundation

/// Keeps two new CardsRelay orders at least 10 seconds apart: CardsRelay refuses orders placed closer together by an
/// email that has never paid. One instance serves the whole app run, for every merchant, wallet and network; it lives
/// in memory only, so it ends with the app.
@MainActor
final class CardsRelayOrderWait: ObservableObject {
    static let length: Duration = .seconds(10)

    /// The whole seconds left, rounded up: 10 to 1 while the wait runs, 0 when it is over.
    @Published private(set) var secondsLeft = 0

    private let now: () -> Duration
    private let sleep: (Duration) async -> Void
    private var endsAt: Duration?
    private var countdown: Task<Void, Never>?

    /// - Parameters:
    ///   - now: a reading of a clock that keeps counting while the device sleeps and that no change of the device's
    ///     time moves; by default `ContinuousClock`.
    ///   - sleep: waits on the same clock.
    init(now: (() -> Duration)? = nil,
         sleep: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0, clock: .continuous) }) {
        let start = ContinuousClock.now
        self.now = now ?? { start.duration(to: .now) }
        self.sleep = sleep
    }

    deinit {
        countdown?.cancel()
    }

    /// Read from the clock, not from the last published second.
    var isRunning: Bool { left > .zero }

    /// Called right before a new order is sent. A wait that already runs starts over.
    func start() {
        endsAt = now() + Self.length
        refresh()
        countdown?.cancel()
        countdown = Task { [weak self, sleep] in
            while let step = self?.untilNextSecond {
                await sleep(step)
                if Task.isCancelled { return }
                self?.refresh()
            }
            // The wait can run out before the loop first reads the clock, as in an app that was suspended.
            self?.refresh()
        }
    }

    /// Publishes the seconds left now.
    func refresh() {
        let seconds = Self.wholeSeconds(left)
        if secondsLeft != seconds { secondsLeft = seconds }
    }

    private var left: Duration {
        guard let endsAt else { return .zero }
        return max(endsAt - now(), .zero)
    }

    /// The time until `secondsLeft` changes next; `nil` once the wait is over.
    private var untilNextSecond: Duration? {
        guard isRunning else { return nil }
        let left = left
        return left - .seconds(Self.wholeSeconds(left) - 1)
    }

    private static func wholeSeconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(parts.seconds) + (parts.attoseconds > 0 ? 1 : 0)
    }
}
