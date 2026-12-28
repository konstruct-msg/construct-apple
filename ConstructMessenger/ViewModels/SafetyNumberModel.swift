//
//  SafetyNumberModel.swift
//  Construct Messenger
//
//  Safety Numbers of a contact: the numbers of their account's key beside ours, or, while their
//  account has no key, one number per device (`SafetyNumberView` computes those itself).
//

import Foundation
import Observation

@MainActor
@Observable
final class SafetyNumberModel {

    struct AccountNumbers: Equatable {
        /// Nil: this device does not hold our account's key yet.
        let own: String?
        let theirs: String
    }

    enum State: Equatable {
        case loading
        case account(AccountNumbers)
        /// `loaded` is false when the server did not answer: there may be a key.
        case devices(loaded: Bool)
    }

    enum Check: Equatable {
        case not, working, failed
        /// The key is taken; `deviceLeft`: a device of theirs is not spoken for by it.
        case matched(deviceLeft: Bool)
    }

    struct Dependencies {
        var listing: (String) async throws -> AccountKeyListing = { try await AccountKeyListing.fetch($0) }
        var ownNumbers: () async -> String? = {
            guard let accountId = await AuthSessionManager.shared.currentUserId else { return nil }
            do {
                return try CryptoManager.shared.ownAccountCode(of: accountId)
            } catch {
                Log.error("Own safety numbers not read: \(error)", category: "Security")
                return nil
            }
        }
        /// The device left out, if any (`PeerDeviceVetting.check`).
        var check: (String, AccountKeyListing, String) async throws -> Bool = {
            try await PeerDeviceVetting.check($0, listing: $1, code: $2)
        }
    }

    let contactId: String
    private(set) var state = State.loading
    private(set) var check = Check.not
    /// The key whose numbers are on the screen: what the person compares is what is taken, whatever
    /// the server lists by then.
    private var shown: AccountKeyListing?
    private let dependencies: Dependencies

    init(contactId: String, dependencies: Dependencies = .init()) {
        self.contactId = contactId
        self.dependencies = dependencies
    }

    var isMatched: Bool {
        if case .matched = check { return true }
        return false
    }

    var deviceIds: [String] { KeyChangeUX.safetyDeviceIds(ofContact: contactId) }

    func load() async {
        state = .loading
        check = .not
        shown = nil
        do {
            let listing = try await dependencies.listing(contactId)
            guard let key = listing.key else {
                state = .devices(loaded: true)
                return
            }
            guard let theirs = contactAccountCode(accountId: contactId, key: key) else {
                Log.error("Safety numbers: no code for the key of \(contactId.prefix(8))…", category: "Security")
                state = .devices(loaded: false)
                return
            }
            shown = listing
            state = .account(AccountNumbers(own: await dependencies.ownNumbers(), theirs: theirs))
        } catch {
            Log.info("Safety numbers of \(contactId.prefix(8))… not loaded: \(error)", category: "Security")
            state = .devices(loaded: false)
        }
    }

    /// The person compared the numbers on the screen and says they match.
    func numbersMatch() async {
        guard let shown, case .account(let numbers) = state, check != .working else { return }
        check = .working
        do {
            check = .matched(deviceLeft: try await dependencies.check(contactId, shown, numbers.theirs))
        } catch {
            check = .failed
        }
    }
}
