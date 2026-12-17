//
//  OpenedSessionSurvivesARestartTests.swift
//  Construct Messenger
//
//  A session that was just opened is still there after the app is restarted, with nothing sent or
//  received in between. Real cores, real keys, the real Keychain.
//
//  2026-12-10, two-simulator stand: a sibling's first copy opened a session, the app was ended,
//  and the next launch refused it (`SESSION_PREDATES_ENVELOPE: … has no envelope keys`) and
//  deleted it. The one-time key was spent by then, so no later copy opened either.
//

import XCTest
@testable import Construct_Messenger

@MainActor
final class OpenedSessionSurvivesARestartTests: XCTestCase {
    private let me = "e7a4e3d2-0000-4000-8000-0000000000ca"

    private var mine: OrchestratorCore!
    private var mineId = ""
    private var peer: OrchestratorCore!
    private var peerId = ""
    private var coreBefore: OrchestratorCore?
    private var stateBefore: Data?
    private var trustedBefore: Data?

    override func setUp() async throws {
        try await super.setUp()
        (mine, mineId) = try makeTestDevice()
        (peer, peerId) = try makeTestDevice()
        coreBefore = CryptoManager.shared.orchestratorCore
        CryptoManager.shared.orchestratorCore = mine
        // What an earlier run left here must not stand in for the save under test.
        stateBefore = KeychainManager.shared.loadData(forKey: CryptoManager.orchestratorStateCFEKey)
        KeychainManager.shared.deleteData(forKey: CryptoManager.orchestratorStateCFEKey)
        trustedBefore = UserDefaults.standard.data(forKey: VeilCertFetcher.cachedBundleSigningKeyKey)
        UserDefaults.standard.set(TestCertificateServer.shared.verifyingKey, forKey: VeilCertFetcher.cachedBundleSigningKeyKey)
    }

    override func tearDown() async throws {
        CryptoManager.shared.orchestratorCore = coreBefore
        KeychainManager.shared.deleteSession(for: peerId)
        KeychainManager.shared.deleteData(forKey: CryptoManager.orchestratorStateCFEKey)
        if let stateBefore {
            _ = KeychainManager.shared.saveData(
                stateBefore,
                forKey: CryptoManager.orchestratorStateCFEKey,
                accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            )
        }
        UserDefaults.standard.set(trustedBefore, forKey: VeilCertFetcher.cachedBundleSigningKeyKey)
        try await super.tearDown()
    }

    /// The copy a sibling opens with, opened from the core's queue as `SessionCoordinator` opens it.
    /// The core's own save actions have to carry the orchestrator state, not the session alone.
    func testASessionOpenedFromASiblingsCopyReadsTheNextCopyAfterARestart() throws {
        _ = try peer.initSession(contactId: mineId, recipientBundle: try mine.pqxdhTestBundle())
        let frame = ChunkedMessageCodec.frameWhole(Data("first".utf8), contentType: 1, messageId: UUID())
        let first = try copy(try peer.encryptToWire(contactId: mineId, plaintext: frame))
        var queued = try CryptoManager.shared.handleOrchestratorEvent(.messageReceived(
            messageId: first.id, from: peerId, data: first.rawPayload,
            senderCertificate: first.senderCertificate, envelopeSession: nil
        ))
        if queued.contains(.checkAckInDb(messageId: first.id)) {
            queued = try CryptoManager.shared.handleOrchestratorEvent(.ackDbResult(messageId: first.id, isProcessed: false))
        }
        SessionActionExecutor.shared.execute(queued)
        let opened = try XCTUnwrap(CryptoManager.shared.openReceiving(device: peerId))
        XCTAssertEqual(opened.openedDevice, peerId)
        SessionActionExecutor.shared.execute(opened.actions)

        let restarted = try restart()

        XCTAssertTrue(CryptoManager.shared.restoreSession(for: peerId), "refused and deleted at launch")
        let next = try peer.encryptToWire(contactId: mineId, plaintext: Data("next".utf8))
        XCTAssertEqual(
            try restarted.decryptWirePayload(contactId: peerId, wirePayload: next).plaintext,
            Data("next".utf8)
        )
    }

    /// The other side of an open: the bundle was fetched and the session built, and the app ended
    /// before the message it was built for went out.
    func testASessionWeOpenedCanBeWrittenOnAfterARestart() throws {
        try CryptoManager.shared.initializeSession(for: "account", bundle: try published(peer))
        XCTAssertTrue(mine.hasSession(contactId: peerId))

        let restarted = try restart()

        XCTAssertTrue(CryptoManager.shared.restoreSession(for: peerId), "refused and deleted at launch")
        let first = try restarted.encryptToWire(contactId: peerId, plaintext: Data("hello".utf8))
        XCTAssertEqual(
            try peer.pqxdhTestReceive(from: restarted, first: first).decryptedMessage,
            Data("hello".utf8)
        )
    }

    // MARK: - Helpers

    /// What a launch does: the core from its keys, the orchestrator state, then the sessions.
    private func restart() throws -> OrchestratorCore {
        let core = try createOrchestratorCoreFromKeys(keysData: try mine.exportPrivateKeys(), myUserId: mineId)
        CryptoManager.shared.loadOrchestratorStateCFE(into: core)
        CryptoManager.shared.orchestratorCore = core
        XCTAssertFalse(core.hasSession(contactId: peerId), "the control: nothing is held before the restore")
        return core
    }

    private func copy(_ wire: Data) throws -> ChatMessage {
        let certificate = try TestCertificateServer.shared.certificate(for: peer, account: me)
        return ChatMessage(
            id: UUID().uuidString,
            from: me,
            to: me,
            timestamp: UInt64(Date().timeIntervalSince1970),
            contentType: Shared_Proto_Core_V1_ContentType.senderSync.byte,
            senderDeviceId: certificate.deviceId,
            senderCertificate: certificate,
            rawPayload: wire
        )
    }

    private func published(_ device: OrchestratorCore) throws -> PublicKeyBundleData {
        let b = try device.pqxdhTestBundle()
        var data = PublicKeyBundleData(
            userId: "account",
            username: "",
            identityPublic: b.identityPublic,
            signedPrekeyPublic: b.signedPrekeyPublic,
            signature: b.signature,
            verifyingKey: b.verifyingKey,
            suiteId: b.suiteId,
            spkUploadedAt: b.spkUploadedAt,
            spkRotationEpoch: b.spkRotationEpoch,
            kyberSpkUploadedAt: b.kyberSpkUploadedAt,
            kyberSpkRotationEpoch: b.kyberSpkRotationEpoch
        )
        data.kyberPreKeyPublic = b.kyberPreKeyPublic
        data.kyberPreKeyId = b.kyberPreKeyId
        data.kyberPreKeyCreatedAt = b.kyberPreKeyCreatedAt
        data.kyberPreKeySignature = b.kyberPreKeySignature
        data.kyberPreKeyHybridSignature = b.kyberPreKeyHybridSignature
        data.hybridIdentityKey = b.hybridIdentityKey
        data.hybridIdentitySignature = b.hybridIdentitySignature
        return data
    }
}
