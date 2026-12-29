//
//  ChatSendCoordinator.swift
//  Construct Messenger
//

import Foundation
import CoreData
import GRPCCore
import SwiftProtobuf
#if canImport(UIKit)
import UIKit
#endif

struct QueuedMessage {
    let text: String
    let attachments: [MediaAttachment]
    /// Picked file URLs. Must be carried alongside `attachments`: a send queued while the
    /// session initialises is replayed through `sendMessage`, and anything this struct drops
    /// is dropped silently — the caption arrives, the files never do.
    let fileURLs: [URL]
    let replyTo: TranscriptRow?
    let replyToContentOverride: String?
    let timestamp: Date

    /// Row already on screen for this send, written when it was queued so the chat is not blank
    /// while the session initialises. The replay creates its own row, so this one is deleted just
    /// before `sendMessage` runs again; on give-up it becomes the `.failed` row rather than a
    /// second one appearing underneath it.
    let placeholderId: String?

    init(text: String, attachments: [MediaAttachment] = [], fileURLs: [URL] = [],
         replyTo: TranscriptRow? = nil, replyToContentOverride: String? = nil, placeholderId: String? = nil) {
        self.text = text
        self.attachments = attachments
        self.fileURLs = fileURLs
        self.replyTo = replyTo
        self.replyToContentOverride = replyToContentOverride
        self.placeholderId = placeholderId
        self.timestamp = Date()
    }
}

@MainActor
final class ChatSendCoordinator {

    // MARK: - Dependencies

    private let conversation: Conversation
    private let viewContext: NSManagedObjectContext
    private let sessionManager: ChatSessionManager
    private weak var viewModel: ChatViewModel?

    private let persistenceService = MessagePersistenceService()
    private let mediaUploadManager = MediaUploadManager()
    private let retryManager = MessageRetryManager.shared

    // MARK: - Send state

    /// Media/file sends waiting for a session. Text does NOT live here — see
    /// `enqueueUntilSessionExists` for why the two are queued in different places.
    private var queuedMessages: [QueuedMessage] = []

    /// Ids of the `.queued` rows this coordinator wrote while waiting for a session. Tracked so a
    /// session give-up marks *those* rows `.failed` and nothing else: a blanket "fail every
    /// `.queued` row in this chat" would also condemn the RESPONDER-confirmation stubs, which are
    /// waiting on a different event and are still perfectly live.
    private var queuedTextRowIds: Set<String> = []

    /// Messages whose edit is on its way.
    private var editsInFlight: Set<String> = []

    /// Where an upload's retry finds its files — shared, so a chat reopened after its upload
    /// failed can still retry it.
    private let pendingUploads: PendingUploads

    private struct TextPreflight {
        let senderId: String
        let check: @MainActor (String) async -> Bool
    }

    // MARK: - Init

    init(
        conversation: Conversation,
        viewContext: NSManagedObjectContext,
        sessionManager: ChatSessionManager,
        pendingUploads: PendingUploads? = nil
    ) {
        // `.shared` is main-actor state; a default argument is evaluated outside the actor.
        self.pendingUploads = pendingUploads ?? .shared
        self.conversation = conversation
        self.viewContext = viewContext
        self.sessionManager = sessionManager
    }

    func setViewModel(_ vm: ChatViewModel) {
        self.viewModel = vm

        sessionManager.onSessionReady = { [weak self] userId in
            Task { [weak self] in
                await self?.sendQueuedMessages(userId: userId)
            }
        }
        sessionManager.onSessionFailed = { [weak self] _, reason in
            self?.failQueuedMessages(reason: reason)
        }
    }

    // MARK: - Public send entry

    /// Says why when the account is suspended. The pipeline refuses such a send too; asked here, it
    /// leaves no message in the chat that was never going to go.
    private func mayWrite() -> Bool {
        guard !SuspendedAccount.allows(.words) else { return true }
        ErrorRouter.shared.report(AccountSuspended())
        return false
    }

    /// True once the send is ours to finish: it is in the chat, or queued for it. False means
    /// nothing was taken, and the caller keeps what the person wrote.
    @discardableResult
    func sendMessage(
        text: String,
        attachments: [MediaAttachment] = [],
        fileURLs: [URL] = [],
        replyTo: TranscriptRow? = nil,
        replyToContentOverride: String? = nil
    ) -> Bool {
        Log.info("sendMessage called with \(attachments.count) images, \(fileURLs.count) files", category: "ChatViewModel")
        guard mayWrite() else { return false }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let refusal = MessageValidator.refusal(text: text, attachmentCount: attachments.count, fileURLs: fileURLs) {
            ErrorRouter.shared.report(refusal)
            return false
        }
        if attachments.isEmpty && fileURLs.isEmpty && text.count > MessageSizeLimits.maxTextCharacters {
            let chunks = MessageValidator.splitIntoChunks(text)
            Log.info("Long paste split into \(chunks.count) messages", category: "ChatViewModel")
            // Taken once the first part is: kept in the composer, it would go a second time.
            var taken = false
            for (index, chunk) in chunks.enumerated() {
                let sent = sendMessage(
                    text: chunk,
                    replyTo: index == 0 ? replyTo : nil,
                    replyToContentOverride: index == 0 ? replyToContentOverride : nil
                )
                taken = taken || sent
            }
            return taken
        }
        let recipientId = conversation.peerId
        guard let currentUserId = AuthSessionManager.shared.currentUserId else {
            Log.error("No current user ID", category: "ChatViewModel")
            return false
        }
        guard recipientId != currentUserId else {
            ErrorRouter.shared.report(.validation(.selfSend))
            Log.debug("Blocked attempt to send message to self", category: "ChatViewModel")
            return false
        }

        // A selected photo no longer waits in memory for preflight; only its uploaded
        // message needs a session. Other media keep their live upload path.
        if fileURLs.isEmpty, attachments.count == 1, let photo = attachments.first,
           photo.kind == .image, !photo.isForwarded, let store = LocalRepositories.session {
            return stagePhoto(
                photo, caption: text, replyTo: replyTo, replyToContentOverride: replyToContentOverride,
                currentUserId: currentUserId, session: store
            )
        }

        let hasSession = CryptoManager.shared.hasSessionWithAnyDevice(ofPeer: recipientId)

        if !hasSession {
            enqueueUntilSessionExists(
                text: text,
                attachments: attachments,
                fileURLs: fileURLs,
                replyTo: replyTo,
                replyToContentOverride: replyToContentOverride,
                recipientId: recipientId,
                currentUserId: currentUserId,
                reason: "no_session"
            )
            return true
        }

        if attachments.isEmpty && fileURLs.isEmpty {
            return sendTextWithExistingSession(
                text: text, replyTo: replyTo, replyToContentOverride: replyToContentOverride,
                senderId: currentUserId
            ) != nil
        }

        Log.info("Sending to: \(recipientId), from: \(currentUserId)", category: "ChatViewModel")
        Task { @MainActor [weak self] in
            guard let self else { return }
            let ok = await SessionActivityTracker.shared.preflight(for: recipientId)
            guard ok else {
                self.enqueueUntilSessionExists(
                    text: text,
                    attachments: attachments,
                    fileURLs: fileURLs,
                    replyTo: replyTo,
                    replyToContentOverride: replyToContentOverride,
                    recipientId: recipientId,
                    currentUserId: currentUserId,
                    reason: "preflight_failed"
                )
                return
            }
            self.dispatchMediaSend(
                text: text,
                attachments: attachments,
                fileURLs: fileURLs,
                replyTo: replyTo,
                replyToContentOverride: replyToContentOverride
            )
        }
        return true
    }

