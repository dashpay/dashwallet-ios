//  
//  Created by Andrei Ashikhmin
//  Copyright © 2025 Dash Core Group. All rights reserved.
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
import Foundation
import CoreLocation
import MapKit
import UIKit

private let logger = AppLogger(category: "poi-details")

private var isRunningInPreview: Bool {
    ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
}

@MainActor
class POIDetailsViewModel: ObservableObject, SyncingActivityMonitorObserver, NetworkReachabilityHandling, DWLocationObserver {
    private var cancellableBag = Set<AnyCancellable>()
    
    /// What the screen reads and calls: the provider repositories and the network the app is on.
    struct Dependencies {
        var ctx: any DashSpendRepository
        #if PIGGYCARDS_ENABLED
        var piggyCards: (any DashSpendRepository)?
        #endif
        var cardsRelay: any CardsRelaySessionControl
        var isTestnet: () -> Bool
        /// Whether the app can open a merchant's deeplink.
        var canOpenURL: (URL) -> Bool
        /// CTX's answer whether it sells this merchant now; `nil` when `ctx` cannot ask (CTX's repository asks).
        var ctxMerchantEnabled: ((String) async throws -> Bool)?

        #if PIGGYCARDS_ENABLED
        /// `nil` leaves PiggyCards out.
        init(ctx: any DashSpendRepository,
             piggyCards: (any DashSpendRepository)? = nil,
             cardsRelay: any CardsRelaySessionControl,
             isTestnet: @escaping () -> Bool,
             canOpenURL: @escaping (URL) -> Bool = { UIApplication.shared.canOpenURL($0) },
             ctxMerchantEnabled: ((String) async throws -> Bool)? = nil) {
            self.ctx = ctx
            self.piggyCards = piggyCards
            self.cardsRelay = cardsRelay
            self.isTestnet = isTestnet
            self.canOpenURL = canOpenURL
            self.ctxMerchantEnabled = ctxMerchantEnabled ?? Self.merchantEnabled(of: ctx)
        }
        #else
        init(ctx: any DashSpendRepository, cardsRelay: any CardsRelaySessionControl, isTestnet: @escaping () -> Bool,
             canOpenURL: @escaping (URL) -> Bool = { UIApplication.shared.canOpenURL($0) },
             ctxMerchantEnabled: ((String) async throws -> Bool)? = nil) {
            self.ctx = ctx
            self.cardsRelay = cardsRelay
            self.isTestnet = isTestnet
            self.canOpenURL = canOpenURL
            self.ctxMerchantEnabled = ctxMerchantEnabled ?? Self.merchantEnabled(of: ctx)
        }
        #endif

        private static func merchantEnabled(of ctx: any DashSpendRepository) -> ((String) async throws -> Bool)? {
            guard let repository = ctx as? CTXSpendRepository else { return nil }
            return { try await repository.getMerchant(merchantId: $0).enabled }
        }

        /// The app's shared repositories and the network the wallet is on.
        @MainActor
        static var live: Dependencies {
            let factory = DashSpendRepositoryFactory.shared
            let isTestnet = { WalletEnvironment.networkKind == .testnet }
            #if PIGGYCARDS_ENABLED
            return Dependencies(ctx: factory.create(provider: .ctx), piggyCards: factory.create(provider: .piggyCards),
                                cardsRelay: factory.cardsRelayRepository, isTestnet: isTestnet)
            #else
            return Dependencies(ctx: factory.create(provider: .ctx),
                                cardsRelay: factory.cardsRelayRepository,
                                isTestnet: isTestnet)
            #endif
        }
    }

    private let dependencies: Dependencies
    private let repositories: [GiftCardProvider: any DashSpendRepository]
    
    private let syncMonitor = SyncingActivityMonitor.shared
    private let merchant: ExplorePointOfUse
    private var currentSearchRadius: Double = kDefaultRadius
    private var searchCenterCoordinate: CLLocationCoordinate2D?

    // NetworkReachabilityHandling requirements
    var networkStatusDidChange: ((NetworkStatus) -> ())?
    var reachabilityObserver: Any!
    
