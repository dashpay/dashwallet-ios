//
//  Created by tkhp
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

final class ActivePaymentMethodView: UIView {
    private var paymentMethodTitleLabel: UILabel!
    private var paymentMethodValueLabel: UILabel!
    private var chevronView: UIView!

    override init(frame: CGRect) {
        super.init(frame: frame)

        configureHierarchy()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)

        configureHierarchy()
    }

    public func update(with paymentMethod: CoinbasePaymentMethod?) {
        guard let paymentMethod else {
            paymentMethodTitleLabel.text = String(localized: "No payment methods",
                comment: "Coinbase › Buy Dash: shown in place of the payment method when the Coinbase account has none.")
            paymentMethodValueLabel.text = nil
            return
        }

        paymentMethodTitleLabel.text = paymentMethod.type.displayString
        paymentMethodValueLabel.text = paymentMethod.name
    }

    public func setChevronButtonHidden(_ isHidden: Bool) {
        chevronView.isHidden = isHidden
    }

    private func configureHierarchy() {
        backgroundColor = .dw_background()
        layer.cornerRadius = 10

        let titleLabel = UILabel()
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.textColor = .dw_label()
        titleLabel.text = String(localized: "Pay with", comment: "Coinbase › Buy Dash: label above the selected payment method.")
        addSubview(titleLabel)

        let trailingStackView = UIStackView()
        trailingStackView.translatesAutoresizingMaskIntoConstraints = false
        trailingStackView.spacing = 10
        trailingStackView.axis = .horizontal
        addSubview(trailingStackView)

        let paymentMethodStackView = UIStackView()
        paymentMethodStackView.translatesAutoresizingMaskIntoConstraints = false
        paymentMethodStackView.spacing = 3
        paymentMethodStackView.axis = .horizontal
        trailingStackView.addArrangedSubview(paymentMethodStackView)

        paymentMethodTitleLabel = UILabel()
        paymentMethodTitleLabel.textColor = .dw_label()
        paymentMethodTitleLabel.isHidden = true
        paymentMethodStackView.addArrangedSubview(paymentMethodTitleLabel)

        paymentMethodValueLabel = UILabel()
        paymentMethodValueLabel.textColor = .dw_secondaryText()
        paymentMethodStackView.addArrangedSubview(paymentMethodValueLabel)

        chevronView = UIImageView(image: UIImage(systemName: "chevron.right"))
        chevronView.translatesAutoresizingMaskIntoConstraints = false
        chevronView.tintColor = .dw_secondaryText()
        trailingStackView.addArrangedSubview(chevronView)

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 15),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            trailingStackView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -15),
            trailingStackView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
}
