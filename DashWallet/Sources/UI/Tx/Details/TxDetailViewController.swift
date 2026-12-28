//
//  Created by Pavel Tikhonenko
//  Copyright © 2022 Dash Core Group. All rights reserved.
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

import Combine
import CoreData
import UIKit
import SwiftUI
import DashUIKit

// MARK: - TxDetailDisplayType

enum TxDetailDisplayType {
    case moved
    case sent
    case received
    case paid
    case masternodeRegistration
}

// MARK: - BaseTxDetailsViewController

@objc
class BaseTxDetailsViewController: BaseViewController {
    internal var tableView: UITableView!

    // MARK: Actions
    @objc
    internal func closeAction() {
        dismiss(animated: true)
    }

    // MARK: Life cycle
    internal func configureHierarchy() {
        view.backgroundColor = UIColor.dw_secondaryBackground()

        tableView = UITableView(frame: .zero, style: .insetGrouped)
        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.preservesSuperviewLayoutMargins = true
        tableView.registerNib(for: TxDetailHeaderCell.self)
        tableView.registerNib(for: TxDetailTaxCategoryCell.self)
        tableView.registerNib(for: TxDetailInfoCell.self)
        tableView.registerNib(for: TxDetailActionCell.self)
        tableView.registerClass(for: TxDetailContactCell.self)
        tableView.backgroundColor = UIColor.dw_secondaryBackground()
        tableView.delegate = self

        view.addSubview(tableView)
    }

    internal func configureLayout() {
        NSLayoutConstraint.activate([
            tableView.topAnchor.constraint(equalTo: view.topAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        configureHierarchy()
        configureLayout()
    }
}

// MARK: UITableViewDelegate

extension BaseTxDetailsViewController: UITableViewDelegate {
    @objc
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        // NOP
    }

    public func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        nil
    }

    public func tableView(_ tableView: UITableView, viewForFooterInSection section: Int) -> UIView? {
        nil
    }

    public func tableView(_ tableView: UITableView, heightForFooterInSection section: Int) -> CGFloat {
        7
    }

    public func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        8
    }
}

// MARK: - TXDetailViewController

@objc(DWTxDetailViewController)
class TXDetailViewController: BaseTxDetailsViewController, NavigationBarDisplayable {
    var isNavigationBarHidden: Bool { true }
    @objc var model: TxDetailModel!

    var dataSource: UITableViewDiffableDataSource<Section, Item>! = nil
    var currentSnapshot: NSDiffableDataSourceSnapshot<Section, Item>! = nil
    /// Single-flight guard for the stuck-lock retry action.
    private var isRetryingAssetLock = false
    private var inFlightLocksObservation: AnyCancellable?
    private var accountingObservation: AnyCancellable?
    /// What `viewDidLoad` subscribes to for rebuilding the recovery rows;
    /// tests replace it before the view loads.
    var recoveryInputs: AnyPublisher<TxDetailModel.RecoveryInput, Never> = TxDetailModel.recoveryInputChanges()

    /// Handles VoiceOver's escape gesture when set. Escape travels up the UIKit responder
    /// chain, so a SwiftUI host cannot answer it with `.accessibilityAction(.escape)`.
    /// An escape that rises from a controller this one presented is left to the default
    /// handling, so it closes that controller and not this screen. Returns whether it acted;
    /// when it did not, the default handling runs.
    var onAccessibilityEscape: (() -> Bool)?

    override func accessibilityPerformEscape() -> Bool {
        guard let onAccessibilityEscape, presentedViewController == nil, onAccessibilityEscape() else {
            return super.accessibilityPerformEscape()
        }
        return true
    }

    enum Section: CaseIterable {
        case header
        case info
        case taxCategory
        case recovery
        case rawTransaction
        case explorer
        case swapExplorer
    }

    enum Item: Hashable {
        case header
        case receivedAt([DWTitleDetailItem])
        case sentFrom([DWTitleDetailItem])
        case sentTo([DWTitleDetailItem])
        case movedFrom([DWTitleDetailItem])
        case movedTo([DWTitleDetailItem])
        case contact(String, TxDetailModel.ContactParty)
        case networkFee(DWTitleDetailItem)
        case date(DWTitleDetailItem)
        case taxCategory(DWTitleDetailItem)
        case shieldedInfo(DWTitleDetailItem)
        case rebroadcast(String)
        case removeUnconfirmed
        case viewTransaction
        case copyRawTransaction
        case explorer
        case swapExplorer(String)

