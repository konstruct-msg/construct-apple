//
//  AccessRequest.swift
//  Construct Messenger
//
//  "Get access" in the network settings: the first way around a block, asked for by the person.
//
//  The link the server gives here is the one it gives for somebody else (`IssueBootstrapVoucher`),
//  taken like one that was scanned. The app never asks on its own while it holds no front
//  (`VeilTicketKeeper.keep`): that would hand one to every account. A tap is a person who wants it.
//  See construct-docs decisions/first-front-on-a-tap.md.
//

import Foundation
import Observation

/// What the settings show under "Censorship protection".
struct AccessSetup: Equatable {
    /// Say whether access is there, and take a link.
    let showsAccess: Bool
    /// Offer to ask the server for it.
    let offersRequest: Bool
    let footerKey: String

    init(mode: VeilMode, configured: Bool, signedIn: Bool, serverGives: Bool) {
        showsAccess = mode != .off
        // Under "On" without access nothing goes out, this request included
        // (decisions/veil-on-never-goes-direct.md). There the way in is a link.
        offersRequest = mode == .auto && !configured && signedIn && serverGives
        switch mode {
        case .off:
            footerKey = "censorship_protection_footer_off"
        case .auto:
            footerKey = configured ? "censorship_protection_footer_auto" : "censorship_protection_footer_auto_no_access"
        case .on:
            footerKey = configured ? "censorship_protection_footer_on" : "censorship_protection_footer_on_no_access"
        }
    }
}

@MainActor
@Observable
final class AccessRequest {

    enum State: Equatable {
        case idle, asking, received
        /// Three links a day for an account, the ones given to others included.
        case quota
        case unavailable
        case failed
    }

    private(set) var state: State = .idle

    /// Ask for a link and take it; nil when the server gives none.
    private let ask: () async throws -> String?
    /// Put what came into use.
    private let use: () async -> Void

    init(
        ask: @escaping () async throws -> String? = { try await VeilTicketIssue.askUnnamed() },
        use: @escaping () async -> Void = { await VeilVoucherRedemption.armTransport() }
    ) {
        self.ask = ask
        self.use = use
    }

    func send() async {
        guard state != .asking else { return }
        state = .asking
        do {
            guard try await ask() != nil else {
                state = .unavailable
                return
            }
            await use()
            state = .received
        } catch {
            Log.error("Access request failed: \(error)", category: "VEIL")
            if case .quota = VeilVoucherViewModel.state(for: error) { state = .quota } else { state = .failed }
        }
    }

    /// What to say about it, or nil. That access is there the settings say themselves.
    var messageKey: String? {
        switch state {
        case .idle, .asking, .received: return nil
        case .quota: return "access_quota"
        case .unavailable: return "veil_voucher_unavailable"
        case .failed: return "access_get_failed"
        }
    }
}
