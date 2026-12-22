//
//  KeysBeforeTheAccountTests.swift
//  ConstructMessengerTests
//
//  vault 418: before the account id is known the app holds the device's key record and no core.
//  Until 2026-12-22 it was a second core, kept only to make keys, publish them and sign.
//

import XCTest
import CryptoKit
@testable import Construct_Messenger

@MainActor
final class KeysBeforeTheAccountTests: XCTestCase {
    private var keptRecord: Data?
    private var keptCore: OrchestratorCore?

    override func setUp() async throws {
        keptRecord = KeychainManager.shared.loadPrivateKeysData()
        keptCore = CryptoManager.shared.orchestratorCore
        CryptoManager.shared.orchestratorCore = nil
    }

    override func tearDown() async throws {
        if let keptCore { CryptoManager.shared.orchestratorCore = keptCore }
        if let keptRecord {
            KeychainManager.shared.savePrivateKeys(keptRecord)
        } else {
            KeychainManager.shared.deletePrivateKeys()
        }
    }

    private func assertSigns(as verifyingKey: Data, _ message: String = #function) throws {
        let bytes = Data(message.utf8)
        let signature = try CryptoManager.shared.signWithDeviceKey(bytes)
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: verifyingKey)
        XCTAssertTrue(key.isValidSignature(signature, for: bytes))
    }

    /// Registration signs its first sign-in with the keys it offered, Keychain or not.
    /// Mutations: do not hold the record `generateRegistrationBundle` made; read the Keychain first.
    func testARegistrationSignsWithTheKeysItOffered() throws {
        let (deviceId, bundle) = try CryptoManager.shared.generateRegistrationBundle()
        XCTAssertEqual(deviceId, deriveDeviceId(identityPublicKey: bundle.identityPublic))
        try assertSigns(as: bundle.verifyingKey)

        // What the Keychain has does not matter while the record is held.
        KeychainManager.shared.savePrivateKeys(try generatePrivateKeys())
        try assertSigns(as: bundle.verifyingKey)
    }

    /// Mutation: `adopt` saves the record and goes on holding the old one.
    func testAdoptedKeysSignAtOnce() throws {
        _ = try CryptoManager.shared.generateRegistrationBundle()
        let taken = try CryptoManager.shared.generateUnsavedDeviceKeys()
        XCTAssertTrue(CryptoManager.shared.adopt(taken))
        try assertSigns(as: taken.bundle.verifyingKey)
    }

    /// A record the core cannot read is no keys, so nothing older is deleted because of it.
    /// Mutation: return `saved` whatever the core says.
    func testOnlyARecordTheCoreReadsCounts() throws {
        XCTAssertNil(CryptoManager.readableKeyRecord(nil))
        XCTAssertNil(CryptoManager.readableKeyRecord(Data(repeating: 0, count: 40)))
        let record = try generatePrivateKeys()
        XCTAssertEqual(CryptoManager.readableKeyRecord(record), record)
    }
}