        /// Per-case identity strings — the diffable-identifier content. The
        /// leading case tag keeps two different cases with identical (notably
        /// empty) payloads distinct: `.sentFrom([])` and `.sentTo([])` used to
        /// hash to the same value, which is a duplicate-identifier crash once
        /// both land in one snapshot.
        private var identity: [String] {
            switch self {
            case .header: return ["Header"]
            case .receivedAt(let items): return ["ReceivedAt"] + Self.identity(of: items)
            case .sentFrom(let items): return ["SentFrom"] + Self.identity(of: items)
            case .sentTo(let items): return ["SentTo"] + Self.identity(of: items)
            case .movedFrom(let items): return ["MovedFrom"] + Self.identity(of: items)
            case .movedTo(let items): return ["MovedTo"] + Self.identity(of: items)
            case .contact(let title, let party): return ["Contact", title, party.name, party.secondaryName ?? "", party.avatarURL ?? ""]
            case .networkFee(let item): return ["NetworkFee"] + Self.identity(of: [item])
            case .date(let item): return ["Date"] + Self.identity(of: [item])
            case .taxCategory(let item): return ["TaxCategory"] + Self.identity(of: [item])
            case .shieldedInfo(let item): return ["ShieldedInfo"] + Self.identity(of: [item])
            case .rebroadcast(let title): return ["Rebroadcast", title]
            case .removeUnconfirmed: return ["RemoveUnconfirmed"]
            case .viewTransaction: return ["ViewTransaction"]
            case .copyRawTransaction: return ["CopyRawTransaction"]
            case .explorer: return ["Explorer"]
            case .swapExplorer(let title): return ["SwapExplorer", title]
            }
        }

        private static func identity(of items: [DWTitleDetailItem]) -> [String] {
            items.flatMap { [$0.title ?? "", $0.plainDetail ?? $0.attributedDetail?.string ?? ""] }
        }

        static func == (lhs: Item, rhs: Item) -> Bool {
            lhs.identity == rhs.identity
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(identity)
        }
    }

    /// The contact whose profile a host already sits on, and how to go back
    /// to it: that contact's row goes back instead of stacking a second
    /// profile on top.
    struct ContactReturn {
        let identityId: Data
        let goBack: () -> Void
    }

    var contactReturn: ContactReturn?

    @objc
    init(model: TxDetailModel) {
        self.model = model

        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    /// The close circle, when this screen opens as the root of a modal
    /// navigation stack. Embedded (a SwiftUI sheet, a snapshot) it has none.
    internal var showsNavigationBar: Bool {
        navigationController?.viewControllers.first === self
    }

    override func configureHierarchy() {
        super.configureHierarchy()

        if showsNavigationBar {
            installNavigationBar(NavigationBarModel(trailing: .init(element: .close) { [weak self] in
                self?.closeAction()
            }))
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        assert(model != nil, "Model must be initiated at this moment")

        configureDataSource()
        reloadDataSource()

        // Dash DEX swap legs get an extra "View NEAR/Maya Explorer" action; the order lookup
        // is async (DAO reads), so resolve then rebuild the rows when it lands.
        model.resolveSwapExplorerLink { [weak self] in
            self?.reloadDataSource()
        }

        // A received transaction whose fee this wallet can't derive asks the
        // block explorer for it; the row reads "Paid by sender" until (and
        // unless) an answer lands.
        model.resolveExplorerFee { [weak self] in
            self?.reloadDataSource()
        }

        // The rows are rebuilt on the next main-queue turn after a recovery
        // input changes.
        inFlightLocksObservation = recoveryInputs
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.reloadDataSource()
            }

        // A swap order shown before its Dash transaction exists changes status while the
        // screen is up.
        model.observeSwapOrderPlaceholder { [weak self] in
            self?.reloadDataSource()
        }

        if model.transaction.sdkNetAmount == nil {
            let txid = model.transaction.txHashData
            accountingObservation = NotificationCenter.default.publisher(for: .NSManagedObjectContextDidSave)
                .filter { TransactionObserver.saveTouchesAccounting($0) }
                .map { _ in txid }
                .prepend(txid) // The save may have preceded presentation of this snapshot.
                .receive(on: DispatchQueue.main)
                .sink { [weak self] id in
                    guard let self,
                          let refreshed = SwiftDashSDKWalletSource.fetch(txid: id),
                          self.model.applyAccounting(refreshed) else { return }
                    self.accountingObservation = nil
                    self.reloadDataSource()
                    self.model.resolveExplorerFee { [weak self] in self?.reloadDataSource() }
                }
        }
    }
}

extension TXDetailViewController {
    private func viewInBlockExplorer() {
        let swiftUIView = DashUIKit.BottomSheet(
            title: String(localized: "Select block explorer",
                comment: "Transaction details › View in Block Explorer: title of the sheet where the user picks which block explorer website to open."),
            showBackButton: Binding<Bool>.constant(false)
        ) {
            BlockExplorerSelectionView { [weak self] explorer in
                guard let self = self else { return }
                
                self.dismiss(animated: true) {
                    guard let explorerURL = self.model.getExplorerURL(explorer: explorer) else {
                        return
                    }
                    
                    let vc = SFSafariViewController.dw_controller(with: explorerURL)
                    vc.modalPresentationStyle = .overFullScreen
                    vc.modalPresentationCapturesStatusBarAppearance = true
                    self.present(vc, animated: true)
                }
            }
        }
        
        let hostingController = UIHostingController(rootView: swiftUIView)
        hostingController.setDetent(240)
        present(hostingController, animated: true, completion: nil)
    }

