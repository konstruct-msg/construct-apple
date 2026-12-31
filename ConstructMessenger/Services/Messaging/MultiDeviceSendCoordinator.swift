//
//  MultiDeviceSendCoordinator.swift
//  Construct Messenger
//
//  SenderSync — and the bookkeeping for copies the recipient's devices are still owed.
//
//  Overview
//  ────────
//  A message reaches the recipient's devices through `OutboundMessagePipeline.sendToRecipientDevices`,
//  one copy per device. This coordinator does what is left around that:
//  1. SenderSync — a copy to the sender's own other devices so conversation history stays in
//     sync. The server-side content type is SENDER_SYNC (= 23), which the receiving device
//     displays as an outgoing bubble in the same conversation.
//  2. The recipient bundle cache the pipeline opens sessions from, and the retry queue for
//     devices a send did not reach.
//
//  Until 2026-09-22 it also held the fan-out to the recipient's *other* devices — "other" than
//  the one the ordinary send reached — with its own session rule, seal key and failure handling.
//  There is no primary send now (`decisions/a-peer-is-a-set-of-devices.md`, item 1), so there is
//  no "other" and no fan-out; the loop is the pipeline's.
//
//  Session key convention
//  ──────────────────────
//  A session's contactId is a `CryptoDeviceId` — the 32-hex id derived from the peer device's
//  identity key. Every send below already holds one (`target.deviceId`) and passes it straight
//  down; nothing here composes a key out of two parts, and the account id travels separately as
//  `networkRecipientUserId` because it addresses the mailbox, not the ratchet.
//
//  It used to be a bare `userId` for the primary session and `userId:deviceId` for per-device
//  ones — two spellings of one thing, the first of which named an account to a layer that only
//  understands devices. `SessionAddressing` is the single seam now and everything below it is a
//  device id (`decisions/identity-is-a-set-of-keys.md`). The colon shape survives only as a
//  legacy Keychain account name the wipe must still recognise, in
//  `KeychainSessionAccounts.isIdentityShaped` — no code writes one.
//
//  Threading
//  ─────────
//  @MainActor — CryptoManager and SessionInitializationService both require main-actor
//  access. Fire-and-forget via a detached Task where callers are already on MainActor.
//

import Foundation
import CoreData
import CryptoKit

@MainActor
final class MultiDeviceSendCoordinator {

    static let shared = MultiDeviceSendCoordinator()
    private init() {}

    // MARK: - Own-device bundle cache

    private struct DeviceCache {
        var bundles: [DeviceBundleData]
        var fetchedAt: Date
    }
    private var ownDeviceCache: DeviceCache?
    private let cacheTTL: TimeInterval = 3600 // 1 hour

    /// A recipient's device bundles, keyed by their account id.
    ///
    /// Until 2026-09-03 there was none, and `fanOutToRecipientDevices` opened with a
    /// `getPreKeyBundles` before checking whether it needed one — so **every message** to a
    /// two-device peer cost a key-service round trip. The key service allows
    /// `BUNDLE_RATE_LIMIT_PER_MIN` requests a minute, and a conversation at ordinary typing pace
    /// goes past it: five fan-outs plus three session fetches in one minute on the stand, then
    ///
    ///     MultiDevice fan-out skipped for ffeeddc6… — reason=bundle_fetch_failed
    ///     believed=2: resourceExhausted: "Too many bundle requests"
    ///
    /// twice in a row. The peer's second device silently missed those messages. Type slowly and it
    /// works; type normally and it does not, which is what "the behaviour is unpredictable" was.
    private var recipientDeviceCache: [String: DeviceCache] = [:]

    /// **Derived, not chosen.** Three things bound it, and only one of them is about time.
    ///
    /// *It cannot be shorter than the conversation.* One fetch per message is what produced the
    /// rate-limit above. At five minutes a fan-out costs at most one fetch per five, which leaves
    /// the whole per-minute budget to session setup and healing, where it is actually needed.
    ///
    /// *Revocation does not bound it at all.* A stale entry cannot deliver anything to a device
    /// that has been revoked: the server routes by its own active set, and an envelope naming a
    /// device that is not in it falls back to every device rather than reaching the named one
    /// (`routing="unknown_device"`). The authority is the server's, and it is current. So the
    /// familiar worry — "we might still be talking to a device someone removed" — is not the
    /// constraint here.
    ///
    /// *A peer's **new** device does not bound it either.* The answer to a sealed send names the
    /// set (`DeviceSetAnswer`), and that is how a sender in an open chat learns of one. This number
    /// only paces `refreshRecipientDevices`, which remains for a peer the answer says nothing about:
    /// on another server, or on a server older than the field. Measured 2026-11-05 before the answer
    /// existed: a new device got nothing 6 min 49 s after linking, because expiry asks nobody.
    ///
    /// `recipientBundles(for:)` also drops an entry whose device set no longer matches what
    /// `PeerDevice` holds, and that store is rewritten by `SessionAddressing.reconcileDevices` from
    /// the `active_devices` of **every** bundles response, wherever in the app it was made.
    private let recipientCacheTTL: TimeInterval = 300

    /// The named set the key server last answered about, per peer (`DeviceSetAnswer.shouldAsk`).
    /// Memory only: a relaunch costs one more request.
    private var askedDeviceSet: [String: Set<String>] = [:]

    /// When `refreshRecipientDevices` last asked, so a peer whose bundles are unavailable is asked
    /// at the TTL's pace rather than on every chat open.
    private var lastRefreshAttempt: [String: Date] = [:]

    /// True while `drainRetryQueue` is running, so a failing retry re-uses its entry instead of
    /// appending a second one. Safe as a plain `Bool` because the class is `@MainActor` and the
    /// drain never suspends between reading it and clearing it in a `defer`.
    private var isDraining = false

    /// Invalidate the own-device cache. Called after this device approves a join request, after it
    /// revokes a device, and when a device of ours is first recorded
    /// (`SessionAddressing.recordDevices`). Until 2026-10-20 nothing called it and the set stayed
    /// stale for the cache's hour.
    func invalidateOwnDeviceCache() {
        ownDeviceCache = nil
    }

