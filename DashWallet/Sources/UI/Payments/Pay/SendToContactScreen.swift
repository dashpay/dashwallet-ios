//
//  SendToContactScreen.swift
//  DashWallet
//
//  "Send to username", step one: pick an established DashPay contact. Step
//  two is the ordinary `ExternalSendAmountScreen` — the picker sets the
//  contact on a `SendViewModel` and pushes it, so a contact is a destination
//  of the standard send flow rather than a parallel screen of its own. A
//  contact added privately is paid in the new Send instead, as from their
//  profile.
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
    /// A contact who is paid privately was chosen, with their private address
    /// as it was just read → open Send on it.
    var onPayPrivately: (ContactItem, String) -> Void

    @State private var showingAddContact = false
    /// One contact's requests are being read, so no other one can be chosen.
    @State private var isReading = false

    // The design's point sizes, scaled with Dynamic Type against the text
    // style each one stands in for. `@ScaledMetric` rather than `.font(.caption)`
    // and friends: the app module's `Font+DWStyle` redeclares those as fixed
    // sizes, so they would not scale.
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
        .disabled(isReading)
    }

    /// A contact the app cannot pay is listed with the reason, but not
    /// selectable: every send to them would fail (`ContactItem.Payability`).
    /// Dropping the row instead would read as the person having disappeared
    /// from the wallet.
    @ViewBuilder
    private func contactRow(_ item: ContactItem) -> some View {
        switch item.payability {
        case .payable:
            SendToContactRow(item: item, onSelect: { onSelect(item) })
        case .privateOnly:
            SendPrivatelyToContactRow(item: item, isReading: $isReading, onPay: { onPayPrivately(item, $0) })
        case .channelBroken:
            // Same sentence the amount step shows if the state changes
            // after a contact is already open.
            SendToContactRow(item: item, note: item.payability.unavailableMessage)
        }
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

// MARK: - Rows

/// A contact in the list. Without `onSelect` it cannot be chosen, and `note`
/// says why.
private struct SendToContactRow: View {
    let item: ContactItem
    var note: String?
    var isReading = false
    var onSelect: (() -> Void)?

    // See `SendToContactPickerScreen` for why it is not `.font(.caption)`.
    @ScaledMetric(relativeTo: .caption) private var noteSize: CGFloat = 12

    var body: some View {
        ContactsCard {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 0) {
                    ContactRow(item: item)
                    if isReading {
                        SwiftUI.ProgressView()
                            .padding(.trailing, 17)
                    }
                }
                if let note {
                    Text(note)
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
        .opacity(onSelect == nil ? 0.6 : 1)
        .contentShape(Rectangle())
        .onTapGesture { onSelect?() }
        // A stack with a tap gesture is invisible to VoiceOver: it needs the
        // button trait and one combined label. A contact that cannot be paid
        // has neither the trait nor the tap.
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(onSelect == nil ? [] : .isButton)
    }
}

/// A contact who is paid privately. A tap reads their requests once more and
/// then pays the address held, or says in the row why it cannot be paid now.
private struct SendPrivatelyToContactRow: View {
    let item: ContactItem
    @Binding var isReading: Bool
    let onPay: (String) -> Void

    @StateObject private var model: ContactPrivatePayModel
    /// Whether the last tap ended in a refusal, which `model.offer` words.
    @State private var isRefused = false

    init(item: ContactItem, isReading: Binding<Bool>, onPay: @escaping (String) -> Void) {
        self.item = item
        _isReading = isReading
        self.onPay = onPay
        _model = StateObject(wrappedValue: ContactPrivatePayModel(contactId: item.contactIdentityId))
    }

    var body: some View {
        SendToContactRow(
            item: item, note: isRefused ? model.offer.message : nil, isReading: model.isReading, onSelect: choose)
    }

    private func choose() {
        isReading = true
        Task {
            let address = await model.addressToPay()
            isReading = false
            isRefused = address == nil
            if let address { onPay(address) }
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
