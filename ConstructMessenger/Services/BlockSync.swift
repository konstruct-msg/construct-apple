//
//  BlockSync.swift
//  ConstructMessenger
//
//  A block lives in two places: the local flag, which drops what arrives, and the server's
//  `user_blocks` row, which refuses a call. Each was sent to the server once, best-effort, and a
//  lost unblock left the row for good — the person shown as unblocked here could not be called
//  ("Call not allowed", TODO 170, 2026-10-18). Now the wanted state is queued per person and
//  resent until the server answers, and the server's list is read back after the queue drains.
//

import Foundation
import GRPCCore

/// Storage and the platform's error adapter. Wishes, settlement and reconciliation are the
/// core's `BlockWishes` (todo 378/B4). No cached state: a replaced account store is read afresh.
@MainActor
final class BlockSync {
    static let shared = BlockSync()
    nonisolated static let storageKey = "block-sync:pending"
    nonisolated static let earlierKey = "block_sync_pending"
    /// 2027-03-01 UTC: remove the JSON reader then; `BlockSyncTests` fails on that day.
    nonisolated static let earlierReadUntil = Date(timeIntervalSince1970: 1_803_859_200)

    private let store: () -> any KeyValueStore
    private let defaults: UserDefaults

    init(store: @escaping () -> any KeyValueStore = { LocalRepositories.keyValue }, defaults: UserDefaults = .standard) {
        self.store = store
        self.defaults = defaults
    }

    func record(_ userId: String, blocked: Bool, reason: String? = nil) throws {
        let wishes = try load()
        wishes.record(accountId: userId, blocked: blocked, reason: reason)
        try save(wishes)
    }

    func pending() throws -> [BlockWish] { try load().pending() }

    func settled(_ sent: BlockWish) throws {
        let wishes = try load()
        wishes.settled(sent: sent)
        try save(wishes)
    }

    func toAdopt(serverBlocked: [String], blockedHere: [String]) throws -> [String] {
        try load().toAdopt(serverBlocked: serverBlocked, blockedHere: blockedHere)
    }

    nonisolated static func disposition(after error: Error) -> BlockSyncDisposition {
        blockSyncDisposition(failure: failureKind(error))
    }

    /// A platform error without a server status is no answer, even when it is unfamiliar.
    nonisolated static func failureKind(_ error: Error) -> SendFailureKind {
        if let rpc = error as? RPCError { return .status(code: UInt32(rpc.code.rawValue)) }
        return .noAnswer
    }

    private struct StoreUnavailable: Error {}

    private func load() throws -> BlockWishes {
        let storage = store()
        // The launch moves Core Data before starting the runtime. Never put contact ids back
        // in plain defaults if that move has not finished, or if the encrypted store is closed.
        guard !(storage is DefaultsKeyValueStore) else { throw StoreUnavailable() }
        if let kept = try storage.get(Self.storageKey) {
            let wishes = BlockWishes.fromBytes(kept: kept)
            // A crash after the CFE write but before deleting JSON leaves both. CFE wins.
            defaults.removeObject(forKey: Self.earlierKey)
            return wishes
        }
        let wishes = BlockWishes()
        if let earlier = defaults.data(forKey: Self.earlierKey), Date() < Self.earlierReadUntil {
            // JSON only for an earlier build's format, read once until the date above. A bad
            // read or refused write throws and keeps the only copy for the next attempt.
            let entries = try JSONDecoder().decode([String: EarlierIntent].self, from: earlier)
            for (id, intent) in entries {
                wishes.record(accountId: id, blocked: intent.blocked, reason: intent.reason)
            }
            try storage.put(Self.storageKey, try wishes.toBytes())
            defaults.removeObject(forKey: Self.earlierKey)
        }
        return wishes
    }

    private func save(_ wishes: BlockWishes) throws {
        // Keep the empty CFE too, so an earlier JSON copy can never resurrect a settled wish.
        try store().put(Self.storageKey, try wishes.toBytes())
    }