    // MARK: - Queue on missing session

    /// Hold a send until a session exists — and put a row on screen while it waits.
    ///
    /// Both callers used to append to `queuedMessages` and return without writing anything, so the
    /// composer cleared and the chat stayed blank until the session came up or gave up. Same
    /// complaint as the invisible upload in `sessions/2026-07-31-send-feedback-invisible-upload-placeholder`:
    /// the send is in flight and nothing says so.
    ///
    /// Text and media are queued **differently**, and not for tidiness — they drain through
    /// different machinery:
    ///
    /// - **Text** becomes a `.queued` Core Data row and is NOT kept in memory. `MessageRetryManager
    ///   .sendQueuedMessages` already fetches exactly that state, re-encrypts anything with
    ///   recoverable plaintext and nothing held, and defers while `hasSession` is false — which
    ///   is precisely this situation. Keeping the message in both places would send it twice: the
    ///   Core Data flush also runs on `connectionStatus == .connected` (`ChatViewModel`), which
    ///   overlaps session init constantly. It also stops being lost on app kill, which the
    ///   in-memory queue could not survive.
    ///
    /// - **Media/files** stay in memory, because that flush cannot carry them: a retry
    ///   does not encrypt `.media` again, and at queue time there is no content to re-encrypt — the JSON is
    ///   produced by the upload. They get an upload placeholder purely so the send is visible, and
    ///   the replay deletes it before making its own.
    private func enqueueUntilSessionExists(
        text: String,
        attachments: [MediaAttachment],
        fileURLs: [URL],
        replyTo: TranscriptRow?,
        replyToContentOverride: String?,
        recipientId: String,
        currentUserId: String,
        reason: String
    ) {
        viewModel?.isInitializingSession = true

        if attachments.isEmpty && fileURLs.isEmpty {
            let rowId = UUID().uuidString
            let stub = ChatMessage(
                id: rowId,
                from: currentUserId,
                to: recipientId,
                timestamp: UInt64(Date().timeIntervalSince1970)
            )
            saveMessage(stub, decryptedContent: text, isSentByMe: true, status: .queued,
                        replyTo: replyTo, replyToContentOverride: replyToContentOverride, suiteId: 0)
            trackTextWaitingForSession(rowId, recipientId: recipientId, reason: reason)
        } else {
            let placeholderId = PendingUploads.newPlaceholderId()
            let items = attachments.map { attachment in
                MessagePersistenceService.UploadPlaceholderItem(
                    thumbnail: attachment.displayImage.flatMap { MediaManager.shared.generateThumbnail(from: $0) },
                    mimeType: attachment.mimeType
                )
            }
            persistenceService.savePlaceholderMessage(
                id: placeholderId,
                fromUserId: currentUserId,
                toUserId: recipientId,
                caption: text,
                items: items,
                replyTo: replyTo,
                replyToContentOverride: replyToContentOverride,
                chatId: conversation.chatId,
                in: viewContext
            )
            queuedMessages.append(QueuedMessage(
                text: text, attachments: attachments, fileURLs: fileURLs,
                replyTo: replyTo, replyToContentOverride: replyToContentOverride,
                placeholderId: placeholderId
            ))
            Log.info("SESSION_STATE[queue_message]: userId=\(recipientId.prefix(8))…, reason=\(reason), media queueSize=\(queuedMessages.count), placeholder=\(placeholderId.prefix(8))…", category: "SessionInit")
        }

        initializeSession(for: recipientId)
    }

    private func trackTextWaitingForSession(_ id: String, recipientId: String, reason: String) {
        queuedTextRowIds.insert(id)
        Log.info("SESSION_STATE[queue_message]: userId=\(recipientId.prefix(8))…, reason=\(reason), row=\(id.prefix(8))… persisted as .queued", category: "SessionInit")
    }

    private func initializeSession(for recipientId: String) {
        Task { [weak self] in
            await self?.sessionManager.initializeSessionProactively(userId: recipientId)
        }
    }

    #if DEBUG
    /// Test seams. Both wrap private methods that never touch `AuthSessionManager` on the paths
    /// under test, so a suite can drive them with an in-memory store and no signed-in user.
    func enqueueUntilSessionExistsForTesting(
        text: String,
        attachments: [MediaAttachment] = [],
        fileURLs: [URL] = [],
        recipientId: String,
        currentUserId: String
    ) {
        enqueueUntilSessionExists(
            text: text, attachments: attachments, fileURLs: fileURLs,
            replyTo: nil, replyToContentOverride: nil,
            recipientId: recipientId, currentUserId: currentUserId, reason: "test"
        )
    }

    func failQueuedMessagesForTesting(reason: String) { failQueuedMessages(reason: reason) }

    /// Size of the in-memory queue. Exposed because "text is not held here" cannot be observed
    /// from Core Data alone: a text send present in BOTH places still leaves one row, and the
    /// damage (a duplicate delivery) only appears on the success path, which a unit test cannot
    /// reach.
    var inMemoryQueueCountForTesting: Int { queuedMessages.count }
    #endif

    // MARK: - Dispatch

    private func dispatchMediaSend(
        text: String,
        attachments: [MediaAttachment],
        fileURLs: [URL],
        replyTo: TranscriptRow?,
        replyToContentOverride: String?
    ) {
        // Checked before the composer let it go (`MessageValidator.refusal`).
        for part in Self.mediaParts(text: text, attachments: attachments, fileURLs: fileURLs) {
            if part.fileURLs.isEmpty {
                sendMediaMessage(
                    attachments: part.attachments, caption: part.caption,
                    replyTo: part.isFirst ? replyTo : nil,
                    replyToContentOverride: part.isFirst ? replyToContentOverride : nil
                )
            } else {
                sendFileMessage(
                    fileURLs: part.fileURLs, caption: part.caption,
                    replyTo: part.isFirst ? replyTo : nil,
                    replyToContentOverride: part.isFirst ? replyToContentOverride : nil
                )
            }
        }
    }

    /// One message of a media send: an album, or files.
    struct MediaPart {
        var attachments: [MediaAttachment] = []
        var fileURLs: [URL] = []
        var caption = ""
        /// The one the quote goes with.
        var isFirst = true
    }

