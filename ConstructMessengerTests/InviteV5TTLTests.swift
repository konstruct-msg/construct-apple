//
//  InviteV5TTLTests.swift
//  ConstructMessengerTests
//
//  Created 2026-08-16.
//

import XCTest
@testable import Construct_Messenger

/// v5, the only invite version: a signed per-invite TTL and a signed account address.
///
/// The format and its checks are the core's since 0.88 (`invite.rs`, tested against
/// `knst_invite.json` there); these check what crosses the bridge, and what stays here: the
/// mapping into `AcceptInvite`, the QR sitting and the journal.
///
/// The quiet failure: a field dropped between decode and the server, or between decode and the
/// contact. `addr` is the worst case — dropped, nothing fails at all: the contact is simply
/// written to by the server-assigned id forever.
final class InviteV5TTLTests: XCTestCase {

    private let jti  = "550e8400-e29b-41d4-a716-446655440000"
    private let user = "14f28d31-1234-4abc-8def-0123456789ab"
    private let dev  = "4e1f9dbe209c1bedb33ee32dda5a28f0"
    private let ts: Int64 = 1_738_156_800
    private let addr = Data(repeating: 0xAB, count: 32)

    private func invite(v: UInt8 = 5, ttl: UInt32 = 300, un: String? = "alice", addr: Data? = nil) -> Invite {
        Invite(
            v: v,
            jti: jti,
            uuid: user,
            deviceId: dev,
            server: "konstruct.cc",
            ts: ts,
            sig: Data(repeating: 0xCD, count: 64),
            un: un,
            ttl: ttl,
            addr: addr ?? self.addr
        )
    }

    // MARK: - The canonical string

    /// Must match `InviteToken::canonical_string` in crypto-agility. Spelled out literally
    /// rather than derived.
    func testCanonicalEndsWithTTLThenAddress() throws {
        XCTAssertEqual(
            try inviteCanonical(invite: invite()),
            "5|\(jti)|\(user)|\(dev)|konstruct.cc|\(ts)|alice|300|" + String(repeating: "ab", count: 32)
        )
    }

    func testCanonicalKeepsTheEmptyUsernameSlot() throws {
        let c = try inviteCanonical(invite: invite(un: nil))
        XCTAssertTrue(c.hasPrefix("5|\(jti)|\(user)|\(dev)|konstruct.cc|\(ts)||300|"))
    }

    /// The address is signed: two invites that differ only in it sign different bytes.
    func testTheAddressIsSigned() throws {
        XCTAssertNotEqual(
            try inviteCanonical(invite: invite()),
            try inviteCanonical(invite: invite(addr: Data(repeating: 0xCD, count: 32)))
        )
    }

    /// Every other version is refused, older and newer alike; a newer one says so.
    func testOnlyV5ProducesACanonicalString() {
        for v: UInt8 in [1, 2, 3, 4, 6] {
            XCTAssertThrowsError(try inviteCanonical(invite: invite(v: v))) { error in
                if v > 5 {
                    guard case InviteError.NewerVersion = error else { return XCTFail("v\(v): \(error)") }
                } else {
                    guard case InviteError.Malformed = error else { return XCTFail("v\(v): \(error)") }
                }
            }
        }
    }

    // MARK: - Life

    /// The core's floor is the server's: below one minute is refused before it is signed.
    func testTTLBelowTheFloorIsRefused() {
        XCTAssertThrowsError(try inviteEncode(invite: invite(ttl: 59)))
        XCTAssertNoThrow(try inviteEncode(invite: invite(ttl: 60)))
    }

    /// An overshoot is clamped, not rejected: refusing it here while the server
    /// accepts-and-clamps would make the two disagree about the same token.
    func testATTLAboveTheServerMaximumIsAcceptedAndClamped() throws {
        let overshoot = UInt32(InviteConfig.ttlSeconds) + 10_000
        XCTAssertNoThrow(try inviteEncode(invite: invite(ttl: overshoot)))
        XCTAssertEqual(inviteExpiresAt(invite: invite(ttl: overshoot)) - ts, Int64(InviteConfig.ttlSeconds))
    }

    /// iOS judged every invite by the twelve-hour link life until construct-core 0.88: a QR
    /// expired five minutes ago still verified here and failed at the server instead.
    func testAnInviteLivesForItsStatedTTL() throws {
        let qr = invite(ttl: 300)
        XCTAssertEqual(inviteExpiresAt(invite: qr) - ts, 300)
        XCTAssertNoThrow(try inviteCheckTime(invite: qr, nowS: ts + 300))
        XCTAssertThrowsError(try inviteCheckTime(invite: qr, nowS: ts + 301)) { error in
            guard case InviteError.Expired = error else { return XCTFail("\(error)") }
        }
    }

