//
//  DroppedPicture.swift
//  Construct Messenger
//
//  A picture dropped on a chat or pasted into the composer. The decoded image is enough for all
//  but a GIF, whose frames are only in the bytes it came as.
//

import Foundation
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

struct DroppedPicture: Equatable, @unchecked Sendable {
    let attachment: MediaAttachment

    init(image: PlatformImage) {
        attachment = MediaAttachment(image: image)
    }

    /// Nil for bytes that do not draw.
    init?(data: Data) {
        guard let image = PlatformImage(data: data) else { return nil }
        let asSent = MediaAttachment(originalData: data, mimeType: "image/gif", displayImage: image)
        attachment = asSent.isAnimated ? asSent : MediaAttachment(image: image)
    }

    static func == (a: Self, b: Self) -> Bool { a.attachment.id == b.attachment.id }

    /// What to ask a drop for: a browser offers a GIF beside a still rendering of it.
    static func preferredType(offered: (UTType) -> Bool) -> UTType? {
        [UTType.gif, .image].first(where: offered)
    }

    static func preferredType(of provider: NSItemProvider) -> UTType? {
        preferredType { provider.hasItemConformingToTypeIdentifier($0.identifier) }
    }
}