    /// Pictures and files in one composer are two messages, the album first; the text goes once,
    /// with the first. Until 2026-12-24 the files went and the pictures were dropped without a word.
    static func mediaParts(text: String, attachments: [MediaAttachment], fileURLs: [URL]) -> [MediaPart] {
        var parts: [MediaPart] = []
        if !attachments.isEmpty { parts.append(MediaPart(attachments: attachments, caption: text)) }
        if !fileURLs.isEmpty {
            let first = parts.isEmpty
            parts.append(MediaPart(fileURLs: fileURLs, caption: first ? text : "", isFirst: first))
        }
        return parts
    }

    @discardableResult
    func sendTextWithExistingSession(
        text: String,
        replyTo: TranscriptRow? = nil,
        replyToContentOverride: String? = nil,
        senderId: String,
        preflight: @escaping @MainActor (String) async -> Bool = { await SessionActivityTracker.shared.preflight(for: $0) }
    ) -> Task<Void, Never>? {
        do {
            try MessageValidator.validateText(text)
        } catch let error as MessageValidationError {
            ErrorRouter.shared.report(error)
            return nil
        } catch {
            ErrorRouter.shared.report(error)
            return nil
        }
        return sendTextMessage(
            text: text, replyTo: replyTo, replyToContentOverride: replyToContentOverride,
            preflight: TextPreflight(senderId: senderId, check: preflight)
        )
    }

    // MARK: - Queue handling

    func sendQueuedMessages() {
        let recipientId = conversation.peerId
        guard let currentUserId = AuthSessionManager.shared.currentUserId else { return }
        retryManager.sendQueuedMessages(
            inChat: conversation.chatId,
            recipientId: recipientId,
            currentUserId: currentUserId
        )
    }

    private func sendQueuedMessages(userId: String) async {
        Log.info("SESSION_STATE[send_queued]: userId=\(userId.prefix(8))…, media queueSize=\(queuedMessages.count), text rows=\(queuedTextRowIds.count)", category: "SessionInit")
        let messagesToSend = queuedMessages
        queuedMessages.removeAll()
        for queued in messagesToSend {
            // The replay writes its own placeholder, so the queue-time one goes first. Deleting
            // before the send (not after) keeps the count on screen honest: two cells for one
            // album would read as a double send.
            if let placeholderId = queued.placeholderId {
                // Deleted while it waited: the person took the send back.
                guard pendingUploads.isWanted(placeholderId) else {
                    Log.info("Queued send deleted while it waited (placeholder \(placeholderId.prefix(8))…)", category: "ChatViewModel")
                    continue
                }
                MediaUploadProgressTracker.shared.clear(placeholderId)
                persistenceService.deleteMessage(id: placeholderId, in: viewContext, autoSave: true)
            }
            Log.info("Sending queued message (\(queued.text.count) chars)", category: "ChatViewModel")
            sendMessage(
                text: queued.text,
                attachments: queued.attachments,
                fileURLs: queued.fileURLs,
                replyTo: queued.replyTo,
                replyToContentOverride: queued.replyToContentOverride
            )
        }

        // Text rows are drained from Core Data, not from memory. Handing them to the same flush
        // the reconnect path uses keeps one drain mechanism instead of two that must agree.
        queuedTextRowIds.removeAll()
        sendQueuedMessages()
    }

    private func failQueuedMessages(reason: String) {
        Log.error("Failing \(queuedMessages.count) media + \(queuedTextRowIds.count) text queued message(s): \(reason)", category: "ChatViewModel")
        guard !queuedMessages.isEmpty || !queuedTextRowIds.isEmpty else { return }

        // Flip the rows that already exist, before anything that can bail out. They are on screen
        // since the send was queued, so failing them needs neither identity nor recipient — and
        // leaving them at `.queued` because an unrelated lookup came back nil would strand a
        // message in "waiting" with nothing left to wait for.
        //
        // Flip, never insert. Inserting was right while queueing wrote nothing; now it would show
        // the same message twice — once waiting forever, once failed.
        for rowId in queuedTextRowIds {
            persistenceService.updateMessageStatus(messageId: rowId, status: .failed, in: viewContext)
        }
        queuedTextRowIds.removeAll()
        for queued in queuedMessages {
            guard let placeholderId = queued.placeholderId, pendingUploads.isWanted(placeholderId) else { continue }
            MediaUploadProgressTracker.shared.clear(placeholderId)
            persistenceService.updateMessageStatus(messageId: placeholderId, status: .failed, in: viewContext)
        }

        let recipientId = conversation.peerId
        guard let currentUserId = AuthSessionManager.shared.currentUserId else {
            queuedMessages.removeAll()
            return
        }

        for queued in queuedMessages where queued.placeholderId == nil {
            let id = UUID().uuidString
            do {
                try LocalRepositories.messages.insert(MessageRecord(
                    id: id, chatId: conversation.chatId, fromUserId: currentUserId, toUserId: recipientId,
                    isSentByMe: true, timestamp: queued.timestamp,
                    orderKey: ServerMessageOrder.pending(localMessageId: id, composedAt: queued.timestamp),
                    body: queued.text.isEmpty ? Data() : LocalMessagePayload.encodeText(queued.text),
                    contentType: .regular, deliveryStatus: .failed,
                    retryCount: 0, suiteId: 0, isEdited: false, editedAt: nil, replyToMessageId: nil,
                    replyQuote: nil, transcript: nil, transcriptLanguage: nil, transcriptGeneratedAt: nil
                ), searchText: queued.text)
            } catch {
                Log.error("Failed queued message \(id.prefix(8))… not saved: \(error)", category: "ChatViewModel")
            }
        }
        // These rows bypass MessagePersistenceService.saveMessage, so the preview needs refreshing
        // here too — otherwise the list keeps showing an older message than the transcript does.
        if queuedMessages.contains(where: { $0.placeholderId == nil }) {
            MessagePersistenceService.refreshPreview(ofChat: conversation.chatId)
        }
        queuedMessages.removeAll()
    }

    // MARK: - Text message

    /// Build a QuotedMessage for a reply, or nil. Shared by text and media sends.
    func buildQuoted(replyTo: TranscriptRow?, replyToContentOverride: String?) -> Shared_Proto_Messaging_V1_QuotedMessage? {
        guard let reply = replyTo else { return nil }
        var quoted = Shared_Proto_Messaging_V1_QuotedMessage()
        quoted.messageID = reply.id
        // A sticker has no text form, so the quote carries what the chat list shows for it.
        let stickerLine = reply.stickerReference.map {
            "\($0.emoji) \(NSLocalizedString("sticker", comment: ""))"
        }
        ReplyPreviewPayload.projecting(
            originalContent: reply.legacyBody,
            textOverride: replyToContentOverride ?? stickerLine
        )?.apply(to: &quoted)
        return quoted
    }

