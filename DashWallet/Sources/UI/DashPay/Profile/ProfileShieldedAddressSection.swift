//
//  ProfileShieldedAddressSection.swift
//  DashWallet
//
//  The «Shielded address on profile» section of My Profile. Renders a display
//  state and forwards taps; every read, check and write is in the ViewModel
//  and the store.
//

import DashUIKit
import SwiftUI

struct ProfileShieldedAddressSection: View {
    let state: ProfileShieldedAddressDisplayState
    var onAction: (ProfileShieldedAddressSectionAction) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(ProfileShieldedAddressDisplay.Texts.title)
                .font(.caption)
                .foregroundColor(.dash.secondaryText)
            HStack(spacing: 8) {
                if state.showsProgress {
                    DashUIKit.LoadingSpinner(size: 18)
                }
                Text(state.status)
                    .font(.body)
                    .foregroundColor(.dash.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("profile_shielded_status")
            }
            if let shortForm = state.shortForm {
                Text(shortForm)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.dash.primaryText)
                    .accessibilityIdentifier("profile_shielded_short_form")
            }
            ForEach(Array(state.detailLines.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.caption)
                    .foregroundColor(.dash.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !state.actions.isEmpty {
                // Side by side when they fit; stacked at the largest text sizes.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { actionButtons }
                    VStack(alignment: .leading, spacing: 8) { actionButtons }
                }
            }
            if let outcome = state.outcomeLine {
                DashUIKit.SystemMessageView(title: outcome)
                    .accessibilityIdentifier("profile_shielded_outcome")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var actionButtons: some View {
        ForEach(state.actions, id: \.self) { action in
            // `isEnabled:` dims the button and blocks its tap; VoiceOver reads it as dimmed.
            DashUIKit.DashButton(text: Self.title(action), isEnabled: state.isUsable(action), size: .small,
                                 style: Self.style(action)) {
                onAction(action)
            }
            .accessibilityIdentifier(Self.identifier(action))
        }
    }

    private static func title(_ action: ProfileShieldedAddressSectionAction) -> String {
        switch action {
        case .publish: ProfileShieldedAddressDisplay.Texts.publish
        case .remove, .confirmRemove: ProfileShieldedAddressDisplay.Texts.remove
        case .replace, .confirmReplace: ProfileShieldedAddressDisplay.Texts.replace
        case .cancel: ProfileShieldedAddressDisplay.Texts.cancel
        case .checkAgain: ProfileShieldedAddressDisplay.Texts.checkAgain
        }
    }

    private static func style(_ action: ProfileShieldedAddressSectionAction) -> DashUIKit.DashButtonStyle {
        switch action {
        case .confirmRemove: .tintedRed
        case .publish, .remove, .replace, .confirmReplace, .cancel, .checkAgain: .tintedBlue
        }
    }

    private static func identifier(_ action: ProfileShieldedAddressSectionAction) -> String {
        switch action {
        case .publish: "profile_shielded_publish"
        case .remove: "profile_shielded_remove"
        case .replace: "profile_shielded_replace"
        case .confirmRemove: "profile_shielded_confirm_remove"
        case .confirmReplace: "profile_shielded_confirm_replace"
        case .cancel: "profile_shielded_cancel"
        case .checkAgain: "profile_shielded_check_again"
        }
    }
}

// MARK: - Previews

private enum PreviewStates {
    typealias Texts = ProfileShieldedAddressDisplay.Texts

    static let shortForm = "tdash1zq8k3m…x7a2lw"

    static func make(_ read: ProfileShieldedAddressReadResult?, store: ProfileShieldedAddressScopeState = .idle,
                     confirmation: ProfileShieldedAddressConfirmation? = nil,
                     outcome: ProfileShieldedAddressOutcome? = nil,
                     savingProfile: Bool = false) -> ProfileShieldedAddressDisplayState {
        ProfileShieldedAddressDisplay.make(store: store, read: read, confirmation: confirmation, outcome: outcome,
                                           network: .testnet, savingProfile: savingProfile)
    }

    static func reading(_ address: ShieldedAddressReading.Address, profile: Bool = true,
                        otherFields: Bool = true) -> ProfileShieldedAddressReadResult {
        .reading(ShieldedAddressReading(address: address, profileExists: profile, hasOtherFields: otherFields))
    }

    /// «Another address is published» with a fixed short form, so a preview needs no address the SDK reads.
    static func another(details: [String], actions: [ProfileShieldedAddressSectionAction],
                        disabled: Set<ProfileShieldedAddressSectionAction> = [],
                        outcome: String? = nil) -> ProfileShieldedAddressDisplayState {
        ProfileShieldedAddressDisplayState(kind: .another, status: Texts.another, showsProgress: false,
                                           shortForm: shortForm, detailLines: details, actions: actions,
                                           disabledActions: disabled, outcomeLine: outcome)
    }
}

private struct PreviewSection: View {
    let state: ProfileShieldedAddressDisplayState

    var body: some View {
        ScrollView {
            ProfileShieldedAddressSection(state: state)
                .padding(20)
        }
        .background(Color.dash.primaryBackground)
    }
}

#Preview("Checking") {
    PreviewSection(state: PreviewStates.make(nil))
}

#Preview("Updating the profile") {
    PreviewSection(state: PreviewStates.make(nil, savingProfile: true))
}

