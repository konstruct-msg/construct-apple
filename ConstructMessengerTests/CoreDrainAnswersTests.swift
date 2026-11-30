//
//  CoreDrainAnswersTests.swift
//  ConstructMessengerTests
//
//  Messages that waited in the core's queue for a session are read when it opens (todo 324).
//
//  Desktop 0.3.29, 2026-11-21: a contact's new device sent 28 messages. The first opened the
//  session; the other 27 had waited behind it in the core's queue. When the session opened the
//  core drained that queue, and for each message it first asked "was this processed?"
//  (`checkAckInDb`), as it does for every message after a launch, when its memory of processed
//  ids is empty. The answer to the open went through `resolveCoreDrain`, which did not answer
//  those questions: they reached `SessionActionExecutor`, which logged them, and the 27 messages
//  were read by nobody. The server's redelivery saved them. Without it they were lost with no
//  error.
//
//  Real router, real cores, the core in the mode it is in after every launch.
//

import XCTest
import CoreData
import SwiftProtobuf
@testable import Construct_Messenger

@MainActor
final class CoreDrainAnswersTests: XCTestCase {
    private let me = "c0d3d4a1-0000-4000-8000-0000000000aa"
    private let contactAccount = "c0d3d4a1-0000-4000-8000-0000000000bb"

    private var mine: OrchestratorCore!
    private var mineId = ""
    private var coreBefore: OrchestratorCore?
    private var savedUserId: String?
    private var savedKey: Data?
    private var router: MessageRouter!
    private var context: NSManagedObjectContext!

    override func setUp() async throws {
        try await super.setUp()
        savedUserId = AuthSessionManager.shared.currentUserId
        AuthSessionManager.shared.updateUserId(me)
        (mine, mineId) = try makeTestDevice()
        coreBefore = CryptoManager.shared.orchestratorCore
        CryptoManager.shared.orchestratorCore = mine
        // The router hands the core the server keys from here before each event.
        savedKey = UserDefaults.standard.data(forKey: VeilCertFetcher.cachedBundleSigningKeyKey)
        UserDefaults.standard.set(TestCertificateServer.shared.verifyingKey, forKey: VeilCertFetcher.cachedBundleSigningKeyKey)

        let container = PersistenceController(inMemory: true).container
        LocalRepositories.useProcessedMessagesForTesting(CoreDataProcessedMessageStore(container: container))
        LocalRepositories.usePeerDevicesForTesting(CoreDataPeerDeviceStore(container: container))
        LocalRepositories.useContactsForTesting(container)
        LocalRepositories.useChatsForTesting(container)
        LocalRepositories.useMessagesForTesting(container)
        context = container.viewContext
        router = MessageRouter()
        router.setContext(context)
    }

    override func tearDown() async throws {
        CryptoManager.shared.orchestratorCore = coreBefore
        UserDefaults.standard.set(savedKey, forKey: VeilCertFetcher.cachedBundleSigningKeyKey)
        LocalRepositories.useProcessedMessagesForTesting(nil)
        LocalRepositories.usePeerDevicesForTesting(nil)
        LocalRepositories.useContactsForTesting(nil)
        LocalRepositories.useChatsForTesting(nil)
        LocalRepositories.useMessagesForTesting(nil)
        AuthSessionManager.shared.restoreUserIdForTesting(savedUserId)
        try await super.tearDown()
    }

