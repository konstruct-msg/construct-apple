//
//  AccountAddressTests.swift
//  ConstructMessengerTests
//
//  The account address from both ends: how a sealed envelope names its recipient, and what this
//  device accepts as its own address. decisions/invite-carries-the-account-address.md
//

import XCTest
import CryptoKit
import SwiftProtobuf
import CoreData
@testable import Construct_Messenger

@MainActor
final class AccountAddressTests: XCTestCase {

    private let key = Data((0..<32).map { UInt8($0) })

    // MARK: - Minting

    /// Without an address nothing is minted: an invite naming none would leave the redeemer
    /// writing to the server-assigned id, which is what the address exists to replace.
    ///
    /// Mutation: drop the guard in `InviteGenerator.generate` — this reddens.
    func testNoInviteIsMintedWithoutAnAddress() {
        let generator = InviteGenerator(accountAddress: { nil })
        XCTAssertThrowsError(
            try generator.generate(
                userId: "14f28d31-0000-0000-0000-000000000001",
                deviceId: "4e1f9dbe209c1bedb33ee32dda5a28f0",
                ttlSeconds: InviteConfig.qrTTLSeconds
            )
        ) { error in
            guard case InviteGenerationError.noAccountAddress = error else {
                return XCTFail("expected noAccountAddress, got \(error)")
            }
        }
    }
}

/// The sealed envelope names its recipient by address — and only that field moves.
@MainActor
final class SealedInnerRecipientAddressTests: XCTestCase {

    private let accountId = "14f28d31-0000-0000-0000-000000000002"
    private var savedLookup: ((String) -> Data?)!

    override func setUp() async throws {
        try await super.setUp()
        savedLookup = StealthSenderService.shared.accountAddressLookup
    }

    override func tearDown() async throws {
        StealthSenderService.shared.accountAddressLookup = savedLookup
        try await super.tearDown()
    }

    private func inner(address: Data?) async throws -> Shared_Proto_Core_V1_SealedInner {
        StealthSenderService.shared.accountAddressLookup = { _ in address }
        let bytes = try await StealthSenderService.shared.buildSealedInner(
            recipientUserId: accountId,
            certBytes: Data([0x01, 0x02, 0x03]),
            recipientIdentityKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
            encryptedPayload: Data([0xAA]),
            contentType: .generic
        )
        return try Shared_Proto_Core_V1_SealedInner(serializedBytes: bytes)
    }

    /// Mutation: write `recipientUserId` straight into the field again — this reddens.
    func testAKnownAddressNamesTheRecipient() async throws {
        let address = Data(repeating: 0x5A, count: 32)
        let named = try await inner(address: address).recipientUserID
        XCTAssertEqual(named, accountAddressWire(key: address))
    }

    func testAnUnknownAddressKeepsTheAccountId() async throws {
        let named = try await inner(address: nil).recipientUserID
        XCTAssertEqual(named, accountId)
    }
}

/// The rule applied to a contact row.
@MainActor
final class AccountAddressPinRowTests: XCTestCase {

    /// Held for the test's life: a managed object outliving its context reads as nil.
    private let container = PersistenceController(inMemory: true).container
    private let id = "14f28d31-0000-0000-0000-000000000009"

    override func setUp() async throws {
        try await super.setUp()
        LocalRepositories.useContactsForTesting(container)
        let ctx = container.viewContext
        let user = User(context: ctx)
        user.id = id
        user.username = ""
        user.displayName = "T"
        try! ctx.save()
    }

    override func tearDown() async throws {
        LocalRepositories.useContactsForTesting(nil)
        try await super.tearDown()
    }

    private var address: Data? { try! LocalRepositories.contacts.contact(id)?.accountAddress }

    func testACardConflictLeavesTheRowAlone() {
        let pinned = Data(repeating: 0xA1, count: 32)
        AccountAddress.pin(pinned, contactId: id, source: .invite)
        AccountAddress.pin(Data(repeating: 0xB2, count: 32), contactId: id, source: .card)
        XCTAssertEqual(address, pinned)
    }

    func testAnAddressThatIsNotAKeyIsIgnored() {
        AccountAddress.pin(Data(repeating: 1, count: 31), contactId: id, source: .card)
        XCTAssertNil(address)
    }
}
