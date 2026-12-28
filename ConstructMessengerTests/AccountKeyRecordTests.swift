//
//  AccountKeyRecordTests.swift
//  ConstructMessengerTests
//
//  The account's key in the Keychain, and the frames that carry it (TODO 465, step 2). Real core, real
//  Keychain, no server.
//

import XCTest
import SwiftProtobuf
@testable import Construct_Messenger

@MainActor
final class AccountKeyRecordTests: XCTestCase {
    private let account = "e7a4e3d2-0000-4000-8000-0000000000ab"
    private let other = "e7a4e3d2-0000-4000-8000-0000000000ac"
    private var record = Data()
    private var deviceId = ""
    private var entry: OfferedAccountDevice!
    private var coreBefore: OrchestratorCore?

    override func setUp() async throws {
        try await super.setUp()
        coreBefore = CryptoManager.shared.orchestratorCore
        KeychainManager.shared.deleteAccountKeyrings()
        let device = try HistorySourceTests.device()
        deviceId = device.id
        record = try device.core.exportPrivateKeys()
        entry = AccountKeyListing(bundles: [device.entry], key: nil, signatures: [:]).devices[0]
        try launch()
    }

    override func tearDown() async throws {
        CryptoManager.shared.orchestratorCore = coreBefore
        KeychainManager.shared.deleteAccountKeyrings()
        try await super.tearDown()
    }

    /// The same device in a new process.
    private func launch() throws {
        CryptoManager.shared.orchestratorCore = try createOrchestratorCoreFromKeys(keysData: record, myUserId: deviceId)
    }

    private func made(for account: String) throws -> Data {
        let step = try CryptoManager.shared.accountKeyStep(
            OwnAccountListing(accountId: account, address: nil, key: nil, devices: [entry], pins: nil)
        )
        XCTAssertEqual(step.standing, .made)
        return try XCTUnwrap(step.upload).publicKey
    }

    /// The server may have taken the key before the app died: the next launch must have the same one.
    ///
    /// Mutations: the record is not saved; it is not read; it is read once per process, not per core.
    func testTheKeyOutlivesTheProcess() throws {
        let key = try made(for: account)
        try launch()
        XCTAssertEqual(try made(for: account), key)
    }

    /// The server may have taken a new key before the app died, and the words are not at hand again.
    ///
    /// Mutation: the new key is not saved.
    func testANewKeyOutlivesTheProcess() throws {
        let phrase = try generateMnemonic(wordCount: 12)
        var listing = OwnAccountListing(
            accountId: account, address: try RecoveryKey.address(phrase: phrase), key: nil, devices: [entry], pins: nil
        )
        let upload = try CryptoManager.shared.replaceAccountKey(listing, withPhrase: phrase, staying: [deviceId])
        try launch()
        listing.key = OfferedAccountKey(generation: upload.generation, publicKey: upload.publicKey, root: upload.root)
        XCTAssertEqual(try CryptoManager.shared.accountKeyStep(listing).standing, .held)
    }

    /// Mutation: one record for every account.
    func testAnotherAccountsKeyIsNotThisOnes() throws {
        let key = try made(for: account)
        try launch()
        XCTAssertNotEqual(try made(for: other), key)
        try launch()
        XCTAssertEqual(try made(for: account), key)
    }

    /// The core that holds one account's key does not act for another.
    func testACoreActsForOneAccount() throws {
        _ = try made(for: account)
        XCTAssertThrowsError(try made(for: other))
        XCTAssertEqual(KeychainManager.shared.readAccountKeyring(forAccount: other), .absent)
    }

    /// A record that does not read is not "no key": a second one would be made over it.
    ///
    /// Mutation: carry on without it.
    func testARecordThatDoesNotReadIsLeftAlone() throws {
        let garbage = Data([1, 2, 3])
        XCTAssertTrue(KeychainManager.shared.saveAccountKeyring(garbage, forAccount: account))
        XCTAssertThrowsError(try made(for: account))
        XCTAssertThrowsError(try made(for: account), "not on the second try either")
        XCTAssertEqual(KeychainManager.shared.readAccountKeyring(forAccount: account), .found(garbage))
    }

    /// With the account, and when this device joins one: the key was handed to the device it was before.
    ///
    /// Mutations: `deleteAllKeys` leaves it; `prepareForDeviceLink` does.
    func testTheKeyLeavesWithTheOthers() throws {
        for leave in [{ KeychainManager.shared.deleteAllKeys() }, { CryptoManager.shared.prepareForDeviceLink() }] {
            try launch()
            _ = try made(for: account)
            XCTAssertTrue(KeychainManager.shared.readAccountKeyring(forAccount: account).isFound)
            leave()
            XCTAssertTrue(KeychainManager.shared.readAccountKeyring(forAccount: account).isAbsent)
        }
    }

    // MARK: - The frames

    private func open(_ control: ControlType, ownCopy: Bool) {
        MessageRouter().handleOpened(.controlFrameDecrypted(
            contactId: deviceId, messageId: "m-\(control)-\(ownCopy)", control: control,
            body: Data([7]), envelope: facts(from: account, ownCopy: ownCopy)
        ))
    }

