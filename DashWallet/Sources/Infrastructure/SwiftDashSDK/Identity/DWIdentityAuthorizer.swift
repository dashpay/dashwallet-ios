//
//  DWIdentityAuthorizer.swift
//  DashWallet
//
//  Thin adapter over the shared `AuthenticationGate` (WalletSendService.swift)
//  that keeps a dedicated error namespace for the identity/shielded flows, so
//  their coordinators can distinguish authentication failures from FFI
//  failures without scanning `WalletSendService` error codes. The gate owns
//  the actual DSAuthenticationManager call and its 120 s watchdog (a
//  silently-non-presenting PIN prompt resumes as `.timedOut` instead of
//  hanging the awaiting coordinator forever).
//

import Foundation
/// Async PIN/biometric gate for identity registration, profile updates, and
/// shielded transfers. `await`-able so coordinators can gate work on user
/// authorization before pre-deriving identity keys or moving funds.
final class DWIdentityAuthorizer {

    fileprivate static let logger = AppLogger(category: "swift-sdk-migration.identity-authorizer")

    enum AuthError: LocalizedError {
        case cancelled
        case failed

        var errorDescription: String? {
            switch self {
            case .cancelled:
                return String(localized: "Authentication cancelled", comment: "DashPay: error when the user cancelled the PIN or biometric check that a DashPay action needs.")
            case .failed:
                return String(localized: "Authentication failed", comment: "DashPay: error when the PIN or biometric check that a DashPay action needs failed.")
            }
        }
    }

    /// True while a caller has already run this gate for the work about to
    /// execute, so the executor's own `authorize()` must not ask a second
    /// time.
    ///
    /// Task-local rather than a stored flag: it covers exactly the work run
    /// inside `preauthorized(_:)` and nothing else, so every other entry point
    /// (the recovery sheet, the Send screen, a profile top-up) still prompts
    /// for itself, and it cannot be left set by a transfer that died.
    @TaskLocal static var isPreauthorized = false

    private let prompt: (any SendAuthenticationPrompting)?

    /// `prompt` is for tests; without it the app's own prompt asks.
    init(prompt: (any SendAuthenticationPrompting)? = nil) {
        self.prompt = prompt
    }

    /// Runs `body` with this gate already satisfied. The caller must have
    /// awaited `authorize()` successfully first — this only suppresses the
    /// SECOND prompt, it never skips authentication.
    ///
    /// Why anyone would: the gate has to be settled before the screen that
    /// asked for it goes away, and the executors raise it from deep inside
    /// work that outlives that screen.
    static func preauthorized<T>(_ body: () async -> T) async -> T {
        await $isPreauthorized.withValue(true, operation: body)
    }

    @MainActor
    func authorize() async throws {
        if Self.isPreauthorized {
            Self.logger.info("🪪 IDENTITY-AUTH :: already authorized for this operation — not prompting again")
            return
        }

        try await authenticate(biometric: DWGlobalOptions.sharedInstance().biometricAuthEnabled, spendAmount: nil)
    }

    /// Asks as a payment of `duffs` does: biometrics only up to the biometric
    /// spending limit, which it counts against.
    @MainActor
    func authorizeSpending(duffs: UInt64) async throws {
        try await authenticate(biometric: DWGlobalOptions.sharedInstance().biometricAuthEnabled, spendAmount: duffs)
    }

    /// Asks for the PIN, whatever the settings allow biometrics for.
    @MainActor
    func authorizeWithPin() async throws {
        try await authenticate(biometric: false, spendAmount: nil)
    }

    @MainActor
    private func authenticate(biometric: Bool, spendAmount: UInt64?) async throws {
        Self.logger.info("🪪 IDENTITY-AUTH :: authenticating via AuthenticationGate (biometric=\(biometric, privacy: .public))")
        let outcome = await AuthenticationGate.authenticate(
            biometric: biometric, spendAmount: spendAmount, prompt: prompt ?? AuthenticationService.shared)

        switch outcome {
        case .ok:
            Self.logger.info("🪪 IDENTITY-AUTH :: user authorized")
            return
        case .cancelled:
            Self.logger.info("🪪 IDENTITY-AUTH :: user cancelled authentication")
            throw AuthError.cancelled
        case .failed:
            Self.logger.error("🪪 IDENTITY-AUTH :: authentication failed")
            throw AuthError.failed
        case .timedOut:
            Self.logger.error("🪪 IDENTITY-AUTH :: authentication timed out (prompt never presented)")
            throw AuthError.failed
        }
    }
}
