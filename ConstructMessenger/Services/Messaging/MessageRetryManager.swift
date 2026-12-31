import Foundation
import CoreData
import os.log
import GRPCCore
import SwiftProtobuf

/// Manages message retry logic for failed and queued messages
@MainActor
class MessageRetryManager {

    static let shared = MessageRetryManager()

    private let messageQueueManager = MessageQueueManager.shared

    // MARK: - Route

    /// Peers whose queue waits for a route (todo 320, `RouteWaitGate`).
    private var routeWait = RouteWaitGate()

    /// Whether a send can leave now: the tunnel is up, or the mode may go direct. The same test
    /// `GRPCChannelManager` refuses a channel on (`VeilTunnelNotUp`).
    private static let liveIsRouted: () -> Bool = {
        GRPCChannelManager.shared.veilProxyPort() != nil || VeilProxyStore.loadMode().allowsDirectPath
    }
    private static let liveWaitForRoute: () async -> Bool = { await VeilTunnelWait.untilRouted() }
    private var isRouted = MessageRetryManager.liveIsRouted
    private var waitForRoute = MessageRetryManager.liveWaitForRoute

    /// Whether the send can go now. If not, one wait per peer drains [peer]'s queue when the route
    /// is back, and the caller leaves the rows as they are.
    private func admitted(peer recipientId: String, chatId: String, currentUserId: String) -> Bool {
        let admission = routeWait.admit(recipientId, routed: isRouted())
        if admission == .startWaiting {
            Log.info("Queue for \(recipientId.prefix(8))… waits for the route — VEIL on, no tunnel", category: "MessageRetryManager")
            Task { [weak self] in
                guard let self else { return }
                let routed = await self.waitForRoute()
                self.routeWait.finished(recipientId)
                guard routed else {
                    Log.info("Queue for \(recipientId.prefix(8))…: no route within the wait — left queued for the next trigger", category: "MessageRetryManager")
                    return
                }
                self.sendQueuedMessages(inChat: chatId, recipientId: recipientId, currentUserId: currentUserId)
            }
        }
        return admission.sendsNow
    }

#if DEBUG
    /// Tests: the route as given, and a wait that ends when the test says; nil puts the live
    /// ones back.
    func useRouteForTesting(isRouted: (() -> Bool)?, waitForRoute: (() async -> Bool)?) {
        self.isRouted = isRouted ?? Self.liveIsRouted
        self.waitForRoute = waitForRoute ?? Self.liveWaitForRoute
        routeWait = RouteWaitGate()
    }
#endif
    
    // MARK: - Single Message Retry
    
    /// Retry sending a failed or queued message
    /// - Parameters:
    ///   - message: Message to retry
    ///   - recipientId: Recipient user ID
    ///   - onError: Callback for error messages
    func retryMessage(
        _ message: TranscriptRow,
        recipientId: String,
        onError: @escaping (String) -> Void
    ) {
        // Retry for failed or queued messages
        guard message.canRetry || message.deliveryStatus == .queued else {
            Log.info("Message cannot be retried", category: "MessageRetryManager")
            return
        }

        // Ensure decrypted content exists before proceeding
        guard !MessageDisplayCache.shared.payloadData(messageId: message.id).isEmpty else {
            Log.error("Cannot retry - no decrypted content", category: "MessageRetryManager")
            return
        }

        // No route: the tap is kept, not spent. The row waits as queued and goes with its chat's
        // queue when the route is back (build 782: five taps in a tunnel outage, each one an
        // attempt that failed at once).
        if !isRouted(), let currentUserId = AuthSessionManager.shared.currentUserId {
            if message.deliveryStatus != .queued { recordOutcome(message.id, .queued) }
            _ = admitted(peer: recipientId, chatId: message.chatId, currentUserId: currentUserId)
            return
        }

        // One more attempt, counted in the store, and the row back to sending.
        let attempt = markAttempt(message.id)
        Log.info("Retrying message \(message.id.prefix(8))... (attempt \(attempt.map(String.init) ?? "?"))", category: "MessageRetryManager")

        let id = message.id
        let senderId = message.fromUserId
        Task { [weak self] in
            guard let self else { return }
            switch await self.sendAgain(id, recipientId: recipientId, senderId: senderId) {
            case .nothingToSend: onError("payload_expired")
            case .ended(.failed): onError("not sent")
            case .ended, .gone: break
            }
        }
    }

