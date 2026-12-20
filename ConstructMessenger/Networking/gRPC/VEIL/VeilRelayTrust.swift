//
//  VeilRelayTrust.swift
//  Construct Messenger
//
//  The Option-C acceptance gate for *any* relay coordinate the server hands us —
//  the pre-issued alternates and the primary capability alike.
//
//  It exists as one function because the two paths had drifted apart. The alternates
//  path (`VeilAlternatesCache.accept`) applied all three gates and had four tests for
//  the rejections; the primary path (now `VeilTicketIssue`)
//  checked the issuer signature, stored the ticket, and only *then* compared the SPKI
//  against the binary pin — as a log line, with the ticket already in the Keychain —
//  and skipped that comparison entirely when the address was in neither the signed
//  manifest nor the pin set, because the check sat inside `if let pin = …`.
//
//  That asymmetry mattered more than a duplicated guard usually does. The address is
//  taken from the *response* (`VeilServiceClient.issueCapability` prefers
//  `response.relay_address` over the one we asked for), and the server is the adversary
//  in this threat model: answering a request for relay A with relay B stored a ticket
//  for B with no coordinate check at all. The alternates path rejects exactly that
//  (`testAlternatesAccept_rejectsUnknownRelay`); the primary path had no test, which is
//  why the divergence was silent.
//
//  Trust model: decisions/entry-directory-design.md (Option C — signed manifest) and
//  decisions/server-influence-minimization.md.
//

import Foundation

enum VeilRelayTrust {

    /// Why a relay coordinate was refused. Carried rather than logged inline so callers
    /// can phrase it for their own path and tests can assert the *reason*, not just the no.
    enum Rejection: Equatable {
        /// No trust anchor outside the live server's control vouches for this address.
        case unknownRelay
        /// The response SPKI disagrees with the trusted pin, or is absent.
        case spkiMismatch(trusted: String, offered: String)
        /// The capability blob failed its issuer-signature / live-window check.
        case invalidCapability(String)

        /// Stable, low-cardinality label for metrics — never the address or a key, which
        /// would turn a local counter into a record of where this user was steered.
        var metricLabel: String {
            switch self {
            case .unknownRelay:      return "unknown_relay"
            case .spkiMismatch:      return "spki_mismatch"
            case .invalidCapability: return "invalid_capability"
            }
        }

        var summary: String {
            switch self {
            case .unknownRelay:
                return "not in signed manifest, pin set or learned fronts"
            case .spkiMismatch(let trusted, let offered):
                let offeredText = offered.isEmpty ? "<empty>" : String(offered.prefix(12)) + "…"
                return "SPKI \(offeredText) ≠ trusted \(trusted.prefix(12))…"
            case .invalidCapability(let detail):
                return "invalid capability: \(detail)"
            }
        }
    }

    /// Accept a relay coordinate + capability, or say why not.
    ///
    /// All three gates, in order, on every path:
    ///  1. the address is vouched for by an anchor the live server does not control —
    ///     the Ed25519-signed relay manifest, the in-binary pin set, or a front this
    ///     device learned from a blob signed by `relayConfigSigningKey`;
    ///  2. the offered SPKI matches that anchor (anti-redirection);
    ///  3. the capability carries a valid issuer signature and live window — the same
    ///     offline check the relay itself performs.
    static func verify(
        relayAddress: String,
        spki: String,
        capabilityB64: String,
        capabilityVersion: UInt32
    ) -> Rejection? {
        let pins = Pins(relayAddress)
        guard pins.judge(spki, vouched: false) == .same else { return pins.rejection(of: spki) }
        return capabilityRejection(capabilityB64, capabilityVersion, VEILConfig.relayConfigSigningKey)
    }

