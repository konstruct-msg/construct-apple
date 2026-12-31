//
//  MessageQueueManager.swift
//  Construct Messenger
//
//  Manages message queue for offline/online scenarios
//

import Foundation
import os.log

@MainActor
@Observable
class MessageQueueManager {
    static let shared = MessageQueueManager()

    private let networkManager = NetworkReachabilityManager.shared
    private var reachabilityTask: Task<Void, Never>?
    private var checkTimer: Timer?

    private var clock = OutboxClock()
    @ObservationIgnored private var canSend: () -> Bool = MessageQueueManager.liveCanSend
    private static let liveCanSend: () -> Bool = {
        NetworkReachabilityManager.shared.isReachable && CryptoManager.shared.isCoreReady
    }

    private init() {
        // Skip setup in preview mode
        if !PreviewDetector.isRunningInPreview {
            resetStuckSendingMessages()
            resumeQueuedMessages()
            setupSubscribers()
            startPeriodicCheck()
            Log.info("MessageQueueManager initialized", category: "MessageQueue")
        }
    }

    // MARK: - Setup

    /// A `.sending` row at launch belongs to a process that is gone: `clock` does not
    /// survive it, so the live timeout never sees the row. Put retryable messages back in
    /// `.queued` so the startup pass sees them without opening the chat. An upload placeholder
    /// is retired instead — writing `.queued` there turned its sentinel into a text message.
    ///
    /// No age threshold. The owner is this process, and every `.sending` row it does not have in
    /// `clock` is already orphaned. Waiting N minutes would leave a kill from a few seconds
    /// ago spinning until a later launch.
    private func resetStuckSendingMessages() {
        let ceiling = Int16(clamping: FeatureFlags.maxMessageRetryAttempts)
        // On the main actor, as every send that registers in `clock` is: none lands
        // between this read and the writes below.
        let owned = Set(clock.sending.keys)
        guard let stuck = try? LocalRepositories.messages.ownMessages(in: .sending, limit: .max),
              !stuck.isEmpty else { return }
        var requeued = 0
        var exhausted = 0
        var retired = 0
        for message in stuck {
            let disposition = StuckSend.disposition(
                statusIsSending: message.deliveryStatus == .sending,
                ownedByThisProcess: owned.contains(message.id),
                bodyIsUploadSentinel: UploadPlaceholderBody.isSentinel(message.payload.displayString)
            )
            guard let stored = StuckSend.write(
                disposition: disposition,
                retryCount: message.retryCount,
                retryCeiling: ceiling
            ) else { continue }
            // Through the repository (messages B2): the status under the store's rule, then
            // the retry budget.
            _ = try? LocalRepositories.messages.setDeliveryStatus(message.id, stored.status)
            _ = try? LocalRepositories.messages.setRetryCount(message.id, stored.retryCount)
            switch disposition {
            case .leave: break
            case .restoreSend:
                if stored.status == .queued { requeued += 1 } else { exhausted += 1 }
            case .retirePlaceholder: retired += 1
            }
        }
        guard requeued > 0 || exhausted > 0 || retired > 0 else { return }
        Log.info(
            "Orphaned sends: \(requeued) requeued, \(exhausted) out of retries, \(retired) upload placeholder(s) retired",
            category: "MessageQueue"
        )
    }

    /// What the last process left queued waits for a pass like everything else.
    private func resumeQueuedMessages() {
        for message in (try? LocalRepositories.messages.ownMessages(in: .queued, limit: .max)) ?? [] {
            clock.ended(message.id, .queued)
        }
    }

