import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import AVFoundation
import Combine

/// A movie picked via `PhotosPicker` — imported to a stable temp file we own, because the
/// system-provided URL is short-lived. `MediaAttachment` reads bytes from this URL at send time.
struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(ext)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: received.file, to: dest)
            return PickedMovie(url: dest)
        }
    }
}

@MainActor
final class MessageInputAttachmentStore: ObservableObject {
    @Published private(set) var selectedAttachments: [MediaAttachment] = []
    @Published private(set) var selectedFileURLs: [URL] = []

    func appendDroppedImages(_ images: [DroppedPicture]) {
        guard !images.isEmpty else { return }
        selectedAttachments.append(contentsOf: images.map(\.attachment))
    }

    /// Append already-built attachments (custom media picker Add / camera).
    func appendAttachments(_ items: [MediaAttachment]) {
        guard !items.isEmpty else { return }
        selectedAttachments.append(contentsOf: items)
    }

    func removeAttachment(at index: Int) {
        guard selectedAttachments.indices.contains(index) else { return }
        selectedAttachments.remove(at: index)
    }

    /// Move an attachment within the send queue.
    ///
    /// Array order is album order on the wire — `MediaWireCodec` sends `items` in sequence and
    /// the recipient's gallery reads them the same way — so this is the sender choosing how the
    /// album will be read. `destination` is clamped rather than rejected: a drag that overshoots
    /// the end of the strip means "put it last", which is what the gesture looked like.
    func moveAttachment(from source: Int, to destination: Int) {
        guard selectedAttachments.indices.contains(source) else { return }
        let target = MessageInputAttachmentStore.clampedDestination(
            destination,
            count: selectedAttachments.count
        )
        guard target != source else { return }
        let item = selectedAttachments.remove(at: source)
        selectedAttachments.insert(item, at: target)
    }

    /// Where a drag of `destination` slots actually lands.
    ///
    /// Pure so the arithmetic is testable without a gesture: off-by-one at the end of the strip
    /// is the classic way a reorder silently drops the last item.
    nonisolated static func clampedDestination(_ destination: Int, count: Int) -> Int {
        min(max(destination, 0), max(0, count - 1))
    }

    /// Swap in an edited image, keeping everything else about the attachment.
    ///
    /// The edit replaces `displayImage` **and** `originalData`: leaving the original bytes in
    /// place would send the uncropped picture while the composer showed the cropped one, and
    /// the sender would only find out by looking at the transcript. Quality falls back to
    /// compressed — "original" means the file as picked, and this is no longer that file.
    func replaceImage(at index: Int, with image: PlatformImage) {
        guard selectedAttachments.indices.contains(index),
              selectedAttachments[index].kind == .image else { return }
        let replacement = MediaAttachment(image: image, quality: .compressed)
        selectedAttachments[index] = replacement
        Log.debug(
            "Edited attachment replaced at index \(index): \(Int(image.size.width))x\(Int(image.size.height)), \(replacement.originalData.count) bytes",
            category: "MessageInput"
        )
    }

    func removeFile(at index: Int) {
        guard selectedFileURLs.indices.contains(index) else { return }
        selectedFileURLs.remove(at: index)
    }

    func clear() {
        selectedAttachments.removeAll()
        selectedFileURLs.removeAll()
    }

    /// What the text beside these attachments may be (`MessageValidator.refusal`): a caption under
    /// pictures, one message with files, and any length alone.
    var textLimit: ComposerTextLimit {
        if !selectedAttachments.isEmpty { return .upTo(MessageSizeLimits.maxCaptionCharacters) }
        if !selectedFileURLs.isEmpty { return .upTo(MessageSizeLimits.maxTextCharacters) }
        return .splits
    }

    func canSend(text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !selectedAttachments.isEmpty
            || !selectedFileURLs.isEmpty
    }

