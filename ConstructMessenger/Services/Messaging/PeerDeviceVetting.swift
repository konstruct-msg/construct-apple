//
//  PeerDeviceVetting.swift
//  Construct Messenger
//
//  Is a contact's account key theirs, and does it, or a device we already trust, speak for every
//  device of the account? `construct-docs/decisions/devices-of-an-account-sign-each-other.md`,
//  `construct-docs/decisions/the-account-key-is-made-passed-and-replaced.md`.
//
//  The verdict is the core's (`judgeContactAccount`): the same on every client, so this file only
//  brings it what the server lists and what was known, and shows what comes back. Only the alarm: a
//  device nobody speaks for still receives copies (owner, 2026-10-23), and the conversation goes on.
//

import Foundation

enum PeerDeviceVetting {

    /// The devices of the answer the core can judge: those whose bundle carries the hybrid key and
    /// its binding. A device without them cannot open a session with anyone (the core requires PQ),
    /// so it can receive nothing yet. It stays unjudged, and the answer that brings its keys judges it.
    static func offered(_ bundles: [DeviceBundleData]) -> [OfferedPeerDevice] {
        bundles.compactMap { entry in
            DeviceCertificateIssuer.subjectKeys(from: entry).map {
                OfferedPeerDevice(deviceId: entry.deviceId, keys: $0, certificate: entry.deviceCertificate)
            }
        }
    }

    /// The devices this round of verdicts settles. `keyChanged` and `invalid` settle nothing, and an
    /// alarm nobody could raise is owed: the contact's row may not exist yet.
    static func judged(deviceIds: [String], verdicts: [PeerDeviceVerdict], alarmsShown: Bool) -> [String] {
        zip(deviceIds, verdicts).compactMap { deviceId, verdict in
            switch verdict {
            case .pinned, .firstOfAccount, .vouched: return deviceId
            case .unvouched: return alarmsShown ? deviceId : nil
            case .keyChanged, .invalid: return nil
            }
        }
    }

    /// The one warning for all the alarms of an answer. The devices a false key brings with it are
    /// part of its story, and comparing the numbers judges them again (`check`).
    ///
    /// `standing`: what the contact's card says now. The core warns once about a refused key, and the
    /// warning can be gone with the contact, deleted and added again, while the key is still refused.
    static func notice(for judgement: ContactJudgement, standing: SecurityNotice?) -> SecurityNotice? {
        let isLost = judgement.key == .replaced && standing?.isAboutAccountKey == false
        if judgement.alarms.contains(.accountKey) || isLost { return .accountKeyReplaced }
        return judgement.alarms.isEmpty ? nil : .unvouchedDevice
    }

    /// What the verdict needs from outside.
    struct Seams: Sendable {
        var judge: @Sendable (ContactAccountListing) throws -> ContactJudgement?
        var accountKey: @Sendable (String) async throws -> Shared_Proto_Services_V1_GetAccountKeyResponse
        /// False: there is nobody to warn yet, and the alarm stays owed.
        var raise: @Sendable (SecurityNotice, String) async -> Bool
        var restored: @Sendable (_ accountId: String, _ key: OfferedAccountKey) async -> Void

        static let live = Seams(
            judge: { try CryptoManager.shared.judgeContactAccount($0) },
            accountKey: { try await KeyServiceClient.shared.getAccountKey(userId: $0) },
            raise: { notice, accountId in await MainActor.run { KeyChangeUX.raise(notice, userId: accountId) } },
            restored: { accountId, key in
                await MainActor.run {
                    KeyChangeUX.accountKeySettled(userId: accountId, deviceUnvouched: false, onlyKeyNotice: true)
                    AccountRestoredRow.write(peerId: accountId, publicKey: key.publicKey)
                }
            }
        )
    }

    /// Record a `GetPreKeyBundles` answer and judge it, in the order that makes the verdict mean
    /// something: what was trusted is read **before** the answer is recorded.
    ///
    /// Only a full answer is judged: one narrowed to some device ids may leave out the device that
    /// signed the others, and they would read as unvouched when they are not.
    ///
    /// Recorded by the time this returns; judged by the task it gives back. The account's key is one
    /// more request, and the caller is often a message on its way.
    @discardableResult
    static func recordAnswer(
        ofPeer accountId: String,
        bundles: [DeviceBundleData],
        activeSet: [String],
        isFullAnswer: Bool,
        accountKey: NamedAccountKey?,
        seams: Seams = .live
    ) async -> Task<Void, Never>? {
        let trustedBefore = PeerDeviceJudgement.trusted(ofPeer: accountId)
        let pins = bundles.map { (deviceId: $0.deviceId, identityKey: $0.bundle.identityPublic) }
        // Written before returning, not fired off: the caller's next move is usually to act on
        // these devices, and a write that lands after that would leave the first use of a
        // newly-linked device reading an incomplete set. This function is not on the main actor.
        SessionAddressing.reconcileDevices(pins, activeSet: activeSet, ofPeer: accountId)
        guard isFullAnswer, let trustedBefore,
              await !MainActor.run(body: { SessionAddressing.isOurOwnAccount(accountId) })
        else { return nil }
        return Task {
            await vet(accountId, bundles: bundles, named: accountKey, trustedBefore: trustedBefore, seams: seams)
        }
    }