    private func setupSubscribers() {
        // Monitor network reachability using @Observable tracking
        reachabilityTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await withCheckedContinuation { continuation in
                    withObservationTracking {
                        _ = self.networkManager.isReachable
                    } onChange: {
                        continuation.resume()
                    }
                }
                guard !Task.isCancelled, self.networkManager.isReachable else { continue }
                Log.info("Network available - checking for queued messages", category: "MessageQueue")
                self.clock.pathIsBack()
                self.processQueuedMessages()
            }
        }
    }

    // MARK: - Message Tracking

    func markMessageAsSending(_ messageId: String) {
        clock.began(messageId)
    }

    /// Every path that writes how a send ended says so here, or the send stays "in flight" for
    /// this process and every tick runs the queue for it.
    func sendEnded(_ messageId: String, _ status: DeliveryStatus) {
        clock.ended(messageId, status)
    }

    /// The stream opened — also the first time in a process, which is what starts this manager
    /// when no chat is opened.
    func pathIsBack() {
        clock.pathIsBack()
        if let userId = AuthSessionManager.shared.currentUserId {
            DurablePhotoUploads.shared.resume(currentUserId: userId)
        }
    }

#if DEBUG
    /// Tests: whether a pass may run as the test says; nil puts the live answer back.
    func useCanSendForTesting(_ answer: (() -> Bool)?) {
        canSend = answer ?? Self.liveCanSend
    }

    /// Tests: what the clock holds, and a clean one.
    var clockForTesting: OutboxClock {
        get { clock }
        set { clock = newValue }
    }
#endif

    // MARK: - Periodic Check

    private func startPeriodicCheck() {
        // Check every 5 seconds for stuck messages
        checkTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkForStuckMessages() }
        }
        Log.info("Started periodic message queue check", category: "MessageQueue")
    }

    private func stopPeriodicCheck() {
        checkTimer?.invalidate()
        checkTimer = nil
    }

    /// Check for messages that have been stuck in sending state too long
    func checkForStuckMessages() {
        // The clock is the source of truth for "how long have we been sending".
        // Do NOT infer from `Message.timestamp` - that is message creation time,
        // and using it here causes false timeouts and retry storms.
        let timedOutIds = clock.takeTimedOut(after: APIConstants.messageSendTimeout)
        if !timedOutIds.isEmpty {
            handleTimedOutMessages(timedOutIds)
        }
        runQueuedPassIfDue()
    }

    /// The queue's own pass. Without a network, an account or the core it would only spend
    /// attempts, so it stays due.
    private func runQueuedPassIfDue() {
        guard clock.passIsDue(), canSend(), let currentUserId = AuthSessionManager.shared.currentUserId else { return }
        let waiting = clock.waiting
        let still = MessageRetryManager.shared.processQueued(waiting, currentUserId: currentUserId)
        clock.passRan(stillWaiting: still)
        Log.info("Queue pass: \(waiting.count) waiting, \(still.count) still to send", category: "MessageQueue")
    }

    private func handleTimedOutMessages(_ messageIds: [String]) {
        for messageId in messageIds {
            // Read and written through the repository (messages B2).
            if (try? LocalRepositories.messages.message(messageId))?.deliveryStatus == .sending {
                Log.info("Message \(messageId) timed out, marking as queued", category: "MessageQueue")
                _ = try? LocalRepositories.messages.setDeliveryStatus(messageId, .queued)
                clock.ended(messageId, .queued)
            }
        }
        // Try to resend if network is available (gRPC reconnects automatically)
        if networkManager.isReachable { processQueuedMessages() }
    }

    // MARK: - Process Queued Messages

    /// Process all queued messages (called when network is restored).
    func processQueuedMessages() {
        guard networkManager.isReachable else {
            Log.debug("Cannot process queued messages - network not reachable", category: "MessageQueue")
            return
        }
        guard let currentUserId = AuthSessionManager.shared.currentUserId else {
            Log.debug("Cannot process queued messages - no current user", category: "MessageQueue")
            return
        }
        DurablePhotoUploads.shared.resume(currentUserId: currentUserId)
        MessageRetryManager.shared.processAllQueuedMessages(currentUserId: currentUserId)
        // The second queue, and a different question. The one above asks whether a message reached
        // the recipient; this one asks whether it reached all of their devices, which a message
        // marked `sent` can still fail. Before 2026-08-31 nothing asked it: a device skipped by a
        // failed fan-out stayed skipped, because the send that would have covered it had already
        // reported success. See §C of the multi-device plan.
        Task { @MainActor in
            await MultiDeviceSendCoordinator.shared.drainRetryQueue(currentUserId: currentUserId)
        }
    }
}