    /// Opens the Dash DEX (NEAR/Maya) explorer for a swap transaction in an in-app browser.
    private func openSwapExplorer() {
        guard let link = model.swapExplorerLink else { return }
        let vc = SFSafariViewController.dw_controller(with: link.url)
        vc.modalPresentationStyle = .overFullScreen
        vc.modalPresentationCapturesStatusBarAppearance = true
        present(vc, animated: true)
    }

    /// Full consensus-field inspector for this transaction's stored raw bytes.
    private func viewRawTransaction() {
        let sheet = DashUIKit.BottomSheet(
            title: String(localized: "Transaction",
                comment: "Transaction details › raw transaction sheet: sheet title; the sheet lists every field of the stored transaction. A noun."),
            showBackButton: Binding<Bool>.constant(false)
        ) {
            RawTransactionView(txidWire: self.model.transaction.txHashData)
        }
        let hostingController = UIHostingController(rootView: sheet)
        present(hostingController, animated: true)
    }

    /// Retry the stuck asset-lock transfer on its EXISTING outpoint —
    /// `AssetLockRecoveryService` drives the SDK resume path
    /// (rebroadcast if needed, IS/CL wait, Platform submit). The await
    /// spans the whole recovery, so the HUD honestly covers a
    /// several-minute worst case rather than claiming early success.
    private func retryStuckAssetLock() {
        guard !isRetryingAssetLock else { return }
        // `currentRetry`, not `stuckAssetLockRetry`: a tap on a row built
        // just before a removal began must not retry during its reload.
        guard let retry = model.currentRetry else {
            // The row was built before a transfer started consuming this
            // lock: say so and drop the row rather than ignore the tap.
            if model.isAssetLockRetryInFlight {
                presentDashUIKitToast(
                    style: .info,
                    message: ShieldedTransferCoordinator.CoordinatorError.assetLockInFlight.errorDescription ?? "")
                reloadDataSource()
            } else if ShieldedAssetLocksInFlight.shared.isRemovalInProgress {
                presentDashUIKitToast(style: .info, message: ShieldedAssetLocksInFlight.walletReloadingMessage)
                reloadDataSource()
            }
            return
        }
        isRetryingAssetLock = true
        let txidWire = model.transaction.txHashData
        view.dw_showProgressHUD(withMessage: String(localized: "Retrying transfer…", comment: "Transaction details: progress message while a stuck balance transfer is retried."))
        // The HUD covers the screen; keep the Close circle tappable above it.
        bringNavigationBarToFront()
        Task { [weak self] in
            // The outcome is decided here and rendered only after the
            // spinner is down. Ordering, not a workaround: the retry can run
            // for minutes, and a toast raised underneath a modal spinner would
            // spend that time invisible and expire before the user could read
            // it. Collect the result, drop the HUD, then show it.
            var toast: (message: String, style: ToastStyle)?
            var failure: Error?
            do {
                let outcome = try await AssetLockRecoveryService().retry(
                    fundingTypeRaw: retry.fundingTypeRaw,
                    txidWire: txidWire,
                    vout: retry.vout)
                AssetLockRetryLog.logOutcome(
                    "outcome=\(outcome)",
                    event: "single",
                    txidWire: txidWire,
                    vout: retry.vout,
                    fundingTypeRaw: retry.fundingTypeRaw,
                    statusBeforeRaw: retry.statusRaw)
                self?.model.recordRecoveryOutcome(outcome)
                switch outcome {
                case .completed:
                    toast = (String(localized: "Transfer completed", comment: "Transaction details: message after a stuck balance transfer was retried and completed."), .success)
                case .addedToOwnShielded:
                    // Finished, but to the wallet's own Shielded address: the
                    // lock had no recorded recipient, so this screen cannot
                    // say the transfer it was built for completed.
                    toast = (String(
                        localized: "Funds added to your Shielded balance",
                        comment: "A transfer whose recipient was not on record was finished to the wallet's own Shielded balance"), .info)
                case .completionUnconfirmed:
                    // Platform said the outpoint is already spent, but that
                    // report is not quorum-authenticated. Say only what was
                    // reported, so the wallet never claims a completion it
                    // did not witness. The row keeps its retry on purpose:
                    // each tap is an explicit, authorized recheck of this
                    // same outpoint.
                    toast = (String(localized: "Already spent — nothing to transfer", comment: "Asset-lock retry found the lock already consumed"), .info)
                case .submittedAwaitingSync:
                    // Accepted, result not readable yet. Re-submitting risks a
                    // double-spend, so say what is true and point at the sync
                    // rather than inviting another tap.
                    toast = (String(localized: "Submitted — waiting for the network to confirm", comment: "Asset-lock retry submitted but its result could not be read back"), .info)
                }
            } catch DWIdentityAuthorizer.AuthError.cancelled {
                // Backing out of the PIN prompt is not an error state.
                AssetLockRetryLog.logOutcome(
                    "outcome=cancelled",
                    event: "single",
                    txidWire: txidWire,
                    vout: retry.vout,
                    fundingTypeRaw: retry.fundingTypeRaw,
                    statusBeforeRaw: retry.statusRaw)
            } catch AssetLockRecoveryService.RecoveryError.inProgress(let message) {
                // Refused because another attempt is consuming the lock or a
                // removal is reloading the wallet: nothing failed.
                // The coordinator logged the refusal.
                toast = (message, .info)
            } catch {
                failure = error
                // The alert shows only the text; the log keeps the typed case.
                // The failure store is written where the network call threw,
                // not here, so a refusal cannot overwrite the stored reason.
                AssetLockRetryLog.logFailure(
                    error,
                    event: "single",
                    txidWire: txidWire,
                    vout: retry.vout,
                    fundingTypeRaw: retry.fundingTypeRaw,
                    statusBeforeRaw: retry.statusRaw)
            }

            guard let self else { return }
            self.isRetryingAssetLock = false
            self.view.dw_hideProgressHUD()
            if let toast {
                self.presentDashUIKitToast(style: toast.style, message: toast.message)
            }
            if let failure {
                self.presentRetryFailure(failure)
            }
            // Re-derive the rows either way — even a failed retry can
            // have advanced the lock (e.g. broadcast landed, Platform
            // submit didn't), and the status row should say so.
            self.reloadDataSource()
        }
    }

