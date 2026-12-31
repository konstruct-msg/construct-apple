import XCTest
import CoreData
@testable import Construct_Messenger

/// Regression cover for media/voice/file upload placeholders being invisible in the transcript.
///
/// The transcript shows `.regular` rows only (`TranscriptWindow.visible`; until 2026-10-12
/// `ChatMessageStore`'s `contentTypeRaw == 0` predicate). The upload placeholders were stamped
/// `.media` (raw 2), so the rows existed in Core Data but were fetched by nothing: the
/// bubble with the local thumbnail and the percentage badge never appeared, and the media
/// only showed up once the upload finished and the real `.regular` message replaced the
/// placeholder. That is the whole "media only appears after it's sent" symptom.
///
/// `MessageContentType.infer` deliberately maps media payloads to `.regular` for this exact
/// reason, so anything that writes `.media` by hand is writing an invisible row.
@MainActor
final class UploadPlaceholderVisibilityTests: XCTestCase {
    private var context: NSManagedObjectContext!
    private var container: NSPersistentContainer!
    private let service = MessagePersistenceService()

    override func setUp() async throws {
        try await super.setUp()
        container = PersistenceController(inMemory: true).container
        context = container.viewContext
        // The placeholders are written through the repositories (messages B1); point them here.
        LocalRepositories.useMessagesForTesting(container)
        LocalRepositories.useChatsForTesting(container)
    }

    override func tearDown() async throws {
        LocalRepositories.useMessagesForTesting(nil)
        LocalRepositories.useChatsForTesting(nil)
        context = nil
        container = nil
        try await super.tearDown()
    }

    /// A saved chat: the repository finds it by id in its own context.
    private func makeChat() -> Chat {
        let chat = Chat(context: context)
        chat.id = UUID().uuidString
        chat.unreadCount = 0
        try! context.save()
        return chat
    }

    /// The chat's transcript, read the way an open chat reads it.
    private func visibleMessages(in chat: Chat) -> [TranscriptRow] {
        let window = TranscriptWindow(chatId: chat.id, store: CoreDataMessageStore(container: container), debounce: .zero)
        window.start()
        return window.rows
    }

    func testMediaPlaceholderIsVisibleInTranscript() {
        let chat = makeChat()
        let id = UUID().uuidString

        service.savePlaceholderMessage(
            id: id,
            fromUserId: UUID().uuidString,
            toUserId: UUID().uuidString,
            caption: "hello",
            items: [MessagePersistenceService.UploadPlaceholderItem(mimeType: "image/jpeg")],
            replyTo: nil,
            chatId: chat.id,
            in: context
        )

        let visible = visibleMessages(in: chat)
        XCTAssertEqual(visible.count, 1, "Upload placeholder must be a transcript row")
        XCTAssertEqual(visible.first?.deliveryStatus, .sending)
    }

