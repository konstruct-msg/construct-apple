//
//  SharedChatTests.swift
//  ConstructMessengerTests
//
//  Anna kept the chat; Borya lost his account and has a new one (todo 466). Two devices on the real
//  core and stores on disk, over one network that is a dictionary. Which messages go, and what is
//  believed, is the core's and is tested there. Each test names the mutation that must redden it.
//

import CryptoKit
import XCTest
@testable import Construct_Messenger

@MainActor
final class SharedChatTests: XCTestCase {

    private static let anna = "a11a0000-0000-4000-8000-000000000001"
    private static let past = "b0b00000-0000-4000-8000-000000000002"
    private static let borya = "b0b00000-0000-4000-8000-000000000003"
    private static let other = "0ce00000-0000-4000-8000-000000000004"
    private nonisolated static let photo = "11111111-0000-4000-8000-00000000000a"
    private static let photoBytes = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0) })

    /// Who offers what under which name: Bonjour's part.
    private final class Wifi: @unchecked Sendable {
        private let lock = NSLock()
        private var places: [String: NearbyWait.Answer<HistoryMemoryDuplex.End>] = [:]
        private(set) var offers = 0
        /// The next connection breaks after so many of the giver's writes.
        var breaksAfter: Int?

        func offer(_ name: String) -> HistoryNearbyChannel.Place {
            let (arrivals, arrived) = AsyncThrowingStream<HistoryMemoryDuplex.End, Error>.makeStream()
            lock.withLock { places[name] = arrived; offers += 1 }
            return HistoryNearbyChannel.Place(
                next: { try await NearbyWait.next(of: arrivals) },
                close: { self.lock.withLock { _ = self.places.removeValue(forKey: name) } }
            )
        }

        func connect(_ name: String) async throws -> HistoryByteTransport {
            while true {
                try Task.checkCancellation()
                if let place = lock.withLock({ places[name] }) {
                    let duplex = HistoryMemoryDuplex()
                    if let writes = breaksAfter { duplex.dropOutbound(afterSends: writes) }
                    breaksAfter = nil
                    place.yield(duplex.left)
                    return duplex.right
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    /// One device: its core, its store on disk and its directory entry.
    private struct Phone {
        let device: HistoryCoreTransfer.Device
        let folder: URL
        let key: SymmetricKey
        var entry: DeviceBundleData

        @MainActor init(account: String) throws {
            let made = try HistorySourceTests.device()
            var bundle = made.entry.bundle
            _ = try made.core.beginKyberSpkRotation()
            XCTAssertTrue(made.core.commitKyberSpkRotation())
            let prekey = try XCTUnwrap(made.core.currentKyberSpkUpload())
            bundle.kyberPreKeyPublic = prekey.publicKey
            bundle.kyberPreKeyId = prekey.keyId
            bundle.kyberPreKeyCreatedAt = prekey.createdAt
            bundle.kyberPreKeyHybridSignature = prekey.hybridSignature
            entry = DeviceBundleData(deviceId: made.id, bundle: bundle, platform: .unspecified, hybridIdentityKey: made.entry.hybridIdentityKey)
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("shared-chat-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("media"), withIntermediateDirectories: true)
            let key = SymmetricKey(size: .bits256)
            self.key = key
            device = HistoryCoreTransfer.Device(
                account: account, deviceId: made.id, core: made.core,
                session: try LocalStoreSession.open(at: folder.appendingPathComponent("construct.db"), key: key).get(),
                mediaKey: key.withUnsafeBytes { Data($0) }
            )
        }

        var messages: LocalStoreMessageStore { LocalStoreMessageStore(session: device.session) }
        var chats: LocalStoreChatStore { LocalStoreChatStore(session: device.session) }
        var photoFile: URL { folder.appendingPathComponent("media").appendingPathComponent(SharedChatTests.photo) }

        /// A chat with `peer`, their contact added.
        func chat(with peer: String) throws -> String {
            _ = try LocalStoreContactStore(session: device.session).insert(.new(id: peer, isContact: true, addedAt: nil))
            return try chats.openChat(withPeer: peer, now: nil).chat.id
        }

        func say(_ id: String, in chat: String, with peer: String, at n: Int64, mine: Bool = false, body: Data? = nil) throws {
            XCTAssertTrue(try messages.insert(MessageRecord(
                id: id, chatId: chat, fromUserId: mine ? device.account : peer, toUserId: mine ? peer : device.account,
                isSentByMe: mine, timestamp: Date(unixMs: n),
                orderKey: try XCTUnwrap(ServerMessageOrder.key(serverTimestampMilliseconds: n, sequence: 0)),
                // Include an outgoing row written before outgoing texts switched to CTM1 (314).
                body: body ?? (mine ? Data("text \(id)".utf8) : LocalMessagePayload.encodeText("text \(id)")), contentType: body == nil ? .regular : .media,
                deliveryStatus: .delivered, retryCount: 0, suiteId: 4, isEdited: false, editedAt: nil,
                replyToMessageId: nil, replyQuote: nil, transcript: nil, transcriptLanguage: nil, transcriptGeneratedAt: nil
            ), searchText: nil))
        }

        func shown(with peer: String) throws -> [MessageRecord] {
            guard let chat = try chats.chat(withPeer: peer) else { return [] }
            return try messages.messages(inChat: chat.id, before: nil, limit: 100)
        }
    }

    private var wifi: Wifi!
    private var annas: Phone!
    private var boryas: Phone!
    /// What the server answers for each account.
    private var directory: [String: [DeviceBundleData]] = [:]

    override func setUp() async throws {
        wifi = Wifi()
        annas = try Phone(account: Self.anna)
        boryas = try Phone(account: Self.borya)
        directory = [Self.anna: [annas.entry], Self.borya: [boryas.entry]]

        let chat = try annas.chat(with: Self.past)
        _ = try LocalStoreContactStore(session: annas.device.session).insert(.new(id: Self.borya, isContact: true, addedAt: nil))
        try annas.say("his", in: chat, with: Self.past, at: 1_000)
        try annas.say("hers", in: chat, with: Self.past, at: 2_000, mine: true)
        try annas.say("photo", in: chat, with: Self.past, at: 3_000, body: album())
        try SealedFile.seal(Self.photoBytes, under: annas.key, context: MediaManager.sealContext(for: Self.photo)).write(to: annas.photoFile)
        try annas.say("elsewhere", in: try annas.chat(with: Self.other), with: Self.other, at: 2_500)
        XCTAssertTrue(try annas.chats.continueChat(chat, with: Self.borya, at: Date(unixMs: 4_000)))
        try annas.say("since", in: chat, with: Self.borya, at: 5_000)
        try boryas.say("since", in: try boryas.chat(with: Self.anna), with: Self.anna, at: 5_000, mine: true)
    }

    override func tearDown() async throws {
        for phone in [annas, boryas].compactMap({ $0 }) {
            try? phone.device.session.wipe()
            try? FileManager.default.removeItem(at: phone.folder)
        }
        wifi = nil
        annas = nil
        boryas = nil
    }

    private func album() -> Data {
        var media = Shared_Proto_Messaging_V1_MediaMessage()
        media.mediaID = Self.photo
        media.mimeType = "image/jpeg"
        media.fileSize = UInt64(Self.photoBytes.count)
        var album = Shared_Proto_Messaging_V1_MediaAlbumMessage()
        album.items = [media]
        return LocalMessagePayload.encodeMediaAlbum(album)
    }

    private func screen(_ phone: Phone, giving: Bool, contact: String) -> SharedChatViewModel {
        let wifi = wifi!, directory = directory
        return SharedChatViewModel(contact: contact, isGiving: giving, world: .init(
            device: { phone.device },
            listed: { directory[$0] ?? [] },
            offer: { name, _ in wifi.offer(name) },
            connect: { name, _ in try await wifi.connect(name) }
        ))
    }

    /// What the camera of `giver` reads, by the scanner's own way to the screen.
    private func scan(_ code: String, with giver: SharedChatViewModel) {
        giver.isScanning = true
        guard case .deliver(let text) = QRScanRouter.resolve(scanned: code) else { return XCTFail("the scanner refuses \(code)") }
        giver.read(text)
        XCTAssertFalse(giver.isScanning, "the camera stays open")
    }

    private func until(
        _ what: String, _ screen: SharedChatViewModel, file: StaticString = #filePath, line: UInt = #line,
        _ wanted: (SharedChatViewModel.Step) -> Bool
    ) async {
        for _ in 0..<2_000 where !wanted(screen.step) { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(wanted(screen.step), "\(what): still \(screen.step)", file: file, line: line)
    }

    private func isAsked(_ step: SharedChatViewModel.Step) -> Bool { if case .asked = step { true } else { false } }
    private func isOver(_ step: SharedChatViewModel.Step) -> Bool {
        switch step {
        case .preparing, .ready, .waiting, .asked, .awaitingAnswer, .running: false
        default: true
        }
    }

    private struct NotAsked: Error { let step: String }

    /// Both screens open, his code read by her camera; he is asked.
    private func meet(withMedia: Bool = true) async throws -> (giver: SharedChatViewModel, taker: SharedChatViewModel) {
        let taker = screen(boryas, giving: false, contact: Self.anna)
        taker.start()
        for _ in 0..<2_000 where taker.code == nil { try await Task.sleep(for: .milliseconds(5)) }
        let giver = screen(annas, giving: true, contact: Self.borya)
        giver.start()
        await until("measured", giver) { if case .ready = $0 { true } else { false } }
        giver.withMedia = withMedia
        scan(try XCTUnwrap(taker.code), with: giver)
        // Over without a question: said at once, not after each later wait has run out.
        await until("asked or over", taker) { isAsked($0) || isOver($0) }
        guard isAsked(taker.step) else { throw NotAsked(step: "\(taker.step)") }
        return (giver, taker)
    }

    // MARK: - The chat

    /// What they said before is in his chat with her, at its time, his own on his side, marked and
    /// closed; nothing else came, and the chat's last line is still the one said since.
    /// Mutations: do not read `copiedFrom`; let `canRetry` pass a copy; hand the files over unasked.
    func testTheChatIsHandedOver() async throws {
        let (giver, taker) = try await meet()
        guard case .asked(let offer) = taker.step else { return XCTFail("\(taker.step)") }
        XCTAssertEqual(offer.messages, 3)
        XCTAssertEqual(offer.firstMessageMs, 1_000)
        XCTAssertEqual(offer.lastMessageMs, 3_000)
        XCTAssertGreaterThan(offer.mediaBytes, 0)
        taker.answer(takes: true)
        await until("given", giver, isOver)
        await until("taken", taker, isOver)
        guard case .given(let sent) = giver.step, case .taken(let got) = taker.step else {
            return XCTFail("\(giver.step) \(taker.step)")
        }
        XCTAssertEqual(sent.messages, 3)
        XCTAssertEqual(sent.media, 1)
        XCTAssertEqual(got.messagesAdded, 3)
        XCTAssertEqual(got.mediaAdded, 1)
        XCTAssertEqual(taker.progress?.fraction, 1)

        let rows = try boryas.shown(with: Self.anna)
        XCTAssertEqual(rows.map(\.id), ["his", "hers", "photo", "since"])
        XCTAssertEqual(rows.map(\.isSentByMe), [true, false, true, true])
        XCTAssertEqual(rows[1].payload.plainText, "text hers")
        XCTAssertEqual(rows.map(\.copiedFrom), [Self.anna, Self.anna, Self.anna, nil])
        XCTAssertEqual(rows.map { TranscriptRow($0, revision: 0).isClosed }, [true, true, true, false])
        XCTAssertEqual(
            try SealedFile.open(Data(contentsOf: boryas.photoFile), under: boryas.key, context: MediaManager.sealContext(for: Self.photo)),
            Self.photoBytes
        )
        XCTAssertEqual(try boryas.chats.chat(withPeer: Self.anna)?.lastMessageText, "text since")
        XCTAssertNil(try boryas.messages.message("elsewhere"))
        XCTAssertEqual(try boryas.device.session.store.unindexedMediaMessages(limit: 10), [])
    }

    /// A copy a person writes over (a transcript, a body read late) stays a copy.
    /// Mutation: leave `copiedFrom` out of `MessageRecord.local`.
    func testACopyWrittenAgainStaysACopy() throws {
        var row = try XCTUnwrap(annas.messages.message("hers"))
        row.copiedFrom = Self.borya
        XCTAssertEqual(row.local.copiedFrom, Self.borya)
        XCTAssertEqual(MessageRecord(row.local).copiedFrom, Self.borya)
        XCTAssertNil(try XCTUnwrap(annas.messages.message("since")).local.copiedFrom)
    }

    /// The files go only when she chose them. Mutation: send them always.
    func testThePhotosStayUnlessChosen() async throws {
        let (giver, taker) = try await meet(withMedia: false)
        guard case .asked(let offer) = taker.step else { return XCTFail("\(taker.step)") }
        XCTAssertEqual(offer.mediaBytes, 0)
        taker.answer(takes: true)
        await until("given", giver, isOver)
        await until("taken", taker, isOver)
        XCTAssertFalse(FileManager.default.fileExists(atPath: boryas.photoFile.path))
        XCTAssertNil(taker.progress)
    }

    // MARK: - His word

    /// Until he answers, nothing is his and she is told she waits; a no is a no on both sides.
    /// Mutations: answer yes by itself; read a closed connection as a lost one; do not say she waits.
    func testNothingIsWrittenBeforeHisWord() async throws {
        let (giver, taker) = try await meet()
        await until("waits for his answer", giver) { $0 == .awaitingAnswer }
        XCTAssertNil(try boryas.messages.message("his"))
        taker.answer(takes: false)
        await until("refused", taker) { $0 == .refused }
        await until("declined", giver) { $0 == .declined }
        XCTAssertNil(try boryas.messages.message("his"))
    }

    /// He leaves the screen with the question on it. Mutation: do not end the work with the screen.
    func testLeavingTheQuestionIsANo() async throws {
        let (giver, taker) = try await meet()
        taker.leave()
        await until("declined", giver) { $0 == .declined }
        XCTAssertNil(try boryas.messages.message("his"))
        XCTAssertTrue(isAsked(taker.step), "a screen that is gone says nothing new")
    }

    /// She changes her mind while he reads: her screen is back at its start and he gets nothing.
    /// Mutation: leave the step as it was.
    func testSheCanStopWhileHeReads() async throws {
        let (giver, taker) = try await meet()
        await until("waits for his answer", giver) { $0 == .awaitingAnswer }
        giver.cancel()
        guard case .ready(let size) = giver.step else { return XCTFail("\(giver.step)") }
        XCTAssertEqual(size.messages, 3)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(giver.step, .ready(size))
        XCTAssertNil(try boryas.messages.message("his"))
        taker.leave()
    }

    // MARK: - Whom to believe

    /// The code of somebody else's device, scanned by mistake: refused on hers before anybody is
    /// told of it, and the next code is scanned. Mutations: call it another reason; retry with it.
    func testACodeOfSomebodyElseIsRefused() async throws {
        let giver = screen(annas, giving: true, contact: Self.borya)
        giver.start()
        await until("measured", giver) { if case .ready = $0 { true } else { false } }
        scan("konstruct://check?id=0", with: giver)
        XCTAssertTrue(giver.isNotACode)
        scan(try Phone(account: Self.other).device.core.takeChatQr(), with: giver)
        XCTAssertFalse(giver.isNotACode)
        await until("refused", giver, isOver)
        XCTAssertEqual(giver.step, .failed(.notTheirCode, partly: false))
        XCTAssertEqual(wifi.offers, 0)
        giver.again()
        await until("the camera again", giver) { if case .ready = $0 { true } else { false } }
    }

    /// The server names other keys for his device than his code does. Mutation: pass no fingerprint.
    func testKeysTheCodeDoesNotNameAreRefused() async throws {
        let code = try boryas.device.core.takeChatQr()
        let impostor = try Phone(account: Self.borya)
        directory[Self.borya] = [DeviceBundleData(
            deviceId: boryas.entry.deviceId, bundle: impostor.entry.bundle, platform: .unspecified,
            hybridIdentityKey: impostor.entry.hybridIdentityKey
        )]
        let giver = screen(annas, giving: true, contact: Self.borya)
        giver.start()
        await until("measured", giver) { if case .ready = $0 { true } else { false } }
        scan(code, with: giver)
        await until("refused", giver, isOver)
        XCTAssertEqual(giver.step, .failed(.otherKeys, partly: false))
        XCTAssertEqual(wifi.offers, 0)
    }

    /// Who came is not a device of hers that the directory lists. Mutation: name it another reason.
    func testAChatFromSomebodyElseIsRefused() async throws {
        directory[Self.anna] = [try Phone(account: Self.anna).entry]
        let taker = screen(boryas, giving: false, contact: Self.anna)
        taker.start()
        for _ in 0..<2_000 where taker.code == nil { try await Task.sleep(for: .milliseconds(5)) }
        let giver = screen(annas, giving: true, contact: Self.borya)
        giver.start()
        await until("measured", giver) { if case .ready = $0 { true } else { false } }
        scan(try XCTUnwrap(taker.code), with: giver)
        await until("refused", taker, isOver)
        XCTAssertEqual(taker.step, .failed(.notFromThem, partly: false))
        giver.leave()
    }

    /// Every reason has words of its own. Mutations: swap the sides of `otherKeys`; drop a branch.
    func testWhyItDidNotMove() {
        let notTheKeys = HistoryError.QrPinMismatch(message: "")
        let toThem: HistoryExportError = .Protocol(reason: notTheKeys), fromThem: HistoryImportError = .Protocol(reason: notTheKeys)
        XCTAssertEqual(SharedChatFailure.of(toThem, giving: true), .otherKeys)
        XCTAssertEqual(SharedChatFailure.of(fromThem, giving: false), .notFromThem)
        XCTAssertEqual(SharedChatFailure.of(HistoryError.SignatureInvalid(message: ""), giving: true), .otherKeys)
        XCTAssertEqual(SharedChatFailure.of(HistoryExportError.NothingToShare, giving: true), .nothingToShare)
        XCTAssertEqual(SharedChatFailure.of(HistoryImportError.UnknownSender, giving: false), .notFromThem)
        let lost = SharedChatFailure.said(NSLocalizedString("transfer_error_connection", comment: ""))
        XCTAssertEqual(SharedChatFailure.of(HistoryByteTransportError.closed, giving: false), lost)
        XCTAssertEqual(SharedChatFailure.of(NearbyTransferError.connectionClosed, giving: true), lost)
        XCTAssertEqual(
            SharedChatFailure.of(HistoryImportError.Storage, giving: false),
            .said(NSLocalizedString("shared_chat_failed_storage", comment: ""))
        )
        XCTAssertTrue(SharedChatFailure.notTheirCode.text(name: "Kim").contains("Kim"))
        XCTAssertTrue(SharedChatFailure.notFromThem.text(name: "Kim").contains("Kim"))
    }

    // MARK: - After a break

    /// The connection breaks while the photo goes: the messages stay and he is told so, and the same
    /// code serves again with no other scan. Mutations: a new code for each try; do not say it.
    func testTheRestComesWithTheSameCode() async throws {
        wifi.breaksAfter = 4
        let (giver, taker) = try await meet()
        let code = taker.code
        taker.answer(takes: true)
        await until("broken for him", taker, isOver)
        await until("broken for her", giver, isOver)
        let lost = SharedChatFailure.said(NSLocalizedString("transfer_error_connection", comment: ""))
        XCTAssertEqual(taker.step, .failed(lost, partly: true))
        XCTAssertEqual(giver.step, .failed(lost, partly: false))
        XCTAssertEqual(try boryas.shown(with: Self.anna).count, 4)
        XCTAssertFalse(FileManager.default.fileExists(atPath: boryas.photoFile.path))

        taker.again()
        giver.again()
        await until("asked again", taker, isAsked)
        XCTAssertEqual(taker.code, code)
        taker.answer(takes: true)
        await until("taken", taker, isOver)
        guard case .taken(let got) = taker.step else { return XCTFail("\(taker.step)") }
        XCTAssertEqual(got.messagesKept, 3)
        XCTAssertEqual(got.mediaAdded, 1)
    }

    // MARK: - The card

    /// Again adds nothing twice. Then the copy goes whole, with its photo, and the card no longer
    /// offers to take it out. Mutations: leave the files; leave the preview; do not list the copies.
    func testTheCopyGoesWhole() async throws {
        for round in 0..<2 {
            let (giver, taker) = try await meet()
            taker.answer(takes: true)
            await until("given", giver, isOver)
            await until("taken", taker, isOver)
            guard case .taken(let got) = taker.step else { return XCTFail("\(taker.step)") }
            XCTAssertEqual(got.messagesAdded, round == 0 ? 3 : 0)
            XCTAssertEqual(got.messagesKept, round == 0 ? 0 : 3)
        }
        let offer = try XCTUnwrap(ChatContinuation.offer(for: Self.anna, chats: boryas.chats))
        XCTAssertFalse(offer.canShare, "she was never another account of his")
        XCTAssertEqual(offer.copies, [.init(contact: Self.anna, messages: 3, from: Date(unixMs: 1_000), to: Date(unixMs: 3_000))])

        try boryas.messages.delete(["since"])
        MessagePersistenceService.refreshPreview(ofChat: offer.chatId, store: boryas.messages, chats: boryas.chats)
        var deleted: [String] = []
        try ChatContinuation.removeCopy(
            from: Self.anna, in: offer.chatId, chats: boryas.chats, messages: boryas.messages, deleteFiles: { deleted = $0 }
        )
        XCTAssertEqual(deleted, [Self.photo])
        XCTAssertEqual(try boryas.shown(with: Self.anna), [])
        XCTAssertNil(try boryas.chats.chat(withPeer: Self.anna)?.lastMessageText)
        XCTAssertEqual(try ChatContinuation.offer(for: Self.anna, chats: boryas.chats)?.copies, [])
    }

    /// Her card of him offers it, his past account's does not, nor an ordinary contact's; there is
    /// nothing in the last to measure. Mutation: offer it wherever there is a chat.
    func testOnlyAContinuedChatIsOffered() async throws {
        XCTAssertEqual(try ChatContinuation.offer(for: Self.borya, chats: annas.chats)?.canShare, true)
        XCTAssertEqual(try ChatContinuation.offer(for: Self.past, chats: annas.chats)?.canShare, false)
        XCTAssertEqual(try ChatContinuation.offer(for: Self.other, chats: annas.chats)?.canShare, false)
        let giver = screen(annas, giving: true, contact: Self.other)
        giver.start()
        await until("nothing", giver, isOver)
        XCTAssertEqual(giver.step, .failed(.nothingToShare, partly: false))
    }

    /// Mutations: offer the camera on a Mac; offer both ways at once; offer to receive on the card of
    /// an account the chat went on from.
    func testTheRowsOfTheCard() throws {
        func offer(canShare: Bool, continuesWith: String? = nil, copies: [ChatContinuation.Copy] = []) -> ChatContinuation.Offer {
            .init(chatId: "c", canContinue: continuesWith == nil, past: [], continuesWith: continuesWith, canShare: canShare, copies: copies)
        }
        let copy = ChatContinuation.Copy(contact: "x", messages: 1, from: .distantPast, to: .distantPast)
        XCTAssertEqual(ChatContinuation.rows(nil, canScan: true, canTake: true), [.take])
        XCTAssertEqual(ChatContinuation.rows(nil, canScan: true, canTake: false), [])
        XCTAssertEqual(ChatContinuation.rows(offer(canShare: true), canScan: true, canTake: true), [.give, .goOn])
        XCTAssertEqual(ChatContinuation.rows(offer(canShare: true), canScan: false, canTake: true), [.goOn])
        XCTAssertEqual(ChatContinuation.rows(offer(canShare: false, copies: [copy]), canScan: true, canTake: true), [.take, .removeCopy(copy), .goOn])
        XCTAssertEqual(ChatContinuation.rows(offer(canShare: false, continuesWith: "y"), canScan: true, canTake: true), [])
    }
}
