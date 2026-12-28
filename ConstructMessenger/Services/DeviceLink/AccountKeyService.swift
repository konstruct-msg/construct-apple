//
//  AccountKeyService.swift
//  Construct Messenger
//
//  The account's one key, on every device of the account: made, published, asked for, handed over.
//  `construct-docs/decisions/the-account-key-is-made-passed-and-replaced.md`.
//
//  The core decides everything from what the server lists now; this service fetches the listing, asks
//  the core, and carries out its answer. A step that was lost is made again from the next listing, so
//  nothing here is kept between launches and nothing is retried by a timer. The twelve words replace
//  the key when a device was lost, or all of them were.
//

import Foundation
import GRPCCore

@MainActor
@Observable
final class AccountKeyService {
    static let shared = AccountKeyService(dependencies: .live)

    struct Dependencies {
        var currentAccount: @MainActor () -> String?
        var fetch: @MainActor (_ account: String) async throws -> AccountKeyListing
        var step: @MainActor (OwnAccountListing) throws -> AccountKeyStep
        var take: @MainActor (OwnAccountListing, _ from: String, _ body: Data) throws -> AccountKeyTaken
        var answer: @MainActor (OwnAccountListing, _ from: String, _ request: Data) throws -> Data?
        var sign: @MainActor (OwnAccountListing, _ phrase: String) throws -> AccountKeyUpload?
        var publish: @MainActor (AccountKeyUpload) async throws -> Void
        var replace: @MainActor (OwnAccountListing, _ phrase: String, _ staying: [String]) throws -> AccountKeyUpload
        /// The server takes off every device the upload does not name.
        var publishReplacement: @MainActor (AccountKeyUpload) async throws -> Void
        /// True when every device named got it.
        var send: @MainActor (
            Shared_Proto_Core_V1_ContentType, _ body: Data, _ devices: Set<String>, _ account: String
        ) async -> Bool
        var address: @MainActor () -> Data?
        var rememberAddress: @MainActor (Data) -> Void
        var pins: @MainActor (_ account: String) -> Data?
    }

    /// What the last listing said, for the person to act on.
    struct State: Equatable {
        let standing: AccountKeyStanding
        /// Nothing says these are ours: their code is to be compared, or they are to be taken off.
        let unknown: Set<String>
        /// The app there is too old to hold the key.
        let outdated: Set<String>
        /// The account has a key and no device of ours is left to hand it over: the twelve words make
        /// the next one.
        var needsWords = false

        var needsPerson: Bool { standing == .disputed || needsWords || !unknown.isEmpty }
    }

    /// nil until the first listing is read.
    private(set) var state: State?

    /// The key as devices of ours handed it over, and their requests for it, by device. A request
    /// stays until it is answered: a device just linked asks before this one has vouched for it.
    @ObservationIgnored private(set) var handed: [String: Data] = [:]
    @ObservationIgnored private(set) var requests: [String: Data] = [:]
    @ObservationIgnored private var phrase: String?

    /// The words this account was recovered with, until its key is ours. In memory alone: after a
    /// restart `State.needsWords` asks for them again.
    @ObservationIgnored private var recovered: String?
    @ObservationIgnored private var replacements: [Replacement] = []
    /// A new key whose upload was not answered. The server may have it, so the same one goes out
    /// again: another in its place, and the account's key could be one nobody holds.
    @ObservationIgnored private var unanswered: (upload: AccountKeyUpload, staying: Set<String>)?

    private struct Replacement {
        let words: String
        let staying: Set<String>
        let done: CheckedContinuation<Void, Error>
    }

    @ObservationIgnored private var account: String?
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var wanted = false
    @ObservationIgnored private var asks = false
    @ObservationIgnored var d: Dependencies

    /// A first key needs one upload, a device linked while it went out another.
    private static let maxUploads = 4

    init(dependencies: Dependencies) {
        d = dependencies
    }

    // MARK: - What starts it

    /// Read the listing and do what is left to do. At launch, once a device is known to be ours, and
    /// when the person looks at the list. Ends when nothing more is wanted.
    @discardableResult
    func refresh() -> Task<Void, Never> {
        asks = true
        return run()
    }

    /// A device of ours handed the key over (content type 128).
    @discardableResult
    func receiveKey(_ body: Data, from device: String, account: String) -> Task<Void, Never> {
        enter(account)
        handed[device] = body
        return run()
    }

    /// A device of ours asks for it (129). Answered without asking anybody in turn: two devices that
    /// both have none would ask each other for ever.
    @discardableResult
    func receiveRequest(_ body: Data, from device: String, account: String) -> Task<Void, Never> {
        enter(account)
        requests[device] = body
        return run()
    }

