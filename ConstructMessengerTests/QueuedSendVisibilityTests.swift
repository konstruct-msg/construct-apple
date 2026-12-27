//
//  QueuedSendVisibilityTests.swift
//  ConstructMessengerTests
//
//  A send held for a session must be on screen while it waits.
//
//  `ChatSendCoordinator.sendMessage` used to append to an in-memory queue and return without
//  writing anything: the composer cleared, and the chat stayed blank until the session came up
//  (real send) or gave up (`failQueuedMessages` inserted a `.failed` row). During a slow session
//  init that is a visible hole and the same complaint as the invisible upload placeholder fixed in
//  sessions/2026-07-31-send-feedback-invisible-upload-placeholder — "I sent it and nothing
//  happened". Media suffered more: its branch returned before `sendMediaMessage`, so not even an
//  upload placeholder was created.
//
//  Two things this pins that are easy to regress in opposite directions:
//    1. queueing writes exactly ONE row (writing none is the original defect);
//    2. giving up FLIPS that row (inserting a second was correct only while queueing wrote none —
//       now it shows the same message twice, once waiting forever and once failed).
//

import XCTest
import CoreData
@testable import Construct_Messenger

@MainActor
final class QueuedSendVisibilityTests: XCTestCase {

    private var container: NSPersistentContainer!
    private var context: NSManagedObjectContext { container.viewContext }
    private let me = "8f2c1d55-0000-4000-8000-000000000001"
    private var peer = ""

    override func setUp() async throws {
        try await super.setUp()
        container = PersistenceController(inMemory: true).container
        // Messages and the chat's row are written through the repositories; point them here.
        LocalRepositories.useMessagesForTesting(container)
        LocalRepositories.useChatsForTesting(container)
    }

    override func tearDown() async throws {
        LocalRepositories.useMessagesForTesting(nil)
        LocalRepositories.useChatsForTesting(nil)
        container = nil
        try await super.tearDown()
    }

    private func makeCoordinator() -> (ChatSendCoordinator, Chat) {
        let other = User(context: context)
        other.id = UUID().uuidString
        other.username = "annie"
        other.displayName = ""
        peer = other.id
        let chat = Chat(context: context)
        chat.id = UUID().uuidString
        chat.otherUser = other
        // The repository reads what is saved, on its own context.
        try! context.save()

        let coordinator = ChatSendCoordinator(
            conversation: Conversation(chatId: chat.id, peerId: other.id),
            viewContext: context,
            sessionManager: ChatSessionManager(peerId: other.id)
        )
        return (coordinator, chat)
    }

    private func rows(in chat: Chat) -> [Message] {
        let request = Message.fetchRequest()
        request.predicate = NSPredicate(format: "chat == %@", chat)
        request.sortDescriptors = [NSSortDescriptor(key: "timestamp", ascending: true)]
        // Writes land through the repository's own context, and the merge into this one comes a
        // run-loop pass later; what this context already holds is read again first.
        context.refreshAllObjects()
        return (try? context.fetch(request)) ?? []
    }

    // MARK: - The hole

    /// The defect itself: queueing a text send left the transcript empty.
    func testQueuedTextSendIsVisibleImmediately() {
        let (coordinator, chat) = makeCoordinator()
        XCTAssertTrue(rows(in: chat).isEmpty)

        coordinator.enqueueUntilSessionExistsForTesting(
            text: "погоди, сейчас", recipientId: peer, currentUserId: me)

        let written = rows(in: chat)
        XCTAssertEqual(written.count, 1, "the send must be on screen while it waits for a session")
        XCTAssertEqual(written.first?.deliveryStatus, .queued)
        XCTAssertEqual(written.first?.legacyBody, "погоди, сейчас")
        XCTAssertEqual(written.first?.isSentByMe, true)
    }

    /// `.queued` is not decoration: `MessageRetryManager.sendQueuedMessages` fetches exactly that
    /// status, which is what drains the row. A stub written as `.sending` or `.failed` would sit
    /// on screen and never be sent by anyone.
    func testQueuedTextSendIsInTheStateTheFlushFetches() {
        let (coordinator, chat) = makeCoordinator()
        coordinator.enqueueUntilSessionExistsForTesting(
            text: "hi", recipientId: peer, currentUserId: me)

        let request = Message.fetchRequest()
        request.predicate = NSPredicate(
            format: "chat == %@ AND deliveryStatusRaw == %d", chat, DeliveryStatus.queued.rawValue)
        XCTAssertEqual((try? context.fetch(request))?.count, 1,
                       "the row must match the predicate the queued flush uses, or nothing drains it")
    }

