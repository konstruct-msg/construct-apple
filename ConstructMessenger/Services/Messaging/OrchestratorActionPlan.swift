//
//  OrchestratorActionPlan.swift
//  ConstructMessenger
//
//  What the core's answer says became of one incoming message.
//
//  `handleOrchestratorEvent` returns a SET of instructions, not a single verdict, and its size
//  varies with the message. Reading it by position or length is a bug waiting for the first message
//  that carries two — which is what happened on 2026-08-01, and the peer's next message diverged
//  the ratchet. The answer may also carry earlier messages (one whose write had to wait for the
//  store), so it is read by message id, never from the first action that looks like a verdict.
//
//  Extracted so that reading is a named, testable operation rather than an inline scan.
//

import Foundation

enum OrchestratorActionPlan {

    /// The core's `DECRYPT_FAILED` code (`orchestrator.rs`), attached to every refused decrypt.
    static let decryptFailedCode = "decrypt_failed"
    /// The core's queue for the device is full: the message was not taken.
    static let queueFullCode = "QUEUE_FULL"

    /// What `actions` say of the message `id` from `device`. Independent of the platform chores
    /// (`scheduleTimer`, `saveToSecureStore`, …) that ride alongside: those are executed, not
    /// classified.
    ///
    /// A queue names the device, not the message; `decrypt_failed` names neither, and comes with no
    /// other action when the message is unsealed and names no writer to answer.
    static func routingVerdict(on id: String, from device: String, in actions: [CfeAction]) -> IncomingRoutingVerdict {
        for action in actions {
            switch action {
            case .messageDecrypted(_, id, _, _), .callSignalDecrypted(_, id, _, _),
                 .controlFrameDecrypted(_, id, _, _, _), .unsupportedMessage(_, id, _, _, _):
                return .opened
            case .sendDecryptionError(_, id, _, _):
                return .unreadable
            case .duplicateDropped(id, let recorded):
                return .duplicate(recorded: recorded)
            case .malformedDropped(id):
                return .malformed
            default:
                continue
            }
        }
        for action in actions {
            switch action {
            case .openReceiving(device):
                return .openReceiving
            case .messageQueuedPendingInit(device, _), .notifyError(queueFullCode, _):
                return .waiting
            case .notifyError(decryptFailedCode, _):
                return .unreadable
            default:
                continue
            }
        }
        return .none
    }
}

/// What the core said of one message.
enum IncomingRoutingVerdict: Equatable {
    /// It opened. The core keeps it until what it asks for is written.
    case opened
    /// Nothing held reads it and it carries no handshake header. The core built a DECRYPTION_ERROR
    /// to its writer when it could (a sealed message) and recorded the message; the writer resends
    /// it on the state it opens next. Replaced `sendEndSession` / `endSessionSuppressed` on
    /// 2026-09-27 (`decisions/sessions-renew-by-sending.md`).
    case unreadable
    /// It waits for a session with its device and can open one — no bundle is fetched.
    case openReceiving
    /// It waits behind an open already under way, or a full queue did not take it.
    case waiting
    /// Already handled; or, with `recorded` false, its key is spent and nothing says what for.
    case duplicate(recorded: Bool)
    /// Its payload does not parse — garbage, or a suite this build no longer reads — so it can
    /// never open.
    case malformed
    case none
}
