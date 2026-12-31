//
//  TransferSilence.swift
//  Construct Messenger
//
//  When a transfer that has stopped moving ends. Not when a long one does: until 2026-12-11 an
//  upload had 300 s and a download 180 s in all, so a file too large for the link in that time
//  never got through, however many times it was tried. A 70 MB video at 3 Mbit/s was cut at 300 s.
//

import Foundation
import GRPCCore
import os

enum TransferSilence {
    /// Runs `transfer`, which calls its argument each time something moved, and ends it with
    /// `GRPCClientError.mediaTransferStalled` once nothing has for `limit`. The start counts as a
    /// move, so the wait for a connection and the server's answer have the same limit.
    ///
    /// `replaced` says that the connection under it is no longer the one new calls get. What is under
    /// way there may still finish, so it goes on while it moves; but silence on a connection already
    /// given up is not waited out: `afterReplaced`, and nothing at all when it has carried nothing
    /// yet. On 2026-12-25 an album stood for 46 s on a direct connection the route had left.
    ///
    /// A gRPC call need not answer to cancellation, so this does not wait for the one it ends.
    static func ends<Result: Sendable>(
        after limit: Duration = .seconds(NetworkTiming.Media.silenceSeconds),
        afterReplaced: Duration = .seconds(NetworkTiming.Media.silenceOnReplacedSeconds),
        replaced: @Sendable @escaping () -> Bool,
        _ transfer: @Sendable @escaping (_ moved: @Sendable @escaping () -> Void) async throws -> Result
    ) async throws -> Result {
        let last = OSAllocatedUnfairLock(initialState: (move: ContinuousClock.now, moved: false))
        let work = Task<Result, Error> {
            try await transfer { last.withLock { $0 = (.now, true) } }
        }
        let silence = Task<Void, Error> {
            while true {
                // Asked before `last` is read: a transfer that moved and then lost its connection
                // between the two would count as one that never moved, and end at once.
                let isReplaced = replaced()
                let (move, moved) = last.withLock { $0 }
                let end = move + Self.allowed(limit, afterReplaced, replaced: isReplaced, moved: moved)
                let now = ContinuousClock.now
                if end <= now { return }
                // Looked at again each second: nobody tells a transfer that its route moved.
                try await Task.sleep(until: min(end, now + look), clock: .continuous)
            }
        }
        Task { _ = try? await work.value; silence.cancel() }
        do {
            try await withTaskCancellationHandler {
                try await silence.value
            } onCancel: {
                silence.cancel()
            }
        } catch is CancellationError {
            if Task.isCancelled {
                work.cancel()
                throw CancellationError()
            }
            // The transfer finished first.
            return try await work.value
        }
        work.cancel()
        throw GRPCClientError.mediaTransferStalled
    }

    private static let look = Duration.seconds(1)

    /// How long a transfer may say nothing.
    static func allowed(_ limit: Duration, _ afterReplaced: Duration, replaced: Bool, moved: Bool) -> Duration {
        guard replaced else { return limit }
        return moved ? min(limit, afterReplaced) : .zero
    }
}

extension RPCWriter {
    /// `write`, so that it returns when the network is ready for more. gRPC does hold a write back
    /// while the one before is not taken, but a new stream learns of it a few milliseconds late,
    /// and a loop of writes is faster: 43 MB of 62 went into memory at once (2026-12-11), the ring
    /// showed them as sent, and their sending looked like silence. With the pause, two chunks do.
    /// At 64 KB a chunk it allows some 400 Mbit/s.
    func writePaced(_ element: Element) async throws {
        try await write(element)
        try await Task.sleep(for: .milliseconds(1))
    }
}
