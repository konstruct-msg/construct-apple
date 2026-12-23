//
//  TranscriptAroundAMessageTests.swift
//  ConstructMessengerTests
//
//  An open chat taken to an old message, and what is new in it (todo 454): the window around the
//  message, its way back to the tail, the "new messages" line and the count below the reader. Over
//  `construct.db`, where the counting is the core's.
//

import XCTest
@testable import Construct_Messenger

@MainActor
final class TranscriptAroundAMessageTests: XCTestCase {

    private var session: LocalStoreSession!
    private var store: LocalStoreMessageStore!
    private var chats: LocalStoreChatStore!
    private var chatId = ""

    override func setUp() async throws {
        session = .inMemoryForTesting()
        LocalRepositories.useLocalStoreForTesting(session)
        store = LocalStoreMessageStore(session: session)
        chats = LocalStoreChatStore(session: session)
        try LocalStoreContactStore(session: session).insert(.new(id: "peer", isContact: true, addedAt: nil))
        chatId = try chats.openChat(withPeer: "peer").chat.id
    }

    override func tearDown() async throws {
        LocalRepositories.useLocalStoreForTesting(nil)
        MessageDisplayCache.shared.evictAll()
        session = nil
        store = nil
        chats = nil
    }

    /// The server's own form: a waiting send sorts below every one of them, and below nothing made up.
    private static func serverKey(_ n: Int) -> String {
        ServerMessageOrder.key(serverTimestampMilliseconds: Int64(n) * 1000, sequence: UInt64(n)) ?? ""
    }

    private func id(_ n: Int) -> String { String(format: "m%05d", n) }
    private func ids(_ range: ClosedRange<Int>) -> [String] { range.map(id) }

    private func add(_ range: ClosedRange<Int>, mine: Bool = false, orderKey: String? = nil) throws {
        _ = try store.insert(range.map { n in
            (MessageRecord(
                id: id(n), chatId: chatId, fromUserId: mine ? "me" : "peer", toUserId: mine ? "peer" : "me",
                isSentByMe: mine, timestamp: Date(timeIntervalSince1970: TimeInterval(n)),
                orderKey: orderKey ?? Self.serverKey(n),
                body: LocalMessagePayload.encodeText("message \(n)"), contentType: .regular,
                deliveryStatus: .delivered, retryCount: 0, suiteId: 4, isEdited: false, editedAt: nil,
                replyToMessageId: nil, replyQuote: nil, transcript: nil, transcriptLanguage: nil,
                transcriptGeneratedAt: nil
            ), "message \(n)")
        })
    }

    private func open(unread: Int = 0, at focus: String? = nil) throws -> TranscriptWindow {
        try chats.setUnread(chatId, unread)
        let window = TranscriptWindow(chatId: chatId, store: store, debounce: .zero)
        window.start(unreadFrom: try chats.firstUnread(chatId), at: focus)
        return window
    }

    private func shown(_ window: TranscriptWindow) -> [String] { window.entries.map(\.id) }

