import Combine
@testable import dashpay
import SwiftDashSDK
import XCTest

/// No shielded address is published, removed or replaced without the holder's confirmed action (AC-15, AC-11).
@MainActor
final class ShieldedAddressNoUnaskedWriteTests: XCTestCase {
    typealias FakeReader = ProfileShieldedAddressStoreTests.FakeReader
    typealias FakeAuthorizer = ProfileShieldedAddressStoreTests.FakeAuthorizer
    typealias RecordingWriter = ProfileShieldedAddressStoreTests.RecordingWriter
    typealias FakeWriter = ProfileUpdateCoordinatorGateTests.FakeWriter

    private final class Manager {}

    private let manager = Manager()
    private let otherManager = Manager()

    private func scope(identity: UInt8 = 5, manager: Manager? = nil) -> IdentityShieldedScope {
        IdentityShieldedScope(walletId: Data(repeating: 1, count: 32), network: "1",
                              identityId: Data(repeating: identity, count: 32), identityIndex: 0,
                              managerInstance: ObjectIdentifier(manager ?? self.manager))
    }

    private static func reading(_ address: ShieldedAddressReading.Address, profile: Bool = true,
                                otherFields: Bool = true) -> ProfileShieldedAddressReadResult {
        .reading(ShieldedAddressReading(address: address, profileExists: profile, hasOtherFields: otherFields))
    }

    /// Every read result a section can show, each display state of SCR-02 reached from one of them.
    private static let reads: [ProfileShieldedAddressReadResult] = [
        .notKnown, .notReady, .unsupported,
        reading(.none, profile: false, otherFields: false), reading(.none), reading(.own),
        reading(.own, otherFields: false), reading(.other(ProfileShieldedAddressReaderTests.validShieldedBytes)),
        reading(.other(ProfileShieldedAddressReaderTests.validShieldedBytes), otherFields: false),
    ]

    private enum Trigger: CaseIterable {
        case open
        case checkAgain
        case readinessTick
        case scopeChange
        case managerReplaced
        case closeAndReopen
    }

    private func settle() async {
        for _ in 0..<30 { await Task.yield() }
    }

    func testNoTriggerWritesInAnyDisplayState() async {
        for read in Self.reads {
            for storeState in [ProfileShieldedAddressScopeState.idle, .unconfirmed(target: .own)] {
                for trigger in Trigger.allCases {
                    let writer = RecordingWriter()
                    let authorizer = FakeAuthorizer()
                    let reader = FakeReader()
                    reader.fallback = read
                    let store = ProfileShieldedAddressStore(reader: reader, authorizer: authorizer, writer: writer)
                    store.setScope(scope())
                    if storeState != .idle { store.setUnconfirmed(scope: scope(), target: .own) }
                    let readiness = PassthroughSubject<Void, Never>()
                    let sut = ProfileShieldedAddressSectionViewModel(store: store, reader: reader,
                                                                     readiness: readiness.eraseToAnyPublisher())
                    sut.onAppear()
                    await settle()
                    switch trigger {
                    case .open: break
                    case .checkAgain: sut.checkAgain()
                    case .readinessTick: readiness.send(())
                    case .scopeChange: store.setScope(scope(identity: 6))
                    case .managerReplaced: store.setScope(scope(manager: otherManager))
                    case .closeAndReopen:
                        sut.onDisappear()
                        sut.onAppear()
                    }
                    await settle()
                    XCTAssertTrue(writer.writes.isEmpty, "\(read) \(storeState) \(trigger)")
                    XCTAssertEqual(authorizer.prompts, 0, "\(read) \(storeState) \(trigger)")
                }
            }
        }
    }

    func testAnEditProfileSaveKeepsTheShieldedAddressOnEveryState() async throws {
        // The save never sees the shielded state: the same `.keep` whatever the profile names, the first save
        // that creates the profile included.
        for cached in [false, true] {
            let fake = FakeWriter()
            fake.cachedProfile = cached
            let target = ProfileWriteTarget(walletId: Data(repeating: 1, count: 32), network: "1",
                                            identityId: Data(repeating: 5, count: 32))
            let coordinator = DWProfileUpdateCoordinator(writer: fake, didWrite: {}, host: {
                ProfileWriteHost(walletId: target.walletId, network: target.network, candidates: [
                    IdentityShieldedIdentityCandidate(identityId: target.identityId, identityIndex: 0,
                                                      isRegistered: true, isMain: true),
                ])
            })
            let slot = try XCTUnwrap(coordinator.reserve(.editProfile, target: target))
            try await coordinator.saveFields(displayName: "Alice", publicMessage: "about", avatarUrl: nil,
                                             avatarBytes: nil, reservation: slot)
            XCTAssertEqual(fake.writes.first?.update.shieldedAddress, .keep)
        }
    }

    func testTheStoreIsTheOnlyCallerOfTheShieldedWrite() throws {
        // DashWalletTests/<this file> → repository root.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("DashWallet/Sources")
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var callers: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            let calls = text.components(separatedBy: "writeShieldedAddress(").count - 1
            let declarations = text.components(separatedBy: "func writeShieldedAddress(").count - 1
            if calls > declarations { callers.append(url.lastPathComponent) }
        }
        XCTAssertEqual(callers, ["ProfileShieldedAddressStore.swift"])
    }
}
