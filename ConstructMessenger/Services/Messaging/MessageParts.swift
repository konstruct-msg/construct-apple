//
//  MessageParts.swift
//  Construct Messenger
//
//  What a decrypted part leaves to handle: a whole message, or nothing yet. The core puts the
//  parts together and keeps the ones that wait (`MessagePartStore`); this says in the log what
//  became of them, and lets the core drop the ones that stopped coming.
//

import Foundation

@MainActor
final class MessageParts {

    static let shared = MessageParts()

    /// Parts wait for days, so looking for lost messages more often finds nothing.
    static let giveUpInterval: TimeInterval = 60 * 60

    private var lastGiveUp: Date?

    /// The message's body when `part` completes it. Nil when others are still to come, or when the
    /// part is damaged. Either way the envelope that brought it is done with: the key is spent, so a
    /// second delivery could not be read. Throws when the store did not keep the part.
    func accept(senderId: String, part: MessagePart, now: Date = Date()) throws -> Data? {
        giveUpIfDue(now: now)
        switch try LocalRepositories.messageParts.accept(senderId: senderId, part: part, receivedAt: now) {
        case .complete(let body):
            return body
        case .waiting:
            Log.debug("\(part.e2eMessageId.prefix(8))… part \(part.index) of \(part.total) kept", category: "MessageParts")
            return nil
        case .refused:
            Log.error("\(part.e2eMessageId.prefix(8))… part \(part.index) of \(part.total) is damaged — dropped", category: "MessageParts")
            PerformanceMetrics.shared.record(.undeliveredNoReceipt, label: "invalid_chunk")
            return nil
        }
    }

    private func giveUpIfDue(now: Date) {
        if let lastGiveUp, now >= lastGiveUp, now.timeIntervalSince(lastGiveUp) < Self.giveUpInterval { return }
        lastGiveUp = now
        do {
            for lost in try LocalRepositories.messageParts.giveUp(now: now) {
                Log.error(
                    "\(lost.messageId.prefix(8))… from \(lost.senderId.prefix(8))… given up: \(lost.held) of \(lost.total) parts came",
                    category: "MessageParts"
                )
                PerformanceMetrics.shared.record(.chunkReassemblyExpired, label: String(lost.messageId.prefix(8)))
            }
        } catch {
            Log.error("Lost messages not looked for: \(error)", category: "MessageParts")
        }
    }

    /// Every waiting part dropped, and not as a loss: they were the last account's, and the next
    /// one never received them.
    static func forgetAll() {
        SealedPartFiles().removeAll()
        do {
            _ = try LocalRepositories.messageParts.giveUp(now: .distantFuture)
        } catch {
            Log.error("Waiting parts not dropped: \(error)", category: "MessageParts")
        }
    }
}

extension MessagePart {
    /// The sender's own message id, which is the row's on every device; nil when the sender gave
    /// none (an all-zero id).
    var rowId: String? {
        e2eMessageId == "00000000-0000-0000-0000-000000000000" ? nil : e2eMessageId
    }
}
