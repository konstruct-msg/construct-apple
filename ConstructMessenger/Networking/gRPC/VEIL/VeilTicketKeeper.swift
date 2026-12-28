//
//  VeilTicketKeeper.swift
//  Construct Messenger
//
//  Gets the tickets this device dials VEIL fronts with, and keeps them from running out.
//
//  Which front to ask the server by, and for which ticket, is the core's rule
//  (`nextFrontAsk`); this file tells it what the device holds, sends the request it names and
//  stores the answer. Until 2026-12 four classes here each decided a part of it — first issue,
//  renewal, the key-bound ticket, the spare fronts — and a front the server had retired was
//  asked for every minute while the others waited behind it
//  (construct-docs decisions/short-wait-only-with-somewhere-to-go.md).
//
//  The request travels over whatever path is up; the front's address is only a name in it.
//

import Foundation
import GRPCCore

@MainActor
final class VeilTicketKeeper {

    /// What the keeper needs of the world, so a test can stand in for the Keychain and the server.
    struct Dependencies {
        /// Addresses held, newest first.
        var addresses: () -> [String]
        /// When each ticket for an address ends; nil when there is none or it does not read.
        var bearerUntil: (String) -> Int64?
        var keyBoundUntil: (String) -> Int64?
        /// A dial to it met another key than its pin (`VeilLearnedFrontStore.isDisputed`).
        var isDisputed: (String) -> Bool
        var isSignedIn: () -> Bool
        /// Ask by a front's address and store what comes; the addresses tickets were stored for.
        var ask: (_ address: String, _ ticket: FrontTicket) async throws -> [String]
        /// Ask for a front without naming one. `nil`: not possible now.
        var askUnnamed: () async throws -> String?
        /// New fronts or tickets: the router dials from a snapshot of them.
        var changed: () async -> Void
        var now: () -> Date
    }

    static let shared = VeilTicketKeeper(dependencies: .live)

    /// Between asks for a ticket that is due. A voucher's lasts 45 minutes, so it must be short.
    static let dueInterval: TimeInterval = 60
    /// Between asks for spare fronts: they matter only before the next front is lost.
    static let spareInterval: TimeInterval = 10 * 60
    /// Between asks without a name. The server gives an account three links a day.
    static let unnamedInterval: TimeInterval = 8 * 60 * 60

    private let deps: Dependencies

    // Of this process only: what the server or a network answered is not written down
    // (decisions/no-client-side-network-learning.md).
    private var unknown: Set<String> = []
    private var askedInVain: [String: UInt32] = [:]
    private var failing: Set<String> = []

    private enum Kind: Hashable { case due, spares, unnamed }
    private var lastAsk: [Kind: Date] = [:]
    private var running: Task<Void, Never>?

    init(dependencies: Dependencies) {
        deps = dependencies
    }

    // MARK: - What the device holds

    /// The fronts as the core's rules read them. `inUse`: the one that carries the traffic.
    func heldFronts(inUse: String? = nil) -> [HeldFront] {
        var seen = Set<String>()
        return (deps.addresses() + [inUse].compactMap { $0 })
            .filter { !$0.isEmpty && seen.insert($0).inserted }
            .map { address in
                HeldFront(
                    address: address,
                    bearerUntilS: deps.bearerUntil(address),
                    keyBoundUntilS: deps.keyBoundUntil(address),
                    inUse: address == inUse,
                    failing: failing.contains(address),
                    disputed: deps.isDisputed(address),
                    unknown: unknown.contains(address),
                    askedInVain: askedInVain[address] ?? 0
                )
            }
    }

    // MARK: - What the dialler saw

    func frontFailed(_ address: String) { failing.insert(address) }
    func frontCameUp(_ address: String) { failing.remove(address) }
    /// What failed on the network before says nothing about this one.
    func networkChanged() { failing.removeAll() }

    // MARK: - Asking

    /// Ask for what is due, if anything is. Safe to call often: one request at a time, and no
    /// sooner than the interval of its kind.
    func keep(inUse: String?) {
        // Every request here needs a session; without one it would only spend the interval.
        guard running == nil, deps.isSignedIn() else { return }
        let held = heldFronts(inUse: inUse)
        let now = deps.now()
        let next = nextFrontAsk(fronts: held, nowS: Int64(now.timeIntervalSince1970))
        let kind: Kind
        switch next {
        case .noneDue:
            return
        case .unnamed:
            // A device that never had a front gets one from a link, or when the person asks for it
            // (`AccessRequest`). Asking for it here would hand a front to every account, whether
            // or not it will ever need one.
            guard !held.isEmpty else { return }
            kind = .unnamed
        case .by(_, let ticket):
            kind = ticket == .spares ? .spares : .due
        }
        guard mayAsk(kind, now: now) else { return }
        lastAsk[kind] = now
        running = Task { [weak self] in
            await self?.perform(next)
            self?.running = nil
        }
    }

    /// VEIL was switched off: what is under way is not wanted any more.
    func cancel() {
        running?.cancel()
    }

    private func mayAsk(_ kind: Kind, now: Date) -> Bool {
        guard let last = lastAsk[kind] else { return true }
        let interval: TimeInterval
        switch kind {
        case .due: interval = Self.dueInterval
        case .spares: interval = Self.spareInterval
        case .unnamed: interval = Self.unnamedInterval
        }
        return now.timeIntervalSince(last) >= interval
    }