    /// - Parameter wirePlaintext: pre-serialized `MessageContent` for the wire (used by
    ///   media to send the binary `.mediaAlbum` proto). When nil, a `.text` MessageContent
    ///   is built from `text`. Local row may use CTM1 `storagePayload`; multi-device
    ///   SenderSync uses the same wire `plaintextData` (not display JSON) — C1c.
    @discardableResult
    private func sendTextMessage(
        text: String,
        replyTo: TranscriptRow?,
        replyToContentOverride: String? = nil,
        localThumbnails: [Data] = [],
        wirePlaintext: Data? = nil,
        storagePayload: Data? = nil,
        preflight: TextPreflight? = nil
    ) -> Task<Void, Never>? {
        let recipientId = conversation.peerId
        guard let currentUserId = preflight?.senderId ?? AuthSessionManager.shared.currentUserId else {
            return nil
        }
        do {
            let messageId = UUID().uuidString.lowercased()
            let plaintextData: Data
            if let wirePlaintext {
                plaintextData = wirePlaintext
            } else {
                var textMsg = Shared_Proto_Messaging_V1_TextMessage()
                textMsg.text = text
                if let quoted = buildQuoted(replyTo: replyTo, replyToContentOverride: replyToContentOverride) {
                    textMsg.quoted = quoted
                }
                var content = Shared_Proto_Messaging_V1_MessageContent()
                content.text = textMsg
                guard let d = try? content.serializedData(), !d.isEmpty else {
                    Log.error("Failed to serialize MessageContent proto", category: "ChatViewModel")
                    return nil
                }
                plaintextData = d
            }
            guard !plaintextData.isEmpty else {
                Log.error("Empty wire plaintext", category: "ChatViewModel")
                return nil
            }
            let plan = ChunkedMessageSender.shared.buildPlan(
                plaintext: plaintextData,
                messageId: UUID(uuidString: messageId) ?? UUID()
            )
            guard !plan.payloads.isEmpty else {
                Log.error("Message too large to send", category: "ChatViewModel")
                ErrorRouter.shared.report(.validation(.textTooLarge(currentSize: text.count, maxSize: MessageSizeLimits.maxTextCharacters)))
                return nil
            }
            let message = ChatMessage(
                id: messageId,
                from: currentUserId,
                to: recipientId,
                timestamp: UInt64(Date().timeIntervalSince1970)
            )
            Log.debug("Sending message with ID: \(messageId)", category: "ChatViewModel")
            // Commit the accepted text before starting the task. While preflight owns this row,
            // .sending keeps it out of the retry fetch; after a kill the outbox recovers it.
            let saved = saveMessage(message, decryptedContent: text, isSentByMe: true, status: .sending,
                                    replyTo: replyTo, replyToContentOverride: replyToContentOverride,
                                    localThumbnails: localThumbnails, suiteId: 0,
                                    storagePayload: storagePayload)
            if preflight != nil, !saved { return nil }

            return SendLanes.shared.run(.message, to: recipientId) { [weak self] in
                guard let self else { return }
                if let preflight {
                    let canSend = await preflight.check(recipientId)
                    guard (try? LocalRepositories.messages.message(messageId))?.deliveryStatus == .sending else { return }
                    guard canSend else {
                        self.viewModel?.isInitializingSession = true
                        self.updateMessageStatus(messageId: messageId, status: .queued)
                        self.trackTextWaitingForSession(messageId, recipientId: recipientId, reason: "preflight_failed")
                        self.initializeSession(for: recipientId)
                        return
                    }
                    guard AuthSessionManager.shared.currentUserId == currentUserId else { return }
                }
                Log.info("Sending message via gRPC (direct core path): \(messageId)", category: "ChatViewModel")
                do {
                    // One spend unit for this message to this person: it covers every copy the
                    // pipeline sends — one per device of theirs — because all of them reach one
                    // `recipient_user_id`, which is exactly what the server keys `token_spend_id`
                    // by, so one token pays for all of them.
                    //
                    // Minted unconditionally rather than sized from a device count. Sizing is what
                    // broke it: this site asked `PeerDeviceRegistry`, which only `KeyServiceClient`
                    // writes and which reads 1 for a peer whose second device we learned about from
                    // a bundle fetch elsewhere — so `forEnvelopeCount` returned nil and a two-device
                    // peer cost two tokens a message. Measured 2026-09-11: zero "covered by unit"
                    // lines in 71 spends.
                    //
                    // A unit that ends up covering one envelope costs nothing — the server takes the
                    // identical `redeem_token` path for the first envelope either way — and it is
                    // also what lets `MessageRetryManager` reuse the redemption instead of buying a
                    // second token for the same body.
                    let peerSpendUnit = TokenSpendUnit.forMessage()
                    let report = try await OutboundMessagePipeline.shared.sendToRecipientDevices(
                        purpose: .words,
                        plan: plan,
                        baseMessageId: messageId,
                        senderId: currentUserId,
                        recipientId: recipientId,
                        timestamp: message.timestamp,
                        spendUnit: peerSpendUnit
                    )
                    let aggregated = report.status
                    if let myDeviceId = AuthSessionManager.shared.currentDeviceId, !myDeviceId.isEmpty {
                        // C1c: sync the same wire bytes as the send (MessageContent / pre-KNST),
                        // not display JSON. Coordinator re-applies KNST framing per own device.
                        let wireForSync = plaintextData
                        SendLanes.shared.run(.ownCopy, to: recipientId) {
                            // Our own other devices. The recipient's were all reached by the send
                            // above, or are owed in its report and queued from there.
                            //
                            // One call, because the retry path must make the same one: see
                            // `mirrorOutgoing`.
                            await MultiDeviceSendCoordinator.shared.mirrorOutgoing(
                                wirePlaintext: wireForSync,
                                messageId: messageId,
                                recipientUserId: recipientId,
                                senderUserId: currentUserId,
                                senderDeviceId: myDeviceId,
                                timestamp: message.timestamp
                            )
                        }
                    }
                    // A retry of this message is the same logical message to the same account, so
                    // it must ride on this redemption rather than buy another. Recorded only if a
                    // token was really attached — `remember` ignores an unpaid unit, because there
                    // would be nothing on the server for the retry to be covered by.
                    TokenSpendUnitStore.remember(
                        peerSpendUnit, baseMessageId: messageId, recipientId: recipientId
                    )
                    // Lazy grandfathering: the first time we write to a peer who has no intake key
                    // of ours, hand them one. After this their envelopes to us stop buying tokens —
                    // including the delivery receipt for this very message, which is 36–38% of the
                    // bill on its own. Off the send path, because a control envelope must not delay
                    // the bubble the user is watching.
                    if OutboundSessionService.peerNeedsOurContactCard(recipientId) {
                        Task {
                            await OutboundSessionService.shared.sendContactCard(to: recipientId)
                        }
                    }
                    let deliveryStatus = aggregated.deliveryStatus
                    let ecStr = aggregated.errorCode.isEmpty ? "" : " errorCode=\(aggregated.errorCode)"
                    let raStr = aggregated.retryAfterMs > 0 ? " retryAfterMs=\(aggregated.retryAfterMs)" : ""
                    let traceTag = aggregated.attemptId.isEmpty ? "" : " attemptId=\(aggregated.attemptId.prefix(8))"
                    // The status is `SendMessageResponse.deliveryStatus`, shared with every retry;
                    // what follows is what only the first send does with it.
                    switch aggregated.status.lowercased() {
                    case "blocked":
                        Log.error("Message blocked by recipient — suppressing retry for \(messageId)\(traceTag)", category: "ChatViewModel")
                    case "failed":
                        // A refused ciphertext names the ratchet that wrote it — ours to retire.
                        // Until 2026-09-27 the peer was sent an END_SESSION.
                        if CiphertextRefusal.retireIfRefused(report, messageId: messageId, recipientId: recipientId, trace: traceTag) {
                            break
                        }
                        if aggregated.retryable {
                            Log.error("Server rejected message \(messageId): retryable=true\(ecStr)\(raStr)\(traceTag) — queued for retry", category: "ChatViewModel")
                        } else {
                            Log.error("Server rejected message \(messageId): retryable=false\(ecStr)\(traceTag)", category: "ChatViewModel")
                        }
                    default:
                        if aggregated.isUnknownStatus {
                            Log.info("Unknown server status: \(aggregated.status), using .sent\(traceTag)", category: "ChatViewModel")
                        }
                    }
                    if let serverOrderKey = aggregated.serverOrderKey {
                        self.persistenceService.updateServerOrder(
                            messageId: messageId,
                            serverOrderKey: serverOrderKey,
                            in: self.viewContext
                        )
                    }
                    Log.info("Updating message status from sending → \(deliveryStatus) for \(messageId)\(traceTag)", category: "ChatViewModel")
                    self.updateMessageStatus(messageId: messageId, status: deliveryStatus)
                    Log.info("Message sent via gRPC: \(messageId) status=\(aggregated.status)\(ecStr)\(traceTag)", category: "ChatViewModel")
                    SessionActivityTracker.shared.recordActivity(for: recipientId)
                } catch let blocked as StealthDowngradeBlocked {
                    // Stealth on but could not seal — NEVER downgrade to identified. Queue and nudge
                    // the recipient bundle/IK so a later retry can seal.
                    Log.info("Stealth: send blocked (\(blocked.reason)) — queueing \(messageId.prefix(8))…, will retry when sealable", category: "ChatViewModel")
                    self.updateMessageStatus(messageId: messageId, status: .queued)
                    SessionLifecycleController.shared.reestablishSessionForQueuedOutbound(to: recipientId)
                } catch {
                    let isRetryableTransportFailure = SendFailure.isRetryableTransport(error)
                    if let networkError = error as? NetworkError,
                       case .serverError(let message, let responseBody) = networkError {
                        Log.error("Failed to send message via gRPC: \(message)\nResponse: \(responseBody ?? "empty")", category: "ChatViewModel")
                    } else if let rpcError = error as? RPCError {
                        Log.error("SendMessage gRPC error: code=\(rpcError.code), message=\(rpcError.message)", category: "ChatViewModel")
                    } else {
                        Log.error("Failed to send message: \(error)", category: "ChatViewModel")
                    }
                    if isRetryableTransportFailure {
                        Log.info("Transport failure — queueing \(messageId.prefix(8))… for safe retry", category: "ChatViewModel")
                        self.updateMessageStatus(messageId: messageId, status: .queued)
                    } else {
                        // The message says it failed — its mark and its retry — so no toast says
                        // it again (TODO 128: one failure, one signal). Its copies stay held:
                        // no server refused them, and a retry sends the same bytes.
                        self.updateMessageStatus(messageId: messageId, status: .failed)
                    }
                }
            }
        }
    }