    // MARK: - Sending a message again

    private enum Again {
        case ended(DeliveryStatus)
        /// Failed: no copy is held and there is nothing to encrypt again from.
        case nothingToSend
        /// The message was deleted meanwhile.
        case gone
    }

    /// Send a queued or failed message again, to every device of `recipientId`, and write what came
    /// of it. Each device gets what is held of its copy, as it was encrypted; a device with nothing
    /// held gets the message encrypted under the current session (`HeldCopyDelivery`).
    ///
    /// The frames carry the message's own id, encrypted again or not: the recipient stores the row
    /// under it, so edits and receipts keep their reference.
    private func sendAgain(_ messageId: String, recipientId: String, senderId: String) async -> Again {
        guard let message = try? LocalRepositories.messages.message(messageId) else {
            Log.error("Retry: \(messageId.prefix(8))… vanished before it was sent", category: "MessageRetryManager")
            return .gone
        }
        guard CryptoManager.shared.hasSessionWithAnyDevice(ofPeer: recipientId) else {
            // The session went between the trigger and here: its opening drains the queue.
            recordOutcome(messageId, .queued)
            SessionLifecycleController.shared.reestablishSessionForQueuedOutbound(to: recipientId)
            return .ended(.queued)
        }
        let plaintext = Self.recoverWirePlaintext(for: message)
        guard Self.canSendAgain(
            contentType: message.contentType,
            hasPlaintext: plaintext != nil,
            isHeld: Self.isHeld(messageId, forAnyDeviceOf: recipientId)
        ) else {
            // Which of the two it lacks, never the content (TODO 165).
            Log.error("Retry: \(messageId.prefix(8))… has no copy held and cannot be encrypted again — failing (contentType=\(message.contentType), plaintext=\(plaintext != nil), body=\(message.body.count)B, display=\(message.payload.displayString.count)ch)", category: "MessageRetryManager")
            recordOutcome(messageId, .failed)
            return .nothingToSend
        }

        let e2eId = UUID(uuidString: messageId) ?? UUID()
        let plan = plaintext.map { ChunkedMessageSender.shared.buildPlan(plaintext: $0, messageId: e2eId) }
            ?? ChunkedMessagePlan(messageId: e2eId, payloads: [], originalLength: 0)
        let status: DeliveryStatus
        do {
            let report = try await OutboundMessagePipeline.shared.sendToRecipientDevices(
                purpose: .words,
                plan: plan,
                baseMessageId: messageId,
                senderId: senderId,
                recipientId: recipientId,
                timestamp: UInt64(Date().timeIntervalSince1970),
                // The unit the first send paid, inside the server's window: a retry is the same
                // message to the same account and buys nothing. Nil pays as a first send does.
                spendUnit: TokenSpendUnitStore.paidUnit(baseMessageId: messageId, recipientId: recipientId)
            )
            status = report.status.deliveryStatus
            CiphertextRefusal.retireIfRefused(report, messageId: messageId, recipientId: recipientId)
            guard recordOutcome(messageId, status, orderKey: report.status.serverOrderKey) else { return .gone }
            Log.info("Retry of \(messageId.prefix(8))… ended \(status)\(report.status.errorCode.isEmpty ? "" : " errorCode=\(report.status.errorCode)")\(report.status.retryAfterMs > 0 ? " retryAfterMs=\(report.status.retryAfterMs)" : "")", category: "MessageRetryManager")
        } catch is StealthDowngradeBlocked {
            Log.info("Retry: \(messageId.prefix(8))… cannot be sealed — queued, nudging bundle fetch", category: "MessageRetryManager")
            guard recordOutcome(messageId, .queued) else { return .gone }
            SessionLifecycleController.shared.reestablishSessionForQueuedOutbound(to: recipientId)
            return .ended(.queued)
        } catch {
            Log.error("Retry of \(messageId.prefix(8))… failed: \(error)", category: "MessageRetryManager")
            let after = SendFailure.status(after: error)
            return recordOutcome(messageId, after) ? .ended(after) : .gone
        }
        // Our own other devices are told here, by the resend itself, not by its callers: each used
        // to make its own call and the single-message retry made none (Desktop log 2026-11-21).
        if status == .sent || status == .delivered {
            await mirrorResend(messageId: messageId, wirePlaintext: plaintext, recipientId: recipientId, senderId: senderId)
        }
        return .ended(status)
    }

