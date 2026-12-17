//
//  SenderSyncOpensTheDeviceItNamesTests.swift
//  Construct Messenger
//
//  A SENDER_SYNC names the device that wrote it, and only that session is tried (todo/254). The core
//  opens it like any message, and it is filed as our own. Real router, real cores. That a copy was
//  refused shows in the ratchet: a message that was not read still can be.
//

import XCTest
import CoreData
import SwiftProtobuf
@testable import Construct_Messenger

/// What the router asks the coordinator for.
@MainActor
private final class RecordingDelegate: MessageRouterDelegate {
    private(set) var opens: [PeerAddress] = []
    private(set) var errors: [PeerAddress] = []
    func messageRouter(_ router: MessageRouter, receivedDecryptionError peer: PeerAddress, payload: Data, opened: Bool) { errors.append(peer) }
    func messageRouter(_ router: MessageRouter, canOpenReceiving peer: PeerAddress, for message: ChatMessage) { opens.append(peer) }
    func messageRouter(_ router: MessageRouter, didDecryptDeliveryReceipt messageIds: [String], of peerId: String) {}
    func messageRouter(_ router: MessageRouter, needsUsernameUpdate peer: PeerAddress) {}
}

@MainActor
final class SenderSyncOpensTheDeviceItNamesTests: XCTestCase {
    private let me = "e7a4e3d2-0000-4000-8000-0000000000aa"
    private let contactAccount = "e7a4e3d2-0000-4000-8000-0000000000bb"

    private var mine: OrchestratorCore!
    private var mineId = ""
    private var coreBefore: OrchestratorCore?
    private var savedUserId: String?
    private var router: MessageRouter!
    private var context: NSManagedObjectContext!
    private let delegate = RecordingDelegate()
    private var savedKey: Data?

    override func setUp() async throws {
        try await super.setUp()
        savedUserId = AuthSessionManager.shared.currentUserId
        AuthSessionManager.shared.updateUserId(me)
        (mine, mineId) = try makeTestDevice()
        // The app hands the core the server's keys before each event.
        savedKey = UserDefaults.standard.data(forKey: VeilCertFetcher.cachedBundleSigningKeyKey)
        UserDefaults.standard.set(TestCertificateServer.shared.verifyingKey, forKey: VeilCertFetcher.cachedBundleSigningKeyKey)
        coreBefore = CryptoManager.shared.orchestratorCore
        CryptoManager.shared.orchestratorCore = mine

        let container = PersistenceController(inMemory: true).container
        LocalRepositories.useProcessedMessagesForTesting(CoreDataProcessedMessageStore(container: container))
        LocalRepositories.usePeerDevicesForTesting(CoreDataPeerDeviceStore(container: container))
        LocalRepositories.useContactsForTesting(container)
        LocalRepositories.useChatsForTesting(container)
        LocalRepositories.useMessagesForTesting(container)
        context = container.viewContext
        router = MessageRouter()
        router.setContext(context)
        router.delegate = delegate
        LocalRepositories.useMessagePartsForTesting(LocalStoreMessagePartStore(session: .inMemoryForTesting()))
    }

    override func tearDown() async throws {
        CryptoManager.shared.orchestratorCore = coreBefore
        UserDefaults.standard.set(savedKey, forKey: VeilCertFetcher.cachedBundleSigningKeyKey)
        LocalRepositories.useMessagePartsForTesting(nil)
        LocalRepositories.useKeyValueForTesting(nil)
        LocalRepositories.useProcessedMessagesForTesting(nil)
        LocalRepositories.usePeerDevicesForTesting(nil)
        LocalRepositories.useContactsForTesting(nil)
        LocalRepositories.useChatsForTesting(nil)
        LocalRepositories.useMessagesForTesting(nil)
        AuthSessionManager.shared.restoreUserIdForTesting(savedUserId)
        try await super.tearDown()
    }

    // MARK: - On the real core

