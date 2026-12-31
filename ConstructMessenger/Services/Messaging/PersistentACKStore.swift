//
//  PersistentACKStore.swift
//  Construct Messenger
//
//  "Was this envelope processed already?", so a message the server sends again is not handled twice.
//
//  The core answers it for every message it is given, and keeps the marks in the store
//  (`processed_messages`, `OrchestratorCore.keepOpenedIn`). This is for what it is not given: a copy
//  for another device of ours, a message dropped from its envelope alone, a decryption error — and
//  for the check made before a redelivery is unsealed. Until core 0.108 the app kept a cache in
//  front of the marks and wrote them itself (decisions/one-ack-cache-one-durable-store.md).
//

import Foundation

final class PersistentACKStore: Sendable {

    static let shared = PersistentACKStore()

    private init() {}

    /// A store that does not answer reads as "not processed": a duplicate is then caught by the
    /// core, where a false "processed" would drop a live message.
    func isProcessed(_ messageId: String) -> Bool {
        do {
            return try LocalRepositories.processedMessages.isProcessed(messageId)
        } catch {
            Log.error("PersistentACKStore: check failed for \(messageId.prefix(8))…: \(error)", category: "PersistentACK")
            return false
        }
    }

    /// Marks a message the core is not given. Idempotent.
    func markProcessed(_ messageId: String, senderId: String) {
        do {
            try LocalRepositories.processedMessages.markProcessed(messageId, senderId: senderId, at: Date())
        } catch {
            Log.error("PersistentACKStore: failed to save ACK for \(messageId.prefix(8))…: \(error)", category: "PersistentACK")
        }
    }
}