    private struct EarlierIntent: Decodable {
        let blocked: Bool
        let reason: String?
    }
}

/// Runs the queue, then reads the server's list. One pass at a time; a request during a pass
/// starts another after it, so a wish recorded mid-pass is never overtaken by the read-back.
@MainActor
final class BlockSyncService {
    static let shared = BlockSyncService()
    private let queue: BlockSync
    private let send: (BlockWish) async throws -> Void

    // Tests inject the RPC call and drive flush. Live block/unblock, foreground scheduling and
    // server-list read-back still need device verification; failures log under BlockSync.
    init(queue: BlockSync = .shared, send: @escaping (BlockWish) async throws -> Void = { wish in
        if wish.blocked {
            _ = try await UserServiceClient.shared.blockUser(userId: wish.accountId, reason: wish.reason)
        } else {
            _ = try await UserServiceClient.shared.unblockUser(userId: wish.accountId)
        }
    }) {
        self.queue = queue
        self.send = send
    }

    private var running: Task<Void, Never>?
    private var again = false

    /// Records the wish and sends it. The caller has already set the local flag.
    ///
    /// The person's own block, on this device, so the intake key they hold is retired. A block
    /// adopted from the server's list (`readBack`) does not come through here and does not rotate.
    func request(_ userId: String, blocked: Bool, reason: String? = nil) {
        do {
            try queue.record(userId, blocked: blocked, reason: reason)
            sync()
        } catch {
            Log.error("Block sync: wish not saved: \(error)", category: "BlockSync")
        }
        if blocked {
            Task { await IntakeCredentialService.shared.rotate(dropping: userId) }
        }
    }

    func sync() {
        guard running == nil else { again = true; return }
        running = Task { [weak self] in
            await self?.pass()
            guard let self else { return }
            self.running = nil
            if self.again { self.again = false; self.sync() }
        }
    }

    private func pass() async {
        var attempt: UInt32 = 0
        while true {
            let failure: Error
            do {
                guard let stoppedBy = try await flush() else {
                    await readBack()
                    return
                }
                failure = stoppedBy
            } catch {
                Log.error("Block sync: queue not read or saved — next foreground: \(error)", category: "BlockSync")
                return
            }
            guard let delayMs = blockSyncBackoffMs(attempt: attempt) else { break }
            attempt += 1
            if failure is VeilTunnelNotUp {
                guard await VeilTunnelWait.untilRouted() else { break }
            } else {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
        }
        Log.info("Block sync: still queued — next foreground", category: "BlockSync")
    }

    /// Nil when the queue is empty; otherwise the failure that stopped it.
    func flush() async throws -> Error? {
        for wish in try queue.pending() {
            do {
                try await send(wish)
            } catch {
                switch BlockSync.disposition(after: error) {
                case .retry:
                    return error
                case .drop:
                    Log.error("Block sync refused for \(wish.accountId.prefix(8))… (blocked=\(wish.blocked)): \(error)", category: "BlockSync")
                }
            }
            try queue.settled(wish)
        }
        return nil
    }

    private func readBack() async {
        let serverBlocked: [String]
        do {
            serverBlocked = try await UserServiceClient.shared.getBlockedUserIds()
        } catch {
            Log.info("Block sync: server list not read (\(type(of: error)))", category: "BlockSync")
            return
        }
        let contacts = LocalRepositories.contacts
        let adopt: [String]
        do {
            adopt = try queue.toAdopt(
                serverBlocked: serverBlocked,
                blockedHere: serverBlocked.filter { (try? contacts.isBlocked($0)) == true }
            )
        } catch {
            Log.error("Block sync: queue not read for server list: \(error)", category: "BlockSync")
            return
        }
        var shown = 0
        for userId in adopt where (try? contacts.setBlocked(userId, true)) == true { shown += 1 }
        if shown > 0 {
            Log.info("Block sync: \(shown) server block(s) were not shown here — now shown", category: "BlockSync")
        }
    }
}
