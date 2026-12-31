import Foundation
import CoreData
import GRPCCore
import os.log

/// Errors specific to the session-init layer (distinct from CryptoManagerError).
enum SessionError: Error, LocalizedError, ApplicationLayerError {
    /// The core refused a bundle whose SPK rotation epoch is older than the last one it saw for
    /// that device — a possible replay (`CryptoError.PeerSpkEpochRegressed`, core 0.53). The
    /// detail is the core's text, which names both epochs.
    case staleSPKBundle(detail: String)
    /// Peer's SPK is older than the Rust core's staleness limit.
    /// The peer must open their app to trigger SPK rotation before a session can be established.
    case peerSPKStale(ageDays: Double)
    /// Peer is a PQ device but their bundle has `kyberSpkRotationEpoch == 0`,
    /// meaning they never uploaded a Kyber SPK. Session init must be refused to
    /// avoid silently downgrading to classical-only key agreement.
    case kyberEpochRequired
    /// The server answered `notFound` for this peer's prekey bundle. Terminal, not transient:
    /// no amount of retrying makes a deleted account exist. See `VanishedPeerStore`.
    case peerNotFound

    /// The core said not to open a session right now — `plan_initiation` answered `Wait` or
    /// `YieldToPeer`. Not a failure: nothing went wrong and nothing needs retrying. It is
    /// delivered through `onFailure` because that is the only channel a caller awaiting a
    /// continuation can be resumed on, and a caller that treats every error as terminal would
    /// otherwise hang.
    case initiationDeferred(decision: String)

    /// The core refused to open the session because the peer's bundle does not carry Kyber keys it
    /// can trust (`CryptoError.PqRequired`) — usually a peer still on a build from before PQXDH v2,
    /// sometimes a key the server served stale or unsigned. No session was created, and a session
    /// already held was kept.
    case peerNotPostQuantum(reason: PqxdhRefusal)

    /// Asked for one device's bundle, the server returned a bundle whose identity key names
    /// another device. Answering the core's `OpenSession` with it would open the wrong ratchet.
    case bundleForAnotherDevice

    var errorDescription: String? {
        switch self {
        case .staleSPKBundle(let detail):
            return "SPK bundle replay refused: \(detail)"
        case .peerSPKStale(let days):
            return "Contact's encryption keys are \(String(format: "%.0f", days)) days old and need to be refreshed — ask them to open the app"
        case .kyberEpochRequired:
            return "Contact's post-quantum keys are incomplete — ask them to update the app"
        case .peerNotFound:
            return "This account no longer exists"
        case .initiationDeferred(let decision):
            return "Session init deferred by the core: \(decision)"
        case .peerNotPostQuantum:
            return "Contact's app does not support post-quantum encryption yet — ask them to update the app"
        case .bundleForAnotherDevice:
            return "The key server returned keys for a different device"
        }
    }
}

/// Service responsible for session initialization with retry logic and queue management.
/// Singleton: the pending KEM ciphertexts / OTPK IDs must be visible across all
/// call-sites (SessionCoordinator prewarm, ChatViewModel send, auto-resend, etc.).
@MainActor
class SessionInitializationService {

    static let shared = SessionInitializationService()
    private init() {}

    // MARK: - Public Methods
    
