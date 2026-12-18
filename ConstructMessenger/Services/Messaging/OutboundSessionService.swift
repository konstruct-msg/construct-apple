//
//  OutboundSessionService.swift
//  Construct Messenger
//
//  Handles all outbound session operations that go through the Rust orchestrator:
//  message encryption, session control, heartbeats, E2E receipts, storage action
//  execution, and Rust timer scheduling.
//
//  Extracted from MessageRouter so these operations are independently testable
//  and callable without touching MessageRouter's incoming-message state.
//

import CoreData
import Foundation
import SwiftProtobuf

/// Thrown by `encryptOutgoing` when the sending-chain advance for a just-encrypted message could
/// not be durably persisted. Fail-closed: the caller MUST treat this as a retryable send failure
/// (queue + retry), never as a delivered message. Emitting the ciphertext anyway would let the peer
/// observe a ratchet advance that a later crash + stale reload rolls back → message-number reuse →
/// a mid-session desync that healing (msgNum==0 only) never recovers.
/// See decisions/sender-state-durability-before-send.md.
enum SessionStatePersistError: Error {
    case sendStateNotDurable
}

@MainActor
final class OutboundSessionService {

    static let shared = OutboundSessionService()

    // MARK: - Rust Timer Support

    private var rustTimers: [String: Task<Void, Never>] = [:]
    private let rustTimersLock = NSLock()

    /// Schedules (or reschedules) a Rust-requested timer. Fires `timerFired` after `delayMs`.
    func scheduleRustTimer(timerId: String, delayMs: UInt64) {
        cancelRustTimer(timerId: timerId)
        let task = Task { @MainActor [weak self] in
            let ns = UInt64(delayMs) * 1_000_000
            try? await Task.sleep(nanoseconds: ns)
            guard !Task.isCancelled, let self else { return }
            let event = CfeIncomingEvent.timerFired(timerId: timerId)
            if let actions = try? CryptoManager.shared.handleOrchestratorEvent(event, tag: "rust_timer"),
               !actions.isEmpty {
                self.executeRustTimerActions(actions)
            }
            _ = self.rustTimersLock.withLock { self.rustTimers.removeValue(forKey: timerId) }
        }
        rustTimersLock.withLock { rustTimers[timerId] = task }
        Log.debug("Rust timer scheduled: \(timerId) in \(delayMs)ms", category: "OutboundSession")
    }

    /// Cancels a pending Rust-requested timer.
    func cancelRustTimer(timerId: String) {
        rustTimersLock.withLock {
            if let existing = rustTimers.removeValue(forKey: timerId) {
                existing.cancel()
                Log.debug("Rust timer cancelled: \(timerId)", category: "OutboundSession")
            }
        }
    }

    private func executeRustTimerActions(_ actions: [CfeAction]) {
        // Delegate to the centralised executor — it handles scheduleTimer/cancelTimer,
        // notifyError, saveToSecureStore, and the rest of the
        // CfeAction surface exhaustively. See SessionActionExecutor.
        SessionActionExecutor.shared.executeOffRouter(actions, site: "rust_timer")
    }

    // MARK: - Outgoing Encryption