    @Published private(set) var userEmail: String? = nil
    @Published private(set) var isUserSignedIn = false
    @Published private(set) var networkStatus: NetworkStatus = .offline
    @Published private(set) var syncState: SyncingActivityMonitor.State = .unknown
    @Published private(set) var distanceText: String? = nil
    @Published private(set) var supportedProviders: [GiftCardProvider: (isFixed: Bool, discount: Int)] = [:]
    @Published private(set) var sortedProviders: [GiftCardProvider] = [] // Maintains sort order
    @Published private(set) var selectedProvider: GiftCardProvider? = nil
    @Published private(set) var showProviderPicker: Bool = false
    @Published private(set) var locationCount: Int = 0
    @Published private(set) var merchantEnabled: Bool = true
    private var didFetchCTXMerchantStatus = false
    /// Set when the CardsRelay session ended; the screen shows the session-expired dialog,
    /// then calls `sessionExpiredShown()`.
    @Published private(set) var showSessionExpired = false
    /// Set when CardsRelay sign-out could not remove the session from the device; the screen shows
    /// the dialog, then calls `signOutProblemShown()`.
    @Published private(set) var showSignOutProblem = false
    @Published private(set) var isSigningOut = false
    /// The session is no longer used but the device still holds it; Log Out tries the removal again.
    /// Mirrors the repository while CardsRelay is the observed provider, and is `false` for the others.
    @Published private(set) var isRemovalPending = false
    /// Raised by every CardsRelay sign-out; a check that ends while it changed shows no session-expired dialog.
    private var cardsRelaySignOuts = 0

    /// Where the screens go once a sign-in succeeds.
    enum SignInDestination: Equatable {
        case merchantDetails
        case payment
    }

    private var isGiftCardMerchant: Bool {
        guard case .merchant(let m) = merchant.category else { return false }
        return m.paymentMethod == .giftCard
    }

    /// What «Buy» does, read by both the button's state and its tap.
    enum BuyAction: Equatable {
        case openDeeplink(URL)
        case buyGiftCard(GiftCardProvider)
        case signIn(GiftCardProvider)
        case payWithDash
        /// Buy is disabled.
        case none
    }

    /// A gift-card merchant follows its chosen provider; its deeplink opens only when no provider is chosen.
    var buyAction: BuyAction {
        guard isGiftCardMerchant else { return deeplinkToOpen.map(BuyAction.openDeeplink) ?? .payWithDash }
        guard let provider = selectedProvider else { return deeplinkToOpen.map(BuyAction.openDeeplink) ?? .none }
        switch provider {
        case .cardsRelay:
            // Buying from CardsRelay is not offered yet: a signed-in or still-held session leaves Buy disabled.
            return isUserSignedIn || isRemovalPending ? .none : .signIn(provider)
        case .ctx:
            return isUserSignedIn ? .buyGiftCard(provider) : .signIn(provider)
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return isUserSignedIn ? .buyGiftCard(provider) : .signIn(provider)
        #endif
        }
    }

    /// The merchant's deeplink when the app can open it.
    var deeplinkToOpen: URL? {
        guard case .merchant(let m) = merchant.category, let deeplink = m.deeplink, let url = URL(string: deeplink),
              dependencies.canOpenURL(url) else { return nil }
        return url
    }

    /// Whether any provider is left to show after mapping and filtering the merchant's providers.
    var showsProviderBlock: Bool {
        !sortedProviders.isEmpty
    }

    /// Whether «Buy» has an action; the screen adds the merchant, network and sync conditions for gift cards.
    var providerAllowsBuy: Bool {
        buyAction != .none
    }

    var showsLoginRow: Bool {
        guard isGiftCardMerchant, selectedProvider != nil else { return false }
        return isUserSignedIn || isRemovalPending
    }

    /// The login row's text: «<provider>: Logged in as <masked email>», or the unfinished log-out notice for CardsRelay.
    var loginRowText: String? {
        guard showsLoginRow, let provider = selectedProvider else { return nil }
        if isRemovalPending {
            return "\(provider.displayName): " + String(localized: "Logging out didn't finish", comment: "Note after the provider name on the merchant details row when a log out failed and is still pending")
        }
        if let email = userEmail, !email.isEmpty {
            let maskedEmail = maskEmail(email)
            return "\(provider.displayName): " + String(localized: "Logged in as \(maskedEmail)", comment: "")
        }
        return "\(provider.displayName): " + String(localized: "Logged in", comment: "")
    }

    /// Whether the chosen provider's own status allows Buy. `merchantEnabled` is CTX's answer about this merchant,
    /// so it gates Buy only while CTX is chosen.
    var selectedProviderIsAvailable: Bool {
        Self.isAvailable(selectedProvider, ctxMerchantEnabled: merchantEnabled)
    }

