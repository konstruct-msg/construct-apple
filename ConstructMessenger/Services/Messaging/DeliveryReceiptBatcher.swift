//
//  DeliveryReceiptBatcher.swift
//  Construct Messenger
//
//  The delivery receipts this device owes (todo 426). What one receipt names, when it leaves, and
//  when one the server refused goes again are the core's (`OwedReceiptsState`, construct-rules
//  `receiving::owed_receipts`), the same for every client; here are the clock, the store and the
//  sending.
//
//  Until 0.105 this file held its own copy: `ReceiptBatchBuffer` (64 ids, per contact) and
//  `ReceiptFlushSchedule` (half a second direct, a 20 s grid under VEIL). Android had none and
//  sent a receipt per message per device: a phone back online after 18 messages from a person with
//  two devices sent 36 into the server's limit of 30 a minute (stand of 2026-12-17). The rule went
//  to the core, and here it lost what it did not have: a receipt the server refused was gone, and
//  one waiting in memory died with the process.
//

import Foundation
#if os(iOS)
import UIKit
#endif

/// Holds what is owed, wakes when the core says the next receipt is due, sends it, and tells the
/// core which devices did not take it.
///
/// Kept in `LocalRepositories.keyValue` after every change, as `FanoutRetryQueue` is: the ids say
/// who one talks to, and a receipt whose process died must still go.
@MainActor
final class DeliveryReceiptBatcher {

    static let shared: DeliveryReceiptBatcher = {
        let batcher = DeliveryReceiptBatcher(
            store: { LocalRepositories.keyValue },
            send: { receipt in
                await OutboundSessionService.shared.sendEncryptedDeliveryReceipt(
                    messageIds: receipt.messageIds,
                    to: receipt.peerId,
                    onlyDevices: receipt.onlyDevices
                )
            },
            enabled: { DeliveryReceiptPreference.sends },
            blocked: { BlockedContacts.isBlocked($0) },
            canSend: { NetworkReachabilityManager.shared.isReachable && CryptoManager.shared.isCoreReady },
            watchedPath: { TransportRouterMirror.shared.isUsingVEIL },
            now: { Int64(Date().timeIntervalSince1970 * 1000) }
        )
        batcher.observeResignActive()
        return batcher
    }()

    /// The core's CFE (`OwedReceiptsState.toBytes`).
    static let storageKey = "construct.owedReceipts.v1"

    private let store: () -> any KeyValueStore
    /// Sends one receipt; answers with the devices that did not take it.
    private let send: (OwedReceipt) async -> [String]
    private let enabled: () -> Bool
    private let blocked: (String) -> Bool
    /// A pass without a path would only spend attempts on receipts that cannot leave.
    private let canSend: () -> Bool
    /// Receipts leave on a grid here: someone may be watching when this device answers.
    private let watchedPath: () -> Bool
    private let now: () -> Int64
    /// False in tests: a pass runs when the test calls `pass`, not on the real clock.
    private let wakes: Bool

    /// Drawn once per launch, so the instants receipts leave on are not the wall clock's.
    private let gridPhase = Int64.random(in: 0..<3_600_000)

    private var timer: Task<Void, Never>?
    /// The people owed a receipt since launch, for the send on leaving the foreground.
    private var owedPeers: Set<String> = []
    private var lifecycleObserver: (any NSObjectProtocol)?

    init(
        store: @escaping () -> any KeyValueStore,
        send: @escaping (OwedReceipt) async -> [String],
        enabled: @escaping () -> Bool,
        blocked: @escaping (String) -> Bool,
        canSend: @escaping () -> Bool,
        watchedPath: @escaping () -> Bool,
        now: @escaping () -> Int64,
        wakes: Bool = true
    ) {
        self.store = store
        self.send = send
        self.enabled = enabled
        self.blocked = blocked
        self.canSend = canSend
        self.watchedPath = watchedPath
        self.now = now
        self.wakes = wakes
    }

