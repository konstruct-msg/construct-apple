//
//  MessageRouter.swift
//  Construct Messenger
//
//  Incoming messages: what can be decided from the envelope, then the core, then what the stream
//  cursor does with the message. What an opened message says is carried out in
//  `MessageRouter+Opened.swift`, whichever answer of the core brought it.
//
//  Messages that arrive before their sender's session is ready wait in the core's queue
//  (decisions/first-contact-queue-keyed-by-claimed-device.md), and what was opened waits there until
//  it is written (decisions/opened-message-is-stored-before-its-key-is-spent.md). Nothing is held here.
//

import Foundation
import SwiftProtobuf
#if canImport(UIKit)
import UIKit
#endif

@MainActor
final class MessageRouter {

    // MARK: - Delegate

    weak var delegate: (any MessageRouterDelegate)?

    /// Where an opened call signal goes: the sender's account, the device that wrote it, the signal.
    /// Replaced in tests, as `CallManager` is a singleton with no other way to see one arrive.
    var onCallSignal: (String, String, Shared_Proto_Signaling_V1_WebRTCSignal) -> Void = {
        CallManager.shared.handleCallSignalProto(from: $0, device: $1, signal: $2)
    }

    init() {
        SessionActionExecutor.shared.onOpened = { [weak self] in self?.handleOpened($0) }
    }

    private var processingMessageIds: Set<String> = []

    /// The account each device that has a message waiting in the core's queue claimed to be of, by
    /// device. At first contact this is the only place that says it. Never cleared: whether a
    /// message still waits is the core's to say (`peerHandshakeHeld`).
    private var accountOfWaitingDevice: [String: String] = [:]

    /// SESSION_RESET_INIT messages (24) given to the core and not opened yet: the type is in the
    /// envelope alone, so nothing in the opened message says it is not one to show.
    /// Receive guard until `RetiredSessionControl.removeAfter`.
    private var retiredInits: Set<String> = []

    func takeRetiredInit(_ messageId: String) -> Bool {
        retiredInits.remove(messageId) != nil
    }

    /// Opens the SealedInner at the STEALTH boundary in `routeIncomingMessage`. Injected rather
    /// than reached through `StealthSenderService.shared` so the post-unseal routing decisions
    /// are drivable without Keychain identity keys or a genuine sealed box.
    ///
    /// The dependency is explicit because this boundary is where `f39e03b4` broke: the recovered
    /// `contentType` must be remapped into the routing kind, and *nothing* could execute that
    /// line under test — sealed END_SESSION / SESSION_RESET_INIT were dropped in production for
    /// four days with the whole suite green.
    var sealedSenderResolver: any SealedSenderResolving = StealthSenderService.shared

    /// Message ids that already consumed their one unseal-failure redelivery
    /// (sealed-sender-resilience lever A). First unseal failure defers (holds the
    /// cursor → server re-delivers once); a second failure for the same id gives up and
    /// drops. Bounded so a flood of undecryptable boxes can't grow it without limit.
    private var unsealDeferredIds: [String] = []
    private func consumeUnsealRetry(_ id: String) -> Bool {
        if unsealDeferredIds.contains(id) { return false } // already retried → give up
        unsealDeferredIds.append(id)
        if unsealDeferredIds.count > 512 { unsealDeferredIds.removeFirst() }
        return true // first failure → allow one redelivery
    }

    /// Refreshes the cached bundle-signing key off the hot path when a sealed message
    /// arrived unvouched or unsealable — likely a missing/stale key. `fetchAndCacheRelayConfig`
    /// caches the bundle key before the relay guard, so this works even when VEIL is inactive
    /// (sealed-sender-resilience lever B: decoupled from the VEIL fetch). Debounced to at most
    /// once a minute so a burst of such messages can't spam the network.
    private var lastBundleKeyRefresh: Date = .distantPast
    private func refreshBundleKeyIfStale() {
        guard Date().timeIntervalSince(lastBundleKeyRefresh) > 60 else { return }
        lastBundleKeyRefresh = Date()
        Task { _ = await VeilCertFetcher.shared.fetchAndCacheRelayConfig(urgent: true) }
    }

    /// Let the stream past messages from `account` that the core gave up because no session opened.
    /// It recorded each, so a redelivery stops there.
    func release(_ messageIds: [String], from account: String) {
        for id in messageIds {
            if SessionAddressing.isOurOwnAccount(account) {
                // Say so: a copy that leaves no trace is indistinguishable from one that never
                // arrived.
                Log.error("SENDER_SYNC: \(id.prefix(8))… opened no session — dropped", category: "MessageRouter")
                PerformanceMetrics.shared.record(.senderSyncUnroutable, label: "no_own_device_session")
            }
            StreamCursorTracker.shared.resolve(messageId: id)
        }
    }

    /// The devices of `peerId` that a message waiting in the core came from, as their sender
    /// certificates named them.
    func claimedDevicesAwaitingCore(ofPeer peerId: String) -> [String] {
        accountOfWaitingDevice.filter { $0.value == peerId }.map(\.key)
    }

    /// Whether a redelivery can be dropped without unsealing it.
    ///
    /// The expensive part of routing an incoming message is recovering the sealed sender — an
    /// Ed25519 verification — and it runs before anything knows the message is a duplicate. At 51
    /// redeliveries a second that is a saturated core (build 584: CPU 100–128 %, thermal
    /// nominal → fair, 99.6 % of incoming already processed).
    ///
    /// The one reason the full path still has work to do for a duplicate can be answered from the
    /// envelope, without opening the seal: **the receipt resend.** A duplicate re-sends a delivery
    /// receipt at most once per window, and the throttle is keyed on the message id. While it is
    /// still suppressing, there is no receipt to send and therefore no need for the sender the
    /// unseal would recover. (A msgNum-0 message was kept on the full path for the orphaned-init
    /// exception until 2026-11-08; that exception is gone, todo/252.)
    ///
    /// Deliberately *not* keyed on "is this sealed": an identified redelivery has the same nothing
    /// to do, and a rule that applies to one wire form and not the other is the kind of split this
    /// codebase keeps paying for.
    nonisolated static func canSkipRedeliveryBeforeUnseal(
        isProcessed: Bool,
        receiptStillThrottled: Bool
    ) -> Bool {
        isProcessed && receiptStillThrottled
    }

    /// A message the peer is still redelivering is already in the transcript, and re-sending the
    /// receipt is the only thing that can move their checkmark off "sent" if our first one was
    /// lost. Once per message per window, not once per redelivery: a receipt is itself a message,
    /// and answering every redelivery turned 6236 duplicates into 3754 sends on 2026-08-04.
    /// Moved here from the app's own duplicate check when that went (todo/252).
    private func resendReceiptForDuplicate(_ messageId: String, to otherUserId: String) {
        if ReceiptResendThrottle.shared.shouldSend(messageId: messageId) {
            OutboundSessionService.sendDeliveryReceipt(for: [messageId], to: otherUserId)
        } else {
            PerformanceMetrics.shared.record(.receiptResendThrottled, label: "duplicate_delivery")
        }
    }