    /// Encrypts a plaintext message through the Rust orchestrator (single DR source of truth).
    ///
    /// Returns binary WirePayload ready for `encryptedPayload` in the gRPC `SendMessage` call.
    /// Persists updated DR session state as a side-effect.
    ///
    /// - Parameters:
    ///   - plaintext: Serialised plaintext bytes (protobuf, binary KNST frame, or UTF-8).
    ///   - messageId: Unique message UUID for ACK tracking.
    ///   - recipientDeviceId: the device whose ratchet encrypts this copy.
    ///   - contentType: Proto ContentType raw value (0 = regular message, default).
    ///
    /// One copy, one device. The orchestrator is a second door into the same core and stores a
    /// session under a device id like everything else below the seam; an account id resolved here
    /// was the pinned device, so every caller that held only an account got the same ratchet no
    /// matter which device it meant to reach. Callers hold the device now — the send pipeline
    /// loops the set, the control emitter names it through `PeerAddress.deviceOrPinned()`.
    func encryptOutgoing(
        plaintext: Data,
        messageId: String,
        toDevice recipientDeviceId: String,
        contentType: UInt8 = Shared_Proto_Core_V1_ContentType.unspecified.byte
    ) throws -> Data {
        guard let contactId = SessionAddressing.asDevice(recipientDeviceId) else {
            throw CryptoManagerError.sessionNotFound
        }
        let event = CfeIncomingEvent.outgoingMessage(
            contactId: contactId,
            messageId: messageId,
            plaintext: plaintext,
            contentType: contentType
        )
        let actions = try CryptoManager.shared.handleOrchestratorEvent(event, tag: "outgoing_message")

        // Fail-closed durability: the encrypt above already advanced the in-memory sending chain.
        // Only release the ciphertext once that advance is durably persisted. If the session-state
        // save failed, refuse — otherwise the peer would see an advance that a crash + stale reload
        // rolls back, and the reloaded chain reuses this message number → mid-session desync that
        // healing does not cover. Throwing keeps the message queued; retry re-encrypts safely
        // because nothing was sent. See decisions/sender-state-durability-before-send.md.
        let sendStateDurable = executeStorageActions(actions)
        guard sendStateDurable else {
            Log.error("encryptOutgoing: session-state persist FAILED for \(contactId.prefix(8))… (msg \(messageId.prefix(8))…) — refusing to release ciphertext (prevents ratchet number reuse)", category: "OutboundSession")
            throw SessionStatePersistError.sendStateNotDurable
        }

        for action in actions {
            if case .sendEncryptedMessage(let to, let payload, _, _) = action, to == contactId {
                return Data(payload)
            }
        }
        throw NSError(
            domain: "OutboundSessionService",
            code: 1001,
            userInfo: [NSLocalizedDescriptionKey: "Orchestrator returned no SendEncryptedMessage for \(contactId.prefix(8))…"]
        )
    }

    /// Encrypts a session control message (ping, END_SESSION, sessionResetInit, etc.).
    ///
    /// These are deliberately sent WITHOUT stealth (even if global stealth is enabled).
    /// They are protocol-level, not user content. See stealth scope decisions.
    func encryptSessionControl(
        plaintext: String,
        messageId: String,
        toDevice recipientDeviceId: String
    ) throws -> Data {
        try encryptSessionControl(
            payload: Data(plaintext.utf8),
            messageId: messageId,
            toDevice: recipientDeviceId
        )
    }

    /// Binary variant for typed session-control payloads (serialized `SessionControl`, built by
    /// `SessionControlCodec.encodePayload`). The control payload stays `Data` end-to-end — no
    /// stringification across the crypto boundary.
    ///
    /// Pass `frameAs` for the ops whose type must be hidden from the server (ping 25, ready 26):
    /// the payload is wrapped in a KNST frame carrying the type in byte 5, inside the ciphertext,
    /// and `SealedInner.content_type` is left UNSPECIFIED by the caller.
    ///
    /// **END_SESSION (21) and SESSION_RESET_INIT (24) must NOT be framed.** Both have to be
    /// recognised *before* decryption — END_SESSION carries no ciphertext at all, and an SRI is
    /// wire-identical to an ordinary X3DH carrier, so the receiver cannot tell them apart from the
    /// body alone. They keep their pre-decrypt hint on `SealedInner`; that residue is the whole
    /// reason the field survives. See decisions/sealed-content-type-inside-the-plaintext-frame.md.
    func encryptSessionControl(
        payload: Data,
        messageId: String,
        toDevice recipientDeviceId: String,
        frameAs contentType: UInt8? = nil
    ) throws -> Data {
        let plaintext = contentType.map {
            ChunkedMessageCodec.frameWhole(
                payload, contentType: $0, messageId: UUID(uuidString: messageId) ?? UUID()
            )
        } ?? payload
        return try encryptOutgoing(
            plaintext: plaintext,
            messageId: messageId,
            toDevice: recipientDeviceId,
            contentType: Shared_Proto_Core_V1_ContentType.unspecified.byte
        )
    }

