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

import MapKit
import UIKit
import Combine
import DashUIKit
import SwiftUI

private let logger = AppLogger(category: "poi-details-view-controller")

// MARK: - POIDetailsViewController

class POIDetailsViewController: UIViewController {
    internal var pointOfUse: ExplorePointOfUse
    internal let isShowAllHidden: Bool
    private let searchRadius: Double?
    private let searchCenterCoordinate: CLLocationCoordinate2D?
    internal let currentFilters: PointOfUseListFilters?
    private let hidesDistance: Bool

    @objc public var payWithDashHandler: (()->())?
    @objc var sellDashHandler: (()->())?
    @objc var onGiftCardPurchased: ((Data)->())?

    private var contentView: UIView!
    private var mapView: ExploreMapView!
    private weak var detailsSheetViewController: UIViewController?
    private var didPresentDetailsSheet = false
    /// Set once the provider session checks started; they start when the details are on screen, so their dialogs
    /// have a presenter.
    private var didStartSessionChecks = false
    /// The details' dialogs, shown one at a time once the details can present them.
    private let dialogQueue = DetailsDialogQueue()
    /// The sheets these details presented themselves (the details sheet, the sign-in choice).
    private let presentedByDetails = NSHashTable<UIViewController>.weakObjects()
    private var isDialogRetryScheduled = false
    private let defaultBottomSheetHeight: CGFloat = 450
    /// DashUIKit's bar, in place of the system one; content sits below it.
    private var navigationBarHost: UIViewController!
    /// The details screen's view model, held here so the controller presents its dialogs.
    private lazy var detailsViewModel = POIDetailsViewModel(
        merchant: pointOfUse, searchRadius: searchRadius ?? kDefaultRadius,
        searchCenterCoordinate: searchCenterCoordinate)
    private var cancellableBag = Set<AnyCancellable>()

    init(
        pointOfUse: ExplorePointOfUse,
        isShowAllHidden: Bool = true,
        searchRadius: Double? = nil,
        searchCenterCoordinate: CLLocationCoordinate2D? = nil,
        currentFilters: PointOfUseListFilters? = nil,
        hidesDistance: Bool = false
    ) {
        self.pointOfUse = pointOfUse
        self.isShowAllHidden = isShowAllHidden
        self.searchRadius = searchRadius
        self.searchCenterCoordinate = searchCenterCoordinate
        self.currentFilters = currentFilters
        self.hidesDistance = hidesDistance

        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        // Map inset is now handled by the bottom sheet
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = pointOfUse.name
        navigationBarHost = installExploreNavigationBar(
            title: pointOfUse.name,
            leading: .back,
            onBack: { [weak self] in self?.navigationController?.popViewController(animated: true) },
            onInfo: nil)
        configureHierarchy()
        observeDetailsViewModel()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        presentDetailsSheetIfNeeded()
        // With the details sheet up, the checks and the waiting dialogs start once its presentation finished; while
        // another pushed screen covers the details, they wait for the details to appear again.
        if detailsSheetViewController == nil, isTopOfNavigation { detailsAreOnScreen() }
    }

    private var isTopOfNavigation: Bool {
        navigationController.map { $0.topViewController === self } ?? true
    }

    private func detailsAreOnScreen() {
        startSessionChecksOnce()
        showNextDialog()
    }

    /// Refreshes the CTX token and checks the CardsRelay session, once per screen; a dialog either shows is presented
    /// from the details sheet when it is up.
    private func startSessionChecksOnce() {
        guard !didStartSessionChecks else { return }
        didStartSessionChecks = true
        refreshTokenAndMerchantInfo()
        Task { await detailsViewModel.checkCardsRelaySession() }
    }

    /// The controller a dialog or sheet of this screen is presented from and dismissed through: the top of what the
    /// details present (the details sheet, or a sheet over it); `nil` while a pushed screen covers the details or a
    /// presentation is still moving.
    private var dialogPresenter: UIViewController? {
        guard isTopOfNavigation, navigationController?.transitionCoordinator == nil else { return nil }
        return Self.topPresenter(from: detailsSheetViewController ?? self, ownPresentations: presentedByDetails)
    }