    var ownDeviceListIsCached: Bool { ownDeviceCache != nil }

    /// Hands one copy to the server and returns its answer. Replaced in tests, which have no server.
    ///
    /// conversation_id stays empty on purpose. `direct:<me>:<partner>` names the person on the other
    /// side, in the clear, once per extra device per message — for a multi-device account it handed
    /// the server exactly the pairing sealed sender exists to hide.
    ///
    /// Nothing wanted it. `Envelope.conversation_id` has no reader anywhere on the server — the only
    /// consumers of a field by that name are APNs payloads fed from group and request ids, the
    /// message push path passes None, and it is in no migration — and the server blanks it on
    /// delivery besides. The client stopped reading it from a received envelope when SENDER_SYNC
    /// began routing from inside the ciphertext.
    var sendCopy: (
        _ messageId: String, _ account: String, _ payload: Data, _ timestamp: UInt64, _ device: String
    ) async throws -> SendMessageResponse = { messageId, account, payload, timestamp, device in
        try await MessagingServiceClient.shared.sendMessage(
            messageId: messageId,
            recipientId: account,
            senderId: account,
            conversationId: "",
            encryptedPayload: payload,
            timestamp: timestamp,
            // Written on the unsealed branch by `buildEnvelope`, because the outer field is visible
            // to the relay — and the relay already knows this pair.
            recipientDeviceId: device,
            contentType: .senderSync,
            sealing: .identified(.ownDevices)
        )
    }

    /// What the key server last said about `account`'s devices; nil forgets it.
    func holdRecipientDevicesForTesting(_ bundles: [DeviceBundleData]?, of account: String) {
        recipientDeviceCache[account] = bundles.map { DeviceCache(bundles: $0, fetchedAt: Date()) }
    }

    func holdOwnDeviceListForTesting(_ bundles: [DeviceBundleData] = []) {
        ownDeviceCache = DeviceCache(bundles: bundles, fetchedAt: Date())
    }

    /// Cached bundles for a recipient, or `nil` when they must be fetched.
    ///
    /// Two ways to be stale, and the second is the one that matters. The TTL covers "nothing has
    /// told us anything for a while". The set comparison covers "something has": `PeerDevice` is
    /// rewritten by `SessionAddressing.reconcileDevices` from the `active_devices` of every
    /// bundles response the app makes, so a device linked or revoked since this entry was built
    /// shows up here without a fetch of our own.
    /// The recipient's device bundles, from the cache while it holds and fetched otherwise.
    ///
    /// The one place the key server is asked for a peer's bundles on the send path, so the cache
    /// above and `PeerDevice` (written by `KeyServiceClient` from every answer) see every fetch.
    /// Consumes a one-time pre-key only when a device we hold no session with will spend one.
    func recipientBundles(for recipientUserId: String) async throws -> [DeviceBundleData] {
        if let cached = cachedRecipientBundles(for: recipientUserId) { return cached }
        return try await fetchRecipientBundles(for: recipientUserId, naming: [])
    }

    /// Ask the key server regardless of the cache. A device in `named` that we hold no session
    /// with counts toward spending a one-time pre-key: it is about to open one.
    @discardableResult
    func fetchRecipientBundles(for recipientUserId: String, naming named: Set<String>) async throws -> [DeviceBundleData] {
        let fetched = try await KeyServiceClient.shared.getPreKeyBundles(
            userId: recipientUserId,
            consumeOneTimePrekey: fanOutNeedsOneTimePrekey(for: recipientUserId, naming: named)
        )
        recipientDeviceCache[recipientUserId] = DeviceCache(bundles: fetched, fetchedAt: Date())
        return fetched
    }

    /// The answer to a send named a device set other than the one planned: ask the key server,
    /// which carries the certificates, unless this very set has been asked about. Throws when the
    /// key server does not answer, and the set counts as not asked about.
    func askAboutDeviceSet(_ named: Set<String>, ofPeer recipientUserId: String) async throws {
        guard DeviceSetAnswer.shouldAsk(named: named, alreadyAsked: askedDeviceSet[recipientUserId]) else { return }
        try await fetchRecipientBundles(for: recipientUserId, naming: named)
        askedDeviceSet[recipientUserId] = named
    }

    /// What the key server last said about this peer's devices, **without asking it again.**
    ///
    /// The send path merges this into the plan (`PlannedRecipientDevice.merge`) because it is free
    /// and carries bundles; it never reaches for the network to get it, which is the whole point
    /// of planning from `PeerDevice`.
    func knownRecipientDevices(for recipientUserId: String) -> [DeviceBundleData]? {
        cachedRecipientBundles(for: recipientUserId)
    }

    /// Ask the key server who this peer's devices are, when nothing recent has said.
    ///
    /// **The fallback for a peer the answer to a send says nothing about** (`DeviceSetAnswer`).
    /// `PeerDevice` is written from what arrives — an inbound message, a bundle response some other
    /// path made — and a device that has not written to us produces neither.
    ///
    /// Best-effort by construction: a failure leaves the plan on the set we hold, which is what a
    /// send would have used anyway. Driven by opening a conversation rather than by sending, so
    /// the key server sees one request per peer per TTL at most — the same request it already
    /// serves when a session is opened, and not a per-message signal of an active conversation.
    ///
    /// The refusal is throttled with the answer: a fetch that throws does not fill the cache, so
    /// without `lastRefreshAttempt` a peer whose bundles are unavailable would be asked again on
    /// every appearance of the chat.
    func refreshRecipientDevices(for recipientUserId: String) async {
        guard !recipientUserId.isEmpty else { return }
        guard cachedRecipientBundles(for: recipientUserId) == nil else { return }
        if let attempted = lastRefreshAttempt[recipientUserId],
           Date().timeIntervalSince(attempted) < recipientCacheTTL { return }
        lastRefreshAttempt[recipientUserId] = Date()

        do {
            let devices = try await recipientBundles(for: recipientUserId)
            Log.info(
                "MultiDevice: device set for \(recipientUserId.prefix(8))… refreshed — \(devices.count) device(s)",
                category: "MultiDevice"
            )
        } catch {
            Log.info(
                "MultiDevice: device set for \(recipientUserId.prefix(8))… not refreshed (\(error.localizedDescription)) — planning from what we hold",
                category: "MultiDevice"
            )
        }
    }

