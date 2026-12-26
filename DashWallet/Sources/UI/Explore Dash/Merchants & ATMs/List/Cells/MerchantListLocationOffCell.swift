//
//  Created by Pavel Tikhonenko
//  Copyright © 2022 Dash Core Group. All rights reserved.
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

import UIKit

class MerchantListLocationOffCell: UITableViewCell {
    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        configureHierarchy()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc
    func openSettingsAction() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            if UIApplication.shared.canOpenURL(url) {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            }
        }
    }

    func configureHierarchy() {
        let stackView = UIStackView()
        stackView.translatesAutoresizingMaskIntoConstraints = false
        stackView.axis = .vertical
        stackView.spacing = 10
        contentView.addSubview(stackView)

        let label = UILabel()
        label.translatesAutoresizingMaskIntoConstraints = false
        label.numberOfLines = 0
        label.textAlignment = .center
        label.text = String(localized: "Grant GPS permissions so we can show you locations near you.",
            comment: "Explore › Where to Spend: text shown when the app may not use the location. GPS = the phone's location service.")
        stackView.addArrangedSubview(label)

        let button = UIButton(type: .custom)
        button.setTitle(String(localized: "Manage GPS Permission",
            comment: "Explore › Where to Spend: button that opens the app's location setting. GPS = the phone's location service."), for: .normal)
        button.setTitleColor(UIColor.dw_dashBlue(), for: .normal)
        button.addTarget(self, action: #selector(openSettingsAction), for: .touchUpInside)
        stackView.addArrangedSubview(button)

        NSLayoutConstraint.activate([
            stackView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 25),
            stackView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -25),

            stackView.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
        ])
    }
}