    /// Whether a retry has anything to send. Media goes only while a copy of it is held: its album
    /// rebuilds from the row (`recoverWirePlaintext`), but it names uploads the server keeps for a
    /// limited time, and sending them to the peer after that is a decision of its own.
    nonisolated static func canSendAgain(contentType: MessageContentType, hasPlaintext: Bool, isHeld: Bool) -> Bool {
        isHeld || (hasPlaintext && contentType != .media)
    }

    /// Whether a copy of the message is held for a device of `recipientId`.
    private static func isHeld(_ messageId: String, forAnyDeviceOf recipientId: String) -> Bool {
        var devices = Set(SessionAddressing.devices(ofPeer: recipientId).map(\.deviceId))
        if let pinned = SessionAddressing.pinnedDevice(ofPeer: recipientId) { devices.insert(pinned) }
        let now = Date()
        return devices.contains {
            !((try? LocalRepositories.heldCopies.held(messageId: messageId, deviceId: $0, now: now)) ?? []).isEmpty
        }
    }

    // MARK: - Writes

    // Every write here goes through `MessageStore` by id (LOCAL_STORE_MIGRATION_PLAN, messages B2):
    // the status under the store's rule (`DeliveryStatusTransition`), the attempt counted in the
    // store. A `Message` this manager holds is read before it writes and never written itself —
    // after a write it is stale until the view context merges, a run-loop pass later.

    /// The outcome of a send: the status, and the server's order key when it placed the message.
    /// False when the message is gone.
    @discardableResult
    private func recordOutcome(_ id: String, _ status: DeliveryStatus, orderKey: String? = nil) -> Bool {
        messageQueueManager.sendEnded(id, status)
        let store = LocalRepositories.messages
        do {
            guard let message = try store.message(id) else { return false }
            try store.setDeliveryStatus(id, status)
            if let orderKey, try store.setOrderKey(id, orderKey) {
                // Placed, it may no longer be the chat's last message.
                MessagePersistenceService.refreshPreview(ofChat: message.chatId)
            }
            return true
        } catch {
            Log.error("Outcome of \(id.prefix(8))… not written: \(error)", category: "MessageRetryManager")
            return false
        }
    }

    /// One more attempt: counted in the store, and the message back to sending. The new count.
    @discardableResult
    private func markAttempt(_ id: String) -> Int16? {
        let store = LocalRepositories.messages
        do {
            let count = try store.incrementRetryCount(id)
            try store.setDeliveryStatus(id, .sending)
            return count
        } catch {
            Log.error("Attempt on \(id.prefix(8))… not counted: \(error)", category: "MessageRetryManager")
            return nil
        }
    }

    /// Failed, and only the person sends it again: its attempts are spent, so neither the queue nor
    /// the photo outbox picks it up when the suspension is lifted, which may be weeks later.
    static func giveUp(_ id: String) {
        MessageQueueManager.shared.sendEnded(id, .failed)
        let store = LocalRepositories.messages
        do {
            try store.setDeliveryStatus(id, .failed)
            try store.setRetryCount(id, retryCeiling)
        } catch {
            Log.error("\(id.prefix(8))… not marked failed: \(error)", category: "MessageRetryManager")
        }
    }

    /// Whether the attempts of this row are spent, so only the person sends it again.
    static func isGivenUp(_ row: LocalMessage) -> Bool { row.retryCount >= retryCeiling }

    // MARK: - Global Queued Messages Processing

