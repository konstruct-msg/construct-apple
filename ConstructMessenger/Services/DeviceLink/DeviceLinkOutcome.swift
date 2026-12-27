//
//  DeviceLinkOutcome.swift
//  Construct Messenger
//
//  Unified completion payload for all device-link flows.
//

import Foundation

/// Result of a completed device-link handshake (Flow A or Flow B).
struct DeviceLinkOutcome: Sendable, Equatable {
    enum Role: Sendable, Equatable {
        /// This device received JWTs (Flow A phone scan, Flow B desktop poll).
        case linkedNewDevice
        /// An already-authenticated device approved another's join request (Flow B phone).
        case approvedJoinRequest
    }

    let role: Role
    let userId: String
    let deviceId: String
    /// Flow B: pending device id encoded in the join-request QR (history-sync PIN input).
    let pendingDeviceId: String?
}

/// Whether a device that has just been linked still waits for the history (`AppRoot`). The device
/// that sends it keeps its screens and its own state.
enum DeviceLinkPhase: Equatable {
    case idle
    case receivingHistory
}

// Linking and the history offer with it are in every build since 2026-11-03 (owner). Two
// compile-time policies (`DeviceLinkOfferPolicy`, `DeviceLinkHistorySyncPolicy`) closed both in
// Release until then — see `decisions/device-link-ships-in-release.md` in the vault.

/// Cursor policy for account-only links when history transfer is intentionally skipped.
enum DeviceLinkStreamCursorPolicy {
    @MainActor
    static func applyAccountOnlyCheckpoint(accessToken: String) {
        guard let cursor = deviceLinkStartCursor(accessToken: accessToken) else {
            Log.error(
                "Account-only device link could not derive stream checkpoint from token iat; next stream may request full backlog",
                category: "DeviceLink"
            )
            return
        }

        StreamCursorStore.save(cursor)
        StreamCursorTracker.shared.reset()
        Log.info("Account-only device link checkpointed stream cursor=\(cursor)", category: "DeviceLink")
    }
}
