//
//  ReceivedContent.swift
//  Construct Messenger
//
//  What a received message says, read from its whole body: the same for a contact's message and
//  for a copy from another device of ours.
//

import Foundation
import SwiftProtobuf

enum ReceivedContent {
    /// A chat message. `quoted` is set when it is a reply. `storagePayload` is the row's body.
    case message(
        text: String,
        quoted: Shared_Proto_Messaging_V1_QuotedMessage?,
        mediaAlbum: Shared_Proto_Messaging_V1_MediaAlbumMessage?,
        storagePayload: Data
    )
    case edit(targetMessageID: String, newText: Shared_Proto_Messaging_V1_TextMessage, newMedia: Shared_Proto_Messaging_V1_MediaMessage)
    /// Never a chat row: applied to the message it names. `timestampMs` is field 4
    /// (`ReactionWire`); 0 means a peer from before the field, which the reducer reads as such.
    case reaction(
        targetMessageID: String,
        emoji: String,
        action: Shared_Proto_Messaging_V1_ReactionAction,
        timestampMs: Int64
    )
    case invalid(String)

    /// `MessageContent`, or bare text: a body that is neither is refused.
    static func decode(_ body: Data) -> ReceivedContent {
        guard let content = try? Shared_Proto_Messaging_V1_MessageContent(serializedBytes: body),
              let kind = content.content
        else {
            guard let text = String(data: body, encoding: .utf8) else {
                return .invalid("non-decodable binary (\(body.count) bytes)")
            }
            return text.isEmpty
                ? .invalid("empty plaintext")
                : .message(text: text, quoted: nil, mediaAlbum: nil, storagePayload: LocalMessagePayload.encodeText(text))
        }
        switch kind {
        case .reaction(let msg):
            return .reaction(
                targetMessageID: msg.targetMessageID, emoji: msg.emoji, action: msg.action, timestampMs: msg.timestampMs
            )
        case .edit(let msg):
            return .edit(targetMessageID: msg.targetMessageID, newText: msg.newText, newMedia: msg.newMedia)
        case .sticker(let wire) where StickerReference(wire: wire) == nil:
            // Refused before anything is persisted: the alternative is a row that renders as
            // nothing and cannot be told from a message that arrived empty.
            return .invalid("sticker reference fails validation (pack_id \(wire.packID.count) bytes, emoji \(wire.emoji.utf8.count) bytes)")
        default:
            let (text, quoted, mediaAlbum) = extract(kind)
            return .message(
                text: text, quoted: quoted, mediaAlbum: mediaAlbum,
                storagePayload: LocalMessagePayload.storagePayload(forWireContent: content)
            )
        }
    }

    private static func extract(_ kind: Shared_Proto_Messaging_V1_MessageContent.OneOf_Content)
        -> (String, Shared_Proto_Messaging_V1_QuotedMessage?, Shared_Proto_Messaging_V1_MediaAlbumMessage?)
    {
        switch kind {
        case .text(let msg):
            return (msg.text, msg.hasQuoted ? msg.quoted : nil, nil)
        case .mediaAlbum(let album):
            if MediaWireCodec.looksLikeFileAlbum(album) {
                return (MediaWireCodec.fileJSON(from: album) ?? "", album.hasQuoted ? album.quoted : nil, album)
            }
            return (MediaWireCodec.mediaJSON(from: album) ?? "", album.hasQuoted ? album.quoted : nil, album)
        case .media(let m):
            var album = Shared_Proto_Messaging_V1_MediaAlbumMessage()
            album.items = [m]
            if m.hasCaption { album.caption = m.caption }
            return (MediaWireCodec.mediaJSON(from: album) ?? "", nil, album)
        case .voice(let v):
            return (MediaWireCodec.voiceJSON(from: v) ?? "", v.hasQuoted ? v.quoted : nil, nil)
        default:
            return ("", nil, nil)
        }
    }
}