    // MARK: - Session Communication

    /// Sends an encrypted heartbeat to `contactId` (content_type=13).
    /// A decrypt failure on the peer side triggers proactive session healing.
    ///
    /// IMPORTANT: Heartbeats deliberately never use Stealth/Sealed Sender,
    /// even when global stealth mode is enabled (including per-stream).
    /// See decision: decisions/stealth-heartbeat-exclusion.md
    func sendSessionHeartbeat(to contactId: String) async {
        guard let myId = AuthSessionManager.shared.currentUserId, !myId.isEmpty else { return }
        guard CryptoManager.shared.hasSession(for: contactId) else {
            Log.debug("Heartbeat skip for \(contactId.prefix(8))… — no active session", category: "OutboundSession")
            return
        }
        // `contactId` is a `CryptoDeviceId` — this method is reached from
        // `getAllSessionContactIds()` and from the core's `.sendHeartbeat` action, and both name
        // devices. The network speaks account ids, so the translation happens here or it does not
        // happen. Until 2026-08-30 it did not: the device id went into `Envelope.recipient`, the
        // server parsed no UUID out of it, and the envelope was written to a stream keyed by 32
        // hex characters that nothing subscribes to. Accepted, acknowledged, delivered nowhere —
        // and invisible, because a liveness probe that never arrives looks exactly like a peer
        // that is quiet.
        guard let peer = SessionAddressing.peer(ofDevice: contactId) else {
            Log.debug(
                "Heartbeat skip for \(contactId.prefix(8))… — no contact holds this device's pinned key",
                category: "OutboundSession"
            )
            return
        }

        let heartbeatId = UUID().uuidString.lowercased()
        do {
            // The type rides in KNST byte 5, inside the ciphertext, like the call signal and the
            // delivery receipt before it. It used to be announced on the outer envelope
            // (`contentType: .heartbeat`), which let the server count liveness probes and tell
            // them apart from messages — the exact distinguishability 12/14/25/26 were moved
            // inside to remove. See decisions/sealed-content-type-inside-the-plaintext-frame.md.
            //
            // The body is empty. It used to be the string "__heartbeat__", which nothing ever
            // read: the whole codebase had one occurrence of it, this send. Routing was on the
            // content type then and is on the content type now, so the string was 13 bytes of
            // filler in the same shape as `__session_reset_notify__` — the magic string that
            // shipped with no reader and spent four months rendering as a visible bubble.
            let payload = try encryptOutgoing(
                plaintext: ChunkedMessageCodec.frameWhole(
                    Data(),
                    contentType: WireMessageKind.heartbeatContentType,
                    messageId: UUID(uuidString: heartbeatId) ?? UUID()
                ),
                messageId: heartbeatId,
                toDevice: contactId
            )
            // Sealed, like every other envelope directed at a peer. The exclusion this send
            // used to carry was decided 2026-06-19 on the cost of Privacy Pass tokens under the
            // per-stream model; that model was removed 2026-07-15 and the exclusion outlived its
            // reason. Being rare does not make it cheap to leave open: an unsealed envelope
            // naming (sender, recipient) that goes out only when a session has been silent for
            // hours is a periodic statement that these two still have a live session, which is a
            // cleaner correlation signal than ordinary traffic, not a weaker one.
            var sealing: SendSealing = .identified(.stealthDisabled)
            if StealthPolicy.shared.shouldUseSealedSender() {
                sealing = .sealed(try await StealthSenderService.buildSealedInner(
                    recipientUserId: peer.accountId,
                    recipientIdentityKey: peer.identityKey,
                    encryptedPayload: payload,
                    // Not a structural exception: 13 is read after decryption, from byte 5.
                    contentType: .generic
                ))
            }

            _ = try await MessagingServiceClient.shared.sendMessage(
                messageId: heartbeatId,
                recipientId: peer.accountId,
                senderId: myId,
                // Empty on purpose. `direct:<a>:<b>` names the person on the other side in the
                // clear, which is the pair sealing exists to hide — the same field was emptied in
                // `MultiDeviceSendCoordinator` for that reason. It has no reader on the server and
                // is blanked on delivery besides.
                conversationId: "",
                encryptedPayload: payload,
                timestamp: UInt64(Date().timeIntervalSince1970),
                // The device the ciphertext is actually for. Sealed, so this argument is not
                // what reaches the wire — `buildEnvelope` writes the outer field only on the
                // unsealed branch, and the device travels inside `SealedInner.recipient_device`.
                recipientDeviceId: contactId,
                // Indistinguishable from an ordinary message on the outer envelope, which is the
                // point: the real type is in byte 5, inside the ciphertext.
                contentType: .e2EeSignal,
                sealing: sealing
            )
            Log.debug("Heartbeat sent to \(contactId.prefix(8))…", category: "OutboundSession")
        } catch {
            Log.error("Heartbeat failed to \(contactId.prefix(8))…: \(error.localizedDescription)", category: "OutboundSession")
        }
    }