    /// Fetch public key bundle with exponential backoff retry.
    ///
    /// - Parameter consumeOneTimePrekey: pass `true` only when this bundle will actually run
    ///   X3DH. `false` fetches the same long-lived material (identity / verifying / signed
    ///   pre-key) without burning one of the peer's one-time pre-keys — use it when the
    ///   session already exists and we only need to warm the identity key.
    func fetchPublicKeyWithRetry(
        userId: String,
        deviceId: String? = nil,
        maxAttempts: Int = 3,
        initialDelay: TimeInterval = 1.0,
        consumeOneTimePrekey: Bool
    ) async throws -> PublicKeyBundleData {
        var lastError: Error?
        var delay = initialDelay
        var attempt = 0
        var throttledWaits = 0

        while attempt < maxAttempts {
            attempt += 1
            do {
                Log.info("SESSION_STATE[fetch_bundle_attempt_\(attempt)]: userId=\(userId.prefix(8))..., deviceId=\(deviceId?.prefix(8) ?? "nil")..., consumeOtpk=\(consumeOneTimePrekey)", category: "SessionInit")
                let keyBundle = try await KeyServiceClient.shared.getPreKeyBundle(userId: userId, deviceId: deviceId, consumeOneTimePrekey: consumeOneTimePrekey)
                Log.info("SESSION_STATE[fetch_bundle_success]: userId=\(userId.prefix(8))..., hasVerifyingKey=\(!keyBundle.verifyingKey.isEmpty)", category: "SessionInit")
                return keyBundle
            } catch {
                lastError = error

                // A rate limit is not a transport failure, and the fast ladder is the wrong answer
                // to it. The key service allows `BUNDLE_RATE_LIMIT_PER_MIN` requests per minute
                // and refuses the rest for the remainder of that window; 1s and 2s land inside it
                // by construction, so all three attempts fail and the caller treats a peer it will
                // be able to reach in under a minute as one it can never reach.
                //
                // Desktop, 2026-09-03, its first minute after linking: ten bundle requests in
                // eighty seconds, then `fetch_bundle_failed` three times in three seconds,
                // `fetch_bundle_exhausted`, `proactive_init_failed`, `watchdog_reinit_fail`. From
                // that point every message from the peer arrived with `flags=end_session` and the
                // session could not be rebuilt, because rebuilding it needs the bundle the limiter
                // was refusing. Nothing was displayed on that device for the rest of the run.
                //
                // So a throttled answer waits out the window instead of spending an attempt on it.
                // Bounded, because a wait long enough to clear the window is long enough that two
                // of them is already the outer limit of what a session init may hold.
                if Self.isRateLimited(error) {
                    guard throttledWaits < Self.maxThrottledWaits else {
                        Log.error("SESSION_STATE[fetch_bundle_throttled_out]: userId=\(userId.prefix(8))… — still rate-limited after \(throttledWaits) window wait(s)", category: "SessionInit")
                        break
                    }
                    throttledWaits += 1
                    attempt -= 1  // a refusal to answer is not an answer; it costs no attempt
                    Log.info("SESSION_STATE[fetch_bundle_throttled]: userId=\(userId.prefix(8))… — waiting \(Int(Self.throttleWindowWait))s for the limiter window (wait \(throttledWaits)/\(Self.maxThrottledWaits))", category: "SessionInit")
                    try? await Task.sleep(nanoseconds: UInt64(Self.throttleWindowWait * 1_000_000_000))
                    continue
                }

                Log.error("SESSION_STATE[fetch_bundle_failed]: attempt=\(attempt)/\(maxAttempts), error=\(error) (\(type(of: error)))", category: "SessionInit")

                if attempt < maxAttempts {
                    Log.info("Retrying public key fetch in \(delay)s...", category: "SessionInit")
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    delay *= 2  // Exponential backoff: 1s, 2s, 4s
                }
            }
        }
        
        Log.error("SESSION_STATE[fetch_bundle_exhausted]: userId=\(userId.prefix(8))..., allAttemptsFailed", category: "SessionInit")
        throw lastError ?? NetworkError.connectionFailed
    }

    /// The key service refusing to answer *for now*, as opposed to failing to answer.
    nonisolated static func isRateLimited(_ error: Error) -> Bool {
        (error as? RPCError)?.code == .resourceExhausted
    }

    /// How long to wait out a bundle rate-limit window.
    ///
    /// The limiter's window is 60s and starts on the first request in it, so the remaining time
    /// when we are refused is anywhere in `(0, 60]` and the server tells us nothing about it —
    /// `resource_exhausted` carries a message and no `retry-after`. Two thirds of the window is
    /// the point where waiting again is cheaper than waiting longer up front: it clears most
    /// refusals in one wait, and `maxThrottledWaits` covers the rest.
    nonisolated static let throttleWindowWait: TimeInterval = 40

    /// Two waits, because a session init that has held for eighty seconds should hand the
    /// decision back rather than keep holding.
    static let maxThrottledWaits = 2

    /// How long to wait before asking the key service again. A refusal by rate is waited out: asked
    /// again every few seconds, it would find the budget spent each time.
    nonisolated static func pause(after error: Error, usual: Duration) -> Duration {
        isRateLimited(error) ? .seconds(throttleWindowWait) : usual
    }
    
    /// The checks a bundle passes before any init opens from it, whoever asked for the init: a
    /// PQ_HYBRID bundle must name a Kyber SPK epoch. Shared by `initializeSession` and
    /// `answerOpenSession`, so a bundle the one refuses the other refuses too.
    ///
    /// The SPK rotation-epoch replay check lived here until 2026-10-20, kept in the Keychain per
    /// **account** while a bundle names one device — a peer's second device was checked against the
    /// first's counter. It is the core's since construct-core 0.53.0 (TODO 176): per device, on every
    /// open path, refused as `CryptoError.PeerSpkEpochRegressed`.
    private func admit(_ bundle: PublicKeyBundleData, for userId: String) throws {
    // PQ_HYBRID bundles (suiteId == 2) must have a non-zero Kyber SPK epoch.
    // epoch == 0 means the peer never uploaded a Kyber SPK; refuse to proceed
    // rather than silently falling back to classical-only key agreement.
    if bundle.suiteId == 2 && bundle.kyberSpkRotationEpoch == 0 {
        Log.error("SESSION_STATE[kyber_epoch_missing]: suiteId=2 but kyberSpkRotationEpoch==0 for \(userId.prefix(8))… — refusing PQ session init", category: "SessionInit")
        throw SessionError.kyberEpochRequired
    }
    }

