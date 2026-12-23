import Foundation
import SwiftDashSDK

extension AppTransitionOutcome {
    /// The outcome for a transition of which an earlier copy may be out: that
    /// this copy stayed on the device says nothing about the earlier one.
    func considering(mayHaveBeenSent: Bool) -> AppTransitionOutcome {
        self == .notSent && mayHaveBeenSent ? .pending : self
    }
}

/// The wallet and the chain a signed request belongs to.
struct AppSignScope: Equatable {
    /// Names the wallet and the network, as the DashConnect stores do.
    let storeKey: String
    /// Where a devnet's quorums are read from, which tells two devnets of one
    /// name apart; `nil` on any other network.
    let endpoint: String?
}

/// The wallet, network and identity a request is answered for.
struct AppSignContext: Equatable {
    let network: DashConnectNetwork
    let scope: AppSignScope
    let walletIdHex: String
    /// The active identity; `nil` when the wallet has none.
    let identityId: Data?
}

/// A key already on the identity, for the sheet to describe one a request
/// turns off.
struct AppSignIdentityKey: Equatable {
    let purpose: KeyPurpose
    let securityLevel: SecurityLevel
    let bounds: ManagedPlatformWallet.ContractBounds?
    let totalBudget: UInt64?
    let expiresAt: UInt64?
}

/// What answering a `dashpay://sign` request asks of the wallet and the SDK.
/// Every rule about a transition or a key is the SDK's (`AppTransitionReview`
/// and what goes with it); tests stand in for it here.
@MainActor
protocol AppSignPlatform: AnyObject {
    /// Names the active wallet on `network`, from settings alone; `nil`
    /// without a wallet.
    func scope(on network: DashConnectNetwork) -> AppSignScope?
    /// The same, waiting for a wallet that is still being opened: a link can
    /// start the app. Reads nothing from the network.
    func openedScope(on network: DashConnectNetwork) async throws -> AppSignScope
    /// The network the wallet is on.
    var network: DashConnectNetwork { get }
    /// The active wallet and identity, once the SDK runs and the identity is
    /// read. A link can start the app, so this waits for both.
    func context() async throws -> AppSignContext
    /// Checks and describes `transition`. Signs nothing.
    func review(_ transition: Data) async throws -> AppTransitionReview
    /// Asks for the PIN or biometrics.
    func authorize() async throws
    /// Signs `transition` with the key `keyId`, or throws `keyChanged`.
    /// `reviewedHash` is the hash of the review the user approved, never one
    /// worked out from `transition`: the SDK refuses bytes it does not match.
    /// Sends nothing.
    func sign(_ transition: Data, keyId: UInt32, reviewedHash: Data) async throws -> SignedAppTransition
    /// Sends exactly `signed` and waits for the result, which can take a
    /// little over a minute. `scope` names the wallet and chain it was
    /// signed for: under any other, it is not sent.
    func submit(_ signed: Data, mayHaveBeenSent: Bool, scope: AppSignScope) async throws -> AppTransitionOutcome
    /// Reads an identity and its keys again, for the wallet that `scope`
    /// names, which need not be the active one any more. Throws when Platform
    /// could not be read or that wallet is not loaded.
    func refresh(identity identityId: Data, scope: AppSignScope) async throws
    /// The name the wallet shows for an identity it holds.
    func name(ofIdentity identityId: Data) -> String?
    /// The keys on an identity the wallet holds, by id.
    func keys(ofIdentity identityId: Data) -> [UInt32: AppSignIdentityKey]
    /// Makes an identity of the wallet that `scope` names the active one.
    /// Changes nothing once another wallet or chain is active.
    func activate(identity identityId: Data, scope: AppSignScope)
}
