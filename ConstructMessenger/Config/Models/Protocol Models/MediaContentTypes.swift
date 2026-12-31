//
//  MediaContentTypes.swift
//  Construct Messenger
//
//  Shared types for media and file message content parsing.
//  Included in both the iOS/Catalyst and native macOS Desktop targets.
//

import Foundation

// MARK: - Media message

struct MediaMessageContent {
    let caption: String
    let media: [String: Any]      // first item — kept for backward compat with single-image callers
    let mediaItems: [[String: Any]]  // all items (1 or more)

    init(caption: String, mediaItems: [[String: Any]]) {
        self.caption = caption
        self.mediaItems = mediaItems
        self.media = mediaItems.first ?? [:]
    }

    /// A local upload placeholder (not yet sent to the server).
    var isUploadPlaceholder: Bool { (media["_placeholder"] as? Bool) == true }
}

/// Parses a message's `decryptedContent` string into `MediaMessageContent`.
/// Returns nil if the content is not a media-type JSON payload.
func parseMediaContent(from content: String?) -> MediaMessageContent? {
    guard let content,
          let data = content.data(using: .utf8),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let type = json["type"] as? String,
          type == "media",
          let mediaArray = json["media"] as? [[String: Any]],
          !mediaArray.isEmpty else {
        return nil
    }
    return MediaMessageContent(
        caption: json["caption"] as? String ?? "",
        mediaItems: mediaArray
    )
}

// MARK: - Presentation

/// How a media item is shown beyond what its MIME type implies — `MediaMessage.presentation` on
/// the wire, `"presentation"` in an item's local JSON. A value this build does not know is read as
/// nil, the ordinary bubble, which is what the wire field promises an older client does.
enum MediaPresentation: String, Codable, Sendable {
    /// A short video recorded in the chat: 3:4, uncropped, muted loop in the transcript, full
    /// screen with sound on tap (`decisions/video-notes-are-uncropped-and-expand.md`).
    case videoNote = "video_note"

    static let jsonKey = "presentation"

    /// The presentation of one local media item dict.
    static func of(_ item: [String: Any]) -> MediaPresentation? {
        (item[jsonKey] as? String).flatMap(MediaPresentation.init(rawValue:))
    }
}

// MARK: - File message

struct FileMessageContent: Codable {
    let type: String
    let caption: String
    let files: [FileEntry]

    struct FileEntry: Codable {
        let mediaId: String
        let mediaUrl: String
        let mediaKey: Data
        let mediaType: String
        let size: Int
        let hash: String
        let filename: String
    }
}

// MARK: - Voice message

struct VoiceMessageContent: Codable {
    let type: String           // always "voice"
    let mediaId: String
    let mediaUrl: String
    let mediaKey: Data         // AES-256-GCM key — JSONEncoder emits base64 transparently
    let mediaType: String      // "audio/m4a"
    let size: Int
    let duration: TimeInterval
    let waveform: [Float]      // ~100 normalized amplitude samples (0.0–1.0) sampled during recording
    let hash: String
}

/// Parses a message's `decryptedContent` into `VoiceMessageContent`.
/// Returns nil if the content is not a voice-type JSON payload.
func parseVoiceContent(from content: String?) -> VoiceMessageContent? {
    guard let content,
          let data = content.data(using: .utf8),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let type = json["type"] as? String,
          type == "voice"
    else { return nil }
    return try? JSONDecoder().decode(VoiceMessageContent.self, from: data)
}

/// The body stored while an upload has not finished.
///
/// `savePlaceholderMessage` and `saveVoicePlaceholderMessage` write JSON that parses as
/// media or voice, so the bubble can render a thumbnail. The row's content type stays
/// `.regular` and it has decrypted content and no wire payload. Those are exactly the
/// inputs the retry path uses to re-encrypt a text message, so this body has to be named
/// — otherwise the sentinel (`{"_placeholder":true}` or `"_uploading":true`) is what the
/// peer receives.
enum UploadPlaceholderBody {
    static func isSentinel(_ text: String) -> Bool {
        guard text.hasPrefix("{"),
              let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String
        else { return false }
        switch type {
        case "media":
            guard let items = json["media"] as? [[String: Any]], !items.isEmpty else { return false }
            return items.allSatisfy { ($0["_placeholder"] as? Bool) == true }
        case "voice":
            return (json["_uploading"] as? Bool) == true
        default:
            return false
        }
    }
}