    /// The carrier the core's router never reads, so its "handled before?" is asked here: a
    /// DECRYPTION_ERROR is its own event. Everything else is the core's `Duplicate`.
    nonisolated static func isDeduplicatedHere(_ message: ChatMessage) -> Bool {
        message.isDecryptionError
    }

    private func beginProcessing(_ messageId: String) -> Bool {
        processingMessageIds.insert(messageId).inserted
    }

    private func endProcessing(_ messageId: String) {
        processingMessageIds.remove(messageId)
    }

    // MARK: - Message Routing
    
    func routeIncomingMessage(_ message: ChatMessage) {
        // Stream-cursor disposition. Default `.durable` (the core has it, or it is given up → safe
        // to advance the resume cursor). A queued-for-session-init or transient
        // terminal sets `.deferred` (hold the watermark); a duplicate/not-ready exit sets `.skip`
        // (let the owning path resolve it). The defer reports exactly once on every exit path.
        // Untracked ids (backfill, which carries no stream cursor) are no-ops in the tracker.
        var streamOutcome: StreamCursorTracker.Outcome = .durable
        defer { StreamCursorTracker.shared.report(messageId: message.id, streamOutcome) }

        guard let currentUserId = AuthSessionManager.shared.currentUserId else {
            streamOutcome = .skip
            return
        }
        // A per-device copy from a peer, addressed to one of our *siblings*.
        //
        // Delivery is per account, not per device: `messaging-service/src/core.rs` writes each
        // envelope to every one of the recipient's per-device streams. So once a sender fans out,
        // an account with three devices receives, on each of them, the two copies meant for the
        // other two — and only one session can open each.
        //
        // Without this the foreign copies take the ordinary decrypt path, fail, and on
        // `messageNumber == 0` reach for a key bundle and can drive session healing — which
        // archives a healthy session. That is the churn the device tag exists to prevent, and it
        // became reachable the day recipient copies started going out per device (2026-08-30).
        //
        // `.undecidable` means we cannot tell — a peer device we never pinned looks the same as a
        // sibling's copy — and it is treated as ours: attempting a copy costs a failed decrypt,
        // discarding one loses a message from the transcript.
        // §D: the device that wrote this copy. A local, not a map keyed by message id — the naming
        // and the decrypt that consumes it are both in this function, and a dictionary here would
        // be one more thing to expire.
        //
        // Written twice below, and only the second one fires in practice. The wire-id tag is read
        // here because it is the only answer available *before* the unseal; on a sealed delivery
        // there is no tag to read, because the relay rebuilds the envelope from `sealed_inner` and
        // stamps its own id (measured 2026-09-06: 32 tagged copies sent, 0 of 773 incoming ids
        // carrying a marker). The certificate answers it after the unseal instead. The branch is
        // kept for the identified path, which still delivers `Envelope.message_id` verbatim.
        var namedSenderDevice: String?

        if DeviceCopyWireId.audience(of: message.id) == .recipient {
            let reading = DeviceCopyWireId.read(
                wireId: message.id,
                ourDeviceId: AuthSessionManager.shared.currentDeviceId,
                tagger: SenderSyncDeviceTag.Tagger.current,
                peerIdentityKeys: PeerDeviceRegistry.shared.identityKeys(of: message.from),
                peerDeviceSetIsComplete: PeerDeviceRegistry.shared.deviceSetIsKnown(for: message.from)
            )
            let verdict = reading.verdict
            PerformanceMetrics.shared.record(.deviceCopyVerdict, label: verdict.metricLabel)
            // §D. The tag verification just named the device that wrote this copy; remembered here
            // so the decrypt below asks that device's session instead of walking, and so a failure
            // is attributed to it instead of to whichever session the walk happened to try last.
            if let sender = reading.senderDevice {
                namedSenderDevice = sender
                PerformanceMetrics.shared.record(.deviceCopyVerdict, label: "sender_named")
            }
            if verdict == .foreign {
                Log.debug(
                    "FAN-OUT: \(message.id.prefix(8))… is addressed to another of our devices — skipping",
                    category: "MessageRouter"
                )
                PersistentACKStore.shared.markProcessed(message.id, senderId: message.from)
                return
            }
        }

        // Redelivery fast path — **before** the unseal, which is the whole point.
        //
        // Redeliveries are normal traffic, not only a defect: the resume is inclusive at the
        // cursor, and a cursor stalled behind an unresolved entry (decisions/stream-cursor-stall-
        // anatomy) resends everything after it on every reconnect. When this was written the
        // server also ignored `since_cursor` (fixed 2026-08-04, vault backend/MESSAGING_INITIAL_POLL_
        // IGNORES_SINCE_CURSOR.md), and the stream was mostly messages already handled. Build 584, four minutes on one device:
        //
        //     12 252  incoming            (51/s)
        //     12 204  "already-processed"  (99.6 %)
        //     12 170  sealed-sender signature verifications
        //     CPU 100–128 % sustained, thermal nominal → fair
        //
        // Every one of those paid an Ed25519 verification and a ten-line RAW dump *before*
        // reaching the duplicate check that threw the result away. The redelivery is the server's
        // defect; burning a core on it is ours.
        //
        // Nothing is lost by leaving early: the one thing the full path still does for a duplicate,
        // the receipt resend, is already suppressed by the throttle, which is keyed on the message
        // id. (The orphaned-init exception kept msgNum 0 off this path until 2026-11-08, todo/252.) The exit is `.durable`, exactly as the
        // duplicate branch below produces, so cursor bookkeeping is unchanged — the `defer` above
        // still reports.
        if Self.canSkipRedeliveryBeforeUnseal(
            isProcessed: PersistentACKStore.shared.isProcessed(message.id),
            receiptStillThrottled: ReceiptResendThrottle.shared.isThrottled(messageId: message.id)
        ) {
            PerformanceMetrics.shared.record(.redeliverySkippedBeforeUnseal, label: "processed")
            return
        }

        // STEALTH: resolve sender from sealed inner before any routing.
        // `from` is empty for ConstructSEALED messages — decrypt to recover sender ID.
        var message = message
        if message.from.isEmpty && !message.sealedInnerData.isEmpty {
            // A copy sealed to one of our other devices is not a failure and must not be treated
            // as one: it can never open here, so deferring it spends a redelivery and a stream
            // cursor round-trip on a certainty, and counting it hides real unseal failures inside
            // the expected ones. Checked before the attempt because the attempt is what costs.
            if let target = StealthSenderService.otherDeviceAddressed(
                sealedInnerBytes: message.sealedInnerData,
                ourDeviceId: SessionAddressing.localIdentity()
            ) {
                // Which device, and whether it is currently ours. The drop is the same in all
                // three cases — this copy can never open here — but a sibling's copy off the
                // account stream is an expected duplicate, and a copy for a device outside the
                // set is either a misroute or a revoke's backlog. The line that said only
                // "another of our devices" claimed the first while checking neither.
                //
                // No ERROR on `.notOurs`, deliberately. The first version raised one, and the
                // next run produced 24 of them from a single revoke: the mailbox still held
                // copies addressed to the device that had just been removed, and every one of
                // them read as a routing defect. The count is the instrument; a burst right
                // after a revoke is expected, a count that keeps rising without one is not.
                let origin = StealthSenderService.classifyOtherDevice(
                    target,
                    ourDeviceIds: MultiDeviceSendCoordinator.shared.knownOwnDeviceIds(myUserId: currentUserId)
                )
                Log.debug(
                    "STEALTH: \(message.id.prefix(8))… is sealed to \(target.prefix(8))… (\(origin.rawValue)) — dropping, not ours to open",
                    category: "MessageRouter"
                )
                PerformanceMetrics.shared.record(.stealthCopyForSibling, label: origin.rawValue)
                streamOutcome = .durable
                return
            }
            guard let resolved = sealedSenderResolver.resolveSender(sealedInnerBytes: message.sealedInnerData) else {
                // Unseal itself failed — no sender/payload recoverable (sealed-sender-resilience
                // lever A: this is the ONLY sealed drop). Give it one redelivery (a box that
                // fails to open right after an identity-key rotation deserves a second chance)
                // before dropping for good, instead of the old instant permanent loss.
                PerformanceMetrics.shared.record(.stealthUnsealFailure, label: "routeIncomingMessage")
                let unnamed = StealthSenderService.namesNoRecipientDevice(sealedInnerBytes: message.sealedInnerData)
                let disposition = StealthSenderService.unsealFailureDisposition(
                    namesNoRecipientDevice: unnamed,
                    ownDeviceCount: MultiDeviceSendCoordinator.shared.knownOwnDeviceIds(myUserId: currentUserId).count,
                    alreadyDeferred: unsealDeferredIds.contains(message.id)
                )
                switch disposition {
                case .deferOnce:
                    _ = consumeUnsealRetry(message.id)
                    Log.error("STEALTH: unseal failed for \(message.id.prefix(8))… — deferring for one redelivery", category: "MessageRouter")
                    PerformanceMetrics.shared.record(.stealthUnsealDefer, label: "routeIncomingMessage")
                    refreshBundleKeyIfStale()
                    streamOutcome = .deferred
                case .drop where unnamed && !unsealDeferredIds.contains(message.id):
                    Log.info("STEALTH: \(message.id.prefix(8))… names no device and does not open here — a sibling's copy, dropping", category: "MessageRouter")
                    PerformanceMetrics.shared.record(.stealthCopyForSibling, label: "unnamed")
                    streamOutcome = .durable
                case .drop:
                    Log.error("STEALTH: unseal failed again for \(message.id.prefix(8))… — dropping", category: "MessageRouter")
                    streamOutcome = .durable
                }
                return
            }

            // Unseal succeeded — sender + payload recovered. Attestation only tags trust;
            // an unvouched sender is still delivered (the ratchet is the real auth) and
            // self-heals the bundle-key cache for next time.
            if case .unvouched(let reason) = resolved.trust {
                Log.info("STEALTH: delivering UNVOUCHED sender \(resolved.senderId.prefix(8))… (\(reason))", category: "MessageRouter")
                PerformanceMetrics.shared.record(.stealthUnvouchedDelivery, label: "\(reason)")
                if reason != .expired {
                    // .badSignature / .noKey most likely mean a missing/stale bundle key —
                    // refresh it off the hot path so the next message re-vouches.
                    refreshBundleKeyIfStale()
                }
            }

            // The unseal boundary. `contentType` is the only type the message carries, so the
            // predicates that route it (isEndSession / isSessionResetInit / …) cannot disagree
            // with it any more. Copying the outer "DIRECT_MESSAGE" stamp into a parallel field
            // is what left those predicates false after sealed delivery
            // (SEALED_CONTROL_CHANNEL_REMEDIATION); the field is gone as of 2026-08-02.
            let recoveredKind = ContentTypeRouting.kind(for: resolved.contentType)  // log only
            message = message.resolvingSealedSender(resolved, currentUserId: currentUserId)
            Log.debug(
                "STEALTH: resolved sender → \(resolved.senderId.prefix(8))… ct=\(resolved.contentType) kind=\(recoveredKind.rawValue)",
                category: "MessageRouter"
            )
            // §D, the half that works. The certificate names the writing device, sealed to us and
            // covered by the server signature, so the decrypt below asks that one session instead
            // of walking the peer's devices. The tag branch above cannot supply this on a sealed
            // delivery — see `ResolvedSender.senderDeviceId` — and every delivery is sealed.
            if !message.senderDeviceId.isEmpty {
                namedSenderDevice = message.senderDeviceId
                PerformanceMetrics.shared.record(.deviceCopyVerdict, label: "sender_named")
            }
            // Nothing branches on `resolved.contentType` beyond this point for the four types that
            // moved into the frame (12/14/25/26) — it is UNSPECIFIED for all of them now. Only
            // END_SESSION (21) and SESSION_RESET_INIT (24) still say anything here.
        }

        // A message replayed from the confirm hold or the pending queue arrives here already
        // resolved — `from` filled, sealed bytes spent — so the branch above does not run, but
        // the device it named is still on the message. Without this the replay asked about the
        // pinned device's session, found it down, and tore the peer down over a message whose
        // own session was alive (stand, 2026-09-21 18:38:35: `device=pinned, hasSession=false`
        // on two replays, then END_SESSION to the sibling).
        if namedSenderDevice == nil, !message.senderDeviceId.isEmpty {
            namedSenderDevice = message.senderDeviceId
        }

        let otherUserId = message.from == currentUserId ? message.to : message.from

        guard beginProcessing(message.id) else {
            Log.debug("Skipping in-flight duplicate \(message.id.prefix(8))…", category: "MessageRouter")
            // The concurrent in-flight processing owns this message's cursor outcome.
            streamOutcome = .skip
            return
        }
        defer { endProcessing(message.id) }

        // Locked-device guard. When the app is woken by a push while the screen is locked,
        // the device key material (signing/identity/prekeys) can be unreadable, so
        // OrchestratorCore never gets built (`coreNotInitialized`). We can neither decrypt
        // nor init a session. DEFER: hold the stream cursor, do NOT ACK and do NOT send
        // END_SESSION — the server re-delivers and we process once unlocked + core is ready.
        // This is the fix for the "Encrypted session out of sync" desync: previously a
        // locked-launch incoming with no session tore down a perfectly healthy session.
        // Mirrors AuthViewModel's "defer recovery to foreground" behaviour.
        if !CryptoManager.shared.isInitialized {
            Log.info("Core not initialized (device likely locked) — deferring incoming \(message.id.prefix(8))… (no ACK, no END_SESSION)", category: "MessageRouter")
            streamOutcome = .deferred
            return
        }

        #if DEBUG
        Log.debug("INCOMING message RAW from server:", category: "MessageRouter")
        Log.debug("   messageId: \(message.id)", category: "MessageRouter")
        Log.debug("   from: \(message.from)", category: "MessageRouter")
        Log.debug("   to: \(message.to)", category: "MessageRouter")
        Log.debug("   messageNumber: \(message.messageNumber) kind: \(message.initKind) payload: \(message.rawPayload.count)B", category: "MessageRouter")
        Log.debug("   isEndSession: \(message.isEndSession)", category: "MessageRouter")
        #endif
        
        // 1. Whether a message was handled before is the core's answer for everything its router
        //    reads: `DuplicateDropped`, from the marks it keeps in the store. One carrier does
        //    not go through that router — a DECRYPTION_ERROR is its own event — so for it the
        //    question is asked here.
        //
        //    Until 2026-11-08 it was asked here for every message, ahead of the core, with an
        //    "orphaned init" exception that re-processed a handshake when no session was held and
        //    `FailedInitMessageStore` to stop it looping (todo/252,
        //    `decisions/one-answer-to-already-processed.md`). That was a session decision in Swift,
        //    and it is not needed: a session renews by sending, and the peer's next message carries
        //    the handshake header again until we answer.
        if Self.isDeduplicatedHere(message), PersistentACKStore.shared.isProcessed(message.id) {
            Log.debug("Skipping already-processed \(message.id.prefix(8))… (not routed by the core)", category: "MessageRouter")
            return
        }

        // 2. SENDER_SYNC — a copy of our own outgoing message, from another device of ours. The core
        //    opens it like any message; which device it may name and where it is filed are its own.
        if message.isSenderSync {
            streamOutcome = handleSenderSync(message)
            return
        }

        //    A sibling could not read a copy we sent it: ours to answer, though from and to are
        //    both us. Before the reflection guard, which would drop it: until we hear it, every later
        //    copy goes out on a state the sibling does not hold.
        if message.isDecryptionError, Self.isFromAnotherOwnDevice(
            message, ourAccountId: currentUserId, ourDeviceId: AuthSessionManager.shared.currentDeviceId
        ) {
            streamOutcome = receiveDecryptionError(message, from: currentUserId)
            return
        }

        // 2a. Own-account traffic that is *not* a SENDER_SYNC.
        //
        // Every own-device copy is addressed `from == to == us`, and only a copy and a sibling's
        // error (both above) legitimately arrive in that shape. Anything else self-addressed is one
        // of our own sends handed straight back by the server's per-device fan-out — most often a
        // delivery receipt, whose real content type rides inside the KNST frame, so the outer
        // envelope reads DIRECT_MESSAGE and nothing above this point can tell it from a message by
        // a contact.
        //
        // Without this guard `otherUserId` — `from == me ? to : from` — answers **me**, and the
        // whole path below treats us as the person on the other side. On the three-device stand
        // 2026-08-27 that minted a chat with ourselves, ran the concurrent-init tie-break against
        // our own device, fetched our own pre-key bundle, and sent a SESSION_RESET_INIT to
        // ourselves — which archived a healthy session and re-initialised it. The chat in the list
        // was the cheap half.
        //
        // The receipt that seeded it is suppressed at source in `sendDeliveryReceipt`; this stays
        // because it also covers copies already on the server and sends by an older build.
        if SessionAddressing.isOwnReflection(
            from: message.from, to: message.to, ourAccountId: currentUserId
        ) {
            Log.info(
                "Self-addressed \(message.id.prefix(8))… (ct=\(message.contentType)) — our own traffic reflected back by the fan-out, not a peer message",
                category: "MessageRouter"
            )
            PerformanceMetrics.shared.record(.selfAddressedDropped, label: "ct_\(message.contentType)")
            PersistentACKStore.shared.markProcessed(message.id, senderId: otherUserId)
            return
        }

        // A SESSION_RESET_INIT (content type 24) from a build before 2026-09-27 is not special any
        // more: it is a message carrying the handshake header, and it opens like one below. Its
        // payload is a control string, discarded when it opens (`retiredInits`).
        if message.isSessionResetInit { retiredInits.insert(message.id) }

        // 3. END_SESSION (21) from a build before 2026-09-27: acknowledged and nothing else. It
        //    named no state, so nothing here could tell whether it was about the one we hold — the
        //    decryption error below does. Receive guard until `RetiredSessionControl.removeAfter`.
        if message.isEndSession {
            PersistentACKStore.shared.markProcessed(message.id, senderId: otherUserId)
            Log.info("END_SESSION from \(otherUserId.prefix(8))… — retired message type, acknowledged and ignored", category: "MessageRouter")
            return
        }

        // 3a. DECRYPTION_ERROR (28): the peer could not read something we sent it. The core opens
        //     it and decides — retire our current state when it names that state, resend the
        //     named message once — and nothing here second-guesses it.
        if message.isDecryptionError {
            streamOutcome = receiveDecryptionError(message, from: otherUserId)
            return
        }

        // 4. Handle messages from contacts whose chat was explicitly deleted.
        //    A real handshake means the sender fetched our *current* public keys (via a fresh
        //    invite) and started a new session — a legitimate re-contact, so clear the deleted flag
        //    and process normally (the chat is made again when the message is written).
        //    Anything else is an old session we no longer have keys for — skip it.
        //
        //    This condition used to be `messageNumber == 0`, which is not what it was reading as.
        //    A DH sending chain also starts at 0, so a mid-session leftover from the deleted
        //    contact's replayed backlog satisfied it, and a backlog is replayed on every reconnect
        //    while the cursor is stalled (decisions/stream-cursor-stall-anatomy — on 2026-08-19 it
        //    was, and the server was not at fault). The contact came back after every single
        //    deletion, reported on device 2026-08-19. Same misreading as the RESPONDER init
        //    guard; same classifier fixes both.
        if DeletedContactsStore.shared.isDeleted(otherUserId) {
            let kind = message.initKind
            if kind == .handshake {
                Log.info("Handshake from previously-deleted contact \(otherUserId.prefix(8))… (msgNum=\(message.messageNumber)) — clearing deleted flag", category: "MessageRouter")
                DeletedContactsStore.shared.remove(otherUserId)
                // Fall through to normal processing below.
            } else {
                Log.debug("\(kind) from deleted contact \(otherUserId.prefix(8))… (msgNum=\(message.messageNumber)) — not resurrecting, answering with a decryption error", category: "MessageRouter")
                // Answered, not just dropped. The deletion forgot the session, so the core cannot
                // read this and sends its writer a decryption error; the writer opens a new state
                // and resends, and that handshake is what the branch above resurrects the contact
                // on. On 2026-09-04 a pruned contact's peer sent msgNum 1–5 into this branch, every
                // one dropped and every one *sent* on their screen: the handshake never came,
                // because a peer on a healthy session has no reason to send one. The deletion
                // announced an END_SESSION for that until 2026-09-27; now nothing is sent until
                // the peer writes (`decisions/sessions-renew-by-sending.md`).
                streamOutcome = answerWithDecryptionError(message, from: otherUserId)
                PerformanceMetrics.shared.record(.undeliveredNoReceipt, label: "deleted_contact")
                return
            }
        }

        // 5. The sender's contact row. Their chat is made when a message is written into it, so a
        //    control frame or a refused message leaves no empty chat behind.
        do {
            try Self.ensureContact(otherUserId)
        } catch {
            // The core was not given it, so the server has to send it again.
            Log.error("Failed to write the contact for \(otherUserId.prefix(8))…: \(error) — holding \(message.id.prefix(8))…", category: "MessageRouter")
            streamOutcome = .deferred
            return
        }
        
        // 6. Check if we have a session for this user.
        // Guard against startup race: the deferred restoreRecentSessions() may not have run yet
        // if Core Data wasn't ready. Calling restoreSession(for:) here is a targeted, synchronous
        // Keychain load for exactly this contact — a no-op if already in memory (~1µs), or a fast
        // import (~5-10ms) if the session key is in Keychain but not yet loaded into the Rust core.
        // This prevents the false "session out of sync" banner that fires when the gRPC stream
        // delivers a mid-ratchet message (msgNum > 0) before sessions have been fully restored.
        //
        // Asked of the device the certificate names, when it names one. By account this
        // resolved to the pinned device, so a message from the peer's *other* device while the
        // pinned session was down — a reset in flight, a teardown just applied — read as "no
        // session, mid-ratchet" and answered with an END_SESSION for the whole peer, though the
        // session it was actually sent on was alive and listed two lines below as the first
        // decrypt candidate. An unnamed sender still falls back to the pinned device — named here
        // rather than resolved inside `hasSession`, which takes a device since step 6.
        let sessionOwner = namedSenderDevice ?? SessionAddressing.pinnedDevice(ofPeer: otherUserId)
        let hasSession = sessionOwner.map {
            CryptoManager.shared.restoreSession(for: $0)
            return CryptoManager.shared.hasSession(for: $0)
        } ?? false
        Log.info("SESSION_STATE[incoming_message]: userId=\(otherUserId.prefix(8))..., device=\(namedSenderDevice.map { String($0.prefix(8)) } ?? "pinned"), hasSession=\(hasSession), messageId=\(message.id.prefix(8))...", category: "SessionInit")
        
        if !hasSession {
            if namedSenderDevice == nil {
                PerformanceMetrics.shared.record(.firstContactUnattributed, label: sessionOwner == nil ? "none" : "pinned")
            }
            // Only the named device, never the pinned one: the core opens a session from the
            // sender certificate alone (`decisions/first-message-opens-without-the-server.md`), so
            // a message that names no device has nothing to open with whichever device it is
            // filed under. Until 2026-10-04 it was filed under the pinned device and the core then
            // refused it with SENDER_CERTIFICATE_MISSING.
            if let outcome = preflightWithoutSession(
                message,
                from: otherUserId,
                claimed: namedSenderDevice
            ) {
                streamOutcome = outcome
                return
            }
            // Otherwise to the core, under the claimed device, like any other message: with no
            // session it queues it and answers `.openReceiving` (or
            // `.messageQueuedPendingInit` behind an open already under way), handled below.
        }

        // One session reads this: the one the message names. The sender certificate or the
        // session envelope names the writing device on every sealed delivery, so there is nothing
        // to search. Until 2026-10-04 an unnamed message was tried against each of the peer's
        // device sessions in an order the core planned (`plan_receiving_decrypt`, removed in core
        // 0.34.0); only an unsealed message from a peer — TUI, a DEBUG build with sealing off —
        // still names nobody, and it goes to the pinned device alone. With no session the core
        // queues it under the named device (`preflightWithoutSession` refused it otherwise).
        guard let device = sessionOwner else {
            Log.error("\(message.id.prefix(8))… from \(otherUserId.prefix(8))… names no device and none is pinned — skipping", category: "MessageRouter")
            return
        }
        streamOutcome = openThroughCore(message, otherUserId: otherUserId, device: device)
    }

