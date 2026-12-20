//
//  MessageRouter+Opened.swift
//  Construct Messenger
//
//  MessageRouter: carrying out what an opened message says.
//
//  The core keeps every message it opens until it is told the message was handled
//  (`openedHandled`, todo 428, decisions/opened-message-is-stored-before-its-key-is-spent.md), and
//  hands an unhandled one out again: on the next launch, or when the server redelivers it. So
//  everything here must do the same done twice, and throw when it was not done.
//

import Foundation
import SwiftProtobuf

/// An opened message this app has no way to file yet.
enum OpenedMessageError: Error {
    case noLocalAccount
    case noSenderAccount
}

@MainActor
extension MessageRouter {

    /// The one place an opened message is carried out, whichever answer of the core brought it: to
    /// the message itself, to the open of the session it waited for, to a launch.
    func handleOpened(_ action: CfeAction) {
        switch action {
        case .messageDecrypted(let device, let messageId, let part, let facts):
            handle(facts, messageId: messageId, device: device) { try receive(part, in: $0) }
        case .controlFrameDecrypted(let device, let messageId, let control, let body, let facts):
            handle(facts, messageId: messageId, device: device) { receiveControlFrame(control, body: body, in: $0) }
        case .unsupportedMessage(let device, let messageId, let e2eMessageId, let contentType, let facts):
            handle(facts, messageId: messageId, device: device) {
                try writeUnsupportedMessage(e2eMessageId, contentType: contentType, in: $0)
            }
        case .callSignalDecrypted(let device, let messageId, let protoBytes, let facts):
            // Marked by the core and not kept: by the next launch the call is over.
            receiveCallSignal(protoBytes, in: OpenedEnvelope(facts, messageId: messageId, device: device))
        default:
            Log.fault("\(action) is no opened message", category: "MessageRouter")
        }
    }

    /// `write` is all the message asks for; only then does the core let it go.
    private func handle(
        _ facts: EnvelopeFacts, messageId: String, device: String, write: (OpenedEnvelope) throws -> Void
    ) {
        let envelope = OpenedEnvelope(facts, messageId: messageId, device: device)
        do {
            guard !envelope.account.isEmpty else { throw OpenedMessageError.noSenderAccount }
            if let reason = reasonToDrop(envelope) {
                Log.info("\(messageId.prefix(8))… from \(envelope.account.prefix(8))… dropped: \(reason)", category: "MessageRouter")
            } else {
                try write(envelope)
            }
            try CryptoManager.shared.openedHandled(messageId)
            unhandled.remove(messageId)
        } catch {
            unhandled.insert(messageId)
            Log.error(
                "Opened \(messageId.prefix(8))… from \(envelope.account.prefix(8))… not handled: \(error) — the core hands it out again",
                category: "MessageRouter"
            )
        }
    }

    /// A message that opened and is not for anyone to see.
    ///
    /// A blocked sender's is decrypted and suppressed: the ratchet has advanced, so unblocking
    /// resumes the session, and no row, banner or receipt is made — a receipt would tell the
    /// blocked peer it was delivered. The server cannot drop it under sealed sending, so this is the
    /// block (decisions/sealed-sender-authenticated-transitional.md).
    private func reasonToDrop(_ envelope: OpenedEnvelope) -> String? {
        guard !envelope.isOwnCopy else { return nil }
        if BlockedContacts.isBlocked(envelope.account) { return "SECURITY[block_drop]" }
        // Opened before the chat was deleted, and left unhandled until now.
        if DeletedContactsStore.shared.isDeleted(envelope.account) { return "the chat was deleted" }
        // Opens the session like any handshake; its payload is a control string.
        // Receive guard until `RetiredSessionControl.removeAfter`.
        if takeRetiredInit(envelope.messageId) { return "SESSION_RESET_INIT payload (content_type=24)" }
        return nil
    }

    /// A message, or a part of one.
    private func receive(_ part: MessagePart, in envelope: OpenedEnvelope) throws {
        // Nil is the normal state of a large message: every part but the last. The store has the
        // part, so its envelope is handled; a message whose other parts never come is reported by
        // `MessageParts`.
        guard let body = try MessageParts.shared.accept(senderId: envelope.account, part: part) else { return }
        if envelope.isOwnCopy {
            try receiveSenderSync(body, e2eMessageId: part.rowId, in: envelope)
            return
        }
        checkUsernameUpdate(for: envelope.account)
        switch ReceivedContent.decode(body) {
        case .message(_, let quoted, let mediaAlbum, let storagePayload):
            try receiveMessage(
                quotedMessage: quoted, mediaAlbum: mediaAlbum, storagePayload: storagePayload,
                e2eMessageId: part.rowId, in: envelope
            )
        case .reaction(let targetMessageID, let emoji, let action, let timestampMs):
            try receiveReaction(
                targetMessageID: targetMessageID, emoji: emoji, action: action, timestampMs: timestampMs, in: envelope
            )
        case .edit(let targetMessageID, let newText, _):
            // newText carries the caption for media too. Scoped to the author: a peer may
            // only edit messages it sent us.
            // Future: if newMedia populated, convert via MediaWireCodec + album wrapper.
            try IncomingEdit.apply(targetMessageID: targetMessageID, newText: newText.text, author: envelope.account, carrier: "peer")
        case .invalid(let reason):
            Log.error("Message \(envelope.messageId.prefix(8))… from \(envelope.account.prefix(8))… is not readable: \(reason)", category: "MessageRouter")
            PerformanceMetrics.shared.record(.undeliveredNoReceipt, label: "invalid_content")
        }
    }

