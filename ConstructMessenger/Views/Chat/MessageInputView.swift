//
//  MessageInputView.swift
//  Construct Messenger
//
//  Platform wrapper for the chat composer. iOS and macOS keep separate
//  implementations because attachment and voice-input UX diverge.
//

import SwiftUI
import Combine

struct MessageInputView: View {
    @Binding var text: String
    @Binding var droppedImages: [DroppedPicture]
    @Binding var droppedFileURLs: [URL]
    let replyingTo: TranscriptRow?
    let quoteOverride: String?
    let editingMessage: TranscriptRow?
    /// Hands over what is attached (the text is a binding, and the host's). True when it went:
    /// only then does the composer let go of it.
    let onSend: ([MediaAttachment], [URL]) -> Bool
    var onSendVoice: ((URL, TimeInterval, [Float]) -> Void)? = nil
    var onSendSticker: ((StickerReference) -> Void)? = nil
    let onCancelReply: () -> Void
    let onCancelEdit: () -> Void

    var body: some View {
        #if os(iOS)
        IOSMessageInputView(
            text: $text,
            droppedImages: $droppedImages,
            droppedFileURLs: $droppedFileURLs,
            replyingTo: replyingTo,
            quoteOverride: quoteOverride,
            editingMessage: editingMessage,
            onSend: onSend,
            onSendVoice: onSendVoice,
            onSendSticker: onSendSticker,
            onCancelReply: onCancelReply,
            onCancelEdit: onCancelEdit
        )
        #elseif os(macOS)
        DesktopMessageInputView(
            text: $text,
            droppedImages: $droppedImages,
            droppedFileURLs: $droppedFileURLs,
            replyingTo: replyingTo,
            quoteOverride: quoteOverride,
            editingMessage: editingMessage,
            onSend: onSend,
            onSendVoice: onSendVoice,
            onSendSticker: onSendSticker,
            onCancelReply: onCancelReply,
            onCancelEdit: onCancelEdit
        )
        #endif
    }
}

#if os(iOS)
#Preview("Input — idle") {
    @Previewable @State var text = ""
    @Previewable @State var dropped: [DroppedPicture] = []
    @Previewable @State var droppedFiles: [URL] = []

    VStack {
        Spacer()
        MessageInputView(
            text: $text,
            droppedImages: $dropped,
            droppedFileURLs: $droppedFiles,
            replyingTo: nil,
            quoteOverride: nil,
            editingMessage: nil,
            onSend: { _, _ in true },
            onCancelReply: {},
            onCancelEdit: {}
        )
    }
    .background(Color.platformBackground)
}
#endif