    /// Tell `contactId` their message reached our transcript. Fire-and-forget.
    ///
    /// **This is the only receipt we send.** The plaintext stream receipt (`DirectReceipt` over
    /// `MessageStreamRequest`) was removed on 2026-08-02: it carried `recipient_user_id` — the
    /// original sender — in the clear, handing the server exactly the sender↔recipient link that
    /// sealed sender exists to withhold (`sender_id` is deliberately empty on a sealed envelope,
    /// so the client's receipt was the server's *only* source for that link). It bought nothing:
    /// the Redis trim is driven solely by `Subscribe.since_cursor`
    /// (`messaging-service/src/stream.rs`); `relay_delivery_receipt` only forwards.
    /// See decisions/stream-delivery-receipt-deanonymized-sealed-sender.md.
    ///
    /// Call this **only where the message is genuinely in the transcript.** A receipt is a claim
    /// the sender renders as a checkmark, so an untrue one is a visible lie. Control messages
    /// (END_SESSION, SRI, ping/ready, heartbeat, receipts, profile shares, edits) never have a
    /// row on the sender's side, so a receipt for one could not move anything even if sent.
    ///
    /// Hands the id to `DeliveryReceiptBatcher`; the seal key is each device's own, resolved by
    /// the pipeline at send time. Fail-closed under stealth: dropped, never sent identified.
    ///
    /// The send is **not** immediate. The core's rule (`OwedReceiptsState`) names many ids in one
    /// receipt, which is what the `messageIds` list in the proto was always for, and says when it
    /// leaves; a refused one goes again to the devices that missed it.
    static func sendDeliveryReceipt(
        for messageIds: [String],
        to contactId: String,
        in context: NSManagedObjectContext
    ) {
        // Never to our own account. A SENDER_SYNC is a copy of a message *we* sent, arriving on
        // another of our own devices: `from` and `to` are both us, so `otherUserId` on the receive
        // path is us, and the receipt was addressed back to the account that produced it. There is
        // no sender waiting for a checkmark.
        //
        // It did not merely go nowhere. The server fans every envelope out to all of an account's
        // devices, so the receipt came straight back as a self-addressed delivery whose real type
        // (14) is inside the KNST frame — indistinguishable, on the outer envelope, from a message
        // by a contact. See the self-addressed guard in `MessageRouter.routeIncomingMessage` for
        // what the receive side then did with it.
        guard !SessionAddressing.isOurOwnAccount(contactId) else {
            Log.debug(
                "Delivery receipt to our own account suppressed (\(messageIds.count) id(s)) — own-device traffic has no recipient to acknowledge",
                category: "OutboundSession"
            )
            return
        }
        // A replayed SENDER_SYNC from the pending-messages RPC arrives with `to` empty, and the
        // router's "other side" of a message from our own account is that `to`. Nobody is at
        // an empty address; until 2026-09-22 this fell through to "no session" and was quiet,
        // and once the receipt went per device it read as "no known device" and nudged a session
        // re-establish for a peer named "".
        guard !contactId.isEmpty else { return }
        Task { @MainActor in
            // Turned off in Security: nothing is owed (`owe` asks). The contact card below is not a
            // receipt and still goes — without it their envelopes to us keep buying tokens.
            for messageId in messageIds {
                DeliveryReceiptBatcher.shared.owe(messageId: messageId, to: contactId)
            }
            // We heard from them: hand them our card if a device of theirs still lacks it. Here
            // and not on every incoming envelope, because this is the one place that means "a
            // message of theirs is in our transcript" — a control or a replay is not hearing from
            // someone. The send path hands it over too (`ChatSendCoordinator`), so whichever side
            // speaks first, both sides end up with the other's address.
            if Self.peerNeedsOurContactCard(contactId) {
                await OutboundSessionService.shared.sendContactCard(to: contactId)
            }
        }
    }

