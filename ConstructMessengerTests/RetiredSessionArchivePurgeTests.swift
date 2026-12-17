//
//  RetiredSessionArchivePurgeTests.swift
//  Construct Messenger
//

import XCTest
@testable import Construct_Messenger

/// What older builds archived is purged; the live session beside it is not.
final class RetiredSessionArchivePurgeTests: XCTestCase {
    private let device = "0b4577bc9d40e2a8c37f5b12de904a6f"

    override func tearDown() {
        KeychainManager.shared.deleteSession(for: device)
        KeychainManager.shared.deleteRetiredSessionArchives()
        super.tearDown()
    }

    func testThePurgeDeletesArchivesAndKeepsTheLiveSession() {
        let keychain = KeychainManager.shared
        let archive = KeychainSessionAccounts.archiveAccount(for: device)
        let live = KeychainSessionAccounts.account(for: device)
        XCTAssertTrue(keychain.saveData(Data([1, 2, 3]), forKey: archive, accessible: KeychainManager.cryptoKeyAccessible))
        XCTAssertTrue(keychain.saveData(Data([4, 5, 6]), forKey: live, accessible: KeychainManager.cryptoKeyAccessible))

        XCTAssertGreaterThanOrEqual(keychain.deleteRetiredSessionArchives(), 1)

        XCTAssertNil(keychain.loadData(forKey: archive), "the archive is chain keys kept past their use")
        XCTAssertEqual(keychain.loadData(forKey: live), Data([4, 5, 6]), "the live session is not an archive")
    }
}