    static func isAvailable(_ provider: GiftCardProvider?, ctxMerchantEnabled: Bool) -> Bool {
        guard let provider else { return true }
        switch provider {
        case .ctx:
            return ctxMerchantEnabled
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return true
        #endif
        case .cardsRelay:
            return true
        }
    }

    /// A CardsRelay sign-out in progress dims only CardsRelay's Log Out.
    var isLogOutEnabled: Bool {
        !(isSigningOut && selectedProvider == .cardsRelay)
    }

    func destinationAfterSignIn(provider: GiftCardProvider) -> SignInDestination {
        switch provider {
        case .cardsRelay:
            return .merchantDetails
        case .ctx:
            return .payment
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return .payment
        #endif
        }
    }

    private func maskEmail(_ email: String) -> String {
        let components = email.components(separatedBy: "@")
        guard components.count == 2 else { return email }

        let username = components[0]
        let domain = components[1]

        if username.count <= 1 {
            return "******@\(domain)"
        }

        let firstChar = String(username.prefix(1))
        return "\(firstChar)******@\(domain)"
    }

    var formattedPhoneNumber: String? {
        guard let phone = merchant.phone, !phone.isEmpty else { return nil }
        return formatPhoneNumber(phone)
    }
    
    init(merchant: ExplorePointOfUse, searchRadius: Double? = nil, searchCenterCoordinate: CLLocationCoordinate2D? = nil,
         dependencies: Dependencies? = nil) {
        let dependencies = dependencies ?? .live
        self.dependencies = dependencies
        var repositories: [GiftCardProvider: any DashSpendRepository] = [
            .ctx: dependencies.ctx,
            .cardsRelay: dependencies.cardsRelay
        ]
        #if PIGGYCARDS_ENABLED
        repositories[.piggyCards] = dependencies.piggyCards
        #endif
        self.repositories = repositories
        self.merchant = merchant
        self.searchCenterCoordinate = searchCenterCoordinate

        if let radius = searchRadius {
            self.currentSearchRadius = radius
        }

        setupProviders(isPreview: isRunningInPreview)

        guard !isRunningInPreview else { return }

        setupObservers()
        updateDistance()
        fetchLocationCount()
    }
    
    func observeDashSpendState(provider: GiftCardProvider?) {
        cancellableBag.removeAll()
        isRemovalPending = false
        guard let provider = provider, let repository = repositories[provider] else { return }

        // CTX publishes from its token refresh off the main thread; every value is delivered on main.
        repository.isUserSignedInPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isSignedIn in
                self?.isUserSignedIn = isSignedIn
            }
            .store(in: &cancellableBag)

