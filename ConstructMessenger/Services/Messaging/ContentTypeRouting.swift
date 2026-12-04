//
//  ContentTypeRouting.swift
//  Construct Messenger
//
//  Single source of truth for mapping post-unseal `contentType` → routing kind.
//  Sealed sender masks the outer envelope type; after resolveSender the real
//  type lives only in SealedInner.contentType. All early-exit routing predicates
//  must agree with this mapping — see SEALED_CONTROL_CHANNEL_REMEDIATION.md.
//

import Foundation

/// Early-exit routing kind for control carriers. Derived from `contentType` after unseal
/// (or from an identified outer envelope at ingest). Never treat a free-form string as
/// authoritative on its own once a sealed delivery has been unsealed.
enum WireMessageKind: String, Codable, Equatable, CaseIterable {
    case direct = "DIRECT_MESSAGE"
    /// A control envelope read before any decryption: DECRYPTION_ERROR (28), and END_SESSION (21)
    /// from a build before 2026-09-27. Which one is the byte's to say (`ChatMessage.isDecryptionError`).
    case control = "CONTROL_MESSAGE"
    case senderSync = "SENDER_SYNC"
    case sessionResetInit = "SESSION_RESET_INIT"

    /// Liveness probe for a session that has been silent. Not a `WireMessageKind` case: it is
    /// never a routing *kind* — the receiver discards it — and it has no counterpart on the outer
    /// envelope any more, so there is nothing for `kind(for:)` to map. Named here because two
    /// files need the same byte and neither should spell it `13`.
    static let heartbeatContentType = Shared_Proto_Core_V1_ContentType.heartbeat.byte

    /// Canonical proto content-type byte for this kind (0 = regular / non-control).
    var canonicalContentType: UInt8 {
        let type: Shared_Proto_Core_V1_ContentType
        switch self {
        case .direct:            type = .unspecified
        case .control:           type = .decryptionError
        case .senderSync:        type = .senderSync
        case .sessionResetInit:  type = .sessionResetInit
        }
        return type.byte
    }
}

/// Everything a sealed envelope is allowed to declare in `SealedInner.content_type` — the whole set.
///
/// That field is server-visible: `SealedInner` is a plaintext proto the relay parses. So every type
/// that moved into KNST byte 5 must leave it at `.generic`, which maps to `UNSPECIFIED` = 0 — proto3
/// omits a zero enum, so the field is *absent* from the wire rather than present and vague.
///
/// This is a closed type rather than a `Shared_Proto_Core_V1_ContentType` argument because the
/// argument allowed two spellings of "generic" to coexist: call signals, receipts and session pings
/// passed `.unspecified`, message bodies and retries passed `.e2EeSignal`. Both route as `.direct`
/// on receipt (`kind(for:)` defaults there), so nothing ever failed — but on the wire one is absent
/// and the other present, and that difference told the server, on every sealed send, whether the
/// envelope was conversation or control. Found 2026-08-17 by asking why a value meaning "nothing"
/// had two forms.
enum SealedEnvelopeType: CaseIterable {
    /// Everything whose real type rides in KNST byte 5: message bodies, delivery receipts, call
    /// signals, heartbeat, session ping/ready.
    case generic
    /// 28 — "I could not read your message": sent because the ratchet failed, so it cannot be
    /// encrypted with it. Replaced END_SESSION (21) on 2026-09-27; nothing sends 21 any more.
    case decryptionError
    /// 24 — the instruction is "archive the session you hold", and reading it from inside the
    /// ciphertext would require establishing the new session, which *is* the archive.
    case sessionResetInit

    var proto: Shared_Proto_Core_V1_ContentType {
        switch self {
        case .generic:          return .unspecified
        case .decryptionError:  return .decryptionError
        case .sessionResetInit: return .sessionResetInit
        }
    }

    /// Narrow a wire content type to what a sealed envelope may declare.
    ///
    /// Anything but the two structural exceptions collapses to `.generic`, deliberately: a content
    /// type added later stays off the sealed wire by default, rather than appearing on it because
    /// nobody remembered this boundary existed.
    init(declaring contentType: Shared_Proto_Core_V1_ContentType) {
        switch contentType {
        case .decryptionError:  self = .decryptionError
        case .sessionResetInit: self = .sessionResetInit
        default:                self = .generic
        }
    }
}