    /// The top of what `root` presents, walking only through `ownPresentations`: a sheet another screen presents over
    /// the details (Payments from Pay with Dash) covers them, and `nil` is answered. `nil` too when the top cannot
    /// present now.
    static func topPresenter(from root: UIViewController,
                             ownPresentations: NSHashTable<UIViewController>) -> UIViewController? {
        var top = root
        while let next = top.presentedViewController, ownPresentations.contains(next) { top = next }
        return top.canPresentModalDialog ? top : nil
    }

    /// Dismisses `sheet` from its presenter, so whatever the sheet presents (a dialog) goes with it, instead of
    /// UIKit dismissing only what the sheet presents and leaving the sheet up.
    static func dismissSheet(_ sheet: UIViewController, fallback: UIViewController, completion: @escaping () -> Void) {
        (sheet.presentingViewController ?? fallback).dismiss(animated: false, completion: completion)
    }

    private func requestDialog(_ dialog: DetailsDialog) {
        dialogQueue.request(dialog)
        showNextDialog()
    }

    /// Shows the next waiting dialog whose reason still holds, when none is up and the details can present it.
    /// A covering push waits for the details to appear again; a moving presentation is tried again shortly.
    private func showNextDialog() {
        guard dialogQueue.hasWaiting, !dialogQueue.isShowing else { return }
        guard let presenter = dialogPresenter else {
            if isTopOfNavigation, viewIfLoaded?.window != nil { scheduleDialogRetry() }
            return
        }
        guard let dialog = dialogQueue.next(stillHolds: { [weak self] in
            self?.detailsViewModel.dialogStillHolds($0) ?? false
        }) else {
            return
        }
        Task { [weak self, weak presenter, dialogQueue] in
            let answered = await Self.runTurn(of: dialog, from: presenter, queue: dialogQueue, show: Self.show)
            guard let self else { return }
            // Refused, or taken away with its presenter before the user answered: it waits for its next turn.
            if answered { showNextDialog() } else { scheduleDialogRetry() }
        }
    }

