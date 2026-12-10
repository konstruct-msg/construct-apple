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

        let capturedMessageId = message.id
        let capturedSenderId = message.fromUserId
        let capturedTimestamp = UInt64(message.safeTimestamp.timeIntervalSince1970)

        // The spend unit of the original send, if it paid and is still inside the server's window.
        // A retry is the same logical message to the same account, so every envelope below carries
        // this id and buys nothing: the server answers `UnitCovered` off the `pp:unit:` record the
        // first send opened. Nil means there is nothing to ride on — no unit, or too long ago — and
        // the retry pays exactly as it did before.
        //
        // Hoisted above the loop on purpose. A multi-chunk message re-sends chunk by chunk, and a
        // unit minted inside the loop would be a different id per chunk, which is the per-envelope
        // cost this exists to remove.
        let retrySpendUnit = TokenSpendUnitStore.paidUnit(baseMessageId: capturedMessageId, recipientId: recipientId)

        // Prefer re-sending the exact same encrypted payload bytes.
        if let chunks = OutgoingWirePayloadStore.shared.loadChunks(baseMessageId: capturedMessageId) {
            let stored = storedCopies(chunks, recipientId: recipientId)
            Task { [weak self] in
                guard let self else { return }
                do {
                    let report = try await self.resendStored(
                        stored,
                        baseMessageId: capturedMessageId,
                        recipientId: recipientId,
                        senderId: capturedSenderId,
                        timestamp: capturedTimestamp,
                        spendUnit: retrySpendUnit
                    )
                    let finalStatus = report.status.deliveryStatus
                    let maxRetryAfterMs = report.status.retryAfterMs
                    let finalErrorCode = report.status.errorCode
                    let serverOrderKey = report.status.serverOrderKey
                    await MainActor.run {
                        // The message must still be there; everything below acts on it.
                        guard (try? LocalRepositories.messages.message(capturedMessageId)) != nil else { return }
                        self.recordOutcome(capturedMessageId, finalStatus, orderKey: serverOrderKey)
                        if finalStatus == .sent || finalStatus == .delivered {
                            OutgoingWirePayloadStore.shared.remove(baseMessageId: capturedMessageId)
                        }
                        CiphertextRefusal.retireIfRefused(report, messageId: capturedMessageId, recipientId: recipientId)
                        let ecStr = finalErrorCode.isEmpty ? "" : " errorCode=\(finalErrorCode)"
                        let raStr = maxRetryAfterMs > 0 ? " retryAfterMs=\(maxRetryAfterMs)" : ""
                        Log.info("Message retry completed: \(capturedMessageId) status=\(finalStatus)\(ecStr)\(raStr)", category: "MessageRetryManager")
                        if finalStatus == .queued, maxRetryAfterMs > 0 {
                            Log.info("Rate-limited retry — will reschedule in \(maxRetryAfterMs)ms for \(capturedMessageId.prefix(8))", category: "MessageRetryManager")
                        }
                    }
                } catch is StealthDowngradeBlocked {
                    await MainActor.run {
                        // The message must still be there; everything below acts on it.
                        guard (try? LocalRepositories.messages.message(capturedMessageId)) != nil else { return }
                        // Keep the stored payload; re-seal on the next retry once a bundle/IK exists.
                        self.recordOutcome(capturedMessageId, .queued)
                        Log.info("Retry: sealed send blocked (cannot seal) — queued \(capturedMessageId.prefix(8))…, nudging bundle fetch", category: "MessageRetryManager")
                        SessionLifecycleController.shared.reestablishSessionForQueuedOutbound(to: recipientId)
                    }
                } catch {
                    await MainActor.run {
                        // The message must still be there; everything below acts on it.
                        guard (try? LocalRepositories.messages.message(capturedMessageId)) != nil else { return }
                        let isRetryableTransport = SendFailure.isRetryableTransport(error)
                        self.recordOutcome(capturedMessageId, isRetryableTransport ? .queued : .failed)
                        if isRetryableTransport {
                            Log.info("Retry transport failure — queued \(capturedMessageId.prefix(8))… for later", category: "MessageRetryManager")
                        } else {
                            Log.error("Message retry failed: \(error.localizedDescription)", category: "MessageRetryManager")
                            onError("Failed to send message: \(error.localizedDescription)")
                        }
                    }
                }
            }
            return
        }

        // Wire payload not found — it predates OutgoingWirePayloadStore, its 24h TTL has expired,
        // or it was purged after a zombie-session re-establishment. Re-encrypt the recoverable
        // plaintext under the CURRENT session with a FRESH wire id (re-using the same id would
        // advance our ratchet without the peer ever getting the old ciphertext → desync). Falls
        // back to .failed (and the legacy `payload_expired` signal) for media / unrecoverable.
        Log.info("Retry: wire payload gone for \(capturedMessageId.prefix(8))… — re-encrypting under current session", category: "MessageRetryManager")
        Task { [weak self] in
            guard let self else { return }
            let status = await self.reencryptAndSend(messageId: capturedMessageId, recipientId: recipientId, senderId: capturedSenderId)
            await MainActor.run {
                // The message must still be there; everything below acts on it.
                guard (try? LocalRepositories.messages.message(capturedMessageId)) != nil else { return }
                self.recordOutcome(capturedMessageId, status)
                if status == .sent || status == .delivered || status == .failed {
                    OutgoingWirePayloadStore.shared.remove(baseMessageId: capturedMessageId)
                }
                if status == .failed {
                    onError("payload_expired")
                }
                Log.info("Retry re-encrypt result for \(capturedMessageId.prefix(8))…: \(status)", category: "MessageRetryManager")
            }
        }
    }
    
    /// The stored ciphertexts of one message, grouped by the device each was encrypted for, with
    /// that device's identity key resolved on MainActor so the send loop never has to look one up.
    ///
    /// A chunk stored without a device predates per-device storage (before 2026-09-22) and can
    /// only have been encrypted for the pinned device. A device whose key cannot be found keeps
    /// its chunks with a `nil` key: under stealth that is a `StealthDowngradeBlocked` for the
    /// message, since the copy could only go out identified.
    private struct StoredCopy {
        let device: String
        let identityKey: Data?
        var chunks: [OutgoingWirePayloadStore.StoredChunk]
    }

    private func storedCopies(
        _ chunks: [OutgoingWirePayloadStore.StoredChunk],
        recipientId: String
    ) -> [StoredCopy] {
        let pinnedDevice = SessionAddressing.pinnedDevice(ofPeer: recipientId)
        var copies: [StoredCopy] = []
        for chunk in chunks {
            guard let device = chunk.recipientDeviceId ?? pinnedDevice else { continue }
            if let index = copies.firstIndex(where: { $0.device == device }) {
                copies[index].chunks.append(chunk)
            } else {
                copies.append(StoredCopy(
                    device: device,
                    identityKey: StealthSenderService.recipientIdentityKey(recipientId: device),
                    chunks: [chunk]
                ))
            }
        }
        return copies
    }

    /// Re-send every stored copy of a message, device by device, and fold the answers the way a
    /// first send does — so a retry and a send agree on what `.sent` means and on which devices
    /// are owed. Throws `StealthDowngradeBlocked` when a copy could only go out identified, and
    /// the first error when every device threw; a device that failed beside one that went is in
    /// the report and queued as owed.
    private func resendStored(
        _ stored: [StoredCopy],
        baseMessageId: String,
        recipientId: String,
        senderId: String,
        timestamp: UInt64,
        spendUnit: TokenSpendUnit?
    ) async throws -> RecipientSendReport {
        let stealthOn = StealthPolicy.shared.shouldUseSealedSender()
        var copies: [RecipientSendReport.Copy] = []
        for copy in stored {
            guard let key = copy.identityKey else {
                if stealthOn {
                    throw StealthDowngradeBlocked(reason: "retry: no identity key for \(copy.device.prefix(8))…")
                }
                copies.append(.init(deviceId: copy.device, response: nil, error: CryptoManagerError.sessionNotFound))
                continue
            }
            var responses: [SendMessageResponse] = []
            do {
                for chunk in copy.chunks {
                    let response = try await resealAndSend(
                        chunk: chunk,
                        baseMessageId: baseMessageId,
                        recipientId: recipientId,
                        recipientDeviceId: copy.device,
                        recipientIdentityKey: key,
                        senderId: senderId,
                        timestamp: timestamp,
                        spendUnit: spendUnit,
                        stealthOn: stealthOn
                    )
                    responses.append(response)
                    // A partial set never reassembles; the rest would be wasted.
                    let st = response.status.lowercased()
                    if st == "failed" || st == "blocked" || st == "queued" { break }
                }
                copies.append(.init(
                    deviceId: copy.device,
                    response: OutboundMessagePipeline.aggregate(responses: responses, baseMessageId: baseMessageId),
                    error: nil
                ))
            } catch let blocked as StealthDowngradeBlocked {
                throw blocked
            } catch {
                // One device's transport failure says nothing about the next one's.
                Log.error("Retry: copy of \(baseMessageId.prefix(8))… for \(copy.device.prefix(8))… failed: \(error)", category: "MessageRetryManager")
                copies.append(.init(deviceId: copy.device, response: nil, error: error))
            }
        }
        let report = OutboundMessagePipeline.fold(copies, baseMessageId: baseMessageId)
        if report.accepted.isEmpty, let error = copies.first?.error, copies.allSatisfy({ $0.error != nil }) {
            throw error
        }
        if !report.accepted.isEmpty, !report.owed.isEmpty {
            MultiDeviceSendCoordinator.shared.noteOwed(baseMessageId, recipientId, senderId, owed: report.owed)
        }
        // Our own other devices are told here, by the resend itself, not by its callers. The
        // stored chunks are bound to the peer's ratchets, so the copy is rebuilt from the row
        // (`mirrorStoredResend`). Each caller used to make its own call and the single-message
        // retry made none: a message that failed its first send reached the peer on retry and
        // never our other devices (Desktop log 2026-11-21, four messages behind a rate limit).
        let status = report.status.deliveryStatus
        if status == .sent || status == .delivered {
            await mirrorStoredResend(messageId: baseMessageId, recipientId: recipientId, senderId: senderId)
        }
        return report
    }

    /// Re-send one stored chunk. Under stealth-on this RE-SEALS the stored Double-Ratchet ciphertext
    /// (a fresh `SealedInner` + fresh token — the stored bytes are the ratchet ciphertext, not the
    /// outer envelope, so there is no double-spend) and NEVER downgrades to an identified send.
    /// Sealed to the device the chunk was encrypted for; the ratchet does not advance. The seal,
    /// the recovery and the send are the pipeline's, so a retry cannot drift from a first send.
    private func resealAndSend(
        chunk: OutgoingWirePayloadStore.StoredChunk,
        baseMessageId: String,
        recipientId: String,
        recipientDeviceId: String,
        recipientIdentityKey: Data,
        senderId: String,
        timestamp: UInt64,
        spendUnit: TokenSpendUnit?,
        stealthOn: Bool
    ) async throws -> SendMessageResponse {
        try await OutboundMessagePipeline.sendEncrypted(
            chunk.wirePayload,
            chunkMessageId: chunk.chunkMessageId,
            baseMessageId: baseMessageId,
            senderId: senderId,
            recipientId: recipientId,
            recipientDeviceId: recipientDeviceId,
            recipientIdentityKey: recipientIdentityKey,
            timestamp: timestamp,
            stealthOn: stealthOn,
            spendUnit: spendUnit
        )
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
            case .noSession, .unsendable: break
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
        case nothingOwed, waitingForRoute, noSession, unsendable, sending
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

        // Before the session guard. A placeholder has decrypted content and no wire payload, so
        // everything below would treat it as a text message — including opening a session for a
        // queue that owes nothing. A launch that already ran the old reset has these at `.queued`.
        let sendable = withoutUploadPlaceholders(queuedMessages)
        guard !sendable.isEmpty else { return .nothingOwed }

        // No route: nothing below can leave, and marking attempts would flip the rows to
        // "sending" only to fail them a moment later. One wait drains them when the route is back.
        guard admitted(peer: recipientId, chatId: chatId, currentUserId: currentUserId) else { return .waitingForRoute }

        // Guard: no live session for this contact.
        //
        // If the crypto core is ready, the absence is real (the "zombie session"): any stored
        // wire payloads are bound to a dead/replaced ratchet the peer can no longer decrypt, so
        // we purge them and force an INITIATOR re-establish. We may be the natural RESPONDER for a
        // purely-outbound peer, where prewarm (INITIATOR-only) never fires and no inbound traffic
        // triggers a RESPONDER init — without this nudge the queue would defer forever. We defer
        // THIS tick; the queued flush re-runs via sendSessionQueuedMessages once session_ready
        // arrives, and by then the purged payloads route through the re-encrypt path below.
        //
        // If the core is NOT ready, hasSession returns false for every contact (startup race);
        // a plain defer is correct — a later forceReconnect re-triggers us once the core builds.
        guard CryptoManager.shared.hasSessionWithAnyDevice(ofPeer: recipientId) else {
            if CryptoManager.shared.isCoreReady {
                for message in sendable {
                    OutgoingWirePayloadStore.shared.remove(baseMessageId: message.id)
                }
                Log.info("sendQueuedMessages: no session for \(recipientId.prefix(8))… (core ready) — purged \(sendable.count) orphaned payload(s), forcing re-establish", category: "MessageRetryManager")
                SessionLifecycleController.shared.reestablishSessionForQueuedOutbound(to: recipientId)
            } else {
                Log.debug("sendQueuedMessages: no active session for \(recipientId.prefix(8))… and core not ready — deferring", category: "MessageRetryManager")
            }
            return .noSession
        }

        let pendingIds = prepareMessagesForGlobalRetry(sendable)

        // Messages whose stored wire payload is gone — TTL expiry, or purged above after a
        // zombie-session re-establishment — but whose plaintext is still recoverable. The session
        // is live again here, so re-encrypt them under the current ratchet with a fresh wire id.
        let reencryptIds = sendable
            .filter {
                OutgoingWirePayloadStore.shared.loadChunks(baseMessageId: $0.id) == nil
                    && !$0.body.isEmpty
                    && !UploadPlaceholderBody.isSentinel($0.payload.displayString)
            }
            .map { $0.id }

        guard !pendingIds.isEmpty || !reencryptIds.isEmpty else {
            // Nothing here is sendable, and not for a reason that can change: `pendingIds` and
            // `reencryptIds` between them cover every row with recoverable plaintext, so an empty
            // pair means not one queued row still has its body. There is no ciphertext to replay
            // and nothing to re-encrypt — the row cannot be sent by this or any later tick, and
            // renders as an empty bubble besides.
            //
            // Until build 585 this branch just logged and returned, every tick, forever. The rows
            // stayed "queued", which promises the user a send that cannot happen. `.failed` is the
            // true statement. (Most of these arrived here by demotion from `.delivered` —
            // see `DeliveryStatusTransition` — so the population should stop growing.)
            var stranded = 0
            for message in sendable where message.deliveryStatus == .queued {
                if recordOutcome(message.id, .failed) { stranded += 1 }
            }
            Log.info(
                "sendQueuedMessages: no queued messages with reusable wire payload or recoverable " +
                "plaintext for \(recipientId.prefix(8))… — \(stranded) unsendable row(s) marked failed",
                category: "MessageRetryManager"
            )
            return .unsendable
        }

        // Mark the re-encrypt targets as sending up front so the UI reflects progress and the
        // retry count advances exactly once per tick (mirrors prepareMessagesForGlobalRetry).
        for id in reencryptIds {
            markAttempt(id)
            messageQueueManager.markMessageAsSending(id)
        }

        Log.info("Sending \(pendingIds.count) queued (stored ciphertext) + \(reencryptIds.count) re-encrypted message(s) (sequential to preserve ratchet state)", category: "MessageRetryManager")

        // Send SEQUENTIALLY inside a single Task — Double Ratchet encryption must not run
        // concurrently for the same recipient to prevent ratchet state divergence and
        // concurrent Keychain write failures. Stored-ciphertext resends (no ratchet mutation)
        // go first, then re-encrypted messages (which advance the ratchet to the newest numbers).
        Task { [weak self] in
            guard let self else { return }
            for messageId in pendingIds {
                do {
                    var finalStatus: DeliveryStatus = .sent
                    var serverOrderKey: String?
                    var sendReport: RecipientSendReport?
                    if let chunks = OutgoingWirePayloadStore.shared.loadChunks(baseMessageId: messageId) {
                        let report = try await self.resendStored(
                            self.storedCopies(chunks, recipientId: recipientId),
                            baseMessageId: messageId,
                            recipientId: recipientId,
                            senderId: currentUserId,
                            timestamp: UInt64(Date().timeIntervalSince1970),
                            spendUnit: TokenSpendUnitStore.paidUnit(baseMessageId: messageId, recipientId: recipientId)
                        )
                        finalStatus = report.status.deliveryStatus
                        serverOrderKey = report.status.serverOrderKey
                        sendReport = report
                    } else {
                        // The payload disappeared after preflight (e.g. TTL expiry). Preserve
                        // the local queue so the user can still manually retry as a fresh send.
                        Log.error("sendQueuedMessages: wire payload vanished for \(messageId.prefix(8))… after preflight — restoring queued state", category: "MessageRetryManager")
                        finalStatus = .queued
                    }
                    await MainActor.run {
                        // The message must still be there; everything below acts on it.
                        guard (try? LocalRepositories.messages.message(messageId)) != nil else { return }
                        self.recordOutcome(messageId, finalStatus, orderKey: serverOrderKey)
                        if finalStatus == .sent || finalStatus == .delivered {
                            OutgoingWirePayloadStore.shared.remove(baseMessageId: messageId)
                        } else if finalStatus == .failed {
                            OutgoingWirePayloadStore.shared.remove(baseMessageId: messageId)
                        }
                        if let sendReport {
                            CiphertextRefusal.retireIfRefused(sendReport, messageId: messageId, recipientId: recipientId)
                        }
                        Log.debug("Re-sent queued message via gRPC: \(messageId) status=\(finalStatus) (attempt \((try? LocalRepositories.messages.message(messageId))?.retryCount ?? 0))", category: "MessageRetryManager")
                    }
                    // Our own other devices were told by `resendStored` itself.
                } catch is StealthDowngradeBlocked {
                    await MainActor.run {
                        // The message must still be there; everything below acts on it.
                        guard (try? LocalRepositories.messages.message(messageId)) != nil else { return }
                        self.recordOutcome(messageId, .queued)
                        Log.info("Batch retry: sealed send blocked (cannot seal) — queued \(messageId.prefix(8))…, nudging bundle fetch", category: "MessageRetryManager")
                        SessionLifecycleController.shared.reestablishSessionForQueuedOutbound(to: recipientId)
                    }
                } catch {
                    await MainActor.run {
                        Log.error("Failed to re-send queued message \(messageId): \(error)", category: "MessageRetryManager")
                        // The message must still be there; everything below acts on it.
                        guard (try? LocalRepositories.messages.message(messageId)) != nil else { return }
                        let isRetryableTransport = SendFailure.isRetryableTransport(error)
                        self.recordOutcome(messageId, isRetryableTransport ? .queued : .failed)
                    }
                }
            }

            // Re-encrypt pass: messages whose ciphertext was orphaned by a dead session.
            for messageId in reencryptIds {
                let status = await self.reencryptAndSend(messageId: messageId, recipientId: recipientId, senderId: currentUserId)
                await MainActor.run {
                    // The message must still be there; everything below acts on it.
                    guard (try? LocalRepositories.messages.message(messageId)) != nil else { return }
                    self.recordOutcome(messageId, status)
                    if status == .sent || status == .delivered || status == .failed {
                        OutgoingWirePayloadStore.shared.remove(baseMessageId: messageId)
                    }
                    Log.info("Re-encrypted queued message \(messageId.prefix(8))… → \(status)", category: "MessageRetryManager")
                }
            }
        }
        return .sending
    }

    /// Mirror for the stored-ciphertext branch, which holds no plaintext of its own. Called from
    /// `resendStored` only, so every stored resend mirrors.
    ///
    /// A row with nothing to rebuild (a legacy media body, an empty one) says so instead of
    /// returning quietly.
    @MainActor
    private func mirrorStoredResend(
        messageId: String,
        recipientId: String,
        senderId: String
    ) async {
        guard let message = try? LocalRepositories.messages.message(messageId) else { return }
        guard let plaintext = Self.recoverWirePlaintext(for: message) else {
            Log.info(
                "Retry mirror skipped for \(messageId.prefix(8))… — reason=plaintext not reconstructable " +
                "(\(message.contentType == .media ? "media" : "no recoverable text")); other devices will not see it",
                category: "MessageRetryManager"
            )
            return
        }
        await Self.mirror(messageId: messageId, wirePlaintext: plaintext,
                          recipientId: recipientId, senderId: senderId)
    }

    /// The pre-KNST `MessageContent` bytes for a stored row, or nil when they cannot be rebuilt.
    ///
    /// A media row rebuilds from its album: the composer stores exactly the album it sends
    /// (`ChatSendCoordinator`, `encodeMediaAlbum(wireContent.mediaAlbum)`), so wrapping it back in
    /// a `MessageContent` gives the bytes that went out. A media row from before CTM1 (a JSON
    /// body) returns nil. Both retry branches need this — one to re-encrypt, the other only to
    /// mirror — so it lives in one place rather than being inlined at the first caller and
    /// forgotten at the second, which is how the mirror went missing in the first place.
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

    /// Tell the other devices — ours and the recipient's — about a message this path just sent.
    ///
    /// The composer path has always done this; this one never did, so a message that failed its
    /// first attempt and succeeded on retry reached exactly one device and stayed there, while
    /// the sender's UI said sent. Measured on a three-device run 2026-08-30: of fifteen sends,
    /// the two that went out first-try were mirrored and the thirteen that went through here
    /// were not.
    @MainActor
    private static func mirror(
        messageId: String,
        wirePlaintext: Data,
        recipientId: String,
        senderId: String
    ) async {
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

    /// Re-encrypts a queued/failed message's recoverable plaintext under the CURRENT session with a
    /// FRESH wire message id and sends it. Used when the original wire payload is gone (TTL expiry,
    /// or purged after a zombie-session re-establishment) — the stale ciphertext was bound to a
    /// dead ratchet the peer can no longer decrypt.
    ///
    /// Re-using the same wire id would advance our ratchet without the peer ever receiving the old
    /// ciphertext (and risks dedup-drop on the peer) → permanent desync. A fresh wire UUID is safe:
    /// the new ratchet output is a normal forward message the peer's DR handles via skipped keys.
    ///
    /// Only text content (content_type 0) is re-encrypted. Media returns `.failed` for manual
    /// resend: its album rebuilds from the row (`recoverWirePlaintext`), but this path runs once
    /// the stored ciphertext is gone — past its 24 h, or purged — and the album names uploads the
    /// server keeps for a limited time. Re-sending them to the peer is a decision of its own; the
    /// mirror to our own devices is not this path. Returns the resulting status; the caller
    /// persists it on MainActor.
    private func reencryptAndSend(
        messageId: String,
        recipientId: String,
        senderId: String
    ) async -> DeliveryStatus {
        guard let message = try? LocalRepositories.messages.message(messageId) else {
            Log.error("reencryptAndSend: message \(messageId.prefix(8))… vanished before re-encrypt", category: "MessageRetryManager")
            return .failed
        }

        guard CryptoManager.shared.hasSessionWithAnyDevice(ofPeer: recipientId) else {
            // Session vanished again before we got here — nudge a re-establish and keep it queued.
            SessionLifecycleController.shared.reestablishSessionForQueuedOutbound(to: recipientId)
            return .queued
        }
        guard message.contentType != .media else {
            Log.error("reencryptAndSend: \(messageId.prefix(8))… is media — not re-encrypted, failing for manual resend", category: "MessageRetryManager")
            return .failed
        }
        guard let plaintext = Self.recoverWirePlaintext(for: message) else {
            // Which guard refused, never the content (TODO 165: a 74-character text came back
            // "unrecoverable" and nothing said why).
            let kind: String = {
                switch message.payload {
                case .text: return "text"
                case .legacyUTF8: return "legacyUTF8"
                case .mediaAlbum: return "mediaAlbum"
                case .messageContent: return "messageContent"
                case .profileBinary: return "profileBinary"
                }
            }()
            Log.error("reencryptAndSend: \(messageId.prefix(8))… has no recoverable plaintext — failing (contentType=\(message.contentType), payload=\(kind), body=\(message.body.count)B, display=\(message.payload.displayString.count)ch)", category: "MessageRetryManager")
            return .failed
        }

        // Drop any orphaned ciphertext, then re-chunk under the ORIGINAL message UUID. The KNST
        // header id is the message's end-to-end identity (recipient stores the row under it), so
        // reusing it makes retries idempotent on the recipient and keeps edit/receipt references
        // valid. Wire-level chunk envelope ids are still fresh (server-assigned on sealed path).
        OutgoingWirePayloadStore.shared.remove(baseMessageId: messageId)
        let plan = ChunkedMessageSender.shared.buildPlan(plaintext: plaintext, messageId: UUID(uuidString: messageId) ?? UUID())
        guard !plan.payloads.isEmpty else {
            Log.error("reencryptAndSend: empty chunk plan for \(messageId.prefix(8))…", category: "MessageRetryManager")
            return .failed
        }

        do {
            let report = try await OutboundMessagePipeline.shared.sendToRecipientDevices(
                plan: plan,
                baseMessageId: messageId,
                senderId: senderId,
                recipientId: recipientId,
                timestamp: UInt64(Date().timeIntervalSince1970),
                spendUnit: TokenSpendUnitStore.paidUnit(baseMessageId: messageId, recipientId: recipientId)
            )
            let aggregated = report.status
            CiphertextRefusal.retireIfRefused(report, messageId: messageId, recipientId: recipientId)
            if let serverOrderKey = aggregated.serverOrderKey,
               (try? LocalRepositories.messages.setOrderKey(messageId, serverOrderKey)) == true,
               let chatId = (try? LocalRepositories.messages.message(messageId))??.chatId {
                MessagePersistenceService.refreshPreview(ofChat: chatId)
            }
            switch aggregated.deliveryStatus {
            case .failed:  return .failed
            case .queued:  return .queued
            case .delivered:
                await Self.mirror(messageId: messageId, wirePlaintext: plaintext,
                                  recipientId: recipientId, senderId: senderId)
                return .delivered
            default:
                await Self.mirror(messageId: messageId, wirePlaintext: plaintext,
                                  recipientId: recipientId, senderId: senderId)
                return .sent
            }
        } catch is StealthDowngradeBlocked {
            Log.info("reencryptAndSend: sealed send blocked (cannot seal) for \(messageId.prefix(8))… — queueing, nudging bundle fetch", category: "MessageRetryManager")
            SessionLifecycleController.shared.reestablishSessionForQueuedOutbound(to: recipientId)
            return .queued
        } catch {
            Log.error("reencryptAndSend: send failed for \(messageId.prefix(8))…: \(error.localizedDescription)", category: "MessageRetryManager")
            // The first send's rule, not a copy of it. Until 2026-10-20 this kept its own, without
            // `clientIsStopped`, `transportError`, `VeilTunnelNotUp` or `NetworkError`, and failed a
            // retry the first send would have queued (TODO 175, one cause of TODO 165).
            return SendFailure.status(after: error)
        }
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

    func prepareMessagesForGlobalRetry(_ messages: [MessageRecord]) -> [String] {
        var pendingIds: [String] = []
        pendingIds.reserveCapacity(messages.count)

        for message in messages where !message.body.isEmpty && !UploadPlaceholderBody.isSentinel(message.payload.displayString) {
            guard OutgoingWirePayloadStore.shared.loadChunks(baseMessageId: message.id) != nil else {
                switch message.deliveryStatus {
                case .queued:
                    Log.info(
                        "sendQueuedMessages: preserving queued \(message.id.prefix(8))… — no wire payload, needs fresh resend path",
                        category: "MessageRetryManager"
                    )
                case .failed:
                    Log.debug(
                        "sendQueuedMessages: skipping failed \(message.id.prefix(8))… — no wire payload for safe global retry",
                        category: "MessageRetryManager"
                    )
                default:
                    break
                }
                continue
            }

            markAttempt(message.id)
            messageQueueManager.markMessageAsSending(message.id)
            pendingIds.append(message.id)
        }

        return pendingIds
    }
}