    /// A copy is our own message: a sent row in the conversation its header names, under the sender's
    /// id, with no contact or chat made for ourselves. The second delivery of it changes nothing.
    ///
    /// Mutations: treat a copy as a contact's message in `executeRustActions`; take the partner
    /// from anywhere but the header; count a duplicate as unroutable.
    func testACopyIsSavedAsOurOwnMessage() throws {
        let sibling = try deviceWithSession()
        let id = UUID()
        let message = try copy(
            try sibling.core.encryptToWire(contactId: mineId, plaintext: try XCTUnwrap(try frames("hi", id: id).first)),
            certifiedBy: sibling.core, account: me
        )
        let unroutable = PerformanceMetrics.shared.count(event: .senderSyncUnroutable)

        route(message)
        route(message)

        let row = try XCTUnwrap(try LocalRepositories.messages.message(id.uuidString.lowercased()))
        XCTAssertTrue(row.isSentByMe)
        XCTAssertEqual(row.toUserId, contactAccount)
        XCTAssertEqual(LocalMessagePayload.decode(row.body).plainText, "hi")
        XCTAssertEqual(try LocalRepositories.chats.chats().map(\.peerId), [contactAccount])
        XCTAssertNil(try LocalRepositories.contacts.contact(me))
        XCTAssertTrue(PersistentACKStore.shared.isProcessedDurably(message.id))
        XCTAssertEqual(PerformanceMetrics.shared.count(event: .senderSyncUnroutable), unroutable)
    }

    /// The header is in the first part only, and comes off once the parts are together.
    ///
    /// Mutation: strip the header from each part — no row.
    func testALongCopyIsSavedWhenItsLastPartComes() throws {
        let sibling = try deviceWithSession()
        let id = UUID()
        let text = String(repeating: "the quick brown fox. ", count: 400)
        let parts = try frames(text, id: id)
        XCTAssertGreaterThan(parts.count, 1, "the fixture")
        for frame in parts.reversed() {
            XCTAssertNil(try LocalRepositories.messages.message(id.uuidString.lowercased()))
            let message = try copy(
                try sibling.core.encryptToWire(contactId: mineId, plaintext: frame), certifiedBy: sibling.core, account: me
            )
            route(message)
            XCTAssertTrue(PersistentACKStore.shared.isProcessedDurably(message.id))
        }
        let row = try XCTUnwrap(try LocalRepositories.messages.message(id.uuidString.lowercased()))
        XCTAssertEqual(LocalMessagePayload.decode(row.body).plainText, text)
    }

    /// What another device of ours says about us is applied to us: the profile on our own row, the
    /// read markers to the chat they name. From a contact the same markers are dropped.
    ///
    /// Mutation: send a copy's control frames to `handleControlFrame` — both assertions redden.
    func testControlFramesFromASiblingAreAboutUs() throws {
        LocalRepositories.useKeyValueForTesting(DefaultsKeyValueStore(defaults: try XCTUnwrap(UserDefaults(suiteName: "sync-\(UUID().uuidString)"))))
        let sibling = try deviceWithSession()
        try LocalRepositories.ownProfile.save(OwnProfileRecord(accountId: me, username: "me", displayName: "Old", avatar: nil, profileEditedAtMs: 1))
        let partner = UUID().uuidString.lowercased()
        let chat = try MessageRouter.chatId(forPeer: partner)
        _ = try LocalRepositories.chats.setUnread(chat, 3)

        let profile = sharedProfileEncode(profile: SharedProfile(displayName: "New", editedAtMs: 2, avatar: .removed))
        let markers = try XCTUnwrap(ReadSync.encode([partner: ReadSync.Boundary(sentAtMs: 5, messageId: "m")]))
        for (payload, type) in [(profile, Shared_Proto_Core_V1_ContentType.profile), (markers, .readSync)] {
            let frame = ChunkedMessageCodec.frameWhole(payload, contentType: type.byte, messageId: UUID())
            route(try copy(
                try sibling.core.encryptToWire(contactId: mineId, plaintext: frame), certifiedBy: sibling.core, account: me
            ))
        }

        XCTAssertEqual(try LocalRepositories.ownProfile.profile(accountId: me)?.displayName, "New")
        XCTAssertEqual(try LocalRepositories.chats.chat(chat)?.unreadCount, 0)
    }