    private func scheduleDialogRetry() {
        guard !isDialogRetryScheduled else { return }
        isDialogRetryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.isDialogRetryScheduled = false
            self?.showNextDialog()
        }
    }

    /// Shows the queue's shown dialog and ends it there: marked answered at the user's tap, then done when the user
    /// answered it, else back to the head of the queue.
    static func runTurn(of dialog: DetailsDialog, from presenter: UIViewController?, queue: DetailsDialogQueue,
                        show: (DetailsDialog, UIViewController, @escaping () -> Void) async -> Bool) async -> Bool {
        let answered = await answer(of: dialog, from: presenter, show: show) { [weak queue] in
            queue?.shownWasAnswered()
        }
        queue.finish(answered: answered)
        return answered
    }

    /// One turn of a dialog: `false` without showing it when its presenter went away, else what `show` answers.
    /// `onAnswer` runs when the user answers, before the dialog is gone.
    static func answer(of dialog: DetailsDialog, from presenter: UIViewController?,
                       show: (DetailsDialog, UIViewController, @escaping () -> Void) async -> Bool,
                       onAnswer: @escaping () -> Void) async -> Bool {
        guard let presenter else { return false }
        return await show(dialog, presenter, onAnswer)
    }

    /// Returns once the dialog's view disappears: `true` when the user dismissed it, `false` when it could not be
    /// presented or its view disappeared without the user's answer. `onAnswer` runs at the user's Dismiss.
    static func show(_ dialog: DetailsDialog, from presenter: UIViewController,
                             onAnswer: @escaping () -> Void) async -> Bool {
        switch dialog {
        case .sessionExpired:
            let text = String(localized: """
                It looks like you haven't used DashSpend in a while. For security reasons, you've been logged out.

                Please sign in again to continue exploring where to spend your Dash.
                """, comment: "Explore › Where to Spend › Merchant details: message of the Your session expired dialog. DashSpend is a feature name.")
            return await presenter.showModalDialog(style: .warning,
                                                   icon: .system("exclamationmark.triangle.fill"),
                                                   heading: String(localized: "Your session expired",
                                                       comment: "DashSpend: error message or dialog title when the sign-in to the gift card provider is no longer valid."),
                                                   textBlock1: text,
                                                   positiveButtonText: String(localized: "Dismiss", comment: "Explore › Where to Spend › Merchant details: button of the gift card sign-in dialogs, a verb: close the dialog."),
                                                   onAnswer: onAnswer) != nil
        case .purchaseSessionEnded:
            let text = String(localized: """
                Your CardsRelay session ended before the purchase was finished. Nothing was sent. Please sign in again \
                to buy this card.
                """, comment: "DashSpend › Merchant details: dialog text when the CardsRelay sign-in ended before a purchase finished. Nothing was sent.")
            return await presenter.showModalDialog(style: .warning,
                                                   icon: .system("exclamationmark.triangle.fill"),
                                                   heading: String(localized: "Your session expired",
                                                                   comment: "DashSpend: error message or dialog title when the sign-in to the gift card provider is no longer valid."),
                                                   textBlock1: text,
                                                   positiveButtonText: String(localized: "Dismiss", comment: "Explore › Where to Spend › Merchant details: button of the gift card sign-in dialogs, a verb: close the dialog."),
                                                   onAnswer: onAnswer) != nil
        case .signOutProblem:
            return await presenter.presentModalDialog(onAnswer: onAnswer) {
                cardsRelaySignOutProblemDialog(answer: $0)
            } != nil
        case .connectionError:
            return await presenter.showModalDialog(
                style: .warning, icon: .system("exclamationmark.triangle.fill"),
                heading: String(localized: "Connection Error", comment: "Explore › Where to Spend › Merchant details: title of the dialog when the gift card provider sign-in could not be checked."),
                textBlock1: String(
                    localized: "Unable to verify your session. Please check your internet connection and try again.",
                    comment: "Explore › Where to Spend › Merchant details: message of the Connection Error dialog."),
                positiveButtonText: String(localized: "Dismiss", comment: "Explore › Where to Spend › Merchant details: button of the gift card sign-in dialogs, a verb: close the dialog."),
                onAnswer: onAnswer) != nil
        }
    }

}

extension POIDetailsViewController {
    @objc
    func payAction() {
        payWithDashHandler?()
    }

