import Foundation

/// The media downloads under way, one for each media id however many views ask for it, and the
/// ones the person stopped.
@MainActor
final class MediaDownloads {
    private var running: [String: Task<Data, Error>] = [:]
    /// Not started again by a row that scrolls into view or by the prefetch — only by being asked
    /// for. In memory: the next launch may try again.
    private var stopped: Set<String> = []

    func wasStopped(_ mediaId: String) -> Bool { stopped.contains(mediaId) }

    /// Stop the download for everyone waiting for it; each of them sees `CancellationError`.
    func stop(_ mediaId: String) {
        stopped.insert(mediaId)
        // Out of the table at once, so that asking again starts a new one instead of joining
        // the one that is ending.
        running.removeValue(forKey: mediaId)?.cancel()
    }

    /// The bytes of `mediaId`: by the download under way, or by `download`.
    func data(_ mediaId: String, _ download: @escaping @MainActor () async throws -> Data) async throws -> Data {
        stopped.remove(mediaId)
        let task = running[mediaId] ?? Task { try await download() }
        running[mediaId] = task
        defer { if running[mediaId] == task { running[mediaId] = nil } }
        do {
            return try await task.value
        } catch {
            // However the network put it: a download that was stopped did not fail.
            throw task.isCancelled ? CancellationError() : error
        }
    }
}