    private func presentRetryFailure(_ error: Error) {
        let alert = UIAlertController(
            title: String(localized: "Couldn't complete the transfer",
                comment: "Transaction details: alert title when retrying a stuck balance transfer failed; the reason follows as the message."),
            message: error.localizedDescription,
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."), style: .cancel))
        present(alert, animated: true)
    }

    /// Spell out exactly what removal does before anything is touched:
    /// a block-explorer check first, local-only deletion, and the
    /// rescan safety net that restores the transaction if the explorer
    /// was wrong.
    private func confirmRemoveUnconfirmed() {
        let alert = UIAlertController(
            title: String(localized: "Remove this transaction?", comment: "Remove never-accepted transaction: confirmation title"),
            message: String(localized: "The wallet first checks a block explorer. A transaction known to the network — whether it is waiting in the mempool or already included in a block — is never removed. If the transaction isn't found, it is deleted from this wallet on this device, and the coins it was trying to spend become available again. The wallet then rescans recent blocks as a safety check. Nothing is sent to the network.", comment: "Remove never-accepted transaction: confirmation body"),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(
            title: String(localized: "Remove Transaction", comment: "Remove never-accepted transaction: destructive confirm button"),
            style: .destructive) { [weak self] _ in
                self?.performRemoveUnconfirmed()
            })
        alert.addAction(UIAlertAction(title: String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), style: .cancel))
        present(alert, animated: true)
    }

