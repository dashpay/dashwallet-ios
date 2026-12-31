//
//  SendToContactScreen.swift
//  DashWallet
//
//  "Send to username", step one: pick a DashPay contact, or anyone else the
//  username search finds. A pick opens the pay choice; the amount step it
//  leads to is the standard send flow's (`ExternalSendAmountScreen` for Core,
//  `SendAmountScreen` for Shielded), so a username is a destination of that
//  flow rather than a parallel screen.
//

#if DASHPAY

import Combine
import DashUIKit
import SwiftUI

struct SendToContactPickerScreen: View {
    @ObservedObject var viewModel: SendToContactPickerViewModel
    /// Pop back to the payments landing.
    var onBack: () -> Void
    /// A contact was chosen → open the pay choice.
    var onSelect: (PickedContact) -> Void
    /// Someone who is not a contact was picked from the search.
    var onSelectUser: (UsernameSearch.Found) -> Void

    // The design's point sizes, scaled with Dynamic Type against the text
    // style each one stands in for. `@ScaledMetric` rather than `.font(.caption)`
    // and friends: the app module's `Font+DWStyle` redeclares those as fixed
    // sizes, so they would not scale.
    @ScaledMetric(relativeTo: .caption) private var noteSize: CGFloat = 12
    @ScaledMetric(relativeTo: .subheadline) private var secondarySize: CGFloat = 14

    var body: some View {
        VStack(spacing: 0) {
            SendToContactHeader(onBack: onBack)

            list
        }
        .background(Color.dash.primaryBackground)
        .navigationBarHidden(true)
    }

    // MARK: - List

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ContactsSearchField(
                    // swiftlint:disable:next line_length
                    placeholder: String(localized: "Search by username", comment: "Payments › Send to username: placeholder of the search field, which finds contacts and every other username."),
                    text: $viewModel.searchText)
                    .padding(.horizontal, 15)
                    .padding(.top, 12)
                    .padding(.bottom, 8)

                if viewModel.hasNoContacts {
                    if viewModel.others == .none { searchOnlyHint }
                } else if viewModel.visibleContacts.isEmpty {
                    // Once everyone is searched, the group below says what was found.
                    if viewModel.others == .hint { noMatchesNote }
                } else {
                    ForEach(viewModel.visibleContacts) { item in
                        contactRow(item)
                    }
                }

                OtherUsersSection(state: viewModel.others, onSelect: onSelectUser,
                                  onRetry: viewModel.retrySearch)

                Spacer(minLength: 24)
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }

    /// A contact whose DIP-15 payment channel is permanently broken keeps the notice, since Core cannot reach it;
    /// its pay choice offers Shielded only (pay-any-username AC-10).
    private func contactRow(_ picked: PickedContact) -> some View {
        let item = picked.item
        return
        ContactsCard {
            VStack(alignment: .leading, spacing: 0) {
                ContactRow(item: item, wraps: true)
                if item.paymentChannelBroken {
                    // Same sentence the amount step shows if the flag arrives
                    // after a contact is already open.
                    Text(SendViewModel.contactPaymentsUnavailableMessage)
                        .font(.system(size: noteSize)) // a11y-ignore: A11Y007 size is @ScaledMetric
                        .foregroundColor(.dashGolden)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 17)
                        .padding(.bottom, 12)
                }
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture { onSelect(picked) }
        // A stack with a tap gesture is invisible to VoiceOver: it needs the
        // button trait and one combined label.
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    private var noMatchesNote: some View {
        Text(String(localized: "No contacts match “\(viewModel.trimmedSearchText)”",
            comment: "Payments › Send to username: note when the search finds no contact. %@ = the text the user typed."))
            .font(.system(size: secondarySize)) // a11y-ignore: A11Y007 size is @ScaledMetric
            .foregroundColor(.dash.secondaryText)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 32)
            .padding(.vertical, 28)
    }

    /// Nothing typed and no contact to list: a payer without a username, or one with no contacts yet.
    private var searchOnlyHint: some View {
        Text(String(localized: "Type a username to find who to pay",
                    comment: "Payments › Send to username: hint under the search field when there is no contact to list."))
            .font(.system(size: secondarySize)) // a11y-ignore: A11Y007 size is @ScaledMetric
            .foregroundColor(.dash.secondaryText)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 32)
            .padding(.vertical, 28)
    }
}

// MARK: - Other users

// Each localised string and its comment stay on one line, as in the rest of the screen.
// swiftlint:disable line_length

/// Everyone else the typed text finds, under the contacts, so a contact row never moves when they arrive (AC-02).
private struct OtherUsersSection: View {
    let state: SendToContactPickerViewModel.Others
    let onSelect: (UsernameSearch.Found) -> Void
    let onRetry: () -> Void

