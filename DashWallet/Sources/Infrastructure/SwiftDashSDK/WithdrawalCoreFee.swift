//
//  WithdrawalCoreFee.swift
//  DashWallet
//

import SwiftDashSDK

/// The Core fee of a credit withdrawal to a Core address (Platform address,
/// Shielded, identity and masternode withdrawals). Platform pays the
/// withdrawal out in an asset unlock transaction and, from protocol version
/// 14, takes that transaction's fee out of the withdrawn amount: the Core
/// recipient receives `amount − fee`.
///
/// The app treats the amount the user enters (and Max) as what the Core
/// recipient receives, and submits `amount + fee`.
enum WithdrawalCoreFee {
    /// The Core fee rate (duffs/byte) every withdrawal the app submits pays,
    /// and every Platform address preflight checks: the SDK's default.
    static var ratePerByte: UInt32 { WithdrawalFees.defaultCoreFeePerByte }

    /// Size of the asset unlock transaction that pays a withdrawal out on
    /// Core, which Platform prices the Core fee at: rust-dashcore
    /// `ASSET_UNLOCK_TX_SIZE`
    /// (`dash/src/blockdata/transaction/special_transaction/asset_unlock/qualified_asset_unlock.rs`).
    static let assetUnlockTxBytes: UInt64 = 190

    /// The Core fee of one withdrawal, in duffs.
    static var feeDuffs: UInt64 { assetUnlockTxBytes * UInt64(ratePerByte) }

    /// The Core fee of one withdrawal, in credits (1 duff = 1000 credits).
    static var feeCredits: UInt64 { feeDuffs * 1000 }

    /// What a withdrawal has to carry for its recipient to receive
    /// `recipientCredits`: the amount plus the Core fee. Saturates at
    /// `UInt64.max`, an amount no balance covers.
    static func grossCredits(forRecipientCredits recipientCredits: UInt64) -> UInt64 {
        let (gross, overflow) = recipientCredits.addingReportingOverflow(feeCredits)
        return overflow ? .max : gross
    }

    /// What the recipient of a withdrawal of `grossCredits` receives: the
    /// amount less the Core fee, `0` when the fee takes all of it.
    static func recipientCredits(fromGrossCredits grossCredits: UInt64) -> UInt64 {
        grossCredits > feeCredits ? grossCredits - feeCredits : 0
    }
}