    /// A server signs certificates and nothing checks the signature on an existing session, so it
    /// can hand back a contact's message as a copy naming the contact's device. Read that way the
    /// contact's profile or card is applied as our own.
    func testACopyNamingAContactsDeviceIsNotRead() throws {
        let contact = try deviceWithSession()
        _ = try LocalRepositories.peerDevices.record([PeerDeviceRecord(
            deviceId: contact.id,
            accountId: contactAccount,
            identityKey: Data(repeating: 7, count: 32),
            firstSeenAt: Date()
        )])
        let wire = try contact.core.encryptToWire(contactId: mineId, plaintext: Data("theirs".utf8))

        route(try copy(wire, certifiedBy: contact.core, account: me))

        XCTAssertEqual(
            try mine.decryptWirePayload(contactId: contact.id, wirePayload: wire).plaintext,
            Data("theirs".utf8),
            "the message is still the contact's to read"
        )
    }

    func testACopyCertifiedForAnotherAccountIsNotRead() throws {
        let sibling = try deviceWithSession()
        let wire = try sibling.core.encryptToWire(contactId: mineId, plaintext: Data("copy".utf8))

        route(try copy(wire, certifiedBy: sibling.core, account: contactAccount))

        XCTAssertEqual(
            try mine.decryptWirePayload(contactId: sibling.id, wirePayload: wire).plaintext,
            Data("copy".utf8)
        )
    }

    /// Nothing says which session it belongs to, so none is tried, and the drop is counted.
    func testACopyWithoutACertificateIsDroppedAndCounted() throws {
        let sibling = try deviceWithSession()
        let wire = try sibling.core.encryptToWire(contactId: mineId, plaintext: Data("copy".utf8))
        let before = PerformanceMetrics.shared.count(event: .senderSyncUnroutable)

        route(syncMessage(wire, certificate: nil))

        XCTAssertEqual(PerformanceMetrics.shared.count(event: .senderSyncUnroutable), before + 1)
        XCTAssertEqual(
            try mine.decryptWirePayload(contactId: sibling.id, wirePayload: wire).plaintext,
            Data("copy".utf8)
        )
    }

    /// The named session is the only one tried: another sibling's session is not walked to. The
    /// session that did not read the copy is still held: the core tells the writer, who opens a new
    /// state.
    func testACopyNamingOneSiblingIsNotReadByAnother() throws {
        let named = try deviceWithSession()
        let writer = try deviceWithSession()
        let wire = try writer.core.encryptToWire(contactId: mineId, plaintext: Data("copy".utf8))
        let before = PerformanceMetrics.shared.count(event: .senderSyncUnroutable)
        let message = try copy(wire, certifiedBy: named.core, account: me)

        route(message)

        XCTAssertEqual(PerformanceMetrics.shared.count(event: .senderSyncUnroutable), before + 1)
        XCTAssertTrue(PersistentACKStore.shared.isProcessedDurably(message.id))
        XCTAssertTrue(mine.hasSession(contactId: named.id))
        XCTAssertEqual(
            try mine.decryptWirePayload(contactId: writer.id, wirePayload: wire).plaintext,
            Data("copy".utf8)
        )
    }