    /// Process queued messages for ALL chats — called from the background service layer
    /// so retry works even when no chat screen is open.
    func processAllQueuedMessages(currentUserId: String) {
        let owed = (try? LocalRepositories.messages.pendingSends(
            inChat: nil, retryCeiling: Self.retryCeiling, limit: .max
        )) ?? []
        guard !owed.isEmpty, let chats = try? LocalRepositories.chats.chats() else { return }
        let chatsOwed = Set(owed.map(\.chatId))
        for chat in chats where chatsOwed.contains(chat.id) {
            sendQueuedMessages(inChat: chat.id, recipientId: chat.peerId, currentUserId: currentUserId)
        }
    }

    /// Drain the chats holding `ids`. What is left for another pass: the messages still queued or
    /// on their way, except where the pass found something only another event can change — no
    /// session (its opening drains the queue) or nothing to send.
    func processQueued(_ ids: Set<String>, currentUserId: String) -> Set<String> {
        var byChat: [String: Set<String>] = [:]
        for id in ids {
            guard let row = try? LocalRepositories.messages.message(id),
                  row.deliveryStatus == .queued || row.deliveryStatus == .sending else { continue }
            byChat[row.chatId, default: []].insert(id)
        }
        var left: Set<String> = []
        for (chatId, rows) in byChat {
            guard let chat = try? LocalRepositories.chats.chat(chatId) else { continue }
            switch sendQueuedMessages(inChat: chatId, recipientId: chat.peerId, currentUserId: currentUserId) {
            case .sending, .waitingForRoute, .nothingOwed: left.formUnion(rows)
            case .noSession, .unsendable, .suspended: break
            }
        }
        return left
    }

    /// `retryCount` below this, a failed message is sent again.
    private static var retryCeiling: Int16 { Int16(clamping: FeatureFlags.maxMessageRetryAttempts) }

    // MARK: - Queued Messages Processing

    /// How one drain of a chat's queue ended: `processQueued` reads it, and a test tells a queue
    /// that waits for the route from one stopped further on.
    enum QueueDrain: Equatable {
        case nothingOwed, suspended, waitingForRoute, noSession, unsendable, sending
    }
    
