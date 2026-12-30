//
//  ServerTrustClient.swift
//  Construct Messenger
//
//  The server's public trust material — the signed manifest and the server-key delegations —
//  asked over gRPC, so a client with VEIL `on` receives it through the tunnel instead of going
//  around it to `/.well-known` (vault decisions/veil-on-never-goes-direct.md). For the delegations
//  it is the only source, in every mode; when to ask is `ServerTrustRefresh`.
//
//  Nothing here is trusted for having arrived this way: the manifest goes through the same
//  signature and freshness check as the HTTPS fetch (`VeilCertFetcher.acceptManifest`), the
//  delegations through the core's root check, and both are stored by the same rule.
//

import Foundation
import GRPCCore

enum ServerTrustClient {

    /// Ask the server and store what verifies. Under `on` with no tunnel up the channel refuses
    /// (`VeilTunnelNotUp`) and nothing is asked; the cache stands.
    @discardableResult
    static func refresh() async -> VeilCertFetcher.AcceptedManifest? {
        let response: Shared_Proto_Services_V1_GetServerTrustResponse
        do {
            response = try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.serverTrust) { grpcClient in
                let client = Shared_Proto_Services_V1_ServerTrustService.Client(wrapping: grpcClient)
                return try await client.getServerTrust(request: .init(message: .init()))
            }
        } catch {
            Log.debug("ServerTrust: not refreshed — \(error)", category: "VEIL")
            return nil
        }
        return apply(response)
    }

    /// What a response changes, apart from the network. An empty field leaves the cache alone:
    /// the server has nothing to say about it, which is not the same as "forget it".
    @discardableResult
    static func apply(_ response: Shared_Proto_Services_V1_GetServerTrustResponse) -> VeilCertFetcher.AcceptedManifest? {
        ServerKeyManager.storeServerDelegations(response.delegations)
        ServerKeyManager.noteServerTrustAnswered()
        guard !response.signedManifest.isEmpty else { return nil }
        do {
            return try VeilCertFetcher.shared.acceptManifest(response.signedManifest, source: "ServerTrustService")
        } catch {
            Log.error("ServerTrust: manifest unreadable — \(error)", category: "VEIL")
            return nil
        }
    }
}

/// Asks for the delegations of the server's signing keys when the core's rule says it is time
/// (`serverTrustAskDue`), one ask at a time.
///
/// Until 2026-12-30 they were asked for together with the token key and by its age. That key also
/// arrives with every sender certificate, once a day, so its age said nothing about the
/// delegations, and nothing asked when one was missing (vault todo 479).
actor ServerTrustRefresh {
    static let shared = ServerTrustRefresh(ask: { _ = await ServerTrustClient.refresh() })

    private let ask: @Sendable () async -> Void
    private var inFlight: Task<Void, Never>?

    init(ask: @escaping @Sendable () async -> Void) {
        self.ask = ask
    }

    /// Returns when the server has answered, or at once when there is nothing to ask. An ask
    /// already under way serves this need too.
    func ifDue(_ need: ServerTrustNeed) async {
        if let inFlight {
            await inFlight.value
            return
        }
        guard serverTrustAskDue(
            need: need,
            answeredAtS: ServerKeyManager.serverTrustAnsweredAt(),
            nowS: Int64(Date().timeIntervalSince1970)
        ) else { return }
        let task = Task { await ask() }
        inFlight = task
        await task.value
        inFlight = nil
    }

    /// `open`, and once more when it waited for a server key and asking brought another set of
    /// them. The set is compared, not the answer: the one that came may be from an ask that ended
    /// while `open` ran.
    @MainActor
    static func openHoldingTheKey(
        _ open: () throws -> ReceivingOpenResult,
        held: () -> [Data],
        askForMissing: () async -> Void
    ) async rethrows -> ReceivingOpenResult {
        let before = held()
        let first = try open()
        guard first.awaitingServerKey else { return first }
        await askForMissing()
        return held() == before ? first : try open()
    }

    @MainActor
    static func openHoldingTheKey(_ open: () throws -> ReceivingOpenResult) async rethrows -> ReceivingOpenResult {
        try await openHoldingTheKey(
            open,
            held: { ServerKeyManager.cachedServerDelegations() },
            askForMissing: { await shared.ifDue(.keyMissing) }
        )
    }
}
