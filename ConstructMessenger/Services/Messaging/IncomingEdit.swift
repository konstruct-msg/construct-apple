//
//  IncomingEdit.swift
//  Construct Messenger
//
//  An edit that arrived, from the person we talk to or from one of our own devices, and what it
//  leaves on the message it names. One rule for both carriers: until 2026-11-29 the copy from our
//  own device was dropped ("edit in sync payload, ignoring") and the sending Mac never made one,
//  so a message edited on the Mac kept its old text on the iPhone. Android applies both
//  (`ProcessorEffectsImpl.applyEdit`: "A peer may only edit what they sent. A sender-sync copy may
//  only edit what we sent.").
//

import Foundation

enum IncomingEdit {

    /// The body the message keeps after the edit, or nil when the edit is refused: the message is
    /// not here, or someone else wrote it. The author is the person who sent the edit; for a copy
    /// from our own device it is us, so it reaches only our own messages.
    ///
    /// `newText` carries a photo's caption too, and the album keeps its media. An empty text
    /// leaves the body as it was.
    static func editedBody(of target: MessageRecord?, by author: String, newText: String) -> Data? {
        guard let target, target.fromUserId == author else { return nil }
        guard !newText.isEmpty else { return target.body }
        if let edited = MediaWireCodec.editedCaptionPayload(storedPlaintext: target.body, newCaption: newText) {
            return edited.storagePayload
        }
        return target.isSentByMe ? LocalMessagePayload.encodeText(newText) : Data(newText.utf8)
    }

    /// Apply an edit to the stored message it names. `carrier` is for the log only. Throws when the
    /// store did not answer or did not take it; an edit that applies to nothing is dropped.
    static func apply(targetMessageID: String, newText: String, author: String, carrier: String) throws {
        let target = try LocalRepositories.messages.message(targetMessageID)
        guard let target, let body = editedBody(of: target, by: author, newText: newText) else {
            let why = target == nil ? "target not found" : "another author's message"
            Log.error(
                "\(carrier): edit of \(targetMessageID.prefix(8))… from \(author.prefix(8))… dropped — \(why)",
                category: "MessageRouter"
            )
            return
        }
        try MessagePersistenceService.applyEdit(target.id, body: body, editedAt: Date())
        Log.info("\(carrier): applied edit to \(targetMessageID.prefix(8))… from \(author.prefix(8))…", category: "MessageRouter")
    }
}