    /// `MessageContent.reaction` is metadata on the target, never a transcript row. An invalid one
    /// is handled too: it would be no more valid the next time.
    func receiveReaction(
        targetMessageID: String,
        emoji: String,
        action: Shared_Proto_Messaging_V1_ReactionAction,
        timestampMs: Int64,
        in envelope: OpenedEnvelope
    ) throws {
        let decision = try Reactions.applyIncoming(
            targetMessageId: targetMessageID,
            reactorUserId: envelope.account,
            actionRawValue: action.rawValue,
            emoji: emoji,
            payloadTimestampMs: timestampMs,
            fallbackTimestampMs: Int64(envelope.timestamp.timeIntervalSince1970 * 1000),
            nowMs: Int64(Date().timeIntervalSince1970 * 1000)
        )
        let what = "Reaction on \(targetMessageID.prefix(8))… from \(envelope.account.prefix(8))…\(envelope.isOwnCopy ? " (our other device)" : "")"
        if decision == .dropInvalid {
            Log.error("\(what) is invalid — dropped, not a chat row", category: "MessageRouter")
        } else {
            Log.info("\(what) \(decision)", category: "MessageRouter")
        }
    }

    /// A call signal, dispatched under the sender's account: the core names the sender by device,
    /// and CallManager gates every signal on the account (blocked, callable contact) — handed the
    /// device it dropped them all as "non-callable" (2026-10-02). The device goes beside it: the
    /// call answers that one, and a sender cannot name another
    /// (`decisions/a-call-rings-every-device.md`).
    private func receiveCallSignal(_ bytes: Data, in envelope: OpenedEnvelope) {
        guard !envelope.isOwnCopy, !envelope.account.isEmpty else {
            Log.error("\(envelope.messageId.prefix(8))… carries a call signal from no contact — dropped", category: "MessageRouter")
            return
        }
        guard let signal = CallManager.decodeSignalProto(from: bytes) else {
            Log.error("Call signal from \(envelope.account.prefix(8))… failed to decode", category: "MessageRouter")
            return
        }
        onCallSignal(envelope.account, envelope.device, signal)
    }

    /// The placeholder for a message in a type this version does not know: one row per message,
    /// counted unread like a message, and receipted — it did arrive. One from our own other device
    /// names no chat to stand in (the partner is inside the body the core does not hand over):
    /// logged and dropped.
    private func writeUnsupportedMessage(_ e2eMessageId: String, contentType: UInt8, in envelope: OpenedEnvelope) throws {
        let what = "message \(e2eMessageId.prefix(8))… of type \(contentType) from \(envelope.account.prefix(8))…"
        if envelope.isOwnCopy {
            Log.info("Own-device copy of a \(what) this version cannot show — no chat to place it in, dropped", category: "MessageRouter")
            return
        }
        guard let ownUserId = AuthSessionManager.shared.currentUserId else { throw OpenedMessageError.noLocalAccount }
        let rowId = Self.incomingRowId(e2eMessageId: e2eMessageId, wireMessageId: envelope.messageId)
        let chatId = try Self.chatId(forPeer: envelope.account)
        let row = UnsupportedMessageRow.row(
            id: rowId, chatId: chatId, peerId: envelope.account, ownUserId: ownUserId,
            timestamp: envelope.timestamp, orderKey: envelope.serverOrderKey
        )
        guard try UnsupportedMessageRow.write(row) else { return }
        MessagePersistenceService.refreshPreview(ofChat: chatId)
        if attention(for: rowId, in: envelope, chatId: chatId).countsAsUnread {
            MessagePersistenceService.incrementUnread(ofChat: chatId)
        }
        Log.info("A \(what) this version cannot show — placeholder written", category: "MessageRouter")
        OutboundSessionService.sendDeliveryReceipt(for: [rowId], to: envelope.account)
    }

    /// Whether a new row counts as unread and rings. Not in a chat on screen — "can the user see
    /// it?", so an open chat behind a backgrounded app is not — and not when another device of ours
    /// has read past it (ReadSync): a mailbox drained after the phone read and answered must not
    /// come back as unread.
    func attention(for rowId: String, in envelope: OpenedEnvelope, chatId: String) -> IncomingAttention.Decision {
        IncomingAttention.decide(
            chatVisible: InAppNotificationService.isChatVisible(chatId),
            readElsewhere: ReadBoundaries.shared.covers(
                envelope.account,
                ReadSync.Boundary(sentAtMs: UInt64(envelope.timestamp.timeIntervalSince1970 * 1000), messageId: rowId)
            )
        )
    }
}
