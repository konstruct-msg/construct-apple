//
//  TransferRingTests.swift
//  ConstructMessengerTests
//
//  What the ring draws, and what stopping a transfer stops: a download for everyone who waits
//  for it, an upload together with the message it was for.
//

import CoreData
import XCTest
@testable import Construct_Messenger

@MainActor
final class TransferRingTests: XCTestCase {

    private struct Boom: Error {}
    private var container: NSPersistentContainer!

    override func setUp() async throws {
        try await super.setUp()
        container = PersistenceController(inMemory: true).container
        LocalRepositories.useMessagesForTesting(container)
        LocalRepositories.useChatsForTesting(container)
    }

    override func tearDown() async throws {
        LocalRepositories.useMessagesForTesting(nil)
        LocalRepositories.useChatsForTesting(nil)
        container = nil
        try await super.tearDown()
    }

    /// Work held until the test lets it go, whatever it was told meanwhile.
    private final class Held {
        private var waiting: [CheckedContinuation<Data, Error>] = []
        private(set) var begun = 0

        func work() async throws -> Data {
            begun += 1
            return try await withCheckedThrowingContinuation { waiting.append($0) }
        }

        func endFirst(_ result: Result<Data, Error>) {
            if !waiting.isEmpty { waiting.removeFirst().resume(with: result) }
        }

        /// All of it, so that a test that expected one piece of work and got two fails, not hangs.
        func endAll(_ result: Result<Data, Error>) {
            while !waiting.isEmpty { endFirst(result) }
        }
    }

    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    // MARK: - The ring

    /// Mutations: `fraction > 0` to `>= 0` — an upload that has not begun is an empty circle;
    /// no `min` — the arc overruns.
    func testTheRingTurnsUntilSomethingIsCounted() {
        XCTAssertEqual(TransferArc(nil), .turning)
        XCTAssertEqual(TransferArc(0), .turning)
        XCTAssertEqual(TransferArc(0.4), .filled(0.4))
        XCTAssertEqual(TransferArc(1.7), .filled(1))
        XCTAssertEqual(TransferArc(0.4).length, 0.4)
        XCTAssertGreaterThan(TransferArc.turning.length, 0)
        XCTAssertEqual(TransferArc.turning.spoken, "")
        XCTAssertTrue(TransferArc(0.4).spoken.contains("40"))
    }

    // MARK: - Downloads

    /// Mutation: `running[mediaId] ??` removed — two downloads of one file.
    func testTwoWhoAskShareOneDownload() async throws {
        let downloads = MediaDownloads()
        let held = Held()
        let one = Task { try await downloads.data("m") { try await held.work() } }
        let two = Task { try await downloads.data("m") { try await held.work() } }
        await settle()
        XCTAssertEqual(held.begun, 1)
        held.endAll(.success(Data("x".utf8)))
        let (a, b) = (try await one.value, try await two.value)
        XCTAssertEqual(a, Data("x".utf8))
        XCTAssertEqual(b, a)
    }

    /// However the network reports being cut off, nobody is told it failed.
    /// Mutations: no `cancel()` — never ends; the error passed on as it is — `Boom`.
    func testAStoppedDownloadIsCancelledForEveryoneWaiting() async {
        let downloads = MediaDownloads()
        let waiting = (0..<2).map { _ in
            Task { () -> Error? in
                do {
                    _ = try await downloads.data("m") {
                        do { try await Task.sleep(for: .seconds(60)) } catch { throw Boom() }
                        return Data()
                    }
                    return nil
                } catch { return error }
            }
        }
        await settle()
        downloads.stop("m")
        for one in waiting {
            let error = await one.value
            XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
        }
    }

    /// A real failure keeps its name. Mutation: every error a cancellation.
    func testAFailedDownloadSaysWhy() async {
        do {
            _ = try await MediaDownloads().data("m") { throw Boom() }
            XCTFail("nothing thrown")
        } catch { XCTAssertTrue(error is Boom) }
    }

    /// Asked again while the stopped one is still ending: a new download, and the end of the old
    /// one does not take its place in the table away. Mutations: `stop` leaves it in the table —
    /// the second joins the dying one; `defer` without the comparison — the third downloads again.
    func testAskingAgainStartsAnew() async throws {
        let downloads = MediaDownloads()
        let held = Held()
        let first = Task { try await downloads.data("m") { try await held.work() } }
        await settle()
        downloads.stop("m")
        XCTAssertTrue(downloads.wasStopped("m"))

        let second = Task { try await downloads.data("m") { try await held.work() } }
        await settle()
        XCTAssertEqual(held.begun, 2)
        XCTAssertFalse(downloads.wasStopped("m"))

        held.endFirst(.failure(Boom()))
        _ = try? await first.value
        let third = Task { try await downloads.data("m") { try await held.work() } }
        await settle()
        XCTAssertEqual(held.begun, 2)

        held.endAll(.success(Data("x".utf8)))
        let (b, c) = (try await second.value, try await third.value)
        XCTAssertEqual(b, c)
    }

