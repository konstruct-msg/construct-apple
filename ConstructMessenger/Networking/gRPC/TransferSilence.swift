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
    /// A gRPC call need not answer to cancellation, so this does not wait for the one it ends.
    static func ends<Result: Sendable>(
        after limit: Duration = .seconds(NetworkTiming.Media.silenceSeconds),
        _ transfer: @Sendable @escaping (_ moved: @Sendable @escaping () -> Void) async throws -> Result
    ) async throws -> Result {
        let lastMove = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let work = Task<Result, Error> {
            try await transfer { lastMove.withLock { $0 = .now } }
        }
        let silence = Task<Void, Error> {
            while true {
                let end = lastMove.withLock { $0 } + limit
                if end <= .now { return }
                try await Task.sleep(until: end, clock: .continuous)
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
