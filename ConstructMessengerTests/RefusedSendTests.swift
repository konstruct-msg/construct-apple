//
//  RefusedSendTests.swift
//  ConstructMessengerTests
//
//  What cannot be sent stays in the composer (todo 424). The composer cleared itself first and the
//  send was checked after: a caption one character too long took the text and the photo with it.
//

import CoreData
import XCTest
@testable import Construct_Messenger

@MainActor
final class RefusedSendTests: XCTestCase {
    private var container: NSPersistentContainer!
    private var savedUserId: String?

    override func setUp() async throws {
        try await super.setUp()
        container = PersistenceController(inMemory: true).container
        LocalRepositories.useMessagesForTesting(container)
        LocalRepositories.useChatsForTesting(container)
        savedUserId = AuthSessionManager.shared.currentUserId
        AuthSessionManager.shared.restoreUserIdForTesting("1a2b3c4d-0000-4000-8000-000000000424")
    }

    override func tearDown() async throws {
        AuthSessionManager.shared.restoreUserIdForTesting(savedUserId)
        LocalRepositories.useMessagesForTesting(nil)
        LocalRepositories.useChatsForTesting(nil)
        container = nil
        try await super.tearDown()
    }

    private func makeChat() throws -> (ChatSendCoordinator, chatId: String) {
        let context = container.viewContext
        let other = User(context: context)
        other.id = UUID().uuidString
        other.username = ""
        other.displayName = "annie"
        let chat = Chat(context: context)
        chat.id = UUID().uuidString
        chat.otherUser = other
        try context.save()
        return (ChatSendCoordinator(
            conversation: Conversation(chatId: chat.id, peerId: other.id),
            viewContext: context,
            sessionManager: ChatSessionManager(peerId: other.id)
        ), chat.id)
    }

    private func rowCount(_ chatId: String) throws -> Int {
        try LocalRepositories.messages.messages(inChat: chatId, before: nil, limit: 50).count
    }