    @objc
    func callAction() {
        guard let phone = pointOfUse.phone else { return }
        guard let url = URL(string: "telprompt://\(phone)") else { return }

        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    @objc
    func websiteAction() {
        guard let website = pointOfUse.website, let url = URL(string: website) else { return }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    private func showMapIfNeeded() {
        guard pointOfUse.showMap else { return }

        mapView = ExploreMapView()
        mapView.show(merchants: [pointOfUse])
        mapView.centerRadius = 5
        mapView.initialCenterLocation = .init(latitude: pointOfUse.latitude!, longitude: pointOfUse.longitude!)
        mapView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(mapView)

        NSLayoutConstraint.activate([
            mapView.topAnchor.constraint(equalTo: navigationBarHost.view.bottomAnchor),
            mapView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            mapView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            mapView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
    }
    
    private func adjustMapCenterForBottomSheet() {
        guard let mapView = mapView, let location = mapView.initialCenterLocation else { return }

        let contentInsets = UIEdgeInsets(top: 0, left: 0, bottom: defaultBottomSheetHeight, right: 0)
        mapView.setContentInsets(contentInsets, animated: false)
        mapView.setCenter(location, animated: false)
    }

    private func prepareContentView() {
        contentView = UIView()
        contentView.translatesAutoresizingMaskIntoConstraints = false
        contentView.backgroundColor = .dw_secondaryBackground()

        guard !pointOfUse.showMap else { return }

        view.addSubview(contentView)

        NSLayoutConstraint.activate([
            contentView.topAnchor.constraint(equalTo: navigationBarHost.view.bottomAnchor),
            contentView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            contentView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            contentView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
    }

    /// "Show all locations" for this merchant. It carries every handler this
    /// screen got from its opener, so a payment or a gift card bought from a
    /// location it opens completes the same way as one bought here.
    func makeAllLocationsController(searchRadius: Double) -> AllMerchantLocationsViewController {
        let vc = AllMerchantLocationsViewController(
            pointOfUse: pointOfUse,
            searchRadius: searchRadius,
            searchCenterCoordinate: searchCenterCoordinate,
            currentFilters: currentFilters
        )
        vc.payWithDashHandler = payWithDashHandler
        vc.sellDashHandler = sellDashHandler
        vc.onGiftCardPurchased = onGiftCardPurchased
        return vc
    }

    private func makeDetailsView() -> POIDetailsView? {
        if case .unknown = pointOfUse.category { return nil }

        // The opener passes the list's current radius, or the infinite radius
        // from the merchant list's All tab.
        let effectiveRadius = searchRadius ?? kDefaultRadius

        var detailsView = POIDetailsView(merchant: pointOfUse, isShowAllHidden: isShowAllHidden, searchRadius: effectiveRadius, searchCenterCoordinate: searchCenterCoordinate, viewModel: detailsViewModel)
        detailsView.hidesDistance = hidesDistance
        detailsView.payWithDashHandler = { [weak self] in
            self?.performAfterDismissingDetailsSheetIfNeeded {
                self?.payWithDashHandler?()
            }
        }
        detailsView.sellDashHandler = { [weak self] in
            self?.performAfterDismissingDetailsSheetIfNeeded {
                self?.sellDashHandler?()
            }
        }
        detailsView.showAllLocationsActionBlock = { [weak self] in
            guard let wSelf = self else { return }

            // From the All tab `effectiveRadius` is infinite, so every location
            // of the merchant is shown; from Nearby it keeps the list's radius.
            wSelf.performAfterDismissingDetailsSheetIfNeeded {
                let vc = wSelf.makeAllLocationsController(searchRadius: effectiveRadius)
                wSelf.navigationController?.pushViewController(vc, animated: true)
            }
        }
        detailsView.buyGiftCardHandler = { [weak self] provider in
            Task {
                #if PIGGYCARDS_ENABLED
                // For PiggyCards, validate token before showing payment screen
                if provider == .piggyCards {
                    if await self?.tryRefreshPiggyCardsToken() == true {
                        await MainActor.run {
                            self?.showDashSpendPayScreen(provider: provider)
                        }
                    }
                    return
                }
                #endif

                // For CTX or when PiggyCards is disabled, show payment screen directly
                await MainActor.run {
                    self?.showDashSpendPayScreen(provider: provider)
                }
            }
        }
        detailsView.dashSpendAuthHandler = { [weak self] provider in
            self?.showDashSpendLoginInfo(provider: provider)
        }

        return detailsView
    }

    private func showDetailsView() {
        guard let detailsView = makeDetailsView() else { return }

        let hostingController = UIHostingController(rootView: detailsView)
        hostingController.view.backgroundColor = .dw_secondaryBackground()
        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        
        contentView.addSubview(hostingController.view)
        guard let hostingView = hostingController.view else { return }
    
        NSLayoutConstraint.activate([
            hostingView.topAnchor.constraint(equalTo: contentView.topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: contentView.safeAreaLayoutGuide.bottomAnchor),
            hostingView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
        ])
    }

    private func presentDetailsSheetIfNeeded() {
        guard pointOfUse.showMap, !didPresentDetailsSheet, presentedViewController == nil else { return }
        // Only while this really is the visible screen. The gift-card flow pops
        // back to here and pushes the amount screen in the same turn, and the
        // push runs first — `performAfterDismissingDetailsSheetIfNeeded` finds
        // no sheet to dismiss, so it calls straight through. `viewDidAppear`
        // then arrives after the push, and without this guard it would strand
        // the details sheet on top of the amount screen, where
        // `isModalInPresentation` leaves no way to swipe it away.
        if let navigationController, navigationController.topViewController !== self { return }
        guard let detailsView = makeDetailsView() else { return }

        let sheetViewController = UIHostingController(rootView: detailsView)
        sheetViewController.view.backgroundColor = .dw_secondaryBackground()
        sheetViewController.modalPresentationStyle = .pageSheet
        sheetViewController.isModalInPresentation = true

        if let sheet = sheetViewController.sheetPresentationController {
            // A small "collapsed" detent lets the user drop the sheet down to a peek
            // so they can see/interact with the map underneath (custom detent is iOS 16+).
            if #available(iOS 16.0, *) {
                let collapsed = UISheetPresentationController.Detent.custom(identifier: .init("collapsed")) { context in
                    max(120, context.maximumDetentValue * 0.12)
                }
                sheet.detents = [collapsed, .medium(), .large()]
            } else {
                sheet.detents = [.medium(), .large()]
            }
            sheet.selectedDetentIdentifier = .medium
            sheet.prefersGrabberVisible = true
            sheet.largestUndimmedDetentIdentifier = .large
            // Custom corner radius only on iOS 16.4..<26; iOS 26+ uses the system sheet corner styling.
            if #available(iOS 16.4, *) {
                if #unavailable(iOS 26.0) {
                    sheet.preferredCornerRadius = 20
                }
            }
            sheet.prefersScrollingExpandsWhenScrolledToEdge = true
        }

        detailsSheetViewController = sheetViewController
        didPresentDetailsSheet = true
        presentedByDetails.add(sheetViewController)
        present(sheetViewController, animated: true) { [weak self] in self?.detailsAreOnScreen() }
    }

    private func performAfterDismissingDetailsSheetIfNeeded(_ action: @escaping () -> Void) {
        guard pointOfUse.showMap, let sheetViewController = detailsSheetViewController else {
            action()
            return
        }

        detailsSheetViewController = nil
        didPresentDetailsSheet = false
        Self.dismissSheet(sheetViewController, fallback: self, completion: action)
    }

    private func configureHierarchy() {
        showMapIfNeeded()
        prepareContentView()
        if !pointOfUse.showMap {
            showDetailsView()
        }
        
        // Adjust map center after layout is complete
        if pointOfUse.showMap {
            DispatchQueue.main.async { [weak self] in
                self?.adjustMapCenterForBottomSheet()
            }
        }
    }
}


// Mark: DashSpend

extension POIDetailsViewController {
    private func showDashSpendLoginInfo(provider: GiftCardProvider) {
        guard let presenter = dialogPresenter else { return }
        let swiftUIView = DashSpendLoginInfoView(
            provider: provider,
            onCreateNewAccount: { [weak self, weak presenter] in
                presenter?.dismiss(animated: true) {
                    self?.showDashSpendTerms(provider: provider)
                }
            },
            onLogIn: { [weak self, weak presenter] in
                presenter?.dismiss(animated: true) {
                    self?.showDashSpendAuth(authType: .signIn, provider: provider)
                }
            },
            onTermsAndConditions: {
                guard let termsUrl = provider.termsUrl, let url = URL(string: termsUrl) else { return }
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            },
            onClose: { [weak presenter] in presenter?.dismiss(animated: true) }
        )
        let hostingController = UIHostingController(rootView: swiftUIView)
        hostingController.setDetent(450)
        presentedByDetails.add(hostingController)
        presenter.present(hostingController, animated: true)
    }
    
    private func showDashSpendTerms(provider: GiftCardProvider) {
        performAfterDismissingDetailsSheetIfNeeded { [weak self] in
            guard let self = self else { return }

            let hostingController = UIHostingController(
                rootView: DashSpendTermsScreen(
                    provider: provider,
                    onClose: { [weak self] in
                        self?.closeSignIn(animated: true)
                    },
                    onAuthSuccess: {
                        self.continueAfterSignIn(provider: provider)
                    }
                )
            )
            hostingController.modalPresentationStyle = .fullScreen
            self.navigationController?.pushViewController(hostingController, animated: true)
        }
    }

    private func showDashSpendAuth(authType: DashSpendUserAuthType, provider: GiftCardProvider) {
        performAfterDismissingDetailsSheetIfNeeded { [weak self] in
            guard let self = self else { return }

            let hostingController = UIHostingController(
                rootView: DashSpendUserAuthScreen(
                    authType: authType,
                    provider: provider,
                    onClose: { [weak self] in
                        self?.closeSignIn(animated: true)
                    },
                    onAuthSuccess: {
                        self.continueAfterSignIn(provider: provider)
                    }
                )
            )

            self.navigationController?.pushViewController(hostingController, animated: true)
        }
    }
    
    /// Leaves the sign-in screens for this details screen. By instance: the stack can hold another merchant's details.
    func closeSignIn(animated: Bool) {
        navigationController?.popToViewController(self, animated: animated)
    }

    /// After a sign-in on either route: the payment screen opens over these details, or they stay when the view model
    /// says so.
    func continueAfterSignIn(provider: GiftCardProvider) {
        switch detailsViewModel.destinationAfterSignIn(provider: provider) {
        case .merchantDetails:
            closeSignIn(animated: true)
        case .payment:
            closeSignIn(animated: false)
            showDashSpendPayScreen(provider: provider, justAuthenticated: true)
        }
    }

    private func showDashSpendPayScreen(provider: GiftCardProvider, justAuthenticated: Bool = false) {
        performAfterDismissingDetailsSheetIfNeeded { [weak self] in
            guard let self = self else { return }
            // Held by the screen, not read through `self`: these details can be gone when the purchase ends.
            let showPurchased = self.onGiftCardPurchased

            let hostingController = UIHostingController(
                rootView: DashSpendPayScreen(
                    merchant: self.pointOfUse, provider: provider, justAuthenticated: justAuthenticated,
                    onSessionEnded: { [weak self] in self?.requestDialog(.purchaseSessionEnded) },
                    // Navigate back to home and show gift card details
                    onPurchaseSuccess: { txId in showPurchased?(txId) })
            )

            self.navigationController?.pushViewController(hostingController, animated: true)
        }
    }
    
    private func observeDetailsViewModel() {
        detailsViewModel.$showSessionExpired
            .filter { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.detailsViewModel.sessionExpiredShown()
                self.requestDialog(.sessionExpired([.cardsRelay]))
            }
            .store(in: &cancellableBag)

        detailsViewModel.$showSignOutProblem
            .filter { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.detailsViewModel.signOutProblemShown()
                self.requestDialog(.signOutProblem)
            }
            .store(in: &cancellableBag)
    }

    private func refreshTokenAndMerchantInfo() {
        Task {
            if try await tryRefreshCtxToken(), let merchantId = pointOfUse.merchant?.merchantId {
                let merchantInfo = try await CTXSpendRepository.shared.getMerchant(merchantId: merchantId)
                pointOfUse = pointOfUse.updatingMerchant(
                    denominationsType: merchantInfo.denominationsType,
                    denominations: DenominationType.wholeDollarValues(merchantInfo.denominations,
                                                                   type: merchantInfo.denominationsType)
                )
            }
        }
    }
    
    private func tryRefreshCtxToken() async throws -> Bool {
        do {
            try await CTXSpendRepository.shared.refreshToken()
            return true
        } catch DashSpendError.tokenRefreshFailed {
            requestDialog(.sessionExpired([.ctx]))
            return false
        }
    }

    #if PIGGYCARDS_ENABLED
    private func tryRefreshPiggyCardsToken() async -> Bool {
        do {
            // Use refreshTokenIfNeeded which only refreshes if token is expired or expiring soon
            try await PiggyCardsTokenService.shared.refreshTokenIfNeeded()
            return true
        } catch DashSpendError.tokenRefreshFailed {
            // Token refresh failed due to invalid credentials - log out and show session expired message
            await MainActor.run {
                PiggyCardsRepository.shared.logout()
            }
            requestDialog(.sessionExpired([.piggyCards]))
            return false
        } catch DashSpendError.unauthorized {
            // Unauthorized error - log out and show session expired message
            await MainActor.run {
                PiggyCardsRepository.shared.logout()
            }
            requestDialog(.sessionExpired([.piggyCards]))
            return false
        } catch {
            // Network or other transient error - show error but don't log out
            logger.error("PiggyCards: Token refresh failed with error: \(error)")
            requestDialog(.connectionError)
            return false
        }
    }
    #endif
}


extension ExplorePointOfUse {
    var showMap: Bool {
        // A merchant whose stores nobody lists has no coordinates: there is nothing to put on a map.
        guard latitude != nil, longitude != nil else { return false }
        guard case .merchant(let m) = category, m.type == .online else { return true }

        return false
    }

    var title: String? {
        switch category {
        case .merchant:
            return name
        case .atm:
            return source
        case .unknown:
            return nil
        }
    }

    var subtitle: String? {
        switch category {
        case .merchant(let m):
            if m.type == .online {
                return String(localized: "Online Merchant",
                    comment: "Explore › Where to Spend › Merchant details: subtitle, the merchant sells online only.")
            } else {
                return m.type == .onlineAndPhysical
                    ? String(localized: "Physical Merchant, Online",
                        comment: "Explore › Where to Spend › Merchant details: subtitle, the merchant has shops and also sells online.")
                    : String(localized: "Physical Merchant",
                        comment: "Explore › Where to Spend › Merchant details: subtitle, the merchant has shops and does not sell online.")
            }
        case .atm:
            return nil
        case .unknown:
            return nil
        }
    }
}

extension POIDetailsViewController: NavigationBarDisplayable {
    var isBackButtonHidden: Bool { true }
    var isNavigationBarHidden: Bool { true }
}

extension UIHostingController: NavigationBarDisplayable {
    var isBackButtonHidden: Bool { true }
    var isNavigationBarHidden: Bool { true }
}

extension ExplorePointOfUse {
    func updatingMerchant(denominationsType: String?, denominations: [Int]) -> ExplorePointOfUse {
        guard case .merchant(let currentMerchant) = category else { return self }
        
        var updatedMerchant = ExplorePointOfUse.Merchant(
            merchantId: currentMerchant.merchantId,
            paymentMethod: currentMerchant.paymentMethod,
            type: currentMerchant.type,
            deeplink: currentMerchant.deeplink,
            savingsBasisPoints: currentMerchant.savingsBasisPoints,
            denominationsType: denominationsType,
            denominations: denominations,
            redeemType: currentMerchant.redeemType,
            giftCardProviders: currentMerchant.giftCardProviders
        )
        updatedMerchant.duplicateNote = currentMerchant.duplicateNote
        
        return ExplorePointOfUse(
            id: id,
            name: name,
            category: .merchant(updatedMerchant),
            active: active,
            city: city,
            territory: territory,
            address1: address1,
            address2: address2,
            address3: address3,
            address4: address4,
            latitude: latitude,
            longitude: longitude,
            website: website,
            phone: phone,
            logoLocation: logoLocation,
            coverImage: coverImage,
            source: source
        )
    }
}

#if DEBUG
private struct POIDetailsViewControllerRepresentable: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> POIDetailsViewController {
        POIDetailsViewController(pointOfUse: .previewBurgerKing())
    }

    func updateUIViewController(_ uiViewController: POIDetailsViewController, context: Context) { }
}

#Preview("Merchant details (full screen)") {
    POIDetailsViewControllerRepresentable()
        .ignoresSafeArea()
}
#endif

/// A dialog of the merchant details, by the reason it is shown for.
enum DetailsDialog: Equatable {
    /// The providers whose session ended; one dialog names none of them.
    case sessionExpired(Set<GiftCardProvider>)
    /// The CardsRelay session ended during a purchase, which closed its screen with nothing sent.
    case purchaseSessionEnded
    case signOutProblem
    case connectionError
}

/// The merchant details' dialogs, one at a time: a reason already shown or waiting is not queued again, and a waiting
/// dialog whose reason no longer holds is dropped when its turn comes.
@MainActor
final class DetailsDialogQueue {
    private var showing: DetailsDialog?
    /// The user answered the shown dialog, which is still going away: a request now is for a dialog of its own.
    private var isShownAnswered = false
    private var waiting: [DetailsDialog] = []