    /// Give the core one message under `device`, and carry out what it decides. The same for a
    /// contact's message and for a copy from another device of ours (`handleSenderSync`), whose
    /// `otherUserId` is our own account. Returns what the stream cursor does with it.
    func openThroughCore(
        _ message: ChatMessage,
        otherUserId: String,
        device: String
    ) -> StreamCursorTracker.Outcome {
        // Rust orchestrator is the SINGLE decrypt path — no Swift fallback.
        // Изъян 4: If orchestratorCore is nil (e.g. Keychain locked after reboot),
        // attempt a one-shot reload before giving up.
        if CryptoManager.shared.orchestratorCore == nil {
            Log.info("OrchestratorCore nil — attempting reload", category: "MessageRouter")
            CryptoManager.shared.reloadCoreFromKeychain()
        }
        guard CryptoManager.shared.orchestratorCore != nil else {
            Log.error("OrchestratorCore still nil after reload — holding \(message.id.prefix(8))… from \(otherUserId.prefix(8))… for redelivery", category: "MessageRouter")
            // Transient (Keychain locked / core not loaded): don't advance — let the server
            // re-deliver after the core recovers rather than acking an unprocessed message.
            return .deferred
        }
        guard let event = buildIncomingEvent(message: message, device: device, account: otherUserId) else { return .durable }
        let actions: [CfeAction]
        do {
            PerformanceMetrics.shared.messageDecryptStart(messageId: message.id)
            actions = try CryptoManager.shared.handleOrchestratorEvent(event, tag: "incoming_message")
            PerformanceMetrics.shared.messageDecryptEnd(messageId: message.id)
        } catch CryptoError.StoreUnavailable(let detail) {
            // Nothing was given out and nothing is lost: the server sends it again.
            Log.error("The store took nothing for \(message.id.prefix(8))…: \(detail) — held for redelivery", category: "MessageRouter")
            return .deferred
        } catch {
            Log.error("handleEvent threw for \(message.id.prefix(8))…: \(error) — dropped", category: "MessageRouter")
            // Mark as processed so BackgroundFetch does not re-process this undecryptable
            // message on every background cycle (which would recreate ghost contacts and cause
            // Core Data validation errors). A throw is the core refusing the event, not a
            // session failing to read it, so there is no state to name in a decryption error.
            PersistentACKStore.shared.markProcessed(message.id, senderId: otherUserId)
            return .durable
        }

        // Everything the answer asks for, in one place (`SessionActionExecutor`): the saves, the
        // rows, a decryption error to send. It may carry earlier messages too — one whose write had
        // to wait — so what became of this one is read by its id.
        SessionActionExecutor.shared.execute(actions)

        switch OrchestratorActionPlan.routingVerdict(on: message.id, from: device, in: actions) {
        case .opened:
            // The core has it until its row is written, so the cursor may pass it either way. A part
            // that waits for others does not hold the watermark either: the store has it.
            return .durable
        case .unreadable:
            // Nothing held for the device reads it and it carries no handshake. The core recorded
            // it and built the decryption error to its writer (sealed messages), sent above. The
            // writer resends the message on the state it opens next, so the cursor moves past
            // this copy.
            Log.info("SESSION_STATE[unreadable]: \(message.id.prefix(8))… from \(otherUserId.prefix(8))… msgNum=\(message.messageNumber) — the writer is told", category: "SessionInit")
            if message.isSenderSync {
                PerformanceMetrics.shared.record(.senderSyncUnroutable, label: "no_session_and_not_first")
            } else {
                PerformanceMetrics.shared.record(.undeliveredNoReceipt, label: "unreadable")
            }
            return .durable
        case .openReceiving:
            // The core queued this message under `device` — the one the sender certificate
            // named, or the pinned one — and granted the open. First contact and a new state over
            // one held alike end here (the held one becomes a previous state): the core holds the
            // message and its certificate, and the open (`SessionCoordinator.openReceiving`) asks
            // nothing of the server — the key comes from the certificate.
            let peer = PeerAddress(account: otherUserId, device: device)
            Log.info("SESSION_STATE[first_message]: \(message.id.prefix(8))… msgNum=\(message.messageNumber) queued in the core for \(peer) — opening", category: "SessionInit")
            accountOfWaitingDevice[device] = otherUserId
            delegate?.messageRouter(self, canOpenReceiving: peer, for: message)
            // Held in the core until the open drains it or drops it — hold the cursor.
            return .deferred
        case .waiting:
            // Held inside the core behind an open under way, whose drain reads it, or refused by a
            // full queue: either way the server still has it and the cursor stays.
            accountOfWaitingDevice[device] = otherUserId
            Log.info("SESSION_STATE[queued_in_core]: \(message.id.prefix(8))… waits for a session with \(device.prefix(8))…", category: "SessionInit")
            return .deferred
        case .duplicate(let recorded):
            // Handled before, or its key is spent and nothing says what for (`recorded` false): the
            // executor counts that one, and "delivered" would hide it from the sender.
            if recorded { resendReceiptForDuplicate(message.id, to: otherUserId) }
            return .durable
        case .malformed:
            // Can never open: decrypt uses the parser that just refused it. Nothing is answered —
            // there is no state in it to name.
            return .durable
        case .none:
            break
        }

        // No actionable routing decision.
        // Include the action types in the log so we can diagnose why Rust returned no
        // routable event without a live debugger (e.g. a msgNum=0 session init arriving
        // while we're already mid-INITIATOR — the most common source of this fallthrough).
        let actionNames = actions.map { action -> String in
            switch action {
            case .messageDecrypted:              return "messageDecrypted"
            case .callSignalDecrypted:           return "callSignalDecrypted"
            case .controlFrameDecrypted:         return "controlFrameDecrypted"
            case .sendDecryptionError:           return "sendDecryptionError"
            case .openReceiving:                 return "openReceiving"
            case .saveToSecureStore:             return "saveToSecureStore"
            case .notifyNewMessage:              return "notifyNewMessage"
            case .messageQueuedPendingInit:      return "messageQueuedPendingInit"
            case .duplicateDropped:              return "duplicateDropped"
            case .malformedDropped:              return "malformedDropped"
            case .scheduleTimer:                 return "scheduleTimer"
            default:                             return "unknown(\(action))"
            }
        }.joined(separator: ",")
        // Known control/signal types falling through here was the face of total delivery
        // failure for four days (INFO looked benign). Promote to ERROR + metric so the
        // next sealed-control regression cannot hide.
        if ContentTypeRouting.isKnownControlContentType(message.contentType) {
            Log.error(
                "handleEvent produced no routing decision for CONTROL ct=\(message.contentType) \(message.id.prefix(8))… msgNum=\(message.messageNumber) actions=[\(actionNames)] — NOT acked, no row written",
                category: "MessageRouter"
            )
            PerformanceMetrics.shared.record(
                .noRoutingDecisionControl,
                label: "ct=\(message.contentType)"
            )
        } else {
            // Ordinary message body: the peer sent it, it is not in the transcript and nothing will
            // put it there, which is precisely what the acceptance criterion ("0 unexplained
            // ERROR") is supposed to catch.
            Log.error(
                "handleEvent produced no routing decision for \(message.id.prefix(8))… msgNum=\(message.messageNumber) actions=[\(actionNames)] — NOT acked, no row written",
                category: "MessageRouter"
            )
            PerformanceMetrics.shared.record(
                .noRoutingDecisionMessage,
                label: actionNames.isEmpty ? "none" : actionNames
            )
        }
        PerformanceMetrics.shared.record(.undeliveredNoReceipt, label: "fallthrough")
        return .durable
    }

