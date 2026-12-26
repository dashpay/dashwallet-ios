//
//  VoteErrorMessage.swift
//  DashWallet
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

import Foundation
import SwiftDashSDK

/// Turns the errors a vote can fail with into one short sentence in plain
/// words. Platform's own text is never passed through: an error that is not
/// mapped here reads as the generic "try again" message.
enum VoteErrorMessage {
    /// Platform refused the vote because the masternode has spent its votes here.
    static func isNoVotesLeft(_ error: Error) -> Bool {
        guard let sdkError = error as? SDKError else { return false }
        return PlatformRefusal.of(sdkError) == .votedTooManyTimes
    }

    /// Platform's verdict on the vote itself: no votes left, the poll closed
    /// or gone, the vote already held. Nothing failed; the rule said no.
    /// `nil` for any other error.
    static func refusalByRule(_ error: Error) -> PlatformRefusal? {
        guard let refusal = PlatformRefusal.of(error) else { return nil }
        let verdicts: [PlatformRefusal] = [
            .votedTooManyTimes, .votePollNotAvailable, .votePollNotFound, .voteAlreadyPresent,
        ]
        return verdicts.contains(refusal) ? refusal : nil
    }

    /// The SDK could not confirm the broadcast: the vote may have landed.
    static func isUnconfirmed(_ error: Error) -> Bool {
        if case .stateTransitionResultUnconfirmed = error as? SDKError { return true }
        return false
    }

    static func plain(for error: Error) -> String {
        if let castError = error as? MasternodeVoteCaster.CastError {
            switch castError {
            case .authenticationCancelled, .authenticationFailed, .noNodesSelected, .sdkUnavailable:
                // The app's own sentences, already in plain words.
                return castError.errorDescription ?? generic
            case .contestClosed:
                return closed
            }
        }

        if let sdkError = error as? SDKError {
            switch sdkError {
            case .networkError, .timeout:
                return connection
            case .consensusRejection(let consensus, _):
                return message(for: PlatformRefusal(code: consensus.code))
            default:
                return generic
            }
        }

        if error is URLError {
            return connection
        }
        return generic
    }

    private static func message(for refusal: PlatformRefusal) -> String {
        switch refusal {
        case .votedTooManyTimes:
            return String(localized: "No votes left",
                comment: "Username voting: a masternode has used all 5 of its votes on this username. Dialog title, or the reason a vote was not cast.")
        case .votePollNotAvailable, .votePollNotFound:
            return closed
        case .voteAlreadyPresent:
            // A vote this device has no record of (another device, a reinstall):
            // the same refusal comes back on every try.
            return String(localized: "The vote was not cast. This masternode already holds this vote.",
                comment: "Username voting: error, this masternode already cast the same vote. Also a reason after 'Not cast — '.")
        case .voterNotFound, .incorrectVotingAddress, .incorrectVoterIdentityId:
            return String(
                localized: "The vote was not cast. This voting key does not belong to an active masternode.",
                comment: "Username voting: error, the voting key is not of an active masternode. Also a reason after 'Not cast — '.")
        default:
            return generic
        }
    }

    private static var connection: String {
        String(localized: "The vote was not cast. Check your connection and try again.", comment: "Username voting: error, a network problem. Also a reason after 'Not cast — '.")
    }

    private static var closed: String {
        String(localized: "The vote was not cast. Voting on this name has closed.",
            comment: "Username voting: error, voting on this username is over. Also a reason after 'Not cast — '.")
    }

    private static var generic: String {
        String(localized: "The vote was not cast. Please try again.",
            comment: "Username voting: error that the vote was not sent; the user can try again. Also a reason after 'Not cast — '.")
    }
}