    private func cachedRecipientBundles(for recipientUserId: String) -> [DeviceBundleData]? {
        guard let cache = recipientDeviceCache[recipientUserId],
              Date().timeIntervalSince(cache.fetchedAt) < recipientCacheTTL
        else { return nil }

        let known = SessionAddressing.devices(ofPeer: recipientUserId).map(\.deviceId)
        guard Self.cachedSetStillMatches(cached: cache.bundles.map(\.deviceId), known: known) else {
            Log.info(
                "MultiDevice: recipient bundle cache for \(recipientUserId.prefix(8))… dropped — device set changed",
                category: "MultiDevice"
            )
            recipientDeviceCache[recipientUserId] = nil
            return nil
        }
        return cache.bundles
    }

    /// Whether a bundle fetch for this recipient must consume a one-time pre-key.
    ///
    /// Only an X3DH consumes one, and X3DH happens for a device we have no session with. The call
    /// site passed `true` unconditionally while its own comment justified it with "a device we
    /// have no session with yet needs X3DH" — so every message to a two-device peer spent one of
    /// each device's pre-keys, and the hundred uploaded at link time lasted a hundred messages.
    ///
    /// Unknown counts as "yes": a recipient we hold no devices for is one we have certainly not
    /// established sessions with.
    private func fanOutNeedsOneTimePrekey(for recipientUserId: String, naming named: Set<String>) -> Bool {
        let known = SessionAddressing.devices(ofPeer: recipientUserId).map(\.deviceId) + named
        return Self.needsOneTimePrekey(knownDeviceIds: known) {
            CryptoManager.shared.hasSession(for: $0)
        }
    }

    /// Whether a cached entry still describes the recipient's devices.
    ///
    /// **An empty `known` is not a match failure.** It means we hold no `PeerDevice` rows for that
    /// account — no evidence either way — and the TTL decides alone. Reading it as "they have no
    /// devices" would drop every entry on a peer we have never fetched devices for, which is
    /// exactly the peer the cache is for. Same shape as the empty own-device set in
    /// `StealthSenderService.classifyOtherDevice`, and the same trap.
    nonisolated static func cachedSetStillMatches(cached: [String], known: [String]) -> Bool {
        guard !known.isEmpty else { return true }
        return Set(known) == Set(cached)
    }

    /// Whether a bundle fetch must spend a one-time pre-key.
    ///
    /// Only an X3DH spends one, and that happens for a device we hold no session with. Unknown
    /// counts as yes: a recipient we hold no devices for is one we have certainly not established
    /// sessions with, and under-consuming would leave the fan-out unable to open a session at all.
    /// The two errors are not symmetrical — spending one we did not need costs a pre-key, not
    /// spending one we did costs the message.
    nonisolated static func needsOneTimePrekey(
        knownDeviceIds: [String],
        hasSession: (String) -> Bool
    ) -> Bool {
        guard !knownDeviceIds.isEmpty else { return true }
        return knownDeviceIds.contains { !hasSession($0) }
    }

    // MARK: - Public API

    /// Our own other devices, as far as this process currently knows — cache only, never a fetch.
    ///
    /// Used by the SENDER_SYNC receive path to decide which sessions to try and to derive the
    /// tag secrets. It must not go to the network: an incoming message is being routed, and the
    /// answer is needed now. An empty result simply means the primary session is the only
    /// candidate, which is the state a single-device account is in permanently. The cache fills on
    /// the first send that fans out.
    func knownOwnDevices(myUserId: String) -> [DeviceBundleData] {
        guard let cache = ownDeviceCache,
              Date().timeIntervalSince(cache.fetchedAt) < cacheTTL else { return [] }
        return cache.bundles
    }

    func knownOwnDeviceIds(myUserId: String) -> [String] {
        knownOwnDevices(myUserId: myUserId).map(\.deviceId)
    }

    /// Fill the own-device cache from the server, for a device that has not sent anything yet: the
    /// send path is the other filler. The tag on an incoming copy is read against this cache.
    /// Never burns a one-time pre-key — these are our own devices.
    @discardableResult
    func refreshOwnDevices(myUserId: String) async -> [DeviceBundleData] {
        do {
            let all = try await KeyServiceClient.shared.getPreKeyBundles(
                userId: myUserId, consumeOneTimePrekey: false
            )
            ownDeviceCache = DeviceCache(bundles: all, fetchedAt: Date())
            Log.info(
                "MultiDevice: own-device list refreshed on the receive path — \(all.count) device(s)",
                category: "MultiDevice"
            )
            return all
        } catch {
            Log.error(
                "MultiDevice: own-device refresh failed for \(myUserId.prefix(8))…: \(error)",
                category: "MultiDevice"
            )
            return []
        }
    }

    /// Identity keys of our other devices, for reading the `-ss-<tag>` on an incoming copy.
    ///
    /// Public halves, not derived secrets: the pair secret is computed inside the core, one X25519
    /// per known device per message. Not cached there either — an account has units of devices, and
    /// a cache of derived key material is state that has to be invalidated when a device is
    /// revoked, a correctness risk out of proportion to ~50µs.
    func senderSyncPeerIdentityKeys(myUserId: String) -> [Data] {
        let myDeviceId = AuthSessionManager.shared.currentDeviceId
        return knownOwnDevices(myUserId: myUserId)
            .filter { $0.deviceId != myDeviceId }
            .map(\.bundle.identityPublic)
    }

    /// The tag for a copy addressed to `targetDeviceId`, or the legacy plain-hex prefix when the
    /// key material to compute one is missing.
    ///
    /// The fallback keeps a copy deliverable to a peer that would otherwise get an unreadable tag;
    /// it costs the same metadata the whole change removes, so it is logged rather than silent.
    static func senderSyncTag(
        baseMessageId: String,
        targetDeviceId: String,
        targetIdentityPublic: Data,
        tagger: SenderSyncDeviceTag.Tagger?
    ) -> String {
        guard let tag = tagger?.tag(baseMessageId, targetDeviceId, targetIdentityPublic) else {
            Log.error(
                "SenderSync: no pair secret for \(targetDeviceId.prefix(8))… — falling back to the plain device tag, which the relay can read",
                category: "MultiDevice"
            )
            return String(targetDeviceId.prefix(SenderSyncDeviceTag.legacyHexLength))
        }
        return tag
    }

