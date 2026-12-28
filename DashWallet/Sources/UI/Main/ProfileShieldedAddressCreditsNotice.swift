//
//  ProfileShieldedAddressCreditsNotice.swift
//  DashWallet
//
//  The one message of the automatic publish: when Platform refused to add the
//  shielded address because the identity's credits do not cover it. An inline
//  banner in the screen's own content (Home, My Profile): it presents nothing,
//  so it never covers or dismisses another flow's screen, alert, PIN or toast.
//  It stays until the holder closes it or it no longer applies; the device's
//  publish record keeps it across launches.
//

import Combine
import DashUIKit
import SwiftUI

#if DASHPAY
/// Whether the credits message stands for the session's identity, and its close. The message lives in the device's
/// publish record: the auto-publisher sets it on a credits refusal, and clears it when the address is read as
/// published or another identity, wallet or network becomes the session's; a wipe clears it with the record.
@MainActor
final class ProfileShieldedAddressCreditsBannerViewModel: ObservableObject {
    @Published private(set) var isShown = false

    private let record: ProfileShieldedAddressPublishRecord
    private var scope: IdentityShieldedScope?
    private var subscriptions = Set<AnyCancellable>()

    /// `scopes` sends the session's scope, its current one first.
    init(record: ProfileShieldedAddressPublishRecord, scopes: AnyPublisher<IdentityShieldedScope?, Never>,
         notificationCenter: NotificationCenter = .default) {
        self.record = record
        scopes
            .sink { [weak self] scope in
                MainActor.assumeIsolated {
                    self?.scope = scope
                    self?.refresh()
                }
            }
            .store(in: &subscriptions)
        // Posted on the queue that wrote the record (a wipe clears on its own).
        notificationCenter.publisher(for: ProfileShieldedAddressPublishRecord.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
            .store(in: &subscriptions)
    }

    /// The holder closed the message: it goes for this refusal; a later credits refusal sets it again.
    func close() {
        guard let scope else { return }
        DWLogger.log("AUTO-PUBLISH creditsMessage closed")
        record.clearCreditsMessage(scope)
        refresh()
    }

    private func refresh() {
        let shown = scope.map(record.hasCreditsMessage) ?? false
        if shown != isShown { isShown = shown }
    }

    /// The session's scope and the device's record.
    static func live() -> ProfileShieldedAddressCreditsBannerViewModel {
        let store = PlatformAddressSyncCoordinator.shared.profileShieldedAddress
        return ProfileShieldedAddressCreditsBannerViewModel(
            record: ProfileShieldedAddressPublishRecord(defaults: .standard),
            // `@Published` sends before it stores; the value sent is the new scope.
            scopes: store.$scope.eraseToAnyPublisher())
    }
}

/// The credits message in the screen's content, while it stands.
struct ProfileShieldedAddressCreditsBanner: View {
    @StateObject private var model: ProfileShieldedAddressCreditsBannerViewModel

    init(model: @autoclosure @escaping () -> ProfileShieldedAddressCreditsBannerViewModel) {
        _model = StateObject(wrappedValue: model())
    }

    var body: some View {
        if model.isShown {
            ProfileShieldedAddressCreditsBannerContent(onClose: model.close)
        }
    }
}

/// The message itself: a title, one paragraph and a close button.
struct ProfileShieldedAddressCreditsBannerContent: View {
    static var heading: String {
        String(localized: "Shielded address not added",
               comment: "Home and DashPay › My Profile › banner title: the app could not add the user's shielded address to their DashPay profile.")
    }

    static var paragraph: String {
        // TODO(MO-1236-AC-2): the text says to top up and that the publish is retried, with a Top Up action.
        // swiftlint:disable:next line_length
        String(localized: "Your identity's credits don't cover adding your shielded address to your profile. Add credits with Top Up in My Profile, then tap Publish there.",
               comment: "Home and DashPay › My Profile › banner text under 'Shielded address not added'. Credits pay Dash Platform fees; Top Up and Publish are button names.")
    }

    let onClose: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(Color.dash.orange)
                .accessibilityHidden(true)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                Text(Self.heading)
                    .font(.footnoteMedium)
                    .foregroundStyle(Color.dash.primaryText)
                    .accessibilityAddTraits(.isHeader)
                Text(Self.paragraph)
                    .font(.footnote)
                    .foregroundStyle(Color.dash.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .scaledSystemFont(size: 10, weight: .medium, relativeTo: .footnote)
                    .foregroundColor(Color.dash.secondaryText)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(String(localized: "Close",
                comment: "Home and DashPay › My Profile › shielded address credits banner: VoiceOver label of the X button that closes the banner."))
            .accessibilityIdentifier("profile_shielded_credits_banner_close")
            .padding(.top, -12)
            .padding(.trailing, -12)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.dash.secondaryBackground)
        .clipShape(.rect(cornerRadius: 16))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("profile_shielded_credits_banner")
    }
}

// MARK: - Previews

private func creditsBannerPreview() -> some View {
    ProfileShieldedAddressCreditsBannerContent(onClose: {})
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(20)
        .background(Color.dash.primaryBackground)
}

#Preview("Shown") {
    creditsBannerPreview()
}

#Preview("Shown, dark") {
    creditsBannerPreview()
        .preferredColorScheme(.dark)
}

#Preview("Shown, largest text") {
    creditsBannerPreview()
        .dynamicTypeSize(.accessibility5)
}

#Preview("Closed") {
    // No message stands for the scope: the banner takes no space.
    ProfileShieldedAddressCreditsBanner(model: ProfileShieldedAddressCreditsBannerViewModel(
        record: ProfileShieldedAddressPublishRecord(defaults: UserDefaults(suiteName: "preview.creditsBanner") ?? .standard),
        scopes: Just(nil).eraseToAnyPublisher()))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(20)
        .background(Color.dash.primaryBackground)
}
#endif
