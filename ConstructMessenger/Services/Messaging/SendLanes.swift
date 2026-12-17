//
//  SendLanes.swift
//  Construct Messenger
//
//  Sends to one person leave one at a time, in the order they were written.
//

import Foundation

/// A line per person and kind of send; the work put in it runs in the order it was put.
///
/// The server orders a chat by arrival, and each send used to run on its own task: three messages
/// made of one long paste stood 3-2-1 for the peer (todo 423). Signal sends to a recipient through
/// one job queue; Android has the same lanes (`ChatSendLanes`, vault
/// `decisions/sends-to-one-person-leave-in-order.md`).
///
/// The place is taken by the call, so call it where the row is written. Work already in a lane must
/// not wait for work it puts in the same lane.
///
/// A message the path cut off is not waited for: it is `.queued`, `MessageRetryManager` sends it
/// later, and one written after it may arrive first. Waiting for it is the same decision over the
/// retry queue Android makes, and it goes to the core before a second client has it.
@MainActor
final class SendLanes {
    enum Lane {
        /// A message to the person.
        case message
        /// Its copy to our own devices. Behind its message, and it does not hold up the next one.
        case ownCopy
    }

    static let shared = SendLanes()

    private struct Key: Hashable {
        let peerId: String
        let lane: Lane
    }

    private var tails: [Key: Task<Void, Never>] = [:]

    @discardableResult
    func run(_ lane: Lane, to peerId: String, _ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let key = Key(peerId: peerId.lowercased(), lane: lane)
        let ahead = tails[key]
        let task = Task {
            await ahead?.value
            await work()
        }
        tails[key] = task
        Task {
            await task.value
            if tails[key] == task { tails[key] = nil }
        }
        return task
    }

    var isEmpty: Bool { tails.isEmpty }
}
