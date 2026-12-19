import Foundation

/// Executes `CfeAction` results returned by the Rust orchestrator.
///
/// **Design principle**: the orchestrator decides *what* should happen; this
/// component executes *how* it happens on the platform side (Keychain, gRPC,
/// timers, storage, notifications).
///
/// **The one executor.** Every answer the core gives has to reach `execute`, whatever event it
/// answers: a message, the open it waited for, an alarm, a reconnect, a launch. An event whose
/// result is dropped with `_ = try?` is a producer with no consumer — that is how the
/// `open_confirm:` alarm went unarmed from 2026-09-23 to 2026-09-27 — and one answered by a path of
/// its own is how 27 of 28 messages that had waited for a session were read by nobody (todo 324).
/// An opened message is handed to `MessageRouter.handleOpened` from here, so one that comes late
/// or with another event is written exactly as one read at once.
///
/// What an answer says of the message or the send that asked is read by whoever asked
/// (`OrchestratorActionPlan`, `OutboundSessionService.encryptOutgoing`).
///
/// **Exhaustiveness**: the `switch` has **no `default:` case**. When Rust adds
/// a new `CfeAction`, UniFFI bindings regenerate and this file will fail to
/// compile until the new case is handled explicitly. This is intentional — we
/// want compile-time lockstep, not silent runtime `fatalError`.
@MainActor
final class SessionActionExecutor {
    static let shared = SessionActionExecutor()
    private init() {}

    /// Carries out an opened message: its row, its receipt, its call. Supplied by `MessageRouter`.
    var onOpened: ((CfeAction) -> Void)?

    /// Runs `.openSession`: open a new session with this **device** as INITIATOR over the one held.
    ///
    /// Supplied by `SessionCoordinator`, the only place that can read the device id back to the
    /// account a bundle is fetched for. Nothing is announced: the handshake header rides on the
    /// next message to the device (`decisions/sessions-renew-by-sending.md`).
    var onOpenSession: ((String) -> Void)?

    /// Runs `.sessionRetired`: the peer could not read our current state with this **device**, the
    /// core retired it, and the next send opens a new one — without a one-time prekey when the
    /// flag says so. Supplied by `SessionCoordinator`, which owns how the next open is made.
    var onSessionRetired: ((_ device: String, _ withoutOneTimePrekey: Bool) -> Void)?

    /// Runs `.resendMessage`: send the named message to this **device** again. Supplied by
    /// `SessionCoordinator`, which owns the outgoing messages and their resend path.
    var onResendMessage: ((_ device: String, _ messageId: String) -> Void)?

    /// Carry out what the core answered, in order.
    func execute(_ actions: [CfeAction]) {
        for action in actions {
            executeOne(action)
            // The core is done with this message, so the stream may resume past it. One read at
            // once is reported by its own pass as well; one that had waited is released only here.
            if let messageId = Self.settledMessageId(action) {
                StreamCursorTracker.shared.resolve(messageId: messageId)
            }
        }
    }

    /// The message an action says the core needs no more of from the server: it keeps it until it is
    /// handled, or it can never open.
    static func settledMessageId(_ action: CfeAction) -> String? {
        switch action {
        case .messageDecrypted(_, let id, _, _), .callSignalDecrypted(_, let id, _, _),
             .controlFrameDecrypted(_, let id, _, _, _), .unsupportedMessage(_, let id, _, _, _),
             .sendDecryptionError(_, let id, _, _), .duplicateDropped(let id, _), .malformedDropped(let id):
            return id
        default:
            return nil
        }
    }

    // MARK: - Single action dispatch