    /// Three messages from a device we have no session with: the first opens it, the other two
    /// wait in the core's queue, and no redelivery follows. All three are read and saved.
    ///
    /// Mutation: stop answering the core's questions in `resolveCoreDrain` — two rows are missing.
    func testMessagesThatWaitedForTheSessionAreSavedWhenItOpens() throws {
        let (writer, writerId) = try makeTestDevice()
        _ = try writer.initSession(contactId: mineId, recipientBundle: try mine.pqxdhTestBundle())
        // As after a launch: the core remembers no processed id and asks about each message.
        try mine.importOrchestratorState(data: try mine.exportOrchestratorState())

        let certificate = try TestCertificateServer.shared.certificate(for: writer, account: contactAccount)
        var ids: [String] = []
        for text in ["one", "two", "three"] {
            let (id, wire) = try chatMessage(text, from: writer, to: mineId)
            ids.append(id)
            router.routeIncomingMessage(ChatMessage(
                id: id, from: contactAccount, to: me, timestamp: UInt64(Date().timeIntervalSince1970),
                senderDeviceId: writerId, senderCertificate: certificate, rawPayload: wire
            ), in: context)
        }
        XCTAssertEqual(CryptoManager.shared.pendingMessageCount(forDevice: writerId), 3,
                       "the fixture: all three wait for the session")

        // What SessionCoordinator.openReceiving does with the core's answer.
        let opened = try XCTUnwrap(CryptoManager.shared.openReceiving(device: writerId))
        XCTAssertEqual(opened.openedDevice, writerId, "the fixture: the session opens")
        router.resolveCoreDrain(opened.actions, site: "test")

        let saved = try ids.map { try LocalRepositories.messages.message($0).map { LocalMessagePayload.decode($0.body).plainText } }
        XCTAssertEqual(saved, ["one", "two", "three"], "every message that waited is read")
        XCTAssertEqual(CryptoManager.shared.pendingMessageCount(forDevice: writerId), 0)
    }

    /// A text message as the app sends it: `MessageContent` in one KNST frame, encrypted by the
    /// writer's core. The id is the frame's, which is the row's.
    private func chatMessage(_ text: String, from writer: OrchestratorCore, to device: String) throws -> (String, Data) {
        var content = Shared_Proto_Messaging_V1_MessageContent()
        var body = Shared_Proto_Messaging_V1_TextMessage()
        body.text = text
        content.text = body
        let id = UUID()
        let plan = ChunkedMessageSender.shared.buildPlan(plaintext: try content.serializedData(), messageId: id)
        let frame = try XCTUnwrap(plan.payloads.first)
        XCTAssertEqual(plan.payloads.count, 1)
        return (id.uuidString.lowercased(), try writer.encryptToWire(contactId: device, plaintext: frame))
    }
}

/// The rule `resolveCoreDrain` reads a drain by, on its own.
final class CoreDrainAnswersRuleTests: XCTestCase {

    private let opened = CfeAction.notifySessionCreated(contactId: "d")

    /// Each question gives way to the core's follow-up, where it stood.
    func testAQuestionIsReplacedByTheCoresDecision() {
        let answered = CoreDrainAnswers(
            [.checkAckInDb(messageId: "a"), opened, .checkAckInDb(messageId: "b")],
            isProcessed: { _ in false },
            ask: { id, _ in [.persistAck(messageId: id, timestamp: 1)] }
        )
        XCTAssertEqual(answered.actions, [.persistAck(messageId: "a", timestamp: 1), opened, .persistAck(messageId: "b", timestamp: 1)])
        XCTAssertEqual(answered.duplicates, [])
        XCTAssertEqual(answered.undecided, [])
    }

    /// The core is told what this app knows, message by message.
    func testTheAnswerIsWhatTheAppKnows() {
        var told: [String: Bool] = [:]
        _ = CoreDrainAnswers(
            [.checkAckInDb(messageId: "seen"), .checkAckInDb(messageId: "new")],
            isProcessed: { $0 == "seen" },
            ask: { id, processed in told[id] = processed; return [opened] }
        )
        XCTAssertEqual(told, ["seen": true, "new": false])
    }

    /// An empty follow-up is a verdict, read by our own answer; a core that cannot be asked
    /// decides nothing.
    func testAnEmptyOrMissingFollowUpIsNotLost() {
        struct Refused: Error {}
        let answered = CoreDrainAnswers(
            [.checkAckInDb(messageId: "dup"), .checkAckInDb(messageId: "none"), .checkAckInDb(messageId: "err")],
            isProcessed: { $0 == "dup" },
            ask: { id, _ in if id == "err" { throw Refused() }; return [] }
        )
        XCTAssertEqual(answered.actions, [])
        XCTAssertEqual(answered.duplicates, ["dup"])
        XCTAssertEqual(answered.undecided, ["none", "err"])
    }
}