    // MARK: - Rust Orchestrator Routing (M5)

    /// This builder is only ever reached by carriers the core reads as ratchet messages: END_SESSION
    /// (21) and DECRYPTION_ERROR (28) exit above, before any decryption. The event's `is_control`
    /// flag, which told the core to archive the session instead, went with END_SESSION on
    /// 2026-09-27. `assertNotControlCarrier` makes the precondition checkable instead of assumed.
    func assertNotControlCarrier(_ message: ChatMessage, path: String) {
        guard message.isEndSession || message.isDecryptionError else { return }
        // Reaching here means a control carrier slipped past its early exit — the sealed remap
        // missing is the way it could happen. The core would then try to unpack a sealed error box
        // as a wire payload and answer it as an unreadable message — a decryption error about a
        // decryption error. ERROR + metric so it is not a silent wrong answer.
        Log.error(
            "ROUTING[control_reached_wire_path]: ct=\(message.contentType) message \(message.id.prefix(8))… reached \(path) — it should have early-exited",
            category: "MessageRouter"
        )
        PerformanceMetrics.shared.record(
            .controlCarrierReachedWirePath,
            label: "ct=\(message.contentType)"
        )
    }

    /// Build a typed `CfeIncomingEvent.messageReceived` from a server message.
    ///
    /// Seam: the orchestrator keeps the session under the sender's device id, so the caller names
    /// the device; everything above it — the transcript, the conversation, the contact row — is by
    /// account.
    private func buildIncomingEvent(message: ChatMessage, device: String, account: String) -> CfeIncomingEvent? {
        assertNotControlCarrier(message, path: "buildIncomingEvent")
        // A message without its wire payload cannot be decrypted: the core reads everything from
        // it. There was a fallback here that rebuilt a payload as JSON — ciphertext and keys as
        // arrays of integers — which the core could not parse, so it never opened a message;
        // removed 2026-09-29 with the event's parsed-field copies.
        guard !message.rawPayload.isEmpty else {
            Log.error("buildIncomingEvent: empty rawPayload for \(message.id.prefix(8))… — nothing to decrypt", category: "MessageRouter")
            return nil
        }

        return .messageReceived(
            messageId: message.id,
            from: device,
            data: message.rawPayload,
            senderCertificate: message.senderCertificate,
            envelopeSession: message.envelopeSession,
            envelope: message.envelopeFacts(account: account)
        )
    }

