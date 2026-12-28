//
//  AccountAddress.swift
//  Construct Messenger
//
//  An account's address: its Ed25519 recovery public key. The server resolves it to the account
//  (`route_id = SHA-256(0x0001 || key)`), so a message can name its recipient by a key the
//  recipient chose instead of an id the server assigned.
//
//  Where each copy comes from, and why none comes from the server:
//  - our own: derived from the recovery phrase on this device — at setup, at recovery, or when the
//    phrase is entered to confirm it — or handed over with the account's key by a device of ours
//    that the core believes (`AccountKeyService`). A key the server handed us could name another account, and
//    every contact we invite would then write to it and lose the message without a word (an
//    unknown address is accepted and dropped by design).
//  - a peer's: from their signed invite (`Invite.addr`), verified against their device.
//
//  decisions/invite-carries-the-account-address.md
//

import CoreData
import Foundation

enum AccountAddress {

    /// An Ed25519 public key.
    static let length = 32

    // MARK: - Our own

    /// This account's address as this device knows it, or nil when the device has never seen
    /// the recovery phrase and no other device of ours has handed it over — or an account that set
    /// up recovery before the address existed. Nil means the device cannot mint or redeem invites until the phrase is
    /// entered (`RecoveryGate`).
    static func own() -> Data? {
        guard let key = KeychainManager.shared.loadOwnAccountAddress(), key.count == length else {
            return nil
        }
        return key
    }

    /// Our address, only when the server agrees it is this account's. A device can hold the
    /// address of an account it used to be: a Keychain item outlives a sign-out that was not a
    /// wipe. Handed to contacts in a card, that key is pinned there and every later message to
    /// us is addressed to the old account, accepted by the server and delivered to its mailbox
    /// (2026-10-03: a Mac that had been its own account before it joined another one).
    /// A foreign key is deleted here; an unreachable server or an unconfirmed one sends nothing,
    /// and the contact keeps writing to our account id, which is never wrong.
    static func confirmedOwn() async -> Data? {
        guard let stored = own() else { return nil }
        let fingerprint: String?
        do {
            fingerprint = try await AuthServiceClient.shared.getRecoveryStatus().fingerprint
        } catch {
            Log.info("Own address not confirmed (\(error.localizedDescription)) — left out", category: "ContactLink")
            return nil
        }
        switch accountAddressOwnVerdict(stored: stored, serverFingerprint: fingerprint) {
        case .confirmed:
            return stored
        case .foreign:
            Log.error("ADDRESS: the stored own address is not this account's — deleted", category: "ContactLink")
            KeychainManager.shared.deleteOwnAccountAddress()
            return nil
        case .absent, .unconfirmed:
            return nil
        }
    }

    /// Keep our address: derived from the phrase on this device, or taken by the core from a device
    /// of ours. Never one the server named.
    static func rememberOwn(_ recoveryPublicKey: Data) {
        guard recoveryPublicKey.count == length else { return }
        KeychainManager.shared.saveOwnAccountAddress(recoveryPublicKey)
    }

    /// The address this device holds for `accountId` — ours from the Keychain, a contact's from
    /// their row — or nil. Reads saved state, from any thread.
    static func of(accountId: String) -> Data? {
        if accountId == KeychainManager.shared.loadUserID() {
            return own()
        }
        guard let address = (try? LocalRepositories.contacts.contact(accountId))?.accountAddress,
              address.count == length else { return nil }
        return address
    }
}

extension AccountAddress {

    /// Apply `address` to the contact `contactId` by the core's pin rule (`accountAddressPin`: an
    /// address never changes; an invite outranks a card), and raise the security event on a conflict. Written through `LocalRepositories.contacts`; no
    /// row, nothing pinned.
    @MainActor
    @discardableResult
    static func pin(_ address: Data, contactId: String, source: AddressSource) -> AddressPin {
        guard address.count == length,
              let contact = try? LocalRepositories.contacts.contact(contactId) else { return .unchanged }
        let outcome = accountAddressPin(held: contact.accountAddress, incoming: address, source: source)
        switch outcome {
        case .pinned, .conflictReplaced:
            do {
                try LocalRepositories.contacts.setAccountAddress(contactId, address)
            } catch {
                Log.error("ADDRESS: not saved for \(contactId.prefix(8))…: \(error)", category: "ContactLink")
            }
        case .unchanged, .conflictKept:
            break
        }
        if addressPinIsSecurityEvent(pin: outcome) {
            Log.error(
                "ADDRESS: \(contactId.prefix(8))… named a different account address (\(source)) — \(outcome == .conflictKept ? "kept the pinned one" : "replaced by the invite's")",
                category: "ContactLink"
            )
            KeyChangeUX.raise(.addressChanged, userId: contactId)
        }
        return outcome
    }
}
