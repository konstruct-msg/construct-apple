//
//  DesktopCoreReachabilityTests.swift
//  Construct DesktopTests
//
//  Is the desktop's crypto the same crypto?
//
//  This target exists so the Mac can serve as a second real device in one account — multi-device
//  cannot be tested without one. A second device whose cryptography quietly differs from the first
//  does not merely fail to help; it produces divergences that read as multi-device defects and
//  cost the time of whoever chases them.
//
//  One such divergence shipped and lasted a month. `supports_pq_ratchet` was advertised to the
//  server under `#if os(iOS)`, correctly when written (2026-07-02, macOS reached the core through
//  `EngineAdapter`) and wrongly from 2026-07-28, when that indirection was retired and the guard
//  was not. Every macOS device told the server it could not do suite 3. It negotiated suite 3 as
//  initiator, because the capability is read from the *peer's* bundle, and was negotiated down as
//  responder. Nothing on either platform reported it.
//
//  (`supports_pq_ratchet` itself is gone since PQXDH v2: suite 3 is the only suite.)
//
//  So the guard's premise — "the core is not reachable here" — is what these tests deny, with the
//  core's own answers rather than with the fact that they compile. `CoreCapabilityPlatformParityTests`
//  in the iOS target asserts the other half: that no core call is left iOS-only.
//

import XCTest
import CryptoKit
@testable import Construct_Desktop

final class DesktopCoreReachabilityTests: XCTestCase {

    /// The Kyber prekeys a desktop publishes are ML-KEM-1024, and its core opens a first message
    /// written to them: every session's first key depends on this, so a desktop core without it
    /// could not talk to anyone.
    func testADesktopCoreOpensAFirstMessageWrittenToItsKyber1024Prekey() throws {
        let (alice, _) = try makeTestDevice()
        let (bob, bobId) = try makeTestDevice()
        let bundle = try bob.pqxdhTestBundle()
        XCTAssertEqual(bundle.kyberPreKeyPublic?.count, 1568, "an ML-KEM-1024 encapsulation key")

        _ = try alice.reopenSession(contactId: bobId, recipientBundle: bundle)
        let first = try alice.encryptToWire(contactId: bobId, plaintext: Data("parity".utf8))
        let opened = try bob.pqxdhTestReceive(from: alice, first: first)
        XCTAssertEqual(opened.decryptedMessage, Data("parity".utf8))
    }

    /// The identity-space rule, checked against its definition rather than against itself:
    /// a `CryptoDeviceId` is `SHA256(identity_public)[0..16]` in lowercase hex. If macOS derived
    /// device ids differently, every per-device address the desktop produced would be wrong and
    /// would look like a routing defect.
    func testDeviceIdDerivationMatchesItsDefinition() {
        let key = Data(repeating: 0xA7, count: 32)
        let expected = SHA256.hash(data: key).prefix(16)
            .map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(deriveDeviceId(identityPublicKey: key), expected)
        XCTAssertEqual(deriveDeviceId(identityPublicKey: key).count, 32)
    }

    /// A bundle is signed with Ed25519 + ML-DSA-65, and one changed bit of that signature is
    /// refused. A platform where verification always said true would accept anyone's keys.
    func testADesktopCoreRefusesAPrekeyWithADamagedHybridSignature() throws {
        let (alice, _) = try makeTestDevice()
        let (bob, bobId) = try makeTestDevice()
        var bundle = try bob.pqxdhTestBundle()
        var signature = try XCTUnwrap(bundle.kyberPreKeyHybridSignature)
        signature[signature.index(before: signature.endIndex)] ^= 0x01
        bundle.kyberPreKeyHybridSignature = signature
        XCTAssertThrowsError(try alice.reopenSession(contactId: bobId, recipientBundle: bundle))
    }
}
