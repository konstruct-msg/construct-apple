//
//  VeilProxyManager.swift
//  Construct Messenger
//
//  Manages the local obfs4 proxy (construct-veil / VEIL).
//
//  Architecture:
//    [Swift gRPC] → 127.0.0.1:proxyPort (plain TCP, no TLS)
//        → [Rust proxy] → Obfs4Stream → relay:443 (obfuscated)
//        → [relay VPS] → main Construct server
//
//  The proxy lives entirely inside libconstruct_core.a. All C FFI calls are routed
//  through VeilProxy (actor) → VeilProxyRuntime → NativeVeilRuntime.
//  GRPCChannelManager checks isRunning and switches targets automatically.
//

import Foundation
import Combine

/// Manages the construct-veil local TCP proxy for gRPC obfuscation.
@MainActor
final class VeilProxyManager: ObservableObject {

    static let shared = VeilProxyManager()

    private init() {
        // Load persisted mode (or platform default if never set).
        self.mode = VeilProxyStore.loadMode()

        // The router restarts the proxy on a path change. Discovery belongs to the old LAN.
        NotificationCenter.default.addObserver(
            forName: .networkPathChanged,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                VeilTicketKeeper.shared.networkChanged()
                guard let self, self.isRunning else { return }
                self.stop()
            }
        }
    }

    // MARK: - Router-derived state

    // SwiftUI tracks the observable mirror even when these getters are read through this
    // ObservableObject. The manager owns preferences/provisioning, never a second route state.
    var isRunning: Bool { TransportRouterMirror.shared.isUsingVEIL }
    var activeRelay: String? { TransportRouterMirror.shared.state.currentRelay }
    var activeMethod: VeilMethod? { TransportRouterMirror.shared.state.veilMethod }
    @Published private(set) var lastError: String?
    var isOnCooldown: Bool { TransportRouterMirror.shared.state.isOnVeilCooldown }

    // MARK: - Persisted path memory

    /// Persists which path successfully handled gRPC traffic last session.
    /// Used in `.auto` mode to choose initial routing on launch.
    static var lastSuccessfulPath: String? {
        get { VeilProxyStore.lastSuccessfulPath }
        set { VeilProxyStore.lastSuccessfulPath = newValue }
    }

    /// Persisted quality scores for known relays. Loaded from UserDefaults at init;
    /// updated and saved after every success/failure RPC through VEIL.
    var isCurrentRelayVerified: Bool {
        get async {
            let snapshot = await TransportRouter.shared.snapshot()
            if case .veilActive = snapshot.state { return true }
            return false
        }
    }

    /// Quality level for the currently active relay (persisted history).
    @MainActor var currentRelayQuality: RelayQuality {
        guard let active = activeRelay else { return .unknown }
        return qualityForRelay(active)
    }

    /// Quality level for the given relay address from persisted history.
    func qualityForRelay(_ address: String) -> RelayQuality {
        .unknown  // no per-relay history is kept; the router counts failures
    }

    /// An RPC succeeded through `address` — top up that relay's credentials over the
    /// tunnel that just proved it works.
    ///
    /// This replaces `recordRelaySuccess`, which did the same thing and had **no call
    /// sites**: the FSM event it posted is already sent by `GRPCCallExecutor`, so
    /// nothing missed it, and the capability half — the only part that was not
    /// duplicated elsewhere — simply never ran. A voucher-bootstrapped device therefore
    /// never asked for a replacement for the 45-minute B2 it arrived on.
    ///
    /// Called on every VEIL RPC success. `address` is first in line, not the only one: with
    /// nothing due for it, the tunnel it just proved carries the request for another front.
    func noteRelaySuccess(address: String) {
        guard !address.isEmpty else { return }
        ensureCapabilitiesForActiveRelay(preferring: address)
    }


    // MARK: - Cert expiry monitoring

    /// Checks TLS certificate expiry for all known relays from the server-pushed config.
    /// - Expired certs: logs error + triggers an immediate async config refresh.
    /// - Certs expiring within 30 days: logs warning + schedules background refresh.
    ///
    /// Non-blocking: always call as `Task { await checkCertExpiry() }`.
    private func checkCertExpiry() async {
        let allAddresses = VeilRelaySelector.certificateExpiryAddresses()
        let now = Date()
        let thirtyDaysInterval: TimeInterval = 30 * 24 * 3600
        var expiredAddresses:  [String] = []
        var expiringAddresses: [(address: String, daysLeft: Int)] = []

        for address in allAddresses {
            guard let expiry = VeilCertFetcher.certExpiresAtSync(for: address) else { continue }
            let secondsLeft = expiry.timeIntervalSince(now)
            if secondsLeft <= 0 {
                expiredAddresses.append(address)
            } else if secondsLeft < thirtyDaysInterval {
                expiringAddresses.append((address, Int(secondsLeft / 86400)))
            }
        }

        guard !expiredAddresses.isEmpty || !expiringAddresses.isEmpty else { return }

        for addr in expiredAddresses {
            Log.error("TLS cert EXPIRED on relay \(addr) — fetching fresh config", category: "VEIL")
        }
        for (addr, days) in expiringAddresses {
            Log.info("TLS cert expires in \(days) day(s) on relay \(addr) — scheduling refresh", category: "VEIL")
        }

        _ = await VeilCertFetcher.shared.fetchAndCacheRelayConfig(urgent: !expiredAddresses.isEmpty)
        Log.info("Cert expiry refresh completed", category: "VEIL")
    }

    // MARK: - VEIL Mode (tri-state)

    /// The current VEIL operation mode. Persists across launches via UserDefaults.
    /// `.off` = no VEIL, `.auto` = DPI auto-detect (default), `.on` = always VEIL, never direct.
    @Published var mode: VeilMode {
        didSet {
            VeilProxyStore.saveMode(mode)
            Task {
                let censored = CensoredNetworkDetector.isCensored
                await TransportRouter.shared.send(.veilModeChanged(mode, censored: censored))
            }
            if oldValue != mode {
                stop()
                if mode == .off { VeilTicketKeeper.shared.cancel() }
            }
        }
    }

    /// Timestamp of last successful direct probe (TLS handshake). nil if never probed or failed.
    @Published private(set) var lastDirectProbeSuccess: Date?

    var isEnabled: Bool {
        get { mode == .on }
        set { mode = newValue ? .on : .off }
    }

    /// The current effective routing path for traffic.
    /// Updates automatically because it reads the observable router mirror.
    var currentTrafficPath: TrafficPath {
        TransportRouterMirror.shared.state.trafficPath
    }

    /// Whether a bridge cert is available (from Keychain or hardcoded fallback).
    var hasCert: Bool {
        !bridgeCert().isEmpty
    }

    /// Sync cert read: Keychain → hardcoded. Use when async context unavailable.
    func bridgeCert() -> String {
        if let stored = KeychainManager.shared.loadVEILBridgeCert(), !stored.isEmpty {
            return stored
        }
        // obfs4 is retired — no hardcoded bridge cert. Empty bridge line is harmless
        // since obfs4 is excluded from the probe race.
        return ""
    }

    /// Rotates to the next available relay without re-fetching the certificate.
    /// Used for inline relay rotation in performRPC when a relay's obfs4 tunnel
    /// is DPI-blocked but the cert itself is still valid.
    /// Returns true if a different relay was started successfully.
    private func migrateToModeIfNeeded() {
        if VeilProxyStore.needsModeMigration {
            VeilProxyStore.markModeMigrationDone()
            if !VeilProxyStore.hasStoredMode {
                let migrated = VeilMode.migrateFromLegacy()
                mode = migrated
                Log.info("Migrated to VeilMode: \(migrated.rawValue)", category: "VEIL")
            }
        }
    }

    /// User-facing enable path for `.auto` / `.on`.
    ///
    /// Always pulls the latest signed relay config (addresses + cert material) from the
    /// server first — silent, no UI surface for coordinates — then starts the proxy if
    /// the current mode actually needs VEIL. Failures fall back to cache / seed relays.
    ///
    /// - `.on`: fetches config, then forces a VEIL probe via the transport router.
    /// - `.auto`: fetches config so the pool is warm; only starts the proxy when the
    ///   transport layer already prefers VEIL (direct path is blocked).
    func refreshConfigAndStartIfNeeded() async {
        migrateToModeIfNeeded()
        guard mode != .off else {
            Log.info("VEIL enable skipped — mode is off", category: "VEIL")
            return
        }
        guard KeychainManager.shared.isDeviceRegistered() else {
            Log.info("VEIL enable skipped — device not registered", category: "VEIL")
            return
        }

        Log.info("VEIL enable — refreshing server relay config (mode=\(mode.rawValue))", category: "VEIL")
        // Pull addresses + SPKI/SNI/cert material from the signed well-known manifest.
        // Seeds remain the floor if the fetch fails (censored first hop, offline, etc.).
        await fetchConfigAndEvictIfRemoved()

        // Over whatever transport is up, typically direct right after the user toggles.
        ensureCapabilitiesForActiveRelay()

        await startIfNeeded()
    }

    /// Start or refresh VEIL when the transport layer actually needs it.
    /// In `.auto` mode the *proxy* is a no-op on a healthy direct path — but we still
    /// auto-provision / renew the veil-front capability over direct so the client has
    /// a working ticket ready before the network becomes censored.
    func startIfNeeded() async {
        migrateToModeIfNeeded()
        guard mode != .off else {
            Log.info("VEIL startup skipped — mode is off", category: "VEIL")
            return
        }
        guard KeychainManager.shared.isDeviceRegistered() else {
            Log.info("VEIL startup skipped — device not registered", category: "VEIL")
            return
        }

        // ALWAYS run capability ensure on a registered device with VEIL not off —
        // including auto+direct. First-issue over clearnet is how we remove the
        // manual QR/paste dependency for normal logins. Rate-limited internally.
        ensureCapabilitiesForActiveRelay()

        if mode == .auto {
            let snap = await TransportRouter.shared.snapshot()
            guard snap.state.prefersVEIL else {
                Log.debug("VEIL proxy startup skipped — auto mode on direct path (capability ensure still ran)", category: "VEIL")
                return
            }
        }

        // EntryDirectory Source 3: VEIL is genuinely active now. In the censored/island
        // regime, browse the LAN for domestic island relays (this is the only place that
        // raises the local-network prompt — never at launch). Off-regime: no-op.
        startLocalDiscoveryIfCensored()
        // The transport router handles proxy lifecycle. iOS is veil-front-only (SPKI pin +
        // per-user ticket); the obfs4 bridge cert is not used, so we no longer fetch it
        // here — that fetch only added two 8s .well-known/ice-cert timeouts on censored
        // networks. The relay manifest is still refreshed for AMS relay retirement — without
        // holding up the caller: the foreground resume awaits this function, and under `on` the
        // refresh is an RPC that on a channel dead since the suspend waits out its timeout before
        // the stream may open (todo 315: 17 s on the owner's phone). The cached manifest serves
        // meanwhile; retirement is not urgent to the second.
        Task { await self.fetchConfigAndEvictIfRemoved() }
    }

    /// Between looks at what is due: the tick comes with every call that succeeds, and a look
    /// reads the tickets of every front.
    private let ticketLookInterval: TimeInterval = 10
    private var lastTicketLook: Date?

    /// Get or renew the tickets this device dials fronts with, if any is due (`VeilTicketKeeper`).
    /// Safe to call often. `address`: the front a call has just gone through.
    ///
    /// Registration is deliberately not checked: what the requests need is a session, which is
    /// there before `isDeviceRegistered()` turns true in a fresh registration.
    func ensureCapabilitiesForActiveRelay(preferring address: String? = nil) {
        guard mode != .off else { return }
        if let last = lastTicketLook, Date().timeIntervalSince(last) < ticketLookInterval { return }
        lastTicketLook = Date()
        VeilTicketKeeper.shared.keep(inUse: address ?? activeRelay)
    }

    /// A front did not come up, or the route left it for its own fault: it is no spare now.
    func handleRelayUnavailable(_ address: String) {
        guard mode != .off else { return }
        VeilTicketKeeper.shared.frontFailed(address)
        VeilTicketKeeper.shared.keep(inUse: activeRelay)
    }

    func handleRelayUp(_ address: String) {
        VeilTicketKeeper.shared.frontCameUp(address)
    }

    /// Stop LAN discovery. Proxy lifecycle and the state shown in settings belong to the router.
    func stop() {
        // Tear down Source 3 discovery when VEIL is torn down: discovered relays are only
        // valid on the current LAN, and browsing costs battery + keeps the local-net prompt live.
        VeilLocalDiscovery.shared.stop()
    }

    // MARK: - EntryDirectory Source 3 (local discovery)

    /// Begin browsing the LAN for domestic island relays, but only in the censored/island
    /// regime — off-regime it stays dark so we never raise the local-network prompt or spend
    /// battery where local relays cannot exist. Idempotent (VeilLocalDiscovery.start guards).
    private func startLocalDiscoveryIfCensored() {
        guard CensoredNetworkDetector.isCensored else { return }
        VeilLocalDiscovery.shared.onDiscoveredRelaysChanged = { [weak self] in
            Task { @MainActor in await self?.refreshRelayPoolFromDiscovery() }
        }
        VeilLocalDiscovery.shared.start()
    }

    /// Re-snapshot the relay pool (now including any LAN-discovered relays) and push it into
    /// the router's proxy pool so the next probe race can pick a discovered island relay.
    private func refreshRelayPoolFromDiscovery() async {
        let freshRelays = RelaySnapshot.snapshotRelays()
        await TransportRouter.shared.updateRelays(freshRelays)
    }

    /// Foreground hook: replace the local listener if iOS reclaimed it during a suspend.
    ///
    /// This was a no-op, on the theory that the next failed RPC would classify as
    /// `.staleLocalProxy` and rotate. That RPC can fail to come: on 2026-10-02 the session restore
    /// ran before `didBecomeActive`, its stale-proxy failure was a background one and ignored, so
    /// no token, so no stream, so no foreground RPC — "Connecting…" for good.
    func verifyAliveOrRestart() async {
        await TransportRouter.shared.restartVeilForBackgroundWake()
    }

    // MARK: - Server-provided configuration

    /// Called after login/register/recovery with the cert from `AuthTokensResponse`.
    /// Saves the cert, refreshes the relay list, and starts the proxy if VEIL is enabled.
    func configureFromServer(cert: String) {
        guard !cert.isEmpty else { return }
        KeychainManager.shared.saveVEILBridgeCert(cert)
        let host = GRPCChannelManager.shared.currentHost
        let veilHost = "ice.\(host)"
        let relay = VeilRelay(
            address: "\(veilHost):443",
            bridgeCert: cert,
            iatMode: .enabled,
            tlsServerName: veilHost
        )
        saveRelay(relay)
        if isEnabled { Task { await TransportRouter.shared.send(.veilConfigChanged) } }

        // Background: refresh relay list now that we're authenticated and can reach AMS.
        Task { await self.fetchConfigAndEvictIfRemoved() }
    }

    /// Fetches the latest relay config from the server and, if the currently active relay
    /// has been deprecated or removed from the manifest, rotates to a live relay immediately.
    ///
    /// All six post-start background fetches use this so that relay retirement is always handled.
    private func fetchConfigAndEvictIfRemoved() async {
        let active = activeRelay
        let manifestId = VeilCertFetcher.cachedRelayInfosSync()?.first { $0.addressWithPort == active }?.id
        guard let freshList = await VeilCertFetcher.shared.fetchAndCacheRelayConfig() else { return }
        // Always push the fresh manifest into the router's proxy pool so subsequent probes pick it up.
        let freshRelays = RelaySnapshot.snapshotRelays()
        await TransportRouter.shared.updateRelays(freshRelays)
        guard let active, activeRelay == active, let mid = manifestId else { return }
        let freshIds   = Set(freshList.map(\.id))
        let deprecated = VeilCertFetcher.cachedDeprecatedIdsSync()
        let isRetired  = deprecated.contains(mid) || (!freshIds.isEmpty && !freshIds.contains(mid))
        guard isRetired else { return }
        Log.info("Active relay \(active) [\(mid)] retired by server — rotating", category: "VEIL")
        await TransportRouter.shared.send(.veilConfigChanged)
    }

    func saveRelay(_ relay: VeilRelay) {
        VeilProxyStore.saveStoredRelay(relay)
    }

    /// Record the most recent proxy-start failure reason (from `veil_last_error`,
    /// e.g. "veil-front: timeout after 7003ms"), shown in Network settings while
    /// VEIL is enabled but not yet running. Pass `nil` on a successful start.
    func reportLastError(_ reason: String?) {
        lastError = reason
    }
}