    // MARK: - Uploads

    private final class Outcome {
        var sent = 0, failed = 0, abandoned = 0
    }

    private let chatId = UUID().uuidString

    private func placeholder() throws -> String {
        let context = container.viewContext
        let other = User(context: context)
        other.id = UUID().uuidString
        other.username = "annie"
        other.displayName = ""
        let chat = Chat(context: context)
        chat.id = chatId
        chat.otherUser = other
        try context.save()
        let id = UUID().uuidString
        try LocalRepositories.messages.insert(MessageRecord(
            id: id, chatId: chatId, fromUserId: "me", toUserId: "peer",
            isSentByMe: true, timestamp: Date(), orderKey: "k1",
            body: LocalMessagePayload.encodeText(""), contentType: .regular, deliveryStatus: .sending,
            retryCount: 0, suiteId: 0, isEdited: false, editedAt: nil, replyToMessageId: nil,
            replyQuote: nil, transcript: nil, transcriptLanguage: nil, transcriptGeneratedAt: nil
        ), searchText: nil)
        return id
    }

    private func begin(_ id: String, _ uploads: PendingUploads, _ held: Held) async -> Outcome {
        let outcome = Outcome()
        uploads.store(.init(attachments: [], fileURLs: [], caption: "", replyTo: nil), for: id)
        uploads.run(id) { try await held.work() }
            send: { _ in outcome.sent += 1 }
            failed: { _ in outcome.failed += 1 }
            abandoned: { outcome.abandoned += 1 }
        await settle()
        return outcome
    }

    private func stands(_ id: String) throws -> Bool { try LocalRepositories.messages.message(id) != nil }

    /// Mutation: the placeholder not deleted — the send shows twice.
    func testAFinishedUploadIsSent() async throws {
        let (id, uploads, held) = (try placeholder(), PendingUploads(), Held())
        let outcome = await begin(id, uploads, held)
        held.endFirst(.success(Data()))
        await settle()
        XCTAssertEqual([outcome.sent, outcome.failed, outcome.abandoned], [1, 0, 0])
        XCTAssertFalse(try stands(id))
        XCTAssertNil(uploads.take(id))
    }

    /// The photo deleted while it goes up — with its chat, say — is not sent.
    /// Mutation: no `isWanted` — it is.
    func testAnUploadWhoseMessageWasDeletedIsNotSent() async throws {
        let (id, uploads, held) = (try placeholder(), PendingUploads(), Held())
        let outcome = await begin(id, uploads, held)
        try LocalRepositories.messages.delete([id])
        held.endFirst(.success(Data()))
        await settle()
        XCTAssertEqual([outcome.sent, outcome.failed, outcome.abandoned], [0, 0, 1])
        XCTAssertNil(uploads.take(id), "its files are kept for a retry nobody can ask for")
    }

    /// A placeholder that could not be written was deleted by nobody: the photo goes.
    /// Mutation: no `stood` — it is lost without a word.
    func testAnUploadThatNeverHadARowIsSent() async throws {
        let held = Held()
        let outcome = await begin(UUID().uuidString, PendingUploads(), held)
        held.endFirst(.success(Data()))
        await settle()
        XCTAssertEqual([outcome.sent, outcome.failed, outcome.abandoned], [1, 0, 0])
    }

    /// Mutation: the payload removed on failure — the retry finds nothing.
    func testAFailedUploadKeepsItsMessageAndItsFiles() async throws {
        let (id, uploads, held) = (try placeholder(), PendingUploads(), Held())
        let outcome = await begin(id, uploads, held)
        held.endFirst(.failure(Boom()))
        await settle()
        XCTAssertEqual([outcome.sent, outcome.failed, outcome.abandoned], [0, 1, 0])
        XCTAssertTrue(try stands(id))
        XCTAssertNotNil(uploads.take(id))
    }

    /// The cross: the message goes at once, and the upload is told. Mutations: `cancel` without
    /// `stop` — the upload runs on; without the delete — the message stays, failed.
    func testTheCrossTakesTheMessageBack() async throws {
        let (id, uploads) = (try placeholder(), PendingUploads())
        let outcome = Outcome()
        var cancelled = false
        uploads.run(id) {
            do { try await Task.sleep(for: .seconds(60)) } catch { cancelled = true; throw Boom() }
        } send: { outcome.sent += 1 } failed: { _ in outcome.failed += 1 } abandoned: { outcome.abandoned += 1 }
        await settle()
        uploads.cancel(id, inChat: chatId)
        XCTAssertFalse(try stands(id))
        for _ in 0..<100 where outcome.abandoned == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(cancelled)
        XCTAssertEqual([outcome.sent, outcome.failed, outcome.abandoned], [0, 0, 1])
    }
}
