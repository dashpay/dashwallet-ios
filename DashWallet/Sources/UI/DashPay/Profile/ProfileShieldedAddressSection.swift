//
//  ProfileShieldedAddressSection.swift
//  DashWallet
//
//  The «Shielded address on profile» section of My Profile: one read-only
//  status line, and Check again while the state is not known. Every read and
//  check is in the ViewModel; nothing here changes the profile.
//

import DashUIKit
import SwiftUI

struct ProfileShieldedAddressSection: View {
    let state: ProfileShieldedAddressDisplayState
    var onCheckAgain: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(ProfileShieldedAddressDisplay.Texts.title)
                .font(.caption)
                .foregroundColor(.dash.secondaryText)
            HStack(spacing: 8) {
                if state.showsProgress {
                    DashUIKit.LoadingSpinner(size: 18)
                        .accessibilityHidden(true)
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
            if state.offersCheckAgain {
                DashUIKit.DashButton(text: ProfileShieldedAddressDisplay.Texts.checkAgain, size: .small,
                                     style: .tintedBlue, action: onCheckAgain)
                    .accessibilityIdentifier("profile_shielded_check_again")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Previews

private enum PreviewStates {
    typealias Texts = ProfileShieldedAddressDisplay.Texts

    static func make(_ read: ProfileShieldedAddressReadResult?, savingProfile: Bool = false,
                     publishesByItself: Bool = true) -> ProfileShieldedAddressDisplayState {
        ProfileShieldedAddressDisplay.make(read: read, network: .testnet, savingProfile: savingProfile,
                                           publishesByItself: publishesByItself)
    }

    static func reading(_ address: ShieldedAddressReading.Address) -> ProfileShieldedAddressReadResult {
        .reading(ShieldedAddressReading(address: address, profileExists: true))
    }

    /// «Another address is published» with a fixed short form, so a preview needs no address the SDK reads.
    static func another(_ explanation: String) -> ProfileShieldedAddressDisplayState {
        ProfileShieldedAddressDisplayState(kind: .another, status: Texts.another, showsProgress: false,
                                           shortForm: "tdash1zq8k3m…x7a2lw", detailLines: [explanation],
                                           offersCheckAgain: false)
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

#Preview("Not known, largest text") {
    PreviewSection(state: PreviewStates.make(.notKnown))
        .environment(\.dynamicTypeSize, .accessibility5)
}

#Preview("Not ready") {
    PreviewSection(state: PreviewStates.make(.notReady))
}

#Preview("Not available") {
    PreviewSection(state: PreviewStates.make(.unsupported))
}

#Preview("Not published yet") {
    PreviewSection(state: PreviewStates.make(PreviewStates.reading(.none)))
}

#Preview("Not published, not by itself") {
    PreviewSection(state: PreviewStates.make(PreviewStates.reading(.none), publishesByItself: false))
}

#Preview("Published") {
    PreviewSection(state: PreviewStates.make(PreviewStates.reading(.own)))
}

#Preview("Published, dark") {
    PreviewSection(state: PreviewStates.make(PreviewStates.reading(.own)))
        .preferredColorScheme(.dark)
}

#Preview("Another") {
    PreviewSection(state: PreviewStates.another(PreviewStates.Texts.anotherExplanation))
}

#Preview("Another, own account") {
    PreviewSection(state: PreviewStates.another(PreviewStates.Texts.ownAccountExplanation))
}

#Preview("Another, largest text") {
    PreviewSection(state: PreviewStates.another(PreviewStates.Texts.anotherExplanation))
        .environment(\.dynamicTypeSize, .accessibility5)
}
