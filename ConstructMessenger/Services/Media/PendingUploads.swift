import CoreData
import Foundation

/// What an upload placeholder was made from, so its retry can run again — from whichever chat
/// screen shows the row. Until 2026-10-14 this lived in the chat's own `ChatSendCoordinator`: an
/// upload kept running after the chat was closed, but if it then failed, the retry on the
/// reopened chat (a new coordinator) found nothing and the files were lost.
///
/// In memory only. A placeholder that outlives the process is retired at launch (`StuckSend`),
/// and a picked file's URL would not be readable in the next one anyway.
@MainActor
final class PendingUploads {
    static let shared = PendingUploads()

    struct Payload {
        var attachments: [MediaAttachment] = []
        var fileURLs: [URL] = []
        var voice: Voice?
        var caption = ""
        let replyTo: TranscriptRow?
    }

    /// A recording. Its file is ours and goes when it is sent or its message is deleted.
    struct Voice {
        let url: URL
        let duration: TimeInterval
        let waveform: [Float]
    }

    private var payloads: [String: Payload] = [:]
    private var running: [String: Task<Void, Never>] = [:]

    init() {}

    func store(_ payload: Payload, for placeholderId: String) {
        payloads[placeholderId] = payload
    }

    /// The upload ended — sent, or never to be retried.
    func remove(_ placeholderId: String) {
        payloads[placeholderId] = nil
    }

    /// The payload, handed over once: a retry takes it, and a second tap finds nothing.
    func take(_ placeholderId: String) -> Payload? {
        payloads.removeValue(forKey: placeholderId)
    }

    /// Lowercased, as the store keeps every row's id: the row, its thumbnail, its progress and its
    /// retry are found by one string. In capitals the last three were kept under a name no row
    /// has, so a photo going up showed a grey box and a ring that only turned (2026-12-11).
    static func newPlaceholderId() -> String { UUID().uuidString.lowercased() }

    // MARK: - The upload

    /// Run the upload of a placeholder, then `send` what it made. The placeholder's row is the
    /// person's leave to send: with the row deleted — the cross on the ring, the message or the
    /// chat removed — the upload ends in `abandoned`, sends nothing and reports nothing. Until
    /// 2026-12-10 a photo deleted while it went up was sent all the same.
    func run<Uploaded: Sendable>(
        _ placeholderId: String,
        upload: @escaping @MainActor () async throws -> Uploaded,
        send: @escaping @MainActor (Uploaded) -> Void,
        failed: @escaping @MainActor (Error) -> Void,
        abandoned: @escaping @MainActor () -> Void = {}
    ) {
        // A row that could not be written was not taken back by anyone.
        let stood = isWanted(placeholderId)
        running[placeholderId] = Task {
            let result: Result<Uploaded, Error>
            do { result = .success(try await upload()) } catch { result = .failure(error) }
            running[placeholderId] = nil
            MediaUploadProgressTracker.shared.clear(placeholderId)
            // Nothing is awaited from here on, so a cross tapped now finds no row to delete.
            guard !stood || isWanted(placeholderId) else {
                Log.info("Upload of a deleted message ends here (placeholder \(placeholderId.prefix(8))…)", category: "ChatViewModel")
                remove(placeholderId)
                abandoned()
                return
            }
            switch result {
            case .success(let uploaded):
                remove(placeholderId)
                do {
                    try LocalRepositories.messages.delete([placeholderId])
                } catch {
                    Log.error("Placeholder \(placeholderId.prefix(8))… not deleted: \(error)", category: "ChatViewModel")
                }
                send(uploaded)
            case .failure(let error):
                failed(error)
            }
        }
    }

    /// Whether the placeholder still stands. A store that cannot answer has not said the message
    /// is gone.
    func isWanted(_ placeholderId: String) -> Bool {
        do {
            return try LocalRepositories.messages.message(placeholderId) != nil
        } catch {
            Log.error("Placeholder \(placeholderId.prefix(8))… not read: \(error)", category: "ChatViewModel")
            return true
        }
    }

    /// The upload is of no use any more: its message is being deleted.
    func stop(_ placeholderId: String) {
        DurablePhotoUploads.shared.stop(placeholderId)
        running.removeValue(forKey: placeholderId)?.cancel()
        if let voice = payloads.removeValue(forKey: placeholderId)?.voice {
            try? FileManager.default.removeItem(at: voice.url)
        }
    }

    /// The person stopped the upload: its message goes.
    func cancel(_ placeholderId: String, inChat chatId: String) {
        stop(placeholderId)
        do {
            try MessagePersistenceService().deleteMessages(
                withIds: [placeholderId], chatId: chatId, in: PersistenceController.shared.container.viewContext
            )
        } catch {
            Log.error("Stopped upload \(placeholderId.prefix(8))… not deleted: \(error)", category: "ChatViewModel")
        }
    }
}
