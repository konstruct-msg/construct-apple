//
//  DeviceLostModelTests.swift
//  ConstructMessengerTests
//
//  "Device Lost or Stolen": who stays, what is refused, and the words on their way (TODO 465).
//

import GRPCCore
import XCTest
@testable import Construct_Messenger

@MainActor
final class DeviceLostModelTests: XCTestCase {
    private typealias Device = DeviceLostModel.Device

    private var calls: [String] = []
    private var staying: Set<String>?
    private var confirmError: Error?
    private var replaceError: Error?

    private func model(_ others: [Device]) -> DeviceLostModel {
        DeviceLostModel(thisDevice: "me", others: others, dependencies: .init(
            confirm: { [unowned self] typed in
                calls.append("confirm")
                if let confirmError { throw confirmError }
                return typed.lowercased()
            },
            replace: { [unowned self] phrase, stay in
                calls.append("replace \(phrase)")
                staying = stay
                if let replaceError { throw replaceError }
            },
            devicesChanged: { [unowned self] in calls.append("changed") }
        ))
    }

    private let phone = Device(id: "phone", name: "iPhone", concern: nil)
    private let mac = Device(id: "mac", name: "Mac", concern: nil)
    private let stranger = Device(id: "stranger", name: "Device", concern: .unverified)
    private let old = Device(id: "old", name: "Redmi", concern: .outdated)

    /// Mutations: this device left out; a marked device stays; one that cannot be vouched for stays.
    func testWhoStays() {
        let model = model([phone, mac, stranger, old])
        XCTAssertEqual(model.staying, ["me", "phone", "mac"], "nobody is marked for the person")
        XCTAssertTrue(model.takesDevicesOff, "the last two go in any case")
        model.mark(phone, gone: true)
        model.mark(stranger, gone: false)
        XCTAssertEqual(model.staying, ["me", "mac"])
        model.mark(phone, gone: false)
        XCTAssertEqual(model.staying, ["me", "phone", "mac"])
    }

    /// Mutation: the only other device is not marked, or cannot be unmarked.
    func testTheOnlyOtherDeviceIsTheOneThatIsGone() {
        let model = model([phone])
        XCTAssertEqual(model.staying, ["me"])
        model.mark(phone, gone: false)
        XCTAssertEqual(model.staying, ["me", "phone"])
        XCTAssertFalse(model.takesDevicesOff)
    }

    /// Mutations: the words as typed go on, not as confirmed; the devices are not told of.
    func testTheConfirmedWordsReplaceTheKey() async {
        let model = model([phone, mac])
        model.mark(phone, gone: true)
        await model.submit("Twelve Words")
        XCTAssertEqual(calls, ["confirm", "replace twelve words", "changed"])
        XCTAssertEqual(staying, ["me", "mac"])
        XCTAssertEqual(model.step, .done)
    }

    /// Mutation: carry on after words that are not this account's.
    func testOtherWordsReplaceNothing() async {
        confirmError = AccountRecoveryViewModel.PhraseRefusal.anotherAccount
        let model = model([phone])
        await model.submit("words")
        XCTAssertEqual(calls, ["confirm"])
        XCTAssertEqual(model.step, .failed(NSLocalizedString("recovery_confirm_other_account", comment: "")))
    }

    /// The core refuses a device, the server the rest; each in words the person can act on.
    ///
    /// Mutations: a failure reads as done; the core's refusal in its own words.
    func testARefusalIsSaid() async {
        replaceError = CryptoError.OperationFailed(detail: "a device nothing says is ours cannot stay")
        let model = model([phone])
        await model.submit("words")
        XCTAssertEqual(model.step, .failed(NSLocalizedString("device_lost_refused", comment: "")))
        XCTAssertFalse(calls.contains("changed"))

        replaceError = RPCError(code: .permissionDenied, message: "")
        await model.submit("words")
        XCTAssertEqual(model.step, .failed(NSLocalizedString("recovery_error_wrong_phrase", comment: "")))

        replaceError = nil
        await model.submit("words")
        XCTAssertEqual(model.step, .done, "it can be tried again")
    }

    // MARK: - Whose words they are

    private func recovery(_ status: AuthServiceClient.RecoveryStatus) -> AccountRecoveryViewModel {
        let recovery = AccountRecoveryViewModel()
        recovery.recoveryStatus = { status }
        return recovery
    }

    private func status(_ fingerprint: String?) -> AuthServiceClient.RecoveryStatus {
        .init(isSetup: fingerprint != nil, fingerprint: fingerprint, lastUsedAt: nil, isHybrid: true)
    }

    /// Mutations: the fingerprint is not compared; the address is not kept.
    func testWordsAreThisAccountsOrRefused() async throws {
        let kept = KeychainManager.shared.loadOwnAccountAddress()
        defer {
            KeychainManager.shared.deleteOwnAccountAddress()
            if let kept { KeychainManager.shared.saveOwnAccountAddress(kept) }
        }
        KeychainManager.shared.deleteOwnAccountAddress()
        let phrase = try generateMnemonic(wordCount: 12)
        let address = try RecoveryKey.address(phrase: phrase)
        let ours = address.prefix(16).map { String(format: "%02x", $0) }.joined()

        await refuses(.notAPhrase, "twelve words of nothing", status(ours))
        await refuses(.notSetUp, phrase, status(nil))
        await refuses(.anotherAccount, try generateMnemonic(wordCount: 12), status(ours))
        XCTAssertNil(AccountAddress.own())

        let typed = "  " + phrase.uppercased().replacingOccurrences(of: " ", with: "\n ")
        let confirmed = try await recovery(status(ours)).confirmed(typed)
        XCTAssertEqual(confirmed, phrase)
        XCTAssertEqual(AccountAddress.own(), address)
    }

    private func refuses(
        _ expected: AccountRecoveryViewModel.PhraseRefusal, _ typed: String, _ status: AuthServiceClient.RecoveryStatus,
        line: UInt = #line
    ) async {
        do {
            _ = try await recovery(status).confirmed(typed)
            XCTFail("taken", line: line)
        } catch {
            XCTAssertEqual(error as? AccountRecoveryViewModel.PhraseRefusal, expected, line: line)
        }
    }
}