    /// The devices of `contactId` we hold a session with — the ones a control can reach, and the
    /// ones the intake bookkeeping is asked about. A peer recorded before `PeerDevice` existed
    /// answers with its pinned device.
    static func sessionDevices(of contactId: String) -> [String] {
        var devices = SessionAddressing.devices(ofPeer: contactId).map(\.deviceId)
        if devices.isEmpty, let pinned = SessionAddressing.pinnedDevice(ofPeer: contactId) {
            devices = [pinned]
        }
        return devices.filter { CryptoManager.shared.hasSession(for: $0) }
    }

    /// The devices a `sendContactCard` call is handing the card to right now.
    private var contactCardsInFlight = DevicesInFlight()

    /// Whether any device of `contactId` we can reach is still without our contact card.
    static func peerNeedsOurContactCard(_ contactId: String) -> Bool {
        !IntakeCredentialService.shared.devicesNeedingOurKey(among: sessionDevices(of: contactId)).isEmpty
    }

    /// Hands `contactId` our contact card (content_type=27): the intake key this account accepts,
    /// so their envelopes to us carry a tag instead of buying a Privacy Pass token, and this
    /// account's address, so they name us by key rather than by server id.
    ///
    /// Sent to each of their devices once — when we first hear from it and when we first write to
    /// it, whichever comes first (`decisions/contact-card-carries-the-address-back.md`). Hearing
    /// counts because an invite carries the inviter's address and nothing back: the redeemer's
    /// address reaches the inviter here, as soon as the redeemer says anything. Swept across the
    /// contact graph only after a rotation (`IntakeCredentialService.rotate`), spread over an hour:
    /// each card then travels with that contact's tag and costs no token.
    ///
    /// A device that has not seen the recovery phrase sends the key alone; the card is still worth
    /// its envelope.
    ///
    /// Fail-closed like every other sealed control message: the key is a secret, so it is sealed
    /// or it is not sent. There is no identified fallback and there must not be — an unsealed one
    /// hands any relay a credential it can spend on us.
    func sendContactCard(to contactId: String) async {
        guard let myId = AuthSessionManager.shared.currentUserId, !myId.isEmpty else { return }
        // Asked at the send, not when it was scheduled: a rotation's sweep spreads over an hour,
        // and someone blocked within it gets nothing.
        guard !BlockedContacts.isBlocked(contactId) else { return }
        guard StealthPolicy.shared.shouldUseSealedSender() else {
            // Stealth off: the key would go out identified, and the mechanism it feeds is the
            // sealed one. Leave the peer unmarked so the next send retries.
            return
        }
        // Taken before the first suspension, given back when this call ends. Everything between
        // the owed check and `markOurKeySent` awaits, so without it every caller arriving in that
        // window sees the same devices owed and sends its own card: a Desktop catching up on 28
        // messages from a contact's new device sent that contact 31 cards in one second, hit the
        // server's sealed-sender limit, and the user's own sends behind them failed (log
        // 2026-11-21). A device another call is handing the card to is not owed to this one.
        let owed = contactCardsInFlight.take(
            IntakeCredentialService.shared.devicesNeedingOurKey(among: Self.sessionDevices(of: contactId))
        )
        guard !owed.isEmpty else { return }
        defer { contactCardsInFlight.release(owed) }

        // No key of a generation yet (unreadable, or due from our own devices), or one the server
        // does not hold yet: no card now, the devices stay owed and the next exchange retries.
        guard let ownKey = IntakeCredentialService.shared.publishedOwnKey() else { return }
        let ownAddress = await AccountAddress.confirmedOwn()
        let card = contactCardEncode(card: ContactCard(
            intakeKey: ownKey.key,
            accountAddress: ownAddress,
            intakeGeneration: ownKey.generation
        ))
        let frameId = UUID().uuidString.lowercased()

        do {
            // Type 27 rides in KNST byte 5, inside the ciphertext, and the orchestrator and
            // SealedInner are told nothing — the same treatment every framed control type gets,
            // and here it is load-bearing rather than consistent: a relay that could read byte 5
            // would read the key itself.
            //
            // One copy per device of theirs that we hold a session with: the key is the account's,
            // but each of their devices seals to us on its own and needs it in hand.
            let report = try await OutboundMessagePipeline.shared.sendToRecipientDevices(
                plan: .whole(card, contentType: Shared_Proto_Core_V1_ContentType.contactCard.byte, messageId: UUID(uuidString: frameId) ?? UUID()),
                baseMessageId: frameId,
                senderId: myId,
                recipientId: contactId,
                timestamp: UInt64(Date().timeIntervalSince1970),
                kind: .control,
                onlyDevices: owed
            )
            // Marked per device, and only after that device's send returned. Marking before would
            // cost the device the mechanism permanently on one failed RPC.
            IntakeCredentialService.shared.markOurKeySent(to: report.accepted)
            Log.info("Contact card handed to \(report.accepted.count)/\(owed.count) device(s) of \(contactId.prefix(8))…", category: "Intake")
        } catch {
            Log.info("Contact card to \(contactId.prefix(8))… not sent (\(error.localizedDescription)) — will retry on the next exchange", category: "Intake")
        }
    }