    func loadSelectedPhotos(_ items: [PhotosPickerItem]) async {
        selectedAttachments.removeAll()

        for item in items {
            let isVideo = item.supportedContentTypes.contains { $0.conforms(to: .movie) }
            if isVideo {
                if let attachment = await loadVideoAttachment(from: item) {
                    selectedAttachments.append(attachment)
                }
                continue
            }

            guard let data = try? await item.loadTransferable(type: Data.self),
                  let image = PlatformImage(data: data) else { continue }

            if Int64(data.count) > MessageSizeLimits.maxUploadBytes {
                Log.error("Photo too large", category: "MessageInput")
                continue
            }

            let mimeType = item.supportedContentTypes.first?.preferredMIMEType ?? "image/jpeg"
            selectedAttachments.append(
                MediaAttachment(
                    originalData: data,
                    mimeType: mimeType,
                    displayImage: image
                )
            )
        }
    }

    /// Imports a picked video to a temp file and derives a poster frame + duration.
    /// The bytes stay on disk (not in memory) — the upload path transcodes from `videoURL`.
    private func loadVideoAttachment(from item: PhotosPickerItem) async -> MediaAttachment? {
        guard let movie = try? await item.loadTransferable(type: PickedMovie.self) else {
            Log.error("Failed to load picked video", category: "MessageInput")
            return nil
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: movie.url.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        if fileSize > MessageSizeLimits.maxVideoSourceBytes {
            Log.error("Video too large (\(fileSize) bytes)", category: "MessageInput")
            try? FileManager.default.removeItem(at: movie.url)
            return nil
        }

        let asset = AVURLAsset(url: movie.url)
        let duration = (try? await asset.load(.duration))?.seconds
        // A poster is what the transcript bubble and the upload thumbnail draw, so it is worth
        // synthesising one when the asset will not yield a frame. It is no longer load-bearing
        // for the composer strip: that used to drop posterless attachments out of its array and
        // misalign every index it handed back, and it now keeps the slot and draws a placeholder
        // itself. `videoPlaceholderPoster()` is optional too — a promise made here could not have
        // held that invariant anyway.
        let poster = (try? await MediaOptimizer.generateVideoThumbnail(from: movie.url))
            .flatMap { PlatformImage(data: $0) }
            ?? Self.videoPlaceholderPoster()

        return MediaAttachment(
            videoURL: movie.url,
            poster: poster,
            duration: duration
        )
    }

    private static func videoPlaceholderPoster() -> PlatformImage? {
        #if canImport(UIKit)
        let size = CGSize(width: 320, height: 320)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            UIColor(white: 0.12, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
        #else
        return nil
        #endif
    }

    /// Whether a picked, pasted or dropped file goes as a photo — by its name, never by whether
    /// the bytes draw: `NSImage` draws a PDF's first page, so a dropped PDF went as a picture of
    /// it (2026-10-14).
    nonisolated static func sendsAsImage(_ url: URL) -> Bool {
        ["jpg", "jpeg", "png", "heic", "gif", "webp", "bmp", "tiff"].contains(url.pathExtension.lowercased())
    }

    func handlePickedFiles(_ urls: [URL]) {
        for url in urls {
            if Self.sendsAsImage(url) {
                loadImages(from: [url])
            } else {
                do {
                    try MessageValidator.validateFile(at: url)
                    selectedFileURLs.append(url)
                } catch let error as MessageValidationError {
                    ErrorRouter.shared.report(error)
                } catch {
                    ErrorRouter.shared.report(error)
                }
            }
        }
    }

    private func loadImages(from urls: [URL]) {
        for url in urls {
            guard url.startAccessingSecurityScopedResource() else { continue }
            defer { url.stopAccessingSecurityScopedResource() }

            guard let data = try? Data(contentsOf: url),
                  let image = PlatformImage(data: data) else { continue }

            if Int64(data.count) > MessageSizeLimits.maxUploadBytes { continue }

            let mimeType = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "image/jpeg"
            selectedAttachments.append(
                MediaAttachment(
                    originalData: data,
                    mimeType: mimeType,
                    displayImage: image
                )
            )
        }
    }
}
