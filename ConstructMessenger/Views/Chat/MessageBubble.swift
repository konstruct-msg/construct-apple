//
//  MessageBubble.swift
//  Construct Messenger
//
//  Created by Maxim Eliseyev on 13.12.2025.
//

import SwiftUI

struct MessageBubble: View {
    /// Observed so the view re-renders when deliveryStatusRaw (or any @NSManaged property) changes.
    /// NSManagedObject conforms to ObservableObject via KVO, so SwiftUI subscribes automatically.
    let message: TranscriptRow
    /// `TranscriptRow.showsStatusLine(nextInGroup:)`.
    let showsStatusLine: Bool
    let isSelected: Bool
    let isEditMode: Bool
    let onRetry: ((TranscriptRow) -> Void)?
    let onReply: ((TranscriptRow) -> Void)?
    let onDelete: ((TranscriptRow) -> Void)?
    let onSelect: ((TranscriptRow) -> Void)?
    let onEnterSelectMode: ((TranscriptRow) -> Void)?
    /// Media open — second argument is the album tile index (0 for single-item).
    let onTapMedia: ((TranscriptRow, Int) -> Void)?
    /// A tap on a sticker: the host opens its pack (`StickerPackPreviewView`).
    let onTapSticker: ((StickerReference) -> Void)?
    let onEdit: ((TranscriptRow) -> Void)?
    /// Called when the user chooses "Quote & Reply" — provides the message and the selected quote text.
    let onReplyWithQuote: ((TranscriptRow, String) -> Void)?
    /// Part of the text selected in the bubble itself and answered (macOS, `SelectableMessageText`).
    let onQuoteSelection: ((TranscriptRow, String) -> Void)?
    /// Tap on the in-bubble reply strip — jump to the parent message and soft-focus the pair.
    let onJumpToReply: ((TranscriptRow) -> Void)?
    /// Double-tap like / badge tap. Second argument is the emoji (the core's `reactionLike()` on double-tap).
    let onReact: ((TranscriptRow, String) -> Void)?
    /// "Forward" — the host asks where to (`ForwardPickerView`).
    let onForward: ((TranscriptRow) -> Void)?
    /// "Save to notes" (`NoteSaver`).
    let onSaveToNotes: ((TranscriptRow) -> Void)?

    @Environment(\.containerWidth) var containerWidth

    init(
        message: TranscriptRow,
        showsStatusLine: Bool = true,
        isSelected: Bool = false,
        isEditMode: Bool = false,
        onRetry: ((TranscriptRow) -> Void)? = nil,
        onReply: ((TranscriptRow) -> Void)? = nil,
        onDelete: ((TranscriptRow) -> Void)? = nil,
        onSelect: ((TranscriptRow) -> Void)? = nil,
        onEnterSelectMode: ((TranscriptRow) -> Void)? = nil,
        onTapMedia: ((TranscriptRow, Int) -> Void)? = nil,
        onTapSticker: ((StickerReference) -> Void)? = nil,
        onEdit: ((TranscriptRow) -> Void)? = nil,
        onReplyWithQuote: ((TranscriptRow, String) -> Void)? = nil,
        onQuoteSelection: ((TranscriptRow, String) -> Void)? = nil,
        onJumpToReply: ((TranscriptRow) -> Void)? = nil,
        onReact: ((TranscriptRow, String) -> Void)? = nil,
        onForward: ((TranscriptRow) -> Void)? = nil,
        onSaveToNotes: ((TranscriptRow) -> Void)? = nil
    ) {
        // What is said to such a message would go to the chat's peer, with its words quoted.
        // Nor is anything said while the account is suspended.
        let answerable = !message.isClosed && !SuspendedAccount.shared.isSuspended
        self.message = message
        self.showsStatusLine = showsStatusLine
        self.isSelected = isSelected
        self.isEditMode = isEditMode
        self.onRetry = answerable ? onRetry : nil
        self.onReply = answerable ? onReply : nil
        self.onDelete = onDelete
        self.onSelect = onSelect
        self.onEnterSelectMode = onEnterSelectMode
        self.onTapMedia = onTapMedia
        self.onTapSticker = onTapSticker
        self.onEdit = answerable ? onEdit : nil
        self.onReplyWithQuote = answerable ? onReplyWithQuote : nil
        self.onQuoteSelection = answerable ? onQuoteSelection : nil
        self.onJumpToReply = onJumpToReply
        self.onReact = answerable ? onReact : nil
        // A closed message may still be passed on, to anybody; not by a suspended account.
        self.onForward = SuspendedAccount.shared.isSuspended ? nil : onForward
        self.onSaveToNotes = onSaveToNotes
    }
}
