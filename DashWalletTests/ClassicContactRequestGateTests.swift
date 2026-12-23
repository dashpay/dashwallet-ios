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

import XCTest
@testable import dashpay

/// The gate every contact action that ends in a classical contact request
/// runs through: where the network no longer takes the request, nothing is
/// asked of the user, no key is added and nothing is sent.
@MainActor
final class ClassicContactRequestGateTests: XCTestCase {
    private typealias Gate = ClassicContactRequestGate

    /// What a contact action did, in order.
    private var steps: [String] = []
    private var networkTakesThem = true
    private var readFails = false
    private var scope: String? = "testnet"
    private var reads = 0

    private func makeGate() -> Gate {
        Gate(source: { [unowned self] in
            guard let scope = self.scope else { return nil }
            return (scope, {
                self.reads += 1
                if self.readFails { throw CancellationError() }
                return self.networkTakesThem
            })
        })
    }

    /// A contact action as the contacts service runs it, with `keysAdded`
    /// standing for an identity update the key upgrader broadcast.
    private func runAction(on gate: Gate, keysAdded: Bool = false) async throws -> String {
        try await gate.run(
            authorize: { self.steps.append("authorize") },
            ensureOwnKeys: {
                self.steps.append("keys")
                return keysAdded
            },
            send: { added in
                self.steps.append("send")
                return added ? "sent after adding keys" : "sent"
            })
    }

    private func refusal(of gate: Gate) async -> Gate.Refusal? {
        do {
            _ = try await runAction(on: gate)
            return nil
        } catch {
            return error as? Gate.Refusal
        }
    }

    func testAClosedNetworkStopsTheActionBeforeThePinTheKeysAndTheRequest() async {
        networkTakesThem = false
        let gate = makeGate()

        let refused = await refusal(of: gate)

        XCTAssertEqual(refused, .closed)
        XCTAssertEqual(steps, [], "No PIN prompt, no identity update, nothing sent")
        XCTAssertEqual(gate.availability, .closed)
        XCTAssertEqual(refused?.errorDescription, Gate.closedNotice)
    }

    func testAnOpenNetworkRunsTheActionInItsOrder() async throws {
        let gate = makeGate()

        let plain = try await runAction(on: gate)
        XCTAssertEqual(plain, "sent")
        XCTAssertEqual(steps, ["authorize", "keys", "send"])
        XCTAssertEqual(gate.availability, .open)

        let upgraded = try await runAction(on: gate, keysAdded: true)
        XCTAssertEqual(upgraded, "sent after adding keys", "The request learns whether keys were added")
    }

    func testEveryActionAsksTheNetworkAgain() async throws {
        let gate = makeGate()
        _ = try await runAction(on: gate)
        XCTAssertEqual(reads, 1)

        // The network activates the key exchange contract between two actions.
        networkTakesThem = false
        steps = []
        let refused = await refusal(of: gate)

        XCTAssertEqual(reads, 2)
        XCTAssertEqual(refused, .closed)
        XCTAssertEqual(steps, [])
    }

    func testAnUnansweredReadStopsTheActionWithoutCallingTheNetworkClosed() async {
        readFails = true
        let gate = makeGate()

        let refused = await refusal(of: gate)

        XCTAssertEqual(refused, .notChecked)
        XCTAssertEqual(steps, [])
        XCTAssertEqual(gate.availability, .unknown)
        XCTAssertNotEqual(refused?.errorDescription, Gate.closedNotice)
    }

    func testAClosedNetworkStaysClosedThroughAFailedRead() async {
        networkTakesThem = false
        let gate = makeGate()
        await gate.refresh()

        readFails = true
        let refused = await refusal(of: gate)

        XCTAssertEqual(refused, .closed)
        XCTAssertEqual(gate.availability, .closed)
    }

    func testAReadThatEndsLateDoesNotPutItsOlderAnswerBack() async {
        var waiting: [CheckedContinuation<Bool, Never>] = []
        let gate = Gate(source: {
            ("testnet", { await withCheckedContinuation { waiting.append($0) } })
        })

        let older = Task { await gate.refresh() }
        while waiting.count < 1 { await Task.yield() }
        let newer = Task { await gate.refresh() }
        while waiting.count < 2 { await Task.yield() }

        waiting[1].resume(returning: false)
        let newerAnswer = await newer.value
        waiting[0].resume(returning: true)
        let olderAnswer = await older.value

        XCTAssertEqual(newerAnswer, .closed)
        XCTAssertEqual(olderAnswer, .open, "the caller still gets the answer it asked for")
        XCTAssertEqual(gate.availability, .closed)
    }

    func testAnotherNetworkDoesNotInheritTheAnswer() async {
        networkTakesThem = false
        let gate = makeGate()
        await gate.refresh()
        XCTAssertEqual(gate.availability, .closed)

        scope = "mainnet"
        readFails = true
        let refused = await refusal(of: gate)
        XCTAssertEqual(refused, .notChecked, "Closed was the other network's answer")
        XCTAssertEqual(gate.availability, .unknown)

        readFails = false
        networkTakesThem = true
        await gate.refresh()
        XCTAssertEqual(gate.availability, .open)
    }

    func testWithoutARunningWalletNothingIsAskedOrSent() async {
        scope = nil
        let gate = makeGate()

        let refused = await refusal(of: gate)

        XCTAssertEqual(refused, .notChecked)
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(steps, [])
        XCTAssertEqual(gate.availability, .unknown)
    }

    func testARefusedPinStopsBeforeTheKeysAndTheRequest() async {
        let gate = makeGate()
        do {
            _ = try await gate.run(
                authorize: { throw CancellationError() },
                ensureOwnKeys: {
                    self.steps.append("keys")
                    return false
                },
                send: { _ in self.steps.append("send") })
            XCTFail("The action ran past a refused PIN")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(steps, [])
    }

    func testTheContactsTabShowsNoEnableIntroOnceRequestsAreUnavailable() {
        let viewModel = ContactsViewModel()
        viewModel.needsDashPayEnable = true
        XCTAssertTrue(viewModel.showsDashPayIntro)

        viewModel.requestsUnavailable = true
        XCTAssertFalse(viewModel.showsDashPayIntro)
        XCTAssertEqual(viewModel.requestsUnavailableNotice, Gate.closedNotice)

        viewModel.needsDashPayEnable = false
        viewModel.requestsUnavailable = false
        XCTAssertFalse(viewModel.showsDashPayIntro)
    }
}
