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
            continuesWith: offer.continuesWith
        )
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
}
