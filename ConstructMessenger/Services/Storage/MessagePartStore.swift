//
//  MessagePartStore.swift
//  Construct Messenger
//
//  Where the parts of a message wait for each other. `LocalStore` keeps them, puts them together
//  and gives them up (core 0.103.0, `decisions/chunk-reassembly-moves-into-the-core.md`); nothing
//  here reads a part. A part's ratchet key is spent when it is decrypted, so a part that is lost
//  cannot be read again from a redelivery.
//

import CryptoKit
import Foundation

protocol MessagePartStore: Sendable {
    /// Takes one part, or a whole message, from the account `senderId`.
    func accept(senderId: String, part: MessagePart, receivedAt: Date) throws -> LocalPartOutcome
    /// Drops the messages whose parts stopped coming, and says which. How long they wait is the
    /// store's rule.
    func giveUp(now: Date) throws -> [LocalLostMessage]
}

final class LocalStoreMessagePartStore: MessagePartStore {

    private let store: LocalStore

    init(session: LocalStoreSession) {
        store = session.store
    }

    private init(store: LocalStore) {
        self.store = store
    }

    /// For an install still on Core Data, which has no `construct.db`: its import failed at launch
    /// and is tried again at the next one. Parts held here are lost when the process ends. Goes
    /// with Core Data (todo 409).
    static let inMemory: LocalStoreMessagePartStore = {
        let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        guard let store = try? LocalStore.inMemory(key: key) else {
            preconditionFailure("an in-memory store did not open")
        }
        return LocalStoreMessagePartStore(store: store)
    }()

    func accept(senderId: String, part: MessagePart, receivedAt: Date) throws -> LocalPartOutcome {
        try store.acceptMessagePart(senderId: senderId, part: part, receivedAt: receivedAt.unixMs)
    }

    func giveUp(now: Date) throws -> [LocalLostMessage] {
        try store.giveUpMessageParts(now: now.unixMs)
    }
}