    /// Sends an E2E-encrypted delivery receipt (content_type=14) to `contactId`.
    ///
    /// Payload format: binary proto `Shared_Proto_Signaling_V1_DeliveryReceipt` with
    /// `.direct(DirectReceipt{ messageIds, status: .delivered, timestamp, senderDeviceID, recipientUserID })`.
    /// The binary format aligns with the binary-data-pipeline rule in AGENTS.md.
    ///
    /// One copy per device of theirs we hold a session with. The message came from one of their
    /// devices, but every one of them shows it — the sibling has the sender-sync copy under the
    /// same id — and a checkmark that lands on one device only is what a two-device sender saw
    /// until 2026-09-22: the row on their iPad never moved. Best-effort, as before: a device
    /// without a session is not opened for a receipt.
    ///
    /// To `onlyDevices` when an earlier attempt reached the others. Answers with the devices that
    /// did not take it and could still: they are owed it (`DeliveryReceiptBatcher`). A receipt
    /// that cannot be sealed, or a device without a session, is not owed — it is dropped, as before.
    @discardableResult
    func sendEncryptedDeliveryReceipt(
        messageIds: [String],
        to contactId: String,
        onlyDevices: [String] = []
    ) async -> [String] {
        guard let myId = AuthSessionManager.shared.currentUserId, !myId.isEmpty else { return [] }
        let receiptId = UUID().uuidString.lowercased()

        // Build binary proto payload: Shared_Proto_Signaling_V1_DeliveryReceipt
        var receipt = Shared_Proto_Signaling_V1_DeliveryReceipt()
        var direct = Shared_Proto_Signaling_V1_DirectReceipt()
        direct.messageIds = messageIds
        direct.status = .delivered
        direct.timestamp = Int64(Date().timeIntervalSince1970 * 1000)
        direct.senderDeviceID = KeychainManager.shared.loadDeviceID() ?? ""
        direct.recipientUserID = contactId
        receipt.receiptType = .direct(direct)

        guard let payloadData = try? receipt.serializedData() else {
            Log.error("E2E receipt: failed to serialize proto", category: "OutboundSession")
            return []
        }

        do {
            // The type rides in KNST byte 5, inside the ciphertext. Both the orchestrator and
            // `SealedInner` are told nothing (0 / UNSPECIFIED) so the server cannot tell a receipt
            // from a message body. See decisions/sealed-content-type-inside-the-plaintext-frame.md.
            //
            // Fail-closed: while stealth is on a receipt is sealed or dropped — NEVER sent
            // identified; the pipeline throws `StealthDowngradeBlocked` rather than downgrade.
            // Receipts carry tokens like any sealed send — no content-type exemption exists (see
            // decisions/sealed-sender-anti-abuse-economics.md) — and N copies to one account ride
            // on one spend unit.
            let report = try await OutboundMessagePipeline.shared.sendToRecipientDevices(
                plan: .whole(payloadData, contentType: Shared_Proto_Core_V1_ContentType.deliveryReceipt.byte, messageId: UUID(uuidString: receiptId) ?? UUID()),
                baseMessageId: receiptId,
                senderId: myId,
                recipientId: contactId,
                timestamp: UInt64(Date().timeIntervalSince1970),
                kind: .control,
                onlyDevices: onlyDevices.isEmpty ? nil : onlyDevices
            )
            if report.copies.isEmpty {
                Log.debug("E2E receipt skip — no session for \(contactId.prefix(8))…", category: "OutboundSession")
            } else {
                Log.info("E2E receipt sent: \(messageIds.count) msg(s) → \(contactId.prefix(8))… on \(report.accepted.count)/\(report.copies.count) device(s)", category: "OutboundSession")
            }
            return report.owed
        } catch let blocked as StealthDowngradeBlocked {
            Log.error("E2E receipt: cannot seal — DROPPED, sender not revealed → \(contactId.prefix(8))… (\(blocked.reason))", category: "OutboundSession")
            PerformanceMetrics.shared.record(.stealthSealFailure, label: "receipt-dropped")
            // No device to seal to → nudge bundle/session so a later receipt can seal.
            SessionLifecycleController.shared.reestablishSessionForQueuedOutbound(to: contactId)
            return []
        } catch {
            // Every copy failed the same way (the server's limit, the transport): each device it
            // was for is owed it still. One without a session was not one of them.
            let owed = onlyDevices.isEmpty ? Self.sessionDevices(of: contactId) : onlyDevices
            Log.error("E2E receipt failed to \(contactId.prefix(8))…: \(error.localizedDescription) — \(owed.count) device(s) owed", category: "OutboundSession")
            return owed
        }
    }