    /// A message for the transcript: its row, its media, then the receipt that says it is there.
    func receiveMessage(
        quotedMessage: Shared_Proto_Messaging_V1_QuotedMessage?,
        mediaAlbum: Shared_Proto_Messaging_V1_MediaAlbumMessage?,
        storagePayload: Data,
        e2eMessageId: String?,
        in envelope: OpenedEnvelope
    ) throws {
        // Canonical row id: the sender's E2E id from the encrypted KNST header when present,
        // else the envelope id. The server reassigns envelope ids on the sealed-sender path,
        // so only the E2E id lets the sender's cross-device references (edits, receipts,
        // reply targets) resolve on our side. Transport-level ACKs stay on the envelope id.
        let canonicalId = try saveMessage(
            storagePayload, quotedMessage: quotedMessage, e2eMessageId: e2eMessageId, in: envelope
        )
        if let mediaAlbum {
            MediaWireCodec.receiveAlbum(mediaAlbum, for: canonicalId)
        }
        // The message is in the transcript — tell the sender, so their checkmark is true.
        // Carries the canonical (E2E) id so the sender can match its own local row: the envelope
        // id is server-reassigned on the sealed path and means nothing to the sender.
        OutboundSessionService.sendDeliveryReceipt(for: [canonicalId], to: envelope.account)

        SessionActivityTracker.shared.recordActivity(for: envelope.account)
        Log.info("Message received and saved: \(envelope.messageId)", category: "MessageRouter")
    }

