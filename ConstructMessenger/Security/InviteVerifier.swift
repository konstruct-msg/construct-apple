//
//  InviteVerifier.swift
//  Construct Messenger
//
//  Created by Copilot on 29.01.2026.
//  2026-07-23: verify() is the redeem trust root; deviceId pin against identity key (F3 / thread 5.1).
//

import Foundation

/// Result of a successful local invite verification.
struct VerifiedInvite: Equatable {
    let invite: Invite
    /// Inviter identity public key from the key bundle (TOFU pin material).
    let identityPublic: Data
    let verifyingKey: Data
}

/// Reads and verifies a contact invite. The format and every check — its life, that the device
/// the server names for the inviter is the one that signed, the signature over the address — are
/// the core's (`inviteParse`, `inviteVerify`, construct-core 0.88); this fetches the inviter's keys
/// and keeps a per-process replay guard.
class InviteVerifier: @unchecked Sendable {  // `usedJtis` behind `jtiLock`

    // MARK: - JTI deduplication
    private var usedJtis: Set<String> = []
    private let jtiLock = NSLock()

    // MARK: - Decoding

    /// An invite as text: a link (`konstruct://add?invite=…`, `https://<host>/add?invite=…`,
    /// `…/add/<code>`) or the code alone.
    func decode(_ text: String) throws -> Invite {
        do {
            let invite = try inviteParse(text: text)
            Log.debug("Decoded invite: jti=\(invite.jti.prefix(8))..., from=\(invite.uuid.prefix(8))...", category: "InviteVerifier")
            return invite
        } catch {
            Log.error("Failed to decode invite payload: \(error)", category: "InviteVerifier")
            throw InviteVerificationError.invalidEncoding
        }
    }

    /// An invite from raw QR byte-mode payload (compact binary).
    func decodeBinary(_ data: Data) throws -> Invite {
        do {
            return try inviteDecode(data: data)
        } catch {
            Log.error("Failed to decode invite binary: \(error)", category: "InviteVerifier")
            throw InviteVerificationError.invalidEncoding
        }
    }

    func decodeFromURL(_ url: URL) throws -> Invite {
        try decode(url.absoluteString)
    }

    // MARK: - Verification

    /// The redeem-path trust root. Server `AcceptInvite` is not the signature authority — only
    /// the jti burn and the rate limit.
    @discardableResult
    func verify(_ invite: Invite, now: Date = Date()) async throws -> VerifiedInvite {
        if invite.server != ServerConfig.inviteHost {
            Log.info(
                "Invite server differs from configured host: invite=\(invite.server), expected=\(ServerConfig.inviteHost)",
                category: "InviteVerifier"
            )
        }
        let nowS = Int64(now.timeIntervalSince1970)
        // Before the bundle fetch: an expired invite costs no network round-trip.
        do {
            try inviteCheckTime(invite: invite, nowS: nowS)
        } catch {
            throw Self.verificationError(error, jti: invite.jti)
        }

        guard !jtiLock.withLock({ usedJtis.contains(invite.jti) }) else {
            Log.info("Invite JTI already used: \(invite.jti.prefix(8))...", category: "InviteVerifier")
            throw InviteVerificationError.alreadyUsed
        }

        let bundle = try await fetchPublicKey(userId: invite.uuid, deviceId: invite.deviceId)
        guard !bundle.verifyingKey.isEmpty, !bundle.identityPublic.isEmpty else {
            Log.error("Empty key in the inviter's bundle", category: "InviteVerifier")
            throw InviteVerificationError.invalidVerifyingKey
        }
        do {
            try inviteVerify(invite: invite, verifyingKey: bundle.verifyingKey,
                             identityPublic: bundle.identityPublic, nowS: nowS)
        } catch {
            throw Self.verificationError(error, jti: invite.jti)
        }

        _ = jtiLock.withLock { self.usedJtis.insert(invite.jti) }
        Log.info("Invite signature valid: jti=\(invite.jti.prefix(8))...", category: "InviteVerifier")
        return VerifiedInvite(invite: invite, identityPublic: bundle.identityPublic, verifyingKey: bundle.verifyingKey)
    }

    /// The core's refusal as this file's error, which the link parser turns into words.
    static func verificationError(_ error: Error, jti: String) -> InviteVerificationError {
        let refused = error as? InviteError
        Log.info("Invite refused (\(refused.map { "\($0)" } ?? "\(error)")): jti=\(jti.prefix(8))...", category: "InviteVerifier")
        switch refused {
        case .Expired?: return .expired
        case .DeviceMismatch?: return .deviceIdMismatch
        case .BadSignature?: return .invalidSignature
        // `SigningFailed` is said of an invite being made, never of one being checked.
        case .NewerVersion?, .Malformed?, .SigningFailed?, nil: return .invalidEncoding
        }
    }

    // MARK: - Helper Methods

    private func fetchPublicKey(userId: String, deviceId: String) async throws -> PublicKeyBundleData {
        do {
            // Prefer the invite's device so verifying key matches the signer.
            // Verifying key only — invite verification must never burn the inviter's OTPKs
            // (an invite link opened repeatedly would otherwise drain their pool).
            let bundle = try await KeyServiceClient.shared.getPreKeyBundle(
                userId: userId,
                deviceId: deviceId,
                consumeOneTimePrekey: false
            )
            Log.debug(
                "Fetched key bundle for \(userId.prefix(8))… device=\(deviceId.prefix(8))",
                category: "InviteVerifier"
            )
            return bundle
        } catch {
            Log.error("Failed to fetch key bundle for \(userId): \(error)", category: "InviteVerifier")
            throw InviteVerificationError.publicKeyFetchFailed(error)
        }
    }
}

// MARK: - Errors

enum InviteVerificationError: LocalizedError {
    case invalidEncoding
    case invalidSignature
    case invalidVerifyingKey
    case deviceIdMismatch
    case expired
    case publicKeyFetchFailed(Error)
    case alreadyUsed

    var errorDescription: String? {
        switch self {
        case .invalidEncoding:
            return "Invalid invite encoding (expected compact binary / base64url)"
        case .invalidSignature:
            return "Invalid or tampered signature"
        case .invalidVerifyingKey:
            return "Invalid verifying key format"
        case .deviceIdMismatch:
            return "Invite device does not match identity key"
        case .expired:
            return "Invite has expired"
        case .publicKeyFetchFailed(let error):
            return "Failed to fetch public key: \(error.localizedDescription)"
        case .alreadyUsed:
            return "Invite already used (JTI conflict)"
        }
    }
}
