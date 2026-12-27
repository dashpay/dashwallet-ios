//
//  Created by Andrei Ashikhmin
//  Copyright © 2024 Dash Core Group. All rights reserved.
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

import SwiftUI
import DashUIKit

public struct VerifyIdentityScreen: View {
    @State private var link: String = ""
    @State private var showCopiedToast: Bool = false
    @State private var isInputError: Bool = false
    @State private var errorText: String = ""
    @State private var canContinue: Bool = false
    @State private var confirmUsernameRequest: Bool = false
    
    /// `url`'s `maxLength` in the `identityVerify` contract.
    private static let maxURLLength = 128

    /// The requested label this proof is for. A plain string: the screen is
    /// reached both from the registration flow and from "Request details",
    /// and neither owns a `CreateUsernameViewModel` the other can see.
    let username: String
    var onConfirmed: (URL?) -> Void
    
    /// Everything above the button: the explanation, the text to post and
    /// the link field.
    private var instructions: some View {
        VStack(alignment: .leading) {
            Text(String(localized: "Verify your identity",
                comment: "Verify your identity screen: screen title. Verify = prove that the requested username is yours by publishing a link."))
                .font(.title1)
                .multilineTextAlignment(.leading)
                .lineSpacing(3)
                .foregroundColor(.dash.primaryText)

            // What publishing actually does: the link goes into a public
            // Platform document tied to this identity and name.
            Text(String(
                localized: "The link is published on Dash Platform with your identity and the name you requested. Anyone can read it, not only masternode owners.",
                comment: "Verify your identity screen: text under the title saying who can read the published proof link. Identity = the user's Dash Platform identity."))
                .font(.subhead)
                .multilineTextAlignment(.leading)
                .lineSpacing(3)
                .foregroundColor(.dash.secondaryText)

            HStack(spacing: 0) {
                let text = String(localized: "Please vote to approve my requested Dash username - \(username)",
                    comment: "Verify your identity: post text the user copies and publishes on social media to back the request. %@ = the requested username.")

                VStack(alignment: .leading, spacing: 0) {
                    Text(String(localized: "Copy text",
                        comment: "Verify your identity screen: small label above the post text, a verb: copy this text and post it. The copy button is next to it."))
                        .font(.footnote)
                        .foregroundStyle(Color.dash.secondaryText)

                    Text(text)
                        .font(.subhead)
                        .padding(.top, 2)
                }
                .padding(14)

                Spacer()

                Button(action: {
                    UIPasteboard.general.string = text
                    showCopiedToast = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                        showCopiedToast = false
                    }
                }) {
                    Image("icon_copy_outline")
                        .foregroundStyle(Color.dash.primaryText)
                        .frame(width: 40, height: 40)
                        .scaledToFit()
                }
                .padding(.trailing, 10)
            }
            .frame(maxWidth: .infinity)
            .background(Color.dash.gray400.opacity(0.13))
            .cornerRadius(10)
            .padding(.vertical, 20)

            Text(String(localized: "Prove your identity", comment: "Verify your identity screen: section title above the instruction to post the text and paste the link."))
                .font(.calloutMedium)
                .multilineTextAlignment(.leading)
                .lineSpacing(3)
                .foregroundColor(.dash.primaryText)
                .padding(.top, 8)

            Text(String(
                localized: "Make a post with the text above on a well known social media or messaging platform to verify that you are the original owner of the requested username and paste the link below",
                comment: "Verify your identity screen: instruction under 'Prove your identity'. The text above = the post text to copy; the link goes into the field below."))
                .font(.subhead)
                .multilineTextAlignment(.leading)
                .lineSpacing(3)
                .foregroundColor(.dash.secondaryText)
                .padding(.top, 1)

            TextInput(
                label: String(localized: "Paste link here", comment: "Verify your identity screen: placeholder of the field for the link to the user's public post."),
                text: $link,
                isError: isInputError
            ).padding(.top, 7)

            if isInputError {
                Text(errorText)
                    .font(.footnote)
                    .foregroundColor(.dash.red)
                    .padding(.leading, 4)
            }
        }
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            // The text scrolls and the button stays put, so with the keyboard
            // up the link field and Verify are both reachable.
            VStack(alignment: .leading, spacing: 0) {
                ScrollView {
                    instructions
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
                .scrollDismissesKeyboard(.interactively)

                DashButton(
                    text: String(localized: "Verify",
                        comment: "DashPay › Create username › Verify your identity: button, a verb: submit the link to a post proving the user owns the name."),
                    isEnabled: canContinue
                ) {
                    let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
                    
                    // The contract's own pattern is `^https?://.*`, so a
                    // link with any other scheme is rejected here rather than
                    // after a PIN prompt and a failed state transition.
                    if let url = URL(string: trimmed),
                       let scheme = url.scheme?.lowercased(),
                       scheme == "http" || scheme == "https" {
                        onConfirmed(url)
                    } else {
                        isInputError = true
                        errorText = String(localized: "Enter a link starting with http:// or https://",
                            comment: "Verify your identity: error under the link field when the link does not start with http:// or https://. Keep those two as is.")
                    }
                }
                .padding(.top, 12)
            }
            
            if showCopiedToast {
                ToastView(text: String(localized: "Copied", comment: "Shown after something is copied to the clipboard. A past participle: it has been copied."))
                    .padding(.bottom, 50)
            }
        }
        .padding()
        .onChange(of: link) { link in
            let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
            
            // 128, not a rounder number of our own: that is the `url` field's
            // `maxLength` in the `identityVerify` contract, and anything
            // longer is refused by Platform rather than by us.
            if trimmed.count > Self.maxURLLength {
                isInputError = true
                errorText = String(localized: "Maximum \(Self.maxURLLength) characters",
                    comment: "Verify your identity screen: error under the link field when the link is too long. %lld = the maximum number of characters (128).")
                canContinue = false
                return
            }
            
            isInputError = false
            errorText = ""
            canContinue = !trimmed.isEmpty
        }
    }
}