    /// The answer to the core's `OpenSession` for one device (the PQXDH v2 upgrade sweep).
    ///
    /// Fetches that device's bundle, runs the same admission checks an init runs, and hands it to
    /// the core as `sessionBundleFetched` — or `sessionBundleUnavailable` when there is nothing to
    /// hand. Returns the core's answer for the caller to carry out (`SessionActionExecutor`): the save
    /// of the record, what waited behind the open, the end of it. Until 2026-09-28 this was an
    /// init that called `reopenSession` and saved the record itself; the core's answer carries
    /// all of that now, so nothing here decides whether the open succeeded or what to persist.
    func answerOpenSession(device: String, account: String) async -> [CfeAction] {
        let event: CfeIncomingEvent
        do {
            // Not spending one of the peer's one-time prekeys on the server when the core will not
            // use it: the peer said it does not hold the one it would be given.
            let bundle = try await fetchPublicKeyWithRetry(
                userId: account, deviceId: device,
                consumeOneTimePrekey: !CryptoManager.shared.opensWithoutOneTimePrekey(device)
            )
            // The core asked about one ratchet; a bundle for any other device answers nothing.
            guard SessionAddressing.cryptoIdentity(ofIdentityKey: bundle.identityPublic) == device else {
                throw SessionError.bundleForAnotherDevice
            }
            try admit(bundle, for: account)
            event = .sessionBundleFetched(contactId: device, bundle: bundle.binaryKeyBundle())
        } catch {
            Log.info("SESSION_STATE[open_session_unavailable]: device \(device.prefix(8))… — \(error)", category: "SessionInit")
            event = .sessionBundleUnavailable(contactId: device)
        }
        do {
            let actions = try CryptoManager.shared.handleOrchestratorEvent(event, tag: "open_session")
            let refused = actions.contains {
                if case .notifyError(let code, _) = $0 { return code == "OPEN_SESSION_REFUSED" }
                return false
            }
            // An open from a stale signed prekey is the core's call now (0.77.0), and its answer
            // says so with `sessionOpenedAtRisk`, which sets the flag when it is executed. Clearing
            // it here first would leave a degraded session looking sound.
            let atRisk = actions.contains {
                if case .sessionOpenedAtRisk = $0 { return true }
                return false
            }
            if case .sessionBundleFetched = event, !refused, !atRisk {
                KeychainManager.shared.deleteSessionAtRiskFlag(forDevice: device)
                Log.info("SESSION_STATE[open_session_done]: new session with device \(device.prefix(8))…, the held one kept as previous", category: "SessionInit")
            }
            return actions
        } catch {
            Log.error("OpenSession answer not delivered to the core for \(device.prefix(8))…: \(error)", category: "SessionInit")
            return []
        }
    }

    /// Initialize a session with a recipient using their public key bundle
    func initializeSession(
        userId: String,
        bundle: PublicKeyBundleData,
        allowStale: Bool = false
    ) throws -> Void {
        // A session already held with this device is not removed first. The init below replaces
        // it only once the new one is built (`reopenSession`), and keeps it on a refusal — which is
        // the normal answer while the peer is still on a build from before PQXDH v2. Archiving it
        // up front, as this did, left the pair with no session at all whenever the init was then
        // refused. (That was `deleteExisting`, gone with it: a `false` there did not keep the
        // session either — the layer below archived whatever it found.)

        try admit(bundle, for: userId)
        // A peer that said it does not hold the one-time prekey it would be given gets an open
        // without one: the core keeps that for the device and applies it itself (core 0.64,
        // todo/253). Until then this kept the hint per account and dropped only the classical key.

        do {
            PerformanceMetrics.shared.start(.sessionInitStart, label: String(userId.prefix(8)))
            try CryptoManager.shared.initializeSession(
                for: userId,
                bundle: bundle,
                allowStale: allowStale
            )
            PerformanceMetrics.shared.end(.sessionInitStart, endEvent: .sessionInitEnd, label: String(userId.prefix(8)))
            // Track at-risk state: a degraded (stale-SPK) init is authentic but should be
            // re-keyed once the peer rotates; a clean init clears any prior at-risk flag. Kept per
            // device — the bundle names one (until 2026-10-20 per account, and removed per device,
            // so it outlived the contact it described; TODO 176).
            let device = SessionAddressing.cryptoIdentity(ofIdentityKey: bundle.identityPublic)
            if allowStale {
                if let device { KeychainManager.shared.saveSessionAtRiskFlag(forDevice: device) }
                Log.info("Session initialized as INITIATOR (degraded/at-risk) for \(userId)", category: "SessionInit")
            } else {
                if let device { KeychainManager.shared.deleteSessionAtRiskFlag(forDevice: device) }
                Log.info("Session initialized as INITIATOR for \(userId)", category: "SessionInit")
            }
        } catch let sessionError as SessionError {
            throw sessionError
        } catch {
            Log.error("Session init failed for \(userId): \(error)", category: "SessionInit")
            Log.error("   bundle.suiteId=\(bundle.suiteId), identityPublic.len=\(bundle.identityPublic.count), signedPrekeyPublic.len=\(bundle.signedPrekeyPublic.count)", category: "SessionInit")
            throw error
        }
    }
    
