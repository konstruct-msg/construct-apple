//
//  HistorySource.swift
//  Construct Messenger
//
//  Which device a history transfer comes from, and why this one may believe it.
//
//  The link QR vouches for one device. That is enough at the link, and until 2026-12-27 it was all
//  there was: the pin was dropped once the offer had ended, so a transfer started later from
//  Settings was refused (TODO 460). The pin stays now, and devices of the account answer for each
//  other from there: a device is believed when a certificate chain leads to it from the device the
//  QR named or from this one (`judgePeerDevices`,
//  `construct-docs/decisions/devices-of-an-account-sign-each-other.md`).
//

import Foundation

/// The device a frame names: its keys from our own account's directory entry, never from the frame,
/// and what the core is to hold against them.
struct HistorySource: Equatable {
    let known: HistoryKnownKeys
    let pin: HistoryQRPin

    var fingerprint: Data {
        historyQrFingerprint(identityPublic: known.identityPublic, hybridPublic: known.hybridPublic)
    }
}

private extension Data {
    /// The fingerprints of a list of pins.
    var fingerprints: [Data] {
        stride(from: startIndex, to: endIndex, by: 32).map { Data(self[$0..<Swift.min($0 + 32, endIndex)]) }
    }
}

extension HistorySource {
    typealias Judge = (_ trusted: [String], _ offered: [OfferedPeerDevice]) -> [PeerDeviceVerdict]?

    /// `sender` as one of `account`, the devices the directory lists for our account now.
    ///
    /// A device that is neither the pinned one nor vouched for gets the pin this device holds, and
    /// the core refuses it by that: `qr_pin_mismatch` against a fingerprint, `qr_pin_absent` against
    /// nothing. After a Flow B link the directory alone is believed (`bundle_only`, spec K16) until
    /// the first transfer that verified names the device (`HistorySourceFinder.settle`).
    static func find(
        _ sender: String,
        in account: [DeviceBundleData],
        held: HistoryQRPin,
        ownFingerprint: Data,
        judge: Judge
    ) throws -> HistorySource {
        guard let entry = account.first(where: { $0.deviceId == sender }) else {
            throw HistoryChannelError.peerNotInDirectory
        }
        let known = try HistoryChannel.peerKeys(from: entry, pinnedIdentity: nil).knownKeys
        let source = HistorySource(known: known, pin: held)

        var anchors: Set<Data> = [ownFingerprint]
        if case .pinned(let pins) = held { anchors.formUnion(pins.fingerprints) }
        let trusted = account.filter { device in
            anchors.contains(historyQrFingerprint(
                identityPublic: device.bundle.identityPublic,
                hybridPublic: device.hybridIdentityKey
            ))
        }.map(\.deviceId)
        let offered = PeerDeviceVetting.offered(account)
        // A certificate and nothing else: with nobody trusted the core reads an account as met for
        // the first time (`firstOfAccount`), and that is the directory's word again.
        guard let verdicts = judge(trusted, offered),
              let index = offered.firstIndex(where: { $0.deviceId == sender }),
              case .vouched(let by) = verdicts[index]
        else { return source }
        Log.info("history_trust device=\(sender.prefix(8))… root=certificate by=\(by.prefix(8))…", category: "HistorySync")
        return HistorySource(known: known, pin: .pinned(source.fingerprint))
    }
}

/// Answers "whose keys?" for one incoming transfer, and remembers the device once it has verified.
@MainActor
final class HistorySourceFinder {
    private let local: HistoryLocalKeys
    private let fetchAccount: @Sendable () async throws -> [DeviceBundleData]
    private let ownFingerprint: @MainActor () throws -> Data
    private let judge: HistorySource.Judge
    private var found: HistorySource?

    init(
        local: HistoryLocalKeys,
        fetchAccount: (@Sendable () async throws -> [DeviceBundleData])? = nil,
        ownFingerprint: @escaping @MainActor () throws -> Data = HistorySourceFinder.ownDeviceFingerprint,
        judge: @escaping HistorySource.Judge = {
            CryptoManager.shared.judgePeerDevices(trustedDeviceIds: $0, offered: $1)
        }
    ) {
        self.local = local
        let account = local.userIdDashed
        self.fetchAccount = fetchAccount ?? {
            // The whole account, not the sender alone: the device that vouched for it is in there.
            try await KeyServiceClient.shared.getPreKeyBundles(userId: account, consumeOneTimePrekey: false)
        }
        self.ownFingerprint = ownFingerprint
        self.judge = judge
    }

    func find(_ sender: String) async throws -> HistorySource {
        let source = try HistorySource.find(
            sender,
            in: try await fetchAccount(),
            held: DeviceLinkPendingPin.trust(forUserId: local.userIdDashed),
            ownFingerprint: try ownFingerprint(),
            judge: judge
        )
        found = source
        return source
    }

    /// The transfer verified, a skip included. A device believed on the directory's word alone is
    /// held to these keys from now on.
    func settle() {
        guard let found else { return }
        DeviceLinkPendingPin.settle(found.fingerprint, forUserId: local.userIdDashed)
    }

    private static func ownDeviceFingerprint() throws -> Data {
        historyQrFingerprint(
            identityPublic: try CryptoManager.shared.localBundlePublicKeys().identityPublic,
            hybridPublic: try CryptoManager.shared.ensureHybridIdentityPublicKey()
        )
    }
}