    /// The twelve words are at hand: they sign the key, so that contacts who know our address take a
    /// later one by them. Held for one pass and no longer; nobody is asked for the words for this.
    @discardableResult
    func sign(withPhrase words: String) -> Task<Void, Never> {
        phrase = words
        return run()
    }

    /// The account came back by its twelve words, to this device alone. Its key left with the devices
    /// that held it, so the words make the next one, once the server lists this device with its keys:
    /// the `refresh` after they are published.
    func recovered(_ account: String, withPhrase words: String) {
        enter(account)
        recovered = words
    }

    /// A new key by the twelve words: a device was lost or stolen. `staying`, this device among them,
    /// are the account's from then on, and the server takes the rest off. Returns once the server
    /// lists the new key.
    func replace(withPhrase words: String, staying: Set<String>) async throws {
        try await withCheckedThrowingContinuation { done in
            replacements.append(Replacement(words: words, staying: staying, done: done))
            run()
        }
    }

    /// The account left this device.
    func forget() {
        account = nil
        clear()
    }

    // MARK: - One pass at a time

    private func enter(_ account: String) {
        guard self.account != account else { return }
        self.account = account
        clear()
    }

    private func clear() {
        state = nil
        handed = [:]
        requests = [:]
        recovered = nil
        unanswered = nil
    }

    @discardableResult
    private func run() -> Task<Void, Never> {
        wanted = true
        if let running { return running }
        let task = Task {
            while wanted {
                wanted = false
                await replaceWhatIsAsked()
                await pass()
            }
            running = nil
        }
        running = task
        return task
    }

    private func replaceWhatIsAsked() async {
        while !replacements.isEmpty {
            let next = replacements.removeFirst()
            do {
                guard let current = d.currentAccount(), !current.isEmpty else { throw CancellationError() }
                enter(current)
                try await replaceKey(current, words: next.words, staying: next.staying)
                next.done.resume()
            } catch {
                Log.error("ACCOUNT_KEY: not replaced: \(error)", category: "Crypto")
                next.done.resume(throwing: error)
            }
        }
        guard let current = d.currentAccount(), !current.isEmpty else { return }
        enter(current)
        guard let words = recovered else { return }
        do {
            try await replaceKey(current, words: words, staying: nil)
            recovered = nil
        } catch {
            Log.error("ACCOUNT_KEY: recovered, the key not replaced yet: \(error)", category: "Crypto")
        }
    }

    /// Until the server lists the new key. `staying` nil: after a recovery, every device listed stays,
    /// and a key this device holds already will do.
    private func replaceKey(_ accountId: String, words: String, staying: Set<String>?) async throws {
        var failure: Error = AccountKeyListing.FetchError.changesWhileRead
        for _ in 0..<Self.maxUploads {
            let listing = try await list(accountId)
            // The key that went out before is ours from the moment the server lists it.
            let step = try d.step(listing)
            let arrived = unanswered.map { $0.upload.publicKey == listing.key?.publicKey && $0.staying == staying }
            if arrived == true || (staying == nil && step.standing == .held) {
                unanswered = nil
                // The first key of an account may have gone out without the words.
                phrase = words
                Log.info("ACCOUNT_KEY: replaced generation=\(listing.key?.generation ?? 0)", category: "Crypto")
                return
            }
            let stay = staying ?? Set(listing.devices.map(\.device.deviceId))
            let next = (listing.key?.generation ?? 0) + 1
            let upload: AccountKeyUpload
            if let sent = unanswered, sent.upload.generation == next, sent.staying == stay {
                upload = sent.upload
            } else {
                upload = try d.replace(listing, words, stay.sorted())
            }
            unanswered = (upload, stay)
            do {
                try await d.publishReplacement(upload)
            } catch {
                failure = error
                if Self.listingMovedOn(error) {
                    unanswered = nil
                } else if Self.refused(error) {
                    unanswered = nil
                    throw error
                }
                Log.info("ACCOUNT_KEY: replacement not confirmed: \(error) — read again", category: "Crypto")
            }
        }
        throw failure
    }

    private func pass() async {
        let asking = asks
        let words = phrase
        asks = false
        phrase = nil
        guard let current = d.currentAccount(), !current.isEmpty else { return }
        enter(current)
        do {
            try await pass(current, asking: asking, words: words)
        } catch {
            Log.error("ACCOUNT_KEY: not settled: \(error)", category: "Crypto")
        }
    }

