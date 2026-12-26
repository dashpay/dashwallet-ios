//
//  DashSpendUserAuthViewModelCardsRelayTests.swift
//  DashWalletTests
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
@testable import dashpay
import SwiftDashSDK
import XCTest

/// The sign-in view model's CardsRelay arm (AC-02..AC-07, AC-15, AC-17).
@MainActor
final class DashSpendUserAuthViewModelCardsRelayTests: XCTestCase { // swiftlint:disable:this type_name
    private final class Clock {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    private final class StubRepository: DashSpendRepository {
        var isUserSignedIn = false
        var isUserSignedInPublisher: AnyPublisher<Bool, Never> { Just(false).eraseToAnyPublisher() }
        var userEmailPublisher: AnyPublisher<String?, Never> { Just(nil).eraseToAnyPublisher() }

        var loginResult: Result<Bool, Error> = .success(true)
        var verifyResult: Result<Bool, Error> = .success(true)
        private(set) var loginEmails: [String] = []
        private(set) var verifyCodes: [String] = []
        private(set) var awaitStarted = false
        private var gate: CheckedContinuation<Void, Never>?
        var holdNextCall = false

        func signUp(email: String) async throws -> Bool { true }

        func login(email: String) async throws -> Bool {
            loginEmails.append(email)
            await holdIfAsked()
            return try loginResult.get()
        }

        func verifyEmail(code: String) async throws -> Bool {
            verifyCodes.append(code)
            await holdIfAsked()
            return try verifyResult.get()
        }

        func logout() {}

        func release() {
            gate?.resume()
            gate = nil
        }

        private func holdIfAsked() async {
            guard holdNextCall else { return }
            holdNextCall = false
            awaitStarted = true
            await withCheckedContinuation { gate = $0 }
        }
    }

    private var clock = Clock()
    private var stub = StubRepository()

    override func setUp() {
        super.setUp()
        clock = Clock()
        stub = StubRepository()
    }

    /// A code-step model carries the email of the step before it, as the screen passes it on.
    private func makeModel(provider: GiftCardProvider = .cardsRelay, screen: DashSpendUserAuthType = .otp,
                           email: String? = "reader@example.com") -> DashSpendUserAuthViewModel {
        let clock = self.clock
        let kept = screen == .otp ? email : nil
        return DashSpendUserAuthViewModel(provider: provider, screenType: screen, email: kept,
                                          repository: stub, now: { clock.now })
    }

