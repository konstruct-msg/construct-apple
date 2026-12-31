//
//  RelayPool.swift
//  Construct Messenger
//
//  The fronts VEIL may dial and what the dials of this process showed of each, for the order of
//  the next start. The order itself is the core's (`frontDialOrder`). A front is only put behind
//  the others, never dropped, so the connection loop never stalls on an empty list.
//

import Foundation

struct RelayPool {

    // MARK: - State

    /// Newest first: `VeilRelaySelector.cachedRelayAddresses`.
    let relays: [VeilRelay]

    /// Failures since the front last came up, on this network.
    private var failures: [String: Int] = [:]

    /// Fronts still silent when another came up, that have not come up since.
    private var silent: Set<String> = []

    /// Persistent deprioritisation weight for relays whose WebTunnel endpoint is carrier-blocked
    /// (HTTP 404 response), as stored by `WebTunnelPenaltyStore`. Survives `networkChanged()`.
    private var webTunnelBlockedPenalty: [String: Int] = [:]

    // MARK: - Init

    init(relays: [VeilRelay], blockedPenalty: [String: Int] = [:]) {
        self.relays = relays
        self.webTunnelBlockedPenalty = blockedPenalty
    }

    /// The same memory over another list: the pool is rebuilt on every VEIL enable, every change in
    /// local discovery and every voucher, and a front this network cannot reach must not come back
    /// to the head of it each time (2026-10-14: one phone retried it for 16 minutes with three
    /// working fronts configured beside it).
    func with(relays: [VeilRelay]) -> RelayPool {
        let present = Set(relays.map(\.address))
        var pool = RelayPool(relays: relays, blockedPenalty: webTunnelBlockedPenalty)
        pool.failures = failures.filter { present.contains($0.key) }
        pool.silent = silent.intersection(present)
        return pool
    }

    // MARK: - Order

    /// The fronts one start tries, first to dial first. One with no ticket cannot carry a tunnel
    /// and takes no place from those that have one.
    func order(of candidates: [VeilRelay], isDisputed: (String) -> Bool) -> [VeilRelay] {
        let ticketed = candidates.filter(\.hasTicket)
        let from = ticketed.isEmpty ? candidates : ticketed
        let order = frontDialOrder(fronts: from.map {
            FrontCandidate(
                address: $0.address,
                // Unpinned, it is known by its address alone: no other front is the same machine.
                spki: $0.pinnedSpki?.lowercased() ?? $0.address,
                failures: UInt32(failures[$0.address, default: 0] + webTunnelBlockedPenalty[$0.address, default: 0]),
                silent: silent.contains($0.address),
                disputed: isDisputed($0.address)
            )
        })
        return order.compactMap { address in from.first { $0.address == address } }
    }

    // MARK: - Feedback

    mutating func note(_ results: [FrontResult]) {
        for result in results {
            switch result.standing {
            case .cameUp:
                failures[result.address] = nil
                silent.remove(result.address)
                webTunnelBlockedPenalty[result.address] = nil
            case .failed:
                recordFailure(address: result.address)
            case .silent:
                silent.insert(result.address)
            }
        }
    }

    mutating func recordFailure(address: String) {
        failures[address, default: 0] += 1
    }

    /// What was seen on the network before says nothing about this one.
    mutating func networkChanged() {
        failures = [:]
        silent = []
    }

    var isEmpty: Bool { relays.isEmpty }
}
