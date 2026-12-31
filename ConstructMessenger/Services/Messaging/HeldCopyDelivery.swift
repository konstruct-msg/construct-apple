//
//  HeldCopyDelivery.swift
//  Construct Messenger
//
//  One message's copy to one device, sent so that sending it twice is harmless (todo 435).
//

import Foundation

/// There is nothing to send: no copy is held and the message cannot be encrypted from its row.
struct NothingToSend: Error {}

/// The order of one copy: what is held goes first, a new one is held before it leaves, and a frame
/// is let go of when the server answered for it. How a frame is encrypted and sent is the
/// pipeline's, which hands both in.
@MainActor
struct HeldCopyDelivery {
    /// The message the copy is held under; nil for a control, which has no row and is never retried.
    let messageId: String?
    let deviceId: String
    let store: any HeldCopyStore
    /// Every frame of the copy on the current session. Nothing is held yet when it throws.
    let encrypt: () async throws -> [Data]
    /// One frame, out of `count`.
    let send: (_ payload: Data, _ index: Int, _ count: Int) async throws -> SendMessageResponse
    /// Between two frames.
    let pause: () async throws -> Void

    /// The server's answers, one per frame sent. Stops at the first frame not accepted: a partial
    /// set never reassembles.
    ///
    /// `encryptAgain`: the device could not read the bytes it has (a DECRYPTION_ERROR), so they are
    /// replaced and not offered again.
    func deliver(encryptAgain: Bool = false, now: Date = Date()) async throws -> [SendMessageResponse] {
        let held = encryptAgain ? [] : heldFrames(now: now)
        if !held.isEmpty {
            Log.info("Outbound: \(held.count) held frame(s) of \(messageId?.prefix(8) ?? "")… for \(deviceId.prefix(8))… sent again", category: "Outbound")
            do {
                return try await transmit(held)
            } catch let unsealed as FirstFlightNotSealed {
                // Written on a session since replaced. Its header names the sender, so it goes no
                // other way; nobody can have read it, so encrypting again makes no second message.
                Log.info("Outbound: held copy of \(messageId?.prefix(8) ?? "")… for \(deviceId.prefix(8))… cannot be sealed any more (\(unsealed.reason)) — encrypting again", category: "Outbound")
            }
        }
        let frames = try await encrypt()
        if let messageId {
            do {
                try store.hold(messageId: messageId, deviceId: deviceId, frames: frames, now: now)
            } catch {
                // The message goes all the same; only a retry after a lost answer is a second copy.
                Log.error("Outbound: copy of \(messageId.prefix(8))… for \(deviceId.prefix(8))… not held: \(error)", category: "Outbound")
            }
        }
        return try await transmit(frames.enumerated().map { LocalHeldFrame(index: UInt32($0), payload: $1) })
    }

    private func heldFrames(now: Date) -> [LocalHeldFrame] {
        guard let messageId else { return [] }
        do {
            return try store.held(messageId: messageId, deviceId: deviceId, now: now)
        } catch {
            Log.error("Outbound: held copy of \(messageId.prefix(8))… for \(deviceId.prefix(8))… not read: \(error)", category: "Outbound")
            return []
        }
    }

    private func transmit(_ frames: [LocalHeldFrame]) async throws -> [SendMessageResponse] {
        // What is left of a held copy ends with its last frame, so this is how many it had.
        guard let last = frames.last else { return [] }
        var responses: [SendMessageResponse] = []
        for (position, frame) in frames.enumerated() {
            if position > 0 { try await pause() }
            let response = try await send(frame.payload, Int(frame.index), Int(last.index) + 1)
            responses.append(response)
            guard RecipientSendReport.Copy(deviceId: deviceId, response: response, error: nil).accepted else {
                // Refused for good: the same bytes would be refused again, so a retry encrypts.
                if response.refusedCiphertext || (response.wasRefused && !response.retryable) {
                    frames[position...].forEach(done)
                }
                break
            }
            done(frame)
        }
        return responses
    }

    private func done(_ frame: LocalHeldFrame) {
        guard let messageId else { return }
        do {
            try store.done(messageId: messageId, deviceId: deviceId, index: frame.index)
        } catch {
            // Sent again, it is the same message to the server.
            Log.error("Outbound: frame \(frame.index) of \(messageId.prefix(8))… still held: \(error)", category: "Outbound")
        }
    }
}
