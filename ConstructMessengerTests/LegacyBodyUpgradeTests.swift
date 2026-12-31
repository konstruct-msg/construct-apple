//
//  LegacyBodyUpgradeTests.swift
//  ConstructMessengerTests
//
//  Pre-CTM1 media bodies — JSON with a base64 media key — become the CTM1 body a row written
//  today holds, once, in the store; nothing else changes.
//

import CryptoKit
import XCTest
@testable import Construct_Messenger

final class LegacyBodyUpgradeTests: XCTestCase {

    private let key = Data((0..<32).map { UInt8($0) })
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - Legacy bodies, as the builds before 2026-07-26 wrote them

    private func mediaJSON(hash: String = "a1b2c3", extra: [String: Any] = [:]) -> Data {
        var second: [String: Any] = [
            "mediaId": "m2", "mediaUrl": "https://x/m2", "mediaKey": key.base64EncodedString(),
            "mediaType": "video/mp4", "size": 2048, "hash": "0f0e", "duration": 3.5,
            "width": 480, "height": 640, "presentation": "video_note",
        ]
        second.merge(extra) { $1 }
        let obj: [String: Any] = [
            "type": "media", "caption": "look",
            "media": [
                ["mediaId": "m1", "mediaUrl": "https://x/m1", "mediaKey": key.base64EncodedString(),
                 "mediaType": "image/jpeg", "size": 1024, "hash": hash, "width": 800, "height": 600,
                 "blurhash": "LEHV6n"],
                second,
            ],
        ]
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    private func voiceJSON() -> Data {
        try! JSONEncoder().encode(VoiceMessageContent(
            type: "voice", mediaId: "v1", mediaUrl: "https://x/v1", mediaKey: key, mediaType: "audio/m4a",
            size: 4096, duration: 2.2504, waveform: [0, 0.5, 1, 0.123], hash: "abcd"
        ))
    }

    private func fileJSON() -> Data {
        try! JSONEncoder().encode(FileMessageContent(type: "file", caption: "doc", files: [
            .init(mediaId: "f1", mediaUrl: "https://x/f1", mediaKey: key, mediaType: "application/pdf",
                  size: 9000, hash: "beef", filename: "a.pdf"),
        ]))
    }

    private func display(_ body: Data) -> String { LocalMessagePayload.decode(body).displayString }

    // MARK: - One body

    func testMediaJSONBecomesAnAlbumThatShowsTheSame() throws {
        let legacy = mediaJSON()
        let body = try XCTUnwrap(LegacyBodyUpgrade.converted(legacy))
        guard case .mediaAlbum = LocalMessagePayload.decode(body) else { return XCTFail("not a CTM1 album") }
        XCTAssertFalse(body.range(of: Data(key.base64EncodedString().utf8)) != nil, "the key is stored as bytes")
        let shown = try XCTUnwrap(parseMediaContent(from: display(body)))
        XCTAssertEqual(shown.caption, "look")
        XCTAssertEqual(shown.mediaItems.count, 2)
        XCTAssertEqual((shown.mediaItems[0]["mediaKey"] as? String).flatMap { Data(base64Encoded: $0) }, key)
        XCTAssertEqual(shown.mediaItems[0]["blurhash"] as? String, "LEHV6n")
        XCTAssertEqual(MediaPresentation.of(shown.mediaItems[1]), .videoNote)
        XCTAssertEqual(shown.mediaItems[1]["duration"] as? Double, 3.5)
    }

    func testVoiceJSONBecomesMessageContentThatShowsTheSame() throws {
        let body = try XCTUnwrap(LegacyBodyUpgrade.converted(voiceJSON()))
        guard case .messageContent = LocalMessagePayload.decode(body) else { return XCTFail("not CTM1 content") }
        let shown = try XCTUnwrap(parseVoiceContent(from: display(body)))
        XCTAssertEqual(shown.mediaKey, key)
        XCTAssertEqual(shown.mediaId, "v1")
        XCTAssertEqual(shown.duration, 2.25, accuracy: 0.001)
    }

    func testFileJSONBecomesAFileAlbumThatShowsTheSame() throws {
        let body = try XCTUnwrap(LegacyBodyUpgrade.converted(fileJSON()))
        let shown = try XCTUnwrap(MessageBubbleContentParsing.parseFileMessage(display(body)))
        XCTAssertEqual(shown.caption, "doc")
        XCTAssertEqual(shown.files.first?.mediaKey, key)
        XCTAssertEqual(shown.files.first?.filename, "a.pdf")
    }

    func testWhatHoldsNoMediaKeyIsLeftAlone() {
        XCTAssertNil(LegacyBodyUpgrade.converted(Data("{not json, just someone's text".utf8)))
        XCTAssertNil(LegacyBodyUpgrade.converted(Data("hello".utf8)))
        XCTAssertNil(LegacyBodyUpgrade.converted(LocalMessagePayload.encodeText("hello")))
        let placeholder = MessagePersistenceService.placeholderBody(caption: "", items: [])
        XCTAssertNil(LegacyBodyUpgrade.converted(Data(placeholder.utf8)))
        XCTAssertNil(LegacyBodyUpgrade.converted(Data(#"{"type":"voice","mediaId":"","mediaUrl":"","mediaKey":"","mediaType":"audio/m4a","size":0,"duration":1,"waveform":[],"hash":"","_uploading":true}"#.utf8)))
    }

    func testABodyThatWouldShowDifferentlyIsNotConverted() {
        // Not hex: the proto keeps the hash as bytes, so it would be lost.
        XCTAssertNil(LegacyBodyUpgrade.converted(mediaJSON(hash: "not-hex")))
        // An item with no key: nothing to carry, and a row like it is not one to guess about.
        XCTAssertNil(LegacyBodyUpgrade.converted(mediaJSON(extra: ["mediaKey": ""])))
    }

    // MARK: - The store

    func testThePassConvertsTheStoreOnceAndTouchesNothingElse() throws {
        let session = LocalStoreSession.inMemoryForTesting()
        let store = LocalRepositories.Backing.localStore(session)
        try store.contacts.insert(ContactRecord(
            id: "peer", username: "peer", displayName: "Peer", localAlias: nil, avatar: nil,
            knownIdentityKey: nil, accountAddress: nil, isContact: true, isBlocked: false,
            isSharingWithMe: false, amISharingWith: false, sharedWithMeAt: nil, addedAt: t0,
            ktStatus: .verified, securityNotice: .none, profileEditedAtMs: 0, pendingAvatarRef: nil,
            pendingAvatarSince: nil
        ))
        try store.chats.insert(ChatRecord(id: "chat", peerId: "peer", lastMessageText: nil, lastMessageTime: nil, isPinned: false, unreadCount: 0))
        func row(_ i: Int, _ body: Data) -> MessageRecord {
            MessageRecord(
                id: String(format: "00000000-0000-0000-0000-%012d", i), chatId: "chat", fromUserId: "peer",
                toUserId: "me", isSentByMe: false, timestamp: t0.addingTimeInterval(Double(i)),
                orderKey: String(format: "k%08d", i), body: body, contentType: .regular,
                deliveryStatus: .delivered, retryCount: 0, suiteId: 4, isEdited: false, editedAt: nil,
                replyToMessageId: nil, replyQuote: nil, transcript: nil, transcriptLanguage: nil,
                transcriptGeneratedAt: nil
            )
        }
        // Past one page, so the last rows are read on the second.
        let texts = (0..<LegacyBodyUpgrade.page).map { row($0, LocalMessagePayload.encodeText("t\($0)")) }
        let n = LegacyBodyUpgrade.page
        let legacyText = row(n, Data("plain old text".utf8))
        let kept = row(n + 1, mediaJSON(hash: "not-hex"))
        let media = row(n + 2, mediaJSON())
        let voice = row(n + 3, voiceJSON())
        let placeholder = row(n + 4, Data(MessagePersistenceService.placeholderBody(caption: "", items: []).utf8))
        try store.messages.insert((texts + [legacyText, kept, media, voice, placeholder]).map { ($0, nil) })

        let counts = try XCTUnwrap(LegacyBodyUpgrade.runIfDue(messages: store.messages, keyValue: store.keyValue))
        XCTAssertEqual(counts, .init(converted: 2, kept: 1))

        for converted in [media, voice] {
            let after = try XCTUnwrap(store.messages.message(converted.id))
            XCTAssertEqual(after.body, LegacyBodyUpgrade.converted(converted.body))
            XCTAssertFalse(after.isEdited, "a conversion is not an edit")
        }
        XCTAssertEqual(try store.messages.message(legacyText.id)?.body, legacyText.body)
        XCTAssertEqual(try store.messages.message(kept.id)?.body, kept.body)
        XCTAssertEqual(try store.messages.message(placeholder.id)?.body, placeholder.body)
        XCTAssertEqual(try store.messages.message(texts[7].id)?.body, texts[7].body)

        XCTAssertNotNil(try store.keyValue.get(LegacyBodyUpgrade.doneKey))
        try store.messages.setBody(media.id, body: media.body, searchText: nil)
        XCTAssertNil(try LegacyBodyUpgrade.runIfDue(messages: store.messages, keyValue: store.keyValue))
        XCTAssertEqual(try store.messages.message(media.id)?.body, media.body, "once only")
    }

    // MARK: - Our bare text, for a chat that is handed over

    func testBareTextBecomesCTM1AndNothingElseDoes() {
        XCTAssertEqual(LegacyBodyUpgrade.convertedText(Data("привет {".utf8)), LocalMessagePayload.encodeText("привет {"))
        XCTAssertNil(LegacyBodyUpgrade.convertedText(Data()), "a message never read is not an empty one")
        XCTAssertNil(LegacyBodyUpgrade.convertedText(LocalMessagePayload.encodeText("hello")))
        XCTAssertNil(LegacyBodyUpgrade.convertedText(mediaJSON()))
        XCTAssertNil(LegacyBodyUpgrade.convertedText(Data(#"{"type":"call"}"#.utf8)))
    }

    func testALegacyControlAndAnUnknownCTM1BodyAreNotText() {
        XCTAssertNil(LegacyBodyUpgrade.convertedText(Data("__session_ping:old".utf8)))
        XCTAssertNil(LegacyBodyUpgrade.convertedText(SessionControlCodec.encodePayload(op: .ping, nonce: "")))
        let futureKind = LocalMessagePayload.magic + Data([5]) + Data("future body".utf8)
        XCTAssertNil(LegacyBodyUpgrade.convertedText(futureKind))
    }

    private let myAccount = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
    private let theirAccount = "11111111-2222-4333-8444-555555555555"

    private func openChat(_ store: LocalRepositories.Backing, with peer: String) throws -> String {
        try store.contacts.insert(.new(id: peer, isContact: true, addedAt: nil))
        return try store.chats.openChat(withPeer: peer, now: t0).chat.id
    }

    private func textRow(_ id: String, in chat: String, body: Data, type: MessageContentType = .regular) -> MessageRecord {
        MessageRecord(
            id: id, chatId: chat, fromUserId: myAccount, toUserId: theirAccount, isSentByMe: true,
            timestamp: t0, orderKey: "same-order-key", body: body, contentType: type,
            deliveryStatus: .queued, retryCount: 1, suiteId: 4, isEdited: true, editedAt: t0.addingTimeInterval(60),
            replyToMessageId: "quoted", replyQuote: "a quote", transcript: nil, transcriptLanguage: nil,
            transcriptGeneratedAt: nil
        )
    }

    func testEveryChatsOldTextReachesHistoryWithoutChangingItsRow() async throws {
        let store = LocalRepositories.Backing.localStore(LocalStoreSession.inMemoryForTesting())
        let chat = try openChat(store, with: theirAccount)
        let otherChat = try openChat(store, with: "22222222-2222-4222-8222-222222222222")
        let count = LegacyBodyUpgrade.page + 1
        let texts = (0..<count).map { index in
            textRow(String(format: "text%04d", index), in: chat, body: Data("ordinary \(index)".utf8))
        }
        var reply = textRow("other", in: otherChat, body: Data("сегодня в гавани".utf8))
        reply.deliveryStatus = .delivered
        let untouched = [
            textRow("typed", in: chat, body: LocalMessagePayload.encodeText("already typed")),
            textRow("unreadable", in: chat, body: Data()),
            textRow("placeholder", in: chat, body: Data(MessagePersistenceService.placeholderBody(caption: "photo", items: []).utf8)),
            textRow("album", in: chat, body: mediaJSON()),
            textRow("call", in: chat, body: Data("Missed call".utf8), type: .call),
        ]
        try store.messages.insert((texts + [reply] + untouched).map { ($0, nil) })

        let converted = try await LegacyBodyUpgrade.convertTexts(chats: store.chats, messages: store.messages)
        XCTAssertEqual(converted, count + 1)
        XCTAssertEqual(try store.messages.messages(inChat: chat, before: nil, limit: 500)
            .filter { $0.id.hasPrefix("text") }.map(\.payload), (0..<count).map { .text("ordinary \($0)") })

        var expected = reply
        expected.body = LocalMessagePayload.encodeText("сегодня в гавани")
        let saved = try XCTUnwrap(store.messages.message(reply.id))
        XCTAssertEqual(saved, expected, "the migration replaces the body but preserves the row")
        XCTAssertEqual(try store.messages.search("гавани", limit: 5).map(\.messageId), [reply.id])
        guard case .record = historyExportMessage(message: saved.local, ownAccountId: myAccount, chatPeerId: theirAccount) else {
            return XCTFail("The Rust history projection skipped the migrated text")
        }
        for row in untouched {
            XCTAssertEqual(try store.messages.message(row.id), row)
        }
    }

    func testTheTextPassContinuesFromAPartlyMigratedStoreAndReadsAnOlderWritersEdit() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("construct.db")
        let key = SymmetricKey(size: .bits256)
        func open() throws -> LocalRepositories.Backing {
            .localStore(try LocalStoreSession.open(at: url, key: key).get())
        }

        do {
            let store = try open()
            let chat = try openChat(store, with: theirAccount)
            try store.messages.insert(textRow("first", in: chat, body: Data("first".utf8)), searchText: "first")
            try store.messages.insert(textRow("second", in: chat, body: Data("second".utf8)), searchText: "second")
            // A pass cut short after committing its first row.
            try store.messages.setBody("first", body: LocalMessagePayload.encodeText("first"), searchText: "first")
        }
        do {
            let store = try open()
            let remaining = try await LegacyBodyUpgrade.convertTexts(chats: store.chats, messages: store.messages)
            XCTAssertEqual(remaining, 1)
            XCTAssertEqual(try store.messages.message("second")?.payload, .text("second"))
            let repeatCount = try await LegacyBodyUpgrade.convertTexts(chats: store.chats, messages: store.messages)
            XCTAssertEqual(repeatCount, 0)
            // After a downgrade the old writer can edit a converted row back to legacy UTF-8.
            try store.messages.edit("first", body: Data("corrected".utf8), searchText: "corrected", editedAt: t0)
        }
        let store = try open()
        let afterDowngrade = try await LegacyBodyUpgrade.convertTexts(chats: store.chats, messages: store.messages)
        XCTAssertEqual(afterDowngrade, 1)
        XCTAssertEqual(try store.messages.message("first")?.payload, .text("corrected"))
        XCTAssertEqual(try store.messages.message("first")?.editedAt, t0)
        XCTAssertEqual(try store.messages.search("corrected", limit: 5).map(\.messageId), ["first"])
        XCTAssertTrue(try store.messages.search("first", limit: 5).isEmpty)
    }

    @MainActor
    func testTheTextPassKeepsAnEditThatArrivedAfterReadingThePage() throws {
        let store = LocalRepositories.Backing.localStore(LocalStoreSession.inMemoryForTesting())
        let chat = try openChat(store, with: theirAccount)
        let stale = textRow("edited", in: chat, body: Data("before".utf8))
        try store.messages.insert(stale, searchText: "before")
        let converted = try XCTUnwrap(LegacyBodyUpgrade.convertedText(stale.body))

        try store.messages.edit(stale.id, body: LocalMessagePayload.encodeText("afterwards"),
                                searchText: "afterwards", editedAt: t0)

        XCTAssertFalse(try LegacyBodyUpgrade.replaceLegacyText(stale, with: converted, in: store.messages))
        XCTAssertEqual(try store.messages.message(stale.id)?.payload, .text("afterwards"))
        XCTAssertEqual(try store.messages.search("afterwards", limit: 5).map(\.messageId), [stale.id])
    }

    /// Every page of the chat, and only what was said with the past account.
    func testOnlyThePastOfTheChatIsConverted() throws {
        let store = LocalRepositories.Backing.localStore(LocalStoreSession.inMemoryForTesting())
        _ = try store.contacts.insert(.new(id: "old", isContact: true, addedAt: nil))
        _ = try store.contacts.insert(.new(id: "new", isContact: true, addedAt: nil))
        try store.chats.insert(ChatRecord(id: "chat", peerId: "old", lastMessageText: nil, lastMessageTime: nil, isPinned: false, unreadCount: 0))
        func say(_ i: Int, to peer: String) -> MessageRecord {
            MessageRecord(
                id: "m\(i)", chatId: "chat", fromUserId: "me", toUserId: peer, isSentByMe: true,
                timestamp: t0.addingTimeInterval(Double(i)), orderKey: String(format: "k%08d", i),
                body: Data("t\(i)".utf8), contentType: .regular, deliveryStatus: .delivered, retryCount: 0,
                suiteId: 4, isEdited: false, editedAt: nil, replyToMessageId: nil, replyQuote: nil,
                transcript: nil, transcriptLanguage: nil, transcriptGeneratedAt: nil
            )
        }
        let count = LegacyBodyUpgrade.page + 1
        try store.messages.insert((0..<count).map { (say($0, to: "old"), nil) })
        XCTAssertTrue(try store.chats.continueChat("chat", with: "new", at: t0))
        try store.messages.insert([(say(count, to: "new"), nil)])

        XCTAssertEqual(try LegacyBodyUpgrade.convertPastTexts(inChat: "chat", messages: store.messages), count)
        XCTAssertEqual(try store.messages.message("m0")?.body, LocalMessagePayload.encodeText("t0"))
        XCTAssertEqual(try store.messages.message("m\(count)")?.body, Data("t\(count)".utf8))
        XCTAssertEqual(try LegacyBodyUpgrade.convertPastTexts(inChat: "chat", messages: store.messages), 0)
    }
}
