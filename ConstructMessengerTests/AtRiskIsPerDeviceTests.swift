//
//  AtRiskIsPerDeviceTests.swift
//  ConstructMessengerTests
//
//  A contact with two devices, one of them silent past the signed-prekey limit (todo/283). Until
//  2026-12-29 its mark put "keys aren't fresh" over a chat with a person who was writing, and the
//  hourly upgrade replaced the session with the *other* device, the healthy one, each time.
//

import XCTest
@testable import Construct_Messenger

@MainActor
final class AtRiskIsPerDeviceTests: XCTestCase {

    private let account = "e7a4e3d2-0000-4000-8000-000000000283"
    private let day: UInt64 = 86_400
    private var mine: OrchestratorCore!
    private var devices: [(core: OrchestratorCore, id: String)] = []
    private var coreBefore: OrchestratorCore?
    private var stateBefore: Data?

    override func setUp() async throws {
        try await super.setUp()
        mine = try makeTestDevice().core
        coreBefore = CryptoManager.shared.orchestratorCore
        stateBefore = KeychainManager.shared.loadData(forKey: CryptoManager.orchestratorStateCFEKey)
        CryptoManager.shared.orchestratorCore = mine
        let container = PersistenceController(inMemory: true).container
        LocalRepositories.usePeerDevicesForTesting(CoreDataPeerDeviceStore(container: container))
        LocalRepositories.useContactsForTesting(container)
    }

    override func tearDown() async throws {
        CryptoManager.shared.orchestratorCore = coreBefore
        for device in devices {
            KeychainManager.shared.deleteSession(for: device.id)
            KeychainManager.shared.deleteSessionAtRiskFlag(forDevice: device.id)
        }
        devices = []
        KeychainManager.shared.deleteData(forKey: CryptoManager.orchestratorStateCFEKey)
        if let stateBefore {
            _ = KeychainManager.shared.saveData(
                stateBefore,
                forKey: CryptoManager.orchestratorStateCFEKey,
                accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            )
        }
        LocalRepositories.usePeerDevicesForTesting(nil)
        LocalRepositories.useContactsForTesting(nil)
        try await super.tearDown()
    }

    // MARK: - The banner

    /// Mutation: any marked device is enough.
    func testASilentSecondDeviceDoesNotMakeTheContactAway() throws {
        let phone = try addDevice(), drawer = try addDevice()
        mark(drawer.id)
        XCTAssertFalse(SessionInitializationService.isSessionAtRisk(withPeer: account))
        XCTAssertEqual(SessionInitializationService.atRiskDevices(ofPeer: account), [drawer.id])

        mark(phone.id)
        XCTAssertTrue(SessionInitializationService.isSessionAtRisk(withPeer: account), "none of them is fresh")
    }

    /// Mutation: drop the emptiness check.
    func testAContactWithNoKnownDeviceIsNotAtRisk() {
        XCTAssertFalse(SessionInitializationService.isSessionAtRisk(withPeer: account))
    }

    // MARK: - The upgrade

    /// The defect: the healthy session replaced, the mark left where it was.
    func testTheUpgradeAsksForTheMarkedDeviceAndLeavesTheOther() async throws {
        let phone = try addDevice(), drawer = try addDevice()
        try openSessions()
        mark(drawer.id)
        let phoneEpoch = try XCTUnwrap(CryptoManager.shared.sessionEpoch(for: phone.id))
        let drawerEpoch = try XCTUnwrap(CryptoManager.shared.sessionEpoch(for: drawer.id))

        var asked: [String] = []
        let rekeyed = await upgrade { device, consume in
            asked.append("\(device) \(consume)")
            return try self.bundle(of: device, ageDays: 40)
        }

        XCTAssertEqual(rekeyed, [])
        XCTAssertEqual(asked, ["\(drawer.id) false"], "a look at the timestamp, and no one-time prekey spent")
        XCTAssertEqual(CryptoManager.shared.sessionEpoch(for: phone.id), phoneEpoch)
        XCTAssertEqual(CryptoManager.shared.sessionEpoch(for: drawer.id), drawerEpoch)
        XCTAssertTrue(KeychainManager.shared.loadSessionAtRiskFlag(forDevice: drawer.id))
    }