    /// 403/C2: killing iOS at preflight used to erase an accepted send. The row must already
    /// exist before the composer returns, and a refused preflight must hand that row to retry.
    func testAcceptedTextIsStoredBeforePreflightAndReusesItsRowWhenDeferred() async throws {
        let (coordinator, chat) = makeCoordinator()
        let task = try XCTUnwrap(coordinator.sendTextWithExistingSession(
            text: "accepted before preflight", senderId: me,
            preflight: { _ in false }
        ))

        let before = rows(in: chat)
        XCTAssertEqual(before.count, 1)
        let id = try XCTUnwrap(before.first?.id)
        XCTAssertEqual(before.first?.legacyBody, "accepted before preflight")
        XCTAssertEqual(before.first?.deliveryStatus, .sending)
        XCTAssertTrue(try LocalRepositories.messages.pendingSends(inChat: chat.id, retryCeiling: 1, limit: 10).isEmpty,
                      "retry must not race the live preflight")

        await task.value

        let after = try LocalRepositories.messages.pendingSends(inChat: chat.id, retryCeiling: 1, limit: 10)
        XCTAssertEqual(after.map(\.id), [id])
        XCTAssertEqual(after.first?.deliveryStatus, .queued)
        XCTAssertEqual(rows(in: chat).count, 1)
        XCTAssertEqual(coordinator.inMemoryQueueCountForTesting, 0)
    }

    /// Media queued before a session gets a placeholder too — its branch used to return before
    /// `sendMediaMessage`, so not even the upload cell appeared.
    func testQueuedMediaSendGetsAPlaceholderRow() {
        let (coordinator, chat) = makeCoordinator()
        coordinator.enqueueUntilSessionExistsForTesting(
            text: "подпись",
            fileURLs: [URL(fileURLWithPath: "/tmp/report.pdf")],
            recipientId: peer, currentUserId: me)

        XCTAssertEqual(rows(in: chat).count, 1, "a queued file send must show its upload cell")
    }

    // MARK: - Give-up must not duplicate

    /// The regression the fix makes possible: the row already exists, so failing must flip it.
    func testGiveUpFlipsTheExistingRowInsteadOfAddingASecond() {
        let (coordinator, chat) = makeCoordinator()
        coordinator.enqueueUntilSessionExistsForTesting(
            text: "не дошло", recipientId: peer, currentUserId: me)
        let queuedId = rows(in: chat).first?.id

        coordinator.failQueuedMessagesForTesting(reason: "init_failed")

        let after = rows(in: chat)
        XCTAssertEqual(after.count, 1, "the same message must not appear twice — once stuck, once failed")
        XCTAssertEqual(after.first?.id, queuedId, "the row on screen is the one that must fail")
        XCTAssertEqual(after.first?.deliveryStatus, .failed)
    }

    /// A queued media send must fail its placeholder, not leave it uploading forever.
    func testGiveUpFailsTheMediaPlaceholder() {
        let (coordinator, chat) = makeCoordinator()
        coordinator.enqueueUntilSessionExistsForTesting(
            text: "фото", fileURLs: [URL(fileURLWithPath: "/tmp/a.jpg")],
            recipientId: peer, currentUserId: me)

        coordinator.failQueuedMessagesForTesting(reason: "init_failed")

        let after = rows(in: chat)
        XCTAssertEqual(after.count, 1)
        XCTAssertEqual(after.first?.deliveryStatus, .failed,
                       "a placeholder left at .sending is stuck: no sweeper resets that state")
    }

    /// Failing twice must stay idempotent — the give-up callback is not guaranteed to fire once.
    func testGiveUpTwiceDoesNotDuplicate() {
        let (coordinator, chat) = makeCoordinator()
        coordinator.enqueueUntilSessionExistsForTesting(
            text: "once", recipientId: peer, currentUserId: me)

        coordinator.failQueuedMessagesForTesting(reason: "init_failed")
        coordinator.failQueuedMessagesForTesting(reason: "init_failed")

        XCTAssertEqual(rows(in: chat).count, 1)
    }

    /// Text must not be held in memory as well as in Core Data. Both drains are live at once —
    /// `onSessionReady` replays the in-memory queue while `connectionStatus == .connected` runs the
    /// Core Data flush — so a text send in both places is delivered to the peer TWICE.
    ///
    /// Row counting alone cannot see this (a send in both places still leaves one row, and the
    /// duplicate only appears on the success path a unit test cannot reach), so the in-memory queue
    /// is asserted directly. An earlier version of this test checked only the row count and passed
    /// under the mutation it was written to catch.
    func testTextIsNotAlsoHeldInTheInMemoryQueue() {
        let (coordinator, chat) = makeCoordinator()
        coordinator.enqueueUntilSessionExistsForTesting(
            text: "single", recipientId: peer, currentUserId: me)

        XCTAssertEqual(coordinator.inMemoryQueueCountForTesting, 0,
                       "text belongs to the Core Data queue only — held in both, the peer gets it twice")
        XCTAssertEqual(rows(in: chat).count, 1)
        XCTAssertEqual(rows(in: chat).first?.legacyBody, "single")
    }

