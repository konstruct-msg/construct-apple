//
//  StreamLifecycleCoordinator.swift
//  Construct Messenger
//
//  When messages are wanted: signed in, the crypto core up, the app not in the background. Opening
//  the stream and keeping it open is the core's (`MessageStreamManager`, `StreamLinkRunner`). Also
//  here: the startup key check, incoming message dispatch and delivery receipt marking.
//

import Foundation
import CoreData
#if canImport(UIKit)
import UIKit
#endif

@MainActor
final class StreamLifecycleCoordinator {
    private static weak var activeCoordinator: StreamLifecycleCoordinator?

    // MARK: - Dependencies

    private let streamManager: MessageStreamManager
    private let sessionCoordinator: SessionCoordinator
    private var viewContext: NSManagedObjectContext?

    // MARK: - Task management

    private var observationTasks: [Task<Void, Never>] = []
    private var backgroundDisconnectTask: Task<Void, Never>?
    private var foregroundSettleTask: Task<Void, Never>?
    private var isStarted = false

    /// Coalescing window for `appDidBecomeActive`. CallKit UI, Control Center and system alerts
    /// emit bursts of active/inactive transitions (observed 3 in one second during an incoming
    /// call); without this, each one re-ran the VEIL startup, thrashing the proxy. The stream does
    /// not wait for it.
    ///
    /// Build 587 thermal storm: active/background flaps every few seconds still drove VEIL
    /// verify after only 400ms of quiet. 1.2s covers a Control Center dismiss
    /// / app switch bounce without delaying a real foreground by much.
    private static let foregroundSettleDelay: Duration = .milliseconds(1_200)

    private static let backgroundGracePeriod: Duration = {
        #if os(macOS)
        return .seconds(300)
        #else
        return .seconds(15)
        #endif
    }()

    // MARK: - Key health state

    private var hasPerformedStartupOtpkCheck = false
    private var hasPrewarmedSessions = false
    private var lastForegroundKeyCheckAt: TimeInterval = 0
    private static let foregroundKeyCheckCooldownSeconds: TimeInterval = 300

