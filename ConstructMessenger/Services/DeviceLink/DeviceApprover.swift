//
//  DeviceApprover.swift
//  Construct Messenger
//
//  Flow B: which device of the account let this one in (TODO 465). Our QR carries a secret, and the
//  device that approved answers it under its own keys; the server hands the answer on and cannot make
//  one. Held from then on, that device needs no code before a history transfer.
//

import Foundation

struct DeviceApprover: Sendable {
    typealias Check = @Sendable (_ secret: Data, _ proof: Data, _ account: [OfferedPeerDevice], _ pins: Data?) throws -> Data?

    /// The secret in the QR this device showed.
    let secret: Data
    var fetchAccount: @Sendable (_ userId: String) async throws -> [DeviceBundleData] = {
        try await KeyServiceClient.shared.getPreKeyBundles(userId: $0, consumeOneTimePrekey: false)
    }
    var check: Check = { checkApprover(secret: $0, proof: $1, account: $2, pins: $3) }

    /// Holds the device whose answer `proof` is, found among those the server lists. Without an answer,
    /// from an older version or from a server that withheld it, the other device stays unknown and a
    /// transfer asks for its code. Never a reason to fail the sign-in.
    func hold(proof: Data, userId: String) async {
        guard !proof.isEmpty else {
            Log.info("device_approver gave no proof", category: "DeviceLink")
            return
        }
        do {
            let listed = PeerDeviceVetting.offered(try await fetchAccount(userId))
            guard let pins = try check(secret, proof, listed, DeviceLinkPendingPin.trust(forUserId: userId).core) else {
                Log.error("device_approver no listed device made the proof", category: "DeviceLink")
                return
            }
            DeviceLinkPendingPin.keep(pins, forUserId: userId)
            Log.info("device_approver known", category: "DeviceLink")
            await AccountKeyService.shared.refresh()
        } catch {
            Log.error("device_approver not checked: \(error)", category: "DeviceLink")
        }
    }
}