    /// Our own other devices learn of an outgoing message.
    ///
    /// **The single answer to that question.** It had two callers and two answers until
    /// 2026-08-30: `ChatSendCoordinator` mirrored after a successful first attempt and
    /// `MessageRetryManager` did not. A message that failed its first send and succeeded on
    /// retry therefore reached exactly one device, permanently, while the sender's UI said sent.
    /// Measured on a three-device run that day: fifteen sends, two mirrored.
    ///
    /// Nothing reported it. The mirror is best-effort by design, so its absence and its failure
    /// look identical from the outside, and the devices that never learn of the message have
    /// nothing to notice.
    ///
    /// The recipient's devices are not this function's since 2026-09-22 — every one of them is
    /// reached by the send itself (`OutboundMessagePipeline.sendToRecipientDevices`).
    ///
    /// - Parameter wirePlaintext: pre-KNST `MessageContent` bytes — what SenderSync re-frames per
    ///   own device. Not display JSON (see local-message-payload-binary.md C1c).
    func mirrorOutgoing(
        wirePlaintext: Data,
        messageId: String,
        recipientUserId: String,
        senderUserId: String,
        senderDeviceId: String,
        timestamp: UInt64
    ) async {
        await sendSenderSync(
            plaintext: wirePlaintext,
            messageId: messageId,
            originalRecipientUserId: recipientUserId,
            senderUserId: senderUserId,
            senderDeviceId: senderDeviceId,
            timestamp: timestamp
        )
    }

    /// Send the copies earlier attempts owed, for entries whose backoff has elapsed.
    ///
    /// Called when the network comes back, beside `MessageRetryManager`'s drain — the two answer
    /// different questions ("is the message in their mailbox" versus "did every device of theirs
    /// get its copy") and a message can be complete by the first and owed by the second.
    ///
    /// The payload is rebuilt from the persisted row rather than stored, for the reason given on
    /// `FanoutRetryEntry`. That inherits `recoverWirePlaintext`'s limit: a media message cannot be
    /// rebuilt, so it is given up on rather than retried forever, and counted where the number can
    /// be read. Fixing that means retaining album protos, which is a change to what this app keeps
    /// on disk and is not §C's to make.
    ///
    /// Serial, not concurrent: each entry consumes a one-time pre-key per device from a fetch that
    /// is destructive by design, and a burst of parallel drains after a reconnect is how an account
    /// runs out of them. See `decisions/prekey-bundle-fetch-is-destructive.md`.
    func drainRetryQueue(currentUserId: String) async {
        guard !isDraining else { return }
        // Whatever is left, or not due yet, gets its own pass when it comes due.
        defer { scheduleDrain() }
        let due = FanoutRetryQueue.shared.due()
        guard !due.isEmpty else { return }

        isDraining = true
        defer { isDraining = false }

        guard let myDeviceId = AuthSessionManager.shared.currentDeviceId, !myDeviceId.isEmpty else {
            Log.info("Fan-out retry drain skipped — no device id", category: "MultiDevice")
            return
        }

        Log.info("Fan-out retry drain: \(due.count) entr\(due.count == 1 ? "y" : "ies") due", category: "MultiDevice")

        for entry in due {
            // The attempt is spent before it is made, not after. A drain that crashes or is
            // backgrounded mid-send would otherwise leave the count untouched and retry the same
            // entry on every reconnect for a day.
            guard FanoutRetryQueue.shared.recordAttempt(key: entry.key) != nil else {
                PerformanceMetrics.shared.record(.fanoutRetryGaveUp, label: "exhausted")
                Log.info(
                    "Fan-out retry gave up on \(entry.baseMessageId.prefix(8))… after \(FanoutRetryQueue.shared.maxAttempts) attempts",
                    category: "MultiDevice"
                )
                continue
            }

            // Both answers from one read. Asking twice — once for the plaintext, once to tell a
            // missing row from an unrebuildable one — would let the row be deleted in between and
            // label the outcome by a state that no longer holds.
            let row = try? LocalRepositories.messages.message(entry.baseMessageId)
            let recovered: (plaintext: Data?, rowExists: Bool) =
                (row.flatMap(MessageRetryManager.recoverWirePlaintext(for:)), row != nil)

            guard let plaintext = recovered.plaintext else {
                // Two different endings sharing one shape, so they are labelled apart: a row that
                // is gone is benign, a row that cannot be rebuilt is a copy permanently lost.
                PerformanceMetrics.shared.record(
                    .fanoutRetryGaveUp,
                    label: recovered.rowExists ? "not_reconstructable" : "no_row"
                )
                FanoutRetryQueue.shared.remove(key: entry.key)
                continue
            }

            let plan = ChunkedMessageSender.shared.buildPlan(
                plaintext: plaintext,
                messageId: UUID(uuidString: entry.baseMessageId) ?? UUID()
            )
            guard !plan.payloads.isEmpty else {
                PerformanceMetrics.shared.record(.fanoutRetryGaveUp, label: "not_reconstructable")
                FanoutRetryQueue.shared.remove(key: entry.key)
                continue
            }

            do {
                let report = try await OutboundMessagePipeline.shared.sendToRecipientDevices(
                    purpose: .words,
                    plan: plan,
                    baseMessageId: entry.baseMessageId,
                    senderId: entry.senderUserId.isEmpty ? currentUserId : entry.senderUserId,
                    recipientId: entry.recipientUserId,
                    timestamp: UInt64(Date().timeIntervalSince1970),
                    spendUnit: TokenSpendUnitStore.paidUnit(
                        baseMessageId: entry.baseMessageId, recipientId: entry.recipientUserId
                    ),
                    // Empty means the previous attempt could not name anyone, so the retry sends
                    // to the whole set; a named set narrows to exactly the devices it lost.
                    onlyDevices: entry.owedDeviceIds.isEmpty ? nil : entry.owedDeviceIds
                )
                // The entry is updated from what this attempt actually lost, not left as it was.
                // A pass that reaches one device and loses another has to come out naming only
                // the one it lost: otherwise the next drain sends the first device a second
                // ciphertext of the same message, which is the defect this whole line of work
                // exists to remove, re-entered from the repair side.
                if report.owed.isEmpty {
                    FanoutRetryQueue.shared.remove(key: entry.key)
                } else {
                    FanoutRetryQueue.shared.replaceOwed(key: entry.key, owed: report.owed)
                }
            } catch {
                // The whole attempt failed before or across every device — the certificate, the
                // transport, no device known. The entry keeps its spent attempt and its shape;
                // the next pass tries again.
                await recordSkip("retry_send_failed", peer: entry.recipientUserId, error: error)
            }
        }
    }

