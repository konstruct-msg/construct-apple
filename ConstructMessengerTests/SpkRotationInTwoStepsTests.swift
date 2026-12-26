//
//  SpkRotationInTwoStepsTests.swift
//  ConstructMessengerTests
//
//  The weekly change of both signed prekeys: saved, then sent, then confirmed, with nothing to undo
//  when the server did not answer (vault todo 449). Until 2026-12-22 a request that failed put the
//  saved keys back under the core, and a key the server had taken was lost with it.
//

import XCTest
@testable import Construct_Messenger

@MainActor
final class SpkRotationInTwoStepsTests: XCTestCase {
    private typealias Request = Shared_Proto_Services_V1_RotateSignedPreKeyRequest
    private typealias Response = Shared_Proto_Services_V1_RotateSignedPreKeyResponse

    private struct ServerSaid: Error { let message: String }

    private struct Records {
        let keys: Data
        let kyber: Data
    }

    /// The disk and the server of one device. Used by one rotation at a time.
    private final class Outside: @unchecked Sendable {
        var disk: Records?
        var diskWorks = true
        /// Each request, with what was on the disk when it left.
        var sent: [(request: Request, disk: Records?)] = []
        var answer: () throws -> Response = { Response() }

        var ports: PreKeyRotationService.Ports {
            .init(
                save: {
                    guard self.diskWorks, let core = CryptoManager.shared.orchestratorCore,
                          let keys = try? core.exportPrivateKeys(),
                          let kyber = try? core.exportKyberPrekeys() else { return false }
                    self.disk = Records(keys: keys, kyber: kyber)
                    return true
                },
                send: { request in
                    self.sent.append((request, self.disk))
                    return try self.answer()
                }
            )
        }
    }

    private static let lastRotation = "construct.spk.lastRotationTimestamp"
    private static let spkUpload = "construct.spk.uploadTimestamp"

    private var keptCore: OrchestratorCore?
    private var keptDates: [String: Any] = [:]
    private var mine: OrchestratorCore!
    private var myId = ""
    private var bundle: BinaryKeyBundle!
    private var outside: Outside!