    private func observeResignActive() {
        #if os(iOS)
        // What waits goes now, not on the grid: leaving the app is the person's own action, so the
        // envelope is coupled to it, and a suspended app wakes no timer. Kept on disk it would not
        // be lost, but the checkmark would wait for the next launch.
        lifecycleObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { DeliveryReceiptBatcher.shared.flushNow() }
        }
        #endif
    }

    /// A message of `contactId` is in the transcript under `messageId`. Callers have already asked
    /// `ReceiptResendThrottle`.
    func owe(messageId: String, to contactId: String) {
        guard enabled() else { return }
        guard changing({ $0.owe(peerId: contactId, messageId: messageId, nowMs: now()) }) else { return }
        owedPeers.insert(contactId)
        schedule()
    }

    /// A real message is about to go out to `contactId` — send what waits for them with it.
    ///
    /// Called from `OutboundMessagePipeline`. In a live conversation this is what actually delivers
    /// the checkmark, and it costs nothing: the outgoing frame the observer is about to see is the
    /// user's own send, so the receipt beside it says nothing the send did not already say.
    func flushPiggyback(to contactId: String) {
        let receipts = changing { $0.takeFor(peerId: contactId, nowMs: now()) }
        guard !receipts.isEmpty else { return }
        Task { await sendAll(receipts) }
    }

    /// Sends what waits for everyone heard from since launch, without waiting for the core's time.
    func flushNow() {
        let peers = owedPeers
        owedPeers.removeAll()
        let receipts = changing { state in peers.sorted().flatMap { state.takeFor(peerId: $0, nowMs: now()) } }
        guard !receipts.isEmpty else { return }
        Task { await sendAll(receipts) }
    }

    /// The stream is up, also for the first time after a launch: what was kept goes when it is due.
    func pathIsBack() {
        schedule()
    }

    /// Sends what is due and sets the timer for the next one.
    func pass() async {
        guard canSend() else { return }
        await sendAll(changing { $0.takeDue(nowMs: now(), gridPhaseMs: grid()) })
        schedule()
    }

    private func sendAll(_ receipts: [OwedReceipt]) async {
        for receipt in receipts {
            if receipt.messageIds.count > 1 {
                PerformanceMetrics.shared.record(.receiptsBatched, label: "\(receipt.messageIds.count)")
            }
            // Switched off, or the person blocked, since the message came: not sent and not kept.
            let missed = enabled() && !blocked(receipt.peerId) ? await send(receipt) : []
            changing { $0.settled(id: receipt.id, missedDevices: missed) }
            if !missed.isEmpty {
                Log.info(
                    "Receipt for \(receipt.messageIds.count) message(s) missed \(missed.count) device(s) — kept",
                    category: "OutboundSession"
                )
            }
        }
    }

    /// One timer, for the nearest receipt. Without a path there is none: `pathIsBack` sets it.
    private func schedule() {
        timer?.cancel()
        timer = nil
        guard wakes, canSend(), let due = load().nextDue(nowMs: now(), gridPhaseMs: grid()) else { return }
        let wait = max(0, due - now())
        timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000)
            guard !Task.isCancelled, let self else { return }
            self.timer = nil
            await self.pass()
        }
    }

    private func grid() -> Int64? { watchedPath() ? gridPhase : nil }

    // MARK: - Storage

    /// Load, change, save. On the main actor, so no other change comes between.
    @discardableResult
    private func changing<T>(_ body: (OwedReceiptsState) -> T) -> T {
        let state = load()
        let result = body(state)
        save(state)
        return result
    }

    private func load() -> OwedReceiptsState {
        guard let kept = try? store().get(Self.storageKey) else { return OwedReceiptsState() }
        return OwedReceiptsState.fromBytes(kept: kept)
    }

    private func save(_ state: OwedReceiptsState) {
        do {
            if state.isEmpty() {
                try store().remove(Self.storageKey)
            } else {
                try store().put(Self.storageKey, try state.toBytes())
            }
        } catch {
            Log.error("Owed receipts not saved — they will not survive a restart: \(error)", category: "OutboundSession")
        }
    }

    /// Everything owed dropped — the store was the last account's (the ownership gate).
    func removeAll() {
        timer?.cancel()
        timer = nil
        owedPeers.removeAll()
        try? store().remove(Self.storageKey)
    }

    #if DEBUG
    /// Test seam: the ids that would go to `contactId` now. Read from a copy; nothing is taken.
    func owedIdsForTesting(to contactId: String) -> [String] {
        load().takeFor(peerId: contactId, nowMs: now()).flatMap(\.messageIds)
    }

    /// Test seam: drop whatever is owed without sending it.
    func discardForTesting() {
        removeAll()
    }
    #endif
}

// MARK: - The preference

/// Whether this device tells a sender their message arrived. On by default.
///
/// A receipt says when this phone was online, and every one wakes the sender's phone with a push
/// the server cannot tell from a message (2026-10-19). Turning it off stops only what we send:
/// receipts from others still mark our messages delivered, so nobody loses a checkmark over
/// someone else's choice. Per device, like the rest of `UserDefaults`.
enum DeliveryReceiptPreference {
    static let key = "sendDeliveryReceipts"

    static var sends: Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }
}