    // MARK: - Chat Management
    
    /// The contact row for `userId`, made when there is none — a first message from someone we
    /// hold nothing for.
    private static func ensureContact(_ userId: String) throws {
        let contacts = LocalRepositories.contacts
        if try contacts.contact(userId) == nil {
            try contacts.insert(.new(id: userId, isContact: true, addedAt: Date()))
        }
    }

    /// The chat a message with `peerId` is written into, with its contact row, made if missing —
    /// with no time, so the message's own time moves the preview.
    static func chatId(forPeer peerId: String) throws -> String {
        try ensureContact(peerId)
        return try LocalRepositories.chats.openChat(withPeer: peerId, now: nil).chat.id
    }

    // MARK: - First Message Handling

    /// What happens to a message with no session **before** it goes to the core — the facts the
    /// core cannot see. `nil` hands it to the core, which queues it under `claimed` and grants the
    /// open (`.openReceiving`), or queues it behind an open already under way
    /// (`.messageQueuedPendingInit`).
    ///
    /// This was `handleFirstMessage` until 2026-09-26, which also queued the message in
    /// `PendingSessionQueue`, keyed by account, and asked for the bundle itself. The queue is the
    /// core's now (`decisions/first-contact-queue-keyed-by-claimed-device.md`); what stays here is
    /// the directory, the transcript and the one refusal the decision adds — no device, no guess.
    private func preflightWithoutSession(
        _ message: ChatMessage,
        from userId: String,
        claimed: String?
    ) -> StreamCursorTracker.Outcome? {
        // No sender certificate, so no device to key the core's queue by and no key to open with.
        // Refused rather than guessed — Android's guess (`discoverPeerDevices().first`) is the
        // defect the decision names. From current clients this is only TUI and a DEBUG build
        // with sealed sending switched off. Nothing tells the sender: a decryption error is
        // addressed to a device and sealed to its certificate key, and this message has neither.
        guard claimed != nil else {
            Log.info("SESSION_STATE[first_contact_unattributed]: \(message.id.prefix(8))… from \(userId.prefix(8))… names no device — refused", category: "SessionInit")
            PersistentACKStore.shared.markProcessed(message.id, senderId: userId)
            PerformanceMetrics.shared.record(.undeliveredNoReceipt, label: "first_contact_unattributed")
            return .durable
        }

        // A message with no header and no session used to be answered here, before the core,
        // with an END_SESSION. It goes to the core now like any other: the core tries the
        // previous states it still holds for the device, and when none reads it sends the writer
        // a decryption error naming the state it wrote on (`decisions/sessions-renew-by-sending.md`).
        let initKind = message.initKind

        // The server says this account does not exist. No session can ever be built for it, so
        // queueing its replayed backlog buys nothing and costs the stream cursor.
        switch SessionReducer.vanishedPeerAction(markedAt: VanishedPeerStore.shared.markedAt(userId)) {
        case .proceed:
            break
        case .discard:
            Log.debug("Discarding \(initKind) from vanished peer \(userId.prefix(8))… — no session is possible", category: "MessageRouter")
            PersistentACKStore.shared.markProcessed(message.id, senderId: userId)
            PerformanceMetrics.shared.record(.undeliveredNoReceipt, label: "peer_vanished")
            // `.durable` on purpose: nothing will revisit this message — see `VanishedPeerStore`.
            return .durable
        }
        return nil
    }