    private func pass(_ accountId: String, asking: Bool, words: String?) async throws {
        var listing = try await list(accountId)
        takeHanded(&listing)
        var step = try d.step(listing)
        var uploads = 0
        while let upload = step.upload, uploads < Self.maxUploads {
            uploads += 1
            do {
                try await d.publish(upload)
            } catch where Self.listingMovedOn(error) {
                Log.info("ACCOUNT_KEY: the account changed meanwhile — read again", category: "Crypto")
            }
            listing = try await list(accountId)
            step = try d.step(listing)
        }
        state = State(
            standing: step.standing, unknown: Set(step.unknown), outdated: Set(step.outdated),
            needsWords: step.standing == .waiting && step.ask.isEmpty && step.unknown.isEmpty
        )
        Log.info(
            "ACCOUNT_KEY: \(step.standing) generation=\(listing.key?.generation ?? 0) devices=\(listing.devices.count) "
                + "unknown=[\(Self.short(step.unknown))] outdated=[\(Self.short(step.outdated))] uploads=\(uploads)",
            category: "Crypto"
        )
        if asking, let request = step.request, !step.ask.isEmpty {
            let sent = await d.send(.accountKeyRequest, request, Set(step.ask), accountId)
            Log.info("ACCOUNT_KEY: asked [\(Self.short(step.ask))] sent=\(sent)", category: "Crypto")
        }
        await answerRequests(listing)
        if let words, step.standing == .held, let upload = try d.sign(listing, words) {
            try await d.publish(upload)
            Log.info("ACCOUNT_KEY: signed by the phrase", category: "Crypto")
        }
    }

    private func list(_ accountId: String) async throws -> OwnAccountListing {
        let listing = try await d.fetch(accountId)
        // Left while the server was answering: the core that is up may be another account's by now.
        guard d.currentAccount() == accountId else { throw CancellationError() }
        return listing.own(accountId: accountId, address: d.address(), pins: d.pins(accountId))
    }

    private func takeHanded(_ listing: inout OwnAccountListing) {
        for (device, body) in handed {
            handed[device] = nil
            do {
                let taken = try d.take(listing, device, body)
                Log.info("ACCOUNT_KEY: taken from \(device.prefix(8))…", category: "Crypto")
                if listing.address == nil, let address = taken.address {
                    d.rememberAddress(address)
                    listing.address = address
                }
            } catch {
                Log.error("ACCOUNT_KEY: from \(device.prefix(8))… not taken: \(error)", category: "Crypto")
            }
        }
    }

    private func answerRequests(_ listing: OwnAccountListing) async {
        for (device, request) in requests {
            guard listing.devices.contains(where: { $0.device.deviceId == device }) else {
                requests[device] = nil
                continue
            }
            do {
                guard let body = try d.answer(listing, device, request) else {
                    Log.info("ACCOUNT_KEY: \(device.prefix(8))… asked, not answered yet", category: "Crypto")
                    continue
                }
                let sent = await d.send(.accountKey, body, [device], listing.accountId)
                Log.info("ACCOUNT_KEY: handed to \(device.prefix(8))… sent=\(sent)", category: "Crypto")
                // One that came while this went out is another request.
                if sent, requests[device] == request { requests[device] = nil }
            } catch {
                Log.error("ACCOUNT_KEY: \(device.prefix(8))… not answered: \(error)", category: "Crypto")
            }
        }
    }

    /// Another device's key came first, or a device was taken off: what the server lists now says
    /// what to do. Anything else is a failure, and the next pass starts over.
    private static func listingMovedOn(_ error: Error) -> Bool {
        guard let code = (error as? RPCError)?.code else { return false }
        return code == .alreadyExists || code == .failedPrecondition
    }

    /// The server looked at it and said no. Anything else may have come after it was written.
    private static func refused(_ error: Error) -> Bool {
        switch (error as? RPCError)?.code {
        case .invalidArgument, .permissionDenied, .unauthenticated, .unimplemented, .resourceExhausted: return true
        default: return false
        }
    }

    private static func short(_ devices: [String]) -> String {
        devices.map { String($0.prefix(8)) }.joined(separator: ",")
    }
}

extension AccountKeyService.Dependencies {
    static var live: Self {
        Self(
            currentAccount: { AuthSessionManager.shared.currentUserId },
            fetch: { try await AccountKeyListing.fetch($0) },
            step: { try CryptoManager.shared.accountKeyStep($0) },
            take: { try CryptoManager.shared.takeAccountKey($0, from: $1, body: $2) },
            answer: { try CryptoManager.shared.answerAccountKeyRequest($0, from: $1, request: $2) },
            sign: { try CryptoManager.shared.signAccountKey($0, withPhrase: $1) },
            publish: { try await AuthServiceClient.shared.publishAccountKey(.init($0)) },
            replace: { try CryptoManager.shared.replaceAccountKey($0, withPhrase: $1, staying: $2) },
            publishReplacement: { try await AuthServiceClient.shared.replaceAccountKey(.init($0)) },
            send: { await MultiDeviceSendCoordinator.shared.sendAccountKeyFrame($0, body: $1, to: $2, account: $3) },
            address: { AccountAddress.own() },
            rememberAddress: { AccountAddress.rememberOwn($0) },
            pins: { DeviceLinkPendingPin.trust(forUserId: $0).core }
        )
    }
}