    /// Send all queued messages for a chat (called when connection is restored)
    /// - Parameters:
    ///   - chatId: The chat to process queued messages for
    ///   - recipientId: Recipient user ID
    ///   - currentUserId: Current user ID
    @discardableResult
    func sendQueuedMessages(
        inChat chatId: String,
        recipientId: String,
        currentUserId: String
    ) -> QueueDrain {
        // Also retry failed messages that haven't exceeded the retry cap (e.g. dropped during VEIL startup window)
        guard let queuedMessages = try? LocalRepositories.messages.pendingSends(
            inChat: chatId, retryCeiling: Self.retryCeiling, limit: .max
        ) else {
            return .nothingOwed
        }

        // Nothing owed, nothing to do. This has to come before the session guard below, which
        // exists to rescue a queue and does not check that there is one.
        //
        // 2026-09-03, Desktop's first minute after being linked: `purged 0 orphaned payload(s),
        // forcing re-establish`, twice. Opening a chat with no session ran a full SESSION_RESET_INIT
        // handshake and two bundle fetches — one prewarm, one for the init, the second consuming a
        // one-time pre-key — for an empty queue. Four of the ten bundle requests that took that
        // device over `BUNDLE_RATE_LIMIT_PER_MIN` came from these two calls, and once the limiter
        // refused, the session could not be rebuilt at all: every later message from the peer
        // arrived with `flags=end_session` and nothing could act on it.
        //
        // A peer we owe nothing needs no session until we write to them, and the write path
        // establishes one. The "zombie session" this rescues is a queue that cannot drain; an
        // empty queue is not one.
        guard !queuedMessages.isEmpty else { return .nothingOwed }

        // Before the session guard. A placeholder has a body and no copy held, so
        // everything below would treat it as a text message — including opening a session for a
        // queue that owes nothing. A launch that already ran the old reset has these at `.queued`.
        let sendable = withoutUploadPlaceholders(queuedMessages)
        guard !sendable.isEmpty else { return .nothingOwed }

        guard SuspendedAccount.allows(.words) else {
            sendable.forEach { Self.giveUp($0.id) }
            Log.info("sendQueuedMessages: the account is suspended — \(sendable.count) message(s) to \(recipientId.prefix(8))… failed", category: "MessageRetryManager")
            return .suspended
        }

        // No route: nothing below can leave, and marking attempts would flip the rows to
        // "sending" only to fail them a moment later. One wait drains them when the route is back.
        guard admitted(peer: recipientId, chatId: chatId, currentUserId: currentUserId) else { return .waitingForRoute }

        // Guard: no live session for this contact.
        //
        // If the crypto core is ready, the absence is real (the "zombie session") and we force an
        // INITIATOR re-establish. We may be the natural RESPONDER for a purely-outbound peer, where
        // prewarm (INITIATOR-only) never fires and no inbound traffic triggers a RESPONDER init —
        // without this nudge the queue would defer forever. We defer THIS tick; the queue is
        // drained again when the session opens. What is held stays held: the peer may be able to
        // read it yet, and what can no longer be sealed is encrypted again then.
        //
        // If the core is NOT ready, hasSession returns false for every contact (startup race);
        // a plain defer is correct — the stream opens once the core is up, and that re-triggers us.
        guard CryptoManager.shared.hasSessionWithAnyDevice(ofPeer: recipientId) else {
            if CryptoManager.shared.isCoreReady {
                Log.info("sendQueuedMessages: no session for \(recipientId.prefix(8))… (core ready) — \(sendable.count) waiting, forcing re-establish", category: "MessageRetryManager")
                SessionLifecycleController.shared.reestablishSessionForQueuedOutbound(to: recipientId)
            } else {
                Log.debug("sendQueuedMessages: no active session for \(recipientId.prefix(8))… and core not ready — deferring", category: "MessageRetryManager")
            }
            return .noSession
        }

        let ids = sendable
            .filter { !$0.body.isEmpty && !UploadPlaceholderBody.isSentinel($0.payload.displayString) }
            .map(\.id)
        guard !ids.isEmpty else {
            // Not one queued row still has its body: none can be sent by this or any later pass,
            // and each renders as an empty bubble besides. Until build 585 this logged and returned
            // on every tick, and the rows stayed "queued", which promises the user a send that
            // cannot happen. `.failed` is the true statement.
            var stranded = 0
            for message in sendable where message.deliveryStatus == .queued {
                if recordOutcome(message.id, .failed) { stranded += 1 }
            }
            Log.info(
                "sendQueuedMessages: nothing sendable for \(recipientId.prefix(8))… — \(stranded) row(s) without a body marked failed",
                category: "MessageRetryManager"
            )
            return .unsendable
        }

        // Up front, so the screen shows progress and the attempt is counted once per pass.
        for id in ids {
            markAttempt(id)
            messageQueueManager.markMessageAsSending(id)
        }
        Log.info("Sending \(ids.count) queued message(s) to \(recipientId.prefix(8))…, one after another", category: "MessageRetryManager")

        // One after another inside a single Task: encryption must not run concurrently for the same
        // recipient, or the ratchet state diverges.
        Task { [weak self] in
            for id in ids {
                _ = await self?.sendAgain(id, recipientId: recipientId, senderId: currentUserId)
            }
        }
        return .sending
    }

    /// Tell our other devices about a message this path just sent. The composer path has always done
    /// this; until 2026-08-30 this one did not, so a message that failed its first attempt and went
    /// on retry reached the peer and none of our devices.
    ///
    /// A row with nothing to rebuild (a legacy media body) says so instead of returning quietly.
    private func mirrorResend(messageId: String, wirePlaintext: Data?, recipientId: String, senderId: String) async {
        guard let wirePlaintext else {
            Log.info("Retry mirror skipped for \(messageId.prefix(8))… — reason=plaintext not reconstructable; other devices will not see it", category: "MessageRetryManager")
            return
        }
        guard let myDeviceId = AuthSessionManager.shared.currentDeviceId, !myDeviceId.isEmpty else {
            Log.info("Retry mirror skipped for \(messageId.prefix(8))… — reason=no device id", category: "MessageRetryManager")
            return
        }
        await MultiDeviceSendCoordinator.shared.mirrorOutgoing(
            wirePlaintext: wirePlaintext,
            messageId: messageId,
            recipientUserId: recipientId,
            senderUserId: senderId,
            senderDeviceId: myDeviceId,
            timestamp: UInt64(Date().timeIntervalSince1970)
        )
    }