    private func performRemoveUnconfirmed() {
        guard !isRetryingAssetLock else { return }
        isRetryingAssetLock = true
        let txidWire = model.transaction.txHashData
        view.dw_showProgressHUD(withMessage: String(localized: "Removing transaction…",
            comment: "Transaction details: progress message while a transaction the network never accepted is removed from the wallet."))
        // The HUD covers the screen; keep the Close circle tappable above it.
        bringNavigationBarToFront()
        Task { [weak self] in
            defer {
                self?.isRetryingAssetLock = false
                self?.view.dw_hideProgressHUD()
            }
            do {
                let outcome = try await UnconfirmedTransactionRemover().remove(txidWire: txidWire)
                switch outcome {
                case .rescanArmed:
                    self?.view.dw_showInfoHUD(withText: String(localized: "Transaction removed",
                        comment: "Transaction details: message after a transaction the network never accepted was removed from the wallet."))
                    // The row this sheet describes no longer exists.
                    self?.closeAction()
                case .rescanUnavailable:
                    // Never claim the rescan safety net ran when it didn't.
                    self?.view.dw_showInfoHUD(withText: String(localized: "Transaction removed — rescan couldn't start, run Rescan Filters in Core Sync Status", comment: "Remove never-accepted transaction: removed but the recovery rescan did not arm"))
                    self?.closeAction()
                case .runtimeStopped:
                    // A HUD would not survive this: it is added to this
                    // controller's own view, which `closeAction` tears down.
                    // The stopped wallet needs an acknowledged alert that
                    // dismisses the sheet only once the user has read it —
                    // and it must name BOTH steps, because restarting the
                    // runtime does not replay this removal's rescan.
                    self?.presentRemovalLeftWalletStopped()
                }
            } catch UnconfirmedTransactionRemover.RemovalError.transactionOnChain {
                self?.presentRemovalRefused()
            } catch UnconfirmedTransactionRemover.RemovalError.removalInProgress {
                // Another removal is reloading the wallet: nothing failed.
                self?.presentDashUIKitToast(style: .info, message: ShieldedAssetLocksInFlight.walletReloadingMessage)
                self?.reloadDataSource()
            } catch {
                let alert = UIAlertController(
                    title: String(localized: "Couldn't remove the transaction", comment: "Remove never-accepted transaction: failure title"),
                    message: error.localizedDescription,
                    preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."), style: .cancel))
                self?.present(alert, animated: true)
            }
        }
    }

    /// The rows are deleted, but reloading the runtime left the wallet
    /// stopped (Core SPV is torn down when the Platform side fails to come
    /// back). Both recovery steps are spelled out: restarting the runtime
    /// does NOT replay the rescan this removal skipped, so the transaction's
    /// on-chain safety check still has to be run by hand afterwards. The
    /// sheet is dismissed only after the user acknowledges.
    private func presentRemovalLeftWalletStopped() {
        let alert = UIAlertController(
            title: String(localized: "Transaction removed, but the wallet stopped", comment: "Remove never-accepted transaction: removed but the runtime reload left the wallet stopped"),
            message: String(localized: "The transaction was deleted from this device. Reloading the wallet didn't finish, so the wallet is stopped and the rescan that double-checks the blockchain never ran.\n\nRestart the wallet — reopen the app, or tap Sync Now in Sync Info — and then run Rescan Filters in Core Sync Status. Restarting alone does not repeat the rescan.", comment: "Remove never-accepted transaction: both recovery steps after a failed runtime reload"),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "OK",
            comment: "Button that closes an alert or message after the user has read it."), style: .cancel) { [weak self] _ in
            // The row this sheet describes no longer exists.
            self?.closeAction()
        })
        present(alert, animated: true)
    }

    /// The explorer knows the transaction, either from the mempool or a
    /// block. Removal is refused until the local wallet catches up.
    private func presentRemovalRefused() {
        let alert = UIAlertController(
            title: String(localized: "Transaction is known to the network", comment: "Remove never-accepted transaction: refused because the explorer found it"),
            message: String(localized: "A block explorer reports that this transaction is known to the Dash network. It may still be waiting in the mempool or may already be included in a block, so it wasn't removed. The wallet will update its confirmation automatically once it is included in a synchronized block.", comment: "Remove never-accepted transaction: refusal body"),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."), style: .cancel))
        present(alert, animated: true)
        reloadDataSource()
    }

    /// Opens the counterparty's contact profile. The contact is resolved
    /// from the contacts service's live snapshot; a payment whose contact is
    /// no longer in it says so rather than silently doing nothing.
    private func openContactProfile(_ party: TxDetailModel.ContactParty) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let contact = SwiftDashSDKContactsService.shared.contactItem(for: party.identityId) else {
                self.view.dw_showInfoHUD(withText: String(localized: "Contact is no longer available",
                                                                     comment: "Transaction details: message when the DashPay contact of a payment is gone."))
                return
            }
            self.present(UIHostingController(rootView: ContactProfileSheet(contact: contact)), animated: true)
        }
    }

    /// Copies the serialized transaction hex. A missing row (bytes not
    /// stored on this device) reports itself rather than copying nothing.
    private func copyRawTransaction() {
        if let hex = RawTransactionInspector.rawHex(txidWire: model.transaction.txHashData) {
            UIPasteboard.general.string = hex
            view.dw_showInfoHUD(withText: String(localized: "Copied", comment: "Shown after something is copied to the clipboard. A past participle: it has been copied."))
        } else {
            view.dw_showInfoHUD(withText: String(localized: "Raw transaction unavailable",
                comment: "Transaction details: message when the raw data of the transaction is not stored on this device, so nothing was copied."))
        }
    }
}

extension TXDetailViewController {