    override func setUp() async throws {
        keptCore = CryptoManager.shared.orchestratorCore
        for key in [Self.lastRotation, Self.spkUpload] {
            keptDates[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
        (mine, myId) = try makeTestDevice()
        bundle = try mine.pqxdhTestBundle()
        CryptoManager.shared.orchestratorCore = mine
        HybridIdentityService.recordHybridPublished(spkPublic: bundle.signedPrekeyPublic)
        outside = Outside()
    }

    override func tearDown() async throws {
        CryptoManager.shared.orchestratorCore = keptCore
        HybridIdentityService.resetPublishState()
        for key in [Self.lastRotation, Self.spkUpload] {
            UserDefaults.standard.set(keptDates[key], forKey: key)
        }
    }

    private func rotate() async throws {
        try await PreKeyRotationService.shared.performAtomicRotation(
            deviceId: myId, reason: .scheduled, ports: outside.ports
        )
    }

    private func assertRotationFails(line: UInt = #line) async {
        do {
            try await rotate()
            XCTFail("the rotation must not be reported as done", line: line)
        } catch {}
    }

    private var recordedAsDone: Bool { UserDefaults.standard.object(forKey: Self.lastRotation) != nil }

    private func started(from records: Records?) throws -> OrchestratorCore {
        let records = try XCTUnwrap(records)
        let core = try createOrchestratorCoreFromKeys(keysData: records.keys, myUserId: myId)
        try core.importKyberPrekeys(data: records.kyber)
        return core
    }

    /// The bundle of a server that took `request`.
    private func served(_ request: Request) -> BinaryKeyBundle {
        var served = bundle!
        served.signedPrekeyPublic = request.newSignedPreKey.publicKey
        served.signature = request.newSignedPreKey.signature
        served.kyberPreKeyPublic = request.newKyberSignedPreKey.publicKey
        served.kyberPreKeyId = request.newKyberSignedPreKey.keyID
        served.kyberPreKeyCreatedAt = UInt64(request.newKyberSignedPreKey.createdAt)
        served.kyberPreKeySignature = request.newKyberSignedPreKey.signature
        served.kyberPreKeyHybridSignature = request.kyberSignedPreKeyHybridSignature
        return served
    }

    private func firstMessage(to request: Request) throws -> (sender: OrchestratorCore, payload: Data) {
        let (sender, _) = try makeTestDevice()
        _ = try sender.reopenSession(contactId: myId, recipientBundle: served(request))
        return (sender, try sender.encryptToWire(contactId: myId, plaintext: Data("first".utf8)))
    }

    /// The server took the keys, the answer was lost, and the app was closed.
    /// Mutation: send before saving.
    func testAFirstMessageOpensAfterALostAnswerAndARestart() async throws {
        outside.answer = { throw URLError(.networkConnectionLost) }
        await assertRotationFails()

        let left = try XCTUnwrap(outside.sent.first)
        let first = try firstMessage(to: left.request)
        let opened = try started(from: left.disk).pqxdhTestReceive(from: first.sender, first: first.payload)
        XCTAssertEqual(opened.decryptedMessage, Data("first".utf8))
    }

    /// No answer: the same core goes on, offers the key the server may still serve, and opens what
    /// is written to the new one. Mutation: build the core again from the Keychain on a failure.
    func testTheCoreGoesOnAfterALostAnswer() async throws {
        outside.answer = { throw URLError(.networkConnectionLost) }
        await assertRotationFails()

        XCTAssertTrue(CryptoManager.shared.orchestratorCore === mine)
        XCTAssertEqual(try CryptoManager.shared.localBundlePublicKeys().signedPrekeyPublic, bundle.signedPrekeyPublic)
        let first = try firstMessage(to: XCTUnwrap(outside.sent.first).request)
        let opened = try mine.pqxdhTestReceive(from: first.sender, first: first.payload)
        XCTAssertEqual(opened.decryptedMessage, Data("first".utf8))
    }

    /// Mutations: roll the Kyber key back on any failure; do not commit.
    func testTheNextAttemptSendsTheSameKeysAndConfirmsThem() async throws {
        outside.answer = { throw URLError(.networkConnectionLost) }
        await assertRotationFails()
        XCTAssertFalse(recordedAsDone)
        outside.answer = { Response() }
        try await rotate()
        XCTAssertTrue(recordedAsDone)

        XCTAssertEqual(outside.sent.count, 2)
        let (first, second) = (outside.sent[0].request, outside.sent[1].request)
        XCTAssertEqual(first.newSignedPreKey.publicKey, second.newSignedPreKey.publicKey)
        XCTAssertEqual(first.newKyberSignedPreKey.publicKey, second.newKyberSignedPreKey.publicKey)
        // Both halves of what is on the disk now are confirmed.
        let core = try started(from: outside.disk)
        XCTAssertEqual(try core.getRegistrationBundleFields().signedPrekeyPublic, first.newSignedPreKey.publicKey)
        XCTAssertEqual(try core.currentKyberSpkUpload()?.keyId, first.newKyberSignedPreKey.keyID)
    }

    /// Mutation: do not look at what the first save answered.
    func testKeysThatWereNotSavedAreNotSent() async throws {
        outside.diskWorks = false
        await assertRotationFails()
        XCTAssertTrue(outside.sent.isEmpty)
    }

    /// Mutation: do not look at what the save after the answer said.
    func testARotationThatWasNotSavedIsNotDone() async throws {
        let outside = outside!
        outside.answer = {
            outside.diskWorks = false
            return Response()
        }
        await assertRotationFails()
        XCTAssertFalse(recordedAsDone)
    }

    /// The server refused the Kyber key itself: a new one next time, the classic one stays.
    /// Mutation: never roll the Kyber key back.
    func testARefusedKyberKeyIsReplacedAlone() async throws {
        outside.answer = { throw ServerSaid(message: "Kyber SPK rotation failed: too old") }
        await assertRotationFails()
        await assertRotationFails()

        let (first, second) = (outside.sent[0].request, outside.sent[1].request)
        XCTAssertEqual(first.newSignedPreKey.publicKey, second.newSignedPreKey.publicKey)
        XCTAssertNotEqual(first.newKyberSignedPreKey.publicKey, second.newKyberSignedPreKey.publicKey)
    }

    /// The server could not check the hybrid signature: the same keys go once more without it.
    /// Mutation: send the hybrid signatures whatever the caller asked.
    func testARefusedHybridSignatureIsLeftOutOfTheSecondRequest() async throws {
        outside.answer = { throw ServerSaid(message: "SPK hybrid signature verification failed") }
        await assertRotationFails()

        XCTAssertEqual(outside.sent.count, 2)
        let (first, second) = (outside.sent[0].request, outside.sent[1].request)
        XCTAssertFalse(first.signedPreKeyHybridSignature.isEmpty)
        XCTAssertTrue(second.signedPreKeyHybridSignature.isEmpty)
        XCTAssertEqual(first.newSignedPreKey.publicKey, second.newSignedPreKey.publicKey)
    }
}
