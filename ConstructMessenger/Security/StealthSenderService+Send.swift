//
//  StealthSenderService+Send.swift
//  Construct Messenger
//
//  Send path: buildSealedInner and recipient identity key lookup.
//
//  Moved verbatim out of StealthSenderService.swift (TODO 184); behaviour unchanged.
//

import CoreData
import Foundation
import SwiftProtobuf

extension StealthSenderService {

    // MARK: - Build SealedInner for sending

    /// Builds SealedInner proto bytes for a sealed sender message.
    ///
    /// `SealedInner` is a **plaintext** proto — the relay parses it — so `content_type` here is
    /// server-visible. Since 2026-08-03 the real type rides in KNST byte 5 inside the ciphertext,
    /// and this field is limited to the two types that must be recognised before decryption. The
    /// parameter is a `SealedEnvelopeType` and not a raw proto enum so that limit is a compile
    /// error rather than a convention: `.generic` serialises to nothing at all.
    func buildSealedInner(
        recipientUserId: String,
        certBytes: Data,
        recipientIdentityKey: Data,
        encryptedPayload: Data,
        contentType: SealedEnvelopeType,
        spendUnit: TokenSpendUnit? = nil,
        /// Set by the one-shot retry in `StealthSendRecovery` after the server refused a sealed
        /// envelope on Privacy Pass grounds. Such a refusal proves the intake credential was not
        /// honoured — had it been, the server would never have looked at tokens — so the rebuilt
        /// envelope must pay rather than present the same credential and be refused identically.
        afterCredentialRejection: Bool = false,
        /// A session envelope the core sealed (`CryptoManager.sealEnvelope`, or a DECRYPTION_ERROR
        /// it built). When set, it replaces both the certificate and `encryptedPayload`: the
        /// session names the writer, and the wire payload is inside it.
        sessionEnvelope: Data? = nil,
        /// A first flight the core sealed whole (`CryptoManager.sealFirstFlight`): the certificate
        /// and the wire payload are inside it, so it replaces both as an envelope does.
        firstFlight: Data? = nil
    ) async throws -> Data {
        var inner = Shared_Proto_Core_V1_SealedInner()
        // The recipient by their address when this device knows it, by the server's id otherwise.
        // Only this field: the intake credential and the token below stay keyed by the account
        // id, because the server resolves the address to that id before it checks either.
        inner.recipientUserID = accountAddressRecipient(
            accountId: recipientUserId,
            address: accountAddressLookup(recipientUserId)
        )
        // The one device this envelope is for. Derived from the very key the certificate was
        // just sealed to, and not passed in or looked up, because those are the two ways it
        // could disagree with the ciphertext: a parameter can be handed the wrong device by a
        // future caller, and a store lookup answers about the account rather than about these
        // bytes. Deriving makes "who this is sealed to" and "who this is routed to" one value.
        //
        // Empty is this field's own "every active device of the recipient" — what every sealed
        // envelope meant before it existed, and why a peer's other devices each received a
        // ciphertext they could not decrypt. `sealSenderCert` on the line above has already
        // accepted this key, so it is a valid 32-byte X25519 public key and the derivation
        // cannot return nil here; `?? ""` rather than a force-unwrap so that the impossible case
        // degrades to that old delivery instead of trapping a send that is otherwise fine.
        inner.recipientDevice = SessionAddressing.cryptoIdentity(ofIdentityKey: recipientIdentityKey) ?? ""
        if let sessionEnvelope {
            inner.sessionEnvelope = sessionEnvelope
        } else if let firstFlight {
            inner.firstFlight = firstFlight
        } else {
            inner.senderCertCiphertext = try sealSenderCert(certBytes, recipientIdentityKey: recipientIdentityKey)
            inner.encryptedPayload = encryptedPayload
        }
        // `.generic` is UNSPECIFIED = 0, which proto3 omits — the field does not reach the wire.
        inner.contentType = contentType.proto
        // Named by what it carries, so a copy sent again after a lost answer is the same message to
        // the server. A DECRYPTION_ERROR has no payload of its own: the envelope is what it is.
        inner.deliveryTag = try sealedCopyName(
            message: encryptedPayload.isEmpty ? sessionEnvelope ?? Data() : encryptedPayload
        ).deliveryTag
        // Present only on multi-envelope messages. A nil unit leaves the field empty, which the
        // server reads as legacy per-envelope redemption — the path every single-envelope send
        // still takes, unchanged.
        if let spendUnit {
            inner.tokenSpendID = spendUnit.spendId
        }

        // What the envelope pays with is the core's rule (`privacyPassPayment`, construct-docs
        // todo 378, B2): the recipient's intake credential when we hold one, else a token —
        // unless an earlier envelope of this message already paid and the unit still covers it.
        //
        // The credential is attached per envelope rather than per spend unit: the tag is bound to
        // the recipient and the epoch, not to this message. Nil is the ordinary case during
        // rollout — we hold no key for this peer yet — and then the envelope pays a token.
        //
        // A rebuild after a Privacy Pass refusal pays a token outright. Presenting the same
        // credential again buys the identical refusal — which is what turned a 17-to-8
        // `unrecognised`-to-`vouched` ratio into failed sends on 2026-09-14. The credential is
        // suspended only if the refused envelope carried it: the tag is the same for the recipient
        // all epoch, and a refused token says nothing about their key.
        let credential = await IntakeCredentialService.shared.sealedTag(forRecipient: recipientUserId)
        if afterCredentialRejection, credential != nil {
            IntakeCredentialService.shared.noteCredentialRejected(forRecipient: recipientUserId)
        }
        let payment = privacyPassPayment(
            hasCredential: credential != nil,
            unitPaid: spendUnit?.isPaid ?? false,
            afterRefusal: afterCredentialRejection
        )
        switch payment {
        case .credential:
            inner.intakeTagSealed = credential ?? Data()
            // So the server's verdict on this envelope finds the recipient (`noteVerdict`).
            IntakeCredentialService.shared.notePresented(deliveryTag: inner.deliveryTag, forRecipient: recipientUserId)
            // The one line that distinguishes "vouched" from "wallet empty" in a device log.
            Log.info("Stealth: sealed send VOUCHED by intake tag — no token owed", category: "Stealth")
        case .covered:
            // Covered by an earlier envelope of the same logical message: nothing is spent.
            Log.debug(
                "Stealth: sealed send covered by unit \(spendUnit?.spendId.prefix(4).map { String(format: "%02x", $0) }.joined() ?? "") — no token spent",
                category: "Stealth"
            )
        case .token:
            await payWithToken(&inner, spendUnit: spendUnit, recipientUserId: recipientUserId)
        }

        // Reactive top-up: per-message payment drains the wallet steadily, so refill toward the
        // bank as we spend. The core's gate answers "banked", "paced" or "backing off" cheaply.
        Task { await BlindTokenService.shared.topUpIfLow() }

        return try inner.serializedData()
    }