    private func eventually(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<400 where !condition() {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(condition(), "condition not reached", file: file, line: line)
    }

    private func settle(_ model: DashSpendUserAuthViewModel, file: StaticString = #filePath, line: UInt = #line) async {
        await Task.yield()
        await eventually({ !model.isLoading && !model.isSendingNewCode }, file: file, line: line)
    }

    private func submitCode(_ code: String = "123456", error: Error) async -> DashSpendUserAuthViewModel {
        stub.verifyResult = .failure(error)
        let model = makeModel()
        model.input = code
        model.onContinue()
        await settle(model)
        return model
    }

    // MARK: 6-digit check (AC-02, AC-15)

    func testCodeWithSpacesIsValid() {
        let model = makeModel()
        model.input = "12 34 56"
        XCTAssertTrue(model.isInputValid(authType: .otp))
        XCTAssertTrue(model.isContinueEnabled)
    }

    func testCodesNotExactlySixDigitsDisableContinueAndSendNothing() async {
        // "5\u{301}" is one Character that sorts between "0" and "9" but is not a digit.
        for bad in ["12345", "1234567", "12345a", "", "12345\u{301}6"] {
            let model = makeModel()
            model.input = bad
            XCTAssertFalse(model.isInputValid(authType: .otp), bad)
            XCTAssertFalse(model.isContinueEnabled, bad)
            model.onContinue()
            await settle(model)
            XCTAssertTrue(stub.verifyCodes.isEmpty, bad)
        }
    }

    func testCTXCodeOfOneDigitStaysValidAndHasNoNewCodeState() {
        let model = makeModel(provider: .ctx)
        model.input = "1"
        XCTAssertTrue(model.isInputValid(authType: .otp))
        XCTAssertTrue(model.isContinueEnabled)
        XCTAssertFalse(model.canSendNewCode)
    }

    func testCTXSendNewCodeDoesNothing() async {
        let model = makeModel(provider: .ctx)
        model.sendNewCode()
        await settle(model)
        XCTAssertTrue(stub.loginEmails.isEmpty)
        XCTAssertNil(model.message)
    }

    func testValidCodeIsSentWithoutSpaces() async {
        let model = makeModel()
        model.input = "12 34 56"
        model.onContinue()
        await settle(model)
        XCTAssertEqual(stub.verifyCodes, ["123456"])
        XCTAssertTrue(model.isUserSignedIn)
    }

    // MARK: error mapping (AC-03, AC-04, AC-06, AC-07, AC-17)

    func testCodeInvalidWithOneAttemptLeftIsSingular() async {
        let model = await submitCode(error: CardsRelayError.codeInvalid(attemptsLeft: 1))
        XCTAssertEqual(model.message?.text, "Wrong code. 1 attempt left.")
    }

    func testCodeInvalidWithAttemptsLeft() async {
        let model = await submitCode(error: CardsRelayError.codeInvalid(attemptsLeft: 2))
        XCTAssertEqual(model.message?.text, "Wrong code. 2 attempts left.")
        XCTAssertEqual(model.message?.kind, .error)
        XCTAssertEqual(model.input, "123456")
        XCTAssertTrue(model.canSendNewCode)
    }

    func testCodeInvalidWithoutNumber() async {
        let model = await submitCode(error: CardsRelayError.codeInvalid(attemptsLeft: nil))
        XCTAssertEqual(model.message?.text, "Wrong code. Please try again.")
    }

    func testCodeInvalidWithZeroAttemptsIsHandledAsExpired() async {
        let model = await submitCode(error: CardsRelayError.codeInvalid(attemptsLeft: 0))
        XCTAssertEqual(model.message?.text, "This code no longer works. Send a new code.")
        XCTAssertTrue(model.canSendNewCode)
    }

    func testCodeExpiredAndTooManyAttemptsOfferANewCode() async {
        for error in [CardsRelayError.codeExpired, CardsRelayError.tooManyAttempts] {
            let model = await submitCode(error: error)
            XCTAssertEqual(model.message?.text, "This code no longer works. Send a new code.", "\(error)")
            XCTAssertEqual(model.message?.kind, .error)
            XCTAssertTrue(model.canSendNewCode)
            XCTAssertEqual(model.input, "123456")
        }
    }

    func testRateLimitedOnCodeStepShowsWaitAndDisablesActionsForTheTime() async {
        let model = await submitCode(error: CardsRelayError.rateLimited(retryAfter: 90))
        XCTAssertEqual(model.message?.text, "Too many requests. Try again in 1:30.")
        XCTAssertEqual(model.waitUntil, clock.now.addingTimeInterval(90))
        XCTAssertEqual(model.input, "123456")
        XCTAssertFalse(model.canSendNewCode)
        XCTAssertFalse(model.isContinueEnabled)

        clock.now.addTimeInterval(89)
        XCTAssertFalse(model.canSendNewCode)
        XCTAssertFalse(model.isContinueEnabled)

        clock.now.addTimeInterval(1)
        XCTAssertTrue(model.canSendNewCode)
        XCTAssertTrue(model.isContinueEnabled)
    }

    func testWaitAboveAnHourShowsHours() async {
        let model = await submitCode(error: CardsRelayError.rateLimited(retryAfter: 3700))
        XCTAssertEqual(model.message?.text, "Too many requests. Try again in 1:01:40.")
    }

    /// A wait CardsRelay sends is held to a day before it becomes a date and a countdown: a huge one traps nothing
    /// and still ends (precheck P4).
    func testAHugeWaitIsHeldToADayAndCountsDownWithoutTrapping() async {
        let model = await submitCode(error: CardsRelayError.rateLimited(retryAfter: Int.max))
        XCTAssertEqual(model.waitUntil, clock.now.addingTimeInterval(86_400))
        XCTAssertEqual(model.messageText(at: clock.now), "Too many requests. Try again in 24:00:00.")
        clock.now.addTimeInterval(86_400)
        XCTAssertTrue(model.isContinueEnabled)
    }

    func testTemporaryProblemKeepsInputAndBothActions() async {
        for error in [CardsRelayError.serviceUnavailable, CardsRelayError.connectionFailed] {
            let model = await submitCode(error: error)
            XCTAssertEqual(model.message?.text, "A temporary problem occurred. Please try again.", "\(error)")
            XCTAssertEqual(model.message?.kind, .error)
            XCTAssertEqual(model.input, "123456")
            XCTAssertTrue(model.canSendNewCode)
            XCTAssertTrue(model.isContinueEnabled)
            XCTAssertFalse(model.shouldClose)
        }
    }

    /// CardsRelay accepted the code but the session was not kept: the code is spent, so it is not offered again
    /// (review U6).
    func testACodeAcceptedButNotKeptClearsTheCodeAndPointsToANewOne() async {
        for error in [CardsRelayError.sessionStoreFailed, CardsRelayError.unexpectedResponse(httpStatus: 200)] {
            let model = await submitCode(error: error)
            XCTAssertEqual(model.message?.text, "Signing in didn't finish on this device. Send a new code.",
                           "\(error)")
            XCTAssertEqual(model.message?.kind, .error)
            XCTAssertEqual(model.input, "", "the spent code is still offered: \(error)")
            XCTAssertFalse(model.isContinueEnabled)
            XCTAssertTrue(model.canSendNewCode)
            XCTAssertFalse(model.shouldClose)
        }
    }

    func testAnUnreadableRefusalOfTheCodeKeepsTheCode() async {
        let model = await submitCode(error: CardsRelayError.unexpectedResponse(httpStatus: 400))
        XCTAssertEqual(model.input, "123456")
        XCTAssertEqual(model.message?.text, "An error occurred")
    }

    func testNoSessionOnCodeStepClosesTheSignIn() async {
        let model = await submitCode(error: CardsRelayError.noSession)
        XCTAssertTrue(model.shouldClose)
    }

    /// A code used without a session kept closes its step: Continue waits for a new code, which the screen still offers,
    /// and a new code opens the step again (AC-04, ADR-0097).
    func testASpentCodeLeavesOnlyANewCodeUntilOneIsSent() async {
        for error in [CardsRelayError.sessionStoreFailed, CardsRelayError.unexpectedResponse(httpStatus: 200)] {
            let model = await submitCode(error: error)
            XCTAssertFalse(model.shouldClose, "\(error)")
            model.input = "123456"
            XCTAssertFalse(model.isContinueEnabled(at: clock.now), "\(error)")
            XCTAssertTrue(model.canSendNewCode(at: clock.now), "\(error)")

            stub.loginResult = .success(true)
            model.sendNewCode()
            await settle(model)
            model.input = "654321"
            XCTAssertTrue(model.isContinueEnabled(at: clock.now), "a new code did not open the step: \(error)")
        }
    }

    /// After a spent code, only a new code that was sent opens Continue again: a failed request keeps it off, whatever
    /// the failure (Roman, 2026-12-18).
    func testAFailedNewCodeRequestKeepsContinueOff() async {
        let cases: [Error] = [CardsRelayError.connectionFailed, CardsRelayError.serviceUnavailable,
                              CardsRelayError.unexpectedResponse(httpStatus: 500), CardsRelayError.sessionStoreFailed,
                              CardsRelayError.rateLimited(retryAfter: 0), CancellationError()]
        for error in cases {
            let model = await submitCode(error: CardsRelayError.sessionStoreFailed)
            stub.loginResult = .failure(error)
            model.sendNewCode()
            await settle(model)
            model.input = "654321"
            XCTAssertFalse(model.isContinueEnabled(at: clock.now), "\(error)")
        }
    }

    /// A closing screen sends nothing more while it is still on screen (PR #1650 review).
    func testAClosingScreenEnablesNeitherContinueNorANewCode() async {
        let model = await submitCode(error: CardsRelayError.noSession)
        XCTAssertTrue(model.shouldClose)
        model.input = "123456"
        XCTAssertFalse(model.isContinueEnabled(at: clock.now))
        XCTAssertFalse(model.canSendNewCode(at: clock.now))
    }

    func testCancellationShowsNothing() async {
        let model = await submitCode(error: CancellationError())
        XCTAssertNil(model.message)
        XCTAssertFalse(model.shouldClose)
        XCTAssertFalse(model.isLoading)
    }

    func testEmailStepMapping() async {
        let cases: [(CardsRelayError, String)] = [
            (.invalidInput(inputs: ["email"]), "Enter a valid email address."),
            (.serviceUnavailable, "A temporary problem occurred. Please try again."),
            (.rateLimited(retryAfter: 90), "Too many requests. Try again in 1:30."),
            (.orderRefused, "An error occurred"),
        ]
        for (error, text) in cases {
            stub = StubRepository()
            stub.loginResult = .failure(error)
            let model = makeModel(screen: .signIn)
            model.input = "reader@example.com"
            model.onContinue()
            await settle(model)
            XCTAssertEqual(model.message?.text, text, "\(error)")
            XCTAssertEqual(model.input, "reader@example.com")
            XCTAssertEqual(model.screenType, .signIn)
        }
    }

    func testNoSessionOnEmailStepClosesTheSignIn() async {
        stub.loginResult = .failure(CardsRelayError.noSession)
        let model = makeModel(screen: .signIn)
        model.input = "reader@example.com"
        model.onContinue()
        await settle(model)
        XCTAssertTrue(model.shouldClose)
    }

    func testEditingTheEmailDoesNotLiftTheWait() async {
        stub.loginResult = .failure(CardsRelayError.rateLimited(retryAfter: 90))
        let model = makeModel(screen: .signIn)
        model.input = "reader@example.com"
        model.onContinue()
        await settle(model)
        XCTAssertFalse(model.isContinueEnabled)

        model.input = "other@example.com"
        XCTAssertFalse(model.isContinueEnabled)
        clock.now.addTimeInterval(90)
        XCTAssertTrue(model.isContinueEnabled)
    }

    // MARK: new code (AC-05, AC-06)

    func testSendNewCodeUsesKeptEmailClearsCodeAndShowsInfo() async {
        let model = makeModel(screen: .signIn)
        model.input = "reader@example.com"
        model.onContinue()
        await settle(model)
        XCTAssertEqual(model.screenType, .otp)

        model.input = "654321"
        model.sendNewCode()
        await settle(model)
        XCTAssertEqual(stub.loginEmails, ["reader@example.com", "reader@example.com"])
        XCTAssertEqual(model.input, "")
        XCTAssertEqual(model.message?.text, "We sent a new code to your email.")
        XCTAssertEqual(model.message?.kind, .info)
    }

    func testSendNewCodeRateLimitedKeepsCodeAndDisablesActions() async {
        let model = makeModel(screen: .signIn)
        model.input = "reader@example.com"
        model.onContinue()
        await settle(model)
        model.input = "654321"
        stub.loginResult = .failure(CardsRelayError.rateLimited(retryAfter: 90))
        model.sendNewCode()
        await settle(model)
        XCTAssertEqual(model.message?.text, "Too many requests. Try again in 1:30.")
        XCTAssertEqual(model.input, "654321")
        XCTAssertFalse(model.canSendNewCode)
        XCTAssertFalse(model.isContinueEnabled)
    }

    func testCodeStepOpenedWithItsEmailSendsTheNewCodeToIt() async {
        let model = makeModel(email: "other@example.com")
        model.sendNewCode()
        await settle(model)
        XCTAssertEqual(stub.loginEmails, ["other@example.com"])
    }

    func testCodeStepWithoutAnEmailOffersNoNewCodeAndSendsNothing() async {
        let model = makeModel(email: nil)
        XCTAssertFalse(model.canSendNewCode)
        model.sendNewCode()
        await settle(model)
        XCTAssertTrue(stub.loginEmails.isEmpty)
        XCTAssertFalse(model.isSendingNewCode)
    }

    // MARK: live countdown read at a given time (AC-06)

    /// The wait line shows the time left until `waitUntil` at the date the view asks about, and clears at the end.
    func testMessageTextCountsDownFromWaitUntil() async {
        let start = clock.now
        let model = await submitCode(error: CardsRelayError.rateLimited(retryAfter: 90))
        XCTAssertEqual(model.messageText(at: start), "Too many requests. Try again in 1:30.")
        XCTAssertEqual(model.messageText(at: start.addingTimeInterval(30)), "Too many requests. Try again in 1:00.")
        XCTAssertEqual(model.messageText(at: start.addingTimeInterval(89)), "Too many requests. Try again in 0:01.")
    }

    func testMessageTextClearsAtAndAfterWaitUntil() async {
        let start = clock.now
        let model = await submitCode(error: CardsRelayError.rateLimited(retryAfter: 90))
        XCTAssertNil(model.messageText(at: start.addingTimeInterval(90)))
        XCTAssertNil(model.messageText(at: start.addingTimeInterval(500)))
    }

    func testMessageTextShowsHoursForAWaitAboveAnHour() async {
        let start = clock.now
        let model = await submitCode(error: CardsRelayError.rateLimited(retryAfter: 3700))
        XCTAssertEqual(model.messageText(at: start), "Too many requests. Try again in 1:01:40.")
        XCTAssertEqual(model.messageText(at: start.addingTimeInterval(100)), "Too many requests. Try again in 1:00:00.")
        XCTAssertEqual(model.messageText(at: start.addingTimeInterval(101)), "Too many requests. Try again in 59:59.")
    }

    func testMessageTextKeepsANonWaitMessageWhateverTheDate() async {
        let start = clock.now
        let model = await submitCode(error: CardsRelayError.codeExpired)
        let text = "This code no longer works. Send a new code."
        XCTAssertEqual(model.messageText(at: start), text)
        XCTAssertEqual(model.messageText(at: start.addingTimeInterval(100_000)), text)
    }

    func testMessageTextKeepsTheNewCodeInfoWhateverTheDate() async {
        let start = clock.now
        let model = makeModel()
        model.sendNewCode()
        await settle(model)
        XCTAssertEqual(model.messageText(at: start.addingTimeInterval(100_000)), "We sent a new code to your email.")
    }

    func testMessageTextIsNilWithoutAMessage() {
        let model = makeModel()
        XCTAssertNil(model.messageText(at: self.clock.now))
    }

    func testActionsFollowTheGivenDateNotTheClock() async {
        let start = clock.now
        let model = await submitCode(error: CardsRelayError.rateLimited(retryAfter: 90))
        XCTAssertFalse(model.isContinueEnabled(at: start))
        XCTAssertFalse(model.canSendNewCode(at: start))
        XCTAssertFalse(model.isContinueEnabled(at: start.addingTimeInterval(89)))
        XCTAssertFalse(model.canSendNewCode(at: start.addingTimeInterval(89)))
        XCTAssertTrue(model.isContinueEnabled(at: start.addingTimeInterval(90)))
        XCTAssertTrue(model.canSendNewCode(at: start.addingTimeInterval(90)))
    }

    func testActionsAtADateStayDisabledForOtherReasons() {
        let start = clock.now
        let invalid = makeModel()
        invalid.input = "12345"
        XCTAssertFalse(invalid.isContinueEnabled(at: start.addingTimeInterval(1000)))

        let noEmail = makeModel(email: nil)
        XCTAssertFalse(noEmail.canSendNewCode(at: start.addingTimeInterval(1000)))

        let ctx = makeModel(provider: .ctx)
        XCTAssertFalse(ctx.canSendNewCode(at: start.addingTimeInterval(1000)))
    }

    // MARK: email handed to the code step (AC-02)

    func testEmailForCodeStepIsTheEnteredEmailAfterASuccessfulEmailStep() async {
        let model = makeModel(screen: .signIn)
        XCTAssertNil(model.emailForCodeStep)
        model.input = "reader@example.com"
        model.onContinue()
        await settle(model)
        XCTAssertEqual(model.screenType, .otp)
        XCTAssertEqual(model.emailForCodeStep, "reader@example.com")
    }

    func testEmailForCodeStepStaysNilWhenTheEmailStepFails() async {
        stub.loginResult = .failure(CardsRelayError.serviceUnavailable)
        let model = makeModel(screen: .signIn)
        model.input = "reader@example.com"
        model.onContinue()
        await settle(model)
        XCTAssertNil(model.emailForCodeStep)
    }

    /// The repository sends nothing while the wallet is already signed in: the sign-in closes, nothing claims a code.
    func testSendNewCodeWhileAlreadySignedInClosesAndClaimsNoNewCode() async {
        let model = makeModel()
        model.input = "654321"
        stub.loginResult = .success(false)
        model.sendNewCode()
        await settle(model)
        XCTAssertTrue(model.shouldClose)
        XCTAssertNil(model.message, "the screen claimed a new code that was never sent")
        XCTAssertEqual(model.input, "654321")
    }

    func testEmailStepWhileAlreadySignedInCloses() async {
        stub.loginResult = .success(false)
        let model = makeModel(screen: .signIn)
        model.input = "reader@example.com"
        model.onContinue()
        await settle(model)
        XCTAssertTrue(model.shouldClose)
        XCTAssertEqual(model.screenType, .signIn)
        XCTAssertNil(model.message)
    }

    // MARK: switch close (AC-17)

    func testWalletSwitchClosesCardsRelaySignIn() async {
        let model = makeModel()
        NotificationCenter.default.post(name: SwiftDashSDKWalletState.activeWalletDidChangeNotification, object: nil)
        await eventually { model.shouldClose }
    }

    func testNetworkSwitchClosesCardsRelaySignIn() async {
        let model = makeModel(screen: .signIn)
        NotificationCenter.default.post(name: NSNotification.Name.DWCurrentNetworkDidChange, object: nil)
        await eventually { model.shouldClose }
    }

    func testAnEmailStepAnsweredAfterASwitchStaysOnTheEmailStep() async {
        stub.holdNextCall = true
        let model = makeModel(screen: .signIn)
        model.input = "reader@example.com"
        model.onContinue()
        await eventually { stub.awaitStarted }
        NotificationCenter.default.post(name: SwiftDashSDKWalletState.activeWalletDidChangeNotification, object: nil)
        await eventually { model.shouldClose }
        stub.release()
        await settle(model)
        XCTAssertEqual(model.screenType, .signIn, "a closed sign-in moved on to the code step")
        XCTAssertNil(model.emailForCodeStep)
        XCTAssertNil(model.message)
    }

    func testANewCodeAnsweredAfterASwitchClaimsNothing() async {
        let model = makeModel()
        model.input = "654321"
        stub.holdNextCall = true
        model.sendNewCode()
        await eventually { stub.awaitStarted }
        NotificationCenter.default.post(name: NSNotification.Name.DWCurrentNetworkDidChange, object: nil)
        await eventually { model.shouldClose }
        stub.release()
        await settle(model)
        XCTAssertNil(model.message, "a closed sign-in claimed a new code")
        XCTAssertEqual(model.input, "654321")
    }

    func testACodeVerifiedAfterASwitchReportsNoSignIn() async {
        stub.holdNextCall = true
        let model = makeModel()
        model.input = "123456"
        model.onContinue()
        await eventually { stub.awaitStarted }
        NotificationCenter.default.post(name: SwiftDashSDKWalletState.activeWalletDidChangeNotification, object: nil)
        await eventually { model.shouldClose }
        stub.release()
        await settle(model)
        XCTAssertFalse(model.isUserSignedIn, "a closed sign-in reported success")
    }

    func testAnErrorAfterASwitchShowsNothing() async {
        stub.holdNextCall = true
        stub.verifyResult = .failure(CardsRelayError.serviceUnavailable)
        let model = makeModel()
        model.input = "123456"
        model.onContinue()
        await eventually { stub.awaitStarted }
        NotificationCenter.default.post(name: SwiftDashSDKWalletState.activeWalletDidChangeNotification, object: nil)
        await eventually { model.shouldClose }
        stub.release()
        await settle(model)
        XCTAssertNil(model.message)
    }

    func testSwitchDoesNotCloseCTXSignIn() async {
        let model = makeModel(provider: .ctx)
        NotificationCenter.default.post(name: SwiftDashSDKWalletState.activeWalletDidChangeNotification, object: nil)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(model.shouldClose)
    }

    // MARK: progress before the await (NFR feedback)

    func testLoadingIsSetBeforeTheVerifyAwaitReturns() async {
        stub.holdNextCall = true
        let model = makeModel()
        model.input = "123456"
        model.onContinue()
        XCTAssertTrue(model.isLoading)
        await eventually { stub.awaitStarted }
        XCTAssertTrue(model.isLoading)
        XCTAssertFalse(model.isContinueEnabled)
        stub.release()
        await settle(model)
        XCTAssertFalse(model.isLoading)
    }

    func testSendingNewCodeIsSetBeforeTheAwaitReturns() async {
        let model = makeModel()
        model.input = "123456"
        stub.holdNextCall = true
        model.sendNewCode()
        XCTAssertTrue(model.isSendingNewCode)
        await eventually { stub.awaitStarted }
        XCTAssertTrue(model.isSendingNewCode)
        XCTAssertFalse(model.isContinueEnabled)
        stub.release()
        await settle(model)
        XCTAssertFalse(model.isSendingNewCode)
    }

    func testVerifyingDisablesSendNewCode() async {
        stub.holdNextCall = true
        let model = makeModel()
        model.input = "123456"
        model.onContinue()
        XCTAssertFalse(model.canSendNewCode)
        await eventually { stub.awaitStarted }
        stub.release()
        await settle(model)
    }

    // MARK: no log for a locally refused step (AC-02)

    func testLocallyRefusedStepWritesNoLogLine() async {
        let capture = CapturingLogger(marker: "CARDSRELAY")
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }

        let model = makeModel()
        model.input = "12345"
        model.onContinue()
        await settle(model)
        let emailModel = makeModel(screen: .signIn)
        emailModel.input = "not-an-email"
        emailModel.onContinue()
        await settle(emailModel)
        DDLog.flushLog()

        XCTAssertTrue(stub.verifyCodes.isEmpty)
        XCTAssertTrue(stub.loginEmails.isEmpty)
        XCTAssertEqual(capture.texts, [])
    }
}
