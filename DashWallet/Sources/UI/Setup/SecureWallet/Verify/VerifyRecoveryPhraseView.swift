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

import SwiftDashSDK
import SwiftUI
import UniformTypeIdentifiers

// MARK: - VerifyRecoveryPhraseViewModel

/// Checks that the recovery phrase was written down: the user picks its
/// words, shuffled, in the right order.
@MainActor
final class VerifyRecoveryPhraseViewModel: ObservableObject {
    struct Tile: Identifiable, Equatable {
        let id: Int
        let word: String
    }

    let words: [String]
    /// What this screen's dragged words carry.
    let drag = RecoveryPhraseWordDrag()
    /// Whether `words` form a valid BIP39 phrase. A phrase that could not be
    /// read from storage does not, and is never offered for verification.
    let isPhraseValid: Bool

    /// The words to pick from. In the phrase's order at first, then shuffled
    /// once the screen is up, so the user sees them move.
    @Published private(set) var tiles: [Tile]
    /// How many words, from the start of the phrase, have been picked.
    @Published private(set) var verifiedCount = 0
    @Published private(set) var pickedTiles: Set<Int> = []
    /// A tile picked out of order flashes red and shakes.
    @Published private(set) var rejectedTiles: Set<Int> = []
    @Published private(set) var shakes: [Int: CGFloat] = [:]

    /// Called once the last word is picked.
    var onVerified: () -> Void = { }

    /// The time a picked word takes to appear in the phrase.
    static let wordAppearance: TimeInterval = 0.25
    private static let shuffleStep: TimeInterval = 0.065

    private let shuffledTiles: [Tile]
    private let markBackedUp: () -> Void
    private let rejectionDuration: TimeInterval
    private var hasAppeared = false

    init(seedPhrase: DWSeedPhraseModel,
         validatePhrase: (String) -> Bool = { Mnemonic.validate($0) },
         markBackedUp: @escaping () -> Void = { DWGlobalOptions.sharedInstance().walletNeedsBackup = false },
         shuffle: ([Tile]) -> [Tile] = { $0.shuffled() },
         rejectionDuration: TimeInterval = 0.45) {
        words = seedPhrase.words.map(\.word)
        isPhraseValid = !words.contains(where: \.isEmpty) && validatePhrase(words.joined(separator: " "))
        self.markBackedUp = markBackedUp
        self.rejectionDuration = rejectionDuration
        let tiles = isPhraseValid ? words.enumerated().map { Tile(id: $0.offset, word: $0.element) } : []
        self.tiles = tiles
        shuffledTiles = shuffle(tiles)
    }

    var isVerified: Bool {
        isPhraseValid && verifiedCount == words.count
    }

    func appear(reduceMotion: Bool) {
        guard !hasAppeared else { return }
        hasAppeared = true

        let animation: Animation? = reduceMotion
            ? nil
            : .easeInOut(duration: Self.shuffleStep * Double(tiles.count))
        withAnimation(animation) { tiles = shuffledTiles }
    }

    func isPicked(_ tile: Tile) -> Bool {
        pickedTiles.contains(tile.id)
    }

    /// Whether `tile` holds the next word of the phrase. The same word can be
    /// in the phrase twice, so any tile with it will do.
    func canPick(_ tile: Tile) -> Bool {
        isPhraseValid && tiles.contains(tile) && !isPicked(tile) && !isVerified && tile.word == words[verifiedCount]
    }

    func tap(_ tile: Tile) {
        guard tiles.contains(tile), !isPicked(tile), !isVerified else { return }

        if canPick(tile) {
            pick(tile)
        }
        else {
            reject(tile)
        }
    }

    /// Whether a drop of the tile a drag item names would be accepted.
    func canDrop(tileID: Int) -> Bool {
        droppableTile(tileID) != nil
    }

    /// Picks the tile a drop on the phrase carries, when it is the next word.
    @discardableResult
    func drop(tileID: Int) -> Bool {
        guard let tile = droppableTile(tileID) else { return false }
        pick(tile)
        return true
    }

    private func droppableTile(_ tileID: Int) -> Tile? {
        tiles.first { $0.id == tileID && canPick($0) }
    }

