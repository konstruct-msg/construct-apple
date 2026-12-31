//
//  NativeProxyEffector.swift
//  Construct Messenger
//
//  Concrete `ProxyEffector` that owns an `VeilProxy` actor and a `RelayPool` to
//  remember what the dials showed of each front. This is the bridge between the FSM
//  and the VEIL proxy lifecycle. Which front is dialled, and when, is the core's rule.
//

import Foundation

actor NativeProxyEffector: ProxyEffector {
    private let proxy: VeilProxy
    private var pool: RelayPool
    /// Brings the proxy up on one of these, in this order — `proxy.ensure`, or a test's stand-in.
    private let ensure: @Sendable ([VeilRelay]) async throws -> VeilProxyEnsureResult
    /// Tells `VeilProxyManager` about failures and errors; off in a test, where that would ask the
    /// server by made-up addresses.
    private let reportsToManager: Bool

    init(initialRelays: [VeilRelay], blockedPenalty: [String: Int]) {
        let proxy = VeilProxy()
        self.proxy = proxy
        self.pool = RelayPool(relays: initialRelays, blockedPenalty: blockedPenalty)
        self.ensure = { try await proxy.ensure($0) }
        self.reportsToManager = true
    }

    #if DEBUG
    init(initialRelays: [VeilRelay], ensure: @escaping @Sendable ([VeilRelay]) async throws -> VeilProxyEnsureResult) {
        self.proxy = VeilProxy()
        self.pool = RelayPool(relays: initialRelays)
        self.ensure = ensure
        self.reportsToManager = false
    }
    #endif

    /// Whether the port the proxy gave us is still held. Not `veil_is_alive`: it misses a port
    /// iOS reclaimed during a suspend, and on the native-TLS path — where Swift, not the Rust
    /// coordinator, owns the listener — it says "no" while the port works, which restarted a
    /// healthy proxy on every return to the foreground (2026-10-02). Not a connect either: that
    /// opens a tunnel. `LocalListenerProbe` binds the port instead.
    func listenerIsAlive() async -> Bool {
        guard let port = await proxy.port else { return false }
        return LocalListenerProbe.isHeld(port: port)
    }

    /// Bring the proxy up on the first front that answers (`FrontRace`). Only when every one
    /// tried has failed does the router see a failure and cool down: on 2026-10-14 a phone sat out
    /// a 29 s cooldown after its first front failed, with three working fronts configured beside it.
    func start() async -> TransportEvent {
        guard !pool.isEmpty else {
            return .proxyStartFailed(relay: nil, reason: "relay pool empty")
        }
        let store = VeilLearnedFrontStore.shared
        // Last gate before a dial. If this device learned a pin for the address, the relay
        // handed to the proxy must carry that exact pin — anything else means the pin was lost
        // or overwritten somewhere in the build path, and dialing a vouched front unpinned would
        // hand its traffic to whoever answers on that address.
        let (pinned, unpinned) = pool.relays.reduce(into: ([VeilRelay](), [VeilRelay]())) { split, relay in
            let learned = store.pin(for: relay.address)
            if learned == nil || learned == relay.pinnedSpki?.lowercased() { split.0.append(relay) } else { split.1.append(relay) }
        }
        for relay in unpinned { await failed(relay.address) }
        guard !pinned.isEmpty else {
            return .proxyStartFailed(relay: unpinned.first?.address, reason: "learned front offered without its pin")
        }

        let order = pool.order(of: pinned, isDisputed: store.isDisputed)
        do {
            let up = try await ensure(order)
            await note(up.results)
            if reportsToManager {
                await VeilProxyManager.shared.reportLastError(nil)
                await VeilProxyManager.shared.handleRelayUp(up.relay)
            }
            return .proxyStarted(relay: up.relay, port: up.port, restarted: up.restarted, method: up.method)
        } catch VeilProxyError.stopped {
            // On purpose, not a front's fault: nothing is held against any.
            return .proxyStartFailed(relay: order.first?.address, reason: VeilProxyError.stopped.localizedDescription)
        } catch {
            if case VeilProxyError.allFailed(_, let results) = error { await note(results) }
            // Prefer the clean, real reason (veil_last_error → VeilProxyRuntimeError)
            // over the raw nested enum description.
            let reason = (error as? VeilProxyError)?.localizedDescription ?? "\(error)"
            if reportsToManager { await VeilProxyManager.shared.reportLastError(reason) }
            Log.info("VEIL: no front came up — \(reason)", category: "VEIL")
            return .proxyStartFailed(relay: order.last?.address, reason: reason)
        }
    }

    private func note(_ results: [FrontResult]) async {
        pool.note(results)
        guard reportsToManager else { return }
        for result in results where result.standing == .failed {
            await VeilProxyManager.shared.handleRelayUnavailable(result.address)
        }
    }

    private func failed(_ address: String) async {
        pool.recordFailure(address: address)
        if reportsToManager { await VeilProxyManager.shared.handleRelayUnavailable(address) }
    }

    func stop() async {
        await proxy.stop()
    }

    func demote(relay address: String) async {
        await failed(address)
        Log.info("VEIL: \(address) demoted — the rotation blames it", category: "VEIL")
    }

    func updateRelays(_ relays: [VeilRelay]) async {
        pool = pool.with(relays: relays)
    }

    func networkChanged() async {
        pool.networkChanged()
    }

    #if DEBUG
    func orderForTesting() -> [String] { pool.order(of: pool.relays, isDisputed: { _ in false }).map(\.address) }
    #endif
}