    func configureDataSource() {
        dataSource = UITableViewDiffableDataSource
        <Section, Item>(tableView: tableView) { [weak self]
            (tableView: UITableView, indexPath: IndexPath, item: Item) -> UITableViewCell? in

                guard let wSelf = self else { return UITableViewCell() }

                let section = wSelf.currentSnapshot.sectionIdentifiers[indexPath.section]

                switch section {
                case .header:
                    let cell = tableView.dequeueReusableCell(withIdentifier: TxDetailHeaderCell.reuseIdentifier,
                                                             for: indexPath) as! TxDetailHeaderCell
                    cell.updateView(with: wSelf.model)
                    cell.selectionStyle = .none
                    cell.backgroundColor = .clear
                    cell.backgroundView?.backgroundColor = .clear

                    return cell
                case .info:
                    if case .contact(let title, let party) = item {
                        let cell = tableView.dequeueReusableCell(type: TxDetailContactCell.self, for: indexPath)
                        cell.update(title: title, contact: party)
                        cell.separatorInset = .init(top: 0, left: 2000, bottom: 0, right: 0)
                        return cell
                    }
                    let cell = tableView.dequeueReusableCell(withIdentifier: TxDetailInfoCell.reuseIdentifier,
                                                             for: indexPath) as! TxDetailInfoCell
                    cell.update(with: item)
                    cell.selectionStyle = .none
                    cell.separatorInset = .init(top: 0, left: 2000, bottom: 0, right: 0)
                    return cell
                case .taxCategory:
                    let cell = tableView.dequeueReusableCell(withIdentifier: TxDetailTaxCategoryCell.reuseIdentifier,
                                                             for: indexPath) as! TxDetailTaxCategoryCell
                    cell.update(with: item)
                    return cell

                case .recovery:
                    let cell = tableView.dequeueReusableCell(withIdentifier: TxDetailActionCell.reuseIdentifier,
                                                             for: indexPath) as! TxDetailActionCell
                    if case .rebroadcast(let title) = item {
                        cell.titleLabel.text = title
                        cell.titleLabel.textColor = .dw_label()
                    } else if item == .removeUnconfirmed {
                        cell.titleLabel.text = String(localized: "Remove if Not on Network", comment: "Delete a never-accepted transaction from local wallet state")
                        cell.titleLabel.textColor = .systemRed
                    }
                    return cell

                case .rawTransaction:
                    let cell = tableView.dequeueReusableCell(withIdentifier: TxDetailActionCell.reuseIdentifier,
                                                             for: indexPath) as! TxDetailActionCell
                    cell.titleLabel.text = item == .copyRawTransaction
                        ? String(localized: "Copy Raw Transaction",
                            comment: "Transaction details: button, a verb: copies the transaction's raw data (as hexadecimal text) to the clipboard.")
                        : String(localized: "View Transaction", comment: "Transaction details: button, a verb: opens the screen with the transaction's raw data and fields.")
                    return cell

                case .explorer:
                    let cell = tableView.dequeueReusableCell(withIdentifier: TxDetailActionCell.reuseIdentifier,
                                                             for: indexPath) as! TxDetailActionCell
                    cell.titleLabel.text = String(localized: "View in Block Explorer",
                        comment: "Transaction details: button, a verb: opens the transaction on a block explorer website.")
                    return cell

                case .swapExplorer:
                    let cell = tableView.dequeueReusableCell(withIdentifier: TxDetailActionCell.reuseIdentifier,
                                                             for: indexPath) as! TxDetailActionCell
                    if case .swapExplorer(let title) = item {
                        cell.titleLabel.text = title
                    }
                    return cell
                }
        }
    }

