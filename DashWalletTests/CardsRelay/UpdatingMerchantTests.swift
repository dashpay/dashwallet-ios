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

@testable import dashpay
import XCTest

final class UpdatingMerchantTests: XCTestCase {
    /// Replacing a merchant's denominations (the CTX token refresh) keeps what the explore read noted about
    /// the CardsRelay entries it collapsed.
    func testUpdatingDenominationsKeepsTheDuplicateNote() throws {
        var merchant = ExplorePointOfUse.Merchant(merchantId: "m", paymentMethod: .giftCard, type: .online,
                                                  deeplink: nil, savingsBasisPoints: 0, denominationsType: "Fixed",
                                                  denominations: [], redeemType: nil, giftCardProviders: [])
        let note = CardsRelayEntryPicker.DuplicateNote(keptKind: .range, keptIsEnabled: true, droppedCount: 1)
        merchant.duplicateNote = note
        let place = ExplorePointOfUse(id: 1, name: "Place", category: .merchant(merchant), active: true,
                                      city: nil, territory: nil, address1: nil, address2: nil, address3: nil,
                                      address4: nil, latitude: nil, longitude: nil, website: nil, phone: nil,
                                      logoLocation: nil, coverImage: nil, source: nil)

        let updated = place.updatingMerchant(denominationsType: "Fixed", denominations: [10, 25])

        let updatedMerchant = try XCTUnwrap(updated.merchant)
        XCTAssertEqual(updatedMerchant.denominations, [10, 25])
        XCTAssertEqual(updatedMerchant.duplicateNote, note)
    }
}