        repository.userEmailPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] email in
                self?.userEmail = email
            }
            .store(in: &cancellableBag)

        if provider == .cardsRelay {
            dependencies.cardsRelay.isRemovalPendingPublisher
                .receive(on: DispatchQueue.main)
                .sink { [weak self] isPending in
                    self?.isRemovalPending = isPending
                }
                .store(in: &cancellableBag)
        }
    }
    
    func selectProvider(_ provider: GiftCardProvider) {
        selectedProvider = provider
        observeDashSpendState(provider: provider)
        fetchCTXMerchantStatusOnce()
    }
    
    // MARK: - DWLocationObserver
    
    nonisolated func locationManagerDidChangeCurrentLocation(_ manager: DWLocationManager, location: CLLocation) {
        Task { @MainActor in
            self.updateDistance()
        }
    }
    
    nonisolated func locationManagerDidChangeCurrentReversedLocation(_ manager: DWLocationManager) { }
    
    nonisolated func locationManagerDidChangeServiceAvailability(_ manager: DWLocationManager) {
        Task { @MainActor in
            self.updateDistance()
        }
    }
    
    /// Whether the provider holds a session now, whichever provider is chosen; a CardsRelay session whose removal is
    /// pending counts as held.
    func isSignedIn(to provider: GiftCardProvider) -> Bool {
        switch provider {
        case .ctx:
            return dependencies.ctx.isUserSignedIn
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return dependencies.piggyCards?.isUserSignedIn ?? false
        #endif
        case .cardsRelay:
            return dependencies.cardsRelay.isUserSignedIn
        }
    }

    /// Whether the provider holds a session it can still use: a CardsRelay session whose removal is pending cannot.
    private func hasLiveSession(with provider: GiftCardProvider) -> Bool {
        switch provider {
        case .ctx:
            return dependencies.ctx.isUserSignedIn
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return dependencies.piggyCards?.isUserSignedIn ?? false
        #endif
        case .cardsRelay:
            return dependencies.cardsRelay.isUserSignedIn && !dependencies.cardsRelay.isRemovalPending
        }
    }

    /// Whether a dialog of the details still says something true when it is about to be shown.
    func dialogStillHolds(_ dialog: DetailsDialog) -> Bool {
        switch dialog {
        case .sessionExpired(let providers):
            return providers.contains { !hasLiveSession(with: $0) }
        case .signOutProblem:
            // Its text asks to tap Log Out again: that Log Out acts on CardsRelay only while CardsRelay is the chosen
            // provider and this wallet's session is the one whose removal is pending.
            return selectedProvider == .cardsRelay && isRemovalPending
        case .connectionError:
            return true
        }
    }

    func sessionExpiredShown() {
        showSessionExpired = false
    }

    func signOutProblemShown() {
        showSignOutProblem = false
    }

    /// Renews the CardsRelay session when the merchant lists CardsRelay, on testnet; the repository answers from the
    /// stored session. Only a session that ended shows the session-expired dialog, and not when a sign-out started
    /// during the check; the other outcomes keep the session and show nothing.
    func checkCardsRelaySession() async {
        guard listsCardsRelay, dependencies.isTestnet() else { return }
        let signOutsBefore = cardsRelaySignOuts

        do {
            try await dependencies.cardsRelay.checkSession()
        } catch let error as CardsRelayError {
            switch error.kind {
            case .signInAgain:
                if cardsRelaySignOuts == signOutsBefore { showSessionExpired = true }
            case .temporary, .wait, .refusal:
                break
            }
        } catch {
            // The check runs when the details appear, not on a tap (ADR-0085).
            logger.warning("\(CardsRelayLog.prefix, privacy: .public)call=checkSession outcome=unexpectedError")
        }
    }

    /// The Log Out tap: the CardsRelay sign-out acts on the wallet and network active at the tap, not on the ones
    /// active when its task runs.
    func requestLogout(provider: GiftCardProvider) {
        let target = provider == .cardsRelay ? dependencies.cardsRelay.signOutTarget() : nil
        Task { await logout(provider: provider, cardsRelayTarget: target) }
    }

    /// `cardsRelayTarget`: for CardsRelay, the target read at the tap (`requestLogout`); unused by the other providers.
    func logout(provider: GiftCardProvider, cardsRelayTarget: CardsRelayCallContext?) async {
        switch provider {
        case .ctx:
            dependencies.ctx.logout()
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            dependencies.piggyCards?.logout()
        #endif
        case .cardsRelay:
            guard let cardsRelayTarget else {
                assertionFailure("a CardsRelay Log Out reads its target at the tap")
                return
            }
            await signOutOfCardsRelay(from: cardsRelayTarget)
        }
    }

    private func signOutOfCardsRelay(from target: CardsRelayCallContext) async {
        guard !isSigningOut else { return }
        isSigningOut = true
        cardsRelaySignOuts += 1
        defer { isSigningOut = false }

        do {
            try await dependencies.cardsRelay.signOut(from: target)
        } catch {
            // The user's Log Out failed (ADR-0085).
            logger.error("\(CardsRelayLog.prefix, privacy: .public)call=logout outcome=failed")
            showSignOutProblem = true
        }
    }

    private var listsCardsRelay: Bool {
        guard case .merchant(let m) = merchant.category else { return false }
        return m.giftCardProviders.contains { $0.providerId.lowercased() == CardsRelayConstants.exploreProviderId.lowercased() }
    }
    
    deinit {
        syncMonitor.remove(observer: self)
        stopNetworkMonitoring()
        DWLocationManager.shared.remove(observer: self)
    }
    
    private func setupObservers() {
        // Monitor network status
        networkStatusDidChange = { [weak self] status in
            Task { @MainActor in
                self?.networkStatus = status
            }
        }
        startNetworkMonitoring()
        
        // Monitor sync status
        syncMonitor.add(observer: self)
        syncState = syncMonitor.state
        
        // Monitor location changes
        DWLocationManager.shared.add(observer: self)
    }
    
    private func updateDistance() {
        guard let currentLocation = DWLocationManager.shared.currentLocation,
              DWLocationManager.shared.isAuthorized,
              let latitude = merchant.latitude,
              let longitude = merchant.longitude else {
            distanceText = nil
            return
        }
        
        let distance = CLLocation(latitude: latitude, longitude: longitude)
            .distance(from: currentLocation)
        let measurement = Measurement(value: floor(distance), unit: UnitLength.meters)
        distanceText = ExploreDash.distanceFormatter.string(from: measurement)
    }
    
    private func setupProviders(isPreview: Bool) {
        guard case .merchant(let m) = merchant.category, m.paymentMethod == .giftCard else {
            return
        }

        // Collect providers with their info for sorting
        var providerList: [(provider: GiftCardProvider, isFixed: Bool, discount: Int)] = []

        // Get gift card providers from the merchant data
        for providerInfo in m.giftCardProviders {
            guard let provider = providerInfo.provider else { continue }

            #if PIGGYCARDS_ENABLED
            // Filter out PiggyCards if the user is in a restricted region (Russia or Cuba)
            if provider == .piggyCards && GeoRestrictionService.shared.isPiggyCardsRestricted {
                continue
            }
            #endif

            let isFixed = providerInfo.denominationsType == DenominationType.Fixed.rawValue
            let discount = providerInfo.savingsPercentage

            providerList.append((provider: provider, isFixed: isFixed, discount: discount))
        }

        // Sort providers by discount (highest first)
        // If discounts are equal, PiggyCards comes first
        providerList.sort { first, second in
            if first.discount == second.discount {
                #if PIGGYCARDS_ENABLED
                // If discounts are equal, prefer PiggyCards
                return first.provider == .piggyCards && second.provider != .piggyCards
                #else
                return false
                #endif
            }
            return first.discount > second.discount
        }

        // Build the supportedProviders dictionary and maintain sorted order array
        supportedProviders.removeAll()
        sortedProviders.removeAll()
        for item in providerList {
            supportedProviders[item.provider] = (isFixed: item.isFixed, discount: item.discount)
            sortedProviders.append(item.provider)
        }

        // Determine if we need to show the provider picker
        showProviderPicker = supportedProviders.count > 1

        // Select the first provider (highest discount or PiggyCards if tied)
        selectedProvider = providerList.first?.provider

        // Start observing the selected provider in the live app only.
        if !isPreview, let selectedProvider = selectedProvider {
            observeDashSpendState(provider: selectedProvider)
        }

        // Fetch merchant enabled status from API in the live app only.
        if !isPreview {
            fetchCTXMerchantStatusOnce()
        }
    }

    /// Asks CTX once whether it sells this merchant, when CTX is the chosen provider: at open, or the first time the
    /// wallet user chooses CTX.
    private func fetchCTXMerchantStatusOnce() {
        guard !isRunningInPreview, selectedProvider == .ctx, !didFetchCTXMerchantStatus,
              case .merchant(let m) = merchant.category, m.paymentMethod == .giftCard,
              let isEnabled = dependencies.ctxMerchantEnabled else {
            return
        }
        didFetchCTXMerchantStatus = true
        Task { [weak self] in
            do {
                let enabled = try await isEnabled(m.merchantId)
                self?.merchantEnabled = enabled
            } catch {
                // On error, default to enabled to avoid blocking legitimate purchases
                self?.merchantEnabled = true
            }
        }
    }
    
    func updateSearchRadius(_ radius: Double) {
        currentSearchRadius = radius
        fetchLocationCount()
    }

    private func fetchLocationCount() {
        // Check if we should ignore radius filtering (when coming from "All" tab)
        let shouldIgnoreRadius = currentSearchRadius == Double.greatestFiniteMagnitude

        if shouldIgnoreRadius {
            // For "All" tab: Get total location count without any radius filtering
            ExploreDash.shared.allLocationsCount(for: merchant.pointOfUseId, in: nil, userPoint: nil) { [weak self] result in
                Task { @MainActor in
                    switch result {
                    case .success(let count):
                        self?.locationCount = count
                    case .failure:
                        self?.locationCount = 0
                    }
                }
            }
            return
        }

        // For other tabs: Apply radius filtering as before
        // Use search center if available (when user panned the map), otherwise use GPS location
        let locationToUse: CLLocation?
        if let searchCenter = searchCenterCoordinate {
            locationToUse = CLLocation(latitude: searchCenter.latitude, longitude: searchCenter.longitude)
        } else {
            locationToUse = DWLocationManager.shared.currentLocation
        }

        guard let currentLocation = locationToUse else {
            locationCount = 0
            return
        }

        // Create bounds using current search radius around the search location
        let bounds = ExploreMapBounds(rect: MKCircle(center: currentLocation.coordinate, radius: currentSearchRadius).boundingMapRect)


        ExploreDash.shared.allLocationsCount(for: merchant.pointOfUseId, in: bounds, userPoint: currentLocation.coordinate) { [weak self] result in
            Task { @MainActor in
                switch result {
                case .success(let count):
                    self?.locationCount = count
                case .failure:
                    self?.locationCount = 0
                }
            }
        }
    }

    private func formatPhoneNumber(_ phoneNumber: String) -> String {
        // Remove all non-numeric characters
        let digits = phoneNumber.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()

        // Format as US phone number if it has 10 digits
        if digits.count == 10 {
            let areaCode = String(digits.prefix(3))
            let exchange = String(digits.dropFirst(3).prefix(3))
            let number = String(digits.suffix(4))
            return "+1 \(areaCode) \(exchange) \(number)"
        } else if digits.count == 11 && digits.hasPrefix("1") {
            let areaCode = String(digits.dropFirst().prefix(3))
            let exchange = String(digits.dropFirst(4).prefix(3))
            let number = String(digits.suffix(4))
            return "+1 \(areaCode) \(exchange) \(number)"
        }

        // Return original if can't format
        return phoneNumber
    }

    // MARK: - SyncingActivityMonitorObserver

    nonisolated func syncingActivityMonitorProgressDidChange(_ progress: Double) { }

    nonisolated func syncingActivityMonitorStateDidChange(previousState: SyncingActivityMonitor.State, state: SyncingActivityMonitor.State) {
        Task { @MainActor in
            self.syncState = state
        }
    }
}