    private func picture() -> MediaAttachment {
        MediaAttachment(image: UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in })
    }

    private func file(bytes: Int = 3) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("refused-\(UUID().uuidString).txt")
        try Data(repeating: 65, count: bytes).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private let tooLongForACaption = String(repeating: "a", count: MessageSizeLimits.maxCaptionCharacters + 1)
    private let tooLongForAMessage = String(repeating: "a", count: MessageSizeLimits.maxTextCharacters + 1)

    // MARK: - Taken or not

    /// Mutations: take it whatever the check says; say it was taken.
    func testACaptionTooLongIsRefusedAndWritesNothing() throws {
        let (send, chatId) = try makeChat()
        XCTAssertFalse(send.sendMessage(text: tooLongForACaption, attachments: [picture()]))
        XCTAssertFalse(send.sendMessage(text: tooLongForACaption, attachments: [picture(), picture()]))
        XCTAssertEqual(try rowCount(chatId), 0)
    }

    func testWhatIsTakenIsInTheChatWhenItSaysSo() throws {
        let (send, chatId) = try makeChat()
        XCTAssertTrue(send.sendMessage(text: "hello"))
        XCTAssertEqual(try rowCount(chatId), 1)
        XCTAssertTrue(send.sendMessage(text: "", attachments: [picture(), picture()]))
        XCTAssertEqual(try rowCount(chatId), 2)
    }

    /// A long text alone goes as several, and the composer is told it went.
    func testALongTextIsTakenInParts() throws {
        let (send, chatId) = try makeChat()
        XCTAssertTrue(send.sendMessage(text: tooLongForAMessage))
        XCTAssertEqual(try rowCount(chatId), 2)
    }

    func testWithNoAccountNothingIsTaken() throws {
        let (send, chatId) = try makeChat()
        AuthSessionManager.shared.restoreUserIdForTesting(nil)
        XCTAssertFalse(send.sendMessage(text: "hello"))
        XCTAssertEqual(try rowCount(chatId), 0)
    }

    // MARK: - The check

    func testTheCheckKnowsWhatTheTextStandsBeside() throws {
        let file = try file()
        func refused(_ text: String, pictures: Int = 0, files: [URL] = []) -> Bool {
            MessageValidator.refusal(text: text, attachmentCount: pictures, fileURLs: files) != nil
        }
        let caption = String(tooLongForACaption.dropLast())
        XCTAssertFalse(refused(caption, pictures: 1))
        XCTAssertTrue(refused(tooLongForACaption, pictures: 1))
        XCTAssertTrue(refused(tooLongForACaption, pictures: 1, files: [file]))
        // Beside files alone it is a message's worth, and one that long is not cut.
        XCTAssertFalse(refused(tooLongForACaption, files: [file]))
        XCTAssertTrue(refused(tooLongForAMessage, files: [file]))
        XCTAssertFalse(refused(tooLongForAMessage))
    }

    /// Two files of one bad: the pictures beside them do not hide it.
    func testAFileThatCannotGoRefusesTheWholeSend() throws {
        let gone = FileManager.default.temporaryDirectory.appendingPathComponent("not-there-\(UUID().uuidString)")
        XCTAssertNotNil(MessageValidator.refusal(text: "", attachmentCount: 0, fileURLs: [gone]))
        XCTAssertNotNil(MessageValidator.refusal(text: "", attachmentCount: 1, fileURLs: [gone]))
    }

    // MARK: - Pictures and files together

    func testPicturesAndFilesBothGoAndTheTextGoesOnce() throws {
        let file = try file()
        let both = ChatSendCoordinator.mediaParts(text: "look", attachments: [picture(), picture()], fileURLs: [file])
        XCTAssertEqual(both.map(\.attachments.count), [2, 0])
        XCTAssertEqual(both.map(\.fileURLs), [[], [file]])
        XCTAssertEqual(both.map(\.caption), ["look", ""])
        XCTAssertEqual(both.map(\.isFirst), [true, false])

        let files = ChatSendCoordinator.mediaParts(text: "look", attachments: [], fileURLs: [file])
        XCTAssertEqual(files.map(\.caption), ["look"])
        XCTAssertEqual(files.map(\.isFirst), [true])
    }

    // MARK: - The counter

    func testTheCounterCountsToTheLimitOfWhatIsAttached() {
        let caption = ComposerTextLimit.upTo(MessageSizeLimits.maxCaptionCharacters)
        XCTAssertNil(caption.counter(for: "short"))
        XCTAssertEqual(caption.counter(for: String(tooLongForACaption.dropLast())), .remaining(0))
        XCTAssertEqual(caption.counter(for: tooLongForACaption), .over(1))
        XCTAssertNil(ComposerTextLimit.splits.counter(for: tooLongForACaption))
        XCTAssertEqual(ComposerTextLimit.splits.counter(for: tooLongForAMessage), .messages(2))
    }

    func testTheLimitFollowsTheAttachments() throws {
        let store = MessageInputAttachmentStore()
        XCTAssertEqual(store.textLimit, .splits)
        store.handlePickedFiles([try file()])
        XCTAssertEqual(store.textLimit, .upTo(MessageSizeLimits.maxTextCharacters))
        store.appendAttachments([picture()])
        XCTAssertEqual(store.textLimit, .upTo(MessageSizeLimits.maxCaptionCharacters))
    }

    // MARK: - An edit

    /// Mutations: save the typed text on every change of the edit; clear at the end.
    func testAnEditPutsTheTypedTextAsideAndGivesItBack() {
        let drafts = DraftStore.shared
        let chat = UUID().uuidString
        defer { drafts.clear(for: chat) }
        XCTAssertEqual(drafts.composerText(editing: "old", wasEditing: false, typed: "half a th", in: chat), "old")
        XCTAssertEqual(drafts.composerText(editing: "older", wasEditing: true, typed: "old, chan", in: chat), "older")
        XCTAssertEqual(drafts.composerText(editing: nil, wasEditing: true, typed: "older!", in: chat), "half a th")
    }

    func testAnEditOverAnEmptyComposerEndsEmpty() {
        let drafts = DraftStore.shared
        let chat = UUID().uuidString
        defer { drafts.clear(for: chat) }
        drafts.save("sent long ago", for: chat)
        XCTAssertEqual(drafts.composerText(editing: "old", wasEditing: false, typed: "", in: chat), "old")
        XCTAssertEqual(drafts.composerText(editing: nil, wasEditing: true, typed: "old!", in: chat), "")
    }
}
