//
//  AccountRestoredRow.swift
//  Construct Messenger
//
//  "Bob restored their account": a calm line in the conversation when a contact's account key was
//  replaced by their recovery phrase. The phrase says it is them, so it is not an alarm; it is said,
//  because somebody may have found the phrase.
//
//  The row is local, never sent and not in a history transfer: it is what this device checked. Its
//  body is empty and the name is read when it is drawn.
//

import CryptoKit
import Foundation

enum AccountRestoredRow {

    static func label(peerId: String) -> String {
        let contact = try? LocalRepositories.contacts.contact(peerId)
        return String(
            format: NSLocalizedString("account_restored_row_fmt", comment: ""),
            contact?.resolvedDisplayName ?? DisplayNameGenerator.generate(from: peerId)
        )
    }

    /// One row per key: the same verdict twice adds nothing.
    static func messageId(peerId: String, publicKey: Data) -> String {
        let key = SHA256.hash(data: publicKey).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "restored-\(peerId.lowercased())-\(key)"
    }

    /// Written into the chat with `peerId` when there is one; it opens none.
    @discardableResult
    static func write(
        peerId: String, publicKey: Data, at: Date = Date(),
        ownUserId: String = KeychainManager.shared.loadUserID() ?? "",
        messages: any MessageStore = LocalRepositories.messages,
        chats: any ChatStore = LocalRepositories.chats
    ) -> Bool {
        do {
            guard let chat = try chats.chat(withPeer: peerId) else { return false }
            let id = messageId(peerId: peerId, publicKey: publicKey)
            let added = try messages.insert(MessageRecord(
                id: id, chatId: chat.id, fromUserId: peerId, toUserId: ownUserId,
                isSentByMe: false, timestamp: at,
                orderKey: ServerMessageOrder.local(timestamp: at, messageId: id),
                body: Data(),
                contentType: .accountRestored,
                deliveryStatus: .delivered,
                retryCount: 0, suiteId: 0, isEdited: false, editedAt: nil,
                replyToMessageId: nil, replyQuote: nil,
                transcript: nil, transcriptLanguage: nil, transcriptGeneratedAt: nil
            ), searchText: nil)
            if added { try chats.setPreview(chat.id, text: Chat.formatPreviewText(label(peerId: peerId)), time: at) }
            return added
        } catch {
            Log.error("Row of a restored account not written for \(peerId.prefix(8))…: \(error)", category: "Crypto")
            return false
        }
    }

    /// What the chat list shows for the row; nil for any other.
    static func preview(of message: MessageRecord) -> String? {
        message.contentType == .accountRestored ? label(peerId: message.fromUserId) : nil
    }
}