#if DEBUG
extension POIDetailsViewModel {
    /// A view model in a fixed state, for previews: no repositories are observed and nothing is fetched.
    static func preview(merchant: ExplorePointOfUse,
                        providers: [(provider: GiftCardProvider, isFixed: Bool, discount: Int)],
                        selected: GiftCardProvider?,
                        email: String? = nil,
                        isSignedIn: Bool = false,
                        isSigningOut: Bool = false,
                        isRemovalPending: Bool = false) -> POIDetailsViewModel {
        let viewModel = POIDetailsViewModel(merchant: merchant, dependencies: .preview)
        viewModel.supportedProviders = Dictionary(uniqueKeysWithValues: providers.map { ($0.provider, (isFixed: $0.isFixed, discount: $0.discount)) })
        viewModel.sortedProviders = providers.map(\.provider)
        viewModel.showProviderPicker = providers.count > 1
        viewModel.selectedProvider = selected
        viewModel.userEmail = email
        viewModel.isUserSignedIn = isSignedIn
        viewModel.isSigningOut = isSigningOut
        viewModel.isRemovalPending = isRemovalPending
        viewModel.networkStatus = .online
        viewModel.syncState = .syncDone
        return viewModel
    }
}

private extension POIDetailsViewModel.Dependencies {
    /// Repositories that hold no state and make no calls.
    @MainActor
    static var preview: POIDetailsViewModel.Dependencies {
        POIDetailsViewModel.Dependencies(ctx: PreviewRepository(), cardsRelay: PreviewRepository(), isTestnet: { true })
    }
}

@MainActor
private final class PreviewRepository: CardsRelaySessionControl {
    var isUserSignedIn: Bool { false }
    var isRemovalPending: Bool { false }
    var isUserSignedInPublisher: AnyPublisher<Bool, Never> { Just(false).eraseToAnyPublisher() }
    var userEmailPublisher: AnyPublisher<String?, Never> { Just(nil).eraseToAnyPublisher() }
    var isRemovalPendingPublisher: AnyPublisher<Bool, Never> { Just(false).eraseToAnyPublisher() }

    func signUp(email: String) async throws -> Bool { false }
    func login(email: String) async throws -> Bool { false }
    func verifyEmail(code: String) async throws -> Bool { false }
    func logout() {}
    func signOutTarget() -> CardsRelayCallContext { CardsRelayCallContext(walletId: nil, network: .testnet) }
    func signOut(from target: CardsRelayCallContext) async throws {}
    func checkSession() async throws {}
}
#endif