    func testAnAddressThatIsNotAKeyIsRefused() {
        for count in [0, 31, 33] {
            XCTAssertThrowsError(try inviteEncode(invite: invite(addr: Data(repeating: 1, count: count))))
        }
    }

    // MARK: - The binary container

    func testBinaryRoundTripCarriesTTLAndAddress() throws {
        let original = invite()
        XCTAssertEqual(try inviteDecode(data: try inviteEncode(invite: original)), original)
    }

    func testBinarySurvivesTheTextBoundary() throws {
        let original = invite()
        XCTAssertEqual(try inviteParse(text: try inviteText(invite: original)), original)
        XCTAssertEqual(try inviteParse(text: "konstruct://add?invite=\(try inviteText(invite: original))"), original)
    }

    // MARK: - QR sitting

    /// The number that makes the QR's own TTL worth having: live codes in a sitting are
    /// TTL/rotation. At twelve hours that is 1440 and bulk revocation is unusable; at five
    /// minutes it is ten.
    func testAQRSittingStaysSmall() {
        let codes = Double(InviteConfig.qrTTLSeconds) / InviteConfig.qrRotateIntervalSeconds
        XCTAssertLessThanOrEqual(codes, 20)
        XCTAssertGreaterThanOrEqual(
            codes, 2,
            "a sitting must outlive at least one rotation, or a scanner one beat behind fails"
        )
    }

    func testQRTTLIsShorterThanTheLinkTTL() {
        XCTAssertLessThan(TimeInterval(InviteConfig.qrTTLSeconds), InviteConfig.ttlSeconds)
    }

    // MARK: - The redeem boundary

    /// Every field the server rebuilds its canonical string from, checked across the
    /// AcceptInvite mapping — whichever goes missing produces a signature the server rejects
    /// and this device accepts. `addr` is also the field the server checks against the
    /// account's recovery key.
    ///
    /// Mutation: drop `token.addr = invite.addr` from `protoToken` — this reddens.
    func testEveryCanonicalFieldSurvivesTheAcceptInviteMapping() {
        let source = invite()
        let token = LinkParser.protoToken(from: source)

        XCTAssertEqual(token.v, 5)
        XCTAssertEqual(token.jti, source.jti)
        XCTAssertEqual(token.uuid, source.uuid)
        XCTAssertEqual(token.deviceID, source.deviceId)
        XCTAssertEqual(token.server, source.server)
        XCTAssertEqual(token.ts, source.ts)
        XCTAssertEqual(token.un, source.un)
        XCTAssertEqual(token.sig, source.sig.base64EncodedString(), "the proto carries the signature in base64")
        XCTAssertEqual(token.ttl, 300)
        XCTAssertEqual(token.addr, source.addr)
        XCTAssertTrue(token.ephPub.isEmpty, "the server refuses a v5 that carries one")
    }

    // MARK: - The journal

    func testAJournalledMintExpiresOnItsOwnTTLNotTheGlobalOne() {
        let now = Date()
        let qr = InviteIssuance.Mint(jti: "qr", at: now.addingTimeInterval(-600), ttl: 300)
        let link = InviteIssuance.Mint(jti: "link", at: now.addingTimeInterval(-600), ttl: nil)
        XCTAssertFalse(qr.isLive(at: now), "ten minutes is past a five-minute code")
        XCTAssertTrue(link.isLive(at: now), "and nowhere near a twelve-hour one")
    }

    /// Entries written before every invite stated a TTL decode with none and keep the life
    /// they had, so the stored journal needs no migration.
    func testAJournalWrittenBeforeV5StillDecodes() throws {
        let legacy = Data(#"[{"id":"\#(UUID().uuidString)","kind":"link","mints":[{"jti":"old","at":0}]}]"#.utf8)
        let acts = try JSONDecoder().decode([InviteIssuance].self, from: legacy)
        XCTAssertEqual(acts.first?.mints.first?.ttl, nil)
        XCTAssertEqual(acts.first?.mints.first?.livesFor, InviteConfig.ttlSeconds)
    }

    /// An act holding codes with different lives expires with the last one to die, which is
    /// not the same as the latest timestamp once a short code can be minted after a long one.
    func testAnActExpiresWithItsLongestLivedCode() {
        let start = Date()
        let act = InviteIssuance(kind: .qrSession, mints: [
            InviteIssuance.Mint(jti: "long",  at: start, ttl: nil),
            InviteIssuance.Mint(jti: "short", at: start.addingTimeInterval(60), ttl: 300),
        ])
        XCTAssertEqual(
            act.expiresAt().timeIntervalSince1970,
            start.addingTimeInterval(InviteConfig.ttlSeconds).timeIntervalSince1970,
            accuracy: 0.001
        )
    }
}
