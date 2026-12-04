//
//  InviteGenerator.swift
//  Construct Messenger
//
//  Created by Copilot on 29.01.2026.
//

import Foundation

/// Generator for cryptographically secure one-time invite links
///
/// Usage:
/// ```swift
/// let generator = InviteGenerator()
/// let invite = try generator.generate(
///     userId: "user-uuid",
///     serverFQDN: "konstruct.cc"
/// )
/// ```
class InviteGenerator {
    
    // MARK: - Configuration
    
    /// Default server FQDN
    /// Can be overridden per invite
    private let defaultServer: String

    /// This account's address, read at mint time. Injected so a test can mint without a Keychain.
    private let accountAddress: () -> Data?

    init(
        defaultServer: String = "konstruct.cc",
        accountAddress: @escaping () -> Data? = AccountAddress.own
    ) {
        self.defaultServer = defaultServer
        self.accountAddress = accountAddress
    }
    
    // MARK: - Generation
    
    /// A new signed invite (v5). The core drafts it (`inviteDraft`: a fresh jti, the normalised
    /// server, the trimmed username, every field checked), this device's key signs the core's
    /// canonical string, and the core checks that signature before it is handed out
    /// (`inviteSigned`).
    ///
    /// Refuses without an address (`noAccountAddress`): an invite that named none would leave the
    /// redeemer writing to a server-assigned id, and one that named a wrong one would lose every
    /// message sent to it. The UI gates on `RecoveryGate` before it gets here.
    ///
    /// - Parameters:
    ///   - username: Optional plaintext @alias in the signed payload, so the new contact sees who
    ///     it added. Carried by the QR and the `konstruct://` link; an HTTPS link drops it
    ///     (`generateDeepLink`).
    ///   - ttlSeconds: how long this invite should stay redeemable. Pass the artifact's own
    ///     life — a QR is scanned in seconds, a link waits in an inbox for hours.
    func generate(
        userId: String,
        deviceId: String,
        username: String? = nil,
        serverFQDN: String? = nil,
        ttlSeconds: UInt32
    ) throws -> Invite {
        guard let addr = accountAddress() else {
            throw InviteGenerationError.noAccountAddress
        }
        let draft: Invite
        do {
            draft = try inviteDraft(
                userId: userId, deviceId: deviceId, server: serverFQDN ?? defaultServer,
                username: username, ttl: ttlSeconds, addr: addr,
                nowS: Int64(Date().timeIntervalSince1970)
            )
        } catch {
            throw InviteGenerationError.refused(error)
        }
        let (signature, verifyingKey) = try signWithDeviceKey(Data(try inviteCanonical(invite: draft).utf8))
        let signed: Invite
        do {
            // Against the verifying key we publish, which is what a recipient checks it with.
            signed = try inviteSigned(draft: draft, signature: signature, verifyingKey: verifyingKey)
        } catch {
            Log.error("Invite self-verify failed (signing key mismatch)", category: "InviteGenerator")
            throw InviteGenerationError.signingFailed
        }
        let liveFor = (inviteExpiresAt(invite: signed) - signed.ts) / 60
        Log.info("Generated invite: jti=\(signed.jti.prefix(8))..., expires in \(liveFor) min", category: "InviteGenerator")
        return signed
    }
    
    // MARK: - QR Code & Link Generation

    /// A minted invite together with the artifact carrying it.
    ///
    /// The `jti` leaves the generator alongside the artifact on purpose. These methods used
    /// to return the URL or the payload alone, discarding the identifier of the capability
    /// they had just signed — and a `jti` the issuing device does not keep is a capability
    /// nobody can revoke, because the server holds no record of an invite until someone
    /// redeems it. `InviteJournal` is the intended keeper.
    struct MintedInvite<Artifact> {
        let jti: String
        let issuedAt: Date
        /// The stated life. Travels with the jti for the same reason the jti travels at all:
        /// the journal has to know when what it recorded stops working, and asking the global
        /// constant would be wrong the moment two artifacts differ.
        let ttl: UInt32
        let artifact: Artifact
    }