/// What a client must do with the payload behind a KNST byte-5 value.
///
/// Raw values are the strings in `construct-protos/conformance/knst_content_types.json`, which is
/// the authority across implementations and which `ContentTypeConformanceTests` reads. Until
/// 2026-08-23 this classification existed only as literals scattered through `MessageRouter`'s
/// frame dispatch, and the TUI carried its own list built from a different question — the two had
/// already drifted on 13 and 23. Nothing failed, because the symptom of divergence here is a
/// payload that is a bubble on one client and nothing on the other, weeks later.
enum FrameDisposition: String, Equatable, CaseIterable {
    /// User content from the peer. Belongs in the transcript.
    case transcriptIncoming = "transcript_incoming"
    /// Our own message echoed from another device of this account — a *sent* bubble.
    case transcriptOwnDevice = "transcript_own_device"
    /// Must never reach the transcript. A bubble here is a user-visible defect;
    /// `__session_reset_notify__` spent four months being one.
    case silentControl = "silent_control"
    /// No current producer frames this. A peer sending one is ahead of us: do not guess.
    case notCarried = "not_carried"
}

/// The handler a framed control payload belongs to.
enum FramedSideChannel: String, Equatable {
    case callSignal = "call_signal"
    case deliveryReceipt = "delivery_receipt"
    /// 27 — the peer's contact card (`ContactCard`, the core's `contact_card`): the `intake_key` their account
    /// accepts, so our envelopes to them can carry an intake tag instead of buying a Privacy Pass
    /// token, and their account address. Framed, and it has to be: the key is a secret, so a
    /// relay that could read it could use it.
    case contactCard = "contact_card"
    /// 29 — the peer's profile (`SharedProfile`, the core's `profile_share`): its name and avatar, as a version.
    case profile = "profile"
    /// 30 — how far this account has read each chat (`ReadMarkers`), from one of our own devices.
    /// Never from a contact: see `ContentTypeRouting.isOwnDevicesOnly`.
    case readSync = "read_sync"
}

extension Shared_Proto_Core_V1_ContentType {
    /// The generated case for a wire byte; one this build does not know is `.UNRECOGNIZED`.
    init(byte: UInt8) {
        self = Self(rawValue: Int(byte)) ?? .UNRECOGNIZED(Int(byte))
    }

    /// The wire byte (KNST byte 5, `ChatMessage.contentType`).
    var byte: UInt8 { UInt8(clamping: rawValue) }
}

/// Named mapping used at the unseal boundary and by ingest parsers.
/// Phase-1 hotfix + Phase-2 sole classifier — do not duplicate these cases inline.
enum ContentTypeRouting {

    /// Classification of a KNST byte-5 value. One table, checked against the cross-client vectors.
    static func disposition(forFrameContentType contentType: UInt8) -> FrameDisposition {
        switch Shared_Proto_Core_V1_ContentType(byte: contentType) {
        case .e2EeSignal:  return .transcriptIncoming
        case .senderSync:  return .transcriptOwnDevice
        case .callSignal, .heartbeat, .deliveryReceipt, .sessionReset, .sessionResetInit,
             .sessionPing, .sessionReady, .contactCard, .decryptionError, .profile, .readSync:
                           return .silentControl
        default:           return .notCarried
        }
    }

    /// Which side-channel handler owns a framed payload, or nil when byte 5 names none.
    ///
    /// Extracted from `MessageRouter.handleControlFrame`'s switch so the mapping is an
    /// object a test can reach, per the rule about naming boundaries. The switch there now asks
    /// this rather than repeating `case 12` / `case 14`.
    static func framedSideChannel(for contentType: UInt8) -> FramedSideChannel? {
        switch Shared_Proto_Core_V1_ContentType(byte: contentType) {
        case .callSignal:      return .callSignal
        case .deliveryReceipt: return .deliveryReceipt
        case .contactCard:     return .contactCard
        case .profile:         return .profile
        case .readSync:        return .readSync
        default:               return nil
        }
    }