    func reloadDataSource() {
        let detailFont = UIFont.preferredFont(forTextStyle: .caption1)
        let date = model.date
        let taxCategory = model.taxCategory

        // A swap order shown before its Dash transaction exists has nothing to categorise for
        // tax, no raw transaction to inspect and nothing to look up on a block explorer, so
        // those sections are left out.
        let hasTransaction = model.swapOrderPlaceholder == nil

        currentSnapshot = NSDiffableDataSourceSnapshot<Section, Item>()
        currentSnapshot.appendSections(hasTransaction
            ? [.header, .info, .taxCategory, .rawTransaction, .explorer]
            : [.header, .info])
        currentSnapshot.appendItems([.header], toSection: .header)
        if dataSource.snapshot().indexOfItem(.header) != nil {
            // Header identity stays fixed across both accounting and order updates.
            currentSnapshot.reconfigureItems([.header])
        }

        // Shielded transfers lead with their balance route + lock status.
        for item in model.shieldedInfo() {
            currentSnapshot.appendItems([.shieldedInfo(item)], toSection: .info)
        }

        // A DashPay payment's counterparty is a contact row rather than an
        // address group, appended in the slot that group would have occupied
        // (see `TxDetailModel.hasSourceUser` / `hasDestinationUser`), so the
        // section still reads source-then-destination.
        let appendContact: () -> Void = { [weak self] in
            guard let self, let party = self.model.contactParty else { return }
            self.currentSnapshot.appendItems([.contact(self.model.contactRowTitle, party)], toSection: .info)
        }

        // Empty address groups are skipped: SDK rows often carry no linked
        // input addresses and a sent row's external outputs may be unknown —
        // an empty .sentFrom/.sentTo would render a blank cell.
        switch model.direction {
        case .moved:
            let fee: DWTitleDetailItem = model.fee(with: detailFont, tintColor: UIColor.label)
            let movedFrom = model.inputAddresses(with: detailFont)
            if !movedFrom.isEmpty {
                currentSnapshot.appendItems([.movedFrom(movedFrom)], toSection: .info)
            }
            let movedTo = model.outputAddresses(with: detailFont)
            if !movedTo.isEmpty {
                currentSnapshot.appendItems([.movedTo(movedTo)], toSection: .info)
            }
            currentSnapshot.appendItems([.networkFee(fee)], toSection: .info)
        case .sent:
            let fee: DWTitleDetailItem = model.fee(with: detailFont, tintColor: UIColor.label)
            let sentFrom = model.inputAddresses(with: detailFont)
            if !sentFrom.isEmpty {
                currentSnapshot.appendItems([.sentFrom(sentFrom)], toSection: .info)
            }
            let sentTo = model.outputAddresses(with: detailFont)
            if !sentTo.isEmpty {
                currentSnapshot.appendItems([.sentTo(sentTo)], toSection: .info)
            }
            appendContact()
            currentSnapshot.appendItems([.networkFee(fee)], toSection: .info)
        case .received:
            appendContact()
            let receivedAt = model.outputAddresses(with: detailFont)
            if !receivedAt.isEmpty {
                currentSnapshot.appendItems([.receivedAt(receivedAt)], toSection: .info)
            }
            // Incoming rows carry the fee row too — it reads "Paid by sender"
            // unless a real fee was recorded for this transaction.
            currentSnapshot.appendItems([.networkFee(model.fee(with: detailFont, tintColor: UIColor.label))],
                                        toSection: .info)
        case .notAccountFunds:
            break
        }

        currentSnapshot.appendItems([.date(date)], toSection: .info)
        if hasTransaction {
            currentSnapshot.appendItems([.taxCategory(taxCategory)], toSection: .taxCategory)
        }
        // A funding asset lock parked mid-transfer gets a retry action, and
        // the removal action applies to some stuck transactions (see
        // `TxDetailModel.offersUnconfirmedRemoval`). The section is inserted
        // (not pre-appended) so the empty state adds no phantom section
        // spacing. A Buy swap placeholder has no tax category section to
        // insert it after, and nothing to recover.
        let actions = hasTransaction ? model.recoveryActions : (retry: nil, offersRemoval: false)
        var recovery: [Item] = actions.retry.map { [.rebroadcast($0.actionTitle)] } ?? []
        if actions.offersRemoval {
            recovery.append(.removeUnconfirmed)
        }
        if !recovery.isEmpty {
            currentSnapshot.insertSections([.recovery], afterSection: .taxCategory)
            currentSnapshot.appendItems(recovery, toSection: .recovery)
        }
        if hasTransaction {
            currentSnapshot.appendItems([.viewTransaction, .copyRawTransaction], toSection: .rawTransaction)
            currentSnapshot.appendItems([.explorer], toSection: .explorer)
        }
        if let swapLink = model.swapExplorerLink {
            currentSnapshot.appendSections([.swapExplorer])
            currentSnapshot.appendItems([.swapExplorer(swapLink.title)], toSection: .swapExplorer)
        }
        dataSource.apply(currentSnapshot, animatingDifferences: false)
        dataSource.defaultRowAnimation = .none
    }
}

// MARK: UITableViewDelegate

extension TXDetailViewController {
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)

        let section = currentSnapshot.sectionIdentifiers[indexPath.section]

        switch section {
        case .info:
            if case .contact(_, let party)? = dataSource.itemIdentifier(for: indexPath) {
                if let contactReturn, contactReturn.identityId == party.identityId {
                    contactReturn.goBack()
                } else {
                    openContactProfile(party)
                }
            }
        case .taxCategory:
            model.toggleTaxCategoryOnCurrentTransaction()
            reloadDataSource()
            break
        case .recovery:
            if dataSource.itemIdentifier(for: indexPath) == .removeUnconfirmed {
                confirmRemoveUnconfirmed()
            } else {
                retryStuckAssetLock()
            }
        case .rawTransaction:
            if let item = dataSource.itemIdentifier(for: indexPath) {
                switch item {
                case .viewTransaction: viewRawTransaction()
                case .copyRawTransaction: copyRawTransaction()
                default: break
                }
            }
        case .explorer:
            viewInBlockExplorer()
        case .swapExplorer:
            openSwapExplorer()
        default:
            break
        }
    }

}

// MARK: - SuccessTxDetailViewControllerDelegate

@objc
protocol SuccessTxDetailViewControllerDelegate: AnyObject {
    func txDetailViewControllerDidFinish(controller: SuccessTxDetailViewController)
}

// MARK: - SuccessTxDetailViewController

@objc
class SuccessTxDetailViewController: TXDetailViewController {
    /// Closes with its own button at the bottom.
    override var showsNavigationBar: Bool { false }