    /// A sibling's first message waits in the core like a contact's, the coordinator is asked to
    /// open it under our own account, and it is saved from the drain — with no contact row for us.
    ///
    /// Mutation: drop the `isSenderSync` check before `ensureContact` in `resolveCoreDrain`.
    func testAFirstCopyOpensTheSessionItNamesAndIsSaved() throws {
        let (message, siblingId, id) = try firstCopy()

        route(message)
        XCTAssertEqual(delegate.opens, [PeerAddress(account: me, device: siblingId)])

        // What SessionCoordinator.openReceiving does with the core's answer.
        let opened = try XCTUnwrap(CryptoManager.shared.openReceiving(device: siblingId))
        XCTAssertEqual(opened.openedDevice, siblingId)
        router.resolveCoreDrain(opened.actions, site: "test")

        XCTAssertTrue(mine.hasSession(contactId: siblingId))
        XCTAssertEqual(try LocalRepositories.messages.message(id)?.toUserId, contactAccount)
        XCTAssertNil(try LocalRepositories.contacts.contact(me))
    }

    /// A copy whose session never opened is counted when it is let go, not forgotten.
    ///
    /// Mutation: drop the metric in `releaseCoreQueued`.
    func testAFirstCopyThatOpenedNothingIsCounted() throws {
        let (message, _, _) = try firstCopy()
        route(message)
        let before = PerformanceMetrics.shared.count(event: .senderSyncUnroutable)
        router.releaseCoreQueued([message.id])
        XCTAssertEqual(PerformanceMetrics.shared.count(event: .senderSyncUnroutable), before + 1)
        router.releaseCoreQueued([message.id])
        XCTAssertEqual(PerformanceMetrics.shared.count(event: .senderSyncUnroutable), before + 1, "once")
    }

    /// A sibling that could not read our copy says so, and the core has to hear it: until it does,
    /// every later copy goes out on a state the sibling does not hold. Our own traffic handed back
    /// by the fan-out names no other device and is still dropped.
    ///
    /// Mutations: drop the branch; accept an error that names no device.
    func testADecryptionErrorFromASiblingIsHeard() throws {
        for device in ["5e1b1192d7a94d0e8f1c2a3b4c5d6e7f", ""] {
            route(ChatMessage(
                id: UUID().uuidString, from: me, to: me, timestamp: 1,
                contentType: Shared_Proto_Core_V1_ContentType.decryptionError.byte,
                senderDeviceId: device, rawPayload: Data([1])
            ))
        }
        XCTAssertEqual(delegate.errors, [PeerAddress(account: me, device: "5e1b1192d7a94d0e8f1c2a3b4c5d6e7f")])
    }

    func testThisDevicesOwnErrorIsNotASiblings() {
        let error = ChatMessage(id: "m", from: me, to: me, timestamp: 1, senderDeviceId: "this", rawPayload: Data())
        XCTAssertFalse(MessageRouter.isFromAnotherOwnDevice(error, ourAccountId: me, ourDeviceId: "this"))
        XCTAssertTrue(MessageRouter.isFromAnotherOwnDevice(error, ourAccountId: me, ourDeviceId: "other"))
        XCTAssertFalse(MessageRouter.isFromAnotherOwnDevice(error, ourAccountId: contactAccount, ourDeviceId: "other"))
    }

    // MARK: - The sending side

