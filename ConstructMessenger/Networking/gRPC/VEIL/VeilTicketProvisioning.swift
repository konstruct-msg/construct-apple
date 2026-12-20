//
//  VeilTicketProvisioning.swift
//  Construct Messenger
//
//  Out-of-band veil-front access provisioning. The per-user veil-front ticket is auth
//  material — a probing-resistance secret — so it is NEVER shipped in the binary or
//  published in a public manifest. It arrives as an Ed25519-signed config blob (server
//  email → QR code / `konstruct://veil-config` deep link), is verified against the
//  relay-config signing key, and stored per-relay in the Keychain.
//

import Foundation
import CryptoKit

// MARK: - Ticket store (Keychain)

enum VeilTicketStore {
    private static func key(for address: String) -> String { "veil_front_ticket.\(address)" }

    /// The imported veil-front ticket for `address` (host:port), or nil if none stored.
    static func ticket(for address: String) -> String? {
        guard let data = KeychainManager.shared.loadData(forKey: key(for: address)),
              let s = String(data: data, encoding: .utf8), !s.isEmpty else { return nil }
        return s
    }

    @discardableResult
    static func store(ticket: String, for address: String) -> Bool {
        guard let data = ticket.data(using: .utf8) else { return false }
        // AfterFirstUnlockThisDeviceOnly — the veil proxy may start on a push-driven
        // background wake before the user unlocks the device.
        return KeychainManager.shared.saveData(
            data, forKey: key(for: address),
            accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        )
    }

    static func clear(for address: String) {
        KeychainManager.shared.deleteData(forKey: key(for: address))
    }
}

// MARK: - Signed config blob

struct VeilConfigBlob {
    let relay: String   // host:port
    let sni: String
    let spki: String    // hex SHA-256 SPKI pin
    let ticket: String  // base64 veil-front ticket
    let exp: Int64?     // unix expiry (nil = no expiry encoded)
    let obfPsk: Data?   // optional Salamander PSK (hex) for the QUIC gateway — shared per-gateway
}

enum VeilConfigImporter {
    enum ImportError: LocalizedError, UserFacingError {
        case malformed, badSignature, expired, unknownRelay, spkiMismatch
        var userText: UserText {
            switch self {
            case .malformed:    return UserText("veil_import_err_malformed")
            case .badSignature, .spkiMismatch:
                return UserText("veil_import_err_signature")
            case .expired:      return UserText("veil_import_err_expired")
            case .unknownRelay: return UserText("veil_import_err_unknown_relay")
            }
        }
        var errorDescription: String? { userText.resolved }
    }

    /// Import a base64url-encoded signed config blob (from a scanned QR or a
    /// `konstruct://veil-config?d=<blob>` deep link). Verifies the Ed25519 signature
    /// over the blob AND the issuer signature on the capability inside it, then pins
    /// the coordinates and stores the capability. Returns the relay address on success.
    ///
    /// This used to refuse any relay absent from `hardcodedRelaySPKIs` — "only relays we
    /// ship a pin for are accepted" — which meant a front could only be given to a client
    /// by publishing its coordinates in the binary or the manifest. That is the flow that
    /// produced the 2026-09-07 disclosure. The anchor is now the *signature*: see
    /// construct-docs decisions/veil-front-coordinates-are-not-public.md.
    @discardableResult
    static func importBlob(_ blobBase64URL: String) -> Result<String, Error> {
        do {
            let cfg = try parseAndVerify(blobBase64URL: blobBase64URL)
            // Its names leave the logs before this path logs them (TODO 135).
            LogRedaction.register([cfg.relay, cfg.sni])

            // The outer signature proves the issuer authored the blob. The capability
            // inside carries its own issuer signature and validity window — the same
            // offline check the relay performs. Verify it BEFORE anything is pinned, so a
            // blob that could never authenticate does not leave a trusted address behind.
            try verifyInnerCapability(cfg.ticket)

            // Defense in depth is preserved where an independent anchor exists: for an
            // address the binary or the signed manifest already vouches for, the pins must
            // agree, so a valid signature still cannot redirect a known relay elsewhere.
            let knownSPKI = VEILConfig.hardcodedRelaySPKIs[cfg.relay]
                ?? VeilCertFetcher.spkiPinSync(for: cfg.relay)
            var learned = false
            if let knownSPKI, !knownSPKI.isEmpty {
                guard knownSPKI.lowercased() == cfg.spki.lowercased() else {
                    return .failure(ImportError.spkiMismatch)
                }
            } else {
                // No independent anchor: the two verified signatures are the anchor, and
                // the coordinates are pinned per-address. `save` refuses a malformed or
                // empty pin, so an unpinnable front is never imported.
                guard VeilLearnedFrontStore.shared.save(
                    address: cfg.relay, sni: cfg.sni, spki: cfg.spki
                ) else {
                    return .failure(ImportError.malformed)
                }
                learned = true
            }
            guard VeilTicketStore.store(ticket: cfg.ticket, for: cfg.relay) else {
                // Roll the pin back rather than leaving a trusted address with no way to
                // authenticate to it — the next dial would burn a probe on a certain 403.
                if learned { _ = VeilLearnedFrontStore.shared.remove(cfg.relay) }
                return .failure(ImportError.malformed)
            }
            // If the (signed) blob carries a Salamander PSK, provision it for the QUIC gateway
            // (shared per-gateway secret — see decisions/salamander-psk-shared-per-gateway.md).
            if let obfPsk = cfg.obfPsk {
                QuicObfPskStore.store(psk: obfPsk, for: QuicGatewayConfig.host)
                Log.info("Imported Salamander PSK for QUIC gateway \(QuicGatewayConfig.host) (len=\(obfPsk.count))", category: "VEIL")
            }
            Log.info("Imported veil-front ticket for \(cfg.relay) (len=\(cfg.ticket.count), learned=\(learned))", category: "VEIL")
            return .success(cfg.relay)
        } catch {
            Log.error("veil-config import failed: \(error)", category: "VEIL")
            return .failure(error)
        }
    }