    // MARK: - Storage Action Execution

    /// Processes `saveToSecureStore` and `sessionTerminated` actions from the orchestrator.
    /// Called both internally (after outgoing encryption) and from MessageRouter (after session events).
    ///
    /// Returns `true` iff every **send-critical** persist succeeded — the hot session (`session_`)
    /// and orchestrator state, which together carry the sending-chain position. `encryptOutgoing`
    /// gates the send on this; other callers may ignore it (`@discardableResult`).
    @discardableResult
    func executeStorageActions(_ actions: [CfeAction]) -> Bool {
        var sendStateDurable = true
        for action in actions {
            switch action {
            case .saveToSecureStore(let slot, let data):
                let ok = handleStorageAction(slot: slot, data: data)
                sendStateDurable = sendStateDurable && ok
            default:
                break
            }
        }
        return sendStateDurable
    }

    /// Unified handler for a `SaveToSecureStore` action.
    ///
    /// The core names the slot; this function is the only place that decides where the bytes go.
    /// It used to receive a formatted string and branch on `hasPrefix`, with an `else` that logged
    /// "unhandled storage key" at debug level and returned success — which is where
    /// `kyber_session_state` and `kyber_spk_<id>` had been landing, unnoticed. A `switch` over the
    /// slot cannot have that branch: a new slot stops this file compiling until it is answered.
    ///
    /// Returns `true` iff the **send-critical** persist for this action succeeded (hot session +
    /// orchestrator state). Non-send-critical saves always return `true`: their failure is logged
    /// and matters, but it cannot cause message-number reuse, so it must not block a send.
    private func handleStorageAction(slot: CfeSecureStoreSlot, data rawBytes: Data) -> Bool {
        switch slot {

        case .session(let contactId):
            guard !rawBytes.isEmpty else {
                KeychainManager.shared.deleteSession(for: contactId)
                Log.debug("Deleted hot session for \(contactId.prefix(8))… (Rust archive_session)", category: "OutboundSession")
                return CryptoManager.shared.saveOrchestratorStateCFE()
            }
            // Desync-critical: the Rust ratchet has already advanced in memory. If this
            // Keychain write fails (e.g. locked-device edge, storage error) and the failure
            // is swallowed, the persisted session lags the live ratchet → silent, unhealable
            // desync on the next launch/push. Surface the failure AND report it so
            // `encryptOutgoing` can fail-closed instead of releasing an un-persisted advance.
            let ok = KeychainManager.shared.saveSessionData(rawBytes, for: contactId)
            if !ok {
                Log.error("PERSIST-FAIL hot session \(contactId.prefix(8))… (\(rawBytes.count)B) — ratchet may desync on next launch", category: "OutboundSession")
            }
            let orchOk = CryptoManager.shared.saveOrchestratorStateCFE()
            return ok && orchOk

        case .orchestratorState:
            guard !rawBytes.isEmpty else {
                Log.debug("Orchestrator state save with empty data — ignoring", category: "OutboundSession")
                return true
            }
            // AfterFirstUnlock: this Rust-driven save also fires during background
            // push decrypt while locked; WhenUnlocked would drop it → ratchet desync.
            let ok = KeychainManager.shared.saveData(
                rawBytes,
                forKey: KeychainSessionAccounts.orchestratorState,
                accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            )
            if ok {
                Log.debug("Orchestrator state persisted (\(rawBytes.count) bytes) via Rust action", category: "OutboundSession")
            } else {
                Log.error("PERSIST-FAIL orchestrator_state (\(rawBytes.count)B) via Rust action — ratchet coordination may desync on next launch", category: "OutboundSession")
            }
            return ok // send-critical: carries the ratchet coordination state
        }
    }
}

/// Devices one call has taken to send something to, so a call arriving meanwhile leaves them out.
///
/// The send it guards awaits between deciding a device is owed and recording that it was served;
/// two calls inside that window both decide the same way. A taken device is held until the
/// taking call gives it back, whatever its send did: a failed one stays owed and the next call
/// takes it again. No timer — the call that took it is the one that ends it.
struct DevicesInFlight {
    private(set) var held: Set<String> = []

    /// The devices of `owed` nobody holds, now held by the caller. The order of `owed` is kept.
    mutating func take(_ owed: [String]) -> [String] {
        var taken: [String] = []
        for device in owed where !held.contains(device) {
            held.insert(device)
            taken.append(device)
        }
        return taken
    }

    mutating func release(_ devices: [String]) {
        held.subtract(devices)
    }
}
