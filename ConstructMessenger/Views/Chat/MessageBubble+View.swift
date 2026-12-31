//
//  MessageBubble+View.swift
//  Construct Messenger
//
//  Created by Maxim Eliseyev on 13.12.2025.
//

import SwiftUI

extension MessageBubble {
    var body: some View {
        Group {
            if message.isServiceArtifact || message.isControlArtifact {
                // A service/control payload (delivery_receipt JSON, or a session-control
                // signal like `session_ready`/`session_ping`) that leaked into the
                // transcript. These are for logs, not the chat — never render a bubble.
                EmptyView()
            } else if message.contentType == .call {
                CallTranscriptRowView(message: message)
            } else if message.contentType == .unsupported {
                MessageBubbleSystemView(content: UnsupportedMessageRow.label)
            } else if message.contentType == .accountRestored {
                MessageBubbleSystemView(content: AccountRestoredRow.label(peerId: message.fromUserId))
            } else if message.fromUserId == "SYSTEM" {
                // A SYSTEM row with no resolvable text has nothing to show — render
                // nothing instead of a literal "System message" placeholder. These
                // appeared when an ephemeral control message leaked into the transcript
                // or its at-rest content key was briefly unreadable (see MessageKeyStore).
                if message.readableText.isEmpty {
                    EmptyView()
                } else {
                    MessageBubbleSystemView(content: message.readableText)
                }
            } else if message.readableText.hasPrefix("[SYSTEM]") {
                MessageBubbleSystemView(
                    content: message.readableText
                        .replacingOccurrences(of: "[SYSTEM]", with: "")
                        .trimmingCharacters(in: .whitespaces)
                )
            } else {
                MessageBubbleRegularView(
                    message: message,
                    showsStatusLine: showsStatusLine,
                    isSelected: isSelected,
                    isEditMode: isEditMode,
                    containerWidth: containerWidth,
                    onRetry: onRetry,
                    onReply: onReply,
                    onDelete: onDelete,
                    onSelect: onSelect,
                    onEnterSelectMode: onEnterSelectMode,
                    onTapMedia: onTapMedia,
                    onTapSticker: onTapSticker,
                    onEdit: onEdit,
                    onReplyWithQuote: onReplyWithQuote,
                    onQuoteSelection: onQuoteSelection,
                    onJumpToReply: onJumpToReply,
                    onReact: onReact,
                    onForward: onForward,
                    onSaveToNotes: onSaveToNotes
                )
            }
        }
    }
}