    /// Types that may travel only between this account's own devices — never to or from a
    /// contact (`own_devices_only` in the cross-client table). A frame of one of these that
    /// arrives from a contact is dropped: a contact could otherwise clear our unread counts.
    static func isOwnDevicesOnly(_ contentType: UInt8) -> Bool {
        switch Shared_Proto_Core_V1_ContentType(byte: contentType) {
        case .senderSync, .readSync: return true
        default:                     return false
        }
    }

    /// Derive routing kind from an authoritative `contentType` (post-unseal or identified outer).
    static func kind(for contentType: UInt8) -> WireMessageKind {
        switch Shared_Proto_Core_V1_ContentType(byte: contentType) {
        case .sessionReset, .decryptionError: return .control
        case .senderSync, .readSync:          return .senderSync
        case .sessionResetInit:               return .sessionResetInit
        default:                              return .direct
        }
    }

    static func kind(for contentType: Shared_Proto_Core_V1_ContentType) -> WireMessageKind {
        kind(for: UInt8(clamping: contentType.rawValue))
    }

    // Removed with `ChatMessage.messageType` on 2026-08-02:
    //   • `messageType(for:) -> String` (both overloads) — a String form of the kind is the same
    //     duplicate in another shape; for logging use `kind(for:).rawValue` at the call site so
    //     the derivation stays visible.
    //   • `kind(fromLegacyMessageType:)` — the only caller was a Codable compat read for rows
    //     persisted before `contentType` existed. The app has never shipped, so no such rows do.
    // The content type has exactly one representation now: the byte.

    /// Control / signal content types that must never fall through to
    /// "handleEvent produced no routing decision" as a silent INFO.
    /// Includes session-control ops plus late-routed signal types (call, receipt).
    static func isKnownControlContentType(_ contentType: UInt8) -> Bool {
        if SessionControlCodec.op(forContentType: Int(contentType)) != nil { return true }
        switch Shared_Proto_Core_V1_ContentType(byte: contentType) {
        case .callSignal, .deliveryReceipt, .senderSync, .contactCard, .decryptionError, .profile, .readSync:
            return true
        default:
            return false
        }
    }

    /// Content types that still ride on `SealedInner.content_type` under stealth.
    ///
    /// Narrowed on 2026-08-03 to the two that genuinely cannot be moved, both traced 2026-08-17:
    ///
    /// - **28 (DECRYPTION_ERROR)** is sent because the ratchet failed — encrypting it with the
    ///   ratchet would lose it in the one case it exists for. (21, END_SESSION, held this place
    ///   for the same reason until 2026-09-27, and is still recognised from older builds.)
    /// - **24 (SESSION_RESET_INIT)** does not announce "this is X3DH": the wire payload already
    ///   says that, since `ephemeralPublicKey` / `oneTimePreKeyId` / `kemCiphertext` are readable
    ///   before any decryption. It says *archive the session you currently hold* — and the
    ///   RESPONDER init path (`MessageRouter.handleFirstMessage`) runs only when no session
    ///   exists, so without it a peer's fresh X3DH meets the old ratchet, fails, and drives the
    ///   END_SESSION reset loop. That instruction cannot live inside the ciphertext, because
    ///   reading it means establishing the new session, which is the archive itself.
    ///
    /// Call signal (12), delivery receipt (14) and ping/ready (25/26) now carry their type in KNST
    /// byte 5, inside the ciphertext, so the server can no longer distinguish them.
    /// See decisions/sealed-content-type-inside-the-plaintext-frame.md.
    ///
    /// `1` (e2EeSignal) was listed here as the "regular body baseline" until 2026-08-17. It was not
    /// a baseline: it was one of two values a generic sealed send could carry, and the server could
    /// read the difference. The baseline is now the field's absence — see `SealedEnvelopeType`.
    static var sealedControlContentTypes: [UInt8] {
        [
            28, // decryptionError
            24, // sessionResetInit
        ]
    }
}
