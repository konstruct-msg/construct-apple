//
//  DeviceLinkPendingPinTests.swift
//  ConstructMessengerTests
//

import XCTest
@testable import Construct_Messenger

extension DeviceLinkPendingPin {
    /// Drops every pin kept under `id`, an account's or a device's, as the wipe of the account does.
    static func forget(_ id: String) {
        for key in UserDefaults.standard.dictionaryRepresentation().keys
        where key.hasPrefix("ct.device_link.") && key.hasSuffix(id) {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}

@MainActor
final class DeviceLinkPendingPinTests: XCTestCase {

    private let token = "pin-test-token"
    private let userId = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"

    override func tearDown() {
        DeviceLinkPendingPin.clear(forToken: token)
        DeviceLinkPendingPin.forget(userId)
        super.tearDown()
    }

    func testStoreLoadAndBindToAccount() {
        let fp = Data((0..<32).map { UInt8($0) })
        DeviceLinkPendingPin.store(fp, forToken: token)
        XCTAssertEqual(DeviceLinkPendingPin.load(forToken: token), fp)

        DeviceLinkPendingPin.bindToAccount(userId: userId, fromToken: token)
        XCTAssertNil(DeviceLinkPendingPin.load(forToken: token))
        XCTAssertEqual(DeviceLinkPendingPin.load(forUserId: userId), fp)
    }

    /// Flow B believes the directory until a transfer verified; from then on, those keys. What a QR
    /// said is not replaced, and a device linked without a pin does not get one this way.
    ///
    /// Mutations: settle whatever is held; settle nothing.
    func testTheFirstVerifiedTransferNamesTheDevice() {
        let first = Data(repeating: 1, count: 32)
        let second = Data(repeating: 2, count: 32)

        DeviceLinkPendingPin.settle(first, forUserId: userId)
        XCTAssertEqual(DeviceLinkPendingPin.trust(forUserId: userId), .absent)

        DeviceLinkPendingPin.markBundleOnly(userId: userId)
        DeviceLinkPendingPin.settle(first, forUserId: userId)
        XCTAssertEqual(DeviceLinkPendingPin.trust(forUserId: userId), .pinned(first))

        DeviceLinkPendingPin.settle(second, forUserId: userId)
        XCTAssertEqual(DeviceLinkPendingPin.trust(forUserId: userId), .pinned(first))
    }

    /// The core's list after a check replaces what was held, and only a list of whole fingerprints is one.
    ///
    /// Mutation: keep whatever comes.
    func testACheckedListIsKept() {
        let two = Data(repeating: 1, count: 32) + Data(repeating: 2, count: 32)
        DeviceLinkPendingPin.keep(two, forUserId: userId)
        XCTAssertEqual(DeviceLinkPendingPin.trust(forUserId: userId), .pinned(two))
        for broken in [Data(), Data(repeating: 3, count: 31)] {
            DeviceLinkPendingPin.keep(broken, forUserId: userId)
            XCTAssertEqual(DeviceLinkPendingPin.trust(forUserId: userId), .pinned(two))
        }
    }

    func testTransferSourcesDoNotCallGetSigningKeyBytes() throws {
        let dir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("ConstructMessenger/Services/Transfer")
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty)
        for url in files {
            let text = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(
                text.contains("getSigningKeyBytes"),
                "\(url.lastPathComponent) must not export the signing secret"
            )
        }
    }
}
