//
//  Created by Andrei Ashikhmin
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

// MARK: - SyncingHeaderView

struct SyncingHeaderView: View {
    // `@StateObject`, not `@ObservedObject`: this is the transaction list's
    // section header, so SwiftUI re-initializes the struct on every list
    // update — and during a sync those never stop. `@ObservedObject` does not
    // own its value, so each re-init built another `SyncModelImpl`, whose
    // `init` registers with `SyncingActivityMonitor.shared` and with
    // `NotificationCenter`. Both hold it, `deinit` never ran, and the monitor
    // then called every accumulated instance on each progress tick — each one
    // republishing and invalidating this view again. A large-wallet scan
    // reached 3321 live instances that way.
    @StateObject private var model = SyncModelImpl()
    var onFilterTap: () -> Void
    var onSyncTap: () -> Void
    /// Off in the onboarding demo, whose wallet is not the one syncing.
    var showsSyncStatus = true
    
    var body: some View {
        HStack {
            Text(String(localized: "History", comment: "Home: title of the transaction list section. Noun."))
                .font(.subheadline)
                .foregroundColor(.dash.secondaryText)
            
            Spacer()
            
            if showsSyncStatus && model.state == .syncing {
                Button(action: onSyncTap) {
                    HStack(spacing: 4) {
                        Text(String(localized: "Syncing",
                            comment: "Status while the wallet or a service syncs with the network (Home sync status, balances, Buy & Sell services). Present participle."))
                            .font(.subheadline)
                        
                        if model.progress > 0 {
                            Text(String(format: "%.1f%%", model.progress * 100.0))
                                .font(.body)
                                .fontWeight(.medium)
                        }
                    }
                    .foregroundColor(.dash.primaryText)
                }
            }
            
            DashButton(
                text: String(localized: "Filter", comment: "Home › transaction history header: button, a verb: filter the list of transactions. Keep it short: a small button."),
                trailingIcon: .custom("icon_filter_button"),
                style: .plain,
                size: .small,
                stretch: false,
                action: onFilterTap
            ).overrideForegroundColor(.dash.blue)
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .background(Color.dash.primaryBackground)
    }
}