    /// Proactively initialize session for a user (fetch bundle + initialize).
    ///
    /// When the peer's SPK is stale (`peerSPKStale`), the peer may have just come
    /// online and rotated their keys. The server may not yet reflect the new
    /// `spk_uploaded_at`. In that case we wait `staleSPKRetryDelay` seconds and retry
    /// up to `staleSPKMaxRetries` times.
    ///
    /// **Degrade path**: when the core says waiting will not help (`planStaleSpk` answers
    /// `.openDegraded`: past its 30-day limit by more than a rotation takes to propagate), the run
    /// goes straight to a degraded (at-risk) init instead of burning 2 × 60 s on retries.
    /// Outcome of one proactive-init run, shared with every coalesced caller.
    private enum ProactiveInitOutcome {
        /// The devices sessions were opened with — each derived from the bundle's identity key,
        /// so each is a ratchet's own name and the address the handshake controls about that
        /// session must carry. Empty only under the test override, which opens nothing.
        ///
        /// A **list**, because an account is a set of devices and an init that names one of them
        /// is an init that leaves the rest dark until they write first. See
        /// `decisions/a-peer-is-a-set-of-devices.md`.
        case success(devices: [String])
        case failure(Error)
    }

    /// In-flight proactive inits, keyed by **account**. `@MainActor` makes lookup-then-insert
    /// atomic, so two concurrent callers can never both start a run.
    ///
    /// Stays account-keyed while step 1 of `session-is-one-state-machine` moved `sessionPhases`
    /// to `SessionScope`, and the reason is not oversight: **a single-flight key must be stable
    /// for the lifetime of the flight, and this one's scope is not.** At first contact
    /// `SessionScope.forAccount` is `.peer(account)`; the bundle fetch inside `performProactiveInit`
    /// is what writes `User.knownIdentityKey` (`KeyServiceClient`), so from that moment the same
    /// account resolves to `.device(pinned)`. A late joiner arriving after the pin would compute
    /// the device scope, miss the entry filed under the peer scope, and start a second run —
    /// burning a second OTPK and replacing the first session, which is the 2026-07-31 divergence
    /// this map exists to prevent.
    ///
    /// What unblocks it is the run naming its target device up front instead of resolving the
    /// pinned one inside. Step 6 took that resolution out of the crypto layer; this service still
    /// does it, and until it stops the account key is the correct one, because one INITIATOR run
    /// targets exactly one pinned device and the two keys are 1:1.
    private var proactiveInitTasks: [String: Task<ProactiveInitOutcome, Never>] = [:]

    /// Whether the peer's own session init is in our hands — received and not yet completed.
    ///
    /// Injected rather than read, because the evidence lives in `MessageRouter.pendingQueue` and
    /// this service does not own it. `SessionCoordinator.configure` supplies it; until it does,
    /// the answer is `false`, which is the same answer as "we have seen nothing from them" and is
    /// therefore safe rather than merely convenient.
    var peerInitInFlight: ((String) -> Bool)?

    #if DEBUG
    /// Test seam: substitutes the init run so the coalescing wrapper can be exercised without
    /// the network. Returns `true` for success. Nil in production.
    var proactiveInitOverrideForTests: ((String) async -> Bool)?
    #endif

    /// Establish a session as INITIATOR, coalescing concurrent callers per peer.
    ///
    /// Single-flight is mandatory, not an optimisation. Two runs each fetch a bundle with
    /// `consumeOneTimePrekey: true` (burning two of the peer's OTPKs) and each call
    /// `initializeSession`, so the second silently replaces the first's
    /// session. The X3DH carriers already dispatched for run #1 (SESSION_RESET_INIT) then
    /// reference a ratchet we no longer hold, while our own messages continue on run #2 —
    /// the peer establishes from one and receives on the other, and diverges on the very next
    /// message. Observed 2026-07-31: `initiator_announce` (END_SESSION received) and
    /// `queue_message` (user typed) started runs 1s apart and forced one guaranteed heal cycle.
    ///
    /// Callers are **coalesced, not skipped**: a late joiner awaits the in-flight run and then
    /// receives the same outcome through its own callbacks. Skipping would strand its queued
    /// messages, since `onSuccess` is what flushes them.
    /// - Parameter hasOutboundWork: whether something is actually waiting to go to this peer — a
    ///   typed message, a queued one, a handshake we owe. No default on purpose: the one call site
    ///   that answers `false` is the one that caused the 2026-09-04 outage, and a default would
    ///   let the next call site inherit an answer nobody chose.
    /// Returns the devices sessions were opened with — empty when none was. A caller that then
    /// speaks for a session — SESSION_RESET_INIT, `session_ready` — addresses **each** of them:
    /// the announcement is about a ratchet, and there is one ratchet per device.
    ///
    /// Until 2026-09-22 this returned one device and there was one to return: the run fetched a
    /// single bundle, which the key server answers with one device of the account, so an account
    /// with two devices got one INITIATOR session and its sibling stayed dark until it wrote to
    /// us first.
    @discardableResult
    func initializeSessionProactively(
        userId: String,
        hasOutboundWork: Bool,
        onSuccess: @escaping () -> Void,
        onFailure: @escaping (Error) -> Void
    ) async -> [String] {
        // Asked here, before the bundle fetch, because the fetch is what spends the peer's
        // one-time prekey. Asking after it would answer a question that has already cost what it
        // was meant to save.
        let decision = planInitiation(context: InitiationContext(
            ourInitInFlight: proactiveInitTasks[userId] != nil,
            peerInitInFlight: peerInitInFlight?(userId) ?? false,
            haveOutboundWork: hasOutboundWork
        ))
        switch decision {
        case .initiate, .joinInFlight:
            break  // both continue below; `joinInFlight` is the coalescing branch
        case .wait, .yieldToPeer:
            Log.info(
                "SESSION_STATE[initiation_deferred]: \(decision) for \(userId.prefix(8))… — outboundWork=\(hasOutboundWork), peerInit=\(peerInitInFlight?(userId) ?? false)",
                category: "SessionInit"
            )
            onFailure(SessionError.initiationDeferred(decision: "\(decision)"))
            return []
        }

        let outcome: ProactiveInitOutcome
        if let inFlight = proactiveInitTasks[userId] {
            Log.info("SESSION_STATE[proactive_init_coalesced]: joining in-flight init for \(userId.prefix(8))…", category: "SessionInit")
            outcome = await inFlight.value
        } else {
            let task = Task { [weak self] () -> ProactiveInitOutcome in
                guard let self else { return .failure(CryptoManagerError.coreNotInitialized) }
                #if DEBUG
                if let override = self.proactiveInitOverrideForTests {
                    return await override(userId) ? .success(devices: []) : .failure(CryptoManagerError.coreNotInitialized)
                }
                #endif
                return await self.performProactiveInit(userId: userId, hasOutboundWork: hasOutboundWork)
            }
            proactiveInitTasks[userId] = task
            outcome = await task.value
            proactiveInitTasks[userId] = nil
        }

        switch outcome {
        case .success(let devices):
            onSuccess()
            return devices
        case .failure(let error):
            onFailure(error)
            return []
        }
    }

