//
//  ChatView+ReplyFocus.swift
//  Construct Messenger
//
//  Soft reply focus (dim non-related bubbles), split out of ChatView.swift.
//

// iOS only: the Desktop target excludes ChatView.swift / AccountSettingsView.swift.
#if os(iOS)
import SwiftUI
import CoreData
import UniformTypeIdentifiers

extension ChatView {
    // MARK: - Soft reply focus (dim non-related bubbles)

    func replyFocusOpacity(for messageId: String) -> Double {
        guard !isEditMode, !replyFocusIds.isEmpty else {
            return ChatUIConstants.ReplyFocus.focusedOpacity
        }
        let id = messageId.lowercased()
        if replyFocusIds.contains(id) {
            return ChatUIConstants.ReplyFocus.focusedOpacity
        }
        return ChatUIConstants.ReplyFocus.dimmedOpacity
    }

    /// Compose-reply focus: keep the quoted parent bright while the reply bar is up.
    func setComposeReplyFocus(messageId: String) {
        replyFocusPeekTask?.cancel()
        replyFocusPeekTask = nil
        // Do not wrap in withAnimation — each bubble already has
        // `.animation(..., value: replyFocusIds)`. A second transaction here
        // animated the whole LazyVStack with composer inset change → flash.
        replyFocusIds = [messageId.lowercased()]
    }

    /// Tap on in-bubble reply strip: scroll to parent, keep parent + child bright briefly.
    func peekReplyChain(for message: TranscriptRow) {
        let childId = message.id.lowercased()
        let parentId = (message.replyToMessageId ?? "").lowercased()
        guard !parentId.isEmpty else { return }

        // Prefer scrolling to the parent (what the user is looking for).
        viewModel.show(parentId)
        pointOut([parentId, childId], heldBy: parentId)
    }

    /// Dim everything but `ids` for a moment, so the eye finds the message the chat was taken to.
    func pointOut(_ ids: Set<String>, heldBy parentId: String? = nil) {
        replyFocusPeekTask?.cancel()
        withAnimation(.easeInOut(duration: ChatUIConstants.ReplyFocus.animationDuration)) {
            replyFocusIds = ids
        }
        // Hold while composing a reply to this parent; otherwise auto-clear.
        replyFocusPeekTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: ChatUIConstants.ReplyFocus.peekHoldNanoseconds)
            guard !Task.isCancelled else { return }
            // Compose focus owns the set now.
            if let parentId, replyingTo?.id.lowercased() == parentId { return }
            clearReplyFocus(animated: true)
        }
    }

    func clearReplyFocus(animated: Bool) {
        replyFocusPeekTask?.cancel()
        replyFocusPeekTask = nil
        guard !replyFocusIds.isEmpty else { return }
        if animated {
            withAnimation(.easeInOut(duration: ChatUIConstants.ReplyFocus.animationDuration)) {
                replyFocusIds = []
            }
        } else {
            replyFocusIds = []
        }
    }
}
#endif
