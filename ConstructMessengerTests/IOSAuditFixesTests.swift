import XCTest
import CoreData
@testable import Construct_Messenger

@MainActor
final class IOSAuditFixesTests: XCTestCase {

    private func makeInMemoryContext() -> NSManagedObjectContext {
        PersistenceController(inMemory: true).container.viewContext
    }

    func testSaveOrThrow_ThrowsAndRecordsFailureMetric_OnValidationError() {
        let context = makeInMemoryContext()
        PerformanceMetrics.shared.clearAll()

        _ = Message(context: context)

        XCTAssertThrowsError(try context.saveOrThrow(category: "IOSAuditFixesTests"))
        XCTAssertEqual(PerformanceMetrics.shared.count(event: .coreDataSaveFailed), 1)
    }

}

/// A message store that holds nothing and takes no write.
struct RefusingMessageStore: MessageStore {
    struct Refused: Error {}
    func message(_ id: String) throws -> MessageRecord? { nil }
    func messages(inChat chatId: String, before: (orderKey: String, id: String)?, limit: Int) throws -> [MessageRecord] { [] }
    func messages(inChat chatId: String, from: (orderKey: String, id: String), limit: Int) throws -> [MessageRecord] { [] }
    func messageCount(inChat chatId: String) throws -> Int { 0 }
    func allMessages(after: (orderKey: String, id: String)?, limit: Int) throws -> [MessageRecord] { [] }
    func pendingSends(inChat chatId: String?, retryCeiling: Int16, limit: Int) throws -> [MessageRecord] { [] }
    func ownMessages(in status: DeliveryStatus, limit: Int) throws -> [MessageRecord] { [] }
    func changes() -> AsyncStream<Set<String>> { AsyncStream { $0.finish() } }
    func insert(_ message: MessageRecord, searchText: String?) throws -> Bool { throw Refused() }
    func insert(_ messages: [(message: MessageRecord, searchText: String?)]) throws -> Set<String> { throw Refused() }
    func edit(_ id: String, body: Data, searchText: String?, editedAt: Date) throws -> Bool { throw Refused() }
    func setBody(_ id: String, body: Data, searchText: String?) throws -> Bool { throw Refused() }
    func setDeliveryStatus(_ id: String, _ status: DeliveryStatus) throws -> Bool { throw Refused() }
    func recordDeliveryReceipt(of peerId: String, for messageIds: [String], at receivedAt: Date) throws -> [String] { throw Refused() }
    func applySessionArchive(_ id: String, maxRetries: Int16) throws -> DeliveryStatusTransition.ArchiveOutcome? { throw Refused() }
    func setRetryCount(_ id: String, _ count: Int16) throws -> Bool { throw Refused() }
    func incrementRetryCount(_ id: String) throws -> Int16? { throw Refused() }
    func setOrderKey(_ id: String, _ orderKey: String) throws -> Bool { throw Refused() }
    func setTranscript(_ id: String, text: String?, language: String?, generatedAt: Date?) throws -> Bool { throw Refused() }
    func delete(_ ids: Set<String>) throws { throw Refused() }
}