    // MARK: - Media messages

    /// True when the photo is in the outbox.
    private func stagePhoto(
        _ attachment: MediaAttachment,
        caption: String,
        replyTo: TranscriptRow?,
        replyToContentOverride: String?,
        currentUserId: String,
        session: LocalStoreSession
    ) -> Bool {
        do {
            let photo = try MediaManager.preparePhoto(attachment)
            let template = MediaWireCodec.albumContent(
                mediaList: [photo.descriptor()],
                caption: caption,
                quoted: buildQuoted(replyTo: replyTo, replyToContentOverride: replyToContentOverride)
            ).mediaAlbum
            let items = [MessagePersistenceService.UploadPlaceholderItem(
                thumbnail: attachment.displayImage.flatMap { MediaManager.shared.generateThumbnail(from: $0) },
                mimeType: photo.mimeType
            )]
            let row = MessagePersistenceService.uploadPlaceholder(
                id: PendingUploads.newPlaceholderId(), fromUserId: currentUserId, toUserId: conversation.peerId,
                caption: caption, items: items, replyTo: replyTo, replyToContentOverride: replyToContentOverride,
                chatId: conversation.chatId
            )
            guard try session.store.stagePhotoUpload(
                placeholder: row.local, photo: photo.bytes, albumTemplate: template.serializedData()
            ) else {
                ErrorRouter.shared.report(.unknown(detail: "photo outbox could not stage for this chat"))
                return false
            }
            MessagePersistenceService.storeUploadThumbnails(items, for: row.id)
            MessagePersistenceService.refreshPreview(ofChat: row.chatId)
            Log.info("Staged photo \(row.id.prefix(8))… before upload", category: "PhotoOutbox")
            DurablePhotoUploads.shared.start(row.id, session: session, currentUserId: currentUserId)
            return true
        } catch {
            ErrorRouter.shared.report(error, context: "staging photo")
            return false
        }
    }