    // MARK: - Session Message Handling
    
    /// Check if username needs updating
    func checkUsernameUpdate(for userId: String) {
        guard let user = try? LocalRepositories.contacts.contact(userId) else { return }

        let usernameIsGuid = user.username == userId
        let displayNameIsGuid = user.displayName == userId
        
        if usernameIsGuid || displayNameIsGuid {
            Log.info("Username for \(userId) is still UUID, requesting update", category: "MessageRouter")
            delegate?.messageRouter(self, needsUsernameUpdate: .account(userId))
        }
    }
    
    // MARK: - Decryption errors (decisions/sessions-renew-by-sending.md, variant B)

    /// Whether a self-addressed message was written by another device of ours rather than handed
    /// back to us by the fan-out. The sender certificate names the device.
    nonisolated static func isFromAnotherOwnDevice(
        _ message: ChatMessage, ourAccountId: String, ourDeviceId: String?
    ) -> Bool {
        message.from == ourAccountId && !message.senderDeviceId.isEmpty && message.senderDeviceId != ourDeviceId
    }

    private func receiveDecryptionError(_ message: ChatMessage, from account: String) -> StreamCursorTracker.Outcome {
        let taken = delegate?.messageRouter(
            self,
            receivedDecryptionError: PeerAddress(account: account, device: message.senderDeviceId),
            payload: message.rawPayload,
            opened: message.envelopeSession != nil
        ) ?? false
        guard taken else {
            Log.error("DECRYPTION_ERROR \(message.id.prefix(8))… did not reach the core — held for redelivery", category: "MessageRouter")
            return .deferred
        }
        PersistentACKStore.shared.markProcessed(message.id, senderId: account)
        return .durable
    }

    /// Hand a message we will not otherwise route to the core for the one answer it gives a
    /// message no state reads: a decryption error to its writer. No chat is created and nothing is
    /// saved — the message is only answered. Needs the device its certificate names; an unsealed
    /// message names none and is dropped as before.
    private func answerWithDecryptionError(_ message: ChatMessage, from userId: String) -> StreamCursorTracker.Outcome {
        let device = message.senderDeviceId
        if !device.isEmpty, let event = buildIncomingEvent(message: message, device: device, account: userId) {
            do {
                SessionActionExecutor.shared.execute(
                    try CryptoManager.shared.handleOrchestratorEvent(event, tag: "answer_unreadable")
                )
            } catch CryptoError.StoreUnavailable(let detail) {
                Log.error("The store took nothing for \(message.id.prefix(8))…: \(detail) — held for redelivery", category: "MessageRouter")
                return .deferred
            } catch {
                Log.error("Could not answer \(message.id.prefix(8))… from \(userId.prefix(8))…: \(error)", category: "MessageRouter")
            }
        }
        PersistentACKStore.shared.markProcessed(message.id, senderId: userId)
        return .durable
    }

    // MARK: - Message Persistence
    