    @objc weak var delegate: SuccessTxDetailViewControllerDelegate?

    internal var closeButton: ActionButton!

    override func closeAction() {
        // Close and VoiceOver's escape both land here: the send flow finishes once.
        guard !isBeingDismissed else { return }
        dismiss(animated: true) { [weak self] in
            if let wSelf = self {
                wSelf.delegate?.txDetailViewControllerDidFinish(controller: wSelf)
            }
        }
    }

    /// Presented with only Close as the way out (`modalInPresentation`):
    /// VoiceOver's escape closes it the same way, so the send flow finishes
    /// and the sent payment leaves the form.
    override func accessibilityPerformEscape() -> Bool {
        guard presentedViewController == nil else { return super.accessibilityPerformEscape() }
        closeAction()
        return true
    }

    override func configureHierarchy() {
        super.configureHierarchy()

        closeButton = ActionButton()
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.setTitle(String(localized: "Close", comment: "Transaction details: button, a verb: closes the transaction details screen."), for: .normal)
        closeButton.addTarget(self, action: #selector(closeAction), for: .touchUpInside)
        view.addSubview(closeButton)
    }

    override func configureLayout() {
        let marginsGuide = view.layoutMarginsGuide

        NSLayoutConstraint.activate([
            closeButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -15),
            closeButton.leadingAnchor.constraint(equalTo: marginsGuide.leadingAnchor),
            closeButton.trailingAnchor.constraint(equalTo: marginsGuide.trailingAnchor),
            closeButton.heightAnchor.constraint(equalToConstant: 46),

            tableView.topAnchor.constraint(equalTo: view.topAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: closeButton.topAnchor, constant: -10),
        ])
    }
}

// MARK: - SwiftUI wrapper
struct TXDetailVCWrapper: UIViewControllerRepresentable {
    @Environment(\.presentationMode) private var presentationMode
    
    private let makeModel: () -> TxDetailModel
    @Binding var navigateBack: Bool
    var onDismissed: (() -> Void)? = nil
    /// VoiceOver's escape gesture on the detail, returning whether it acted; `nil` or
    /// `false` leaves the gesture to the default handling.
    var onAccessibilityEscape: (() -> Bool)? = nil
    
    /// See `TXDetailViewController.contactReturn`.
    var contactReturn: TXDetailViewController.ContactReturn? = nil

    init(tx: Transaction,
         navigateBack: Binding<Bool>,
         onDismissed: (() -> Void)? = nil,
         contactReturn: TXDetailViewController.ContactReturn? = nil,
         onAccessibilityEscape: (() -> Bool)? = nil) {
        self.init(makeModel: { .init(transaction: tx) }, navigateBack: navigateBack,
                  onDismissed: onDismissed, contactReturn: contactReturn,
                  onAccessibilityEscape: onAccessibilityEscape)
    }

    init(model: TxDetailModel,
         navigateBack: Binding<Bool>,
         onDismissed: (() -> Void)? = nil,
         contactReturn: TXDetailViewController.ContactReturn? = nil) {
        self.init(makeModel: { model }, navigateBack: navigateBack,
                  onDismissed: onDismissed, contactReturn: contactReturn, onAccessibilityEscape: nil)
    }

    init(swapOrder: BuySwapOrderItem, navigateBack: Binding<Bool>) {
        self.init(makeModel: { .init(swapOrder: swapOrder) }, navigateBack: navigateBack,
                  onDismissed: nil, contactReturn: nil, onAccessibilityEscape: nil)
    }

    private init(makeModel: @escaping () -> TxDetailModel,
                 navigateBack: Binding<Bool>,
                 onDismissed: (() -> Void)?,
                 contactReturn: TXDetailViewController.ContactReturn?,
                 onAccessibilityEscape: (() -> Bool)?) {
        self.makeModel = makeModel
        self._navigateBack = navigateBack
        self.onDismissed = onDismissed
        self.contactReturn = contactReturn
        self.onAccessibilityEscape = onAccessibilityEscape
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIViewController(context: Context) -> TXDetailViewController {
        let vc = TXDetailViewController(model: makeModel())
        vc.contactReturn = contactReturn
        vc.onAccessibilityEscape = onAccessibilityEscape
        return vc
    }

    func updateUIViewController(_ uiViewController: UIViewControllerType, context: Context) {
        uiViewController.contactReturn = contactReturn
        uiViewController.onAccessibilityEscape = onAccessibilityEscape
        if navigateBack {
            context.coordinator.dismissView()
            navigateBack = false
            onDismissed?()
        }
    }
    
    class Coordinator: NSObject {
        var parent: TXDetailVCWrapper
        
        init(_ parent: TXDetailVCWrapper) {
            self.parent = parent
        }
        
        func dismissView() {
            DispatchQueue.main.async {
                self.parent.presentationMode.wrappedValue.dismiss()
            }
        }
    }
}
