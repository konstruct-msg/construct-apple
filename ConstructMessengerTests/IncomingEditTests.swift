//
//  IncomingEditTests.swift
//  ConstructMessengerTests
//
//  A message edited on one of our devices is edited on the others. Until 2026-11-29 the Mac sent
//  the edit to the person only, and an iPhone that got a copy from a sibling dropped it ("edit in
//  sync payload, ignoring"): the owner edited on Desktop and the iPhone kept the old text.
//

import XCTest
import SwiftProtobuf
@testable import Construct_Messenger

final class IncomingEditTests: XCTestCase {

    private let me = "11111111-1111-1111-1111-111111111111"
    private let peer = "22222222-2222-2222-2222-222222222222"

    private func row(from author: String, body: Data) -> MessageRecord {
        MessageRecord(
            id: UUID().uuidString.lowercased(), chatId: "c", fromUserId: author,
            toUserId: author == me ? peer : me, isSentByMe: author == me, timestamp: Date(), orderKey: "k",
            body: body, contentType: .regular, deliveryStatus: .sent, retryCount: 0, suiteId: 4,
            isEdited: false, editedAt: nil, replyToMessageId: nil, replyQuote: nil, transcript: nil,
            transcriptLanguage: nil, transcriptGeneratedAt: nil
        )
    }

    // MARK: - The rule

    /// The copy from our other device names our own message: it is applied.
    func testAnEditFromOurOtherDeviceChangesOurMessage() throws {
        let ours = row(from: me, body: LocalMessagePayload.encodeText("before"))
        let body = try XCTUnwrap(IncomingEdit.editedBody(of: ours, by: me, newText: "after"))
        XCTAssertEqual(LocalMessagePayload.decode(body).plainText, "after")
    }

    /// Neither carrier reaches someone else's message: our device cannot rewrite what the person
    /// sent, and the person cannot rewrite what we sent.
    func testAnEditOfAnotherAuthorsMessageIsRefused() {
        let theirs = row(from: peer, body: LocalMessagePayload.encodeText("theirs"))
        XCTAssertNil(IncomingEdit.editedBody(of: theirs, by: me, newText: "rewritten"))
        let ours = row(from: me, body: LocalMessagePayload.encodeText("ours"))
        XCTAssertNil(IncomingEdit.editedBody(of: ours, by: peer, newText: "rewritten"))
        XCTAssertNotNil(IncomingEdit.editedBody(of: theirs, by: peer, newText: "fixed a typo"))
    }

    func testAnEditOfAMessageNotHereIsRefused() {
        XCTAssertNil(IncomingEdit.editedBody(of: nil, by: me, newText: "after"))
    }

    /// A new caption keeps the photo; an empty text leaves the message as it was.
    func testACaptionEditKeepsTheAlbum() throws {
        var item = Shared_Proto_Messaging_V1_MediaMessage()
        item.mediaID = UUID().uuidString
        item.mimeType = "image/jpeg"
        item.encryptionKey = Data(repeating: 0x07, count: 32)
        var album = Shared_Proto_Messaging_V1_MediaAlbumMessage()
        album.items = [item]
        album.caption = "old caption"
        let stored = LocalMessagePayload.encodeMediaAlbum(album)
        let photo = row(from: me, body: stored)

        let body = try XCTUnwrap(IncomingEdit.editedBody(of: photo, by: me, newText: "new caption"))
        guard case .mediaAlbum(let bytes) = LocalMessagePayload.decode(body) else {
            return XCTFail("the edit turned the photo into text")
        }
        let edited = try Shared_Proto_Messaging_V1_MediaAlbumMessage(serializedBytes: bytes)
        XCTAssertEqual(edited.caption, "new caption")
        XCTAssertEqual(edited.items.map(\.mediaID), [item.mediaID])

        XCTAssertEqual(IncomingEdit.editedBody(of: photo, by: me, newText: ""), stored)
    }

    // MARK: - Both halves are wired

    private var sourceRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ConstructMessenger/Services/Messaging")
    }

    /// The text from `start` to the first `end` after it.
    private func section(of file: String, from start: String, to end: String) throws -> Substring {
        let text = try String(contentsOf: sourceRoot.appendingPathComponent(file), encoding: .utf8)
        let from = try XCTUnwrap(text.range(of: start), "\(start) is gone from \(file)")
        let rest = text[from.upperBound...]
        return rest[..<(rest.range(of: end)?.lowerBound ?? rest.endIndex)]
    }

    /// Mutation: drop the mirror from `editMessage` — this reddens, and the Mac edits for the
    /// person alone again.
    func testAnEditIsSentToOurOtherDevices() throws {
        let body = try section(of: "ChatSendCoordinator.swift", from: "func editMessage(", to: "\n    func ")
        XCTAssertTrue(body.contains("MultiDeviceSendCoordinator.shared.mirrorOutgoing("),
                      "editMessage must mirror the edit, as sendReaction does")
        XCTAssertTrue(body.contains("wirePlaintext: editPayload"), "the mirror must carry the edit itself")
    }

    /// Mutation: put back "edit in sync payload, ignoring" — this reddens.
    func testAnEditFromOurOtherDeviceIsApplied() throws {
        let branch = try section(of: "MessageRouter+SenderSync.swift", from: "case .edit", to: "case .")
        XCTAssertTrue(branch.contains("IncomingEdit.apply("), "a sibling's edit must be applied, not dropped")
        XCTAssertTrue(branch.contains("author: envelope.account"), "a sibling's edit is ours: it may edit only what we sent")
    }

    func testAnEditFromThePersonGoesThroughTheSameRule() throws {
        let branch = try section(of: "MessageRouter+Opened.swift", from: "case .edit(let targetMessageID", to: "case .")
        XCTAssertTrue(branch.contains("IncomingEdit.apply("))
        XCTAssertTrue(branch.contains("author: envelope.account"), "a peer may edit only what it sent us")
    }
}
