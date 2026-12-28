//
//  AccountKeyListing.swift
//  Construct Messenger
//
//  What the server lists for an account: its key, its devices, and what each says of the other.
//  Nothing here is believed; the core checks every signature.
//

import Foundation

/// The account key an answer with devices names: enough to tell whether it is one already looked at.
struct NamedAccountKey: Hashable, Sendable {
    let generation: UInt32
    let fingerprint: Data

    init(generation: UInt32, fingerprint: Data) {
        self.generation = generation
        self.fingerprint = fingerprint
    }

    init(_ hint: Shared_Proto_Services_V1_AccountKeyHint) {
        self.init(generation: hint.generation, fingerprint: hint.fingerprint)
    }
}

struct AccountKeyListing: Sendable {
    let bundles: [DeviceBundleData]
    let key: OfferedAccountKey?
    /// By device id, for the devices that have a signature of theirs or over them.
    let signatures: [String: (byAccount: Data?, overAccount: Data?)]

    /// The devices the way the core reads them, none left out: one with no hybrid key has an app from
    /// before it, and goes in with the key empty.
    var devices: [OfferedAccountDevice] {
        bundles.map { entry in
            let keys = DeviceCertificateIssuer.subjectKeys(from: entry) ?? DeviceCertKeys(
                identityPublic: entry.bundle.identityPublic, verifyingKey: entry.bundle.verifyingKey,
                hybridPublic: Data(), hybridBinding: Data()
            )
            let said = signatures[entry.deviceId]
            return OfferedAccountDevice(
                device: OfferedPeerDevice(deviceId: entry.deviceId, keys: keys, certificate: entry.deviceCertificate),
                signedByAccount: said?.byAccount,
                signsAccount: said?.overAccount
            )
        }
    }

    /// The devices that can be judged as a contact's: one with no hybrid key can open no session
    /// yet, and waits for the answer that brings it.
    var judgedDevices: [OfferedAccountDevice] {
        devices.filter { !$0.device.keys.hybridPublic.isEmpty }
    }

    func own(accountId: String, address: Data?, pins: Data?) -> OwnAccountListing {
        OwnAccountListing(accountId: accountId, address: address, key: key, devices: devices, pins: pins)
    }
}

extension AccountKeyListing {
    init(bundles: [DeviceBundleData], answer: Shared_Proto_Services_V1_GetAccountKeyResponse) {
        self.bundles = bundles
        key = answer.hasKey ? OfferedAccountKey(answer.key) : nil
        signatures = Dictionary(answer.devices.map { member in
            (member.deviceID, (
                byAccount: member.hasSignedByAccount ? member.signedByAccount : nil,
                overAccount: member.hasSignsAccount ? member.signsAccount : nil
            ))
        }, uniquingKeysWith: { first, _ in first })
    }

    enum FetchError: Error { case changesWhileRead }

    typealias FetchBundles = @Sendable (String) async throws -> (devices: [DeviceBundleData], accountKey: NamedAccountKey?)
    typealias FetchKey = @Sendable (String) async throws -> Shared_Proto_Services_V1_GetAccountKeyResponse

    /// The devices and the key come in two answers. Devices listed with one key are not read beside
    /// another: a key that was replaced in between took devices off with it.
    static func fetch(
        _ accountId: String,
        bundles fetchBundles: FetchBundles = {
            try await KeyServiceClient.shared.getAccountBundles(userId: $0, consumeOneTimePrekey: false)
        },
        key fetchKey: FetchKey = { try await KeyServiceClient.shared.getAccountKey(userId: $0) }
    ) async throws -> Self {
        for _ in 0..<3 {
            async let bundles = fetchBundles(accountId)
            async let key = fetchKey(accountId)
            let (listed, answer) = try await (bundles, key)
            if listed.accountKey?.generation == (answer.hasKey ? answer.key.generation : nil) {
                return Self(bundles: listed.devices, answer: answer)
            }
        }
        throw FetchError.changesWhileRead
    }
}

extension OfferedAccountKey {
    init(_ key: Shared_Proto_Core_V1_AccountKey) {
        self.init(
            generation: key.generation,
            publicKey: key.publicKey,
            root: key.hasRoot ? AccountKeyRoot(recoveryPublic: key.root.recoveryPublic, signature: key.root.signature) : nil
        )
    }
}

extension Shared_Proto_Services_V1_AccountKeyUpload {
    init(_ upload: AccountKeyUpload) {
        self.init()
        key.generation = upload.generation
        key.publicKey = upload.publicKey
        if let root = upload.root {
            key.root.recoveryPublic = root.recoveryPublic
            key.root.signature = root.signature
        }
        devices = upload.devices.map { signed in
            var signature = Shared_Proto_Services_V1_AccountKeySignature()
            signature.deviceID = signed.deviceId
            signature.signature = signed.signature
            return signature
        }
        if let said = upload.membership { membership = said }
    }
}