    private func pick(_ tile: Tile) {
        pickedTiles.insert(tile.id)
        withAnimation(.easeInOut(duration: Self.wordAppearance)) { verifiedCount += 1 }

        guard isVerified else { return }
        markBackedUp()

        // Show the result once the last word has appeared.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.wordAppearance))
            self?.onVerified()
        }
    }

    private func reject(_ tile: Tile) {
        guard !rejectedTiles.contains(tile.id) else { return }

        withAnimation(.linear(duration: 0.1)) { _ = rejectedTiles.insert(tile.id) }
        withAnimation(.linear(duration: 0.35).delay(0.1)) { shakes[tile.id, default: 0] += 1 }

        Task { [weak self] in
            try? await Task.sleep(for: .seconds(self?.rejectionDuration ?? 0))
            withAnimation(.linear(duration: 0.1)) { _ = self?.rejectedTiles.remove(tile.id) }
        }
    }
}

// MARK: - VerifyRecoveryPhraseView

struct VerifyRecoveryPhraseView: View {
    @ObservedObject var viewModel: VerifyRecoveryPhraseViewModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phraseHeight: CGFloat = 0
    @State private var choiceHeight: CGFloat = 0

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    phrase
                    Spacer(minLength: 24)
                    choice
                }
                // More room above the phrase when the screen has it.
                .padding(.top, proxy.size.height - (16 + phraseHeight + 24 + choiceHeight + 12) >= 128 ? 64 : 16)
                .padding(.bottom, 12)
                .frame(minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .padding(.horizontal, 16)
        .background(Color("SecondaryBackgroundColor").ignoresSafeArea())
        .onAppear { viewModel.appear(reduceMotion: reduceMotion) }
    }

    private var phrase: some View {
        VStack(spacing: 20) {
            Text(String(localized: "Verify", comment: "Setup › Verify recovery phrase: title of the area where the user taps the words of the recovery phrase in order. Verify is a verb: check it."))
                .font(.system(.title3))
                .foregroundColor(Color("DarkTitleColor"))
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)

            RecoveryPhraseWords(words: viewModel.words, visibleWords: viewModel.verifiedCount)
                .onDrop(of: [RecoveryPhraseWordDrag.type],
                        delegate: RecoveryPhraseDropDelegate(viewModel: viewModel))
        }
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { phraseHeight = $0 }
    }

    private var choice: some View {
        VStack(spacing: 16) {
            Text(String(localized: "Please tap on the words from your recovery phrase in the right order", comment: "Back up wallet › Verify recovery phrase: instruction above the word buttons."))
                .font(.system(.callout))
                .foregroundColor(Color("SecondaryTextColor"))
                .multilineTextAlignment(.center)

            if !viewModel.isPhraseValid {
                Text(String(localized: "The wallet recovery phrase is invalid. Please try again.", comment: "Back up wallet › Verify recovery phrase: error shown instead of the word buttons when the stored recovery phrase is not valid."))
                    .font(.system(.callout))
                    .foregroundColor(Color("RedColor"))
                    .multilineTextAlignment(.center)
            }

            RecoveryPhraseRowsLayout(maxPerRow: 4, spacing: 8) {
                ForEach(viewModel.tiles) { tile in
                    RecoveryPhraseWordTile(tile: tile, viewModel: viewModel)
                }
            }
            .padding(.vertical, 8)
        }
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { choiceHeight = $0 }
    }
}

// MARK: - RecoveryPhraseWordTile

/// A word to pick: Dash blue, grey once picked, red for a moment when picked
/// out of order. It can also be dragged onto the phrase.
private struct RecoveryPhraseWordTile: View {
    let tile: VerifyRecoveryPhraseViewModel.Tile
    @ObservedObject var viewModel: VerifyRecoveryPhraseViewModel

    private var isPicked: Bool { viewModel.isPicked(tile) }