    /// The pre-KNST `MessageContent` bytes for a stored row, or nil when they cannot be rebuilt.
    ///
    /// A media row rebuilds from its album: the composer stores exactly the album it sends
    /// (`ChatSendCoordinator`, `encodeMediaAlbum(wireContent.mediaAlbum)`), so wrapping it back in
    /// a `MessageContent` gives the bytes that went out. A media row from before CTM1 (a JSON
    /// body) returns nil. The retry, the mirror and the owed copies (`drainRetryQueue`) all rebuild here.
    /// The type is `@MainActor` for retry UI; this reconstruction is pure on the record and
    /// callable from any queue.
    nonisolated static func recoverWirePlaintext(for message: MessageRecord) -> Data? {
        if message.contentType == .media {
            guard case .mediaAlbum(let body) = message.payload,
                  let album = try? Shared_Proto_Messaging_V1_MediaAlbumMessage(serializedBytes: body),
                  !album.items.isEmpty else { return nil }
            var content = Shared_Proto_Messaging_V1_MessageContent()
            content.mediaAlbum = album
            return try? content.serializedData()
        }
        // A voice note or a sticker row holds the very `MessageContent` that went out
        // (`LocalMessagePayload.storagePayload(forWireContent:)`), quote included. Read through
        // `displayString` below it became a *text* message: a voice note's JSON descriptor as its
        // text, and a sticker — whose display string is empty — nothing at all, so a sticker was
        // never retried nor copied to our other devices.
        if case .messageContent(let body) = message.payload {
            guard let content = try? Shared_Proto_Messaging_V1_MessageContent(serializedBytes: body),
                  content.content != nil else { return nil }
            return body
        }
        let text = message.payload.displayString
        guard !text.isEmpty, !MessageContentType.isControlPayload(text) else { return nil }
        // An upload placeholder is `.regular` and its decrypted body is non-empty, so without
        // this it is a text message whose text is the sentinel JSON.
        guard !UploadPlaceholderBody.isSentinel(text) else { return nil }

        var textMsg = Shared_Proto_Messaging_V1_TextMessage()
        textMsg.text = text
        if let replyId = message.replyToMessageId, !replyId.isEmpty {
            var quoted = Shared_Proto_Messaging_V1_QuotedMessage()
            quoted.messageID = replyId
            ReplyPreviewPayload.fromStoredContent(message.replyQuote)?.apply(to: &quoted)
            textMsg.quoted = quoted
        }
        var content = Shared_Proto_Messaging_V1_MessageContent()
        content.text = textMsg
        guard let plaintext = try? content.serializedData(), !plaintext.isEmpty else { return nil }
        return plaintext
    }

    /// Drop upload placeholders out of a retry batch and spend their retry budget.
    ///
    /// The launch reset used to park them at `.queued`. This fetch would then re-encrypt the
    /// sentinel, and the session guard above would open a session for a queue that contains
    /// nothing sendable. Spending the budget is what makes the next tick's
    /// `retryCount < ceiling` predicate miss the row; `recoverWirePlaintext` still refuses the
    /// body if something selects it anyway.
    private func withoutUploadPlaceholders(_ messages: [MessageRecord]) -> [MessageRecord] {
        let ceiling = Self.retryCeiling
        var sendable: [MessageRecord] = []
        sendable.reserveCapacity(messages.count)
        var retired = 0
        for message in messages {
            if UploadPlaceholderBody.isSentinel(message.payload.displayString),
               let stored = StuckSend.write(
                   disposition: .retirePlaceholder,
                   retryCount: message.retryCount,
                   retryCeiling: ceiling
               ) {
                // Status first: the store's rule decides it, and the spent budget follows.
                _ = try? LocalRepositories.messages.setDeliveryStatus(message.id, stored.status)
                _ = try? LocalRepositories.messages.setRetryCount(message.id, stored.retryCount)
                retired += 1
            } else {
                sendable.append(message)
            }
        }
        if retired > 0 {
            Log.info(
                "sendQueuedMessages: retired \(retired) upload placeholder(s) — the body is not a message",
                category: "MessageRetryManager"
            )
        }
        return sendable
    }
}
