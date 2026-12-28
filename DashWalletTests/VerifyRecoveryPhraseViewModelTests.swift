//
//  Created by Dash Core Group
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

/// The rules that decide whether a recovery phrase backup is verified.
@MainActor
final class VerifyRecoveryPhraseViewModelTests: XCTestCase {
    /// The BIP39 test vector: eleven "abandon" and "about" — a valid phrase
    /// with a word repeated.
    private static let phrase = Array(repeating: "abandon", count: 11) + ["about"]

    private var backupMarks = 0

    override func setUp() {
        super.setUp()
        backupMarks = 0
    }

    private func makeModel(seed: String = phrase.joined(separator: " ")) -> VerifyRecoveryPhraseViewModel {
        VerifyRecoveryPhraseViewModel(seedPhrase: DWSeedPhraseModel(seed: seed),
                                      markBackedUp: { [weak self] in self?.backupMarks += 1 })
    }

    private func tile(_ word: String, in model: VerifyRecoveryPhraseViewModel) -> VerifyRecoveryPhraseViewModel.Tile {
        model.tiles.first { $0.word == word && !model.isPicked($0) }!
    }

    func testValidPhraseOffersEveryWord() {
        let model = makeModel()
        XCTAssertTrue(model.isPhraseValid)
        XCTAssertEqual(model.tiles.count, 12)
        XCTAssertEqual(Set(model.tiles.map(\.id)).count, 12)
    }

    func testWrongWordIsRejectedAndRightWordStillCounts() {
        let model = makeModel()
        model.tap(tile("about", in: model))
        XCTAssertEqual(model.verifiedCount, 0)
        XCTAssertTrue(model.pickedTiles.isEmpty)

        model.tap(tile("abandon", in: model))
        XCTAssertEqual(model.verifiedCount, 1)
    }

    func testRepeatedWordsArePickedAsDistinctTiles() {
        let model = makeModel()
        let first = tile("abandon", in: model)
        model.tap(first)
        model.tap(first)
        XCTAssertEqual(model.verifiedCount, 1, "a picked tile can't be picked again")

        let second = tile("abandon", in: model)
        XCTAssertNotEqual(first.id, second.id)
        model.tap(second)
        XCTAssertEqual(model.verifiedCount, 2)
        XCTAssertEqual(model.pickedTiles, [first.id, second.id])
    }

    func testPickingEveryWordInOrderCompletesOnce() async {
        let model = makeModel()
        let verified = expectation(description: "verified")
        var completions = 0
        model.onVerified = {
            completions += 1
            verified.fulfill()
        }

        for word in Self.phrase {
            XCTAssertFalse(model.isVerified)
            XCTAssertEqual(backupMarks, 0)
            model.tap(tile(word, in: model))
        }
        XCTAssertTrue(model.isVerified)
        XCTAssertEqual(backupMarks, 1)

        // Nothing is left to pick, and a finished check stays finished.
        model.tap(model.tiles[0])
        XCTAssertFalse(model.drop(tileID: model.tiles[0].id))

        await fulfillment(of: [verified], timeout: 2)
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(backupMarks, 1)
    }

    func testDropPicksTheTileItCarries() {
        let model = makeModel()
        let wrong = tile("about", in: model)
        let right = tile("abandon", in: model)

        XCTAssertFalse(model.canDrop(tileID: wrong.id))
        XCTAssertFalse(model.drop(tileID: wrong.id))
        XCTAssertEqual(model.verifiedCount, 0)

        XCTAssertTrue(model.canDrop(tileID: right.id))
        XCTAssertTrue(model.drop(tileID: right.id))
        XCTAssertEqual(model.verifiedCount, 1)
        XCTAssertTrue(model.isPicked(right))

        XCTAssertFalse(model.drop(tileID: 99), "an unknown tile is refused")
        XCTAssertFalse(model.drop(tileID: right.id), "a picked tile is refused")
    }

    func testADragItemNamesItsOwnTile() {
        let drag = RecoveryPhraseWordDrag()
        let ids = Array(0..<12)
        func named(by provider: NSItemProvider, in screen: RecoveryPhraseWordDrag) -> Int? {
            screen.tileID(among: ids) { provider.registeredTypeIdentifiers.contains($0.identifier) }
        }
        // Two drags in flight: each item keeps naming the tile it was made for.
        let first = drag.itemProvider(tileID: 1)
        let second = drag.itemProvider(tileID: 11)

        XCTAssertEqual(named(by: first, in: drag), 1)
        XCTAssertEqual(named(by: second, in: drag), 11)
        XCTAssertTrue(first.hasItemConformingToTypeIdentifier(RecoveryPhraseWordDrag.type.identifier))
        XCTAssertNil(named(by: first, in: RecoveryPhraseWordDrag()), "an item made for another screen")
    }

    func testUnreadablePhraseIsNeverVerified() {
        // What the phrase screen gets when the stored phrase can't be read.
        let model = makeModel(seed: "")
        XCTAssertFalse(model.isPhraseValid)
        XCTAssertTrue(model.tiles.isEmpty)
        XCTAssertFalse(model.drop(tileID: 0))
        XCTAssertFalse(model.isVerified)
        XCTAssertEqual(backupMarks, 0)
    }

    func testInvalidPhraseIsNeverVerified() {
        let model = makeModel(seed: Array(repeating: "abandon", count: 12).joined(separator: " "))
        XCTAssertFalse(model.isPhraseValid)
        XCTAssertTrue(model.tiles.isEmpty)
        XCTAssertFalse(model.isVerified)
        XCTAssertEqual(backupMarks, 0)
    }
}