    /// One device of the peer, and the bundle a session with it opens from.
    private struct InitTarget {
        let deviceId: String
        let bundle: PublicKeyBundleData
    }

    /// What a run does about one device of the account.
    enum InitAction: Equatable {
        /// No session: open one.
        case open
        /// A session is there. A run does not replace it.
        case leave
    }

    /// The core's answer for a bundle refused as stale `ageDays` old. The age came from the core in
    /// seconds (`PeerSpkStale`), was turned into days for the logs, and goes back here.
    nonisolated static func staleSpkPlan(ageDays: Double) -> StaleSpkPlan {
        planStaleSpk(ageSecs: UInt64((ageDays * 86_400).rounded()))
    }

    /// Whether a proactive init touches this device: it opens a device we hold no session with and
    /// leaves every held session alone. No caller of a run names a device, so a replace here would
    /// be a decision about a device nobody said was broken. A caller that means to replace one
    /// fetches its bundle and calls `initializeSession`, which names the device by the bundle's key
    /// (KEY_SYNC, the diagnostics re-init). Until 2026-11-08 the device the account resolved to was
    /// replaced here (todo/253); Android never did.
    nonisolated static func initAction(hasSession: Bool) -> InitAction {
        hasSession ? .leave : .open
    }

    /// What one device's init did.
    private enum DeviceInitResult {
        case opened
        /// Nothing to do, or the core said not now — neither is a failure.
        case skipped(String)
        /// The core refused the bundle: the peer's signed pre-key is older than it allows.
        case stale(days: Double)
        case failed(Error)
    }

    /// Every device of `userId` the key server will hand a bundle for, each with its own.
    ///
    /// Plural, because an account is a set of devices: `getPreKeyBundle` (singular) answers with
    /// **one** device chosen by the server, and building an account's sessions from it opens one
    /// and leaves the rest dark. It is kept as the fallback — a narrowed answer, or a server that
    /// cannot answer plurally, then degrades to what this did before rather than to nothing.
    ///
    /// The plural fetch is also what writes `PeerDevice` (`KeyServiceClient` →
    /// `SessionAddressing.reconcileDevices`), so an init is a moment the device set is learned.
    private func initTargets(userId: String) async throws -> [InitTarget] {
        do {
            // Consuming, because a run that reaches a device with no session runs X3DH with it
            // and X3DH is what spends a one-time pre-key. The server spends one per device it
            // answers for, so a heal of a peer whose sibling is already open pays one pre-key it
            // does not use. That is the price of one request instead of one per device, and the
            // ladder below does the opposite on a retry, where the waste would repeat.
            let devices = try await KeyServiceClient.shared.getPreKeyBundles(
                userId: userId, consumeOneTimePrekey: true
            )
            if !devices.isEmpty {
                return devices.map { InitTarget(deviceId: $0.deviceId, bundle: $0.bundle) }
            }
            Log.info(
                "SESSION_STATE[init_targets_empty]: key server named no device for \(userId.prefix(8))… — asking for one",
                category: "SessionInit"
            )
        } catch let rpc as RPCError where rpc.code == .notFound {
            // Answered, not failed. Asking again through the singular path would spend a second
            // request to be told the same thing — see `fetchPublicKeyWithRetry`.
            VanishedPeerStore.shared.markVanished(userId)
            throw SessionError.peerNotFound
        } catch {
            Log.info(
                "SESSION_STATE[init_targets_fallback]: bundles for \(userId.prefix(8))… unavailable (\(error.localizedDescription)) — falling back to one device",
                category: "SessionInit"
            )
        }

        let bundle = try await fetchPublicKeyWithRetry(userId: userId, consumeOneTimePrekey: true)
        guard let device = SessionAddressing.cryptoIdentity(ofIdentityKey: bundle.identityPublic) else {
            throw CryptoManagerError.sessionNotFound
        }
        return [InitTarget(deviceId: device, bundle: bundle)]
    }