    /// A token for `inner`, sealed to the server key by the core — or none, and then the envelope
    /// goes without: delivered under warn, refused under enforce and paid on the one retry.
    /// Never in the clear: an unsealed token is `decrypt_failed` at the server and anyone's to
    /// spend who reads the relay's traffic.
    private func payWithToken(
        _ inner: inout Shared_Proto_Core_V1_SealedInner,
        spendUnit: TokenSpendUnit?,
        recipientUserId: String
    ) async {
        guard let serverKey = await ServerKeyManager.shared.tokenEncryptionKeyBytes() else {
            PerformanceMetrics.shared.record(.stealthTokenlessSend, label: String(recipientUserId.prefix(8)))
            Log.info("Stealth: sealed send WITHOUT token — server key not yet cached, cannot seal", category: "Stealth")
            Task { await ServerKeyManager.shared.prefetch() }
            return
        }
        // An empty wallet is a race with issuance, not a verdict: wait for a batch in flight,
        // bounded, and not at all while the issuer is backing us off.
        if !TokenWalletService.shared.hasToken {
            await BlindTokenService.shared.ensureTokenAvailable()
        }
        guard let spent = TokenWalletService.shared.spend(serverTokenKey: serverKey) else {
            PerformanceMetrics.shared.record(.stealthTokenlessSend, label: String(recipientUserId.prefix(8)))
            Log.info("Stealth: sealed send WITHOUT token — wallet empty (anti-abuse degraded, anonymity intact)", category: "Stealth")
            return
        }
        inner.tokenNonce = spent.nonce
        inner.tokenBytes = spent.sealedToken
        // Only now is the unit paid for: the remaining envelopes ride on this redemption.
        spendUnit?.markPaid()
        Log.info("Stealth: sealed send WITH token (wallet=\(TokenWalletService.shared.balance) left)", category: "Stealth")
    }

