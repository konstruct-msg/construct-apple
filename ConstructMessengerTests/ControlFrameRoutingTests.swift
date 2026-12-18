import XCTest
import CoreData
@testable import Construct_Messenger

/// A control frame the core named (core 0.30, `controlFrameDecrypted`) is carried out by account,
/// and a blocked contact's is dropped.
///
/// Until 0.30 a sealed receipt, card or profile left the core as `messageDecrypted` and this app
/// parsed the KNST frame itself on the body path, after the block check. Now the core names it;
/// what must not change is who it is filed under — the action names the peer by *device*, the
/// handlers file by *account* (the same mistake dropped every incoming call signal on 2026-10-02,
/// construct-ios #49) — and that a blocked contact still cannot reach us through one.
@MainActor
final class ControlFrameRoutingTests: XCTestCase {

    private let device = "6f5e37ac6f5e37ac6f5e37ac6f5e37ac"
    private var context: NSManagedObjectContext!
    private var contact: User!

    override func setUp() async throws {
        try await super.setUp()
        let container = PersistenceController(inMemory: true).container
        LocalRepositories.useContactsForTesting(container)
        context = container.viewContext
        contact = User(context: context)
        contact.id = UUID().uuidString
        contact.username = "alice"
        contact.displayName = "Mystic Parrot"
        try! context.save()
    }

    override func tearDown() async throws {
        LocalRepositories.useContactsForTesting(nil)
        try await super.tearDown()
    }

    private func profileFrame(_ name: String, editedAt: UInt64) throws -> CfeAction {
        let body = sharedProfileEncode(profile: SharedProfile(displayName: name, editedAtMs: editedAt, avatar: .unchanged))
        return .controlFrameDecrypted(contactId: device, messageId: "m-\(editedAt)", control: .profile, body: body, envelope: facts(from: contact.id))
    }

    /// The profile lands on the account the router names, though the action names a device.
    /// Mutation: file by the envelope's device instead of its account — this reddens.
    func testAProfileFrameIsAppliedToTheAccount() throws {
        MessageRouter().handleOpened(try profileFrame("Alice One", editedAt: 10))
        XCTAssertEqual(try LocalRepositories.contacts.contact(contact.id)?.displayName, "Alice One")
    }

    /// Mutation: drop the block check in `reasonToDrop` — this reddens.
    func testABlockedContactsFrameIsDropped() throws {
        contact.isBlocked = true
        try context.save()
        MessageRouter().handleOpened(try profileFrame("Alice One", editedAt: 10))
        // Read from the store: the object this test holds does not see the router's write.
        XCTAssertEqual(try LocalRepositories.contacts.contact(contact.id)?.displayName, "Mystic Parrot")
    }

    /// The executor hands it to the router whatever event it answered. Mutation: leave the case out
    /// of the executor's opened messages — this reddens.
    func testTheExecutorHandsTheFrameToTheRouter() throws {
        let router = MessageRouter()
        SessionActionExecutor.shared.execute([try profileFrame("Alice One", editedAt: 10)])
        XCTAssertEqual(try LocalRepositories.contacts.contact(contact.id)?.displayName, "Alice One")
        _ = router
    }
}
