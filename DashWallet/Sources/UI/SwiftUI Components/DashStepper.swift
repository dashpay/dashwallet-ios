//
//  Created by Roman Chornyi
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

import SwiftUI
import DashUIKit

struct DashStepper: View {
    @Binding var count: Int
    var maxCount: Int?

    private var plusEnabled: Bool {
        guard let max = maxCount else { return true }
        return count < max
    }

    var body: some View {
        HStack(spacing: 6) {
            stepperButton(
                systemImage: "minus",
                enabled: count > 0,
                accessibilityLabel: String(localized: "Decrease quantity",
                    comment: "DashSpend › gift card amount stepper: VoiceOver label of the minus button, lowers the number of gift cards.")
            ) {
                if count > 0 { count -= 1 }
            }

            Text(verbatim: "\(count.formatted())")
                .font(.headline.weight(.semibold))
                .foregroundColor(.dash.primaryText)
                .frame(width: 30)
                .multilineTextAlignment(.center)

            stepperButton(
                systemImage: "plus",
                enabled: plusEnabled,
                accessibilityLabel: String(localized: "Increase quantity",
                    comment: "DashSpend › gift card amount stepper: VoiceOver label of the plus button, raises the number of gift cards.")
            ) {
                count += 1
            }
        }
    }

    private func stepperButton(
        systemImage: String,
        enabled: Bool,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        Image(systemImage)
            .resizable()
            .renderingMode(.template)
            .scaledToFit()
            .frame(width: 11, height: 11)
            .foregroundColor(enabled ? .dash.primaryText : Color.dash.gray300)
            .frame(width: 34, height: 34)
            .overlay(
                Circle()
                    .stroke(
                        enabled ? Color.dash.black1000Alpha8 : Color.dash.black1000Alpha5,
                        lineWidth: 1.5
                    )
            )
            .contentShape(Rectangle())
            .onTapGesture {
                guard enabled else { return }
                action()
            }
            .padding(4)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityValue(Text(verbatim: "\(count.formatted())"))
            .accessibilityHint(
                Text(
                    enabled
                        ? String(localized: "Double tap to change quantity", comment: "DashSpend › gift card amount stepper: VoiceOver hint of the quantity buttons.")
                        : String(localized: "Unavailable at this limit",
                            comment: "DashSpend › gift card amount stepper: VoiceOver hint when the quantity is at its minimum or maximum.")
                )
            )
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                guard enabled else { return }
                action()
            }
    }
}

#Preview {
    DashStepperPreview()
        .padding(20)
}

private struct DashStepperPreview: View {
    @State private var count = 0

    var body: some View {
        DashStepper(count: $count, maxCount: 5)
    }
}
