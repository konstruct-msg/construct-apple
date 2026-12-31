//
//  MessagesThatWaitedTests.swift
//  ConstructMessengerTests
//
//  Messages that waited in the core's queue for a session are read when it opens (todo 324).
//
//  Desktop 0.3.29, 2026-11-21: a contact's new device sent 28 messages. The first opened the
//  session; the other 27 had waited behind it and were read by nobody, because the answer to the
//  open had a path of its own that did not answer the core's questions about them. Since core 0.108
//  the core asks nothing, and every answer has one executor.
//
//  Real router, real cores, the core in the mode it is in after every launch.
//

import XCTest
import SwiftProtobuf
@testable import Construct_Messenger

@MainActor
final class MessagesThatWaitedTests: XCTestCase {
    private let me = "c0d3d4a1-0000-4000-8000-0000000000aa"
    private let contactAccount = "c0d3d4a1-0000-4000-8000-0000000000bb"

    private var mine: OrchestratorCore!
    private var mineId = ""
    private var coreBefore: OrchestratorCore?
    private var savedUserId: String?
    private var savedKey: Data?
    private var router: MessageRouter!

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

        LocalRepositories.useLocalStoreForTesting(.inMemoryForTesting())
        router = MessageRouter()
        StreamCursorTracker.shared.reset()
    }

    override func tearDown() async throws {
        StreamCursorTracker.shared.reset()
        CryptoManager.shared.orchestratorCore = coreBefore
        UserDefaults.standard.set(savedKey, forKey: VeilCertFetcher.cachedBundleSigningKeyKey)
        LocalRepositories.useLocalStoreForTesting(nil)
        AuthSessionManager.shared.restoreUserIdForTesting(savedUserId)
        try await super.tearDown()
    }

    /// Three messages from a device we have no session with: the first opens it, the other two
    /// wait in the core's queue, and no redelivery follows. All three are read and saved.
    ///
    /// The stream goes on past them too: it holds at the first message nobody reported.
    ///
    /// Mutations: hand `onOpened` the first opened message of an answer only — two rows are missing;
    /// drop `resolve` in the executor — three messages hold the stream.
    func testMessagesThatWaitedForTheSessionAreSavedWhenItOpens() throws {
        let (writer, writerId) = try makeTestDevice()
        _ = try writer.reopenSession(contactId: mineId, recipientBundle: try mine.pqxdhTestBundle())
        // As after a launch: the core remembers no processed id and asks about each message.
        try mine.importOrchestratorState(data: try mine.exportOrchestratorState())

        let certificate = try TestCertificateServer.shared.certificate(for: writer, account: contactAccount)
        var ids: [String] = []
        for text in ["one", "two", "three"] {
            let (id, wire) = try chatMessage(text, from: writer, to: mineId)
            ids.append(id)
            StreamCursorTracker.shared.track(messageId: id, cursor: "cursor-\(text)")
            router.routeIncomingMessage(ChatMessage(
                id: id, from: contactAccount, to: me, timestamp: UInt64(Date().timeIntervalSince1970),
                senderDeviceId: writerId, senderCertificate: certificate, rawPayload: wire
            ))
        }
        XCTAssertEqual(CryptoManager.shared.pendingMessageCount(forDevice: writerId), 3,
                       "the fixture: all three wait for the session")
        XCTAssertEqual(StreamCursorTracker.shared.inFlightCount, 3, "the fixture: the stream holds at them")

        // What SessionCoordinator.openReceiving does with the core's answer.
        let opened = try CryptoManager.shared.openReceiving(device: writerId)
        XCTAssertEqual(opened.openedDevice, writerId, "the fixture: the session opens")
        SessionActionExecutor.shared.execute(opened.actions)

        let saved = try ids.map { try LocalRepositories.messages.message($0).map { LocalMessagePayload.decode($0.body).plainText } }
        XCTAssertEqual(saved, ["one", "two", "three"], "every message that waited is read")
        XCTAssertEqual(CryptoManager.shared.pendingMessageCount(forDevice: writerId), 0)
        XCTAssertEqual(StreamCursorTracker.shared.inFlightCount, 0, "the stream goes on past them")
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