    func testAMarkedDeviceThatRotatedIsRekeyedAndUnmarked() async throws {
        let phone = try addDevice(), drawer = try addDevice()
        try openSessions()
        mark(drawer.id)
        let phoneEpoch = try XCTUnwrap(CryptoManager.shared.sessionEpoch(for: phone.id))
        let drawerEpoch = try XCTUnwrap(CryptoManager.shared.sessionEpoch(for: drawer.id))

        let rekeyed = await upgrade { device, _ in try self.bundle(of: device) }

        XCTAssertEqual(rekeyed, [drawer.id])
        XCTAssertNotEqual(CryptoManager.shared.sessionEpoch(for: drawer.id), drawerEpoch)
        XCTAssertEqual(CryptoManager.shared.sessionEpoch(for: phone.id), phoneEpoch)
        XCTAssertFalse(KeychainManager.shared.loadSessionAtRiskFlag(forDevice: drawer.id))
    }

    /// The server names a device of its choosing. Mutation: drop the identity check.
    func testABundleOfAnotherDeviceOpensNothing() async throws {
        let phone = try addDevice(), drawer = try addDevice()
        try openSessions()
        mark(drawer.id)
        let phoneEpoch = try XCTUnwrap(CryptoManager.shared.sessionEpoch(for: phone.id))

        let rekeyed = await upgrade { _, _ in try self.bundle(of: phone.id) }

        XCTAssertEqual(rekeyed, [])
        XCTAssertEqual(CryptoManager.shared.sessionEpoch(for: phone.id), phoneEpoch)
        XCTAssertTrue(KeychainManager.shared.loadSessionAtRiskFlag(forDevice: drawer.id))
    }

    /// Mutation: leave the loop at the first device that fails.
    func testADeviceThatDoesNotAnswerDoesNotCostTheOthers() async throws {
        let gone = try addDevice(), back = try addDevice()
        try openSessions()
        mark(gone.id)
        mark(back.id)

        let rekeyed = await upgrade { device, _ in
            if device == gone.id { throw SessionError.peerNotFound }
            return try self.bundle(of: device)
        }

        XCTAssertEqual(rekeyed, [back.id])
    }

    // MARK: - Helpers

    private func mark(_ device: String) {
        KeychainManager.shared.saveSessionAtRiskFlag(forDevice: device)
    }

    private func upgrade(
        fetch: @escaping (String, Bool) async throws -> PublicKeyBundleData
    ) async -> [String] {
        await SessionInitializationService.shared.rekeyAtRiskDevices(
            SessionInitializationService.atRiskDevices(ofPeer: account),
            of: account, now: Date().timeIntervalSince1970, fetch: fetch
        )
    }

    private func addDevice() throws -> (core: OrchestratorCore, id: String) {
        let device = try makeTestDevice()
        devices.append((device.core, device.deviceId))
        _ = try LocalRepositories.peerDevices.record([PeerDeviceRecord(
            deviceId: device.deviceId,
            accountId: account,
            identityKey: Data(try device.core.getRegistrationBundleFields().identityPublic),
            firstSeenAt: Date(timeIntervalSince1970: TimeInterval(devices.count))
        )])
        return (device.core, device.deviceId)
    }

    private func openSessions() throws {
        for device in devices {
            _ = try mine.reopenSession(contactId: device.id, recipientBundle: try device.core.pqxdhTestBundle())
        }
    }

    private func bundle(of device: String, ageDays: UInt64 = 0) throws -> PublicKeyBundleData {
        let core = try XCTUnwrap(devices.first { $0.id == device }).core
        let b = try core.pqxdhTestBundle()
        var data = PublicKeyBundleData(
            userId: account,
            username: "",
            identityPublic: b.identityPublic,
            signedPrekeyPublic: b.signedPrekeyPublic,
            signature: b.signature,
            verifyingKey: b.verifyingKey,
            suiteId: b.suiteId,
            spkUploadedAt: UInt64(Date().timeIntervalSince1970) - ageDays * day,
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
