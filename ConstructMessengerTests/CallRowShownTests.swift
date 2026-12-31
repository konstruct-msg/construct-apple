//
//  CallRowShownTests.swift
//  ConstructMessengerTests
//
//  A call written into a conversation is shown in it. Until 2026-11-30 none was: the chat list
//  said "Missed call", the contact's card listed the call, and the conversation showed nothing
//  (owner, 2026-11-30; reproduced on the stand). The row was written and the transcript held it;
//  `CallTranscriptRowView` read its call in a `.task` on a `Group` that is empty until the call is
//  read — and SwiftUI runs no task of an empty group, so the call was never read.
//

import SwiftUI
import UIKit
import XCTest
@testable import Construct_Messenger

@MainActor
final class CallRowShownTests: XCTestCase {
    private let peer = "c0110000-0000-4000-8000-0000000000bb"
    private let me = "c0110000-0000-4000-8000-0000000000aa"
    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        try await super.tearDown()
    }

    private func call(_ id: String, at: Date = Date()) -> CallRecord {
        CallRecord(id: id, peerUserId: peer, peerName: "kim", direction: .incoming, status: .missed,
                   startedAt: at, endedAt: at, durationSeconds: 0)
    }

    /// The row, put on screen, reads its call. Mutation: drop the view the row shows before the
    /// call is read — the read never happens and this reddens.
    func testACallRowOnScreenReadsItsCall() async throws {
        let call = call("A342DB34-0000-4000-8000-000000000002")
        let messageId = CallTranscript.messageId(callId: call.id)
        let row = TranscriptRow(
            CallTranscript.row(for: call, chatId: "c", ownUserId: me), revision: 0
        )
        var asked: [String] = []
        let view = CallTranscriptRowView(message: row, read: { id in asked.append(id); return call })

        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "the test host has a window scene"
        )
        let window = UIWindow(windowScene: scene)
        // Inside a stack in a scroll view, as the transcript holds it: a root view's task runs even
        // when its content is empty, and a test that hosts the row alone cannot fail.
        window.rootViewController = UIHostingController(rootView: ScrollView {
            VStack {
                Text(verbatim: "a message before the call")
                view
            }
        })
        window.makeKeyAndVisible()
        self.window = window
        window.rootViewController?.view.layoutIfNeeded()

        for _ in 0..<50 where asked.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(asked, [messageId], "the call row never read its call, so it shows nothing")
    }

    /// The transcript holds the call row next to the messages, on the store the app runs on.
    func testAMissedCallAfterTheMessagesIsInTheWindow() throws {
        let session = LocalStoreSession.inMemoryForTesting()
        let messages = LocalStoreMessageStore(session: session)
        let chats = LocalStoreChatStore(session: session)
        try LocalStoreContactStore(session: session).insert(.new(id: peer, isContact: true, addedAt: nil))
        let chatId = try chats.openChat(withPeer: peer).chat.id
        let now = Date()
        for (i, text) in ["one", "two", "three"].enumerated() {
            let at = now.addingTimeInterval(-3_000 + Double(i))
            let key = try XCTUnwrap(ServerMessageOrder.key(serverTimestampMilliseconds: Int64(at.timeIntervalSince1970 * 1000), sequence: 0))
            _ = try messages.insert(MessageRecord(
                id: UUID().uuidString.lowercased(), chatId: chatId, fromUserId: peer, toUserId: me, isSentByMe: false,
                timestamp: at, orderKey: key, body: LocalMessagePayload.encodeText(text), contentType: .regular,
                deliveryStatus: .delivered, retryCount: 0, suiteId: 4, isEdited: false, editedAt: nil,
                replyToMessageId: nil, replyQuote: nil, transcript: nil, transcriptLanguage: nil, transcriptGeneratedAt: nil
            ), searchText: text)
        }
        let call = call("FDF1DC01-0000-4000-8000-000000000001", at: now)
        XCTAssertTrue(try CallTranscript.write(call, announce: true, ownUserId: me, chatId: chatId, messages: messages, chats: chats))

        let window = TranscriptWindow(chatId: chatId, store: messages, debounce: .zero)
        window.start()
        XCTAssertEqual(window.entries.last?.id, CallTranscript.messageId(callId: call.id))
    }
}