    private func perform(_ ask: FrontAsk) async {
        switch ask {
        case .noneDue:
            return
        case .unnamed:
            Log.info("VEIL tickets: the server knows none of the fronts held — asking for another", category: "VEIL")
            do {
                guard let address = try await deps.askUnnamed() else { return }
                received([address])
                await deps.changed()
            } catch {
                Log.error("VEIL tickets: no front given: \(error)", category: "VEIL")
            }
        case .by(let address, let ticket):
            Log.info("VEIL tickets: asking by \(address) for \(ticket)", category: "VEIL")
            do {
                let stored = try await deps.ask(address, ticket)
                received(stored)
                if !stored.contains(address) { askedInVain[address, default: 0] += 1 }
                if !stored.isEmpty { await deps.changed() }
            } catch {
                // Stopped by us: it says nothing about the front.
                if Task.isCancelled { return }
                askedInVain[address, default: 0] += 1
                if (error as? RPCError)?.code == .notFound {
                    unknown.insert(address)
                    Log.info("VEIL tickets: the server does not have \(address) — not asked by until a restart", category: "VEIL")
                } else {
                    Log.error("VEIL tickets: asking by \(address) failed: \(error)", category: "VEIL")
                }
            }
        }
    }

    private func received(_ addresses: [String]) {
        for address in addresses {
            unknown.remove(address)
            askedInVain[address] = nil
        }
    }

    #if DEBUG
    /// The request under way, for a test to wait on.
    func settle() async { await running?.value }
    #endif
}

// MARK: - Live

extension VeilTicketKeeper.Dependencies {

    @MainActor
    static var live: Self {
        Self(
            addresses: { VeilLearnedFrontStore.shared.all().map(\.address) + VEILConfig.hardcodedRelayAddresses },
            bearerUntil: { VeilTicketStore.ticket(for: $0).flatMap(VeilTicketReading.bearerUntil) },
            keyBoundUntil: { VeilCapabilityV2Store.capability(for: $0).flatMap(VeilTicketReading.keyBoundUntil) },
            isDisputed: { VeilLearnedFrontStore.shared.isDisputed($0) },
            isSignedIn: { KeychainManager.shared.loadSessionToken() != nil },
            ask: { try await VeilTicketIssue.ask(by: $0, for: $1) },
            askUnnamed: { try await VeilTicketIssue.askUnnamed() },
            changed: { await TransportRouter.shared.updateRelays(RelaySnapshot.snapshotRelays()) },
            now: Date.init
        )
    }
}

/// When a stored ticket ends. One that does not read, or whose signature fails, is none at all.
enum VeilTicketReading {
    static func bearerUntil(_ ticket: String) -> Int64? {
        (try? VeilConfigImporter.parseCapability(ticket)).map { end($0.notAfter) }
    }

    static func keyBoundUntil(_ ticket: String) -> Int64? {
        (try? VeilConfigImporter.parseCapabilityV2(ticket)).map { end($0.notAfter) }
    }

    /// Zero in a ticket means no end.
    static func end(_ notAfter: UInt64) -> Int64 {
        notAfter == 0 ? .max : Int64(clamping: notAfter)
    }
}

/// The request itself, and what is checked before anything of the answer is kept.
@MainActor
enum VeilTicketIssue {

    /// Returns the addresses a ticket was stored for. The spare fronts come with any answer; they
    /// are asked for with this device's key, so each arrives with nothing left due.
    static func ask(by address: String, for ticket: FrontTicket) async throws -> [String] {
        let veilPk = ticket == .bearer ? nil : VeilAccessKeyStore.shared.veilPk
        let issued = try await VeilServiceClient.shared.issueCapability(relayAddress: address, veilPk: veilPk)
        var stored = VeilAlternatesCache.store(issued.alternates)
        if keep(issued, askedBy: address, veilPk: veilPk) { stored.append(address) }
        return stored
    }

    /// A link to a front the server picks, taken like one that was scanned.
    static func askUnnamed() async throws -> String? {
        guard VeilVoucherAvailability.isOffered else { return nil }
        do {
            let voucher = try await VeilServiceClient.shared.issueBootstrapVoucher()
            return try VeilConfigImporter.importScannedOrPasted(voucher.configURI).get()
        } catch let error as RPCError where error.code == .unimplemented {
            VeilVoucherAvailability.markUnavailable()
            return nil
        }
    }

    /// Whether this is an answer to what was asked: other fronts may come as alternates, never in
    /// place of the one asked by, and a ticket bound to a key only when a key was sent.
    static func answers(address: String, version: UInt32, askedBy asked: String, withKey: Bool) -> Bool {
        address == asked && version == (withKey ? 2 : 1)
    }

    private static func keep(
        _ issued: VeilServiceClient.IssuedCapability, askedBy address: String, veilPk: Data?
    ) -> Bool {
        guard answers(
            address: issued.relayAddress, version: issued.capabilityVersion,
            askedBy: address, withKey: veilPk != nil
        ) else {
            Log.error("VEIL tickets: asked by \(address), got \(issued.relayAddress) v\(issued.capabilityVersion) — refused", category: "VEIL")
            return false
        }
        let blob = issued.capability.base64EncodedString()
        if let rejection = VeilRelayTrust.verifyAndLearn(
            relayAddress: issued.relayAddress,
            spki: issued.spki,
            sni: issued.sni,
            notAfter: issued.notAfter,
            signature: issued.signature,
            capabilityB64: blob,
            capabilityVersion: issued.capabilityVersion
        ) {
            Log.error("VEIL tickets: ticket for \(address) refused — \(rejection.summary)", category: "VEIL")
            PerformanceMetrics.shared.record(.veilPrimaryCapabilityRejected, label: rejection.metricLabel)
            return false
        }
        guard let veilPk else { return VeilTicketStore.store(ticket: blob, for: address) }
        guard (try? VeilConfigImporter.parseCapabilityV2(blob))?.veilPk == veilPk else {
            Log.error("VEIL tickets: ticket for \(address) is bound to another key — refused", category: "VEIL")
            return false
        }
        return VeilCapabilityV2Store.store(capability: blob, for: address)
    }
}