    func sendMediaMessage(
        attachments: [MediaAttachment],
        caption: String,
        replyTo: TranscriptRow?,
        replyToContentOverride: String? = nil
    ) {
        let recipientId = conversation.peerId
        guard let currentUserId = AuthSessionManager.shared.currentUserId else {
            Log.error("No recipient/user ID for media message", category: "ChatViewModel")
            ErrorRouter.shared.report(.unknown(detail: "media send with no recipient or no account"))
            return
        }
        let placeholderId = PendingUploads.newPlaceholderId()
        // One placeholder cell per attachment: the album grid the send will become, visible
        // from the first frame rather than after the upload finishes.
        let placeholderItems = attachments.map { attachment in
            MessagePersistenceService.UploadPlaceholderItem(
                thumbnail: attachment.displayImage.flatMap { MediaManager.shared.generateThumbnail(from: $0) },
                mimeType: attachment.mimeType,
                presentation: attachment.presentation
            )
        }
        persistenceService.savePlaceholderMessage(
            id: placeholderId,
            fromUserId: currentUserId,
            toUserId: recipientId,
            caption: caption,
            items: placeholderItems,
            replyTo: replyTo,
            replyToContentOverride: replyToContentOverride,
            chatId: conversation.chatId,
            in: viewContext
        )
        pendingUploads.store(.init(
            attachments: attachments, fileURLs: [], caption: caption, replyTo: replyTo), for: placeholderId)
        MediaUploadProgressTracker.shared.set(0, for: placeholderId)
        Log.info("Uploading \(attachments.count) image(s) (placeholder \(placeholderId.prefix(8))…)", category: "ChatViewModel")
        pendingUploads.run(placeholderId) { [mediaUploadManager] in
            try await mediaUploadManager.uploadMediaAndBuildContent(
                attachments: attachments,
                caption: caption,
                recipientId: recipientId,
                onProgress: { fraction in
                    Task { @MainActor in MediaUploadProgressTracker.shared.set(fraction, for: placeholderId) }
                }
            )
        } send: { [self] result in
            // Binary wire: send the album as a protobuf `.mediaAlbum` MessageContent.
            // Local display stays the JSON (`result.messageContent`) so the view layer
            // and multi-device sync are unchanged.
            let wireContent = MediaWireCodec.albumContent(
                mediaList: result.mediaList,
                caption: caption,
                quoted: buildQuoted(replyTo: replyTo, replyToContentOverride: replyToContentOverride)
            )
            let wirePlaintext = try? wireContent.serializedData()
            // Local row: CTM1 media album (proto bytes) — not base64 JSON (E1).
            let localPayload = LocalMessagePayload.encodeMediaAlbum(wireContent.mediaAlbum)
            sendTextMessage(
                text: result.messageContent,
                replyTo: replyTo,
                replyToContentOverride: replyToContentOverride,
                localThumbnails: result.thumbnails,
                wirePlaintext: wirePlaintext,
                storagePayload: localPayload
            )
        } failed: { [self] error in
            Log.error("Media upload failed: \(error.localizedDescription) | raw: \(error)", category: "ChatViewModel")
            // The placeholder shows the failure and its retry; no toast besides.
            updateMessageStatus(messageId: placeholderId, status: .failed)
        }
    }

