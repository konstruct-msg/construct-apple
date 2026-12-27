//
//  NoGuideForAnAccountThatIsNotNewTests.swift
//  ConstructMessengerTests
//
//  A device linked by QR, or restored by the phrase, met the guide for a new account before its own
//  chats (iPhone and Redmi, 2026-12-27; Android `OrientationAfterLinkTest`).
//

import XCTest
import GRPCCore
@testable import Construct_Messenger

@MainActor
final class NoGuideForAnAccountThatIsNotNewTests: XCTestCase {
    private let account = "0f0e0d0c-0000-4000-8000-000000000462"
    private var list: String?

    override func setUp() async throws {
        list = UserDefaults.standard.string(forKey: OrientationStore.completedUserIdsKey)
        UserDefaults.standard.removeObject(forKey: OrientationStore.completedUserIdsKey)
    }

    override func tearDown() async throws {
        UserDefaults.standard.set(list, forKey: OrientationStore.completedUserIdsKey)
    }

    private var needsNoGuide: Bool { OrientationStore.isCompleted(for: account, rawList: "") }

    private func outcome(_ role: DeviceLinkOutcome.Role) -> DeviceLinkOutcome {
        DeviceLinkOutcome(role: role, userId: account, deviceId: "a0", pendingDeviceId: nil)
    }

    /// Mutation: mark whatever the role is.
    func testADeviceThatJoinedHasNoGuide() {
        OrientationStore.linked(outcome(.approvedJoinRequest))
        XCTAssertFalse(needsNoGuide, "approving another device says nothing about this one")
        OrientationStore.linked(outcome(.linkedNewDevice))
        XCTAssertTrue(needsNoGuide)
    }

    /// Mutation: write only the new id.
    func testAnotherAccountOnThisDeviceIsNotForgotten() {
        OrientationStore.markCompleted(userId: "other")
        OrientationStore.markCompleted(userId: account)
        XCTAssertTrue(needsNoGuide)
        XCTAssertTrue(OrientationStore.isCompleted(for: "other", rawList: ""))
    }

    /// Mutation: do not mark it, or mark it before the server answers.
    func testAnAccountRestoredByItsPhraseHasNoGuide() async throws {
        let keychain = KeychainManager.shared
        let session = AuthSessionManager.shared
        let (record, deviceId, address) = (keychain.loadPrivateKeysData(), keychain.loadDeviceID(), keychain.loadOwnAccountAddress())
        let (user, token, refresh, expires) = (session.currentUserId, session.sessionToken, session.refreshToken, session.sessionExpires)
        defer {
            if let record { keychain.savePrivateKeys(record) } else { keychain.deletePrivateKeys() }
            if let deviceId { keychain.saveDeviceID(deviceId) } else { keychain.deleteDeviceKeys() }
            if let address { keychain.saveOwnAccountAddress(address) } else { keychain.deleteOwnAccountAddress() }
            if let user, let token {
                let left = Int(expires?.timeIntervalSinceNow ?? 0)
                session.saveTokens(accessToken: token, refreshToken: refresh ?? "", expiresIn: left, userId: user)
            } else {
                session.clearSession()
            }
        }

        let vm = AccountRecoveryViewModel()
        vm.enteredWords = try generateMnemonic(wordCount: 12).split(separator: " ").map(String.init)
        vm.recoverRequest = { _, _, _, _ in throw RPCError(code: .unavailable, message: "refused in a test") }
        await vm.submitRecover()
        XCTAssertFalse(needsNoGuide, "nothing was restored")

        vm.enteredWords = try generateMnemonic(wordCount: 12).split(separator: " ").map(String.init)
        let response = AuthResponse(
            userId: account, accessToken: "test", refreshToken: "", expiresAt: 0, expiresIn: 0, veilBridgeCert: nil
        )
        vm.recoverRequest = { _, _, _, _ in response }
        await vm.submitRecover()
        guard case .done = vm.recoverStep else { return XCTFail("restored, not \(vm.recoverStep)") }
        XCTAssertTrue(needsNoGuide)
    }

    /// Mutation: offer it whenever the main screen opens.
    func testTheRecoverySetupOpensOnlyAfterTheGuide() {
        XCTAssertTrue(AppRoot.mayOfferRecoverySetup(from: .orientation, to: .main))
        for old in [AppRoot.onboarding, .receiveHistory, .splash, .keysUnavailable, .deregistered] {
            XCTAssertFalse(AppRoot.mayOfferRecoverySetup(from: old, to: .main), "\(old)")
        }
        XCTAssertFalse(AppRoot.mayOfferRecoverySetup(from: .orientation, to: .onboarding))
    }
}
