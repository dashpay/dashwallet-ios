//
//  LocalNetworkSettingsViewModelTests.swift
//  DashWalletTests
//
//  Settings → Local Network Settings: what a save stores and restarts, what it
//  refuses, and what the page says about the nodes.
//

import XCTest
@testable import dashpay

@MainActor
final class LocalNetworkSettingsViewModelTests: XCTestCase {
    private typealias Masternode = (spvPeer: String, dapiUrl: String)

    private let chainTypeKey = "CURRENT_CHAIN_TYPE_KEY"
    private var keys: [String] {
        [chainTypeKey, LocalNetworkConfiguration.quorumURLKey, LocalNetworkConfiguration.chainLabelKey]
    }
    private var savedDefaults: [String: Any] = [:]

    /// Whether each save that reached the runtime asked for a restart.
    private var applied: [Bool] = []
    private var askedURLs: [String] = []
    private var answer: [Masternode]? = [(spvPeer: "127.0.0.1:20001", dapiUrl: "https://127.0.0.1:2443")]

    override func setUp() async throws {
        for key in keys {
            savedDefaults[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    override func tearDown() async throws {
        for key in keys {
            UserDefaults.standard.set(savedDefaults[key], forKey: key)
        }
    }

    private func makeViewModel() -> LocalNetworkSettingsViewModel {
        LocalNetworkSettingsViewModel(
            apply: { [unowned self] isChange, write in
                applied.append(isChange())
                write()
            },
            discover: { @MainActor [unowned self] url in
                askedURLs.append(url)
                return answer
            })
    }

    private func runOnLocal() {
        UserDefaults.standard.set(WalletEnvironment.NetworkKind.local.rawValue, forKey: chainTypeKey)
    }

    func testTheFieldsStartWithTheValuesInUse() {
        let viewModel = makeViewModel()

        XCTAssertEqual(viewModel.quorumURL, LocalNetworkConfiguration.defaultQuorumURL)
        XCTAssertEqual(viewModel.chainLabel, LocalNetworkConfiguration.defaultChainLabel)
    }

    func testAChangedValueIsStoredAndRestartsTheLocalNetwork() async {
        runOnLocal()
        let viewModel = makeViewModel()
        viewModel.quorumURL = " http://127.0.0.1:9999 "
        viewModel.chainLabel = " after-reset "

        await viewModel.save()

        XCTAssertEqual(applied, [true])
        XCTAssertEqual(LocalNetworkConfiguration.quorumURL, "http://127.0.0.1:9999")
        XCTAssertEqual(LocalNetworkConfiguration.chainLabel, "after-reset")
        XCTAssertEqual(viewModel.quorumURL, "http://127.0.0.1:9999")
        XCTAssertEqual(viewModel.chainLabel, "after-reset")
        XCTAssertFalse(viewModel.isApplying)
        XCTAssertNotNil(viewModel.statusMessage)
        // The node list on the page belongs to the address just saved.
        XCTAssertEqual(askedURLs, ["http://127.0.0.1:9999"])
    }

    func testSavingTheSameValuesRestartsNothing() async {
        runOnLocal()
        let viewModel = makeViewModel()

        await viewModel.save()
        viewModel.chainLabel = "second"
        await viewModel.save()
        await viewModel.save()

        XCTAssertEqual(applied, [false, true, false])
    }

    /// A page opened again while an earlier save is still queued shows the
    /// values from before it. Saving them moves the wallet back, so it has to
    /// restart too.
    func testASaveBehindAnotherOneIsComparedWithWhatThatOneStored() async {
        runOnLocal()
        let queuedSave = {
            LocalNetworkConfiguration.setChainLabel("second")
        }
        let reopened = LocalNetworkSettingsViewModel(
            apply: { [unowned self] isChange, write in
                queuedSave()
                applied.append(isChange())
                write()
            },
            discover: { _ in nil })

        await reopened.save()

        XCTAssertEqual(applied, [true])
        XCTAssertEqual(LocalNetworkConfiguration.chainLabel, LocalNetworkConfiguration.defaultChainLabel)
    }

    func testAnEmptiedFieldGoesBackToTheDefault() async {
        UserDefaults.standard.set("http://127.0.0.1:9999", forKey: LocalNetworkConfiguration.quorumURLKey)
        UserDefaults.standard.set("second", forKey: LocalNetworkConfiguration.chainLabelKey)
        let viewModel = makeViewModel()
        viewModel.quorumURL = ""
        viewModel.chainLabel = "  "

        await viewModel.save()

        XCTAssertEqual(viewModel.quorumURL, LocalNetworkConfiguration.defaultQuorumURL)
        XCTAssertEqual(viewModel.chainLabel, LocalNetworkConfiguration.defaultChainLabel)
        XCTAssertNil(UserDefaults.standard.string(forKey: LocalNetworkConfiguration.quorumURLKey))
        XCTAssertNil(UserDefaults.standard.string(forKey: LocalNetworkConfiguration.chainLabelKey))
    }

    func testAnUnusableValueIsRefusedBesideItsFieldAndNothingIsStored() async {
        let viewModel = makeViewModel()

        for label in ["two words", "a/b"] {
            viewModel.chainLabel = label
            await viewModel.save()
            XCTAssertNotNil(viewModel.chainLabelError, label)
            XCTAssertNil(viewModel.quorumURLError, label)
        }
        viewModel.chainLabel = "fine"
        for url in ["127.0.0.1:22444", "ftp://127.0.0.1", "http://", "not an address"] {
            viewModel.quorumURL = url
            await viewModel.save()
            XCTAssertNotNil(viewModel.quorumURLError, url)
            XCTAssertNil(viewModel.chainLabelError, url)
        }

        XCTAssertEqual(applied, [])
        XCTAssertNil(viewModel.statusMessage)
        XCTAssertEqual(LocalNetworkConfiguration.chainLabel, LocalNetworkConfiguration.defaultChainLabel)

        viewModel.quorumURL = "http://127.0.0.1:22444"
        await viewModel.save()
        XCTAssertNil(viewModel.quorumURLError)
        XCTAssertEqual(LocalNetworkConfiguration.chainLabel, "fine")
    }

    func testTheNodesAreShownWithTheAddressesTheWalletUses() async {
        let viewModel = makeViewModel()
        XCTAssertEqual(viewModel.nodes, .loading)

        await viewModel.loadNodes()

        XCTAssertEqual(
            viewModel.nodes,
            .found([.init(spvPeer: "127.0.0.1:20001", dapiAddress: "http://127.0.0.1:2443")]))
    }

    func testANetworkThatDoesNotAnswerIsNamed() async {
        let viewModel = makeViewModel()

        for missing in [nil, []] as [[Masternode]?] {
            answer = missing
            await viewModel.loadNodes()
            XCTAssertEqual(
                viewModel.nodes, .unreachable(quorumURL: LocalNetworkConfiguration.defaultQuorumURL))
        }
    }

    func testAnAnswerForAnAddressThatWasReplacedIsDropped() async {
        let viewModel = LocalNetworkSettingsViewModel(
            apply: { _, write in write() },
            discover: { @MainActor url in
                LocalNetworkConfiguration.setQuorumURL("http://127.0.0.1:9999")
                return [(spvPeer: "stale", dapiUrl: url)]
            })

        await viewModel.loadNodes()

        XCTAssertEqual(viewModel.nodes, .loading)
    }
}