    var isShowing: Bool { showing != nil }
    var hasWaiting: Bool { !waiting.isEmpty }

    func request(_ dialog: DetailsDialog) {
        switch dialog {
        case .sessionExpired(var providers):
            if (!isShownAnswered && showing == .purchaseSessionEnded) || waiting.contains(.purchaseSessionEnded) {
                // The purchase's dialog says it for CardsRelay.
                providers.remove(.cardsRelay)
                if providers.isEmpty { return }
            }
            // The shown dialog's text names no provider: the user reads it for this one too, and a put-back keeps it.
            if !isShownAnswered, case .sessionExpired(let shown) = showing {
                showing = .sessionExpired(shown.union(providers))
                return
            }
            if let index = waiting.firstIndex(where: { if case .sessionExpired = $0 { true } else { false } }),
               case .sessionExpired(let queued) = waiting[index] {
                waiting[index] = .sessionExpired(queued.union(providers))
                return
            }
            waiting.append(.sessionExpired(providers))
            return
        case .purchaseSessionEnded:
            if !isShownAnswered {
                if showing == dialog { return }
                if case .sessionExpired(let shown) = showing, shown.contains(.cardsRelay) { return }
            }
            if waiting.contains(dialog) { return }
            // The purchase's text replaces the usual one for CardsRelay; another provider keeps its own dialog.
            waiting = waiting.compactMap { queued in
                guard case .sessionExpired(let providers) = queued else { return queued }
                let others = providers.subtracting([.cardsRelay])
                return others.isEmpty ? nil : .sessionExpired(others)
            }
        case .signOutProblem, .connectionError:
            if (!isShownAnswered && showing == dialog) || waiting.contains(dialog) { return }
        }
        waiting.append(dialog)
    }