    /// The row, its thumbnail and its progress are looked up by the row's own id, which the store
    /// keeps lowercased. Mutation: `newPlaceholderId` in capitals, the thumbnail under `id`.
    func testThePictureGoingUpIsFoundByItsRow() throws {
        let chat = makeChat()
        let picture = Data([1, 2, 3])
        let id = PendingUploads.newPlaceholderId()
        for written in [id, UUID().uuidString] {
            service.savePlaceholderMessage(
                id: written, fromUserId: UUID().uuidString, toUserId: UUID().uuidString, caption: "",
                items: [MessagePersistenceService.UploadPlaceholderItem(thumbnail: picture, mimeType: "image/jpeg")],
                replyTo: nil, chatId: chat.id, in: context
            )
        }
        let rows = visibleMessages(in: chat)
        defer { rows.forEach { MediaManager.shared.removeThumbnail(for: $0.id) } }
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.contains { $0.id == id }, "progress and retry are kept under the id given")
        for row in rows {
            XCTAssertEqual(MediaManager.shared.retrieveThumbnail(for: row.id, at: 0), picture)
        }
    }

    func testVoicePlaceholderIsVisibleInTranscript() {
        let chat = makeChat()

        service.saveVoicePlaceholderMessage(
            id: UUID().uuidString,
            fromUserId: UUID().uuidString,
            toUserId: UUID().uuidString,
            duration: 3.5,
            waveform: [0.1, 0.9, 0.4],
            chatId: chat.id,
            in: context
        )

        XCTAssertEqual(visibleMessages(in: chat).count, 1,
                       "Voice upload placeholder must be a transcript row")
    }

    /// The placeholder must parse as media so `MediaMessageView` renders it (with the
    /// upload badge) instead of a raw-text bubble showing the sentinel JSON.
    func testPlaceholderParsesAsMediaWithOneCellPerAttachment() {
        let chat = makeChat()

        service.savePlaceholderMessage(
            id: UUID().uuidString,
            fromUserId: UUID().uuidString,
            toUserId: UUID().uuidString,
            caption: "album",
            items: [
                .init(mimeType: "image/jpeg"),
                .init(mimeType: "video/mp4"),
                .init(mimeType: "image/heic")
            ],
            replyTo: nil,
            chatId: chat.id,
            in: context
        )

        guard let message = visibleMessages(in: chat).first,
              let parsed = parseMediaContent(from: message.legacyBody) else {
            return XCTFail("Placeholder did not parse as media content")
        }
        XCTAssertEqual(parsed.caption, "album")
        XCTAssertEqual(parsed.mediaItems.count, 3, "An album must show one cell per attachment while uploading")
        XCTAssertTrue(parsed.mediaItems.allSatisfy { ($0["_placeholder"] as? Bool) == true })
        // The MIME type drives the video cell, so a video must not render as an empty photo.
        XCTAssertEqual(parsed.mediaItems[1]["mediaType"] as? String, "video/mp4")
    }

    /// Files being sent are one row each, by name and size, as the file bubble will be — not one
    /// empty photo cell captioned with the first name (TODO 10). A name with a tab or quotes
    /// still parses: a body that does not parse is drawn as text.
    /// Mutation: pass a single empty item again — one cell, no names.
    /// Mutation: escape by hand without control characters — the tab breaks the JSON.
    func testAFilePlaceholderHasOneNamedRowPerFile() {
        let chat = makeChat()
        let odd = "notes\tv2 \"final\".txt"

        service.savePlaceholderMessage(
            id: UUID().uuidString,
            fromUserId: UUID().uuidString,
            toUserId: UUID().uuidString,
            caption: "",
            items: [.init(fileName: "report.pdf", fileSize: 2048), .init(fileName: odd, fileSize: nil)],
            replyTo: nil,
            chatId: chat.id,
            in: context
        )

        guard let message = visibleMessages(in: chat).first,
              let parsed = parseMediaContent(from: message.legacyBody) else {
            return XCTFail("File placeholder did not parse as media content")
        }
        XCTAssertEqual(parsed.mediaItems.map { $0["fileName"] as? String }, ["report.pdf", odd])
        XCTAssertEqual(parsed.mediaItems[0]["size"] as? Int, 2048)
        XCTAssertEqual(parsed.caption, "", "the caption is the person's, not a file name")
        XCTAssertTrue(UploadPlaceholderBody.isSentinel(message.legacyBody ?? ""))
    }

    /// A caption containing quotes/backslashes must not break the hand-built sentinel JSON.
    func testPlaceholderCaptionIsEscaped() {
        let chat = makeChat()

        service.savePlaceholderMessage(
            id: UUID().uuidString,
            fromUserId: UUID().uuidString,
            toUserId: UUID().uuidString,
            caption: #"say "hi" \ ok"#,
            items: [MessagePersistenceService.UploadPlaceholderItem()],
            replyTo: nil,
            chatId: chat.id,
            in: context
        )

        let parsed = visibleMessages(in: chat).first.flatMap { parseMediaContent(from: $0.legacyBody) }
        XCTAssertEqual(parsed?.caption, #"say "hi" \ ok"#)
    }

    /// The body the upload writers actually store. Retry rebuilds a text message from any
    /// non-empty `.regular` row; these two must not be one.
    func testUploadPlaceholderIsNotRecoverableAsText() throws {
        let chat = makeChat()
        let from = UUID().uuidString
        let to = UUID().uuidString

        service.savePlaceholderMessage(
            id: UUID().uuidString,
            fromUserId: from,
            toUserId: to,
            caption: "",
            items: [MessagePersistenceService.UploadPlaceholderItem()],
            replyTo: nil,
            chatId: chat.id,
            in: context
        )
        service.saveVoicePlaceholderMessage(
            id: UUID().uuidString,
            fromUserId: from,
            toUserId: to,
            duration: 1.5,
            waveform: [0.2, 0.8],
            chatId: chat.id,
            in: context
        )

        let rows = visibleMessages(in: chat)
        XCTAssertEqual(rows.count, 2)
        for row in rows {
            XCTAssertTrue(UploadPlaceholderBody.isSentinel(row.legacyBody), row.legacyBody)
            // The queue retries the rows the store reads back.
            let stored = try XCTUnwrap(LocalRepositories.messages.message(row.id))
            XCTAssertNil(
                MessageRetryManager.recoverWirePlaintext(for: stored),
                "retry would send this JSON as the message text"
            )
        }
    }
}
