import CryptoKit
import SwiftProtobuf
import XCTest
@testable import Construct_Messenger

@MainActor
final class DurablePhotoUploadsTests: XCTestCase {
    private var directory: URL!
    private var db: URL { directory.appendingPathComponent("construct.db") }
    private let key = SymmetricKey(size: .bits256)
    private let id = "a46a3404-91d3-4f14-bb11-301bdd32227a"

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func open() throws -> LocalStoreSession {
        try LocalStoreSession.open(at: db, key: key).get()
    }

    private func stage() throws -> (chatId: String, album: Shared_Proto_Messaging_V1_MediaAlbumMessage) {
        let session = try open()
        let contacts = LocalStoreContactStore(session: session)
        try contacts.insert(ContactRecord.new(id: "peer", isContact: true, addedAt: nil))
        let chat = try LocalStoreChatStore(session: session).openChat(withPeer: "peer").chat
        let row = MessagePersistenceService.uploadPlaceholder(
            id: id, fromUserId: "me", toUserId: "peer", caption: "Restart photo",
            items: [.init(thumbnail: nil, mimeType: "image/jpeg")], replyTo: nil,
            replyToContentOverride: nil, chatId: chat.id
        )
        var quoted = Shared_Proto_Messaging_V1_QuotedMessage()
        quoted.messageID = "quoted-message"
        let photo = MediaManager.PreparedPhoto(
            bytes: Data([0, 0x80, 0xff]), mimeType: "image/jpeg", width: 2048, height: 1536,
            thumbnail: nil, blurhash: "small-preview"
        )
        let album = MediaWireCodec.albumContent(
            mediaList: [photo.descriptor()], caption: "Restart photo", quoted: quoted
        ).mediaAlbum
        XCTAssertTrue(try session.store.stagePhotoUpload(
            placeholder: row.local, photo: photo.bytes, albumTemplate: album.serializedData()
        ))
        return (chat.id, album)
    }

    private var blob: URL {
        URL(fileURLWithPath: db.path + ".photo-outbox").appendingPathComponent(id)
    }

    /// Checks the Swift handoff and ordinary wire recovery across two opens. The upload key,
    /// digest, media reference and quote reach the same row; the preview template itself never
    /// becomes a wire message and the ciphertext stays until delivery.
    func testAnAcknowledgedPhotoIsRetryableAsTheSameWireMessageButNotAsAnUpload() throws {
        let (chatId, template) = try stage()
        do {
            let session = try open()
            let messages = LocalStoreMessageStore(session: session)
            XCTAssertEqual(try session.store.pendingPhotoIds(), [id])
            XCTAssertTrue(try messages.ownMessages(in: .sending, limit: 20).isEmpty)
            XCTAssertTrue(try messages.pendingSends(inChat: nil, retryCeiling: 3, limit: 20).isEmpty)
            let job = try XCTUnwrap(session.store.loadPhotoUpload(id: id))
            let album = try DurablePhotoUploads.albumTemplate(job.albumTemplate)
            XCTAssertEqual(album, template)
            let content = try DurablePhotoUploads.acknowledgedContent(
                album, job: job, mediaId: "server-photo", url: "https://example.test/media/server-photo"
            )
            XCTAssertTrue(try messages.completePhotoUpload(id, content: content))
            XCTAssertEqual(content.mediaAlbum.items[0].encryptionKey, job.key)
            XCTAssertEqual(content.mediaAlbum.items[0].fileHash, job.sha256)
            XCTAssertEqual(content.mediaAlbum.items[0].fileSize, UInt64(job.ciphertext.count))
        }
        let session = try open()
        let messages = LocalStoreMessageStore(session: session)
        XCTAssertTrue(try session.store.pendingPhotoIds().isEmpty)
        XCTAssertNil(try session.store.loadPhotoUpload(id: id))
        XCTAssertEqual(try messages.messages(inChat: chatId, before: nil, limit: 20).map(\.id), [id])
        let pending = try messages.pendingSends(inChat: chatId, retryCeiling: 3, limit: 20)
        XCTAssertEqual(pending.map(\.id), [id])
        let row = try XCTUnwrap(pending.first)
        let wire = try XCTUnwrap(MessageRetryManager.recoverWirePlaintext(for: row))
        let album = try Shared_Proto_Messaging_V1_MessageContent(serializedBytes: wire).mediaAlbum
        XCTAssertEqual(album.caption, template.caption)
        XCTAssertEqual(album.quoted, template.quoted)
        XCTAssertEqual(album.items.first?.dimensions, template.items.first?.dimensions)
        XCTAssertEqual(album.items.first?.mediaID, "server-photo")
        XCTAssertEqual(album.items.first?.fileURL, "https://example.test/media/server-photo")
        XCTAssertTrue(FileManager.default.fileExists(atPath: blob.path))
        XCTAssertTrue(try messages.setDeliveryStatus(id, .delivered))
        XCTAssertFalse(FileManager.default.fileExists(atPath: blob.path))
    }

    func testDeletingAnUploadThroughTheRepositoryDiscardsItsCiphertextAndRejectsLateAck() throws {
        _ = try stage()
        let session = try open()
        let messages = LocalStoreMessageStore(session: session)
        let job = try XCTUnwrap(session.store.loadPhotoUpload(id: id))
        let content = try DurablePhotoUploads.acknowledgedContent(
            DurablePhotoUploads.albumTemplate(job.albumTemplate), job: job, mediaId: "late", url: ""
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: blob.path))
        try messages.delete([id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: blob.path))
        XCTAssertFalse(try messages.completePhotoUpload(id, content: content))
        XCTAssertNil(try messages.message(id))
        XCTAssertTrue(try open().store.pendingPhotoIds().isEmpty)
    }
}