    /// Fresh bundles for the devices a stale signed pre-key sent back round the ladder.
    ///
    /// Asked one device at a time, unlike the first pass: the plural fetch spends a one-time
    /// pre-key for **every** device it answers for, and on a retry all but these already have
    /// their session. A peer's pre-key pool is not large — a hundred uploaded at link time, and
    /// they have been observed diverging from the server's count — so a retry pays for what it
    /// retries and nothing else.
    private func retryTargets(userId: String, devices: Set<String>) async -> [InitTarget] {
        var targets: [InitTarget] = []
        for device in devices.sorted() {
            guard let bundle = try? await fetchPublicKeyWithRetry(
                userId: userId, deviceId: device, consumeOneTimePrekey: true
            ) else { continue }
            targets.append(InitTarget(deviceId: device, bundle: bundle))
        }
        return targets
    }

    /// Open a session with one device, or say why not. A held session is left alone (`initAction`).
    private func initSession(
        with target: InitTarget,
        userId: String,
        hasOutboundWork: Bool,
        allowStale: Bool
    ) -> DeviceInitResult {
        let action = Self.initAction(hasSession: CryptoManager.shared.hasSession(for: target.deviceId))
        guard action != .leave else { return .skipped("session exists") }
        // Asked per device. The context no longer names the pair: `plan_initiation` never read the
        // two device ids, and core 0.54 removed them (TODO 202). `peerInitInFlight` is still
        // account-wide — that store cannot say which device sent the init it holds.
        let decision = planInitiation(context: InitiationContext(
            ourInitInFlight: false,
            peerInitInFlight: peerInitInFlight?(userId) ?? false,
            haveOutboundWork: hasOutboundWork
        ))
        guard decision == .initiate || decision == .joinInFlight else {
            return .skipped("core said \(decision)")
        }

        do {
            try initializeSession(
                userId: target.deviceId,
                bundle: target.bundle,
                allowStale: allowStale
            )
            return .opened
        } catch SessionError.peerSPKStale(let days) {
            return .stale(days: days)
        } catch {
            return .failed(error)
        }
    }

