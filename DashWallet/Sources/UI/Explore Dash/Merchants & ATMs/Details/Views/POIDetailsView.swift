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

import DashUIKit
import MapKit
import SDWebImageSwiftUI
import SwiftUI

struct POIDetailsView: View {
    @StateObject private var viewModel: POIDetailsViewModel

    let merchant: ExplorePointOfUse
    let isShowAllHidden: Bool
    let searchRadius: Double?
    let searchCenterCoordinate: CLLocationCoordinate2D?

    // Action handlers
    var payWithDashHandler: (() -> Void)?
    var sellDashHandler: (() -> Void)?
    var dashSpendAuthHandler: ((GiftCardProvider) -> Void)?
    var buyGiftCardHandler: ((GiftCardProvider) -> Void)?
    var showAllLocationsActionBlock: (() -> Void)?

    init(merchant: ExplorePointOfUse, isShowAllHidden: Bool = false, searchRadius: Double? = nil, searchCenterCoordinate: CLLocationCoordinate2D? = nil) {
        self.merchant = merchant
        self.isShowAllHidden = isShowAllHidden
        self.searchRadius = searchRadius
        self.searchCenterCoordinate = searchCenterCoordinate

        self._viewModel = StateObject(wrappedValue: POIDetailsViewModel(merchant: merchant, searchRadius: searchRadius, searchCenterCoordinate: searchCenterCoordinate))
    }
    
    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                VStack(spacing: 20) {
                    headerView

                    if case .atm = merchant.category {
                        atmButtonsView
                        separatorView
                    }

                    if case .merchant(let m) = merchant.category, m.paymentMethod == .giftCard {
                        if viewModel.showProviderPicker {
                            providerSectionView
                        } else {
                            singleProviderInfoView
                        }
                    }

                    if case .merchant = merchant.category {
                        countryRestrictionView
                        bottomButtonView
                        loginStatusView
                    }
                }
                .padding(20)
                .background(Color.dash.secondaryBackground)
                .cornerRadius(12)

                // Location and contact info card
                if shouldShowLocationView || hasContactInfo {
                    VStack(spacing: 2) {
                        if shouldShowLocationView {
                            locationCardView
                        }

                        if let phone = merchant.phone, !phone.isEmpty {
                            phoneCardView
                        }

                        if merchant.website != nil {
                            websiteCardView
                        }
                    }
                    .padding(10)
                    .background(Color.dash.secondaryBackground)
                    .cornerRadius(12)
                    .padding(.top, 16)
                }

