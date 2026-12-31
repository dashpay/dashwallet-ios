//
//  ServiceOverviewScreenModel.swift
//  Coinbase
//
//  Created by hadia on 27/09/2022.
//

import AuthenticationServices
import Foundation

// MARK: - ServiceOverviewScreenModelDelegate

protocol ServiceOverviewScreenModelDelegate: AnyObject {
    func didSignIn()
    func signInDidFail(error: Error)
}

// MARK: - ServiceOverviewScreenModel

@MainActor
class ServiceOverviewScreenModel {
    weak var delegate: ServiceOverviewScreenModelDelegate?

    var serviceType: Service

    private var isSigningIn = false

    init(serviceType: Service) {
        self.serviceType = serviceType
    }

    public func initiateCoinbaseAuthorization(with context: ASWebAuthenticationPresentationContextProviding) {
        guard !isSigningIn else { return }
        isSigningIn = true

        Task { [weak self] in
            defer { self?.isSigningIn = false }
            do {
                try await Coinbase.shared.signIn(with: context)
                self?.delegate?.didSignIn()
            } catch {
                self?.delegate?.signInDidFail(error: error)
            }
        }
    }

}

extension Service {

    var supportedFeatures: [SupportedFeature] {
        switch self {
        case .coinbase: return [
                SupportedFeature(serviceName:String(localized: "Buy Dash with fiat",
                    comment: "Coinbase service overview, before an account is linked: a feature in the list, buying Dash with money such as dollars or euros."),
                                 imageName:"service.BuyDashwithfiat"),

// Disable per MO-103
//                SupportedFeature(serviceName:NSLocalizedString("Buy and convert Dash with another crypto",
//                                                               comment: "Dash Service Overview"),
//                                 imageName:"service.BuyAndConvertDash"),

                SupportedFeature(serviceName:String(localized: "Transfer Dash",
                    comment: "Coinbase and Uphold screens: menu item and feature name, a verb phrase: move Dash between the service and this wallet."),
                                 imageName:"service.TransferDash",
                                 serviceSubtitle: String(localized: "Between Dash Wallet and your Coinbase account",
                                                                    comment: "Coinbase service overview, before an account is linked: subtitle of the Transfer Dash feature.")),
            ]

        case .uphold: return [
                SupportedFeature(serviceName:String(localized: "Transfer Dash",
                    comment: "Coinbase and Uphold screens: menu item and feature name, a verb phrase: move Dash between the service and this wallet."),
                                 imageName:"service.TransferDash",
                                 serviceSubtitle: String(localized: "From Uphold to your Dash Wallet",
                                                                    comment: "Uphold service overview, before an account is linked: subtitle of the Transfer Dash feature.")),
            ]
            
        case .topper: return []
        case .maya: return []
        case .swapKit: return []
        }
    }

    var entryTitle: String {
        switch self {
        case .coinbase: return String(localized: "Link your Coinbase account",
            comment: "Coinbase service overview, before an account is linked: text that invites the user to connect a Coinbase account.")
        case .uphold: return String(localized: "Link your Uphold account",
            comment: "Uphold service overview, before an account is linked: text that invites the user to connect an Uphold account.")
        case .topper: return ""
        case .maya: return ""
        case .swapKit: return ""
        }
    }

    var entryIcon: String {
        switch self {
        case .coinbase: return "service.coinbase.square"
        case .uphold: return "uphold_logo"
        case .topper: return "portal.topper"
        case .maya: return "portal.maya"
        case .swapKit: return "menu-swapkit"
        }
    }

    var serviceButtonTitle: String {
        switch self {
        case .coinbase: return String(localized: "Link Coinbase Account",
            comment: "Coinbase service overview: button, a verb phrase: connect the user's Coinbase account to this wallet.")
        case .uphold: return String(localized: "Link Uphold account", comment: "Uphold service overview: button, a verb phrase: connect the user's Uphold account to this wallet.")
        case .topper: return ""
        case .maya: return ""
        case .swapKit: return ""
        }
    }
}


// MARK: - SupportedFeature

struct SupportedFeature {
    var serviceName: String
    var imageName: String
    var serviceSubtitle: String?
}

extension ServiceOverviewScreenModel {
    static var getCoinbaseServiceEnteryPoint =
        ServiceOverviewScreenModel(serviceType:Service.coinbase)

    static var getUpholdServiceEnteryPoint =
        ServiceOverviewScreenModel(serviceType:Service.uphold)

}
