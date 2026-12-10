//
//  Copyright © 2026 Dash Core Group. All rights reserved.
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

import DashUIKit
import SwiftUI

// MARK: - ServiceOverviewView

struct ServiceOverviewView: View {
    @ObservedObject var viewModel: ServiceOverviewViewModel

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Image(viewModel.iconName)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 64, height: 64)
                        .accessibilityHidden(true)

                    Text(viewModel.title)
                        .dashFont(.title2)
                        .foregroundColor(Color.dash.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)

                    VStack(alignment: .leading, spacing: 24) {
                        ForEach(viewModel.features, id: \.serviceName) { feature in
                            FeatureRow(feature: feature)
                        }
                    }
                    .padding(.top, 10)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            DashUIKit.DashButton(
                text: viewModel.buttonTitle,
                isLoading: viewModel.isLinking,
                fillsWidth: true,
                size: .large,
                style: .filledBlue,
                action: { viewModel.link() }
            )
            .padding(.horizontal, 20)
            .padding(.vertical, 20)
        }
        .background(Color.dash.secondaryBackground.ignoresSafeArea())
    }
}

// MARK: - FeatureRow

private struct FeatureRow: View {
    let feature: SupportedFeature

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(feature.imageName)
                .resizable()
                .scaledToFit()
                .frame(width: 30, height: 30)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(feature.serviceName)
                    .dashFont(.subheadMedium)
                    .foregroundColor(Color.dash.primaryText)

                if let subtitle = feature.serviceSubtitle {
                    Text(subtitle)
                        .dashFont(.footnote)
                        .foregroundColor(Color.dash.secondaryText)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

#if DEBUG
#Preview {
    ServiceOverviewView(viewModel: ServiceOverviewViewModel(service: .coinbase))
}

#Preview("Large type") {
    ServiceOverviewView(viewModel: ServiceOverviewViewModel(service: .coinbase))
        .environment(\.dynamicTypeSize, .accessibility2)
}
#endif