    /// `verify`, plus the fourth anchor: an issuer signature over the coordinate tuple.
    ///
    /// This is what lets a front be *offered* rather than published. When nothing public
    /// vouches for the address, a valid `ed25519:` signature by `relayConfigSigningKey`
    /// over `{exp, relay, sni, spki}` does — and the front is written to the learned
    /// store so later dials of the same address find a pin without another round-trip.
    ///
    /// What an offered pin means is the core's rule (`judgeFrontPin`). A signature never overrides
    /// a public anchor, and moves a front learned here to another key only once a dial has met
    /// another key on it: the live server could otherwise re-point any front by signing over it,
    /// and a front whose operator changed its key would otherwise be lost to everyone who had
    /// learned it (decisions/a-front-that-does-not-answer-is-left.md).
    ///
    /// The pin is written only after the capability has passed: refusing a coordinate must not
    /// leave a trusted address behind, nor lose the pin that was there.
    ///
    /// `publicKeyHex` is injectable for tests only — they cannot sign with the pinned
    /// key, and without it the signature branch could never be reached under test.
    static func verifyAndLearn(
        relayAddress: String,
        spki: String,
        sni: String,
        notAfter: Int64,
        signature: String,
        capabilityB64: String,
        capabilityVersion: UInt32,
        now: Date = Date(),
        publicKeyHex: String = VEILConfig.relayConfigSigningKey
    ) -> Rejection? {
        let pins = Pins(relayAddress)
        let vouched = notAfter > Int64(now.timeIntervalSince1970) && VeilEntryPointSignature.verify(
            signature: signature,
            relay: relayAddress,
            sni: sni,
            spki: spki,
            exp: notAfter,
            publicKeyHex: publicKeyHex
        )
        let learnedAt: Date?
        switch pins.judge(spki, vouched: vouched) {
        case .same: learnedAt = nil
        case .learn: learnedAt = now
        // A front already held keeps its age: the newest is dialled first.
        case .repin: learnedAt = pins.learned?.learnedAt ?? now
        case .malformed, .differsFromAnchor, .differsFromHeld, .unsigned: return pins.rejection(of: spki)
        }
        if let rejection = capabilityRejection(capabilityB64, capabilityVersion, publicKeyHex) { return rejection }
        guard let learnedAt else { return nil }
        return VeilLearnedFrontStore.shared.save(address: relayAddress, sni: sni, spki: spki, now: learnedAt)
            ? nil : .unknownRelay
    }

    /// What vouches for an address now: a public anchor, and what this device learned of it.
    ///
    /// Deliberately per-address. See `VeilLearnedFrontStore` for why a learned pin must
    /// never join the address-free `VeilLocalDiscovery.trustedSPKIs()` set.
    private struct Pins {
        let anchor: String?
        let learned: VeilLearnedFront?
        let disputed: Bool

        init(_ address: String) {
            anchor = [VeilCertFetcher.spkiPinSync(for: address), VEILConfig.hardcodedRelaySPKIs[address]]
                .compactMap { $0 }.first { !$0.isEmpty }
            learned = VeilLearnedFrontStore.shared.entry(for: address)
            disputed = VeilLearnedFrontStore.shared.isDisputed(address)
        }

        func judge(_ offered: String, vouched: Bool) -> FrontPinVerdict {
            judgeFrontPin(
                anchor: anchor, held: learned.map { FrontHeldPin(spki: $0.spki, disputed: disputed) },
                offered: offered, vouched: vouched
            )
        }

        /// Why `offered` was refused: nothing vouches for the address, or what does names another key.
        func rejection(of offered: String) -> Rejection {
            guard let trusted = anchor ?? learned?.spki else { return .unknownRelay }
            return .spkiMismatch(trusted: trusted, offered: offered)
        }
    }

    private static func capabilityRejection(_ blob: String, _ version: UInt32, _ keyHex: String) -> Rejection? {
        do {
            switch version {
            case 2:  _ = try VeilConfigImporter.parseCapabilityV2(blob, signingKeyHex: keyHex)
            default: _ = try VeilConfigImporter.parseCapability(blob, signingKeyHex: keyHex)
            }
            return nil
        } catch {
            return .invalidCapability("\(error)")
        }
    }
}