    /// Import from a scanned QR or pasted string. Accepts, in order:
    ///   1. a `konstruct://veil-config?d=<blob>` deep-link URL,
    ///   2. a full signed config blob (base64url JSON with relay/spki/signature),
    ///   3. a **bare capability** (base64-std from `make-config-link`) — the most
    ///      ergonomic thing to hand a tester. The relay coords + SPKI come from the
    ///      app's pinned default RU relay (so there's no redirection risk), and the
    ///      capability's own Ed25519 signature is verified client-side before storing.
    @discardableResult
    static func importScannedOrPasted(_ text: String) -> Result<String, Error> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), url.scheme?.lowercased() == "konstruct" {
            guard let blob = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "d" })?.value else {
                return .failure(ImportError.malformed)
            }
            return importBlob(blob)
        }
        // A signed config blob is base64url-encoded JSON ({...}); a bare capability is
        // base64-std binary. Decode-probe for the JSON shape to route correctly.
        if looksLikeConfigBlob(trimmed) {
            return importBlob(trimmed)
        }
        return importRawCapability(trimmed)
    }

    /// True if `text` base64url-decodes to a JSON object (a signed config blob),
    /// as opposed to a bare capability blob (raw binary).
    private static func looksLikeConfigBlob(_ text: String) -> Bool {
        guard let data = Data(veilBase64URLEncoded: text),
              let obj = try? JSONSerialization.jsonObject(with: data),
              obj is [String: Any] else { return false }
        return true
    }

    /// Import a bare capability (base64-std) for the app's first bundled seed front.
    /// Verifies the issuer Ed25519 signature and validity window client-side, then
    /// stores the verbatim base64 string (fed as-is to `veil_start`).
    ///
    /// A bare capability carries no coordinates, so it can only be bound to a front the
    /// binary already pins. With no bundled seed (phase 6) there is nothing to bind it
    /// to and the convenience path is refused rather than aimed at a constant nothing
    /// pins — a signed config blob is the route in that case.
    @discardableResult
    static func importRawCapability(_ capabilityBase64: String) -> Result<String, Error> {
        let trimmed = capabilityBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let relay = VEILConfig.hardcodedRelayAddresses.first else {
            Log.error("veil capability import refused — a bare capability needs a bundled seed front", category: "VEIL")
            return .failure(ImportError.malformed)
        }
        do {
            let cap = try parseCapability(trimmed)
            guard VeilTicketStore.store(ticket: trimmed, for: relay) else {
                return .failure(ImportError.malformed)
            }
            Log.info("Imported veil-front capability for \(relay) (scope=\"\(cap.scope)\", exp=\(cap.notAfter), len=\(trimmed.count))", category: "VEIL")
            return .success(relay)
        } catch {
            Log.error("veil capability import failed: \(error)", category: "VEIL")
            return .failure(error)
        }
    }

    static func parseAndVerify(blobBase64URL: String) throws -> VeilConfigBlob {
        guard let jsonData = Data(veilBase64URLEncoded: blobBase64URL),
              let obj = (try? JSONSerialization.jsonObject(with: jsonData)) as? [String: Any] else {
            throw ImportError.malformed
        }
        guard try verifySignature(jsonObject: obj) else { throw ImportError.badSignature }
        guard let relay = obj["relay"] as? String, !relay.isEmpty,
              let spki = obj["spki"] as? String, !spki.isEmpty else {
            throw ImportError.malformed
        }
        // New blobs carry a `capability` (backend-signed); tolerate the legacy `ticket`
        // key during the cutover. The stored string is fed verbatim to veil_start.
        guard let capability = (obj["capability"] as? String) ?? (obj["ticket"] as? String),
              !capability.isEmpty else {
            throw ImportError.malformed
        }
        let sni = (obj["sni"] as? String) ?? relay.components(separatedBy: ":").first ?? relay
        let exp = (obj["exp"] as? NSNumber)?.int64Value
        if let exp, exp < Int64(Date().timeIntervalSince1970) { throw ImportError.expired }
        // Optional Salamander PSK for the QUIC gateway (shared per-gateway secret, hex). Absent
        // in blobs that don't provision the obfuscated QUIC path.
        let obfPsk = (obj["obf_psk"] as? String).flatMap { Data(veilHexString: $0) }
        return VeilConfigBlob(relay: relay, sni: sni, spki: spki, ticket: capability, exp: exp, obfPsk: obfPsk)
    }

    /// Verify the capability carried inside a config blob against `relayConfigSigningKey`.
    ///
    /// `make-config-link` issues a v1 capability; a key-bound CapabilityV2 is tolerated in
    /// the same field so a future issuer needs no client change. The v1 error is the one
    /// reported — it carries the useful reason (`.expired` rather than `.malformed`).
    private static func verifyInnerCapability(_ capabilityB64: String) throws {
        do {
            _ = try parseCapability(capabilityB64)
        } catch {
            guard (try? parseCapabilityV2(capabilityB64)) != nil else { throw error }
        }
    }

    /// Ed25519 over canonical JSON (sorted keys, no `signature` field) — the same
    /// signing scheme as the relay manifest (`VeilCertFetcher.verifySignature`), so the
    /// server can sign config blobs with the existing `relayConfigSigningKey`.
    private static func verifySignature(jsonObject: [String: Any]) throws -> Bool {
        var obj = jsonObject
        guard let sigField = obj["signature"] as? String, sigField.hasPrefix("ed25519:"),
              let sigData = Data(veilBase64URLEncoded: String(sigField.dropFirst("ed25519:".count)))
        else { return false }
        obj.removeValue(forKey: "signature")
        let canonical = try JSONSerialization.data(
            withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]
        )
        guard let pubKeyData = Data(veilHexString: VEILConfig.relayConfigSigningKey) else { return false }
        let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: pubKeyData)
        return publicKey.isValidSignature(sigData, for: canonical)
    }

    // MARK: - Bare capability parsing

    /// The fields we surface from a parsed capability (for logging / future renewal).
    struct ParsedCapability {
        let scope: String
        let notBefore: UInt64
        let notAfter: UInt64
    }

    /// Capability blob layout (must match construct-veil-protocol `Capability::encode`):
    ///   ticket_id[16] ‖ auth_key[32] ‖ not_before[8 LE] ‖ not_after[8 LE]
    ///   ‖ suite_id[1] ‖ scope_len[u8] ‖ scope[scope_len] ‖ sig[64]
    /// The issuer-signed message is `"veil-cap-v1" ‖ blob[0..<65] ‖ scope` (the fixed
    /// fields without scope_len, plus the scope bytes). We verify that Ed25519
    /// signature against `relayConfigSigningKey` — the same offline check the relay does.
    static func parseCapability(
        _ capabilityBase64: String, signingKeyHex: String = VEILConfig.relayConfigSigningKey
    ) throws -> ParsedCapability {
        guard let blob = Data(base64Encoded: capabilityBase64) else { throw ImportError.malformed }
        let bytes = [UInt8](blob)
        let fixed = 16 + 32 + 8 + 8 + 1 + 1   // 66 — through scope_len
        let sigLen = 64
        guard bytes.count >= fixed else { throw ImportError.malformed }
        let scopeLen = Int(bytes[65])
        guard bytes.count == fixed + scopeLen + sigLen else { throw ImportError.malformed }

        let notBefore = readU64LE(bytes[48..<56])
        let notAfter = readU64LE(bytes[56..<64])
        let scopeBytes = bytes[66..<(66 + scopeLen)]
        let scope = String(bytes: scopeBytes, encoding: .utf8) ?? ""
        let sig = Data(bytes[(66 + scopeLen)...])

        // Reconstruct the issuer-signed message and verify the Ed25519 signature.
        var msg = Data("veil-cap-v1".utf8)
        msg.append(Data(bytes[0..<65]))
        msg.append(Data(scopeBytes))
        guard let pubKeyData = Data(veilHexString: signingKeyHex),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubKeyData),
              publicKey.isValidSignature(sig, for: msg) else {
            throw ImportError.badSignature
        }

        // Validity window (not_after == 0 means "no expiry encoded").
        let now = UInt64(max(0, Date().timeIntervalSince1970))
        if notAfter != 0 && now > notAfter { throw ImportError.expired }

        return ParsedCapability(scope: scope, notBefore: notBefore, notAfter: notAfter)
    }

    private static func readU64LE(_ slice: ArraySlice<UInt8>) -> UInt64 {
        var v: UInt64 = 0
        for (i, b) in slice.enumerated() { v |= UInt64(b) << (8 * i) }
        return v
    }

    // MARK: - CapabilityV2 parsing (ticket B1, key-bound capability)

    /// The fields we surface from a parsed `CapabilityV2`.
    struct ParsedCapabilityV2 {
        let veilPk: Data
        let role: UInt8
        let scope: String
        let notBefore: UInt64
        let notAfter: UInt64
    }

    /// CapabilityV2 blob layout (must match `construct-veil-protocol::CapabilityV2::encode`):
    ///   ticket_id[16] ‖ veil_pk[32] ‖ role[1] ‖ not_before[8 LE] ‖ not_after[8 LE]
    ///   ‖ suite_id[1] ‖ scope_len[u8] ‖ scope[scope_len] ‖ sig[64]
    /// The issuer-signed message is `"veil-cap-v2" ‖ blob[0..<67] ‖ scope` (ticket_id ‖
    /// veil_pk ‖ role ‖ not_before ‖ not_after ‖ suite_id, plus the scope bytes). We
    /// verify that Ed25519 signature against `relayConfigSigningKey` — the same offline
    /// check the relay does.
    static func parseCapabilityV2(
        _ capabilityBase64: String, signingKeyHex: String = VEILConfig.relayConfigSigningKey
    ) throws -> ParsedCapabilityV2 {
        guard let blob = Data(base64Encoded: capabilityBase64) else { throw ImportError.malformed }
        let bytes = [UInt8](blob)
        let fixed = 16 + 32 + 1 + 8 + 8 + 1 + 1   // 67 — through scope_len
        let sigLen = 64
        guard bytes.count >= fixed else { throw ImportError.malformed }
        let veilPk = Data(bytes[16..<48])
        let role = bytes[48]
        let scopeLen = Int(bytes[66])
        guard bytes.count == fixed + scopeLen + sigLen else { throw ImportError.malformed }

        let notBefore = readU64LE(bytes[49..<57])
        let notAfter = readU64LE(bytes[57..<65])
        let scopeBytes = bytes[67..<(67 + scopeLen)]
        let scope = String(bytes: scopeBytes, encoding: .utf8) ?? ""
        let sig = Data(bytes[(67 + scopeLen)...])

        // Reconstruct the issuer-signed message and verify the Ed25519 signature.
        var msg = Data("veil-cap-v2".utf8)
        msg.append(Data(bytes[0..<66]))
        msg.append(Data(scopeBytes))
        guard let pubKeyData = Data(veilHexString: signingKeyHex),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubKeyData),
              publicKey.isValidSignature(sig, for: msg) else {
            throw ImportError.badSignature
        }

        // Validity window (not_after == 0 means "no expiry encoded").
        let now = UInt64(max(0, Date().timeIntervalSince1970))
        if notAfter != 0 && now > notAfter { throw ImportError.expired }

        return ParsedCapabilityV2(veilPk: veilPk, role: role, scope: scope, notBefore: notBefore, notAfter: notAfter)
    }
}

// Module-scoped rather than file-private: `VeilEntryPointSignature` verifies the same
// signature encoding and hex-encoded key. The `veil` prefix is what keeps these from
// colliding with anything else that extends `Data`.
extension Data {
    /// Decode a base64url (no-padding) string.
    init?(veilBase64URLEncoded string: String) {
        var b64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem > 0 { b64 += String(repeating: "=", count: 4 - rem) }
        self.init(base64Encoded: b64)
    }

    /// Decode a lowercase/uppercase hex string into bytes.
    init?(veilHexString hex: String) {
        let chars = Array(hex)
        guard chars.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let b = UInt8(String(chars[i...i + 1]), radix: 16) else { return nil }
            bytes.append(b)
            i += 2
        }
        self = Data(bytes)
    }
}