                // Show all locations button (only if more than 1 location)
                if !isShowAllHidden && shouldShowLocationView && viewModel.locationCount > 1 {
                    showAllLocationsButton
                        .padding(.top, 16)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 20)
            .animation(.easeInOut(duration: 0.2), value: viewModel.locationCount)
        }
    }
    
    // MARK: - Header View
    
    // Rounded square, so the text may use almost the whole box.
    private var logoPlaceholder: some View {
        MerchantLogoPlaceholder(merchantName: merchant.title ?? "", usableFraction: 0.84)
    }

    private var headerView: some View {
        HStack(spacing: 20) {
            // Logo
            Group {
                if let logoUrl = merchant.logoLocation, let url = URL(string: logoUrl) {
                    // The placeholder also covers loading and load failures (a 404 or a timeout
                    // leaves the image nil), so a broken logo URL still renders the generated icon
                    // rather than an empty box — matching AllMerchantLocationsView.
                    WebImage(url: url) { image in
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                    } placeholder: {
                        logoPlaceholder
                    }
                } else {
                    logoPlaceholder
                }
            }
            .frame(width: 50, height: 50)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            
            // Name and subtitle
            VStack(alignment: .leading, spacing: 2) {
                Text(merchant.title ?? "")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.dash.primaryText)
                
                if let subtitle = merchant.subtitle {
                    Text(subtitle)
                        .font(.system(size: 13))
                        .foregroundColor(.dash.secondaryText)
                }
            }
            
            Spacer()
        }
    }
    
    // MARK: - Location Views
    
    private var hasContactInfo: Bool {
        (merchant.phone != nil && !merchant.phone!.isEmpty) || merchant.website != nil
    }
    
    private var locationCardView: some View {
        HStack(spacing: 20) {
            VStack(alignment: .leading, spacing: 2) {
                Text(String(localized: "Address",
                    comment: "Explore › Merchants and ATMs › place details: caption above the street address of the place. A noun, a postal address."))
                    .font(.caption)
                    .foregroundColor(.dash.secondaryText)

                if merchant.address1?.isEmpty == false {
                    Text(merchant.address1 ?? "")
                        .font(.subhead)
                        .foregroundColor(.dash.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if merchant.address2?.isEmpty == false {
                    Text(merchant.address2 ?? "")
                        .font(.subhead)
                        .foregroundColor(.dash.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if merchant.address3?.isEmpty == false {
                    Text(merchant.address3 ?? "")
                        .font(.subhead)
                        .foregroundColor(.dash.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // Show city and territory (town/state)
                let cityAndTerritory = [merchant.city, merchant.territory].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
                if !cityAndTerritory.isEmpty {
                    Text(cityAndTerritory)
                        .font(.subhead)
                        .foregroundColor(.dash.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let distanceText = viewModel.distanceText {
                    Text(distanceText)
                        .font(.caption)
                        .foregroundColor(.dash.secondaryText)
                }
            }
            
            Spacer()
            
            if merchant.showMap {
                Button(action: directionAction) {
                    Image(systemName: "arrow.triangle.turn.up.right.circle.fill")
                        .font(.system(size: 22))
                        .foregroundColor(.dash.blue)
                }
            }
        }
        .padding(12)
        .padding(.horizontal, 10)
    }
    
    private var phoneCardView: some View {
        Button(action: callAction) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "Phone", comment: "Explore › Where to Spend › Merchant details: label above the merchant's phone number, a noun."))
                        .font(.caption)
                        .foregroundColor(.dash.secondaryText)
                    
                    Text(viewModel.formattedPhoneNumber ?? merchant.phone ?? "")
                        .font(.subhead)
                        .foregroundColor(.dash.blue)
                }
                
                Spacer()
            }
            .padding(12)
            .padding(.horizontal, 10)
        }
        .buttonStyle(PlainButtonStyle())
    }
    
    private var websiteCardView: some View {
        Button(action: websiteAction) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "Website", comment: "Explore › Merchant details: label above the merchant's website address, a noun."))
                        .font(.caption)
                        .foregroundColor(.dash.secondaryText)
                            
                    Text(merchant.website ?? "merchant.com")
                        .font(.subhead)
                        .foregroundColor(.dash.blue)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                
                Spacer()
            }
            .padding(12)
            .padding(.horizontal, 8)
        }
        .buttonStyle(PlainButtonStyle())
    }
    
    private var showAllLocationsButton: some View {
        Button(action: {
            showAllLocationsActionBlock?()
        }) {
            HStack {
                Text(viewModel.locationCount > 0
                    ? "\(String(localized: "Show all locations", comment: "Merchant details: button that lists all of the merchant's locations.")) (\(viewModel.locationCount))"
                    : String(localized: "Show all locations", comment: "Merchant details: button that lists all of the merchant's locations."))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.dash.primaryText)

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.system(size: 13))
                    .foregroundColor(.dash.secondaryText)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 20)
            .background(Color.dash.secondaryBackground)
            .cornerRadius(12)
            .shadow(color: Color.dash.shadow, radius: 10, x: 0, y: 5)
            .contentShape(.rect)
        }
        .buttonStyle(PlainButtonStyle())
    }
    
    
    // MARK: - Provider Section Views
    
    private var providerSectionView: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(String(localized: "Select gift card provider",
                comment: "Explore › Where to Spend › Merchant details: label above the list of gift card sellers for this merchant."))
                .font(.caption)
                .foregroundColor(.dash.secondaryText)
                .padding(.horizontal, 16)
            
            VStack(spacing: 8) {
                ForEach(viewModel.sortedProviders, id: \.self) { provider in
                    providerRow(for: provider)
                }
            }
            .padding(6)
            .background(Color.dash.secondaryBackground)
            .cornerRadius(12)
        }
    }
    
    
    private var singleProviderInfoView: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(viewModel.selectedProvider?.displayName ?? "")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.dash.primaryText)

                if let selectedProvider = viewModel.selectedProvider,
                   let providerData = viewModel.supportedProviders[selectedProvider] {
                    Text(providerStatusText(for: selectedProvider, isFixed: providerData.isFixed))
                        .font(.system(size: 13))
                        .foregroundColor(.dash.secondaryText)
                }
            }

            Spacer()

            if let selectedProvider = viewModel.selectedProvider,
               let providerData = viewModel.supportedProviders[selectedProvider],
               providerData.discount > 0 {
                Text(formatDiscount(providerData.discount))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.dash.primaryText)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color.gray.opacity(0.1))
        .cornerRadius(10)
    }

    // MARK: - Helper Views

    @ViewBuilder
    private func providerRow(for provider: GiftCardProvider) -> some View {
        let providerData = viewModel.supportedProviders[provider] ?? (isFixed: false, discount: 0)
        let discount = providerData.discount

        RadioButtonRow(
            title: provider.displayName,
            subtitle: providerStatusText(for: provider, isFixed: providerData.isFixed),
            trailingText: discount > 0 ? formatDiscount(discount) : nil,
            isSelected: viewModel.selectedProvider == provider,
            style: .radio
        ) {
            viewModel.selectProvider(provider)
        }
        .background(viewModel.selectedProvider == provider ? Color.dash.blue.opacity(0.05) : Color.clear)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(viewModel.selectedProvider == provider ? Color.dash.blue : Color.dash.secondaryText.opacity(0.2), lineWidth: 1)
        )
        .cornerRadius(12)
    }

    private func providerStatusText(for provider: GiftCardProvider, isFixed: Bool) -> String {
        // Check provider-specific availability
        // For CTX provider, check if merchant is enabled
        if provider == .ctx && !viewModel.merchantEnabled {
            return String(localized: "Temporarily unavailable",
                comment: "Explore › Where to Spend › Merchant details: status of a gift card provider that cannot sell cards right now.")
        }

        // For other providers or when merchant is enabled, show denomination type
        return isFixed
            ? String(localized: "Fixed amounts",
                comment: "Explore › Where to Spend › Merchant details: status of a gift card provider, it sells cards of set values only (e.g. $25, $50).")
            : String(localized: "Flexible amounts",
                comment: "Explore › Where to Spend › Merchant details: status of a gift card provider, it sells cards of any amount.")
    }

    // MARK: - Country Restriction View

    @ViewBuilder
    private var countryRestrictionView: some View {
        if case .merchant(let m) = merchant.category, m.paymentMethod == .giftCard {
            Text(String(localized: "This card works only in the United States.",
                comment: "Explore › Where to Spend › Merchant details: note under a merchant paid with gift cards."))
                .font(.system(size: 13))
                .foregroundColor(.dash.secondaryText)
                .multilineTextAlignment(.center)
                .padding(.bottom, 8)
        }
    }

    // MARK: - Bottom Button

    private var bottomButtonView: some View {
        DashButton(
            text: buttonTitle,
            leadingIcon: buttonIcon,
            style: .filled,
            size: .large,
            isEnabled: isButtonEnabled,
            action: payAction
        )
        .overrideBackgroundColor(buttonTintColor)
    }
    
    // MARK: - Login Status View
    
    @ViewBuilder
    private var loginStatusView: some View {
        if case .merchant(let m) = merchant.category, 
           m.paymentMethod == .giftCard,
           viewModel.isUserSignedIn {
            HStack(spacing: 6) {
                Text(providerLoginText)
                    .font(.system(size: 13))
                    .foregroundColor(.dash.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.head)
                
                Button(action: {
                    if let selectedProvider = viewModel.selectedProvider {
                        viewModel.logout(provider: selectedProvider)
                    }
                }) {
                    Text(String(localized: "Log Out", comment: "Explore › Where to Spend › Merchant details: button, a verb: sign out of the gift card provider's account."))
                        .font(.system(size: 13))
                        .foregroundColor(.dash.secondaryText)
                        .underline()
                }
            }
            .frame(height: 20)
        }
    }
    
    // MARK: - Computed Properties
    
    private var shouldShowLocationView: Bool {
        // Show location for ATMs
        if case .atm = merchant.category {
            return true
        }
        
        // Show location for physical or online+physical merchants
        if case .merchant(let m) = merchant.category {
            return m.type != .online
        }
        
        return false
    }
    
    private var buttonTitle: String {
        if case .merchant(let m) = merchant.category, m.paymentMethod == .giftCard {
            return String(localized: "Buy a Gift Card", comment: "Explore › Where to Spend › Merchant details: main button for a merchant paid with gift cards.")
        } else {
            return String(localized: "Pay with Dash", comment: "Explore › Where to Spend › Merchant details: main button for a merchant that accepts Dash directly.")
        }
    }
    
    private var buttonIcon: IconName {
        if case .merchant(let m) = merchant.category, m.paymentMethod == .giftCard {
            return .custom("image.explore.dash.wts.card.orange", maxHeight: 20)
        } else {
            return .custom("image.explore.dash.circle", maxHeight: 20)
        }
    }
    
    private var buttonTintColor: Color {
        if case .merchant(let m) = merchant.category, m.paymentMethod == .giftCard {
            return Color.dash.orange
        } else {
            return .dash.blue
        }
    }
    
    private var isButtonEnabled: Bool {
        guard case .merchant(let m) = merchant.category, m.paymentMethod == .giftCard else {
            return true
        }

        return viewModel.merchantEnabled &&
               viewModel.networkStatus == .online &&
               viewModel.syncState == .syncDone
    }
    
    private var providerLoginText: String {
        let providerName = viewModel.selectedProvider?.displayName ?? ""
        if let email = viewModel.userEmail, !email.isEmpty {
            let maskedEmail = maskEmail(email)
            return "\(providerName): " + String(localized: "Logged in as \(maskedEmail)",
                comment: "Explore › Where to Spend › Merchant details: status after the gift card provider's name and a colon. %@ = the user's email, partly hidden.")
        } else {
            return "\(providerName): " + String(localized: "Logged in",
                comment: "Explore › Where to Spend › Merchant details: status after the gift card provider's name and a colon, the user is signed in.")
        }
    }
    
    // MARK: - Helper Methods
    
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
    
    // MARK: - Actions
    
    private func callAction() {
        guard let phone = merchant.phone, !phone.isEmpty else { return }
        guard let url = URL(string: "telprompt://\(phone)") else { return }
        UIApplication.shared.open(url)
    }
    
    private func directionAction() {
        guard let longitude = merchant.longitude, let latitude = merchant.latitude else { return }
        
        let coordinate = CLLocationCoordinate2DMake(latitude, longitude)
        let mapItem = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
        mapItem.name = merchant.name
        mapItem.openInMaps(launchOptions: [MKLaunchOptionsDirectionsModeKey : MKLaunchOptionsDirectionsModeDriving])
    }
    
    private func websiteAction() {
        guard let website = merchant.website, let url = URL(string: website) else { return }
        UIApplication.shared.open(url)
    }
    
    private func payAction() {
        if case .merchant(let m) = merchant.category, let deeplink = m.deeplink, let url = URL(string: deeplink),
           UIApplication.shared.canOpenURL(url) {
            UIApplication.shared.open(url)
        } else if case .merchant(let m) = merchant.category, m.paymentMethod == .giftCard,
                  let selectedProvider = viewModel.selectedProvider {
            if viewModel.isUserSignedIn {
                buyGiftCardHandler?(selectedProvider)
            } else {
                dashSpendAuthHandler?(selectedProvider)
            }
        } else {
            payWithDashHandler?()
        }
    }
    
    // MARK: - ATM Specific Views
    
    private var atmButtonsView: some View {
        HStack(spacing: 5) {
            DashButton(
                text: String(localized: "Buy Dash",
                    comment: "A verb phrase, buy Dash: a menu item and screen title on the Coinbase, Uphold and Dash DEX screens, and a button on an ATM's details in Explore."),
                style: .filled,
                size: .large,
                action: payAction
            )
            .overrideBackgroundColor(Color.dash.green)
            
            if case .atm(let atm) = merchant.category, 
               atm.type == .buySell || atm.type == .sell {
                DashButton(
                    text: String(localized: "Sell Dash",
                        comment: "A verb phrase, sell Dash: a menu item on the Coinbase, Uphold and Dash DEX screens, and a button on an ATM's details in Explore."),
                    style: .filled,
                    size: .large,
                    action: { sellDashHandler?() }
                )
            }
        }
        .frame(height: 48)
    }
    
    /// Format discount percentage with appropriate decimal places
    /// - Parameter discountBasisPoints: Discount in basis points (e.g., 50 = 0.5%, 1000 = 10%)
    /// - Returns: Formatted string (e.g., "-0.5%", "-10%")
    private func formatDiscount(_ discountBasisPoints: Int) -> String {
        return PercentageFormatter.format(basisPoints: discountBasisPoints, includeSign: true)
    }

    private var separatorView: some View {
        Rectangle()
            .fill(Color.dash.primaryText.opacity(0.3))
            .frame(height: 1/UIScreen.main.scale)
    }
}