    var body: some View {
        switch state {
        case .none:
            EmptyView()
        case .hint:
            note(String(localized: "Type at least 3 characters to search everyone", comment: "Payments › Send to username: note under the contacts while one or two characters are typed."))
        case .searching:
            heading
            HStack(spacing: 8) {
                SwiftUI.ProgressView()
                Text(String(localized: "Searching…", comment: "Payments › Send to username: the search of all usernames is running."))
                    .dashFont(.subhead)
                    .foregroundColor(Color.dash.secondaryText)
            }
            .padding(.vertical, 12)
            .accessibilityElement(children: .combine)
        case let .users(users, hasMore):
            heading
            ForEach(users, id: \.self) { user in row(user) }
            if hasMore {
                note(String(localized: "Type more to narrow the list", comment: "Payments › Send to username: note under the found users, there are more than the list shows."))
            }
        case .noOthers:
            heading
            note(String(localized: "No other users found", comment: "Payments › Send to username: the search found nobody besides the matching contacts."))
        case .nobody:
            heading
            note(String(localized: "No username found", comment: "Payments › Send to username: neither a contact nor another user matches."))
        case .failed:
            heading
            note(String(localized: "Couldn't search", comment: "Payments › Send to username: the search of all usernames failed or took too long."))
            DashUIKit.DashButton(
                text: String(localized: "Try again", comment: "Payments › Send to username: button that repeats the failed search."),
                size: .small,
                style: .tintedBlue,
                action: onRetry)
        }
    }

    private var heading: some View {
        Text(String(localized: "Other users", comment: "Payments › Send to username: heading above the users who are not contacts."))
            .dashFont(.footnoteMedium)
            .foregroundColor(Color.dash.tertiaryText)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 32)
            .padding(.top, 14)
            .padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .dashFont(.subhead)
            .foregroundColor(Color.dash.secondaryText)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 32)
            .padding(.vertical, 12)
    }

    private func row(_ user: UsernameSearch.Found) -> some View {
        ContactsCard {
            HStack(spacing: 10) {
                ContactAvatarView(title: user.username, avatarURL: nil, identitySeed: user.identityId)
                    .padding(.leading, 17)
                // In full: a long name wraps instead of being cut.
                Text(user.username.withoutDashSuffix)
                    .dashFont(.subheadMedium)
                    .foregroundColor(Color.dash.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
            }
            .frame(minHeight: 70)
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture { onSelect(user) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

#if DEBUG

@MainActor
private func previewOthers(_ state: SendToContactPickerViewModel.Others) -> some View {
    ScrollView {
        OtherUsersSection(state: state, onSelect: { _ in }, onRetry: {})
    }
    .background(Color.dash.primaryBackground)
}

private func previewContact(_ idByte: UInt8, _ username: String, brokenChannel: Bool = false) -> ContactItem {
    ContactItem(
        contactIdentityId: Data(repeating: idByte, count: 32), relationship: .established, username: username,
        profileDisplayName: nil, alias: nil, note: nil, isHidden: false, paymentChannelBroken: brokenChannel,
        avatarURL: nil, publicMessage: nil, createdAt: Date(timeIntervalSince1970: 0),
        incomingCreatedAt: nil, outgoingCreatedAt: nil)
}

private let previewUsers = [
    UsernameSearch.Found(identityId: Data(repeating: 1, count: 32), username: "alice.dash"),
    UsernameSearch.Found(identityId: Data(repeating: 2, count: 32),
                         username: "alexandria-montgomery-wellington-of-the-shores.dash")
]

#Preview("Search only, nothing typed") {
    SendToContactPickerScreen(
        viewModel: SendToContactPickerViewModel(contacts: Just([]).eraseToAnyPublisher()),
        onBack: {}, onSelect: { _ in }, onSelectUser: { _ in })
}
#Preview("Contacts, one with a broken Core channel") {
    SendToContactPickerScreen(
        viewModel: SendToContactPickerViewModel(
            contacts: Just([previewContact(1, "alice"), previewContact(2, "bob", brokenChannel: true)])
                .eraseToAnyPublisher(),
            payer: { .registered }),
        onBack: {}, onSelect: { _ in }, onSelectUser: { _ in })
}
#Preview("Search only, results") { previewOthers(.users(previewUsers, hasMore: false)) }
#Preview("Fewer than 3") { previewOthers(.hint) }
#Preview("Searching") { previewOthers(.searching) }
#Preview("Results") { previewOthers(.users(previewUsers, hasMore: false)) }
#Preview("More than one page") { previewOthers(.users(previewUsers, hasMore: true)) }
#Preview("No other users") { previewOthers(.noOthers) }
#Preview("Nobody found") { previewOthers(.nobody) }
#Preview("Search failed") { previewOthers(.failed) }
#Preview("Results, largest text size") {
    previewOthers(.users(previewUsers, hasMore: true)).environment(\.dynamicTypeSize, .accessibility5)
}

#endif

// swiftlint:enable line_length

// MARK: - Shared chrome

/// Back-chevron + "Send" title. The design system's bar rather than the UIKit
/// one, so the glyph and its ring are the `navigationbar-*` assets — the same
/// chrome the address-send steps draw.
private struct SendToContactHeader: View {
    var onBack: () -> Void

    var body: some View {
        DashUIKit.NavigationBar(
            leading: {
                DashUIKit.NavigationBarElement.back.button(action: onBack)
            },
            central: {
                Text(String(localized: "Send", comment: "Payments › Send to username: screen title in the navigation bar. Verb."))
                    .dashFont(.subheadMedium)
                    .foregroundColor(Color.dash.primaryText)
            })
    }
}

#endif
