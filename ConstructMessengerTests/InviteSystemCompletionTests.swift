//
//  InviteSystemCompletionTests.swift
//  ConstructMessengerTests
//
//  Closing coverage for INVITE_SYSTEM_IMPROVEMENT_PLAN implementable surface:
//  v5 codec, fingerprint, TOFU pin, call gate, config.
//

import XCTest
import CoreData
import CryptoKit
@testable import Construct_Messenger

@MainActor
final class InviteSystemCompletionTests: XCTestCase {

    // MARK: - Fixtures

    private var container: NSPersistentContainer!

    override func setUp() async throws {
        try await super.setUp()
        container = PersistenceController(inMemory: true).container
        LocalRepositories.useContactsForTesting(container)
    }

    override func tearDown() async throws {
        LocalRepositories.useContactsForTesting(nil)
        container = nil
        try await super.tearDown()
    }

    private func validSig() -> Data {
        Data(repeating: 0xCD, count: 64)
    }

    private func sampleV5(un: String? = nil, ts: Int64 = 1_738_156_800) -> Invite {
        Invite(
            v: 5,
            jti: "550e8400-e29b-41d4-a716-446655440000",
            uuid: "14f28d31-1234-4abc-8def-0123456789ab",
            deviceId: "4e1f9dbe209c1bedb33ee32dda5a28f0",
            server: "konstruct.cc",
            ts: ts,
            sig: validSig(),
            un: un,
            ttl: UInt32(InviteConfig.ttlSeconds),
            addr: Data(repeating: 0x5A, count: AccountAddress.length)
        )
    }

    // MARK: - Config / version

    /// `ttlDescription` is interpolated straight into user-facing copy ("Одноразовая
    /// ссылка, действует %@"). `DateComponentsFormatter.string(from:)` returns an
    /// Optional, and the `?? ""` behind it would turn a nil into a sentence that just
    /// stops — visible to the user, invisible to the compiler.
    ///
    /// NOT COVERED: MultiInviteView itself. That every tap of [ещё одна] yields a
    /// *distinct* invite rests on `UUID()` inside `InviteGenerator.generate`, which needs
    /// a signing key from `CryptoManager.shared.orchestratorCore` and so cannot be reached
    /// from here. On device the answer is five different `jti=` prefixes in the
    /// "Generated invite v4" log lines.
    func testTTLDescriptionIsNeverEmpty() {
        XCTAssertFalse(
            InviteConfig.ttlDescription.isEmpty,
            "UI copy interpolates this — an empty value ships a sentence with a hole in it."
        )
    }

    /// Rotation is what makes "show my QR to several people" work: an invite is burned by
    /// its first redeemer and the sender never learns it happened, so the second scanner of
    /// a static code is told the invite is already used.
    ///
    /// It was deleted on 2026-08-13 alongside the TTL change, on the reasoning that at 12
    /// hours each rotation mints another long-lived capability. That traded a working
    /// scenario for a threat that does not scale — a screenshot captures one code either
    /// way. [[decisions/invite-two-modes-deferred]] had already recorded rotation as
    /// load-bearing for personal-invite mode. Restored the same day; this test exists so
    /// the next person to find it wasteful reads the reason first.
    func testQRRotatesFastEnoughForSequentialScanners() {
        XCTAssertGreaterThan(InviteConfig.qrRotateIntervalSeconds, 0, "Rotation removed — the second person to scan the same screen will be told the invite is already used.")
        XCTAssertLessThanOrEqual(
            InviteConfig.qrRotateIntervalSeconds, 60,
            "Rotation slower than a minute stops covering the case it exists for: people scanning one after another."
        )
        XCTAssertLessThan(InviteConfig.qrRotateIntervalSeconds, InviteConfig.ttlSeconds)
    }

