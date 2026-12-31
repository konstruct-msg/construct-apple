import XCTest
@testable import Construct_Messenger

/// What this app hands out: a QR with our username, a link without it (construct-docs TODO 95). A
/// link passes through other messengers, whose previews and scanners keep it in their logs, and the
/// name would tie it to a person. The rule is the core's; these check that each artifact asks for
/// its own. Real core.
@MainActor
final class InviteMintTests: XCTestCase {
    private let account = "14f28d31-1234-4abc-8def-0123456789ab"
    private var core: OrchestratorCore!
    private var deviceId = ""
    private var coreBefore: OrchestratorCore?
    private let generator = InviteGenerator(accountAddress: { Data(repeating: 0xAB, count: 32) })

    override func setUp() async throws {
        try await super.setUp()
        (core, deviceId) = try makeTestDevice()
        coreBefore = CryptoManager.shared.orchestratorCore
        CryptoManager.shared.orchestratorCore = core
    }

    override func tearDown() async throws {
        CryptoManager.shared.orchestratorCore = coreBefore
        try await super.tearDown()
    }

    /// Mutation: mint the QR as a link — the name is gone and the life is twelve hours.
    func testAQRCarriesTheUsernameAndLivesForMinutes() throws {
        let minted = try generator.generateQRBinary(userId: account, username: "alice", server: "konstruct.cc")
        let invite = try inviteDecode(data: minted.artifact)
        XCTAssertEqual(invite.un, "alice")
        XCTAssertEqual(minted.ttl, InviteConfig.qrTTLSeconds)
        XCTAssertEqual(invite.ttl, minted.ttl, "the journal is told the life the invite states")
        XCTAssertEqual(invite.jti, minted.jti)
        try verifies(invite)
    }

    /// Mutation: mint the link as a QR with the username — this reddens.
    func testALinkCarriesNoUsernameAndLivesForHours() throws {
        let minted = try generator.generateLink(userId: account, server: "konstruct.cc")
        XCTAssertTrue(minted.artifact.hasPrefix("https://konstruct.cc/"), minted.artifact)
        let invite = try inviteParse(text: minted.artifact)
        XCTAssertNil(invite.un)
        XCTAssertEqual(TimeInterval(minted.ttl), InviteConfig.ttlSeconds)
        XCTAssertEqual(invite.jti, minted.jti)
        try verifies(invite)
    }

    /// An invite somebody else redeems: the fields are covered by this device's signature.
    private func verifies(_ invite: Invite) throws {
        XCTAssertEqual(invite.deviceId, deviceId)
        let keys = try core.getRegistrationBundleFields()
        let now = Int64(Date().timeIntervalSince1970)
        try inviteVerify(invite: invite, verifyingKey: keys.verifyingKey, identityPublic: keys.identityPublic, nowS: now)
        var forged = invite
        forged.addr = Data(repeating: 0xCD, count: 32)
        XCTAssertThrowsError(try inviteVerify(invite: forged, verifyingKey: keys.verifyingKey, identityPublic: keys.identityPublic, nowS: now))
    }
}