    func sendVoiceMessage(
        url: URL,
        duration: TimeInterval,
        waveform: [Float],
        replyTo: TranscriptRow? = nil,
        replyToContentOverride: String? = nil
    ) {
        guard mayWrite() else { return }
        let recipientId = conversation.peerId
        guard let currentUserId = AuthSessionManager.shared.currentUserId else {
            Log.error("No recipient/user ID for voice message", category: "ChatViewModel")
            return
        }
        let placeholderId = PendingUploads.newPlaceholderId()
        persistenceService.saveVoicePlaceholderMessage(
            id: placeholderId,
            fromUserId: currentUserId,
            toUserId: recipientId,
            duration: duration,
            waveform: waveform,
            replyTo: replyTo,
            replyToContentOverride: replyToContentOverride,
            chatId: conversation.chatId,
            in: viewContext
        )
        pendingUploads.store(.init(
            voice: .init(url: url, duration: duration, waveform: waveform), replyTo: replyTo), for: placeholderId)
        pendingUploads.run(placeholderId) {
            try await MediaManager.shared.uploadAudio(url, duration: duration, waveform: waveform, for: recipientId)
        } send: { [self] voiceContent in
            let wireContent = MediaWireCodec.voiceMessageContent(
                from: voiceContent,
                quoted: buildQuoted(replyTo: replyTo, replyToContentOverride: replyToContentOverride)
            )
            let storagePayload = LocalMessagePayload.storagePayload(forWireContent: wireContent)
            let displayJSON = MediaWireCodec.voiceJSON(from: wireContent.voice)
                ?? (try? JSONEncoder().encode(voiceContent)).flatMap { String(data: $0, encoding: .utf8) }
                ?? ""
            try? FileManager.default.removeItem(at: url)
            sendTextMessage(
                text: displayJSON,
                replyTo: replyTo,
                replyToContentOverride: replyToContentOverride,
                wirePlaintext: try? wireContent.serializedData(),
                storagePayload: storagePayload
            )
        } failed: { [self] error in
            Log.error("Voice upload failed: \(error.localizedDescription)", category: "ChatViewModel")
            // The placeholder shows the failure and its retry; no toast besides.
            updateMessageStatus(messageId: placeholderId, status: .failed)
        } abandoned: {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func sendFileMessage(
        fileURLs: [URL],
        caption: String,
        replyTo: TranscriptRow?,
        replyToContentOverride: String? = nil
    ) {
        let recipientId = conversation.peerId
        guard let currentUserId = AuthSessionManager.shared.currentUserId else {
            return
        }
        let placeholderId = PendingUploads.newPlaceholderId()
        persistenceService.savePlaceholderMessage(
            id: placeholderId,
            fromUserId: currentUserId,
            toUserId: recipientId,
            caption: caption,
            items: fileURLs.map {
                MessagePersistenceService.UploadPlaceholderItem(
                    fileName: $0.lastPathComponent,
                    fileSize: (try? MessageValidator.size(of: $0)).flatMap { $0 }.map(Int.init)
                )
            },
            replyTo: replyTo,
            replyToContentOverride: replyToContentOverride,
            chatId: conversation.chatId,
            in: viewContext
        )
        pendingUploads.store(.init(
            attachments: [], fileURLs: fileURLs, caption: caption, replyTo: replyTo), for: placeholderId)
        // A percentage, as images have: a spinner alone said nothing about an 11 MB track, and
        // on macOS it stopped turning when the row was drawn again after the chat was reopened
        // (2026-10-14) — the upload looked dead while it ran.
        MediaUploadProgressTracker.shared.set(0, for: placeholderId)
        Log.info("Uploading \(fileURLs.count) file(s) (placeholder \(placeholderId.prefix(8))…)", category: "ChatViewModel")
        pendingUploads.run(placeholderId) { [mediaUploadManager] in
            try await mediaUploadManager.uploadFilesAndBuildContent(
                urls: fileURLs,
                caption: caption,
                for: recipientId,
                onProgress: { fraction in
                    Task { @MainActor in MediaUploadProgressTracker.shared.set(fraction, for: placeholderId) }
                }
            )
        } send: { [self] result in
            let wireContent = MediaWireCodec.fileAlbumContent(
                mediaList: result.mediaList,
                caption: caption
            )
            let wirePlaintext = try? wireContent.serializedData()
            let storagePayload = LocalMessagePayload.storagePayload(forWireContent: wireContent)
            sendTextMessage(
                text: result.messageContent,
                replyTo: replyTo,
                replyToContentOverride: replyToContentOverride,
                wirePlaintext: wirePlaintext,
                storagePayload: storagePayload
            )
        } failed: { [self] error in
            Log.error("File upload failed: \(error.localizedDescription)", category: "ChatViewModel")
            // The placeholder shows the failure and its retry; no toast besides.
            updateMessageStatus(messageId: placeholderId, status: .failed)
        }
    }

    // MARK: - Sticker

    /// A sticker is sent the way text is: one `MessageContent`, one session send. Nothing is
    /// uploaded — the pack is public and the recipient fetches it by hash — so there is no
    /// placeholder and no upload task, and the reference is stored typed (CTM1 `messageContent`),
    /// never as a JSON shape in the text.
    func sendSticker(_ ref: StickerReference, replyTo: TranscriptRow? = nil) {
        guard mayWrite() else { return }
        var content = Shared_Proto_Messaging_V1_MessageContent()
        content.sticker = ref.wire
        guard let wirePlaintext = try? content.serializedData(), !wirePlaintext.isEmpty else {
            Log.error("Failed to serialize sticker MessageContent", category: "ChatViewModel")
            return
        }
        try? StickerPackStore.default().recordUsed(ref)
        sendTextMessage(
            text: "",
            replyTo: replyTo,
            wirePlaintext: wirePlaintext,
            storagePayload: LocalMessagePayload.storagePayload(forWireContent: content)
        )
    }

    // MARK: - Reaction

    /// Optimistic apply, then the same pipeline as `editMessage`. Never a chat row.
    /// Double-tap likes pass the core's `reactionLike()`.
    func sendReaction(_ message: TranscriptRow, emoji: String) {
        guard mayWrite() else { return }
        let recipientId = conversation.peerId
        guard let currentUserId = AuthSessionManager.shared.currentUserId else { return }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        guard let (plan, previous) = Reactions.tap(
            targetMessageId: message.id,
            reactorUserId: currentUserId,
            emoji: emoji,
            nowMs: nowMs
        ) else { return }
        // What the menu row learns from. Taking a reaction off is not a use of it.
        if case .add(let added) = plan.incoming {
            ReactionQuickSetStore.shared.record(added)
        }
        guard let payload = ReactionWire.encode(plan) else {
            Reactions.restoreLocal(
                targetMessageId: plan.targetMessageId,
                reactorUserId: currentUserId,
                previous: previous,
                nowMs: plan.timestampMs
            )
            ErrorRouter.shared.report(.said(UserText("reaction_failed")))
            return
        }

        Task { [weak self] in
            guard self != nil else { return }
            do {
                let actionId = UUID().uuidString.lowercased()
                let chunkPlan = ChunkedMessageSender.shared.buildPlan(
                    plaintext: payload,
                    messageId: UUID(uuidString: actionId) ?? UUID()
                )
                // Waits for the route and tries once more after a transport failure (todo 320).
                let report = try await ActionSend.whenRouted(
                    waitForRoute: { await VeilTunnelWait.untilRouted() },
                    isRetryable: SendFailure.isRetryableTransport
                ) {
                    try await OutboundMessagePipeline.shared.sendToRecipientDevices(
                        purpose: .words,
                        plan: chunkPlan,
                        baseMessageId: actionId,
                        senderId: currentUserId,
                        recipientId: recipientId,
                        timestamp: UInt64(Date().timeIntervalSince1970)
                    )
                }

                guard Reactions.settle(
                    plan, previous: previous, reactorUserId: currentUserId, acceptedBy: report.accepted
                ) else {
                    ErrorRouter.shared.report(.said(UserText("reaction_failed")))
                    return
                }

                if let myDeviceId = AuthSessionManager.shared.currentDeviceId, !myDeviceId.isEmpty {
                    let now = UInt64(Date().timeIntervalSince1970)
                    // A reaction or edit is as much a per-device fact as a message: a device
                    // that never sees it renders the transcript differently from its siblings.
                    await MultiDeviceSendCoordinator.shared.mirrorOutgoing(
                        wirePlaintext: payload,
                        messageId: actionId,
                        recipientUserId: recipientId,
                        senderUserId: currentUserId,
                        senderDeviceId: myDeviceId,
                        timestamp: now
                    )
                }
            } catch is StealthDowngradeBlocked {
                Log.info(
                    "Stealth: reaction send blocked (cannot seal) — rolling back \(message.id.prefix(8))…",
                    category: "ChatSendCoordinator"
                )
                Reactions.settle(plan, previous: previous, reactorUserId: currentUserId, acceptedBy: nil)
                ErrorRouter.shared.report(.said(UserText("reaction_failed")))
            } catch {
                Reactions.settle(plan, previous: previous, reactorUserId: currentUserId, acceptedBy: nil)
                ErrorRouter.shared.report(.said(UserText("reaction_failed")))
            }
        }
    }

    // MARK: - Edit

    func editMessage(_ message: TranscriptRow, newText: String, editingBinding: @escaping () -> Void) {
        guard mayWrite() else { return }
        let recipientId = conversation.peerId
        guard let currentUserId = AuthSessionManager.shared.currentUserId else { return }
        // The text stays in the composer until the server has the edit, so the button can be
        // pressed again meanwhile.
        guard editsInFlight.insert(message.id).inserted else { return }
        // For a media message, editing the caption must rebuild the album (binary wire +
        // local JSON) — sending plain text would replace the descriptor and destroy the media.
        // Read legacyBody here (current actor) before hopping onto the Task.
        let storedPayload = MessageDisplayCache.shared.payloadData(messageId: message.id)
        let mediaEdit = MediaWireCodec.editedCaptionPayload(storedPlaintext: storedPayload, newCaption: newText)
        Task { [weak self] in
            guard let self else { return }
            defer { editsInFlight.remove(message.id) }
            do {
                let localContent: String
                let storagePayload: Data?
                if let mediaEdit {
                    localContent = mediaEdit.displayPreview
                    storagePayload = mediaEdit.storagePayload
                } else {
                    localContent = newText
                    storagePayload = nil
                }
                // Use modern edit (MessageContent.edit) so it goes through the normal send path
                // and can use stealth when enabled.
                var editMsg = Shared_Proto_Messaging_V1_EditMessage()
                editMsg.targetMessageID = message.id
                var textMsg = Shared_Proto_Messaging_V1_TextMessage()
                textMsg.text = newText
                editMsg.newText = textMsg
                var content = Shared_Proto_Messaging_V1_MessageContent()
                content.edit = editMsg
                guard let editPayload = try? content.serializedData() else {
                    ErrorRouter.shared.report(.said(UserText("edit_message_failed")))
                    return
                }

                let editActionId = UUID().uuidString.lowercased()
                let plan = ChunkedMessageSender.shared.buildPlan(plaintext: editPayload, messageId: UUID(uuidString: editActionId) ?? UUID())

                // Waits for the route and tries once more after a transport failure (todo 320).
                _ = try await ActionSend.whenRouted(
                    waitForRoute: { await VeilTunnelWait.untilRouted() },
                    isRetryable: SendFailure.isRetryableTransport
                ) {
                    try await OutboundMessagePipeline.shared.sendToRecipientDevices(
                        purpose: .words,
                        plan: plan,
                        baseMessageId: editActionId,
                        senderId: currentUserId,
                        recipientId: recipientId,
                        timestamp: UInt64(Date().timeIntervalSince1970)
                    )
                }

                if let myDeviceId = AuthSessionManager.shared.currentDeviceId, !myDeviceId.isEmpty {
                    // Our other devices show the edited text too (`IncomingEdit`).
                    await MultiDeviceSendCoordinator.shared.mirrorOutgoing(
                        wirePlaintext: editPayload,
                        messageId: editActionId,
                        recipientUserId: recipientId,
                        senderUserId: currentUserId,
                        senderDeviceId: myDeviceId,
                        timestamp: UInt64(Date().timeIntervalSince1970)
                    )
                }

                let editedDate = Date()
                persistenceService.updateMessageContent(
                    messageId: message.id,
                    newContent: localContent,
                    isEdited: true,
                    editedAt: editedDate,
                    storagePayload: storagePayload,
                    in: viewContext
                )
                editingBinding()
            } catch is StealthDowngradeBlocked {
                // Stealth on but the edit could not be sealed — fail closed, never send identified.
                Log.info("Stealth: edit send blocked (cannot seal) — not downgrading for \(message.id.prefix(8))…", category: "ChatSendCoordinator")
                ErrorRouter.shared.report(.said(UserText("edit_message_failed")))
            } catch {
                Log.error("Edit not sent for \(message.id.prefix(8))…: \(error)", category: "ChatSendCoordinator")
                ErrorRouter.shared.report(.said(UserText("edit_message_failed")))
            }
        }
    }

    // MARK: - Retry

    func retryMessage(_ message: TranscriptRow) {
        guard mayWrite() else { return }
        if DurablePhotoUploads.shared.retryIfPending(message.id) { return }
        if let payload = pendingUploads.take(message.id) {
            persistenceService.deleteMessage(id: message.id, in: viewContext)
            if let voice = payload.voice {
                sendVoiceMessage(
                    url: voice.url, duration: voice.duration, waveform: voice.waveform, replyTo: payload.replyTo)
            } else if !payload.attachments.isEmpty {
                sendMediaMessage(attachments: payload.attachments, caption: payload.caption, replyTo: payload.replyTo)
            } else {
                sendFileMessage(fileURLs: payload.fileURLs, caption: payload.caption, replyTo: payload.replyTo)
            }
            return
        }
        let recipientId = conversation.peerId
        retryManager.retryMessage(
            message,
            recipientId: recipientId,
            onError: { [weak self] error in
                guard let self else { return }
                if error == "payload_expired" {
                    // Text only: a media row's body would go out as a bubble of JSON.
                    guard let text = message.plainText, !text.isEmpty else { return }
                    Log.info("Retry: payload expired — sending '\(text.prefix(20))…' as fresh message", category: "ChatViewModel")
                    // Remove the orphaned failed placeholder before re-sending under a new
                    // message ID — otherwise the original lingers and the chat shows two
                    // bubbles for one delivered message (mirrors the media-retry path above).
                    self.persistenceService.deleteMessage(id: message.id, in: self.viewContext)
                    self.sendTextMessage(text: text, replyTo: nil)
                } else {
                    // The message keeps its failed mark and its retry; no toast besides.
                    Log.error("Retry of \(message.id.prefix(8))… failed: \(error)", category: "ChatViewModel")
                }
            }
        )
    }

    // MARK: - Persistence helpers

    @discardableResult
    private func saveMessage(
        _ message: ChatMessage,
        decryptedContent: String,
        isSentByMe: Bool,
        status: DeliveryStatus,
        replyTo: TranscriptRow? = nil,
        replyToContentOverride: String? = nil,
        localThumbnails: [Data] = [],
        suiteId: UInt16,
        storagePayload: Data? = nil
    ) -> Bool {
        do {
            _ = try persistenceService.saveMessage(
                message,
                decryptedContent: decryptedContent,
                isSentByMe: isSentByMe,
                status: status,
                chatId: conversation.chatId,
                replyTo: replyTo,
                replyToContentOverride: replyToContentOverride,
                localThumbnails: localThumbnails,
                suiteId: suiteId,
                storagePayload: storagePayload,
                in: viewContext
            )
            return true
        } catch {
            Log.error("Failed to save message: \(error.localizedDescription)", category: "ChatViewModel")
            return false
        }
    }

    private func updateMessageStatus(messageId: String, status: DeliveryStatus) {
        persistenceService.updateMessageStatus(messageId: messageId, status: status, in: viewContext)
    }
}

/// What a thrown send error says about the message: only whether to queue it. A refusal by the
/// server arrives as a response, not an error, and is judged where the response is read.
enum SendFailure {
    /// What a send that threw leaves the message as: queued when the path failed, failed
    /// otherwise. Every send and retry path answers through this, so they cannot disagree. The
    /// decision is the core's (construct-rules `send_failure`), one for every client: Android
    /// marked every failure failed until 2026-11-10. This only says what kind of failure it was.
    static func status(after error: Error) -> DeliveryStatus {
        switch afterSendFailure(failure: kind(of: error)) {
        case .queued: return .queued
        case .failed: return .failed
        }
    }

    /// The send never got an answer: the path, not the message, failed, and the same ciphertext
    /// goes out again once there is a path.
    static func isRetryableTransport(_ error: Error) -> Bool {
        status(after: error) == .queued
    }

    /// The failure as the core's rule takes it: no answer at all, or a gRPC status.
    static func kind(of error: Error) -> SendFailureKind {
        // VEIL `on` with the tunnel still coming up: nothing went wrong with the message, it waits
        // for the tunnel (2026-10-14: a send in those seconds was marked failed and its payload
        // dropped).
        if error is VeilTunnelNotUp { return .noAnswer }
        // Our own deadline: no answer in time.
        if error is GRPCClientError { return .noAnswer }
        if let rpcError = error as? RPCError { return .status(code: UInt32(rpcError.code.rawValue)) }
        // The client the call went to was stopped under it — a route change or a relay rotation
        // replaced the channel mid-send (TODO 165, build 745: `clientIsStopped`, then three
        // retries with nothing to send).
        if let runtimeError = error as? RuntimeError {
            switch runtimeError.code {
            case .clientIsStopped, .transportError: return .noAnswer
            default: return .status(code: unknownStatus)
            }
        }
        if let networkError = error as? NetworkError {
            switch networkError {
            case .connectionFailed, .disconnected, .notConnected: return .noAnswer
            default: return .status(code: unknownStatus)
            }
        }
        return .status(code: unknownStatus)
    }

    /// gRPC `UNKNOWN`: an error that is neither a missing answer nor a status — the message's, so
    /// it fails, as before the rule moved.
    private static let unknownStatus: UInt32 = 2
}

