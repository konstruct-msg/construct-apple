//
//  OpenedEnvelope.swift
//  Construct Messenger
//
//  What is known of a message the core opened beside what it says: the envelope it came in.
//

import Foundation

/// The envelope of an opened message, as the core gives it back with the message
/// (`EnvelopeFacts`). There may be no live envelope behind it: the message waited for a session, or
/// an earlier launch opened it and stopped before its row was written (todo 428).
struct OpenedEnvelope {
    /// The envelope's id. The row's comes with the message (`MessagePart.rowId`).
    let messageId: String
    /// The device whose session read it.
    let device: String
    /// The account it is filed under: the sender's, ours for a copy of what we sent.
    let account: String
    let timestamp: Date
    /// The server's place for it; nil when the envelope gave none.
    let serverOrderKey: String?
    /// A copy of what another device of ours sent (SENDER_SYNC).
    let isOwnCopy: Bool

    @MainActor
    init(_ facts: EnvelopeFacts, messageId: String, device: String) {
        self.messageId = messageId
        self.device = device
        // The device's account as recorded; a device not on record yet is one whose first message
        // this is — the app stopped between the open and `recordDevices`. Its envelope said the
        // account, and the core opened the session because the server's signature on that held.
        account = SessionAddressing.peer(ofDevice: device)?.accountId ?? facts.accountId
        timestamp = facts.sentAt > 0 ? .fromRemoteTimestamp(UInt64(facts.sentAt)) : Date()
        serverOrderKey = facts.orderKey.isEmpty ? nil : facts.orderKey
        isOwnCopy = facts.ownCopy
    }
}

extension ChatMessage {
    /// What only the envelope says, for the core to keep with the message. `account` is the peer the
    /// message is filed under.
    func envelopeFacts(account: String) -> EnvelopeFacts {
        EnvelopeFacts(
            accountId: account, sentAt: Int64(clamping: timestamp),
            orderKey: serverOrderKey ?? "", ownCopy: isSenderSync
        )
    }
}
