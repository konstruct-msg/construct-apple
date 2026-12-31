//
//  UnsupportedMessageRow.swift
//  Construct Messenger
//
//  A message of a type this version does not know stands in its conversation as a row that says
//  so: "A message from a newer version of Konstruct — update the app to see it." The core names it
//  (`CfeAction.unsupportedMessage`, core 0.106) and hands no body over; until then it was read as
//  text and became a bubble of its bytes (vault todo 427, decisions/unknown-content-type-is-not-text.md).
//
//  Signal does the same for a message that needs a newer protocol version: a placeholder in the
//  thread. The row is local; its body is empty, so a history transfer does not carry it — the other
//  device writes its own when it reads the message.
//

import Foundation

enum UnsupportedMessageRow {

    static let labelKey = "unsupported_message_row"

    /// What the row and the chat list say.
    static var label: String { NSLocalizedString(labelKey, comment: "") }

    /// The row for a message `peerId` wrote to `ownUserId`. `id` is the message's own (the KNST
    /// frame's), which every part of a split message repeats: one row per message.
    static func row(
        id: String, chatId: String, peerId: String, ownUserId: String, timestamp: Date, orderKey: String?
    ) -> MessageRecord {
        MessageRecord(
            id: id, chatId: chatId, fromUserId: peerId, toUserId: ownUserId,
            isSentByMe: false, timestamp: timestamp,
            orderKey: orderKey ?? ServerMessageOrder.local(timestamp: timestamp, messageId: id),
            body: Data(),
            contentType: .unsupported,
            deliveryStatus: .delivered,
            retryCount: 0, suiteId: 0, isEdited: false, editedAt: nil,
            replyToMessageId: nil, replyQuote: nil,
            transcript: nil, transcriptLanguage: nil, transcriptGeneratedAt: nil
        )
    }

    /// Writes the row; whether it was new. A second part of the same message adds nothing.
    @discardableResult
    static func write(_ row: MessageRecord, messages: any MessageStore = LocalRepositories.messages) throws -> Bool {
        try messages.insert(row, searchText: nil)
    }

    /// What the chat list shows for the row; nil for any other.
    static func preview(of message: MessageRecord) -> String? {
        message.contentType == .unsupported ? label : nil
    }
}
