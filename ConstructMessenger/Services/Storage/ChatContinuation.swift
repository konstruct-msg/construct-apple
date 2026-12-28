//
//  ChatContinuation.swift
//  Construct Messenger
//
//  Somebody lost the phone and the recovery phrase and made a new account; the old chat goes on
//  with it, and can be taken apart again. The store does both (`continue_chat`); what a contact's
//  card offers is the core's rule (`chat_continuation_offer`). Only the person holding this phone
//  starts it: the app never suggests it, because "it's me, I have a new account" is what a stranger
//  writes too (construct-docs `decisions/a-chat-continues-with-a-new-account.md`).
//

import Foundation

enum ChatContinuation {

    /// What the card of one account can do.
    struct Offer: Equatable {
        let chatId: String
        /// The chat is with this account, so it can go on with another.
        let canContinue: Bool
        /// The past accounts this card can take out: every one in its own chat, or itself in the
        /// chat that went on without it.
        let past: [Past]
        /// Whom the chat is with now, when that is another account.
        let continuesWith: String?
        /// The chat holds messages of a past account of theirs, and is with them: it can be handed
        /// over (`SharedChat`).
        var canShare = false
        /// What contacts handed over into this chat.
        var copies: [Copy] = []
    }

    struct Copy: Equatable, Identifiable {
        let contact: String
        let messages: Int
        let from: Date
        let to: Date
        var id: String { contact }
    }

    struct Past: Equatable, Identifiable {
        let accountId: String
        let until: Date
        var id: String { accountId }
    }

    /// nil when there is no chat: nothing to go on with.
    static func offer(for accountId: String, chats: any ChatStore = LocalRepositories.chats) throws -> Offer? {
        guard let chat = try chats.chat(ofAccount: accountId) else { return nil }
        let past = try chats.continuations(chat.id)
        let offer = chatContinuationOffer(
            accountId: accountId, peerId: chat.peerId, pastAccounts: past.map(\.accountId)
        )
        return Offer(
            chatId: chat.id, canContinue: offer.canContinue,
            past: past.filter { offer.separable.contains($0.accountId) }
                .map { Past(accountId: $0.accountId, until: Date(unixMs: $0.continuedAt)) },
            continuesWith: offer.continuesWith,
            canShare: !past.isEmpty && chat.peerId == accountId,
            copies: try chats.copies(chat.id).map {
                Copy(contact: $0.fromAccount, messages: Int($0.messages), from: Date(unixMs: $0.firstAt), to: Date(unixMs: $0.lastAt))
            }
        )
    }

    /// One row of the card.
    enum Row: Equatable, Identifiable {
        case give
        case take
        case removeCopy(Copy)
        case goOn
        case separate(Past)

        var id: String {
            switch self {
            case .give: "give"
            case .take: "take"
            case .removeCopy(let copy): "copy-" + copy.contact
            case .goOn: "goOn"
            case .separate(let past): "separate-" + past.accountId
            }
        }
    }

    /// `offer`: nil while there is no chat. `canScan`: this device reads the other's code; a Mac has
    /// nothing to read it with, and only takes. `canTake`: a chat can be written into this device's
    /// store. Whoever kept the chat has nothing to take.
    static func rows(_ offer: Offer?, canScan: Bool, canTake: Bool) -> [Row] {
        var rows: [Row] = []
        if offer?.canShare == true {
            if canScan { rows.append(.give) }
        } else if canTake, offer?.continuesWith == nil {
            rows.append(.take)
        }
        guard let offer else { return rows }
        rows += offer.copies.map(Row.removeCopy)
        if offer.canContinue { rows.append(.goOn) }
        return rows + offer.past.map(Row.separate)
    }

    /// Accounts that have no chat of their own any more: it went on with the person's new one.
    static func leftAccounts(chats: any ChatStore = LocalRepositories.chats) throws -> Set<String> {
        let all = try chats.chats()
        return Set(try all.flatMap { try chats.continuations($0.id).map(\.accountId) }).subtracting(all.map(\.peerId))
    }

    /// `people` with each person once: an old account is on the card of the new one, which can
    /// separate it. A blocked one stays, to be unblocked.
    static func eachOnce(_ people: [ContactRecord], left: Set<String>) -> [ContactRecord] {
        people.filter { $0.isBlocked || !left.contains($0.id) }
    }

    /// Who the chat with `accountId` can go on with: contacts already added the usual way, by their
    /// QR code. Not somebody blocked.
    static func candidates(insteadOf accountId: String, among contacts: [ContactRecord]) -> [ContactRecord] {
        contacts.filter { $0.id != accountId && !$0.isBlocked }
    }

    /// Takes `pastAccount` out into a chat of its own, and both chats show their last message.
    static func separate(
        _ pastAccount: String, from chatId: String,
        chats: any ChatStore = LocalRepositories.chats, messages: any MessageStore = LocalRepositories.messages
    ) throws -> Bool {
        guard let both = try chats.separate(pastAccount, from: chatId) else { return false }
        for id in [both.chatId, both.pastChatId] {
            MessagePersistenceService.refreshPreview(ofChat: id, store: messages, chats: chats)
        }
        return true
    }

    /// Takes out everything `contact` handed over, its files included, and the chat shows its last
    /// message again.
    @MainActor
    static func removeCopy(
        from contact: String, in chatId: String,
        chats: any ChatStore = LocalRepositories.chats, messages: any MessageStore = LocalRepositories.messages,
        deleteFiles: @MainActor ([String]) -> Void = { MediaManager.shared.deleteFiles($0) }
    ) throws {
        guard let removed = try chats.removeCopy(from: contact, in: chatId) else { return }
        MessagePersistenceService.refreshPreview(ofChat: chatId, store: messages, chats: chats)
        deleteFiles(removed.media)
        Log.info("Copy of \(contact.prefix(8))… removed from \(chatId.prefix(8))…: \(removed.messages) messages, \(removed.media.count) files", category: "ChatContinuation")
    }
}