#if DEBUG
extension ExplorePointOfUse {
    static func previewBurgerKing() -> ExplorePointOfUse {
        ExplorePointOfUse(
            id: 1,
            name: "Burger King",
            category: .merchant(
                .init(
                    merchantId: "burger-king-123",
                    paymentMethod: .giftCard,
                    type: .physical,
                    deeplink: nil,
                    savingsBasisPoints: 150,
                    denominationsType: "Flexible",
                    redeemType: "in_store",
                    giftCardProviders: [
                        .init(
                            providerId: "piggycards",
                            savingsPercentage: 150,
                            denominationsType: "Flexible"
                        ),
                        .init(
                            providerId: "ctx",
                            savingsPercentage: 100,
                            denominationsType: "Flexible"
                        ),
                    ]
                )
            ),
            active: true,
            city: "Beebe",
            territory: "AR",
            address1: "206 W Center St",
            address2: nil,
            address3: nil,
            address4: nil,
            latitude: 35.0717,
            longitude: -91.8746,
            website: nil,
            phone: nil,
            logoLocation: nil,
            coverImage: nil,
            source: "preview"
        )
    }
}

#Preview("Merchant details") {
    POIDetailsView(merchant: .previewBurgerKing())
        .background(Color.dash.primaryBackground)
}
#endif
