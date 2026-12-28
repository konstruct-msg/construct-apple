//
//  SuspendedAccountTests.swift
//  ConstructMessengerTests
//
//  What this app does with a suspension (todo 467). The rule itself, what is closed and what is
//  not, is the core's and tested there (construct-rules `account::suspension`). Each test names the
//  mutations that must redden it.
//

import CryptoKit
import GRPCCore
import XCTest
@testable import Construct_Messenger

@MainActor
final class SuspendedAccountTests: XCTestCase {

    private var directory: URL!
    private var session: LocalStoreSession!
    private var savedUserId: String?

    override func setUp() async throws {
        try await super.setUp()
        savedUserId = AuthSessionManager.shared.currentUserId
        AuthSessionManager.shared.updateUserId("me")
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        session = try open("a")
        Self.stand(on: session)
    }

    override func tearDown() async throws {
        Self.stand(on: nil)
        AuthSessionManager.shared.restoreUserIdForTesting(savedUserId)
        session = nil
        try FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    private func open(_ name: String) throws -> LocalStoreSession {
        try LocalStoreSession.open(
            at: directory.appendingPathComponent("\(name).db"), key: SymmetricKey(size: .bits256)
        ).get()
    }

    private static func stand(on session: LocalStoreSession?) {
        LocalRepositories.useLocalStoreForTesting(session, asAppSession: true)
        NotificationCenter.default.post(name: .localStoreReplaced, object: nil)
    }

    private func refusal(_ number: String? = "1", code: RPCError.Code = .failedPrecondition) -> RPCError {
        var metadata = Metadata()
        if let number { metadata.addString(number, forKey: "construct-account-refusal") }
        return RPCError(code: code, message: "Account is suspended", metadata: metadata)
    }

    private func suspend() async {
        await SuspendedAccount.askServer { 6 }
        await shown(true)
    }

    private func lift() async {
        await SuspendedAccount.askServer { 3 }
        await shown(false)
    }

    private func shown(_ suspended: Bool) async {
        for _ in 0..<200 where SuspendedAccount.shared.isSuspended != suspended {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(SuspendedAccount.shared.isSuspended, suspended)
    }

    // MARK: - Learned and kept

    /// Mutations: read the text; drop the trailer; do not keep the bytes; do not show the change.
    func testARefusedCallClosesSendingAndARestartKeepsItClosed() async throws {
        SuspendedAccount.callFailed(refusal(nil))
        SuspendedAccount.callFailed(refusal("1", code: .unauthenticated))
        XCTAssertTrue(SuspendedAccount.allows(.words), "only the number, on its status")

        SuspendedAccount.callFailed(refusal())
        XCTAssertFalse(SuspendedAccount.allows(.words))
        await shown(true)

        // What a restart does: nothing held, read from the store.
        NotificationCenter.default.post(name: .localStoreReplaced, object: nil)
        XCTAssertFalse(SuspendedAccount.allows(.words))
        XCTAssertTrue(SuspendedAccount.shared.isSuspended)
    }

    /// Mutations: take a failed call for an answer; keep the state in the process, not the store.
    func testOnlyTheServersAnswerLiftsItAndAnotherAccountDoesNotInheritIt() async throws {
        await suspend()
        await SuspendedAccount.askServer { throw RPCError(code: .unavailable, message: "") }
        XCTAssertFalse(SuspendedAccount.allows(.words))
        await lift()
        await suspend()

        Self.stand(on: try open("b"))
        XCTAssertTrue(SuspendedAccount.allows(.words))
        XCTAssertFalse(SuspendedAccount.shared.isSuspended)
    }

    /// Mutation: drop the identity check in `askServer`.
    func testAnAnswerForTheAccountThatLeftIsNotTheNextOnes() async throws {
        let next = try open("b")
        await SuspendedAccount.askServer {
            await MainActor.run { Self.stand(on: next) }
            return 6
        }
        XCTAssertTrue(SuspendedAccount.allows(.words))
        XCTAssertNil(try LocalRepositories.keyValue.get(SuspendedAccount.key))
    }

    // MARK: - Sends

    /// Mutations: drop the guard in the pipeline; ask about `.words` whatever the purpose.
    func testThePipelineRefusesWordsAndLetsUpkeepThrough() async {
        await suspend()
        func send(_ purpose: OutgoingKind) async -> (any Error)? {
            do {
                _ = try await OutboundMessagePipeline.shared.sendToRecipientDevices(
                    purpose: purpose,
                    plan: ChunkedMessagePlan(messageId: UUID(), payloads: [], originalLength: 0),
                    baseMessageId: UUID().uuidString, senderId: "me", recipientId: "nobody",
                    timestamp: 0, kind: .control
                )
                return nil
            } catch { return error }
        }
        let words = await send(.words)
        XCTAssertTrue(words is AccountSuspended, "\(String(describing: words))")
        let upkeep = await send(.upkeep)
        XCTAssertFalse(upkeep is AccountSuspended)
    }

    private func insert(_ id: String, _ status: DeliveryStatus, chat: String) throws {
        try LocalRepositories.messages.insert(MessageRecord(
            id: id, chatId: chat, fromUserId: "me", toUserId: "peer",
            isSentByMe: true, timestamp: Date(),
            orderKey: ServerMessageOrder.pending(localMessageId: id, composedAt: Date()),
            body: Data("words".utf8), contentType: .regular, deliveryStatus: status,
            retryCount: 0, suiteId: 0, isEdited: false, editedAt: nil, replyToMessageId: nil,
            replyQuote: nil, transcript: nil, transcriptLanguage: nil, transcriptGeneratedAt: nil
        ), searchText: "words")
    }

    private func owed() throws -> [String] {
        try LocalRepositories.messages.pendingSends(
            inChat: nil, retryCeiling: Int16(clamping: FeatureFlags.maxMessageRetryAttempts), limit: 10
        ).map(\.id)
    }

    /// A message that waited is failed when the suspension comes and stays so when it is lifted.
    /// Mutations: do not drain on the change; mark it failed without spending its attempts; do not
    /// give up again before opening.
    func testWhatWaitedIsFailedAndDoesNotLeaveByItselfLater() async throws {
        try LocalRepositories.contacts.insert(ContactRecord.new(id: "peer", isContact: true, addedAt: nil))
        let chat = try LocalRepositories.chats.openChat(withPeer: "peer").chat
        let queued = UUID().uuidString.lowercased(), failed = UUID().uuidString.lowercased()
        try insert(queued, .queued, chat: chat.id)
        try insert(failed, .failed, chat: chat.id)
        XCTAssertEqual(Set(try owed()), [queued, failed])

        await suspend()
        for id in [queued, failed] {
            XCTAssertEqual(try LocalRepositories.messages.message(id)?.deliveryStatus, .failed)
        }
        // One whose send was under way when it closed: failed later, with its attempts left.
        try LocalRepositories.messages.setRetryCount(queued, 0)
        await lift()
        XCTAssertEqual(try owed(), [])
    }

    /// The photo outbox runs its jobs whenever the route returns, failed ones too.
    /// Mutations: drop either guard in `resume`; do not give up again before opening.
    func testAPhotoThatWaitedIsNotUploadedWhenTheSuspensionIsLifted() async throws {
        try LocalRepositories.contacts.insert(ContactRecord.new(id: "peer", isContact: true, addedAt: nil))
        let chat = try LocalRepositories.chats.openChat(withPeer: "peer").chat
        let id = UUID().uuidString.lowercased()
        let row = MessagePersistenceService.uploadPlaceholder(
            id: id, fromUserId: "me", toUserId: "peer", caption: "",
            items: [.init(thumbnail: nil, mimeType: "image/jpeg")], replyTo: nil,
            replyToContentOverride: nil, chatId: chat.id
        )
        // Not an album template, so a job that runs fails before it asks the network.
        XCTAssertTrue(try session.store.stagePhotoUpload(placeholder: row.local, photo: Data([1]), albumTemplate: Data([0xff])))

        await suspend()
        XCTAssertEqual(try spent(id), Int16(FeatureFlags.maxMessageRetryAttempts))

        // A route that returns meanwhile starts nothing.
        _ = try session.store.setRetryCount(id: id, count: 0)
        DurablePhotoUploads.shared.resume(currentUserId: "me")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(try spent(id), Int16(FeatureFlags.maxMessageRetryAttempts))

        // An upload under way when it closed fails later, with its attempts left.
        _ = try session.store.setRetryCount(id: id, count: 0)

        await lift()
        // A mark a started job would change.
        _ = try session.store.setDeliveryStatus(id: id, status: DeliveryStatus.queued.rawValue)
        DurablePhotoUploads.shared.resume(currentUserId: "me")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(try session.store.message(id: id)?.deliveryStatus, DeliveryStatus.queued.rawValue)
    }

    private func spent(_ id: String) throws -> Int16? {
        try session.store.message(id: id).map(\.retryCount)
    }

    // MARK: - Calls

    /// Mutations: drop the guard in `startOutgoingCall`; in `handleOffer`.
    func testNoCallStartsAndNoneRings() async {
        await suspend()
        let calls = CallManager.shared
        calls.clearLastError()
        await calls.startOutgoingCall(to: "peer", displayName: "Peer")
        XCTAssertEqual(calls.lastError, AccountSuspended().userText.resolved)
        calls.clearLastError()

        var offer = Shared_Proto_Signaling_V1_CallOffer()
        offer.sdp = "v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n"
        let callId = UUID().uuidString
        calls.handleOffer(offer, callId: callId, from: "peer", callerDevice: "device")
        XCTAssertNil(calls.active)
        XCTAssertNil(calls.machineCall)
    }

    // MARK: - What the person reads

    /// Mutations: drop the case in `AppError.from`; let any FAILED_PRECONDITION say it.
    func testTheRefusalSaysWhyAndNotTryAgainLater() {
        XCTAssertEqual(AppError.from(refusal()).userText.key, "account_suspended")
        XCTAssertEqual(AppError.from(refusal(nil)).userText.key, "error_server")
        XCTAssertEqual(ContactLinkError.accountSuspended.userText.key, "account_suspended")
        XCTAssertTrue(SuspendedAccount.allows(.words), "reading an error changes nothing")
    }

    /// Mutation: offer the actions whatever the standing.
    func testAMessageOffersNoReplyEditReactionOrForwardMeanwhile() async throws {
        try LocalRepositories.contacts.insert(ContactRecord.new(id: "peer", isContact: true, addedAt: nil))
        let chat = try LocalRepositories.chats.openChat(withPeer: "peer").chat
        let id = UUID().uuidString
        try insert(id, .sent, chat: chat.id)
        let row = TranscriptRow(try XCTUnwrap(LocalRepositories.messages.message(id)), revision: 0)
        func bubble() -> MessageBubble {
            MessageBubble(message: row, onRetry: { _ in }, onReply: { _ in }, onDelete: { _ in }, onEdit: { _ in }, onReact: { _, _ in }, onForward: { _ in })
        }
        XCTAssertNotNil(bubble().onReply)
        XCTAssertNotNil(bubble().onForward)
        await suspend()
        let closed = bubble()
        XCTAssertNil(closed.onReply)
        XCTAssertNil(closed.onEdit)
        XCTAssertNil(closed.onReact)
        XCTAssertNil(closed.onRetry)
        XCTAssertNil(closed.onForward)
        XCTAssertNotNil(closed.onDelete, "deleting here stays")
    }

    /// The operator finds the account by a device id. Mutation: leave it out of the letter.
    func testTheLetterNamesTheDevice() throws {
        let url = SuspendedAccountBar.mail(deviceId: "0123abcd")
        let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(parts.scheme, "mailto")
        XCTAssertEqual(parts.path, "support@konstruct.cc")
        XCTAssertEqual(parts.queryItems?.first { $0.name == "body" }?.value, "ID: 0123abcd")
    }
}
