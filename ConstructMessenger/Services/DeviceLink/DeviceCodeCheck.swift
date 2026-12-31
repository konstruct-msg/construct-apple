//
//  DeviceCodeCheck.swift
//  Construct Messenger
//
//  A device of the account that nothing here vouches for is known by the code it shows (TODO 465):
//  the code is read off its screen, so the server cannot put other keys in it. The core compares it
//  with what the directory lists and answers with the pins to keep.
//

import Foundation

@MainActor
@Observable
final class DeviceCodeCheck {
    enum State: Equatable {
        case reading
        case checking
        case known
        case refused(String)
    }

    typealias Check = @MainActor (_ code: DeviceCheckCode, _ account: [OfferedPeerDevice], _ pins: Data?) throws -> DeviceCheck

    private(set) var state: State = .reading

    @ObservationIgnored private let userId: String
    @ObservationIgnored private let fetchAccount: @Sendable () async throws -> [DeviceBundleData]
    @ObservationIgnored private let check: Check

    init(
        userId: String,
        fetchAccount: (@Sendable () async throws -> [DeviceBundleData])? = nil,
        check: @escaping Check = { try CryptoManager.shared.checkOwnDevice(code: $0, account: $1, pins: $2) }
    ) {
        self.userId = userId
        self.fetchAccount = fetchAccount ?? {
            try await KeyServiceClient.shared.getPreKeyBundles(userId: userId, consumeOneTimePrekey: false)
        }
        self.check = check
    }

    func read(_ text: String) async {
        guard state == .reading else { return }
        guard let code = readDeviceCheckQr(text: text) else {
            state = .refused(NSLocalizedString("device_check_not_a_code", comment: ""))
            return
        }
        state = .checking
        do {
            let account = PeerDeviceVetting.offered(try await fetchAccount())
            let answer = try check(code, account, DeviceLinkPendingPin.trust(forUserId: userId).core)
            Log.info("device_check device=\(code.deviceId.prefix(8))… answer=\(Self.name(answer))", category: "DeviceLink")
            switch answer {
            case .known(let pins):
                DeviceLinkPendingPin.keep(pins, forUserId: userId)
                AccountKeyService.shared.refresh()
                state = .known
            case .thisDevice:
                state = .refused(NSLocalizedString("device_check_this_device", comment: ""))
            case .notListed:
                state = .refused(NSLocalizedString("device_check_not_listed", comment: ""))
            case .otherKeys:
                state = .refused(NSLocalizedString("device_check_other_keys", comment: ""))
            }
        } catch {
            Log.error("device_check failed: \(error)", category: "DeviceLink")
            state = .refused(HistoryTransferUserMessage.text(for: error))
        }
    }

    func readAgain() {
        state = .reading
    }

    /// For the log: the answer without the pins it carries.
    private static func name(_ answer: DeviceCheck) -> String {
        switch answer {
        case .known: return "known"
        case .thisDevice: return "this_device"
        case .notListed: return "not_listed"
        case .otherKeys: return "other_keys"
        }
    }
}
