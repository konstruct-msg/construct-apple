//
//  MessageFont.swift
//  Construct Messenger
//
//  The reader's face and size for message text, as a view modifier. See `ChatTextPreference`.
//

import SwiftUI

private struct ChatTextStyleKey: EnvironmentKey {
    static var defaultValue: ChatTextPreference.Style { .current }
}

extension EnvironmentValues {
    var chatTextStyle: ChatTextPreference.Style {
        get { self[ChatTextStyleKey.self] }
        set { self[ChatTextStyleKey.self] = newValue }
    }
}

private struct MessageFontModifier: ViewModifier {
    @Environment(\.chatTextStyle) private var style

    func body(content: Content) -> some View {
        content.font(CTFont.message(ChatUIConstants.Typography.messageTextSize, style: style))
    }
}

/// Follows the reader's choice while it changes: the chat behind an open Settings window.
private struct LiveChatTextStyle: ViewModifier {
    @AppStorage(ChatTextPreference.faceKey) private var face: ChatTextPreference.Face = ChatTextPreference.defaultFace
    @AppStorage(ChatTextPreference.sizeKey) private var size = ""

    func body(content: Content) -> some View {
        content.environment(
            \.chatTextStyle,
            .init(face: face, sizeMultiplier: ChatTextPreference.sizeMultiplier(for: size))
        )
    }
}

extension View {
    /// Message text and the composer: the reader's face and size.
    func messageFont() -> some View { modifier(MessageFontModifier()) }

    /// Message text below changes as soon as the choice does.
    func liveChatTextStyle() -> some View { modifier(LiveChatTextStyle()) }
}
