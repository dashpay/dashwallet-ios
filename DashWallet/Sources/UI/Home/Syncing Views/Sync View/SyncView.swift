//
//  Created by PT
//  Copyright © 2023 Dash Core Group. All rights reserved.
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

// MARK: - SyncViewDelegate

protocol SyncViewDelegate: AnyObject {
    func syncViewRetryButtonAction(_ view: SyncView)
}

// MARK: - SyncView

final class SyncView: UIView {
    weak var delegate: SyncViewDelegate?

    var hasNetwork: Bool {
        model.networkStatus == .online
    }

    var syncState: SyncingActivityMonitor.State {
        model.state
    }

    var viewStateSeeingBlocks = false

    @IBOutlet var roundedView: UIView!
    @IBOutlet var titleLabel: UILabel!
    @IBOutlet var descriptionLabel: UILabel!
    @IBOutlet var percentLabel: UILabel!
    @IBOutlet var retryButton: UIButton!
    @IBOutlet var progressView: ProgressView!

    internal lazy var model: SyncModel = SyncModelImpl()

    override init(frame: CGRect) {
        super.init(frame: frame)
    }

    required init?(coder aDecoder: NSCoder) {
        super.init(coder: aDecoder)
    }

    private func commonInit() {
        backgroundColor = UIColor.dw_secondaryBackground()

        titleLabel.font = UIFont.dw_font(forTextStyle: .subheadline)
        descriptionLabel.font = UIFont.dw_font(forTextStyle: .footnote)
        percentLabel.font = UIFont.dw_font(forTextStyle: .title1)
        viewStateSeeingBlocks = false

        let tapGestureRecognizer = UITapGestureRecognizer(target: self, action: #selector(changeSeeBlocksStateAction(_:)))
        roundedView.addGestureRecognizer(tapGestureRecognizer)

        model.networkStatusDidChange = { [weak self] _ in
            self?.updateView()
        }

        model.progressDidChange = { [weak self] progress in
            self?.set(progress: Float(progress), animated: true)
        }

        model.stateDidChage = { [weak self] _ in
            self?.updateView()
        }
    }

    private func set(progress: Float, animated: Bool) {
        percentLabel.text = String(format: "%.1f%%", progress * 100.0)
        progressView.setProgress(progress, animated: animated)

        if viewStateSeeingBlocks && syncState == .syncing {
            updateUIForViewStateSeeingBlocks()
        }
    }

    func updateUIForViewStateSeeingBlocks() {
        if syncState == .syncing || syncState == .syncDone {
            if viewStateSeeingBlocks {
                let snapshot = SyncingActivityMonitor.shared.snapshot
                switch snapshot.kind {
                case .headers, .filterHeaders, .filters:
                    descriptionLabel.text = String(format: String(localized: "header #%d of %d",
                        comment: "Home › sync status: progress line. Header = a block header. First %d = the header reached, second %d = the latest block number."),
                        snapshot.lastTerminalBlockHeight, snapshot.estimatedBlockHeight)
                case .masternodes:
                    descriptionLabel.text = String(
                        format: String(localized: "masternode list #%d of %d",
                            comment: "Home › sync status: progress line. Masternode list = a list of Dash network servers. First %d = lists received, second %d = the total."),
                        snapshot.masternodeListsReceived,
                        snapshot.masternodeListsTotal)
                default:
                    descriptionLabel.text = String(format: String(localized: "block #%d of %d",
                        comment: "Home › sync status: sync progress line. First %d = the block number reached, second %d = the latest block number."),
                        snapshot.lastSyncBlockHeight, snapshot.estimatedBlockHeight)
                }
            }
            else {
                descriptionLabel.text = String(localized: "with Dash blockchain",
                    comment: "Home › sync status: second line under 'Syncing' (as in 'Syncing with Dash blockchain').")
            }
        }
    }

    @objc
    func changeSeeBlocksStateAction(_ sender: Any) {
        viewStateSeeingBlocks.toggle()
        updateUIForViewStateSeeingBlocks()
    }

    @IBAction
    func retryButtonAction(_ sender: Any) {
        model.forceStartSyncingActivity()

        delegate?.syncViewRetryButtonAction(self)
    }

    override func awakeFromNib() {
        super.awakeFromNib()

        commonInit()
        updateView()
    }
}

extension SyncView {
    private func updateView() {
        switch syncState {
        case .syncing, .syncDone:
            roundedView.backgroundColor = UIColor.dw_background()
            percentLabel.isHidden = false
            retryButton.isHidden = true
            progressView.isHidden = false
            titleLabel.text = String(localized: "Syncing",
                comment: "Status while the wallet or a service syncs with the network (Home sync status, balances, Buy & Sell services). Present participle.")
            updateUIForViewStateSeeingBlocks()

        case .syncFailed:
            roundedView.backgroundColor = UIColor.dw_background()
            percentLabel.isHidden = true
            retryButton.tintColor = UIColor.dw_red()
            retryButton.isHidden = false
            progressView.isHidden = false
            titleLabel.text = String(localized: "Sync Failed", comment: "Home › sync status: title when the wallet could not sync with the network.")
            descriptionLabel.text = String(localized: "Please try again",
                comment: "Error description under a failure title (sync failed, authentication failed), asking the user to try again.")
        default:
            break
        }

        if hasNetwork {
            titleLabel.textColor = UIColor.dw_secondaryText()
            descriptionLabel.textColor = UIColor.dw_quaternaryText()
        } else {
            titleLabel.textColor = UIColor.dw_lightTitle()
            descriptionLabel.textColor = UIColor.dw_lightTitle()

            roundedView.backgroundColor = UIColor.dw_red()
            percentLabel.isHidden = true
            retryButton.tintColor = UIColor.dw_background()
            retryButton.isHidden = false
            progressView.isHidden = true
            titleLabel.text = String(localized: "Unable to connect", comment: "Home › sync status: title when the wallet cannot connect to the network.")
            descriptionLabel.text = String(localized: "Check your connection",
                comment: "Home › sync status: description under 'Unable to connect', asking the user to check the internet connection.")
        }
    }
}
