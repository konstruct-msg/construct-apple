//
//  VeilChangedKeyTests.swift
//  ConstructMessengerTests
//
//  A front whose operator changed its TLS key (todo 319). Met on 2026-12-20: a front rebuilt after
//  its server died came back with a new key, and every iPhone that knew it spent 15 s on it at each
//  VEIL start — Network.framework waits out the handshake timeout after a refused certificate —
//  and then refused the new key the server offered under signature.
//

import CryptoKit
import Network
import os
import XCTest
@testable import Construct_Messenger

/// The dialer against a TLS front on loopback.
final class VeilChangedKeyDialTests: XCTestCase {

    /// Mutation: drop the `refused` check from the state handler — the dial ends by its 8 s timeout.
    func testAnotherKeyEndsTheDialAtOnce() async throws {
        let front = try await TLSFront()
        defer { front.close() }
        let met = OSAllocatedUnfairLock(initialState: [Bool]())
        let dialer = front.dialer(pin: String(repeating: "0", count: 64)) { itsKey in met.withLock { $0.append(itsKey) } }

        let began = ContinuousClock.now
        do {
            _ = try await dialer.handshake(timeout: .seconds(8))
            XCTFail("a front with another key must not come up")
        } catch VeilFrontExternalDialer.DialError.pinMismatch {}
        XCTAssertLessThan(ContinuousClock.now - began, .seconds(2))
        XCTAssertEqual(met.withLock { $0 }, [false])
    }

    func testItsOwnKeyComesUp() async throws {
        let front = try await TLSFront()
        defer { front.close() }
        let met = OSAllocatedUnfairLock(initialState: [Bool]())
        let dialer = front.dialer(pin: TLSFront.pin) { itsKey in met.withLock { $0.append(itsKey) } }
        defer { dialer.stop() }

        let port = try dialer.startListening(first: try await dialer.handshake(timeout: .seconds(8)))
        XCTAssertGreaterThan(port, 0)
        XCTAssertEqual(met.withLock { $0 }, [true])
    }

    /// The deadline and a change of state both waiting on the connection's queue, as after a
    /// suspension (TestFlight crash, 0.37.4, 2026-12-29). The first answers; the second, already
    /// queued, still reaches the handler that the first took away.
    ///
    /// Mutation: drop the `answered` check from the state handler — the app dies here.
    func testAStateThatWasQueuedBehindTheDeadlineIsNotASecondAnswer() async throws {
        let front = try await TLSFront()
        defer { front.close() }
        let reached = expectation(description: "the front's key is being checked")
        let gate = DispatchSemaphore(value: 0)
        // Told of the key on the connection's queue, so this holds the queue.
        let dialer = front.dialer(pin: TLSFront.pin) { _ in
            reached.fulfill()
            gate.wait()
        }

        let dial = Task { try await dialer.handshake(timeout: .seconds(1)) }
        await fulfillment(of: [reached], timeout: 5)
        try await Task.sleep(for: .milliseconds(1_300))   // the deadline is queued
        dial.cancel()                                     // and `.cancelled` behind it
        try await Task.sleep(for: .milliseconds(300))
        gate.signal()

        do {
            _ = try await dial.value
            XCTFail("the deadline had passed")
        } catch VeilFrontExternalDialer.DialError.handshakeFailed(let why) {
            XCTAssertTrue(why.hasPrefix("timeout"), why)
        }
        // The second answer would come right after the first.
        try await Task.sleep(for: .milliseconds(300))
    }

    /// Mutations: fall back to rustls on another key; do not tell the store what was met.
    @MainActor
    func testTheProxyLeavesSuchAFrontAndRemembersWhy() async throws {
        let front = try await TLSFront()
        defer { front.close() }
        let store = VeilLearnedFrontStore.shared
        let address = "127.0.0.1:\(front.port)"
        let held = String(repeating: "a", count: 64)
        try XCTSkipUnless(store.save(address: address, sni: "front.test", spki: held), "no Keychain here")
        defer { store.remove(address) }
        let runtime = NeverRuntime()
        let proxy = VeilProxy(runtime: runtime, fingerprint: { Data() })

        do {
            _ = try await proxy.ensure([VeilRelay(
                address: address, bridgeCert: "", tlsServerName: "front.test",
                pinnedSpki: held, veilFrontTicket: "ticket"
            )])
            XCTFail("a front with another key must not come up")
        } catch VeilProxyError.allFailed(VeilFrontExternalDialer.DialError.pinMismatch, _) {}
        XCTAssertEqual(runtime.starts, 0, "rustls would meet the same key")
        XCTAssertTrue(store.isDisputed(address))
    }
}