    /// A push launch is already `.background`. `didEnterBackground` does not
    /// fire, so the grace timer — the thing that closes the stream — never starts.
    private var applicationIsBackground: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .background
        #else
        false
        #endif
    }

    // MARK: - Init

    init(streamManager: MessageStreamManager, sessionCoordinator: SessionCoordinator) {
        self.streamManager = streamManager
        self.sessionCoordinator = sessionCoordinator
    }

    // MARK: - Lifecycle

    func setContext(_ context: NSManagedObjectContext) {
        viewContext = context
        followSession()
    }

    func start() {
        if let active = Self.activeCoordinator, active !== self {
            Log.info("StreamLifecycle start superseding previous coordinator instance", category: "StreamLifecycle")
            active.stop()
        }
        guard !isStarted else {
            Log.debug("StreamLifecycle start ignored — already started", category: "StreamLifecycle")
            return
        }
        Self.activeCoordinator = self
        isStarted = true
        watchSession()
        setupAppLifecycleObservers()
        startIntakeRecheck()
    }

    /// Intake tags: what *our contacts* present to be let through without a token, so a window
    /// that drains does not degrade this device — it quietly puts everyone who writes to us back
    /// on the wallet. Published on every open stream (`onStreamConnected`) and rechecked here
    /// while the process lives, because a process can outlive the window it published: Konstruct
    /// Desktop runs for days with its window closed, and this coordinator belongs to the app, not
    /// to a window. Once per epoch is decided inside the call.
    private func startIntakeRecheck() {
        observationTasks.append(Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: IntakePublishing.recheckInterval)
                guard !Task.isCancelled else { return }
                await IntakeCredentialService.shared.publishTagWindowIfNeeded()
            }
        })
    }

    func stop() {
        isStarted = false
        foregroundSettleTask?.cancel()
        foregroundSettleTask = nil
        backgroundDisconnectTask?.cancel()
        backgroundDisconnectTask = nil
        observationTasks.forEach { $0.cancel() }
        observationTasks.removeAll()
        streamManager.disconnect()
        if Self.activeCoordinator === self {
            Self.activeCoordinator = nil
        }
    }

    // MARK: - Stream control

    /// Signed in with the core up, or not any more. Called on every change of either; a call that
    /// changes nothing does nothing.
    private func followSession() {
        guard isStarted else { return }
        guard AuthSessionManager.shared.sessionToken != nil else {
            streamManager.disconnect()
            return
        }
        startMessageStream()
    }

    private func startMessageStream() {
        // Without the core a message cannot be opened; `cryptoCoreReady` brings us back.
        guard viewContext != nil, CryptoManager.shared.isCoreReady else { return }
        guard !streamManager.isPaused else { return }
        guard shouldOpenMessageStream(applicationIsBackground: applicationIsBackground) else {
            Log.info("Background — not opening a MessageStream. A stream opened on a push launch stays online after iOS suspends the process, and the server skips the next push until that socket dies.", category: "StreamLifecycle")
            return
        }
        wireStreamCallbacks()
        streamManager.connect(reason: "signed in") { [weak self] message in
            self?.handleIncomingMessage(message)
        }
        if !hasPerformedStartupOtpkCheck {
            hasPerformedStartupOtpkCheck = true
            Task { [weak self] in
                guard let self else { return }
                let deviceId = KeychainManager.shared.loadDeviceID() ?? ""
                guard !deviceId.isEmpty else { return }
                let crypto = CryptoManager.shared
                guard crypto.orchestratorCore != nil else {
                    // Core not up yet (device may still be locked — protected data
                    // unavailable). oneTimePrekeyCount() would read 0 from the nil core
                    // and spuriously trigger the replace-all fallback below. Re-arm the
                    // one-shot check so the next stream start re-runs it after core init.
                    Log.info("Startup OTPK check deferred — core not initialized yet", category: "OTPK")
                    self.hasPerformedStartupOtpkCheck = false
                    return
                }
                #if os(macOS)
                Log.debug("Startup key health check (Desktop Strategy B — direct core path)", category: "OTPK")
                #endif
                if crypto.wasRestoredFromKeychain, crypto.oneTimePrekeyCount() == 0 {
                    Log.info("Core restored but no local OTPKs — replacing all server OTPKs (fallback sync)", category: "OTPK")
                    do {
                        try await OtpkReplenishmentService.generateAndUpload(count: 50, deviceId: deviceId, replaceExisting: true)
                    } catch {
                        Log.error("Fallback OTPK replace failed: \(error)", category: "OTPK")
                        await OtpkReplenishmentService.replenishIfNeeded(deviceId: deviceId)
                    }
                } else {
                    await OtpkReplenishmentService.replenishIfNeeded(deviceId: deviceId)
                }
                await PreKeyRotationService.shared.rotateIfNeeded(deviceId: deviceId)
                await MlsKeyPackageService.replenishIfNeeded(deviceId: deviceId)
                AvatarRetryService.shared.retryPendingAvatarsIfNeeded()
                await ProfileShareViewModel.rebroadcastIfOwed()
                await ProfileShareViewModel.syncOwnProfileToSiblingsIfStale()
            }
        }
    }

    /// Runs the foreground-settle work once per burst of `appDidBecomeActive` events.
    /// Each event reschedules the task; only the final one (after `foregroundSettleDelay` of
    /// quiet) performs the VEIL startup and the key health check.
    private func scheduleForegroundSettle() {
        foregroundSettleTask?.cancel()
        foregroundSettleTask = Task { [weak self] in
            try? await Task.sleep(for: Self.foregroundSettleDelay)
            guard !Task.isCancelled, let self else { return }
            await VeilProxyManager.shared.verifyAliveOrRestart()
            await VeilProxyManager.shared.startIfNeeded()
            await self.checkKeyHealthInBackground()
        }
    }

    /// The person came back: messages at once, the rest of the foreground work after it settles.
    private func cameToForeground() {
        if streamManager.isPaused {
            wireStreamCallbacks()
            streamManager.resume { [weak self] message in self?.handleIncomingMessage(message) }
        } else {
            startMessageStream()
            // Without the rest of a pause. An open one is let be: the seconds it was out of sight say
            // nothing, and a frame at each return would tell an observer of the returns.
            if !streamManager.isConnected { streamManager.check() }
        }
    }

    // MARK: - Session

    private func watchSession() {
        observationTasks.append(Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: .cryptoCoreReady) {
                self?.followSession()
            }
        })
        watchToken()
    }

    private func watchToken() {
        withObservationTracking {
            _ = AuthSessionManager.shared.sessionToken
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.isStarted else { return }
                self.watchToken()
            }
        }
        followSession()
    }

    // MARK: - App lifecycle

    private func setupAppLifecycleObservers() {
        #if canImport(UIKit)
        let backgroundTask = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: .appDidEnterBackground) {
                guard let self else { continue }
                Log.debug("App entered background — grace period started (\(Int(Self.backgroundGracePeriod.components.seconds))s)", category: "StreamLifecycle")
                self.backgroundDisconnectTask?.cancel()
                self.backgroundDisconnectTask = Task { [weak self] in
                    let bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "stream-grace") {
                        self?.streamManager.pause()
                        GRPCChannelManager.shared.invalidatePersistentClient()
                    }
                    defer { UIApplication.shared.endBackgroundTask(bgTaskId) }
                    do {
                        try await Task.sleep(for: Self.backgroundGracePeriod)
                    } catch {
                        return
                    }
                    guard let self else { return }
                    Log.info("App backgrounded (grace expired) — pausing stream", category: "StreamLifecycle")
                    self.streamManager.pause()
                    // Closed before iOS suspends the process, not after it wakes.
                    await self.streamManager.settled()
                    guard self.streamManager.isPaused else { return }
                    GRPCChannelManager.shared.invalidatePersistentClient()
                }
            }
        }
        observationTasks.append(backgroundTask)
        #endif

        let activeTask = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: .appDidBecomeActive) {
                guard let self else { continue }
                // Cancel the pending background pause immediately — we're back, don't tear down.
                self.backgroundDisconnectTask?.cancel()
                self.backgroundDisconnectTask = nil
                self.cameToForeground()
                // Debounce the heavy foreground work (VEIL startup + key health) so a burst of
                // active/inactive flaps (CallKit, Control Center, alerts) runs it once.
                self.scheduleForegroundSettle()
            }
        }
        observationTasks.append(activeTask)

        let pathTask = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: .networkPathChanged) {
                guard let self else { continue }
                if let bgTask = self.backgroundDisconnectTask, !bgTask.isCancelled {
                    Log.info("Network changed during background grace — stream closed until the foreground", category: "StreamLifecycle")
                    bgTask.cancel()
                    self.backgroundDisconnectTask = nil
                    self.streamManager.pause()
                    GRPCChannelManager.shared.invalidatePersistentClient()
                    continue
                }
                // The stream hears of the new network from the router.
                Task {
                    await VeilProxyManager.shared.verifyAliveOrRestart()
                    await VeilProxyManager.shared.startIfNeeded()
                }
            }
        }
        observationTasks.append(pathTask)

        let veilRecoveryTask = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: .veilRelayRecovered) {
                guard let self else { return }
                Log.info("VEIL recovered — retrying key health check and token registration", category: "StreamLifecycle")
                self.lastForegroundKeyCheckAt = 0
                await self.checkKeyHealthInBackground()
                await PushNotificationManager.shared.ensureTokenRegistered()
                #if os(iOS)
                await VoIPPushManager.shared.ensureTokenRegistered()
                #endif
            }
        }
        observationTasks.append(veilRecoveryTask)

        let silentPushTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                #if canImport(UIKit)
                await withCheckedContinuation { continuation in
                    withObservationTracking {
                        _ = PushNotificationManager.shared.lastSilentPushDate
                    } onChange: {
                        continuation.resume()
                    }
                }
                guard !Task.isCancelled else { break }
                if PushNotificationManager.shared.lastSilentPushDate != nil {
                    // Background: the unary fetch is the wake, and a stream opened here is what the
                    // server treats as presence. Foreground: the server pushes to a device it thinks
                    // is away, so the stream is down or dead without saying so — prove it.
                    if shouldCheckStreamOnSilentPush(applicationIsBackground: applicationIsBackground) {
                        self.streamManager.check()
                    } else {
                        Log.info("Silent push — background, fetching without opening a stream", category: "StreamLifecycle")
                    }
                }
                #else
                try? await Task.sleep(for: .seconds(60))
                #endif
            }
        }
        observationTasks.append(silentPushTask)
    }

    // MARK: - Incoming message + delivery receipts

    private func handleIncomingMessage(_ message: ChatMessage) {
        let context: NSManagedObjectContext
        if let viewContext {
            context = viewContext
        } else {
            Log.error("Incoming message \(message.id.prefix(8))… arrived before StreamLifecycle context was set — using shared context", category: "StreamLifecycle")
            let fallback = PersistenceController.shared.container.viewContext
            setContext(fallback)
            context = fallback
        }

        Log.debug("Dispatching incoming message \(message.id.prefix(8))… from=\(message.from.prefix(8))…", category: "StreamLifecycle")
        sessionCoordinator.routeIncomingMessage(message)
    }

    /// Turn the checkmark on, if this receipt is allowed to.
    ///
    /// Both sources land here and only one of them is a statement by the peer — see
    /// `DeliveryStatusTransition.marksDelivered`. A relayed stream receipt is refused here rather
    /// than unwired at the callback, so that one arriving is visible: nothing has sent them since
    /// 2026-08-02, and a peer three weeks stale is a different thing from a receipt no peer wrote.
    private func handleDeliveryReceipts(
        _ messageIds: [String],
        from source: DeliveryStatusTransition.ReceiptSource,
        of peerId: String?
    ) {
        guard DeliveryStatusTransition.marksDelivered(source) else {
            Log.error(
                "SECURITY[receipt_gate]: refused \(messageIds.count) relayed plaintext receipt(s) — the checkmark comes from the peer's E2E receipt only",
                category: "MessageStream"
            )
            return
        }
        guard viewContext != nil, let peerId else { return }
        // Identity for an E2E receipt: the peer names our message by the canonical id it was sent
        // under. Kept as a normalisation rather than dropped — `localId(for:)` returns its input
        // when unmapped, so it costs a dictionary lookup and covers the case where that stops being
        // true, which is not a case anything would notice failing.
        let localIds = messageIds.map { ServerMessageIdMap.shared.localId(for: $0) }
        do {
            let changed = try LocalRepositories.messages.recordDeliveryReceipt(of: peerId, for: localIds, at: Date())
            Log.info("Receipt: \(localIds.count) named, \(changed.count) marked delivered", category: "MessageStream")
        } catch {
            Log.error("Receipt of \(localIds.count) message(s) not recorded: \(error)", category: "MessageStream")
        }
    }

    // MARK: - Key health

    private func checkKeyHealthInBackground() async {
        let now = Date().timeIntervalSince1970
        guard now - lastForegroundKeyCheckAt >= Self.foregroundKeyCheckCooldownSeconds else {
            Log.debug("Key health check skipped — cooldown active", category: "OTPK")
            return
        }
        guard AuthSessionManager.shared.sessionToken != nil else { return }
        let deviceId = KeychainManager.shared.loadDeviceID() ?? ""
        guard !deviceId.isEmpty else { return }
        lastForegroundKeyCheckAt = now
        #if os(macOS)
        Log.debug("Foreground key health check (OTPK + SPK)", category: "OTPK")
        #endif
        await OtpkReplenishmentService.replenishIfNeeded(deviceId: deviceId)
        await PreKeyRotationService.shared.rotateIfNeeded(deviceId: deviceId)
    }

    private func retryKeyRotationIfOwed() {
        guard PreKeyRotationService.shared.hasPendingRetry else { return }
        Task {
            let deviceId = KeychainManager.shared.loadDeviceID() ?? ""
            guard !deviceId.isEmpty else { return }
            Log.info("Stream open — retrying pending SPK rotation", category: "SPKRotation")
            await PreKeyRotationService.shared.rotateIfNeeded(deviceId: deviceId)
        }
    }

    // MARK: - Contact helpers

    private func prewarmEligibleContactIds() -> [String] {
        guard viewContext != nil else { return [] }
        let myId = AuthSessionManager.shared.currentUserId ?? ""
        guard !myId.isEmpty else { return [] }
        let chats = (try? LocalRepositories.chats.chats()) ?? []
        return chats.filter { $0.lastMessageTime != nil && $0.peerId != myId }.map(\.peerId)
    }

    // MARK: - Callback wiring

    private func wireStreamCallbacks() {
        streamManager.onDeliveryReceipt = { [weak self] messageIds in
            self?.handleDeliveryReceipts(messageIds, from: .relayedStream, of: nil)
        }
        streamManager.onKeySyncReceived = { [weak self] userId in
            self?.sessionCoordinator.handleKeySyncRequest(for: userId)
        }
        streamManager.onStreamConnected = { [weak self] in
            guard let self else { return }
            sessionCoordinator.networkReconnected()
            MessageQueueManager.shared.pathIsBack()
            DeliveryReceiptBatcher.shared.pathIsBack()
            if !hasPrewarmedSessions {
                hasPrewarmedSessions = true
                sessionCoordinator.prewarmSessions(for: prewarmEligibleContactIds())
            }
            Task { await SuspendedAccount.askServer() }
            // Within an epoch it asks nothing of the server.
            Task { await IntakeCredentialService.shared.publishTagWindowIfNeeded() }
            retryKeyRotationIfOwed()
        }
        sessionCoordinator.onE2EDeliveryReceiptDecrypted = { [weak self] messageIds, peerId in
            self?.handleDeliveryReceipts(messageIds, from: .peerE2E, of: peerId)
        }
    }
}

/// Whether a MessageStream may be opened.
///
/// Opening one while the app is already in the background marks the account
/// online (`track_user_online`). The server then skips the silent push. A push
/// launch never passes through `didEnterBackground`, so the grace timer that
/// would close the socket never starts, and the next message waits for the
/// heartbeat timeout. 2026-09-24, ffeeddc6: "Но они у тебя хотя бы приходят"
/// was sent at 10:41:23 and the banner arrived at 10:42:49.
func shouldOpenMessageStream(applicationIsBackground: Bool) -> Bool {
    !applicationIsBackground
}

/// Whether a silent push asks the stream to prove itself (and opens one that is down).
func shouldCheckStreamOnSilentPush(applicationIsBackground: Bool) -> Bool {
    !applicationIsBackground
}