    /// From a device of ours the frame goes to the key's service under that device's id; from a contact
    /// nowhere.
    ///
    /// Mutations: the two types swapped; the account given for the device; a contact's frame passed on.
    func testOnlyOurOwnDevicesFramesArrive() {
        let service = AccountKeyService.shared
        let before = service.d
        defer { service.d = before }
        service.d.currentAccount = { nil }

        open(.accountKey, ownCopy: false)
        open(.accountKeyRequest, ownCopy: false)
        XCTAssertNil(service.handed[deviceId])
        XCTAssertNil(service.requests[deviceId])

        open(.accountKey, ownCopy: true)
        XCTAssertEqual(service.handed[deviceId], Data([7]))
        XCTAssertNil(service.requests[deviceId])
        open(.accountKeyRequest, ownCopy: true)
        XCTAssertEqual(service.requests[deviceId], Data([7]))
    }

    // MARK: - Who it is sent to

    /// Only to the device named, though the account has another.
    ///
    /// Mutation: send to every device of ours.
    func testTheKeyGoesToTheDeviceNamed() async throws {
        let mine = try XCTUnwrap(CryptoManager.shared.orchestratorCore)
        var siblings: [DeviceBundleData] = []
        for _ in 0..<2 {
            let (core, id) = try makeTestDevice()
            let keys = try core.pqxdhTestBundle()
            _ = try mine.reopenSession(contactId: id, recipientBundle: keys)
            siblings.append(listed(keys, as: id))
        }
        let (sent, reached) = try await send(to: siblings[1].deviceId, listed: siblings)
        XCTAssertTrue(sent)
        XCTAssertEqual(reached, [siblings[1].deviceId])
    }

    /// The server lists our device with somebody else's keys at the moment the key is to go to it. The
    /// session opens with whom the keys name, and nothing is written to the device meant.
    func testTheKeyDoesNotGoToOtherKeysUnderOurDevicesName() async throws {
        let (_, meant) = try makeTestDevice()
        let (stranger, strangerId) = try makeTestDevice()
        let keys = try stranger.pqxdhTestBundle()
        defer { KeychainManager.shared.deleteSession(for: strangerId) }

        let (sent, reached) = try await send(to: meant, listed: [listed(keys, as: meant)])
        XCTAssertFalse(sent)
        XCTAssertEqual(reached, [])
        // The control: the same keys under their own name are written to.
        let (sentToOwner, _) = try await send(to: strangerId, listed: [listed(keys, as: strangerId)])
        XCTAssertTrue(sentToOwner)
    }

    private func listed(_ keys: BinaryKeyBundle, as id: String) -> DeviceBundleData {
        var bundle = PublicKeyBundleData(
            userId: account, username: "", identityPublic: keys.identityPublic,
            signedPrekeyPublic: keys.signedPrekeyPublic, signature: keys.signature, verifyingKey: keys.verifyingKey,
            suiteId: keys.suiteId, spkUploadedAt: keys.spkUploadedAt, spkRotationEpoch: keys.spkRotationEpoch,
            kyberSpkUploadedAt: keys.kyberSpkUploadedAt, kyberSpkRotationEpoch: keys.kyberSpkRotationEpoch
        )
        bundle.kyberPreKeyPublic = keys.kyberPreKeyPublic
        bundle.kyberPreKeyId = keys.kyberPreKeyId
        bundle.kyberPreKeySignature = keys.kyberPreKeySignature
        bundle.kyberPreKeyCreatedAt = keys.kyberPreKeyCreatedAt
        bundle.kyberPreKeyHybridSignature = keys.kyberPreKeyHybridSignature
        bundle.hybridIdentityKey = keys.hybridIdentityKey
        bundle.hybridIdentitySignature = keys.hybridIdentitySignature
        return DeviceBundleData(deviceId: id, bundle: bundle, platform: .ios)
    }

    /// The account key's frame to `target`, with the server's list as given; and whom it reached.
    private func send(to target: String, listed siblings: [DeviceBundleData]) async throws -> (Bool, [String]) {
        let coordinator = MultiDeviceSendCoordinator.shared
        let (savedUser, savedDevice, sendBefore) = (
            AuthSessionManager.shared.currentUserId, KeychainManager.shared.loadDeviceID(), coordinator.sendCopy
        )
        AuthSessionManager.shared.updateUserId(account)
        KeychainManager.shared.saveDeviceID(deviceId)
        var certificate = Shared_Proto_Core_V1_SenderCertificate()
        certificate.senderUserID = account
        StealthSenderService.shared.holdCertificateForTesting(try certificate.serializedData())
        var reached: [String] = []
        coordinator.sendCopy = { _, _, _, _, device in
            reached.append(device)
            return SendMessageResponse(messageId: "m", status: "sent")
        }
        coordinator.holdOwnDeviceListForTesting(siblings)
        defer {
            coordinator.sendCopy = sendBefore
            coordinator.invalidateOwnDeviceCache()
            StealthSenderService.shared.clearCertCache()
            for sibling in siblings { KeychainManager.shared.deleteSession(for: sibling.deviceId) }
            if let savedDevice { KeychainManager.shared.saveDeviceID(savedDevice) } else { KeychainManager.shared.deleteDeviceKeys() }
            AuthSessionManager.shared.restoreUserIdForTesting(savedUser)
        }

        let sent = await coordinator.sendAccountKeyFrame(
            .accountKey, body: Data([7]), to: [target], account: account
        )
        return (sent, reached)
    }
}