    /// Static bridge for calling from non-MainActor contexts (e.g. ChunkedMessageSender).
    /// getSenderCertificate() already handles caching; we just hop to MainActor for the async call.
    static func buildSealedInner(
        recipientUserId: String,
        recipientIdentityKey: Data,
        encryptedPayload: Data,
        contentType: SealedEnvelopeType,
        spendUnit: TokenSpendUnit? = nil,
        afterCredentialRejection: Bool = false,
        /// A session envelope the core already sealed — a DECRYPTION_ERROR answered along a pair.
        envelope: Data? = nil
    ) async throws -> Data {
        // A message on an established session goes as a session envelope: the core seals it, or
        // says it must go with a certificate (a first flight, or a session older than the
        // envelope). Only a wire payload is ever offered — a DECRYPTION_ERROR the core already
        // sealed arrives as `envelope`.
        var sessionEnvelope = envelope
        if sessionEnvelope == nil, contentType == .generic,
           let device = SessionAddressing.cryptoIdentity(ofIdentityKey: recipientIdentityKey) {
            sessionEnvelope = CryptoManager.shared.sealEnvelope(forDevice: device, wirePayload: encryptedPayload)
        }
        // No certificate is fetched for an envelope: nothing in it would carry one.
        // getSenderCertificate is @MainActor async — call it directly (will hop automatically)
        let certBytes = sessionEnvelope == nil
            ? try await StealthSenderService.shared.getSenderCertificate()
            : Data()
        // A first flight goes sealed whole: its PQXDH header names the initiator's KEM identity
        // key, which must not travel beside the certificate box (FF-1,
        // `decisions/first-flight-sealed-whole.md`). The core says whether this payload is one;
        // a throw is a first flight it could not seal, and that one is not sent at all.
        var firstFlight: Data?
        if sessionEnvelope == nil,
           let device = SessionAddressing.cryptoIdentity(ofIdentityKey: recipientIdentityKey) {
            do {
                firstFlight = try CryptoManager.shared.sealFirstFlight(
                    forDevice: device,
                    recipientIdentityKey: recipientIdentityKey,
                    wirePayload: encryptedPayload,
                    certificate: certBytes
                )
            } catch let error as CryptoError {
                throw FirstFlightNotSealed(reason: "\(error)")
            }
        }
        return try await StealthSenderService.shared.buildSealedInner(
            recipientUserId: recipientUserId,
            certBytes: certBytes,
            recipientIdentityKey: recipientIdentityKey,
            encryptedPayload: encryptedPayload,
            contentType: contentType,
            spendUnit: spendUnit,
            afterCredentialRejection: afterCredentialRejection,
            sessionEnvelope: sessionEnvelope,
            firstFlight: firstFlight
        )
    }

    /// Resolve the recipient's Curve25519 identity public key (for sealing) from the persisted `User`
    /// row, or nil if not known yet. Keyed strictly by `recipientId` so it is unambiguous from any
    /// send path (the shared source used by both the live-send and retry paths). Callers gate on
    /// `StealthPolicy.shared.shouldUseSealedSender()` and, when this returns nil under stealth-on,
    /// MUST queue rather than send identified (see `StealthDowngradeBlocked`). Reads saved state,
    /// from any thread.
    static func recipientIdentityKey(recipientId: String) -> Data? {
        let user = try? LocalRepositories.contacts.contact(recipientId)
        if let key = user?.knownIdentityKey { return key }

        // `recipientId` may be a **device id**: the core names contacts that way, and the paths
        // that reach here from a core action — END_SESSION above all — pass what the core gave
        // them. `User.id` is an account id, so that lookup finds nothing and the sealed send fails
        // closed. Resolve it the other way round before giving up.
        //
        // This is not a fallback for a missing pin; it is the same pin, reached from the other
        // space. If it also finds nothing, the two misses below are the real diagnosis.
        if SessionAddressing.isCryptoIdentity(recipientId),
           let key = SessionAddressing.identityKey(ofDevice: recipientId) {
            return key
        }
        // A miss here fails every sealed send to this peer closed, permanently, and the thrown
        // `StealthDowngradeBlocked` only says the key is absent — never which absence it is. That
        // gap is why TODO #45 could not be attributed to a branch from a device log. The two cases
        // have different causes and different fixes, so they get different lines.
        Log.error(
            user == nil
                ? "IK_MISS[no_row]: no User row for \(recipientId.prefix(8))… (\(SessionAddressing.isCryptoIdentity(recipientId) ? "a device id, and no pinned key derives to it" : "an account id")) — sealed send cannot proceed"
                : "IK_MISS[no_key]: User row for \(recipientId.prefix(8))… exists but knownIdentityKey is nil (isContact=\(user!.isContact) kt=\(user!.ktStatus)) — sealed send cannot proceed",
            category: "Stealth"
        )
        return nil
    }
}