    /// The invite TTL has three carriers: this constant, `INVITE_TTL_SECONDS` in
    /// construct-server (`crates/crypto-agility/src/invites.rs`), and the burn-row
    /// retention derived from it. They are two languages in two repositories, so no
    /// build can compare them.
    ///
    /// This is therefore a **ratchet, not a proof**. It fails when the client number
    /// moves, and its message is the instruction to move the other two. It CANNOT tell
    /// you the server was redeployed with the new value — the symptom of that gap is a
    /// redeem rejected as "expired" on a link the sender's app still shows as live, and
    /// the only place that answer exists is the identity-service log line
    /// `Invite validation failed … error=Expired`.
    ///
    /// 2026-08-13: 300 → 43200. Five minutes meant a copied link expired in the
    /// clipboard before the recipient opened it; the QR, rotated every 30s and scanned
    /// on the spot, never hit it. That asymmetry read as "links are broken".
    func testInviteTTLMatchesServerConstant() {
        XCTAssertEqual(
            InviteConfig.ttlSeconds, 43_200,
            "Client invite TTL changed. construct-server INVITE_TTL_SECONDS (and the "
                + "INVITE_BURN_RETENTION_SECONDS derived from it) must move with it — the "
                + "server checks expiry first, so a client-only change is invisible."
        )
    }

    /// Guards the arithmetic in `isExpired`, not the policy: a sign error or a
    /// seconds/minutes mixup inside it survives the pin above, because that one only
    /// compares the constant to itself.
    ///
    /// The second half is the case that must NOT fire. A rule that expires invites can
    /// misfire, and rejecting a still-valid invite is worse than the bug it fixes: the
    /// sender sees a live code and the recipient is told to ask for a new one.
    func testInviteIsLiveJustInsideTTLAndDeadJustOutside() {
        let now = Date().timeIntervalSince1970

        let almostExpired = sampleV5(ts: Int64(now - InviteConfig.ttlSeconds + 60))
        XCTAssertNoThrow(
            try inviteCheckTime(invite: almostExpired, nowS: Int64(now)),
            "An invite one minute short of the TTL is still live — rejecting it strands a "
                + "sender whose code is visibly counting down."
        )

        let justExpired = sampleV5(ts: Int64(now - InviteConfig.ttlSeconds - 60))
        XCTAssertThrowsError(try inviteCheckTime(invite: justExpired, nowS: Int64(now)))
    }

    // MARK: - Validate

    func testRejectsBadDeviceId() {
        let base = sampleV5()
        let invite = Invite(
            v: base.v, jti: base.jti, uuid: base.uuid, deviceId: "not-hex", server: base.server,
            ts: base.ts, sig: base.sig, un: nil, ttl: base.ttl, addr: base.addr
        )
        XCTAssertThrowsError(try inviteEncode(invite: invite))
    }

    func testExpiry() {
        let now = Int64(Date().timeIntervalSince1970)
        let past = sampleV5(ts: 1_000_000_000) // 2001
        XCTAssertThrowsError(try inviteCheckTime(invite: past, nowS: now))
        let fresh = sampleV5(ts: now)
        XCTAssertNoThrow(try inviteCheckTime(invite: fresh, nowS: now))
    }

    // MARK: - Binary

    func testBase64URLRoundTripStableCanonical() throws {
        let original = sampleV5(un: "carol")
        let wire = try inviteText(invite: original)
        XCTAssertFalse(wire.contains("+"))
        XCTAssertFalse(wire.contains("/"))
        XCTAssertFalse(wire.contains("="))
        let decoded = try inviteParse(text: wire)
        XCTAssertEqual(try inviteCanonical(invite: decoded), try inviteCanonical(invite: original))
    }