    /// The actual init run. Never call directly — go through `initializeSessionProactively`
    /// so concurrent callers coalesce onto a single session.
    ///
    /// **One run, N sessions.** Until 2026-09-22 it fetched one bundle and opened one session,
    /// and the account's other devices were reached only after they wrote to us first — the
    /// establishment half of `a-peer-is-a-set-of-devices`.
    private func performProactiveInit(userId: String, hasOutboundWork: Bool) async -> ProactiveInitOutcome {
        Log.info("SESSION_STATE[proactive_init_start]: userId=\(userId.prefix(8))...", category: "SessionInit")

        let staleSPKMaxRetries = 2
        let staleSPKRetryDelay: UInt64 = 60 // seconds
        var opened: [String] = []
        /// A device we already hold a session with and left alone. Not an opening, and not a
        /// failure either: the caller's `onSuccess` is what flushes a queue, and a run that
        /// found every session already in place must not report that nothing happened.
        var heldAlready = false
        var lastError: Error?
        /// Devices whose bundle the core refused as stale and that a fresher answer may fix.
        /// Empty on the first pass, where every device is tried.
        var retryOnly: Set<String> = []

        for attempt in 0...staleSPKMaxRetries {
            if attempt > 0 {
                Log.info("SESSION_STATE[stale_spk_retry_\(attempt)]: waiting \(staleSPKRetryDelay)s for peer SPK rotation to propagate — userId=\(userId.prefix(8))…, devices=\(retryOnly.count)", category: "SessionInit")
                try? await Task.sleep(nanoseconds: staleSPKRetryDelay * 1_000_000_000)
                guard !Task.isCancelled else { break }
            }

            let targets: [InitTarget]
            if attempt == 0 {
                do {
                    targets = try await initTargets(userId: userId)
                } catch {
                    lastError = error
                    break
                }
            } else {
                targets = await retryTargets(userId: userId, devices: retryOnly)
                guard !targets.isEmpty else { break }
            }

            var stale: [(target: InitTarget, days: Double)] = []
            for target in targets where attempt == 0 || retryOnly.contains(target.deviceId) {
                guard !opened.contains(target.deviceId) else { continue }
                switch initSession(
                    with: target, userId: userId,
                    hasOutboundWork: hasOutboundWork, allowStale: false
                ) {
                case .opened:
                    opened.append(target.deviceId)
                case .skipped(let why):
                    heldAlready = heldAlready || CryptoManager.shared.hasSession(for: target.deviceId)
                    Log.info("SESSION_STATE[proactive_init_skipped]: \(target.deviceId.prefix(8))… — \(why)", category: "SessionInit")
                case .stale(let days):
                    stale.append((target, days))
                case .failed(let error):
                    Log.error("SESSION_STATE[proactive_init_device_failed]: \(target.deviceId.prefix(8))… — \(error.localizedDescription)", category: "SessionInit")
                    lastError = error
                }
            }

            // Everything that could open is open. What is left is a stale signed pre-key, which
            // has two answers, and the core picks one by how stale (`planStaleSpk`, core 0.65):
            // wait and refetch, or open a degraded (at-risk) session rather than dead-ending. The
            // boundary was a copy of the core's limit kept here as 30.25 days until 2026-11-08
            // (todo/253). See `stale-peer-reachability`.
            let hopeless = stale.filter { Self.staleSpkPlan(ageDays: $0.days) == .openDegraded }
            let waitable = stale.filter { Self.staleSpkPlan(ageDays: $0.days) == .waitForRotation }
            let outOfAttempts = attempt == staleSPKMaxRetries
            for entry in hopeless + (outOfAttempts ? waitable : []) {
                Log.error("SESSION_STATE[stale_spk_degraded_init]: \(entry.target.deviceId.prefix(8))… SPK is \(String(format: "%.1f", entry.days))d old — initiating degraded (at-risk) session", category: "SessionInit")
                switch initSession(
                    with: entry.target, userId: userId,
                    hasOutboundWork: hasOutboundWork, allowStale: true
                ) {
                case .opened:
                    opened.append(entry.target.deviceId)
                case .skipped(let why):
                    Log.info("SESSION_STATE[degraded_init_skipped]: \(entry.target.deviceId.prefix(8))… — \(why)", category: "SessionInit")
                case .stale(let days):
                    lastError = SessionError.peerSPKStale(ageDays: days)
                case .failed(let error):
                    Log.error("SESSION_STATE[degraded_init_failed]: \(error.localizedDescription) for \(entry.target.deviceId.prefix(8))…", category: "SessionInit")
                    lastError = error
                }
            }

            guard !waitable.isEmpty, !outOfAttempts else { break }
            retryOnly = Set(waitable.map(\.target.deviceId))
            lastError = SessionError.peerSPKStale(ageDays: waitable[0].days)
        }

        guard opened.isEmpty, !heldAlready else {
            Log.info(
                "SESSION_STATE[proactive_init_success]: userId=\(userId.prefix(8))… opened=\(opened.map { $0.prefix(8) }.joined(separator: ",")) held=\(heldAlready)",
                category: "SessionInit"
            )
            return .success(devices: opened)
        }

        let finalError = lastError ?? NetworkError.connectionFailed
        Log.error("SESSION_STATE[proactive_init_failed]: userId=\(userId.prefix(8))..., error=\(finalError.localizedDescription)", category: "SessionInit")
        return .failure(finalError)
    }

    // MARK: - At-risk session auto-upgrade (Phase 2)

    /// SPK age below which we consider a peer to have come back online and rotated, so an at-risk
    /// (degraded) session can be safely re-keyed to a fresh one. A peer who came back online
    /// force-rotates (8-day client threshold), so a genuinely-returned peer is well under this.
    /// Comfortably under the Rust 30-day strict limit so the subsequent strict `initializeSession`
    /// cannot itself throw `peerSPKStale`.
    private let atRiskUpgradeFreshnessDays: Double = 9.0
    /// Minimum spacing between upgrade attempts per contact, so a peer who is still offline doesn't
    /// trigger a bundle fetch on every chat open.
    private let atRiskUpgradeCooldown: TimeInterval = 3600 // 1 hour
    private static let atRiskUpgradeAttemptPrefix = "session.atRiskUpgrade.lastAttempt."

    /// The current devices of `peer` whose session was opened from a stale SPK and not re-keyed yet.
    static func atRiskDevices(ofPeer peer: String) -> [String] {
        SessionAddressing.deviceIds(ofPeer: peer).filter { KeychainManager.shared.loadSessionAtRiskFlag(forDevice: $0) }
    }

    /// Whether the chat says the contact is away: **every** device of theirs is at risk. One phone
    /// in a drawer says nothing about a person who writes from another (todo/283). Android's rule
    /// is the same (`ContactsRepositoryImpl.contacts`).
    static func isSessionAtRisk(withPeer peer: String) -> Bool {
        let devices = SessionAddressing.deviceIds(ofPeer: peer)
        return !devices.isEmpty && atRiskDevices(ofPeer: peer).count == devices.count
    }

