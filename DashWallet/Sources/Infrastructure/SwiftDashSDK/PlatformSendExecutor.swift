//
//  PlatformSendExecutor.swift
//  DashWallet
//
//  Thin @MainActor facade over `PlatformAddressSyncCoordinator.transfer(...)`.
//  UI call site stays as `PlatformSendExecutor.shared.transfer(destination:amount:maxFeeCredits:)`
//  while the coordinator owns the SDK handle, mnemonic read, key derivation,
//  and bech32m decoding.
//

import Foundation
import SwiftDashSDK

@MainActor
final class PlatformSendExecutor {
    static let shared = PlatformSendExecutor()

    private static let logger = AppLogger(category: "swift-sdk-migration.platform-send-executor")

    private init() {}

    func transfer(destination: String, amount: UInt64, maxFeeCredits: UInt64) async throws {
        try await PlatformAddressSyncCoordinator.shared.transfer(
            destination: destination,
            amount: amount,
            maxFeeCredits: maxFeeCredits)
    }
}