    private func eventually(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), "not reached in 2 s", file: file, line: line)
    }

    // MARK: - The window

    /// A message far back gets a window of its own, with what was said around it.
    func testAnOldMessageIsShownAmongItsNeighbours() throws {
        try add(1...1000)
        let window = try open()
        XCTAssertEqual(shown(window), ids(971...1000))
        XCTAssertTrue(window.show(id(300)))
        XCTAssertEqual(shown(window), ids(285...329))
        XCTAssertTrue(window.hasNewer)
        XCTAssertTrue(window.hasMore)
    }

    /// One not far back is joined to the tail: the chat goes on being followed.
    func testAMessageNearTheTailKeepsTheTail() throws {
        try add(1...1000)
        let window = try open()
        window.show(id(950))
        XCTAssertEqual(shown(window), ids(935...1000))
        XCTAssertFalse(window.hasNewer)
    }

    /// Pages down from there reach the newest message and stop being a window of their own.
    /// Mutation: keep `newest` when a read reached the end — `hasNewer` stays.
    func testItGrowsBothWaysAndArrivesAtTheTail() throws {
        try add(1...340)
        let window = try open()
        window.show(id(100))
        XCTAssertEqual(shown(window), ids(85...129))
        window.loadMore()
        XCTAssertEqual(shown(window), ids(65...129))
        window.loadNewer()
        XCTAssertEqual(shown(window), ids(65...149))
        for _ in 0..<20 where window.hasNewer { window.loadNewer() }
        XCTAssertFalse(window.hasNewer)
        XCTAssertEqual(shown(window), ids(65...340))
    }

    /// A write to a row inside it is read again without the rows after it. Mutation: re-read to the
    /// end of the chat — six hundred rows join.
    func testAWriteInsideItDoesNotPullTheTailIn() async throws {
        try add(1...1000)
        let window = try open()
        window.show(id(300))
        try store.setBody(id(300), body: LocalMessagePayload.encodeText("read late"), searchText: nil)
        await eventually { window.entry(id(300))?.row.revision == 1 }
        XCTAssertEqual(shown(window), ids(285...329))
        try store.delete([id(329)])
        await eventually { window.entries.count == 44 }
        XCTAssertEqual(shown(window), ids(285...328))
        XCTAssertTrue(window.hasNewer)
    }

    func testTheWayBackIsTheNewestPage() throws {
        try add(1...1000)
        let window = try open()
        window.show(id(300))
        window.returnToNewest()
        XCTAssertEqual(shown(window), ids(971...1000))
        XCTAssertFalse(window.hasNewer)
    }

    /// A deleted message, or one of another chat, is no place to go: the transcript stays.
    func testAMessageThatIsNotThereMovesNothing() throws {
        try add(1...100)
        let window = try open()
        XCTAssertFalse(window.show("nobody"))
        XCTAssertEqual(shown(window), ids(71...100))
        let other = TranscriptWindow(chatId: "another", store: store, debounce: .zero)
        other.start()
        XCTAssertFalse(other.show(id(5)))
    }

    // MARK: - New messages

    /// The chat opens with the first unread message in it, however many there are.
    func testItOpensAtTheFirstUnread() throws {
        try add(1...1000)
        var window = try open(unread: 5)
        XCTAssertEqual(window.unreadLine, id(996))
        XCTAssertEqual(shown(window), ids(971...1000))
        window = try open(unread: 60)
        XCTAssertEqual(window.unreadLine, id(941))
        XCTAssertEqual(shown(window).last, id(1000))
        window = try open(unread: 400)
        XCTAssertEqual(window.unreadLine, id(601))
        XCTAssertEqual(window.newBelow, 400)
        XCTAssertTrue(window.hasNewer)
        XCTAssertNotNil(window.entry(id(601)))
    }

    func testAChatReadToTheEndHasNoLineAndNothingNew() throws {
        try add(1...100)
        let window = try open()
        XCTAssertNil(window.unreadLine)
        XCTAssertEqual(window.newBelow, 0)
    }

    /// A search match opens the chat there; the line is still where the unread began.
    func testAMessageAskedForOutranksTheLine() throws {
        try add(1...1000)
        let window = try open(unread: 5, at: id(300))
        XCTAssertNotNil(window.entry(id(300)))
        XCTAssertEqual(window.unreadLine, id(996))
        XCTAssertEqual(window.newBelow, 5)
    }

    /// The count goes down as the messages come on screen, and never back up.
    /// Mutation: let `noteSeen` move `seen` backwards — the last assertion reddens.
    func testTheCountFollowsTheReader() throws {
        try add(1...100)
        let window = try open(unread: 10)
        XCTAssertEqual(window.newBelow, 10)
        window.noteSeen(id(94))
        XCTAssertEqual(window.newBelow, 6)
        XCTAssertTrue(window.isUnseen(try XCTUnwrap(window.entry(id(95)))))
        XCTAssertFalse(window.isUnseen(try XCTUnwrap(window.entry(id(94)))))
        window.noteSeen(id(80))
        XCTAssertEqual(window.newBelow, 6)
        XCTAssertEqual(window.unreadLine, id(91), "the line stays where it was")
    }

    /// What arrives while the reader is far back is counted, though no row of it is loaded.
    func testArrivalsAreCountedFromFarBack() async throws {
        try add(1...1000)
        let window = try open()
        window.show(id(300))
        try add(1001...1003)
        await eventually { window.newBelow == 3 }
        XCTAssertEqual(shown(window), ids(285...329))
        XCTAssertNil(window.unreadLine)
    }

    /// Ours that waits for the server sits below everything it will place next. Taken for the last
    /// thing seen, it hid every arrival from the count. Mutation: drop the `isPending` check.
    func testAWaitingSendDoesNotHideWhatArrives() async throws {
        try add(1...50)
        try add(900...900, mine: true, orderKey: ServerMessageOrder.pending(localMessageId: id(900), composedAt: Date()))
        let window = try open()
        window.noteSeen(id(900))
        try add(51...52)
        await eventually { window.newBelow == 2 }
    }

    /// Back on screen with something unread: a new line, and the one of the last visit is gone.
    func testComingBackMovesTheLine() async throws {
        try add(1...100)
        let window = try open(unread: 10)
        window.noteSeen(id(100))
        try add(101...103)
        try chats.setUnread(chatId, 3)
        window.markUnread(from: try XCTUnwrap(try chats.firstUnread(chatId)))
        XCTAssertEqual(window.unreadLine, id(101))
        XCTAssertEqual(window.newBelow, 3)
        XCTAssertNotNil(window.entry(id(101)), "read now, not after the debounce")
        window.clearUnreadLine()
        XCTAssertNil(window.unreadLine)
    }
}