    /// The base64(JSON) form belonged to v1–v3 and is gone; only the compact binary decodes.
    func testJSONIsNotAnInvite() {
        let json = Data(#"{"v":5,"jti":"550e8400-e29b-41d4-a716-446655440000"}"#.utf8)
        XCTAssertThrowsError(try inviteDecode(data: json))
    }

    func testTruncatedBinaryFails() {
        let bytes = try! inviteEncode(invite: sampleV5()).prefix(10)
        XCTAssertThrowsError(try inviteDecode(data: Data(bytes)))
    }

    // MARK: - Identity fingerprint (thread 5.3)

    func testFingerprintFormat() {
        let key = Data(repeating: 0x42, count: 32)
        let fp = IdentityFingerprint.short(from: key)
        XCTAssertNotNil(fp)
        // 4 groups of 4 hex chars
        let parts = fp!.split(separator: " ").map(String.init)
        XCTAssertEqual(parts.count, 4)
        for p in parts {
            XCTAssertEqual(p.count, 4)
            XCTAssertEqual(p, p.uppercased())
        }
    }

    func testFingerprintDeterministicAndDiffers() {
        let a = Data(repeating: 0x01, count: 32)
        let b = Data(repeating: 0x02, count: 32)
        XCTAssertEqual(IdentityFingerprint.short(from: a), IdentityFingerprint.short(from: a))
        XCTAssertNotEqual(IdentityFingerprint.short(from: a), IdentityFingerprint.short(from: b))
    }

    func testFingerprintEmptyKey() {
        XCTAssertNil(IdentityFingerprint.short(from: Data()))
    }

    func testFingerprintCompact() {
        let key = Data(repeating: 0xAA, count: 32)
        let compact = IdentityFingerprint.compact(from: key)
        XCTAssertEqual(compact?.count, 16)
        XCTAssertFalse(compact!.contains(" "))
    }

    // MARK: - Safety number (two-party)

    /// The view's own implementation was deleted on 2026-08-27; this now exercises the core's,
    /// which is the only one. Shape and symmetry stay here; the values live in
    /// `SafetyNumberConformanceTests` against the cross-client vectors.
    func testSafetyNumberSymmetric() {
        let a = "4e1f9dbe209c1bedb33ee32dda5a28f0"
        let b = "abcdef0123456789abcdef0123456789"
        let ab = computeSafetyNumber(myDeviceId: a, theirDeviceId: b)
        let ba = computeSafetyNumber(myDeviceId: b, theirDeviceId: a)
        XCTAssertEqual(ab, ba)
        XCTAssertNotNil(ab)
        // 12 groups of 5 digits
        let groups = (ab ?? "").split(separator: " ")
        XCTAssertEqual(groups.count, 12)
    }

    // MARK: - ContactPolicy / TOFU pin

    // `testPinThenChangeMarksKeyChanged` stood here until 2026-09-29: a second invite key is a
    // device of the account, not a key change — `ContactTrustAlertTests`.

    func testApplyInviteRedeemSetsContactAndPin() throws {
        let id = "14f28d31-bbbb-4abc-8def-0123456789ab"
        let key = Data(repeating: 0x33, count: 32)
        let info = ContactInfo(
            userId: id,
            deviceId: "4e1f9dbe209c1bedb33ee32dda5a28f0",
            username: id, // placeholder → should not store as username
            isDynamic: true,
            identityPublicKey: key,
            accountAddress: Data(repeating: 0x5A, count: AccountAddress.length)
        )
        let user = try ContactLinkService.shared.applyInviteRedeem(info)
        XCTAssertTrue(user.isContact)
        XCTAssertEqual(user.knownIdentityKey, key)
        XCTAssertEqual(user.accountAddress, Data(repeating: 0x5A, count: AccountAddress.length))
        // Username placeholder stripped
        XCTAssertTrue(user.username.isEmpty || user.username != id)
    }

    func testCallableContactAfterRedeem() throws {
        let id = "14f28d31-cccc-4abc-8def-0123456789ab"
        let info = ContactInfo(
            userId: id,
            deviceId: nil,
            username: "dave",
            isDynamic: true,
            identityPublicKey: Data(repeating: 0x44, count: 32),
            accountAddress: nil
        )
        _ = try ContactLinkService.shared.applyInviteRedeem(info)
        XCTAssertTrue(ContactPolicy.isCallableContact(id))
    }

    // MARK: - Latin-1 QR recovery + magic

    func testCompactBinaryMagicIsCIv1() throws {
        let data = try inviteEncode(invite: sampleV5())
        XCTAssertEqual(Data(data.prefix(4)), Data("CIv1".utf8))
    }

    func testLatin1RoundTripPreservesMagic() throws {
        let binary = try inviteEncode(invite: sampleV5())
        let latin1 = String(binary.map { Character(UnicodeScalar($0)) })
        let recovered = InviteBinaryCodec.dataFromLatin1QRString(latin1)
        XCTAssertEqual(recovered, binary)
    }
}