#Preview("Updating the profile, largest text") {
    PreviewSection(state: PreviewStates.make(nil, savingProfile: true))
        .environment(\.dynamicTypeSize, .accessibility5)
}

#Preview("Not known") {
    PreviewSection(state: PreviewStates.make(.notKnown))
}

#Preview("Not ready") {
    PreviewSection(state: PreviewStates.make(.notReady))
}

#Preview("Not available") {
    PreviewSection(state: PreviewStates.make(.unsupported))
}

#Preview("Not published") {
    PreviewSection(state: PreviewStates.make(PreviewStates.reading(.none)))
}

#Preview("Not published, nothing else") {
    PreviewSection(state: PreviewStates.make(PreviewStates.reading(.none, profile: false, otherFields: false)))
}

#Preview("Published") {
    PreviewSection(state: PreviewStates.make(PreviewStates.reading(.own)))
}

#Preview("Confirm remove, own") {
    PreviewSection(state: PreviewStates.make(PreviewStates.reading(.own), confirmation: .remove))
}

#Preview("Published, only field") {
    PreviewSection(state: PreviewStates.make(PreviewStates.reading(.own, otherFields: false)))
}

#Preview("Another") {
    PreviewSection(state: PreviewStates.another(details: [PreviewStates.Texts.anotherExplanation],
                                                actions: [.replace, .remove]))
}

#Preview("Another, only field") {
    PreviewSection(state: PreviewStates.another(
        details: [PreviewStates.Texts.anotherExplanation, PreviewStates.Texts.onlyField], actions: [.replace, .remove],
        disabled: [.remove]))
}

#Preview("Confirm replace") {
    PreviewSection(state: PreviewStates.another(
        details: PreviewStates.Texts.notice + PreviewStates.Texts.confirmReplace, actions: [.confirmReplace, .cancel]))
}

#Preview("Confirm remove, another") {
    PreviewSection(state: PreviewStates.another(details: PreviewStates.Texts.confirmRemoveAnother,
                                                actions: [.confirmRemove, .cancel]))
}

#Preview("Writing") {
    PreviewSection(state: PreviewStates.make(PreviewStates.reading(.none), store: .writing(.holder(.publish))))
}

#Preview("Updating the profile, automatic write") {
    PreviewSection(state: PreviewStates.make(nil, store: .writing(.automatic), savingProfile: true))
}

#Preview("Unconfirmed") {
    PreviewSection(state: PreviewStates.make(PreviewStates.reading(.none), store: .unconfirmed(target: .own)))
}

#Preview("Unconfirmed, dark") {
    PreviewSection(state: PreviewStates.make(PreviewStates.reading(.none), store: .unconfirmed(target: .own)))
        .preferredColorScheme(.dark)
}

#Preview("Outcome: changed meanwhile") {
    PreviewSection(state: PreviewStates.make(PreviewStates.reading(.own), outcome: .notSent(.stateChanged)))
}

#Preview("Outcome: could not be checked") {
    PreviewSection(state: PreviewStates.make(.notKnown, outcome: .notSent(.couldNotCheck)))
}

#Preview("Outcome: credits") {
    PreviewSection(state: PreviewStates.make(PreviewStates.reading(.none), outcome: .refusedCredits))
}

#Preview("Outcome: refused") {
    PreviewSection(state: PreviewStates.make(PreviewStates.reading(.own), outcome: .refused))
}

#Preview("Outcome: another change being written") {
    PreviewSection(state: PreviewStates.make(PreviewStates.reading(.none), outcome: .notSent(.anotherWriteInFlight)))
}

#Preview("Confirm replace, largest text") {
    PreviewSection(state: PreviewStates.another(
        details: PreviewStates.Texts.notice + PreviewStates.Texts.confirmReplace, actions: [.confirmReplace, .cancel]))
        .environment(\.dynamicTypeSize, .accessibility5)
}

#Preview("Another, largest text") {
    PreviewSection(state: PreviewStates.another(details: [PreviewStates.Texts.anotherExplanation],
                                                actions: [.replace, .remove]))
        .environment(\.dynamicTypeSize, .accessibility5)
}

#Preview("Not published, largest text") {
    PreviewSection(state: PreviewStates.make(PreviewStates.reading(.none, profile: false, otherFields: false)))
        .environment(\.dynamicTypeSize, .accessibility5)
}
