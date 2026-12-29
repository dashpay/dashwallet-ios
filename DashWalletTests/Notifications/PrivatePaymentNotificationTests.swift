import Combine
import XCTest
@testable import dashpay

/// The private payments of the identity, through the transaction producer and
/// the real dispatcher over the shared doubles.
final class PrivatePaymentNotificationTests: XCTestCase {
    private final class FakeReceipts: PrivatePaymentReceiptSource {
        let subject = PassthroughSubject<Void, Never>()
        var changes: AnyPublisher<Void, Never> { subject.eraseToAnyPublisher() }
        var list: [PrivatePaymentReceipt] = []
        func receipts() async -> [PrivatePaymentReceipt] { list }
    }

    private static let now = Date(timeIntervalSince1970: 1_756_000_000)
    private let client = FakeUserNotificationCenterClient()
    private let store = InMemoryNotifiedEventStore()
    private let appState = FakeAppStateProvider()
    private let source = FakeReceipts()
    private var watchBodies: [String] = []
    private lazy var producer = TransactionNotificationProducer(
        dispatcher: NotificationDispatcher(
            client: client, store: store,
            permissions: NotificationPermissionCoordinator(client: client, preferences: FakeNotificationPreferenceStore())),
        store: store,
        rowSource: { _, _ in [] },
        platformActivitySource: { _, _ in [] },
        privatePayments: source,
        appState: appState,
        watchBridge: { [unowned self] in watchBodies.append($0) },
        catchUpBoundary: { nil },
        now: { Self.now })

    func testAFreshPaymentIsAnnouncedOnceWithItsAmountAlone() async {
        source.list = [receipt(1, duffs: 10_000_000)]
        await producer.scanAndNotify()
        await producer.scanAndNotify()
        XCTAssertEqual(client.addedRequests.map(\.identifier), ["private-payment.0101"])
        let amount = UInt64(10_000_000).formattedDashAmount
        XCTAssertEqual(client.addedRequests.first?.content.body, String(localized: "Received \(amount) privately", comment: ""))
        XCTAssertEqual(client.addedRequests.first?.content.title, "")
        XCTAssertEqual(watchBodies.count, 1)
    }

    func testAnOldOrUndatedOrEmptyPaymentIsNotAnnounced() async {
        source.list = [
            receipt(1, age: TransactionNotificationProducer.freshnessWindow + 1),
            receipt(2, age: nil),
            receipt(3, duffs: 0),
        ]
        await producer.scanAndNotify()
        XCTAssertTrue(client.addedRequests.isEmpty)
        XCTAssertTrue(watchBodies.isEmpty)
    }

    func testABackgroundSweepReachesBackToItsBoundary() async {
        source.list = [receipt(1, age: 60 * 60), receipt(2, age: 3 * 60 * 60)]
        await producer.scanAndNotify(since: Self.now.addingTimeInterval(-2 * 60 * 60))
        XCTAssertEqual(client.addedRequests.map(\.identifier), ["private-payment.0101"])
    }

    func testAPaymentSeenInTheOpenAppIsNotAnnouncedLater() async {
        source.list = [receipt(1)]
        appState.isApplicationActive = true
        await producer.scanAndNotify()
        appState.isApplicationActive = false
        await producer.scanAndNotify()
        XCTAssertTrue(client.addedRequests.isEmpty)
    }

    func testAChangedListIsScanned() async {
        let posted = expectation(description: "posted")
        client.onAdd = { _ in posted.fulfill() }
        producer.start()
        source.list = [receipt(1)]
        source.subject.send()
        await fulfillment(of: [posted], timeout: 5)
    }

    private func receipt(_ note: UInt8, duffs: UInt64 = 1_000, age: TimeInterval? = 30) -> PrivatePaymentReceipt {
        PrivatePaymentReceipt(
            noteCommitment: Data([note, note]), amountDuffs: duffs, firstSeen: age.map { Self.now.addingTimeInterval(-$0) })
    }
}
