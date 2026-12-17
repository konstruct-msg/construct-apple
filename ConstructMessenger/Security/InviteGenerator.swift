//
//  InviteGenerator.swift
//  Construct Messenger
//
//  Created by Copilot on 29.01.2026.
//

import Foundation

/// Mints this device's one-time invites and writes each as what carries it. The core makes and signs
/// the invite (`mintInvite`): how long it lives and whether it names the username follow from what it
/// is for — a QR lives five minutes and carries the name, a link twelve hours and does not.
final class InviteGenerator {

    /// This account's address, read at mint time. Injected so a test can mint without a Keychain.
    private let accountAddress: () -> Data?

    init(accountAddress: @escaping () -> Data? = AccountAddress.own) {
        self.accountAddress = accountAddress
    }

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

    /// The payload of an invite QR. `username` is shown to the person who scans it.
    func generateQRBinary(userId: String, username: String?, server: String) throws -> MintedInvite<Data> {
        let invite = try mint(userId: userId, server: server, purpose: .qr(username: username))
        return minted(invite, as: try inviteEncode(invite: invite))
    }

    /// An `https://<server>/add?invite=…` link, to send through another messenger.
    func generateLink(userId: String, server: String) throws -> MintedInvite<String> {
        let invite = try mint(userId: userId, server: server, purpose: .link)
        return minted(invite, as: try inviteLink(invite: invite))
    }

    /// Refuses without an address (`noAccountAddress`): an invite that named none would leave the
    /// redeemer writing to a server-assigned id, and one that named a wrong one would lose every
    /// message sent to it. The UI gates on `RecoveryGate` before it gets here.
    private func mint(userId: String, server: String, purpose: InviteUse) throws -> Invite {
        guard let addr = accountAddress() else {
            throw InviteGenerationError.noAccountAddress
        }
        let crypto = CryptoManager.shared
        crypto.coreLock.lock()
        defer { crypto.coreLock.unlock() }
        guard let core = crypto.orchestratorCore else {
            throw InviteGenerationError.missingIdentityKey
        }
        do {
            let invite = try core.mintInvite(
                userId: userId, server: server, addr: addr, purpose: purpose,
                nowS: Int64(Date().timeIntervalSince1970)
            )
            Log.info("Generated invite: jti=\(invite.jti.prefix(8))..., expires in \(invite.ttl / 60) min", category: "InviteGenerator")
            return invite
        } catch {
            throw InviteGenerationError.refused(error)
        }
    }

    private func minted<Artifact>(_ invite: Invite, as artifact: Artifact) -> MintedInvite<Artifact> {
        MintedInvite(
            jti: invite.jti, issuedAt: Date(timeIntervalSince1970: TimeInterval(invite.ts)),
            ttl: invite.ttl, artifact: artifact
        )
    }
}

// MARK: - Errors

enum InviteGenerationError: LocalizedError {
    /// The core did not make it: a field that cannot be (an account id that is not a UUID, a server
    /// without a dot…), or this device could not sign (`InviteError.SigningFailed`).
    case refused(Error)
    case missingIdentityKey
    case noAccountAddress

    var errorDescription: String? {
        switch self {
        case .refused(let error):
            return "Invite not made: \(error)"
        case .missingIdentityKey:
            return "Identity key not available. User may not be logged in."
        case .noAccountAddress:
            return "This device does not know the account's address — confirm the recovery phrase"
        }
    }
}
