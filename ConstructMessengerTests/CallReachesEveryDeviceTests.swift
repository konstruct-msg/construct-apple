//
//  CallReachesEveryDeviceTests.swift
//  ConstructMessengerTests
//
//  A call rings every device of the person, the one linked since our last message included
//  (todo/405). 2026-12-10: two people, an iPhone and a Mac each; a call either way rang the iPhone
//  alone — `Offer goes to 1 device(s)` — because the caller neither asked for the set nor had a
//  session with the Mac.
//

import XCTest
@testable import Construct_Messenger

@MainActor
final class CallReachesEveryDeviceTests: XCTestCase {

    // MARK: - What a call does before its offer

    private func steps(holdsSession: Bool, waitFails: Bool = false) async -> [String] {
        var steps: [String] = []
        do {
            try await CallManager.shared.prepareOfferDevices(
                for: "peer",
                ask: { steps.append("ask \($0)") },
                holdsSession: { _ in holdsSession },
                waitForSession: {
                    steps.append("wait \($0)")
                    if waitFails { throw CryptoManagerError.sessionNotFound }
                },
                openMissing: { steps.append("open \($0)") }
            )
        } catch {
            steps.append("failed")
        }
        return steps
    }

    func testACallAsksForTheDevicesThenOpensTheMissingSessions() async {
        let steps = await steps(holdsSession: true)
        XCTAssertEqual(steps, ["ask peer", "open peer"])
    }

    func testWithNoSessionAtAllItWaitsForTheFirstOne() async {
        let steps = await steps(holdsSession: false)
        XCTAssertEqual(steps, ["ask peer", "wait peer", "open peer"])
    }

    func testNoFirstSessionIsNoCall() async {
        let steps = await steps(holdsSession: false, waitFails: true)
        XCTAssertEqual(steps, ["ask peer", "wait peer", "failed"])
    }

    /// The set is asked for when a chat opens, on every platform: the view has no say in it.
    func testOpeningAChatStartsItsSessionWork() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("ConstructMessenger/ViewModels/ChatViewModel.swift"),
            encoding: .utf8
        )
        let start = try XCTUnwrap(source.range(of: "func onViewAppear(at focus: String? = nil) {"))
        let end = try XCTUnwrap(source.range(of: "\n    }\n", range: start.upperBound..<source.endIndex))
        XCTAssertTrue(source[start.upperBound..<end.lowerBound].contains("        startSessionWork()"))
    }

    // MARK: - On real cores

    private let account = "e7a4e3d2-0000-4000-8000-0000000000cd"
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
        MultiDeviceSendCoordinator.shared.holdRecipientDevicesForTesting(nil, of: account)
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

    func testADeviceWithNoSessionGetsOneAndIsRung() async throws {
        let phone = try addDevice()
        let mac = try addDevice()
        _ = try mine.reopenSession(contactId: phone.id, recipientBundle: try phone.core.pqxdhTestBundle())
        let epoch = try XCTUnwrap(CryptoManager.shared.sessionEpoch(for: phone.id))
        XCTAssertEqual(CallManager.offerDevices(ofPeer: account), [phone.id], "the defect: one device")
        try holdBundles()

        await OutboundMessagePipeline.shared.openMissingSessions(withDevicesOf: account)

        XCTAssertEqual(Set(CallManager.offerDevices(ofPeer: account)), [phone.id, mac.id])
        XCTAssertEqual(
            CryptoManager.shared.sessionEpoch(for: phone.id), epoch, "a session already held is not replaced"
        )
    }

    /// Mutation: leave the loop at the first device that will not open.
    func testADeviceThatCannotBeOpenedDoesNotCostTheOthers() async throws {
        let broken = try addDevice()
        let mac = try addDevice()
        try holdBundles(breaking: broken.id)

        await OutboundMessagePipeline.shared.openMissingSessions(withDevicesOf: account)

        XCTAssertFalse(mine.hasSession(contactId: broken.id))
        XCTAssertTrue(mine.hasSession(contactId: mac.id))
    }

    // MARK: - Helpers

    /// A device of the peer, known by its row as an answer of the key server leaves it. Rows are
    /// planned in the order the devices were first seen.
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

    private func holdBundles(breaking broken: String? = nil) throws {
        let bundles = try devices.map { device in
            let b = try device.core.pqxdhTestBundle()
            var data = PublicKeyBundleData(
                userId: account,
                username: "",
                identityPublic: b.identityPublic,
                signedPrekeyPublic: b.signedPrekeyPublic,
                signature: device.id == broken ? Data(repeating: 0, count: b.signature.count) : b.signature,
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
            return DeviceBundleData(deviceId: device.id, bundle: data, platform: .ios)
        }
        MultiDeviceSendCoordinator.shared.holdRecipientDevicesForTesting(bundles, of: account)
    }
}