    /// Record that a message still owes copies, unless this *is* the retry.
    ///
    /// A drain pass that fails must not enqueue a fresh entry beside the one it is working on —
    /// that would reset the attempt count and make the queue immortal. The drain owns the
    /// lifecycle of an entry it picked up; this only creates one for a first-time failure.
    func noteOwed(
        _ messageId: String,
        _ recipientUserId: String,
        _ senderUserId: String,
        owed: [String]
    ) {
        guard !isDraining else { return }
        FanoutRetryQueue.shared.enqueue(
            baseMessageId: messageId,
            recipientUserId: recipientUserId,
            senderUserId: senderUserId,
            owed: owed
        )
        scheduleDrain()
    }

    /// When the owed copies will next be tried; nil when nothing is scheduled.
    private(set) var scheduledDrainAt: Date?
    private var drainTask: Task<Void, Never>?

    /// One pass of the drain at the next entry's due time. Until 2026-10-15 the drain ran only
    /// when the network came back, so a copy lost to anything else — a transport rebuilt under a
    /// live network, as on the owner's devices that day — waited for the next network change,
    /// while the sender's row said delivered.
    func scheduleDrain(now: Date = Date()) {
        drainTask?.cancel()
        drainTask = nil
        guard let next = FanoutRetryQueue.shared.nextDue(now: now) else {
            scheduledDrainAt = nil
            return
        }
        // Already due means a pass just left it untried (no device id yet): not again at once.
        let delay = next > now ? next.timeIntervalSince(now) + Self.drainSlack : Self.retryFloor
        scheduledDrainAt = now.addingTimeInterval(delay)
        drainTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self,
                  let userId = AuthSessionManager.shared.currentUserId else { return }
            self.drainTask = nil
            await self.drainRetryQueue(currentUserId: userId)
        }
    }

    /// A moment past the due time, so the entry reads as due when the pass looks.
    private static let drainSlack: TimeInterval = 1
    /// The wait when the next entry is already overdue — the queue's own first backoff.
    static let retryFloor: TimeInterval = 30

    /// SenderSync: send a copy of an outgoing message to all of the sender's OWN
    /// other devices, encrypted with per-device sessions, content type = senderSync.
    ///
    /// `plaintext` MUST be the same **wire** bytes the recipient's copies were built from
    /// (`MessageContent` / pre-KNST payload), NOT display JSON or CTM1. This coordinator
    /// applies the same KNST chunking as `ChunkedMessageSender` so large albums and voice
    /// descriptors come together on the peer device. Receiving side stores CTM1
    /// (`ReceivedContent`). See local-message-payload-binary.md C1c.
    ///
    /// Receiving devices show this as an outgoing bubble (sent by the local user)
    /// in the conversation with `originalRecipientUserId`.
    ///
    /// IMPORTANT: Multi-device internal traffic (SenderSync, broadcast resets) deliberately
    /// does NOT use Stealth/Sealed Sender.
    /// Server already knows this is the same user account. See stealth scope decisions.
    ///
    /// Errors are logged and swallowed — SenderSync is best-effort.
    func sendSenderSync(
        plaintext: Data,
        messageId: String,
        originalRecipientUserId: String,
        senderUserId: String,
        senderDeviceId: String,
        timestamp: UInt64
    ) async {
        guard !senderDeviceId.isEmpty else { return }
        guard !plaintext.isEmpty else {
            Log.info("SenderSync: empty wire plaintext — skip", category: "MultiDevice")
            return
        }
        do {
            let otherDevices = try await fetchOwnOtherDevices(
                myUserId: senderUserId,
                myDeviceId: senderDeviceId
            )
            guard !otherDevices.isEmpty else { return }

            // Same framing as the recipient copies so the sibling can rebuild
            // MessageContent → CTM1. UUID from base messageId when well-formed.
            let planId = UUID(uuidString: messageId) ?? UUID()

            // The routing header goes on before chunking, so a multi-chunk sync carries it once
            // and the receiver strips it once, after reassembly. Without it the receiving device
            // cannot tell which conversation this copy belongs to: sender and recipient on the
            // wire are both us, and `conversation_id` is blanked by the server by design.
            //
            // A partner id that is not a UUID yields no header rather than a malformed one; that
            // send lands on the same unroutable path as a sender running an older build, which is
            // where all of them landed before this existed.
            let framedPlaintext: Data
            if let header = SenderSyncRouting(partnerUserId: originalRecipientUserId).encoded() {
                framedPlaintext = header + plaintext
            } else {
                Log.error(
                    "SenderSync: partner id '\(originalRecipientUserId.prefix(8))…' is not a UUID — sending without routing header, the copy will not be placeable",
                    category: "MultiDevice"
                )
                framedPlaintext = plaintext
            }

            let plan = ChunkedMessageSender.shared.buildPlan(
                plaintext: framedPlaintext,
                messageId: planId,
                // Byte 5 of the KNST header exists to carry the content type inside the ciphertext.
                // SENDER_SYNC was leaving it at the default 1, so the frame described itself as an
                // ordinary chat message while the envelope said 23.
                contentType: WireMessageKind.senderSync.canonicalContentType
            )
            guard !plan.payloads.isEmpty else {
                Log.info("SenderSync: chunk plan empty (payload too large?) — skip", category: "MultiDevice")
                return
            }

            _ = await sendToOwnDevices(
                plan: plan, messageId: messageId, otherDevices: otherDevices,
                senderUserId: senderUserId, senderDeviceId: senderDeviceId, timestamp: timestamp
            )
        } catch {
            Log.info(
                "SenderSync: own-device fetch failed for \(senderUserId.prefix(8))…: \(error)",
                category: "MultiDevice"
            )
        }
    }

    /// One plan's payloads to each of our other devices, in envelopes that say SENDER_SYNC (23)
    /// outside — whatever the frame says inside: a copy of a sent message, read markers (30),
    /// or our profile (29). The relay cannot tell them apart by type. True when every copy went out.
    private func sendToOwnDevices(
        plan: ChunkedMessagePlan,
        messageId: String,
        otherDevices: [DeviceBundleData],
        senderUserId: String,
        senderDeviceId: String,
        timestamp: UInt64
    ) async -> Bool {
        var allSent = true
        // Our half of the X25519 pair whose public half is in every device's bundle, held by
        // the core. Absent only before registration completes, and then there are no own
        // devices to sync to either.
        let tagger = SenderSyncDeviceTag.Tagger.current

        // Targets from the same plan the recipient copies come from, so "which devices, and
        // is this one of them" is answered once. `otherDevices` has already dropped this
        // device; the plan drops it again, which is deliberate — the filter belongs to the
        // decision, not to whichever caller remembered it.
        let targets = DeviceDeliveryPlan.targets(
            recipientDevices: [],
            ownDevices: otherDevices,
            ourDeviceId: senderDeviceId,
            recipientIsSelf: true
        )

        // Our own account is a DIFFERENT recipient from the peer, so this cannot join the
        // peer's unit — the server keys `token_spend_id` by `recipient_user_id` precisely so
        // one token cannot cover envelopes to two people. It gets its own unit instead, which
        // matters as soon as there is more than one sibling or the message is chunked; with a
        // single sibling and a single chunk it is one envelope and still one token, and that
        // one is irreducible.
        let syncSpendUnit = TokenSpendUnit.forEnvelopeCount(
            TokenSpendUnit.envelopeCount(
                chunkCount: plan.payloads.count, recipientDeviceCount: targets.count
            )
        )

        for target in targets {
            // The tag names the device this copy is for, to that device only. It used to be
            // `deviceId.prefix(8)` — the id in plain hex, which the relay reads on every copy
            // it routes. See SenderSyncDeviceTag.
            let deviceTag = Self.senderSyncTag(
                baseMessageId: messageId,
                targetDeviceId: target.deviceId,
                targetIdentityPublic: target.identityPublic,
                tagger: tagger
            )
            for (index, payload) in plan.payloads.enumerated() {
                // Discarded on purpose: SENDER_SYNC is a copy to one of *our* devices, and
                // §C's queue retries copies owed to the **recipient**. A sibling that misses
                // one heals on its next exchange, and re-sending here would need a second
                // queue keyed by our own account. Counted (`sync_send_failed`), not retried —
                // the number says whether that second queue is worth building.
                let sent = await sendToDevice(
                    plaintext: payload,
                    messageId: DeviceDeliveryPlan.wireId(
                        baseMessageId: messageId, tag: deviceTag,
                        audience: target.audience,
                        chunkIndex: index, chunkCount: plan.payloads.count
                    ),
                    networkRecipientUserId: senderUserId,
                    contactId: target.deviceId,
                    // Own devices come from a bundle fetch, so the plan always carries one.
                    bundle: target.bundle,
                    senderUserId: senderUserId,
                    recipientDeviceId: target.deviceId,
                    timestamp: timestamp,
                    spendUnit: syncSpendUnit
                )
                allSent = allSent && sent
            }
        }
        return allSent
    }

    /// Read markers (`ReadSync`, CONTENT_TYPE_READ_SYNC 30) to our other devices — and to nobody
    /// else: the targets are our own account's devices only, and with one device there are none.
    /// True when nothing is owed any more: every own device got them, or there is no other device.
    /// False tells the caller to keep the markers for another try — unlike a SENDER_SYNC copy, a
    /// lost marker is not corrected by the next message.
    func sendReadMarkers(_ payload: Data, senderUserId: String, senderDeviceId: String) async -> Bool {
        guard !senderDeviceId.isEmpty, !payload.isEmpty else { return true }
        do {
            let otherDevices = try await fetchOwnOtherDevices(myUserId: senderUserId, myDeviceId: senderDeviceId)
            guard !otherDevices.isEmpty else { return true }
            let id = UUID()
            let plan = ChunkedMessageSender.shared.buildPlan(
                plaintext: payload, messageId: id,
                contentType: UInt8(Shared_Proto_Core_V1_ContentType.readSync.rawValue)
            )
            guard !plan.payloads.isEmpty else { return true }
            let sent = await sendToOwnDevices(
                plan: plan, messageId: id.uuidString.lowercased(), otherDevices: otherDevices,
                senderUserId: senderUserId, senderDeviceId: senderDeviceId,
                timestamp: UInt64(Date().timeIntervalSince1970)
            )
            Log.info(
                sent ? "ReadSync: markers sent to \(otherDevices.count) own device(s)"
                     : "ReadSync: markers not delivered to every own device — kept for another try",
                category: "MultiDevice"
            )
            return sent
        } catch {
            Log.info("ReadSync: own-device fetch failed: \(error) — kept for another try", category: "MultiDevice")
            return false
        }
    }

    /// The account's intake key, as a contact card (27), to our own devices that are not in
    /// `skipping`. Returns the devices it reached — all of them, or none if any copy failed, so
    /// the next publish tries the rest. Same envelope as read markers.
    func sendOwnContactCard(
        _ card: Data, skipping: Set<String>, senderUserId: String, senderDeviceId: String
    ) async -> [String] {
        do {
            let owed = try await fetchOwnOtherDevices(myUserId: senderUserId, myDeviceId: senderDeviceId)
                .filter { !skipping.contains($0.deviceId.lowercased()) }
            guard !owed.isEmpty else { return [] }
            let id = UUID()
            let plan = ChunkedMessageSender.shared.buildPlan(
                plaintext: card, messageId: id,
                contentType: UInt8(Shared_Proto_Core_V1_ContentType.contactCard.rawValue)
            )
            guard !plan.payloads.isEmpty else { return [] }
            let sent = await sendToOwnDevices(
                plan: plan, messageId: id.uuidString.lowercased(), otherDevices: owed,
                senderUserId: senderUserId, senderDeviceId: senderDeviceId,
                timestamp: UInt64(Date().timeIntervalSince1970)
            )
            return sent ? owed.map(\.deviceId) : []
        } catch {
            Log.info("Intake: own-device fetch failed: \(error) — the card goes on the next publish", category: "MultiDevice")
            return []
        }
    }

    /// True when this account has a device besides ours. The list is fetched now, not from the
    /// hour-long cache: a Desktop linked since the last fetch is who this profile is for. A failed
    /// fetch is false, and the caller tries again on the next connect rather than uploading an
    /// avatar for a list it does not have.
    func hasOwnOtherDevice(myUserId: String, myDeviceId: String) async -> Bool {
        guard !myDeviceId.isEmpty else { return false }
        do {
            let others = try await fetchOwnOtherDevices(myUserId: myUserId, myDeviceId: myDeviceId, fresh: true)
            return !others.isEmpty
        } catch {
            Log.info("Profile sync: own-device fetch failed: \(error) — retried on the next connect", category: "MultiDevice")
            return false
        }
    }

    /// Our profile (content type 29) to our other devices, and to nobody else. Unsealed, like read
    /// markers: the relay already knows both ends are this account, and the name and the avatar
    /// reference stay inside the ciphertext. The avatar bytes themselves are a media object, as
    /// they are for a contact. True when every other device got it. False when one did not, or
    /// when there is no other device — the caller must not record the version as delivered in
    /// either case, or a device that links afterwards never hears it.
    func sendOwnProfile(_ payload: Data, senderUserId: String, senderDeviceId: String) async -> Bool {
        guard !senderDeviceId.isEmpty, !payload.isEmpty else { return false }
        do {
            let otherDevices = try await fetchOwnOtherDevices(myUserId: senderUserId, myDeviceId: senderDeviceId)
            guard !otherDevices.isEmpty else { return false }
            let id = UUID()
            let plan = ChunkedMessageSender.shared.buildPlan(
                plaintext: payload, messageId: id,
                contentType: UInt8(Shared_Proto_Core_V1_ContentType.profile.rawValue)
            )
            guard !plan.payloads.isEmpty else { return false }
            let sent = await sendToOwnDevices(
                plan: plan, messageId: id.uuidString.lowercased(), otherDevices: otherDevices,
                senderUserId: senderUserId, senderDeviceId: senderDeviceId,
                timestamp: UInt64(Date().timeIntervalSince1970)
            )
            Log.info(
                sent ? "Profile sent to \(otherDevices.count) own device(s)"
                     : "Profile not delivered to every own device — retried on the next connect",
                category: "MultiDevice"
            )
            return sent
        } catch {
            Log.info("Profile: own-device fetch failed: \(error) — retried on the next connect", category: "MultiDevice")
            return false
        }
    }

    /// The account's key, or a request for it, to the devices of ours named in `devices` and to no
    /// other. In the envelope every copy between our devices goes in: the relay cannot tell it from
    /// a sent message. True when each of them got it.
    func sendAccountKeyFrame(
        _ type: Shared_Proto_Core_V1_ContentType, body: Data, to devices: Set<String>, account: String
    ) async -> Bool {
        guard let me = AuthSessionManager.shared.currentDeviceId, !me.isEmpty, !devices.isEmpty else { return false }
        do {
            var targets = try await fetchOwnOtherDevices(myUserId: account, myDeviceId: me)
                .filter { devices.contains($0.deviceId) }
            if targets.count < devices.count {
                targets = try await fetchOwnOtherDevices(myUserId: account, myDeviceId: me, fresh: true)
                    .filter { devices.contains($0.deviceId) }
            }
            guard targets.count == devices.count else { return false }
            let id = UUID()
            let plan = ChunkedMessageSender.shared.buildPlan(
                plaintext: body, messageId: id, contentType: UInt8(type.rawValue)
            )
            guard !plan.payloads.isEmpty else { return false }
            return await sendToOwnDevices(
                plan: plan, messageId: id.uuidString.lowercased(), otherDevices: targets,
                senderUserId: account, senderDeviceId: me,
                timestamp: UInt64(Date().timeIntervalSince1970)
            )
        } catch {
            Log.info("ACCOUNT_KEY: own-device fetch failed: \(error)", category: "MultiDevice")
            return false
        }
    }

    // MARK: - Private helpers

    /// One device did not get its copy — count it and say why.
    ///
    /// Every exit from the old fan-out used to be a `Log.info` and a `return`, which is why the
    /// release gate for §C could not be evaluated: nothing separated "this account has one device"
    /// from "the second device was never reached". See `MetricEvent.fanoutDeviceSkipped` for the
    /// closed set of reasons. The recipient copies count themselves in the pipeline now; what is
    /// left here is our own devices' sync and a retry attempt that failed whole.
    ///
    /// The `believed=` figure comes from `PeerDevice` — the durable account → devices directory
    /// filled at the same seam that fetches bundles — and is deliberately not folded into the
    /// counter. It is what we were last told, possibly hours ago. A belief in the log, a fact in
    /// the metric.
    private func recordSkip(
        _ reason: String,
        peer: String,
        error: Error? = nil,
        device: String? = nil
    ) async {
        PerformanceMetrics.shared.record(.fanoutDeviceSkipped, label: reason)

        let believed = peer.isEmpty ? 0 : SessionAddressing.deviceIds(ofPeer: peer).count

        let target = device.map { " device=\($0.prefix(8))…" } ?? ""
        let why = error.map { ": \($0)" } ?? ""
        Log.info(
            "MultiDevice copy skipped for \(peer.prefix(8))… — reason=\(reason)" +
            "\(target) believed=\(believed)\(why)",
            category: "MultiDevice"
        )
    }


    private func fetchOwnOtherDevices(myUserId: String, myDeviceId: String, fresh: Bool = false) async throws -> [DeviceBundleData] {
        if !fresh, let cache = ownDeviceCache,
           Date().timeIntervalSince(cache.fetchedAt) < cacheTTL {
            return cache.bundles.filter { $0.deviceId != myDeviceId }
        }
        // Enumerating OUR OWN devices — never burn our own one-time pre-keys just to
        // list them. (The server also refuses to consume on a self-fetch.)
        let all = try await KeyServiceClient.shared.getPreKeyBundles(userId: myUserId, consumeOneTimePrekey: false)
        ownDeviceCache = DeviceCache(bundles: all, fetchedAt: Date())
        // Sync our own SPK upload timestamp from the server-reported value.
        // This corrects stale local UserDefaults (e.g. set to Date.now during
        // account recovery while the server still holds an older key).
        if let own = all.first(where: { $0.deviceId == myDeviceId }),
           own.bundle.spkUploadedAt > 0 {
            PreKeyRotationService.shared.syncSpkUploadTimestamp(
                serverUploadedAt: TimeInterval(own.bundle.spkUploadedAt)
            )
        }
        return all.filter { $0.deviceId != myDeviceId }
    }

    /// Open the session a copy to one of our own devices goes out on.
    ///
    /// A new device publishes its post-quantum keys after the link, so a list fetched in between
    /// holds a bundle the core refuses, for the cache's hour, and copies are not retried
    /// (todo/276). The refusal names the entry: the list goes, and this one copy asks once for the
    /// device's bundle as it is now. Keys still not there means the next send asks again.
    func openOwnDeviceSession(
        contactId: String,
        bundle: PublicKeyBundleData,
        freshBundle: () async throws -> PublicKeyBundleData?
    ) async throws {
        do {
            try openOwnDeviceSessionNow(contactId: contactId, bundle: bundle)
        } catch SessionError.peerNotPostQuantum(let reason) {
            invalidateOwnDeviceCache()
            guard let fresh = try await freshBundle() else {
                throw SessionError.peerNotPostQuantum(reason: reason)
            }
            try openOwnDeviceSessionNow(contactId: contactId, bundle: fresh)
        }
    }

    private func openOwnDeviceSessionNow(contactId: String, bundle: PublicKeyBundleData) throws {
        do {
            _ = try SessionInitializationService.shared.initializeSession(
                userId: contactId,
                bundle: bundle
            )
        } catch SessionError.peerSPKStale {
            // Own replica has been offline too long to rotate its SPK — degrade rather
            // than drop the sync. Flags the session at-risk (see stale-peer-reachability).
            _ = try SessionInitializationService.shared.initializeSession(
                userId: contactId,
                bundle: bundle,
                allowStale: true
            )
        }
    }

    /// One copy to one of **our own** devices: ensures a session exists, encrypts, sends.
    /// Swallows errors and the server's refusals — counted as `sync_send_failed`, not retried. False
    /// tells the caller the copy did not go: read markers, the card and the profile try again later.
    ///
    /// Unsealed, and that is the one legitimate exemption: the pair is (me, me), which the relay
    /// knows from the authenticated channel before it opens the envelope, and `conversation_id`
    /// is empty — so a seal would hide nothing. See `SealingExemption.ownDevices`. A copy to a
    /// **peer's** device is a different thing and does not come through here: the pair (me, them)
    /// is exactly what sealed sender hides, and `OutboundMessagePipeline.sendEncrypted` seals it.
    /// Until 2026-08-30 this function served both with the exemption hardcoded, and for the peer
    /// copies the claim was false — once per extra device of theirs, per message.
    private func sendToDevice(
        plaintext: Data,
        messageId: String,
        networkRecipientUserId: String,
        contactId: String,
        bundle: PublicKeyBundleData?,
        senderUserId: String,
        recipientDeviceId: String,
        timestamp: UInt64,
        spendUnit: TokenSpendUnit? = nil
    ) async -> Bool {
        do {
            // The certificate names the device that wrote the copy, and every copy carries it:
            // nothing else says which session it is read on, and whether the sibling still holds
            // this session is its knowledge, not ours. Without one no copy is written, before the
            // ratchet moves. Cached for its 24 h, so a network call once a day at most.
            let certificate = try await StealthSenderService.shared.getSenderCertificate()

            // Ensure a session exists for this contactId; never clobber an existing one.
            if !CryptoManager.shared.hasSession(for: contactId) {
                guard let bundle else { throw CryptoManagerError.sessionNotFound }
                try await openOwnDeviceSession(contactId: contactId, bundle: bundle) {
                    try await KeyServiceClient.shared.getPreKeyBundles(
                        userId: senderUserId,
                        deviceIds: [contactId],
                        consumeOneTimePrekey: false
                    ).first { $0.deviceId == contactId }?.bundle
                }
            }

            let encPayload = try OutboundSessionService.shared.encryptOutgoing(
                plaintext: plaintext,
                messageId: messageId,
                toDevice: contactId
            )
            let copyPayload = try OwnDeviceCopy.wrap(certificate: certificate, wirePayload: encPayload)

            let answer = try await sendCopy(
                messageId, senderUserId, copyPayload, timestamp, recipientDeviceId
            )

            CryptoManager.shared.saveSessionToKeychain(forDevice: contactId)
            // An answer, not a thrown error: the transport worked and the server said no.
            guard !answer.wasRefused else {
                throw OwnCopyRefused(errorCode: answer.errorCode, retryAfterMs: answer.retryAfterMs)
            }
            Log.info("MultiDevice[sync]: sent to \(contactId.prefix(20))…", category: "MultiDevice")
            return true
        } catch {
            // A device of *ours* that did not get its copy — labelled apart from a peer's device,
            // because "the peer never saw it" and "my iPad never saw it" are different failures
            // with the same shape.
            await recordSkip(
                "sync_send_failed",
                peer: networkRecipientUserId,
                error: error,
                device: contactId
            )
            return false
        }
    }
}

/// The server answered a copy to our own device with a refusal. Printed in the skip's log line.
private struct OwnCopyRefused: Error {
    let errorCode: String
    let retryAfterMs: Int64
}

