//
//  SendToContactScreen.swift
//  DashWallet
//
//  "Send to username", step one: pick an established DashPay contact. Step
//  two is the ordinary `ExternalSendAmountScreen` — the picker sets the
//  contact on a `SendViewModel` and pushes it, so a contact is a destination
//  of the standard send flow rather than a parallel screen of its own.
//

#if DASHPAY

import DashUIKit
import SwiftUI

struct SendToContactPickerScreen: View {
    @ObservedObject var viewModel: SendToContactPickerViewModel
    /// Pop back to the payments landing.
    var onBack: () -> Void
    /// A contact was chosen → push the amount step.
    var onSelect: (ContactItem) -> Void

    @State private var showingAddContact = false

    // The design's point sizes, scaled with Dynamic Type against the text
    // style each one stands in for. `@ScaledMetric` rather than `.font(.caption)`
    // and friends: the app module's `Font+DWStyle` redeclares those as fixed
    // sizes, so they would not scale.
    @ScaledMetric(relativeTo: .caption) private var noteSize: CGFloat = 12
    @ScaledMetric(relativeTo: .subheadline) private var secondarySize: CGFloat = 14
    @ScaledMetric(relativeTo: .callout) private var bodySize: CGFloat = 16
    @ScaledMetric(relativeTo: .title3) private var headlineSize: CGFloat = 20
    @ScaledMetric(relativeTo: .largeTitle) private var emptyStateIconSize: CGFloat = 72

    var body: some View {
        VStack(spacing: 0) {
            SendToContactHeader(onBack: onBack)

            if viewModel.hasNoContacts {
                emptyState
            } else {
                list
            }
        }
        .background(Color.dash.primaryBackground)
        .navigationBarHidden(true)
        .sheet(isPresented: $showingAddContact) {
            AddContactScreen(initialQuery: "")
        }
    }

    // MARK: - List

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ContactsSearchField(
                    placeholder: String(localized: "Search Contacts", comment: "Payments › Send to username: placeholder of the search field above the contact list."),
                    text: $viewModel.searchText)
                    .padding(.horizontal, 15)
                    .padding(.top, 12)
                    .padding(.bottom, 8)

                if viewModel.visibleContacts.isEmpty {
                    noMatchesNote
                } else {
                    ForEach(viewModel.visibleContacts) { item in
                        contactRow(item)
                    }
                }

                Spacer(minLength: 24)
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }

    /// A contact whose DIP-15 payment channel is permanently broken is listed
    /// but not selectable: every send on it would fail, and the flag only
    /// clears when the CONTACT sends a fresh request. Dropping the row instead
    /// would read as the person having disappeared from the wallet.
    private func contactRow(_ item: ContactItem) -> some View {
        ContactsCard {
            VStack(alignment: .leading, spacing: 0) {
                ContactRow(item: item)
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
        .opacity(item.paymentChannelBroken ? 0.6 : 1)
        .contentShape(Rectangle())
        .onTapGesture {
            guard !item.paymentChannelBroken else { return }
            onSelect(item)
        }
        // A stack with a tap gesture is invisible to VoiceOver: it needs the
        // button trait and one combined label. A broken payment channel loses
        // the trait along with the tap it already refuses.
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(item.paymentChannelBroken ? [] : .isButton)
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

    // MARK: - Empty state

    /// No established contacts at all. Paying a username needs a mutual
    /// friendship, so the only useful action here is finding someone to ask.
    private var emptyState: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "person.crop.circle.badge.plus")
                .font(.system(size: emptyStateIconSize, weight: .light)) // a11y-ignore: A11Y007 size is @ScaledMetric
                .foregroundColor(.dash.blue)
                .padding(.bottom, 12)
            Text(String(localized: "No contacts yet", comment: "DashPay: contact picker empty state headline"))
                .font(.system(size: headlineSize, weight: .bold)) // a11y-ignore: A11Y007 size is @ScaledMetric
                .foregroundColor(.dash.primaryText)
            Text(String(
                localized: "Add someone as a contact and you can pay them by username instead of an address.",
                comment: "DashPay: contact picker empty state body"))
                .font(.system(size: bodySize)) // a11y-ignore: A11Y007 size is @ScaledMetric
                .foregroundColor(.dash.secondaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 32)
            Button {
                showingAddContact = true
            } label: {
                Label(
                    String(localized: "Search for a User", comment: "Payments › Send to username: button that opens the search for a DashPay user to add as a contact."),
                    systemImage: "magnifyingglass")
                    .font(.system(size: secondarySize, weight: .semibold)) // a11y-ignore: A11Y007 size is @ScaledMetric
                    .foregroundColor(Color.dash.whiteText)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 46)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.dash.blue))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 32)
            .padding(.top, 18)
            Spacer()
            Spacer()
        }
    }
}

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
