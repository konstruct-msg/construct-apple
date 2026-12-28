import Foundation
import SwiftProtobuf

/// Runs the store's outgoing photo jobs. Tasks own only live RPCs; the store owns permission to
/// start an upload and the transition to the normal message outbox.
@MainActor
final class DurablePhotoUploads {
    static let shared = DurablePhotoUploads()

    private var running: [String: Task<Void, Never>] = [:]
    private var recovery: Task<Void, Never>?

    /// A route opened or returned. Run recovered jobs one at a time so relaunch does not load
    /// every pending photo's ciphertext into memory at once.
    func resume(currentUserId: String) {
        guard recovery == nil, let session = LocalRepositories.session else { return }
        recovery = Task {
            defer { recovery = nil }
            do {
                for id in try session.store.pendingPhotoIds() {
                    guard isCurrent(session, userId: currentUserId) else { break }
                    guard SuspendedAccount.allows(.words) else { return giveUpWaiting() }
                    guard let row = try session.store.message(id: id), !MessageRetryManager.isGivenUp(row) else { continue }
                    await start(id, session: session, currentUserId: currentUserId)?.value
                }
            } catch {
                Log.error("Photo outbox could not be enumerated: \(error)", category: "PhotoOutbox")
            }
        }
    }

    /// The account is suspended: every job is failed, and only the person starts it again.
    func giveUpWaiting() {
        do {
            for id in try LocalRepositories.session?.store.pendingPhotoIds() ?? [] { MessageRetryManager.giveUp(id) }
        } catch {
            Log.error("Photo outbox could not be enumerated: \(error)", category: "PhotoOutbox")
        }
    }

    /// A manual retry must not turn a durable job back into a picked image or a text message.
    func retryIfPending(_ id: String) -> Bool {
        guard let session = LocalRepositories.session,
              let userId = AuthSessionManager.shared.currentUserId,
              (try? session.store.pendingPhotoIds())?.contains(id) == true else { return false }
        start(id, session: session, currentUserId: userId)
        return true
    }

    func stop(_ id: String) {
        // Keep ownership until the cancelled task exits so another pass can't start it meanwhile.
        running[id]?.cancel()
    }

    @discardableResult
    func start(_ id: String, session: LocalStoreSession, currentUserId: String) -> Task<Void, Never>? {
        guard running[id] == nil, isCurrent(session, userId: currentUserId) else { return nil }
        let task = Task {
            defer {
                running[id] = nil
                MediaUploadProgressTracker.shared.clear(id)
            }
            let store = session.store
            do {
                guard let row = try store.message(id: id), row.fromUserId == currentUserId,
                      let job = try store.loadPhotoUpload(id: id) else { return }
                let album = try Self.albumTemplate(job.albumTemplate)
                _ = try store.setDeliveryStatus(id: id, status: DeliveryStatus.sending.rawValue)
                MediaUploadProgressTracker.shared.set(0, for: id)
                let hashHex = job.sha256.map { String(format: "%02x", $0) }.joined()
                try await BackgroundAssertion.run("media-upload") {
                    let ack = try await MediaManager.retryingTransfer(
                        "photo upload \(id.prefix(8)) (\(job.ciphertext.count / 1024) KB)",
                        delays: NetworkTiming.Media.retryDelaysNs,
                        waitForTunnel: { await VeilTunnelWait.untilMediaRouted() }
                    ) {
                        try Task.checkCancellation()
                        guard self.isCurrent(session, userId: currentUserId),
                              try store.pendingPhotoIds().contains(id) else { throw CancellationError() }
                        Log.debug("Starting photo upload RPC for \(id.prefix(8))…", category: "PhotoOutbox")
                        return try await MediaServiceClient.shared.uploadEncryptedFile(
                            job.ciphertext, sha256Hex: hashHex,
                            onProgress: { fraction in
                                Task { @MainActor in
                                    guard self.running[id] != nil else { return }
                                    MediaUploadProgressTracker.shared.set(fraction, for: id)
                                }
                            }
                        )
                    }
                    try Task.checkCancellation()
                    guard self.isCurrent(session, userId: currentUserId) else { return }
                    let content = try Self.acknowledgedContent(album, job: job, mediaId: ack.mediaId, url: ack.mediaURL)
                    guard try LocalStoreMessageStore(session: session).completePhotoUpload(id, content: content) else { return }

                    // This is the first handoff to the message sender. If the process stops
                    // here, startup sees a queued message and no remaining upload job.
                    Log.info("Photo ACK committed for \(id.prefix(8))…", category: "PhotoOutbox")
                    MessagePersistenceService.refreshPreview(ofChat: row.chatId)
                    MessageQueueManager.shared.sendEnded(id, .queued)
                    MessageRetryManager.shared.sendQueuedMessages(
                        inChat: row.chatId, recipientId: row.toUserId, currentUserId: currentUserId
                    )
                }
            } catch is CancellationError {
                // The row may already have gone. No network handoff or failure notification.
            } catch {
                guard isCurrent(session, userId: currentUserId),
                      (try? store.pendingPhotoIds())?.contains(id) == true else { return }
                Log.error("Photo upload \(id.prefix(8))… did not finish: \(error)", category: "PhotoOutbox")
                do {
                    _ = try store.setDeliveryStatus(id: id, status: DeliveryStatus.failed.rawValue)
                } catch {
                    Log.error("Photo failure could not be saved: \(error)", category: "PhotoOutbox")
                }
            }
        }
        running[id] = task
        return task
    }

    private func isCurrent(_ session: LocalStoreSession, userId: String) -> Bool {
        LocalRepositories.session === session && AuthSessionManager.shared.currentUserId == userId
    }

    private enum InvalidPhoto: Error { case template, acknowledgement }

    static func albumTemplate(_ bytes: Data) throws -> Shared_Proto_Messaging_V1_MediaAlbumMessage {
        let album = try Shared_Proto_Messaging_V1_MediaAlbumMessage(serializedBytes: bytes)
        guard album.items.count == 1, let item = album.items.first,
              item.mediaType == .image || item.mediaType == .animated,
              item.mediaID.isEmpty, item.fileURL.isEmpty,
              item.encryptionKey.isEmpty, item.fileHash.isEmpty, item.fileSize == 0 else {
            throw InvalidPhoto.template
        }
        return album
    }

    static func acknowledgedContent(
        _ album: Shared_Proto_Messaging_V1_MediaAlbumMessage, job: LocalPhotoUpload, mediaId: String, url: String
    ) throws -> Shared_Proto_Messaging_V1_MessageContent {
        guard album.items.count == 1, !mediaId.isEmpty else { throw InvalidPhoto.acknowledgement }
        var result = album
        result.items[0].mediaID = mediaId
        result.items[0].fileURL = url
        result.items[0].encryptionKey = job.key
        result.items[0].fileHash = job.sha256
        result.items[0].fileSize = UInt64(job.ciphertext.count)
        var content = Shared_Proto_Messaging_V1_MessageContent()
        content.mediaAlbum = result
        return content
    }
}