    var body: some View {
        Button {
            viewModel.tap(tile)
        } label: {
            Text(tile.word)
                .font(.system(.footnote))
                .foregroundColor(Color("LightTitleColor"))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .padding(.horizontal, 20)
                .padding(.vertical, 13)
                .background(background)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .modifier(ShakeEffect(shakes: viewModel.shakes[tile.id, default: 0]))
        .modifier(WordDrag(drag: viewModel.drag, tileID: tile.id, isEnabled: !isPicked))
        .accessibilityAddTraits(isPicked ? [.isSelected] : [])
    }

    private var background: Color {
        if viewModel.rejectedTiles.contains(tile.id) {
            return Color("RedColor")
        }
        return isPicked ? Color("DisabledButtonColor") : Color.dash.blue
    }
}

/// What a dragged word carries. The tile is named by the type of the drag
/// item, which a drop target can ask about while the drag is still over it, so
/// that what it shows and what the drop does come from the same item.
struct RecoveryPhraseWordDrag {
    /// Known only to this app, and offered only within it: a word of the
    /// phrase must not be dropped into another app.
    static let type = UTType(importedAs: "org.dashfoundation.dash.recovery-phrase-word")

    /// Unique to one screen, so that no item made elsewhere names its tiles.
    private let session = UUID().uuidString

    private func tileType(_ tileID: Int) -> UTType {
        UTType(importedAs: "\(Self.type.identifier).\(session).tile-\(tileID)")
    }

    /// Carries which tile is dragged, never its word.
    func itemProvider(tileID: Int) -> NSItemProvider {
        let provider = NSItemProvider()
        for type in [Self.type, tileType(tileID)] {
            provider.registerDataRepresentation(forTypeIdentifier: type.identifier,
                                                visibility: .ownProcess) { completion in
                completion(Data(), nil)
                return nil
            }
        }
        return provider
    }

    /// The tile among `tileIDs` whose type the drag item has.
    func tileID(among tileIDs: [Int], hasType: (UTType) -> Bool) -> Int? {
        tileIDs.first { hasType(tileType($0)) }
    }
}

/// Lets an unpicked word be dragged, within the app only.
private struct WordDrag: ViewModifier {
    let drag: RecoveryPhraseWordDrag
    let tileID: Int
    let isEnabled: Bool

    func body(content: Content) -> some View {
        if isEnabled {
            content.onDrag { drag.itemProvider(tileID: tileID) }
        }
        else {
            content
        }
    }
}

/// Accepts a dragged word on the phrase when it is the next one.
private struct RecoveryPhraseDropDelegate: DropDelegate {
    let viewModel: VerifyRecoveryPhraseViewModel

    func validateDrop(info: DropInfo) -> Bool {
        tileID(info) != nil
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let canDrop = tileID(info).map(viewModel.canDrop) ?? false
        return DropProposal(operation: canDrop ? .move : .forbidden)
    }

    func performDrop(info: DropInfo) -> Bool {
        tileID(info).map(viewModel.drop) ?? false
    }

    /// Asks only about types: a drop's item providers are not available
    /// before the drop is performed.
    private func tileID(_ info: DropInfo) -> Int? {
        viewModel.drag.tileID(among: viewModel.tiles.map(\.id)) { info.hasItemsConforming(to: [$0]) }
    }
}

// MARK: - Previews

#if DEBUG
@MainActor
private func previewModel(_ phrase: String, picked: Int = 0, rejecting: Bool = false) -> VerifyRecoveryPhraseViewModel {
    // A fixed order, and a rejection that stays on screen.
    let model = VerifyRecoveryPhraseViewModel(seedPhrase: DWSeedPhraseModel(seed: phrase),
                                              validatePhrase: { !$0.isEmpty },
                                              markBackedUp: { },
                                              shuffle: { $0.reversed() },
                                              rejectionDuration: 3600)
    for _ in 0..<picked {
        if let tile = model.tiles.first(where: model.canPick) { model.tap(tile) }
    }
    if rejecting, let wrong = model.tiles.first(where: { !model.isPicked($0) && !model.canPick($0) }) {
        model.tap(wrong)
    }
    return model
}

private let previewPhrase = "alpha bravo charlie delta echo foxtrot golf hotel india juliett kilo lima"

#Preview("Nothing picked") {
    VerifyRecoveryPhraseView(viewModel: previewModel(previewPhrase))
}

#Preview("Partly verified") {
    VerifyRecoveryPhraseView(viewModel: previewModel(previewPhrase, picked: 5))
}

#Preview("Wrong word") {
    VerifyRecoveryPhraseView(viewModel: previewModel(previewPhrase, picked: 2, rejecting: true))
}

#Preview("Unreadable phrase") {
    VerifyRecoveryPhraseView(viewModel: previewModel(""))
}
#endif