    private func executeOne(_ action: CfeAction) {
        switch action {
        // ── What a message said ───────────────────────────────────
        case .messageDecrypted, .callSignalDecrypted, .controlFrameDecrypted, .unsupportedMessage:
            guard let onOpened else {
                // The core keeps it (all but a call signal) and hands it out on the next launch.
                Log.error("An opened message with no router to carry it out — left to the next launch", category: "SessionActionExecutor")
                return
            }
            onOpened(action)

        // ── Read by whoever asked ─────────────────────────────────
        case .sendEncryptedMessage, .openReceiving:
            break
        case .markMessageDelivered, .notifySessionCreated:
            break

        // ── What could not be read ────────────────────────────────
        case .duplicateDropped(let messageId, let recorded):
            // A key spent with nothing saying what for is the sign of a message lost between the
            // two (todo 428), or of one payload under two envelope ids. The log line is the counter
            // a release build keeps. The core has marked it, so the next copy is an ordinary one.
            if !recorded {
                Log.error(
                    "DUPLICATE_WITHOUT_MARK \(messageId.prefix(8))… — its key is spent and nothing records it handled: possibly lost, no receipt",
                    category: "MessageRouter"
                )
                PerformanceMetrics.shared.record(.duplicateWithoutMark, label: String(messageId.prefix(8)))
            }
        case .malformedDropped(let messageId):
            Log.info("Malformed payload named by the core — \(messageId.prefix(8))…, recorded and dropped", category: "MessageRouter")

        // ── Storage (currently in OutboundSessionService) ─────────
        case .saveToSecureStore:
            OutboundSessionService.shared.executeStorageActions([action])

        // ── Timers ────────────────────────────────────────────────
        case .scheduleTimer(let timerId, let delayMs):
            OutboundSessionService.shared.scheduleRustTimer(timerId: timerId, delayMs: delayMs)

        // ── Decryption errors (decisions/sessions-renew-by-sending.md, variant B) ──
        case .sendDecryptionError(let contactId, let messageId, let payload, let enveloped):
            // We could not read `messageId`; the core built the error and sealed it to the writer.
            // Sent from here because it is the answer to a routed message *and* to a failed open,
            // and both answers pass through this executor. The message itself is recorded by the
            // router (or was given up by the open); nothing here decides anything.
            Task {
                do {
                    _ = try await MessagingServiceClient.shared.sendDecryptionError(
                        toDevice: contactId,
                        payload: payload,
                        enveloped: enveloped
                    )
                    Log.info(
                        "SESSION_STATE[decryption_error_sent]: \(contactId.prefix(8))… could not be read (\(messageId.prefix(8))…)",
                        category: "SessionInit"
                    )
                } catch {
                    Log.error(
                        "DECRYPTION_ERROR to \(contactId.prefix(8))… not sent: \(error.localizedDescription)",
                        category: "SessionInit"
                    )
                }
            }

        case .sessionRetired(let contactId, let withoutOneTimePrekey):
            guard let onSessionRetired else {
                Log.error("SessionRetired for \(contactId.prefix(8))… with no consumer wired", category: "SessionActionExecutor")
                return
            }
            onSessionRetired(contactId, withoutOneTimePrekey)

        case .resendMessage(let contactId, let messageId):
            guard let onResendMessage else {
                Log.error("ResendMessage \(messageId.prefix(8))… with no consumer wired — it is not resent", category: "SessionActionExecutor")
                return
            }
            onResendMessage(contactId, messageId)

        case .openSession(let contactId):
            // The core asked for the open (the PQXDH v2 upgrade sweep). Nothing here decides
            // *whether* — a guard at this point would be a second decider.
            guard let onOpenSession else {
                Log.error(
                    "OpenSession for \(contactId.prefix(8))… with no consumer wired — the re-init is lost",
                    category: "SessionActionExecutor"
                )
                return
            }
            onOpenSession(contactId)

        case .sessionOpenedAtRisk(let contactId):
            // The core opened from a bundle past the signed-prekey age limit (core 0.77.0: the
            // at-risk decision is the core's, `plan_stale_spk`). The flag is what the at-risk
            // banner and the foreground upgrade sweep read, as for a degraded init.
            KeychainManager.shared.saveSessionAtRiskFlag(forDevice: contactId)
            Log.info("SESSION_STATE[opened_at_risk]: \(contactId.prefix(8))… opened from a stale signed prekey", category: "SessionActionExecutor")

        case .openInFlight(let contactId), .sessionHeld(let contactId):
            // Answers to `SessionNeeded`, which this app does not send yet: a first send still
            // calls `init_session` (the Android twin moved in todo 305; iOS is its own task). One
            // arriving here answers an event nobody sent, so it says so.
            let name = if case .openInFlight = action { "openInFlight" } else { "sessionHeld" }
            Log.error("\(name) for \(contactId.prefix(8))… reached the executor — this app sends no SessionNeeded", category: "SessionActionExecutor")

        case .messageQueuedPendingInit(let contactId, let queuedCount):
            // Held inside the core behind an in-flight init and drained on SessionInitCompleted.
            // Nothing is lost — which is the point of it having a name.
            Log.info(
                "Message queued in core behind session init for \(contactId.prefix(8))… (\(queuedCount) waiting)",
                category: "SessionActionExecutor"
            )

        // ── Between the core and its store ────────────────────────
        case .checkAckInDb, .persistAck, .pruneAckStore:
            // Never handed out since `keepOpenedIn`; here only if the core was given no store, and
            // then the message behind a `checkAckInDb` does not route.
            Log.fault("\(action) — the core was given no store to keep messages in", category: "SessionActionExecutor")

        // ── Informational ─────────────────────────────────────────
        case .notifyNewMessage:
            break

        // ── Error reporting ───────────────────────────────────────
        case .notifyError(let code, let msg) where code == OrchestratorActionPlan.decryptFailedCode:
            // The cause of a refusal the core is already answering with a DECRYPTION_ERROR —
            // a message from a deleted chat or a reset state lands here every time, and the
            // writer opens a new state. Logged at ERROR it read as a fault on every such delivery.
            Log.info("Unreadable message, answered [\(code)]: \(msg)", category: "SessionActionExecutor")
        case .notifyError(let code, let msg):
            Log.error("Rust orchestrator error [\(code)]: \(msg)", category: "SessionActionExecutor")
        }
    }
}