    /// Takes the next dialog to show and marks it shown; `nil` while one is shown or when none still holds.
    func next(stillHolds: (DetailsDialog) -> Bool) -> DetailsDialog? {
        guard showing == nil else { return nil }
        while !waiting.isEmpty {
            let dialog = waiting.removeFirst()
            if stillHolds(dialog) {
                showing = dialog
                isShownAnswered = false
                return dialog
            }
        }
        return nil
    }

    /// Ends the shown dialog: done when the user answered it, else back to the head of the queue.
    func finish(answered: Bool) {
        if answered { self.answered() } else { putBack() }
    }

    /// The user answered the shown dialog; it is done once it is gone (`finish`).
    func shownWasAnswered() {
        guard showing != nil else { return }
        isShownAnswered = true
    }

    func answered() {
        showing = nil
        isShownAnswered = false
    }

    /// Returns the dialog being shown to the head of the queue, when it was refused or went away unanswered.
    func putBack() {
        guard let dialog = showing else { return }
        showing = nil
        isShownAnswered = false
        waiting.insert(dialog, at: 0)
    }
}

/// SCR-07: CardsRelay could not remove the session from the device.
func cardsRelaySignOutProblemDialog(answer: @escaping (Bool) -> Void) -> ModalDialog {
    ModalDialog(
        icon: .warning,
        heading: String(localized: "Couldn't log out", comment: "Heading of the dialog on the merchant details when logging out of CardsRelay failed"),
        paragraphs: [String(
            localized: "This is a temporary problem. Your CardsRelay session won't be used again. Tap Log Out to try again.",
            comment: "Text of the dialog on the merchant details after a failed CardsRelay log out; Log Out can be tried again")],
        primaryAction: .init(title: String(localized: "Dismiss", comment: "Explore › Where to Spend › Merchant details: button of the gift card sign-in dialogs, a verb: close the dialog.")) { answer(true) })
}

#Preview("Couldn't log out") {
    cardsRelaySignOutProblemDialog(answer: { _ in })
}