    /// No certificate, no copy, and the ratchet has not moved for one that never went.
    func testASenderAsksForItsCertificateBeforeItEncrypts() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("ConstructMessenger/Services/Messaging/MultiDeviceSendCoordinator.swift"),
            encoding: .utf8
        )
        let function = try XCTUnwrap(source.range(of: "private func sendToDevice("))
        let body = source[function.lowerBound...]
        let certificate = try XCTUnwrap(body.range(of: "try await StealthSenderService.shared.getSenderCertificate()"))
        let encrypt = try XCTUnwrap(body.range(of: "OutboundSessionService.shared.encryptOutgoing("))
        XCTAssertLessThan(certificate.lowerBound, encrypt.lowerBound)
    }

    // MARK: - The decision

    private func origin(
        account: String?, device: String?, recordedUnder: String? = nil
    ) -> SenderSyncOrigin {
        SenderSyncOrigin.of(
            certifiedAccount: account,
            device: device,
            myUserId: me,
            myDeviceId: "this-device",
            accountOfDevice: { _ in recordedUnder }
        )
    }

    func testOurAccountAndAnotherDeviceIsThatDevice() {
        XCTAssertEqual(origin(account: me, device: "sibling"), .device("sibling"))
        XCTAssertEqual(origin(account: me, device: "sibling", recordedUnder: me), .device("sibling"))
    }

    func testNoCertificateNamesNobody() {
        XCTAssertEqual(origin(account: nil, device: nil), .unnamed)
        XCTAssertEqual(origin(account: me, device: ""), .unnamed)
    }

    func testAnotherAccountIsNotOurs() {
        XCTAssertEqual(origin(account: contactAccount, device: "sibling"), .notOurs)
    }

    func testADeviceRecordedUnderAnotherAccountIsNotOurs() {
        XCTAssertEqual(origin(account: me, device: "contact", recordedUnder: contactAccount), .notOurs)
    }

    func testThisDeviceIsNotASibling() {
        XCTAssertEqual(origin(account: me, device: "this-device"), .notOurs)
    }

    // MARK: - Helpers

    private func route(_ message: ChatMessage) {
        router.routeIncomingMessage(message, in: context)
    }

    /// Our message to the contact as another device of ours copies it: the header that names the
    /// conversation, then the content, framed.
    private func frames(_ text: String, id: UUID) throws -> [Data] {
        var content = Shared_Proto_Messaging_V1_MessageContent()
        content.text = .with { $0.text = text }
        let header = try XCTUnwrap(SenderSyncRouting(partnerUserId: contactAccount).encoded())
        return ChunkedMessageCodec.encodeChunks(
            plaintext: header + (try content.serializedData()), messageId: id,
            contentType: Shared_Proto_Core_V1_ContentType.senderSync.byte
        )
    }

    /// A copy from a device we have no session with: it carries the handshake.
    private func firstCopy() throws -> (message: ChatMessage, device: String, rowId: String) {
        let (sibling, siblingId) = try makeTestDevice()
        _ = try sibling.initSession(contactId: mineId, recipientBundle: try mine.pqxdhTestBundle())
        let id = UUID()
        let frame = try XCTUnwrap(try frames("first", id: id).first)
        let message = try copy(
            try sibling.encryptToWire(contactId: mineId, plaintext: frame), certifiedBy: sibling, account: me
        )
        return (message, siblingId, id.uuidString.lowercased())
    }

    /// A device whose messages to `mine` carry no handshake header any more: both sides have spoken.
    private func deviceWithSession() throws -> (core: OrchestratorCore, id: String) {
        let (peer, peerId) = try makeTestDevice()
        _ = try peer.initSession(contactId: mineId, recipientBundle: try mine.pqxdhTestBundle())
        let first = try peer.encryptToWire(contactId: mineId, plaintext: Data("first".utf8))
        _ = try mine.pqxdhTestReceive(from: peer, first: first)
        let reply = try mine.encryptToWire(contactId: peerId, plaintext: Data("reply".utf8))
        _ = try peer.decryptWirePayload(contactId: mineId, wirePayload: reply)
        return (peer, peerId)
    }

    private func copy(_ wire: Data, certifiedBy device: OrchestratorCore, account: String) throws -> ChatMessage {
        syncMessage(wire, certificate: try TestCertificateServer.shared.certificate(for: device, account: account))
    }

    private func syncMessage(_ wire: Data, certificate: SenderCertificate?) -> ChatMessage {
        ChatMessage(
            id: UUID().uuidString,
            from: me,
            to: me,
            timestamp: UInt64(Date().timeIntervalSince1970),
            contentType: Shared_Proto_Core_V1_ContentType.senderSync.byte,
            senderDeviceId: certificate?.deviceId ?? "",
            senderCertificate: certificate,
            rawPayload: wire
        )
    }
}