/// What the device makes of a new key offered for a front it holds.
final class VeilRepinTests: XCTestCase {

    private let key = Curve25519.Signing.PrivateKey()
    private let address = "changed-key.invalid:443"
    private let old = String(repeating: "a", count: 64)
    private let new = String(repeating: "b", count: 64)
    private let store = VeilLearnedFrontStore.shared
    private let learnedAt = Date(timeIntervalSince1970: 1_790_000_000)

    override func setUpWithError() throws {
        try XCTSkipUnless(
            store.save(address: address, sni: "changed-key.invalid", spki: old, now: learnedAt), "no Keychain here"
        )
    }

    override func tearDown() { store.remove(address) }

    /// Mutation: pass `disputed: true` always — the server re-points any front by signing over it.
    func testASignatureAloneDoesNotMoveAFront() {
        guard case .spkiMismatch = offer(new) else { return XCTFail("the held pin must stand") }
        XCTAssertEqual(store.pin(for: address), old)
    }

    /// Mutations: never pass `disputed`; pin it as learned now.
    func testAFrontMetUnderAnotherKeyIsLearnedAgain() {
        store.met(address, pin: old, itsKey: false)

        XCTAssertNil(offer(new))

        XCTAssertEqual(store.entry(for: address)?.spki, new)
        XCTAssertEqual(store.entry(for: address)?.learnedAt, learnedAt, "an old front does not become the newest")
        XCTAssertFalse(store.isDisputed(address))
        guard case .spkiMismatch = offer(old) else { return XCTFail("and the new pin stands like any other") }
    }

    /// Mutation: take the signature as given.
    func testAnUnsignedKeyIsRefusedEvenThen() {
        store.met(address, pin: old, itsKey: false)
        guard case .spkiMismatch = offer(new, signature: "") else { return XCTFail("nothing vouches for it") }
        XCTAssertEqual(store.pin(for: address), old)
    }

    /// Mutation: write the pin before the capability is checked.
    func testABadTicketLeavesTheOldPin() {
        store.met(address, pin: old, itsKey: false)
        guard case .invalidCapability = offer(new, capability: Data([1, 2, 3])) else { return XCTFail("a forged ticket") }
        XCTAssertEqual(store.pin(for: address), old)
        XCTAssertTrue(store.isDisputed(address))
    }

    /// The server repeating the held pin proves nothing about who answers at the address.
    func testOnlyAHandshakeSettlesTheDispute() {
        store.met(address, pin: old, itsKey: false)
        XCTAssertNil(offer(old))
        XCTAssertTrue(store.isDisputed(address))

        store.met(address, pin: old, itsKey: true)
        XCTAssertFalse(store.isDisputed(address))
    }

    /// A dial begun with the old pin ends after the new one was learned.
    ///
    /// Mutation: keep only the address of a disputed front.
    func testALateDialDoesNotDisputeTheNewPin() {
        store.met(address, pin: old, itsKey: false)
        XCTAssertNil(offer(new))
        store.met(address, pin: old, itsKey: false)
        XCTAssertFalse(store.isDisputed(address))
    }

    // MARK: -

    private func offer(_ spki: String, signature: String? = nil, capability: Data? = nil) -> VeilRelayTrust.Rejection? {
        let exp = Int64(Date().timeIntervalSince1970) + 3600
        let sni = "changed-key.invalid"
        let tuple = VeilEntryPointSignature.canonicalTuple(relay: address, sni: sni, spki: spki, exp: exp)!
        return VeilRelayTrust.verifyAndLearn(
            relayAddress: address, spki: spki, sni: sni, notAfter: exp,
            signature: signature ?? "ed25519:" + base64URL(try! key.signature(for: tuple)),
            capabilityB64: (capability ?? bearer()).base64EncodedString(), capabilityVersion: 1,
            publicKeyHex: key.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()
        )
    }

    /// A bearer ticket with no end and no scope, signed by the test key.
    private func bearer() -> Data {
        let body = Data(repeating: 1, count: 48) + Data(repeating: 0, count: 17)
        return body + Data([0]) + (try! key.signature(for: Data("veil-cap-v1".utf8) + body))
    }

    private func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - Doubles

/// A front that completes TLS on loopback with the key below and says nothing after.
private final class TLSFront: @unchecked Sendable {
    /// SHA-256 of the SubjectPublicKeyInfo of the key in `identity`.
    static let pin = "690a833f23c35fda9060523cffe7d241930bfef44999d12004fc521011c11f02"

    let port: UInt16
    private let listener: NWListener