    /// Persists an incoming message and returns the canonical row id it was stored under.
    /// `e2eMessageId` (sender's id from the encrypted KNST header) wins over the envelope id —
    /// the server reassigns envelope ids on the sealed-sender path, and edits/receipts/replies
    /// reference the sender's id. Falls back to the envelope id if the E2E id already belongs
    /// to a different author's message (collision guard).
    ///
    /// Done twice it changes nothing: a row we hold is neither counted nor announced again.
    private func saveMessage(
        _ storagePayload: Data,
        quotedMessage: Shared_Proto_Messaging_V1_QuotedMessage?,
        e2eMessageId: String?,
        in envelope: OpenedEnvelope
    ) throws -> String {
        guard let ownUserId = AuthSessionManager.shared.currentUserId else { throw OpenedMessageError.noLocalAccount }
        let peerId = envelope.account
        let previewSource = LocalMessagePayload.decode(storagePayload).previewHint

        // A per-device copy travels under `<baseId>-fd-<tag>`, so the envelope id differs from
        // device to device while the message is one message. The KNST frame carries the sender's
        // own id and is preferred anyway; the fallback strips the suffix so a transcript row has
        // the same id on every device of the account. Without it a reaction sent from one device
        // would reference an id its siblings never stored.
        var canonicalId = Self.incomingRowId(e2eMessageId: e2eMessageId, wireMessageId: envelope.messageId)
        let store = LocalRepositories.messages

        // Check if message already exists (handed out again, a copy under another envelope, …)
        if let existing = try store.message(canonicalId) {
            if existing.fromUserId == peerId {
                try Self.refreshExistingRow(existing, serverOrderKey: envelope.serverOrderKey, body: storagePayload)
                return canonicalId  // Message already exists
            }
            // The E2E id collides with a row from a different author — never overwrite or
            // suppress it; store this message under the (unique) envelope id instead.
            Log.error("E2E id \(canonicalId.prefix(8))… collides with a message from another author — falling back to envelope id", category: "MessageRouter")
            canonicalId = envelope.messageId.lowercased()
            if try store.message(canonicalId) != nil {
                return canonicalId  // already stored under the envelope id
            }
        }

        // Restore reply-to context so the receiver sees the same reply bubble as the sender.
        let reply = Self.replyContext(from: quotedMessage)

        // Create new message — through the repository, whole, in one write.
        let timestamp = envelope.timestamp
        let chatId = try Self.chatId(forPeer: peerId)
        try store.insert(MessageRecord(
            id: canonicalId, chatId: chatId, fromUserId: peerId, toUserId: ownUserId,
            isSentByMe: false, timestamp: timestamp,
            orderKey: envelope.serverOrderKey
                ?? ServerMessageOrder.local(timestamp: timestamp, messageId: canonicalId),
            body: storagePayload, contentType: .regular, deliveryStatus: .delivered, retryCount: 0,
            suiteId: 0, isEdited: false, editedAt: nil, replyToMessageId: reply?.messageId,
            replyQuote: reply?.quote, transcript: nil, transcriptLanguage: nil, transcriptGeneratedAt: nil
        ), searchText: LocalMessagePayload.decode(storagePayload).plainText)
        // The list row, after the message is saved — through the repository, never in this context.
        MessagePersistenceService.refreshPreview(ofChat: chatId)
        let attention = attention(for: canonicalId, in: envelope, chatId: chatId)
        if attention.countsAsUnread {
            MessagePersistenceService.incrementUnread(ofChat: chatId)
        }
        Log.debug("Chat metadata updated chatId=\(chatId.prefix(8))…", category: "MessageRouter")
        PerformanceMetrics.shared.messageUIDisplayed(messageId: envelope.messageId)

        // ── Incoming flood check ────────────────────────────────────────────
        // By when the server queued it: a mailbox drained at launch is backlog, not a burst.
        let floodResult = IncomingFloodGuard.shared.check(
            senderId: peerId,
            queuedAt: envelope.serverOrderKey.flatMap(ServerMessageOrder.serverDate(ofKey:))
        )

        // ── Lockdown check ──────────────────────────────────────────────────
        let lockdownSuppressed = LockdownManager.shared.shouldSuppress(senderId: peerId)

        // Decide whether to show notification. No chat is muted: nothing sets the flag, and
        // `ChatRecord` leaves it out.
        let sender = try? LocalRepositories.contacts.contact(peerId)
        let senderName = (sender?.displayName.trimmingCharacters(in: .whitespacesAndNewlines))
                            .flatMap { $0.isEmpty ? nil : $0 }
                        ?? sender?.username
                        ?? "Unknown"
        let preview   = Chat.formatPreviewText(previewSource)

        switch floodResult {
        case .burstDetected(let count):
            // First burst event — post a single special system notification instead
            // of the regular message preview. Subsequent messages are silently dropped
            // from notifications until the user reviews.
            Log.info("Burst detected: \(count) msgs/30s from \(peerId.prefix(8))…", category: "FloodGuard")
            InAppNotificationService.shared.handleFloodAlert(
                chatId: chatId,
                senderName: senderName,
                messageCount: count
            )

        case .alreadySuppressed:
            // Silently save; no notification
            Log.debug("Suppressed notification from flooder \(peerId.prefix(8))…", category: "FloodGuard")

        case .normal:
            if !attention.notifies {
                Log.debug("Read on another device — no banner for \(canonicalId.prefix(8))…", category: "MessageRouter")
            } else if lockdownSuppressed {
                Log.debug("Lockdown: suppressed notification from new sender \(peerId.prefix(8))…", category: "LockdownManager")
            } else {
                InAppNotificationService.shared.handle(
                    chatId: chatId,
                    isMuted: false,
                    senderName: senderName,
                    preview: preview
                )
            }
        }

        return canonicalId
    }

    /// The reply a message's `QuotedMessage` names: the replied-to id and the strip it shows. One
    /// reading for every path that stores a received or synced message.
    static func replyContext(
        from quoted: Shared_Proto_Messaging_V1_QuotedMessage?
    ) -> (messageId: String, quote: String?)? {
        guard let quoted, !quoted.messageID.isEmpty else { return nil }
        return (
            quoted.messageID.lowercased(),
            ReplyPreviewPayload.receiving(
                textPreview: quoted.hasTextPreview ? quoted.textPreview : nil,
                mediaType: quoted.hasMediaType ? quoted.mediaType : nil
            )?.storedContent
        )
    }

    /// The row id of a received or synced message: the sender's own id from the KNST header, else
    /// the wire id without its per-device marker (`-fd-…`, `-ss-…`), so the row has the same id on
    /// every device of the account. One rule since 2026-10-20 — SENDER_SYNC had its own copy that
    /// knew only `-ss-` (TODO 181).
    static func incomingRowId(e2eMessageId: String?, wireMessageId: String) -> String {
        if let e2eMessageId, !e2eMessageId.isEmpty {
            return e2eMessageId.lowercased()
        }
        return (DeviceCopyWireId.baseId(of: wireMessageId) ?? wireMessageId).lowercased()
    }

    /// A message arrived again for a row we hold by the same author: take the server's position,
    /// and the body when the row was stored undecryptable — a body read late, not an edit. Then the
    /// chat's preview, if either changed.
    static func refreshExistingRow(_ existing: MessageRecord, serverOrderKey: String?, body: Data) throws {
        let store = LocalRepositories.messages
        var changed = false
        if let serverOrderKey {
            changed = try store.setOrderKey(existing.id, serverOrderKey)
        }
        if existing.body.isEmpty, !body.isEmpty,
           try store.setBody(existing.id, body: body, searchText: LocalMessagePayload.decode(body).plainText) {
            Log.debug("Updating decrypted content for message \(existing.id.prefix(8))…", category: "MessageRouter")
            changed = true
        }
        if changed {
            MessagePersistenceService.refreshPreview(ofChat: existing.chatId)
        }
    }
}