    private static func vet(
        _ accountId: String,
        bundles: [DeviceBundleData],
        named: NamedAccountKey?,
        trustedBefore: [String],
        seams: Seams
    ) async {
        guard !offered(bundles).isEmpty else { return }
        let offer = PeerVettingQueue.Offer(key: named, devices: offered(bundles))
        var answer = Shared_Proto_Services_V1_GetAccountKeyResponse()
        do {
            if let named {
                // Asked for only when there is something in it to learn: it is kilobytes a device.
                let known = try PeerAccountTrust.known(ofPeer: accountId)
                if await PeerVettingQueue.shared.isSettled(offer, of: accountId, known: known) { return }
                if let given = await accountKey(of: accountId, named: named, seams: seams) {
                    answer = given
                    try PeerAccountTrust.setKeyOwed(false, ofPeer: accountId)
                } else if try !PeerAccountTrust.keyIsOwed(ofPeer: accountId) {
                    // Without the key an honest recovery reads as a stranger's device, so one lost
                    // answer judges nothing. The next one judges without it.
                    try PeerAccountTrust.setKeyOwed(true, ofPeer: accountId)
                    Log.info("account_key of \(accountId.prefix(8))… was named and not given — judged on the next answer", category: "Crypto")
                    return
                } else {
                    Log.error("account_key of \(accountId.prefix(8))… is still not given — judged without it", category: "Crypto")
                }
            }
        } catch {
            Log.error("PEER_ACCOUNT_TRUST_FAIL for \(accountId.prefix(8))…: \(error)", category: "Crypto")
            return
        }
        let listing = AccountKeyListing(bundles: bundles, answer: answer)
        await PeerVettingQueue.shared.run {
            guard let known = await judge(accountId, listing: listing, trustedBefore: trustedBefore, seams: seams),
                  named == nil || listing.key != nil else { return }
            await PeerVettingQueue.shared.settle(offer, of: accountId, known: known)
        }
    }

    /// The key `named` beside the devices, or nil when it does not come: a key replaced in between
    /// took devices off with it, and is not judged with the old list.
    private static func accountKey(
        of accountId: String, named: NamedAccountKey, seams: Seams
    ) async -> Shared_Proto_Services_V1_GetAccountKeyResponse? {
        for _ in 0..<2 {
            do {
                let answer = try await seams.accountKey(accountId)
                if answer.hasKey, answer.key.generation == named.generation { return answer }
            } catch {
                Log.info("account_key of \(accountId.prefix(8))… not read: \(error)", category: "Crypto")
            }
        }
        return nil
    }

    /// Judge, show, keep, in that order; what is known now, or nil when something is owed.
    private static func judge(
        _ accountId: String, listing: AccountKeyListing, trustedBefore: [String], seams: Seams
    ) async -> Data? {
        let devices = listing.judgedDevices
        let deviceIds = devices.map(\.device.deviceId)
        let judgement: ContactJudgement
        do {
            // An answer judged while this one waited may have settled a device. Without it a first
            // meeting would be had twice, and the second would take whatever came with it.
            guard let trustedNow = PeerDeviceJudgement.trusted(ofPeer: accountId) else { return nil }
            let contact = ContactAccountListing(
                accountId: accountId, address: AccountAddress.of(accountId: accountId), key: listing.key, devices: devices,
                trustedDeviceIds: Set(trustedBefore).union(trustedNow).sorted(),
                known: try PeerAccountTrust.known(ofPeer: accountId)
            )
            // Core down: no verdict and no mark, so these devices are judged on a later answer.
            guard let verdict = try seams.judge(contact) else { return nil }
            judgement = verdict
        } catch {
            Log.fault("PEER_ACCOUNT_TRUST_FAIL for \(accountId.prefix(8))…, not judged: \(error)", category: "Crypto")
            return nil
        }
        log(judgement, deviceIds: deviceIds, of: accountId)

        // First: it takes back a warning about the key, and one about a device may follow.
        if judgement.key == .restored, let key = listing.key { await seams.restored(accountId, key) }
        var shown = true
        let standing = (try? LocalRepositories.contacts.contact(accountId))?.securityNotice
        if let notice = notice(for: judgement, standing: standing) { shown = await seams.raise(notice, accountId) }
        if shown {
            do {
                try PeerAccountTrust.keep(judgement.known, ofPeer: accountId)
            } catch {
                // Warned again rather than never: the record is what says a device was warned about,
                // and without it the mark below would make that device a trusted one.
                Log.error("PEER_ACCOUNT_TRUST_WRITE_FAIL for \(accountId.prefix(8))…: \(error)", category: "Crypto")
                shown = false
            }
        }
        let settled = judged(deviceIds: deviceIds, verdicts: judgement.devices, alarmsShown: shown)
        PeerDeviceJudgement.mark(settled)
        // A key nobody spoke for may get its word later, under the same name; a refused one is looked
        // at each time, for its warning to stand.
        let nothingOwed = shown && settled.count == deviceIds.count
            && judgement.key != .unproven && judgement.key != .replaced
        return nothingOwed ? judgement.known : nil
    }

