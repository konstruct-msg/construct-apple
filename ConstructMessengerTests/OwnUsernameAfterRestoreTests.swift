//
//  OwnUsernameAfterRestoreTests.swift
//  ConstructMessengerTests
//
//  The server keeps a hash of the username and cannot give it back, so an account restored from its
//  phrase shows none. Typed in again it was refused as taken, by its own owner, in the server's bare
//  word (todo/476, the run of 2026-12-29). Each test names the mutation that must redden it.
//

import CoreData
import GRPCCore
import os
import XCTest
@testable import Construct_Messenger

@MainActor
final class OwnUsernameAfterRestoreTests: XCTestCase {
    private let me = UUID().uuidString
    private var container: NSPersistentContainer!
    private let sent = OSAllocatedUnfairLock(initialState: [String]())

    override func setUp() async throws {
        try await super.setUp()
        container = PersistenceController(inMemory: true).container
        LocalRepositories.useContactsForTesting(container)
        try LocalRepositories.ownProfile.save(OwnProfileRecord(
            accountId: me, username: "", displayName: "", avatar: nil, profileEditedAtMs: 0
        ))
    }

    override func tearDown() async throws {
        LocalRepositories.useContactsForTesting(nil)
        try await super.tearDown()
    }

    private func save(_ name: String, answer: RPCError? = nil) async -> SettingsViewModel {
        let model = SettingsViewModel(sendUsername: { [sent] _, name in
            sent.withLock { $0.append(name) }
            if let answer { throw answer }
        })
        model.userId = me
        await model.saveUsername(name, authViewModel: AuthViewModel.makePreview(
            context: container.viewContext, username: "", displayName: ""
        ))
        return model
    }

    /// Mutation: ask whether the name is free before saving, or do not keep it here.
    func testTheServerTakesTheOwnersNameAndItIsKept() async throws {
        let model = await save(" Kestrel ")
        XCTAssertNil(model.usernameSaveError)
        XCTAssertEqual(model.username, "kestrel")
        XCTAssertEqual(sent.withLock { $0 }, ["kestrel"])
        XCTAssertEqual(try LocalRepositories.ownProfile.profile(accountId: me)?.username, "kestrel")
    }

    /// Mutation: show the error as the server worded it, or keep the name after a refusal.
    func testSomebodyElsesNameIsRefusedInWords() async throws {
        let model = await save("kestrel", answer: RPCError(code: .alreadyExists, message: "taken"))
        XCTAssertEqual(model.usernameSaveError, UserText("username_taken").resolved)
        XCTAssertEqual(model.username, "")
        XCTAssertFalse(model.isSavingUsername)
        XCTAssertEqual(try LocalRepositories.ownProfile.profile(accountId: me)?.username, "")
    }

    /// Mutation: show the key, or drop either check.
    func testAnImpossibleNameIsNotSentAndSaysWhy() async {
        let short = await save("ke")
        XCTAssertEqual(short.usernameSaveError, UserText("username_length_error").resolved)
        XCTAssertNotEqual(short.usernameSaveError, "username_length_error")
        for name in ["кестрел", "anna petrova", "anna-p"] {
            let refused = await save(name)
            XCTAssertEqual(refused.usernameSaveError, UserText("username_invalid_chars").resolved, name)
        }
        XCTAssertEqual(sent.withLock { $0 }, [])
    }
}