    /// Re-key each session with `userId` that was opened from a stale SPK, once **that device** has
    /// rotated its SPK, and clear its at-risk flag. A device that is still stale keeps its working
    /// degraded session; one that is not at risk is not touched. See the `stale-peer-reachability`
    /// decision record (Phase 2).
    ///
    /// Until 2026-12-29 the bundle was asked for by account alone. The server answers that with one
    /// device of its choosing, so with a stale second device the healthy session was replaced on
    /// every pass, a one-time prekey spent each time, and the flag that started it stayed (todo/283).
    func upgradeAtRiskSessionIfPeerFresh(userId: String) async {
        let atRisk = Self.atRiskDevices(ofPeer: userId)
        guard !atRisk.isEmpty else { return }

        // Rate-limit per contact.
        let attemptKey = Self.atRiskUpgradeAttemptPrefix + userId
        let now = Date().timeIntervalSince1970
        let last = UserDefaults.standard.double(forKey: attemptKey)
        if last > 0, now - last < atRiskUpgradeCooldown { return }
        UserDefaults.standard.set(now, forKey: attemptKey)

        let rekeyed = await rekeyAtRiskDevices(atRisk, of: userId, now: now) { device, consumeOneTimePrekey in
            try await self.fetchPublicKeyWithRetry(
                userId: userId, deviceId: device, consumeOneTimePrekey: consumeOneTimePrekey
            )
        }
        if !rekeyed.isEmpty {
            NotificationCenter.default.post(name: .sessionAtRiskChanged, object: nil, userInfo: ["userId": userId])
        }
    }

    /// The upgrade itself, `fetch` apart so a test can stand in for the key server. Returns the
    /// devices re-keyed. One device's failure does not cost the others.
    func rekeyAtRiskDevices(
        _ devices: [String],
        of userId: String,
        now: TimeInterval,
        fetch: (_ device: String, _ consumeOneTimePrekey: Bool) async throws -> PublicKeyBundleData
    ) async -> [String] {
        var rekeyed: [String] = []
        for device in devices where CryptoManager.shared.hasSession(for: device) {
            do {
                // Freshness PROBE — reads spk_uploaded_at only. Two of the three outcomes below
                // return without re-initialising, so a consuming fetch here would burn one of the
                // peer's one-time pre-keys purely to look at a timestamp. This runs per at-risk
                // device on every foreground sweep, so it must be non-destructive.
                let probe = try await fetch(device, false)
                // spk_uploaded_at == 0 means a legacy server that doesn't report freshness — we
                // can't tell if the peer rotated, so leave the degraded session in place.
                guard probe.spkUploadedAt > 0 else { continue }
                let ageDays = (now - Double(probe.spkUploadedAt)) / 86400.0
                guard ageDays < atRiskUpgradeFreshnessDays else {
                    Log.info("SESSION_STATE[at_risk_upgrade_skip]: device \(device.prefix(8))… SPK still \(String(format: "%.1f", ageDays))d old — keeping degraded session", category: "SessionInit")
                    continue
                }

                // Fresh again → clean strict re-init. Re-fetch WITH an OTPK: the probe above
                // deliberately carries none, and a re-key should get full X3DH forward secrecy.
                let bundle = try await fetch(device, true)
                guard SessionAddressing.cryptoIdentity(ofIdentityKey: bundle.identityPublic) == device else {
                    throw SessionError.bundleForAnotherDevice
                }
                try initializeSession(userId: userId, bundle: bundle)
                rekeyed.append(device)
                Log.info("SESSION_STATE[at_risk_upgraded]: re-keyed to fresh session with device \(device.prefix(8))…", category: "SessionInit")
            } catch {
                Log.info("SESSION_STATE[at_risk_upgrade_failed]: \(error.localizedDescription) for device \(device.prefix(8))… — will retry later", category: "SessionInit")
            }
        }
        return rekeyed
    }

    /// Foreground sweep: try to upgrade every at-risk (degraded-init) session whose peer has since
    /// rotated back to a fresh SPK. Complements the per-chat-open trigger — after the Phase 3B server
    /// wake nudges a dormant peer to rotate (SPK_WAKE_PUSH_SERVER_SPEC), the sender's degraded session
    /// heals on the next foreground instead of only when the user happens to open that specific chat.
    ///
    /// Cheap by construction: only contacts whose at-risk flag is set are checked, and each
    /// `upgradeAtRiskSessionIfPeerFresh` call is self-throttled (1h/contact) and no-ops while the peer
    /// is still stale — so a repeated foreground doesn't churn or burst bundle fetches.
    func upgradeAllAtRiskSessionsOnForeground() async {
        guard AuthSessionManager.shared.isSessionValid, CryptoManager.shared.isInitialized else { return }

        let rows = (try? LocalRepositories.contacts.everyContact(except: AuthSessionManager.shared.currentUserId)) ?? []
        let contactIds = rows.filter(\.isContact).map(\.id).filter { !$0.isEmpty }

        let atRisk = contactIds.filter { !Self.atRiskDevices(ofPeer: $0).isEmpty }
        guard !atRisk.isEmpty else { return }

        Log.info("SESSION_STATE[at_risk_sweep]: \(atRisk.count) contact(s) with an at-risk session on foreground — checking peer freshness", category: "SessionInit")
        for userId in atRisk {
            await upgradeAtRiskSessionIfPeerFresh(userId: userId)
        }
    }
}
