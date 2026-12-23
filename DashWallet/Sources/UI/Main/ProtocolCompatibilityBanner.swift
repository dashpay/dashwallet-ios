import Combine
import SwiftUI
import SwiftDashSDK

/// The app's page in the App Store.
enum AppStorePage {
    static let url = URL(string: "https://apps.apple.com/app/dash-wallet/id1206647026")!
}

@MainActor
final class ProtocolCompatibilityBannerViewModel: ObservableObject {
    @Published private(set) var snapshot: ProtocolVersionInfo?
    private var subscription: AnyCancellable?

    init(controller: WalletProtocolCompatibilityController) {
        snapshot = controller.snapshot
        subscription = controller.$snapshot.sink { [weak self] in self?.snapshot = $0 }
    }

    var message: String? {
        guard snapshot?.newerProtocolAvailable == true else { return nil }
        return String(localized: "The network uses a newer protocol than this version of the app. Check for available updates.",
            comment: "Home: banner message when the Dash network runs a newer protocol version than this app supports.")
    }

    var updateURL: URL? {
        AppStorePage.url
    }

}

struct ProtocolCompatibilityBanner: View {
    @StateObject private var model: ProtocolCompatibilityBannerViewModel
    @Environment(\.openURL) private var openURL

    init(controller: WalletProtocolCompatibilityController) {
        _model = StateObject(wrappedValue: ProtocolCompatibilityBannerViewModel(controller: controller))
    }

    var body: some View {
        Group {
            if let message = model.message {
                VStack(alignment: .leading, spacing: 8) {
                    Text(message)
                        .font(.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                    if let url = model.updateURL {
                        Button(String(localized: "Check for available updates",
                            comment: "Home › protocol update banner: button that opens the App Store page of the app to look for a newer version.")) {
                            openURL(url)
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityElement(children: .contain)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
