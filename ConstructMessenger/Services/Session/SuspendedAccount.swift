//
//  SuspendedAccount.swift
//  Construct Messenger
//
//  The operator suspended this account: what it may still send, and where the app learns of it.
//
//  The rule is the core's (`AccountSuspension`, construct-rules `account::suspension`), one for
//  every client. The server refuses such an account whatever reaches another person, except a
//  sealed send: it names no account, so this app closes that one itself, in
//  `OutboundMessagePipeline.sendToRecipientDevices`. construct-docs
//  decisions/a-ban-closes-every-door-that-knows-the-account.md, todo 467.
//
//  Two sources, both needed: a refused call (`GRPCCallExecutor`), and `GetTrustStatus` each time
//  the message stream opens. Somebody who only writes in chats already begun is never refused, and
//  nothing but the second lifts a suspension.
//

import Foundation
import GRPCCore
import Observation

/// A send the suspended account may not make.
struct AccountSuspended: UserFacingError {
    var userText: UserText { UserText("account_suspended") }
}

@MainActor
@Observable
final class SuspendedAccount {

    static let shared = SuspendedAccount()

    /// In the account's key-value store, so it goes with the account.
    nonisolated static let key = "construct.accountSuspension.v1"
    nonisolated static let metadataKey = "construct-account-refusal"

    /// Mirrors the rule for the screens.
    private(set) var isSuspended: Bool

    /// The rule's state, asked from any thread. Replaced with the store it is kept in.
    nonisolated private static let lock = NSLock()
    nonisolated(unsafe) private static var held: AccountSuspension?

    private init() {
        isSuspended = !Self.allows(.words)
        NotificationCenter.default.addObserver(forName: .localStoreReplaced, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Self.shared.reload() }
        }
    }

    // MARK: - Asked

    nonisolated static func allows(_ outgoing: OutgoingKind) -> Bool {
        state().allows(outgoing: outgoing)
    }

    /// Whether `error` is the server saying that the account is suspended. Reads the error only.
    nonisolated static func isNamed(by error: any Error) -> Bool {
        guard let rpc = error as? RPCError else { return false }
        return AccountSuspension().refused(statusCode: UInt32(rpc.code.rawValue), trailer: trailer(of: rpc))
    }

    // MARK: - Told

    /// Every call made with the account's token reports its failure here.
    nonisolated static func callFailed(_ error: any Error) {
        guard let rpc = error as? RPCError else { return }
        let state = state()
        let wasOpen = state.allows(outgoing: .words)
        guard state.refused(statusCode: UInt32(rpc.code.rawValue), trailer: trailer(of: rpc)), wasOpen else { return }
        changed(state)
    }

    /// The message stream opened. A failed call is not an answer: the state stays as it was.
    nonisolated static func askServer(
        level: @Sendable () async throws -> Int = { try await SentinelServiceClient.shared.getTrustLevel().rawValue }
    ) async {
        // Of the store it was asked for: an answer for a signed-out account is not the next one's.
        let state = state()
        do {
            let level = try await level()
            // Whatever failed since it closed goes first (an upload cut short keeps its attempts),
            // or it would leave by itself the moment this opens.
            if !state.allows(outgoing: .words) { await shared.giveUpWaiting() }
            guard state === Self.state(), state.trustLevel(level: Int32(clamping: level)) else { return }
            changed(state)
        } catch {
            Log.info("Account standing not learned: \(error)", category: "Account")
        }
    }

    // MARK: - State

    nonisolated private static func changed(_ state: AccountSuspension) {
        let suspended = !state.allows(outgoing: .words)
        Log.info("Account \(suspended ? "suspended: messages and calls are closed" : "no longer suspended")", category: "Account")
        do {
            try LocalRepositories.keyValue.put(key, try state.toBytes())
        } catch {
            Log.error("Account suspension not kept: \(error)", category: "Account")
        }
        Task { @MainActor in shared.show() }
    }

    private func show() {
        let suspended = !Self.allows(.words)
        guard isSuspended != suspended else { return }
        isSuspended = suspended
        if suspended { giveUpWaiting() }
    }

    /// What was waiting is not sent now, and must not leave by itself when this is lifted, which
    /// may be weeks later. Under a suspension the queue's pass fails what it finds.
    private func giveUpWaiting() {
        guard let userId = AuthSessionManager.shared.currentUserId else { return }
        MessageRetryManager.shared.processAllQueuedMessages(currentUserId: userId)
        DurablePhotoUploads.shared.giveUpWaiting()
    }

    private func reload() {
        Self.lock.withLock { Self.held = nil }
        show()
    }

    nonisolated private static func state() -> AccountSuspension {
        lock.withLock {
            if let held { return held }
            do {
                let read = try LocalRepositories.keyValue.get(key).map { AccountSuspension.fromBytes(kept: $0) }
                    ?? AccountSuspension()
                held = read
                return read
            } catch {
                // The store is not readable yet. Not held, or a suspended account would stay open
                // for the life of the process.
                return AccountSuspension()
            }
        }
    }

    nonisolated private static func trailer(of error: RPCError) -> String? {
        Array(error.metadata[stringValues: metadataKey]).first
    }
}
