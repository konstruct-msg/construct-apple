//
//  PlaybackSource.swift
//  Construct Messenger
//
//  A track keeps playing when its chat is left; the now-playing banner is what still controls it
//  there. It needs to know which message the track is, and which chat is on screen — a tap in
//  the track's own chat scrolls to the message instead of opening the chat again.
//

import Foundation
import Observation

/// The message a loaded track belongs to.
struct PlaybackSource: Equatable, Sendable {
    let chatId: String
    let messageId: String
    /// A music file's name; nil for a voice message.
    var fileName: String? = nil

    var message: MessageAddress { MessageAddress(chatId: chatId, messageId: messageId) }
}

/// One message of one chat, as a screen outside the chat asks for it.
struct MessageAddress: Equatable, Sendable {
    let chatId: String
    let messageId: String
}

@MainActor
@Observable
final class ChatOnScreen {

    static let shared = ChatOnScreen()

    /// The chat whose transcript is on screen; nil on every other screen.
    private(set) var chatId: String?

    /// A message the chat opens at: the now-playing banner's, or a search match.
    @ObservationIgnored private var focus: MessageAddress?

    @ObservationIgnored private var shown: Conversation?

    func appeared(_ conversation: Conversation) {
        shown = conversation
        chatId = conversation.chatId
    }

    /// Only the screen that appeared clears it: a push shows the next chat before the last one has
    /// gone, and a chat that goes on with another account is a new screen of the same chat. False
    /// when another stands there already.
    @discardableResult
    func disappeared(_ conversation: Conversation) -> Bool {
        guard shown == conversation else { return false }
        shown = nil
        chatId = nil
        return true
    }

    func requestFocus(_ message: MessageAddress) { focus = message }

    /// A message to bring into view in the chat already on screen: the banner tapped there.
    private(set) var jump: MessageAddress?

    func requestJump(_ message: MessageAddress) { jump = message }

    /// The message to scroll to in `chatId`, once.
    func takeJump(in chatId: String) -> String? {
        guard let jump, jump.chatId == chatId else { return nil }
        self.jump = nil
        return jump.messageId
    }

    /// The message to scroll to in `chatId`, once.
    func takeFocus(in chatId: String) -> String? {
        guard let focus, focus.chatId == chatId else { return nil }
        self.focus = nil
        return focus.messageId
    }

    /// Take the reader to `message`: in place when its chat is on screen. True when the caller
    /// has the chat to open, which then opens at it.
    func bring(_ message: MessageAddress) -> Bool {
        switch Self.bannerTap(for: message, onScreen: chatId) {
        case .scrollInPlace:
            requestJump(message)
            return false
        case .openChat:
            requestFocus(message)
            return true
        }
    }

    // MARK: - The rule, pure

    enum BannerTap: Equatable { case openChat, scrollInPlace }

    /// The banner is up on every screen while a track is loaded, its own chat too: scrolled back
    /// through history, the message's row is long off screen (owner, 2026-10-17). There a tap
    /// scrolls to the message; anywhere else it opens the chat at it.
    nonisolated static func bannerTap(for message: MessageAddress, onScreen chatId: String?) -> BannerTap {
        message.chatId == chatId ? .scrollInPlace : .openChat
    }
}