    init() async throws {
        let tls = NWProtocolTLS.Options()
        let identity = try XCTUnwrap(sec_identity_create(Self.identity()))
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "h2")
        listener = try NWListener(using: NWParameters(tls: tls), on: .any)
        let held = OSAllocatedUnfairLock(initialState: [NWConnection]())
        listener.newConnectionHandler = { connection in
            held.withLock { $0.append(connection) }
            connection.start(queue: .global())
        }
        let listener = listener
        port = try await withCheckedThrowingContinuation { cont in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    cont.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    cont.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: .global())
        }
    }

    func dialer(pin: String, met: @escaping @Sendable (Bool) -> Void) -> VeilFrontExternalDialer {
        VeilFrontExternalDialer(
            host: "127.0.0.1", port: port, sni: "front.test", pinnedSpkiHex: pin,
            capabilityV2B64: "", veilSkHex: "", ticketB64: "AA==", met: met
        )
    }

    func close() { listener.cancel() }

    private static func identity() throws -> SecIdentity {
        var items: CFArray?
        let options = [kSecImportExportPassphrase as String: "test"] as CFDictionary
        let status = SecPKCS12Import(try XCTUnwrap(Data(base64Encoded: p12)) as CFData, options, &items)
        guard status == errSecSuccess,
              let first = (items as? [[String: Any]])?.first,
              let identity = first[kSecImportItemIdentity as String] else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return identity as! SecIdentity  // swiftlint:disable:this force_cast
    }

    /// A P-256 key and its self-signed certificate, made for this file; password "test".
    private static let p12 = """
    MIIDagIBAzCCAygGCSqGSIb3DQEHAaCCAxkEggMVMIIDETCCAgcGCSqGSIb3DQEHBqCCAfgwggH0AgEAMIIB7QYJKoZIhvcNAQcB\
    MBwGCiqGSIb3DQEMAQMwDgQIzbak6ugxidwCAggAgIIBwBW6fzhkcHbJ5Z7hp6kykl8lRVGpwGGuvirrdh1sFMoI3oh9z6U/BuY5\
    KVTcy8+J5r0im41c+8P/0UPjccnxVRWWln8mijQQWHFNTus4FeL7d92hjFenxl9tATOwxJ7qXQfHyMUocrFSQAJpFuPa02yObuIZ\
    Vvg995lXed9j//xg0UWrSeenTol6RXsxqxOyi06JejB+uoUhxVrTvqx3lLOy9cUqJcGee5UCYAtFOqkXzbpN4syR4hXRRJZqJrsO\
    ICL78v5Kdkqr244tX9RX3JPAhqfhiT+QaGk6/KVJIZT2bW5qf+cEbSI5cxQ7YFK3jILaRita35XYtidnKX/DnVuR0Lm3QohqLww8\
    uL7FrtDfGAjOLpgrZ2LnyBDD9PYe1a53r+0mm3ejjAehlgMOsnMV3OvYWNAWE6tyO1fpZpHvsKufQt6XwowEzgYwboB/n5rZCJ/i\
    loFtRC5lS32JHY2J9wOFfTKMzDXnLeOKhK1vMnUOFbTCV+l7/4gsbgxwdG1k/wTg1/HJy4fVH/jSwZf42nmQUS3f7kkS978KnxEE\
    3mikxD745PX55rvE16FzK+wOdVnfNtYnCL3QRBeJhO0wggECBgkqhkiG9w0BBwGggfQEgfEwge4wgesGCyqGSIb3DQEMCgECoIG0\
    MIGxMBwGCiqGSIb3DQEMAQMwDgQI+DdFJeWmpVYCAggABIGQkK7NBe6Z8pTEmLOiEJ4R2s0Mnex/j073fcsXNTOp6fm2p7Sjyicj\
    24LduWViqXazoC40EcVPVwl18AkGiILfH+WxPZjfTnUZK4cKurxL4x82PH0ROIgjOgx3zWYQNcoDj/6PJZAUZwviSGArzUe0NWaW\
    TsGAWIlwZS0jKNgQgvKMvXsUJsnBB9SUjqV+WOe/MSUwIwYJKoZIhvcNAQkVMRYEFKcAH2CsY4W1udiaZ6d9vxlj8Ia5MDkwITAJ\
    BgUrDgMCGgUABBTw//In/ZNL32C6wHu+WjwElz81dAQQ1tr5RbbPLDPncgOwBxzNvwICCAA=
    """
}

private final class NeverRuntime: VeilProxyRuntime, @unchecked Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)
    var starts: Int { count.withLock { $0 } }

    func startUnified(relay: VeilRelay, fingerprint: Data, scoresPath: String?) -> Result<VeilStartOutcome, VeilProxyRuntimeError> {
        count.withLock { $0 += 1 }
        return .failure(.networkUnreachable)
    }

    func stop() {}
}
