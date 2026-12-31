//
//  LogRedactionTests.swift
//  ConstructMessengerTests
//
//  A VEIL front's name never reaches a log in the clear (TODO 135,
//  decisions/veil-front-in-logs-is-a-keyed-label.md). The rule is tested as the pure function the
//  log calls; the simulator itself shows names (`LogRedaction.showsNames`), as an Xcode install does.
//

import XCTest
import CryptoKit
@testable import Construct_Messenger

final class LogRedactionTests: XCTestCase {

    private let key = SymmetricKey(data: Data(repeating: 0x42, count: 32))
    private let names: Set<String> = ["front.example.org", "cdn.example.net"]

    private func redact(_ line: String) -> String {
        LogRedaction.redact(line, names: names, key: key)
    }

    func testAFrontNameBecomesItsLabelWhereverItAppears() {
        let label = "front#\(LogRedaction.label("front.example.org", key: key))"
        XCTAssertEqual(redact("veil_start relay=front.example.org:443 ok"), "veil_start relay=\(label):443 ok")
        XCTAssertEqual(redact("TLS to FRONT.example.org failed"), "TLS to \(label) failed",
                       "case does not let a name through")
        XCTAssertFalse(redact("state=veilActive(relay: \"front.example.org:443\")").contains("example.org"),
                       "inside a state description too")
        XCTAssertFalse(redact("sni=cdn.example.net").contains("cdn.example.net"))
    }

    func testOneNameIsOneLabelAndTwoNamesTwo() {
        let a = LogRedaction.label("front.example.org", key: key)
        XCTAssertEqual(a, LogRedaction.label("Front.Example.org", key: key))
        XCTAssertNotEqual(a, LogRedaction.label("cdn.example.net", key: key))
        XCTAssertEqual(a.count, 8, "four bytes, hex")
    }

    /// A bare hash would let a censor hash the few candidates and compare.
    func testTheLabelDependsOnTheDeviceKey() {
        let other = SymmetricKey(data: Data(repeating: 0x43, count: 32))
        XCTAssertNotEqual(LogRedaction.label("front.example.org", key: key),
                          LogRedaction.label("front.example.org", key: other))
    }

    func testAnyIPv4ButLoopbackIsLabelled() {
        let out = redact("dial 203.0.113.7:443 via 127.0.0.1:55001")
        XCTAssertFalse(out.contains("203.0.113.7"))
        XCTAssertTrue(out.contains("ip#"))
        XCTAssertTrue(out.contains("127.0.0.1:55001"), "the local proxy port says nothing about the front")
    }

    func testALineWithNoFrontIsUntouched() {
        XCTAssertEqual(redact("stream connected in 120 ms, version 1.2.3"), "stream connected in 120 ms, version 1.2.3")
    }

    func testRegisteredCandidatesAreTakenByTheirHost() {
        XCTAssertEqual(LogRedaction.host(of: "front.example.org:443"), "front.example.org")
        XCTAssertEqual(LogRedaction.host(of: "Front.Example.org"), "front.example.org")
        XCTAssertNil(LogRedaction.host(of: "127.0.0.1:9050"))
        XCTAssertNil(LogRedaction.host(of: ""))
    }

    /// `[…]:port` is an address too; loopback is not.
    func testABracketedIPv6IsLabelled() {
        let out = redact("dial [2001:db8::7]:443 and [::1]:9050")
        XCTAssertFalse(out.contains("2001:db8"))
        XCTAssertTrue(out.contains("ip#"))
        XCTAssertTrue(out.contains("[::1]:9050"))
        XCTAssertEqual(LogRedaction.host(of: "[2001:DB8::7]:443"), "2001:db8::7")
        XCTAssertNil(LogRedaction.host(of: "[::1]:9050"))
    }

    /// Beta logs leave the phone in a tester's hands. Call sites print whole ids in some fifty
    /// places, and errors from the core bring their own (TODO 455).
    func testAnIdentifierKeepsItsFirstEightCharacters() {
        XCTAssertEqual(redact("userId: 3F2504E0-4F89-41D3-9A0C-0305E82C3301"), "userId: 3F2504E0…")
        XCTAssertEqual(redact("No session with contact: 0123456789abcdef0123456789abcdef, retry"),
                       "No session with contact: 01234567…, retry", "inside an error's text")
        XCTAssertEqual(redact("key=" + String(repeating: "ab", count: 32)), "key=abababab…", "a 32-byte value in hex")
        XCTAssertEqual(redact("key q83vEjRWeJCrze8/NFZ4kKvN+xI0VniQq83vEjRWeJA= bad"), "key q83vEjRW… bad")
        XCTAssertEqual(redact("token=q83vEjRWeJCrze8_NFZ4kKvN-xI0VniQq83vEjRWeJA"), "token=q83vEjRW…", "base64url")
        XCTAssertEqual(redact("a 0123456789abcdef0123456789abcdef b 3f2504e0-4f89-41d3-9a0c-0305e82c3301"),
                       "a 01234567… b 3f2504e0…", "every one in the line")
    }

    /// The rule is for identifiers: what tells one error from another stays.
    func testWhatIsNotAnIdentifierStaysWhole() {
        for line in [
            "NotificationService/RegisterDeviceTokenForAccount failed",
            "kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly",
            "construct_message_queue_v2_migration_finished",
            "core 0.121.0+5337ed46eaef, build 833",
            "device 0123456789abcdef… (31 hex) 0123456789abcdef0123456789abcde",
            "-------------------------------------------",
        ] {
            XCTAssertEqual(redact(line), line)
        }
    }

    /// A veil-config link names its front inside the query (base64url JSON) — hidden whether or
    /// not the front was registered before the line was logged.
    func testAVeilConfigLinkLosesItsQuery() {
        let line = "Received URL Scheme: konstruct://veil-config?d=eyJyZWxheSI6ImZyb250LmV4YW1wbGUub3JnOjQ0MyJ9&v=2 done"
        XCTAssertEqual(LogRedaction.redact(line, names: [], key: key), "Received URL Scheme: konstruct://veil-config?… done")
    }
}