    private static func log(_ judgement: ContactJudgement, deviceIds: [String], of accountId: String) {
        let account = "\(accountId.prefix(8))…"
        for (deviceId, verdict) in zip(deviceIds, judgement.devices) {
            switch verdict {
            case .keyChanged:
                Log.error("device_cert device=\(deviceId.prefix(8))… of \(account) presents another hybrid key", category: "Crypto")
            case .invalid:
                Log.error("device_cert device=\(deviceId.prefix(8))… of \(account) bundle does not hold together", category: "Crypto")
            case .unvouched:
                Log.error("device_cert UNVOUCHED \(deviceId.prefix(8))… of \(account)", category: "Crypto")
            case .pinned, .firstOfAccount, .vouched:
                break
            }
        }
        switch judgement.key {
        case nil, .held: break
        case .replaced: Log.error("account_key REPLACED of \(account), not taken", category: "Crypto")
        case .malformed, .outdated, .unproven:
            Log.error("account_key of \(account) not taken: \(judgement.key.map { "\($0)" } ?? "")", category: "Crypto")
        case .firstOfAccount, .vouchedByDevice, .vouchedByPhrase, .restored:
            Log.info("account_key of \(account) taken: \(judgement.key.map { "\($0)" } ?? "")", category: "Crypto")
        }
    }

    // MARK: - The numbers were compared

    enum CheckError: Error { case noKey, notReady }

    /// The person compared `code`, the numbers of `listing`'s key, with what the contact reads off
    /// their own screen. The key is the contact's from now on, and only the devices it speaks for
    /// are. Returns whether one is left that it does not speak for.
    static func check(
        _ accountId: String, listing: AccountKeyListing, code: String, seams: Seams = .live
    ) async throws -> Bool {
        guard let key = listing.key else { throw CheckError.noKey }
        let result: Result<Bool, any Error> = await PeerVettingQueue.shared.run {
            do {
                guard let trusted = PeerDeviceJudgement.trusted(ofPeer: accountId) else { throw CheckError.notReady }
                let devices = listing.judgedDevices
                let checked = try takeCheckedContactKey(
                    known: PeerAccountTrust.known(ofPeer: accountId), accountId: accountId, key: key, code: code
                )
                guard let judgement = try seams.judge(ContactAccountListing(
                    accountId: accountId, address: AccountAddress.of(accountId: accountId), key: key, devices: devices,
                    trustedDeviceIds: trusted, known: checked
                )) else { throw CheckError.notReady }
                try PeerAccountTrust.keep(judgement.known, ofPeer: accountId)
                PeerDeviceJudgement.mark(judged(
                    deviceIds: devices.map(\.device.deviceId), verdicts: judgement.devices, alarmsShown: true
                ))
                let left = judgement.devices.contains(.unvouched)
                Log.info("account_key of \(accountId.prefix(8))… checked by its numbers, device left out: \(left)", category: "Crypto")
                await MainActor.run { KeyChangeUX.accountKeySettled(userId: accountId, deviceUnvouched: left) }
                return .success(left)
            } catch {
                Log.error("account_key of \(accountId.prefix(8))… check not taken: \(error)", category: "Crypto")
                return .failure(error)
            }
        }
        return try result.get()
    }
}

/// Verdicts one at a time: each reads what the last one kept, and one begun before the person
/// compared the numbers must not write over that.
actor PeerVettingQueue {
    static let shared = PeerVettingQueue()

    /// What the server offered, to tell an answer already judged from a new one.
    struct Offer: Hashable, Sendable {
        let key: NamedAccountKey?
        let devices: [OfferedPeerDevice]
    }

    private var last: Task<Void, Never>?
    private var settled: [String: (offer: Int, known: Data)] = [:]

    func run<T: Sendable>(_ work: @escaping @Sendable () async -> T) async -> T {
        let before = last
        let task = Task {
            await before?.value
            return await work()
        }
        last = Task { _ = await task.value }
        return await task.value
    }

    /// Nothing changed since the verdict: the same offer, and `known` still what it left. A wipe or
    /// another verdict since makes it false.
    func isSettled(_ offer: Offer, of accountId: String, known: Data?) -> Bool {
        guard let known, let was = settled[accountId] else { return false }
        return was.offer == offer.hashValue && was.known == known
    }

    func settle(_ offer: Offer, of accountId: String, known: Data) {
        settled[accountId] = (offer.hashValue, known)
    }
}