    /// Generate compact binary payload for QR **byte mode** (no base64).
    ///
    /// Smaller than legacy base64(JSON) deep links; pair with `QRCodeGenerator.generate(from:)`.
    /// A QR gets `InviteConfig.qrTTLSeconds`, not the link's twelve hours: it is scanned
    /// within seconds of appearing and never waits in an inbox.
    func generateQRBinary(
        userId: String,
        deviceId: String,
        username: String? = nil,
        server: String? = nil,
        ttlSeconds: UInt32 = inviteQrTtlSeconds()
    ) throws -> MintedInvite<Data> {
        let invite = try generate(
            userId: userId,
            deviceId: deviceId,
            username: username,
            serverFQDN: server,
            ttlSeconds: ttlSeconds
        )
        return MintedInvite(
            jti: invite.jti,
            issuedAt: Date(timeIntervalSince1970: TimeInterval(invite.ts)),
            ttl: invite.ttl,
            artifact: try inviteEncode(invite: invite)
        )
    }

    /// Generate text-safe payload for clipboard / base64-like QR fallbacks.
    /// base64url over compact binary (not JSON).
    func generateQRPayload(
        userId: String,
        deviceId: String,
        username: String? = nil,
        server: String? = nil,
        ttlSeconds: UInt32 = inviteQrTtlSeconds()
    ) throws -> MintedInvite<String> {
        let binary = try generateQRBinary(
            userId: userId,
            deviceId: deviceId,
            username: username,
            server: server,
            ttlSeconds: ttlSeconds
        )
        return MintedInvite(
            jti: binary.jti,
            issuedAt: binary.issuedAt,
            ttl: binary.ttl,
            artifact: InviteBinaryCodec.base64URLEncode(binary.artifact)
        )
    }

    /// Generate deep link URL for sharing
    ///
    /// Format: `konstruct://add?invite=<base64url>`
    /// Also supports: `https://konstruct.cc/add?invite=<base64url>`
    ///
    /// The invite query value is base64url(compact binary) — URLs are a text boundary.
    ///
    /// A link keeps the full `InviteConfig.ttlSeconds`. It is the artifact that travels
    /// through another messenger and waits in an inbox, which is the reason that number is
    /// twelve hours in the first place.
    /// The username a link may carry. An HTTPS link travels through other messengers: their link
    /// previews and scanners fetch it and keep it in their logs. Without the username it names an
    /// opaque account id; with it, anyone holding those logs could tie the invite to the name the
    /// person goes by. A `konstruct://` link and the QR carry it, so the new contact sees who it
    /// added. Decided with the owner 2026-10-02 (construct-docs TODO 95). The rule lives here, not
    /// at each caller.
    static func linkUsername(_ username: String?, useHTTPS: Bool) -> String? {
        useHTTPS ? nil : username
    }

    func generateDeepLink(
        userId: String,
        deviceId: String,
        username: String? = nil,
        server: String? = nil,
        useHTTPS: Bool = false,
        ttlSeconds: UInt32 = inviteLinkTtlSeconds()
    ) throws -> MintedInvite<String> {
        let invite = try generate(
            userId: userId,
            deviceId: deviceId,
            username: Self.linkUsername(username, useHTTPS: useHTTPS),
            serverFQDN: server,
            ttlSeconds: ttlSeconds
        )
        // `inviteLink` names the invite's own (normalised) server.
        let url = useHTTPS
            ? try inviteLink(invite: invite)
            : "konstruct://add?invite=\(try inviteText(invite: invite))"
        return MintedInvite(
            jti: invite.jti,
            issuedAt: Date(timeIntervalSince1970: TimeInterval(invite.ts)),
            ttl: invite.ttl,
            artifact: url
        )
    }
    
    // MARK: - Helper Methods
    
    /// The core's Ed25519 signature over `data` and the verifying key it checks against. The
    /// signing key stays in the core.
    private func signWithDeviceKey(_ data: Data) throws -> (signature: Data, verifyingKey: Data) {
        let crypto = CryptoManager.shared
        crypto.coreLock.lock()
        defer { crypto.coreLock.unlock() }
        guard let core = crypto.orchestratorCore else {
            throw InviteGenerationError.missingIdentityKey
        }
        return (try core.signWithDeviceKey(message: data), try core.getRegistrationBundleFields().verifyingKey)
    }

    // MARK: - Private Keys JSON Structure
    
}

// MARK: - Errors

enum InviteGenerationError: LocalizedError {
    /// The core refused a field (an account id that is not a UUID, a device id that is not 32
    /// hex, a server without a dot…).
    case refused(Error)
    case missingIdentityKey
    case signingFailed
    case noAccountAddress

    var errorDescription: String? {
        switch self {
        case .refused(let error):
            return "Invite not made: \(error)"
        case .missingIdentityKey:
            return "Identity key not available. User may not be logged in."
        case .signingFailed:
            return "Failed to sign invite data"
        case .noAccountAddress:
            return "This device does not know the account's address — confirm the recovery phrase"
        }
    }
}