    /// The converse: media MUST be in memory, because the Core Data flush cannot carry it
    /// (a retry does not encrypt `.media` again, and there is no content to re-encrypt until the
    /// upload produces it). Its row is a placeholder for visibility, not a queue entry.
    func testMediaIsHeldInMemoryBecauseTheFlushCannotCarryIt() {
        let (coordinator, _) = makeCoordinator()
        coordinator.enqueueUntilSessionExistsForTesting(
            text: "фото", fileURLs: [URL(fileURLWithPath: "/tmp/a.jpg")],
            recipientId: peer, currentUserId: me)

        XCTAssertEqual(coordinator.inMemoryQueueCountForTesting, 1,
                       "nothing else would ever send this — the queued flush skips media")
    }

    /// An upload outlives its chat screen; its retry must too. The payload is stored where
    /// any coordinator finds it — here one that never saw the upload, as the reopened chat's is
    /// (2026-10-14: the retry found nothing and the files were lost).
    func testARetryFromANewChatScreenFindsTheUpload() throws {
        let uploads = PendingUploads()
        let placeholderId = UUID().uuidString
        let missing = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(UUID().uuidString).mp3")
        uploads.store(.init(attachments: [], fileURLs: [missing], caption: "", replyTo: nil), for: placeholderId)

        let (_, chat) = makeCoordinator()
        let reopened = ChatSendCoordinator(
            conversation: Conversation(chatId: chat.id, peerId: peer),
            viewContext: context,
            sessionManager: ChatSessionManager(peerId: peer),
            pendingUploads: uploads
        )
        let row = TranscriptRow(MessageRecord(
            id: placeholderId, chatId: chat.id, fromUserId: me, toUserId: peer,
            isSentByMe: true, timestamp: Date(), orderKey: "k1",
            body: LocalMessagePayload.encodeText(""), contentType: .regular, deliveryStatus: .failed,
            retryCount: 0, suiteId: 0, isEdited: false, editedAt: nil, replyToMessageId: nil,
            replyQuote: nil, transcript: nil, transcriptLanguage: nil, transcriptGeneratedAt: nil
        ), revision: 0)
        reopened.retryMessage(row)
        XCTAssertNil(uploads.take(placeholderId), "the retry did not take the stored upload")
    }

    // MARK: - A voice message that did not go

    /// Its retry sends the recording again (2026-12-27: the button was there and the recording was
    /// kept nowhere, so the tap only failed the message once more).
    /// Mutation: no `pendingUploads.store` in `sendVoiceMessage`.
    func testTheRetryOfAVoiceMessageSendsTheRecording() async throws {
        let savedUserId = AuthSessionManager.shared.currentUserId
        AuthSessionManager.shared.restoreUserIdForTesting(me)
        defer { AuthSessionManager.shared.restoreUserIdForTesting(savedUserId) }
        let uploads = PendingUploads()
        let (_, chat) = makeCoordinator()
        let coordinator = ChatSendCoordinator(
            conversation: Conversation(chatId: chat.id, peerId: peer),
            viewContext: context,
            sessionManager: ChatSessionManager(peerId: peer),
            pendingUploads: uploads
        )
        // No such file: the upload fails before it reaches the network.
        let recording = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        coordinator.sendVoiceMessage(url: recording, duration: 3, waveform: [0.1, 0.5])
        let first = try await failedRow(in: chat, besides: nil)

        coordinator.retryMessage(TranscriptRow(first, revision: 0))
        let second = try await failedRow(in: chat, besides: first.id)
        XCTAssertNil(try LocalRepositories.messages.message(first.id), "the failed one gives way")
        let voice = try XCTUnwrap(uploads.take(second.id)?.voice, "kept for the next retry")
        XCTAssertEqual(voice.url, recording)
        XCTAssertEqual(voice.duration, 3)
        XCTAssertEqual(voice.waveform, [0.1, 0.5])
    }

    /// Mutation: `stop` forgets the recording and leaves its file.
    func testARecordingGoesWithItsMessage() throws {
        let uploads = PendingUploads()
        let recording = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        try Data([1]).write(to: recording)
        uploads.store(.init(voice: .init(url: recording, duration: 1, waveform: []), replyTo: nil), for: "p")
        uploads.stop("p")
        XCTAssertFalse(FileManager.default.fileExists(atPath: recording.path))
    }

    private func failedRow(in chat: Chat, besides other: String?) async throws -> MessageRecord {
        for _ in 0..<200 {
            for row in rows(in: chat) where row.id != other && row.deliveryStatus == .failed {
                return try XCTUnwrap(try LocalRepositories.messages.message(row.id))
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("no failed message in the chat")
        throw CancellationError()
    }
}
