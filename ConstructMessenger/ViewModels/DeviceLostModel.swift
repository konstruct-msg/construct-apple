//
//  DeviceLostModel.swift
//  Construct Messenger
//
//  A device of the account was lost or stolen: the person marks it and gives the twelve words, and
//  the account gets a new key that the marked devices have no part in.
//  `construct-docs/decisions/the-account-key-is-made-passed-and-replaced.md`, §6.
//

import Foundation

@MainActor
@Observable
final class DeviceLostModel {
    struct Device: Identifiable, Equatable {
        let id: String
        let name: String
        /// Why it cannot be among those that stay: the new key would have to vouch for it.
        let concern: DeviceConcern?
    }

    enum Step: Equatable {
        case asking
        case working
        case done
        case failed(String)
    }

    struct Dependencies {
        /// The words as typed, once they are known to be this account's.
        var confirm: @MainActor (_ typed: String) async throws -> String
        var replace: @MainActor (_ phrase: String, _ staying: Set<String>) async throws -> Void
        /// Our devices are others now: what is written for them is written again.
        var devicesChanged: @MainActor () async -> Void
    }

    let others: [Device]
    private(set) var step: Step = .asking
    private var marked: Set<String> = []

    @ObservationIgnored private let thisDevice: String
    @ObservationIgnored private let d: Dependencies

    /// With one other device there is nothing to choose: it is the one that is gone. It can be
    /// unmarked, for one that was taken off the list before.
    init(thisDevice: String, others: [Device], dependencies: Dependencies) {
        self.thisDevice = thisDevice
        self.others = others
        d = dependencies
        if others.count == 1 { marked = [others[0].id] }
    }

    func isGone(_ device: Device) -> Bool {
        device.concern != nil || marked.contains(device.id)
    }

    func mark(_ device: Device, gone: Bool) {
        guard device.concern == nil else { return }
        if gone { marked.insert(device.id) } else { marked.remove(device.id) }
    }

    var takesDevicesOff: Bool { others.contains(where: isGone) }

    var staying: Set<String> {
        Set(others.filter { !isGone($0) }.map(\.id)).union([thisDevice])
    }

    func submit(_ typed: String) async {
        guard step != .working else { return }
        step = .working
        let phrase: String
        do {
            phrase = try await d.confirm(typed)
        } catch {
            step = .failed(AccountRecoveryViewModel.errorMessage(from: error))
            return
        }
        do {
            try await d.replace(phrase, staying)
        } catch {
            step = .failed(Self.message(for: error))
            return
        }
        await d.devicesChanged()
        step = .done
    }

    private static func message(for error: Error) -> String {
        // The words are this account's by now, so what the core refuses is a device.
        if error is CryptoError { return NSLocalizedString("device_lost_refused", comment: "") }
        return AccountRecoveryViewModel.errorMessage(from: error)
    }
}

extension DeviceLostModel.Dependencies {
    static func live(_ recovery: AccountRecoveryViewModel) -> Self {
        Self(
            confirm: { try await recovery.confirmed($0) },
            replace: { try await AccountKeyService.shared.replace(withPhrase: $0, staying: $1) },
            devicesChanged: {
                guard let account = AuthSessionManager.shared.currentUserId else { return }
                _ = await MultiDeviceSendCoordinator.shared.refreshOwnDevices(myUserId: account)
                await DeviceMetadataService.publish(myUserId: account, reason: "device_lost")
            }
        )
    }
}
