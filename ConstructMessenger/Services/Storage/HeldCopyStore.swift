//
//  HeldCopyStore.swift
//  Construct Messenger
//
//  The copies of our messages the server has not taken yet, as they were encrypted (todo 435,
//  `decisions/a-sealed-copy-has-one-id-known-before-it-is-sent.md`). A copy whose answer was lost
//  may already be in the recipient's mailbox: the same bytes sent again are the same message
//  there, the message encrypted again is a second one. How long a copy is held is the store's rule.
//

import Foundation

protocol HeldCopyStore: Sendable {
    /// Holds `frames`, the copy of `messageId` for `deviceId`, in place of one held before, and
    /// records the id the server will store each frame under. Before the copy is sent: the answer
    /// may never come.
    func hold(messageId: String, deviceId: String, frames: [Data], now: Date) throws
    /// The frames of that copy the server has not taken, in order; empty when none is held.
    func held(messageId: String, deviceId: String, now: Date) throws -> [LocalHeldFrame]
    /// The server took frame `index`, or refused it for good: it is not to be sent again.
    func done(messageId: String, deviceId: String, index: UInt32) throws
}

final class LocalStoreHeldCopyStore: HeldCopyStore {

    private let store: LocalStore

    init(session: LocalStoreSession) {
        store = session.store
    }

    /// For an install still on Core Data: in memory, as its message parts are
    /// (`LocalStoreMessagePartStore.inMemory`). A copy held here is lost when the process ends, and
    /// the message is then encrypted again. Goes with Core Data (todo 409).
    init(store: LocalStore) {
        self.store = store
    }

    func hold(messageId: String, deviceId: String, frames: [Data], now: Date) throws {
        try store.holdCopy(messageId: messageId, deviceId: deviceId, frames: frames, now: now.unixMs)
    }

    func held(messageId: String, deviceId: String, now: Date) throws -> [LocalHeldFrame] {
        try store.heldCopy(messageId: messageId, deviceId: deviceId, now: now.unixMs)
    }

    func done(messageId: String, deviceId: String, index: UInt32) throws {
        try store.heldFrameTaken(messageId: messageId, deviceId: deviceId, index: index)
    }
}
