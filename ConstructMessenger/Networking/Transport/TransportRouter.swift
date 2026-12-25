//
//  TransportRouter.swift
//  Construct Messenger
//
//  Single owner of transport-layer state.
//
//  The router is an actor that runs the FSM and applies effects through pluggable
//  effectors. All transport routing decisions in the app flow through `send(_:)`.
//  No singleton outside this file mutates routing state — only the router does.
//
//  The rule is the core's (see `TransportReducer.swift`). This file contains only the
//  glue: dispatch, effect application, cooldown timer, and transition logging.
//

import Foundation

actor TransportRouter {

    // MARK: - Shared instance

    /// Process-wide router. Constructed lazily so initial-state inputs (VEIL mode,
    /// censored region, reachability) are read at first access, not at module load.
    static let shared: TransportRouter = TransportRouter.makeDefault()

    /// Factory used by `shared` — broken out so tests can construct routers with mock effectors.
    private static func makeDefault() -> TransportRouter {
        let initialRelays = RelaySnapshot.snapshotRelays()
        let blockedPenalty = WebTunnelPenaltyStore.load()
        return TransportRouter(
            config: .default,
            proxyEffector: NativeProxyEffector(initialRelays: initialRelays, blockedPenalty: blockedPenalty),
            channelEffector: GRPCChannelEffector(),
            uiEffector: ConnectionStatusEffector()
        )
    }

    // MARK: - Dependencies

    private let proxyEffector: any ProxyEffector
    private let channelEffector: any ChannelEffector
    private let uiEffector: any UIEffector

    // MARK: - State

    private var config: TransportConfig
    private var currentMode: VeilMode
    private(set) var state: TransportState
    private var transitionLog: [TransitionLogEntry] = []
    private let transitionLogCapacity = 200
    private var cooldownTask: Task<Void, Never>?
    /// Bumps on every `requestProxyStart` / `requestProxyStop` so a late
    /// `proxyStarted` from a superseded or cancelled start is not adopted.
    private var proxyStartGeneration: UInt64 = 0
    /// In-flight proxy start. Kept so stop can cancel the Swift Task; Rust
    /// `veil_stop` still runs via the effector for the actual abort.
    private var proxyStartTask: Task<Void, Never>?

    /// Numbers the phone's networks and the connections calls travel on, for the message stream.
    private var networks: UInt64 = 0
    private var channels: UInt64 = 0
    /// Where calls go now, as of the last event whose effects are done: before that the channel
    /// manager would still dial the old way.
    private(set) var streamRoute: StreamRoute
    private var routeMoved: (@Sendable () -> Void)?

    // MARK: - Init

    init(
        config: TransportConfig = .default,
        proxyEffector: any ProxyEffector,
        channelEffector: any ChannelEffector,
        uiEffector: any UIEffector
    ) {
        self.config = config
        self.proxyEffector = proxyEffector
        self.channelEffector = channelEffector
        self.uiEffector = uiEffector
        let mode = VeilProxyStore.loadMode()
        self.currentMode = mode
        let censored = CensoredNetworkDetector.isCensored
        let reachable = NetworkReachabilityManager.shared.isReachable
        let state = TransportState.initial(mode: mode, reachable: reachable)
        self.state = state
        self.streamRoute = StreamRoute(network: 0, channel: 0, state: state.core)
        Log.info("TransportRouter init → \(state.shortLabel) (mode=\(mode), censored=\(censored), reachable=\(reachable))", category: "Transport")
    }

    // MARK: - Public API

    /// The single entry point for all external interactions. Posts an event into the FSM;
    /// the resulting state transition and effects are applied serially before returning.
    func send(_ event: TransportEvent) async {
        let now = Date()
        let modeForEvent = resolvedMode(for: event)
        currentMode = modeForEvent
        let oldState = state
        let outcome = TransportReducer.route(
            state: state,
            event: event,
            mode: modeForEvent,
            config: config,
            now: now
        )
        let nextState = outcome.state
        let effects = outcome.effects

        state = nextState
        if case .networkPathChanged = event {
            networks += 1
            await proxyEffector.networkChanged()
        }

        let entry = TransitionLogEntry(
            at: now,
            from: oldState,
            to: nextState,
            event: event.shortLabel,
            cause: "",
            effects: effects.map(\.shortLabel)
        )
        appendToLog(entry)
        Log.info("Transport: \(entry.oneLine)", category: "Transport")
        await uiEffector.publish(state: nextState, event: event, transition: entry)

        // Apply the synchronous effects first so the channel reflects the new state
        // before any external observer (e.g. the next RPC) reads it.
        // Said before the old way is taken down and unsaid after the new one stands, so that no
        // transfer finds a gap to go directly in.
        let comingUp = nextState == .veilProbing
        if comingUp { await channelEffector.setVeilComingUp(true) }
        await applySync(effects)
        if !comingUp { await channelEffector.setVeilComingUp(false) }
        if effects.contains(.invalidateGrpcClient) { channels += 1 }
        tellStream()

        // Proxy start runs OFF the router actor. Awaiting `veil_start` here used to
        // freeze the entire FSM for the full probe (8s+ network, previously +30s
        // internal Rust cooldown) — mode changes, path changes, and RPC outcomes
        // piled up on the actor, and the UI stuck on `veil-probing` for minutes
        // under iOS suspension (device heat log 2026-07-21).
        if effects.contains(.requestProxyStart) {
            beginProxyStart()
        }
    }

    /// `moved` is called after every change of `streamRoute`, and reads it itself.
    func onStreamRouteMoved(_ moved: @escaping @Sendable () -> Void) {
        routeMoved = moved
    }

    private func tellStream() {
        let route = StreamRoute(network: networks, channel: channels, state: state.core)
        guard route != streamRoute else { return }
        streamRoute = route
        routeMoved?()
    }

    /// Whether a failing direct path may go to VEIL.
    var mayEscalate: Bool { config.allowDirectToVeilEscalation }

    /// Replace a VEIL listener that iOS reclaimed while the process was suspended,
    /// and wait until the new one is bound (or the probe has failed).
    ///
    /// No-op unless the route is already VEIL. Direct stays direct: the wake
    /// must not escalate a phone that is talking to the server in the clear.
    /// The wait is outside `send` — awaiting `veil_start` inside `send` freezes
    /// the actor for the whole probe.
    func restartVeilForBackgroundWake() async {
        switch state {
        case .veilActive:
            // A listener that is actually accepting is left alone. Rotating a
            // healthy one on every background fetch is the churn this wake is
            // not allowed to become.
            if await proxyEffector.listenerIsAlive() { return }
            await send(.backgroundWake)
        case .veilProbing:
            break
        case .offline, .direct, .veilCooldown:
            return
        }
        await proxyStartTask?.value
    }

    /// Kick the FSM into action after init. Should be called once at app startup,
    /// after reachability + VEIL-mode singletons are usable. Idempotent — calling
    /// it on an already-active router is a no-op.
    func bootstrap() async {
        Log.info("Transport: bootstrap (state=\(state.shortLabel))", category: "Transport")
        if case .veilProbing = state {
            // Reducer.initial(...) put us in probing; fire the initial proxy start.
            beginProxyStart()
        }
    }

    // MARK: - Proxy start (non-blocking)

    /// Start (or restart) the VEIL proxy without blocking the router actor.
    private func beginProxyStart() {
        proxyStartTask?.cancel()
        proxyStartGeneration &+= 1
        let generation = proxyStartGeneration
        // Capture the effector so the Task does not re-enter this actor for the
        // whole duration of `veil_start` (which would re-serialize the FSM freeze).
        let effector = proxyEffector
        Log.info("Transport: proxy start gen=\(generation) (async)", category: "Transport")
        proxyStartTask = Task { [weak self] in
            let outcome = await effector.start()
            await self?.finishProxyStart(generation: generation, outcome: outcome)
        }
    }

    /// Adopt a proxy-start outcome only if it still matches the latest generation.
    private func finishProxyStart(generation: UInt64, outcome: TransportEvent) async {
        guard generation == proxyStartGeneration else {
            // Superseded by stop or a newer start, and dropped without a stop: the proxy
            // owns that cleanup. A stop arriving mid-start makes the start tear down its own
            // result; a newer start stops this one's before bringing up its own. Until
            // 2026-10-19 this called `proxyEffector.stop()`, which stops whatever is up —
            // the newer start's proxy when that had already committed (TODO 164).
            Log.info(
                "Transport: ignoring stale proxy outcome gen=\(generation) (current=\(proxyStartGeneration))",
                category: "Transport"
            )
            return
        }
        proxyStartTask = nil
        await send(outcome)
    }

    /// Snapshot of the current state and recent transitions for diagnostics / support.
    func snapshot() -> (state: TransportState, log: [TransitionLogEntry], config: TransportConfig) {
        (state, transitionLog, config)
    }

    /// Override config (e.g. from a debug screen or a test).
    func setConfig(_ new: TransportConfig) {
        config = new
        Log.info("Transport: config updated", category: "Transport")
    }

    /// Replace the relay candidate set used by the proxy effector. Called after
    /// a successful relay manifest fetch from the server.
    func updateRelays(_ relays: [VeilRelay]) async {
        await proxyEffector.updateRelays(relays)
    }

    // MARK: - Effect application

    private func applySync(_ effects: [TransportEffect]) async {
        for effect in effects {
            switch effect {
            case .invalidateGrpcClient:
                await channelEffector.invalidateClient()

            case .setVeilPort(let port):
                await channelEffector.setVeilPort(port)

            case .requestProxyStop:
                cancelCooldownTimer()
                // Invalidate any in-flight start so its eventual proxyStarted is dropped.
                proxyStartGeneration &+= 1
                proxyStartTask?.cancel()
                proxyStartTask = nil
                await proxyEffector.stop()

            case .demoteRelay(let relay):
                await proxyEffector.demote(relay: relay)

            case .scheduleCooldownEnd(let atMs):
                scheduleCooldown(at: Date(unixMs: atMs))

            case .requestProxyStart:
                // Handled as an async follow-up in `send` via `beginProxyStart()`.
                break
            }
        }
    }

    // MARK: - Cooldown timer

    private func scheduleCooldown(at date: Date) {
        cancelCooldownTimer()
        let interval = max(0, date.timeIntervalSinceNow)
        cooldownTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(interval))
            await self?.send(.cooldownElapsed)
        }
    }

    private func cancelCooldownTimer() {
        cooldownTask?.cancel()
        cooldownTask = nil
    }

    // MARK: - Transition log

    private func appendToLog(_ entry: TransitionLogEntry) {
        transitionLog.append(entry)
        if transitionLog.count > transitionLogCapacity {
            transitionLog.removeFirst(transitionLog.count - transitionLogCapacity)
        }
    }

    private func resolvedMode(for event: TransportEvent) -> VeilMode {
        switch event {
        case .veilModeChanged(let mode, _):
            return mode
        case .networkPathChanged(_, _, let mode):
            return mode
        default:
            return currentMode
        }
    }
}

/// Where calls go now, for the message stream (`StreamLinkRunner`). `network` moves with the phone's
/// network, `channel` when the route replaced the connections calls travel on.
struct StreamRoute: Equatable, Sendable {
    let network: UInt64
    let channel: UInt64
    let state: RouteState
}

// MARK: - Relay snapshot

/// The relay candidates the router boots with and refreshes from. Was `RelaySnapshot`
/// until 2026-10-20, a name left from the deleted `ConnectionLoop`; this is the canonical build.
enum RelaySnapshot {
    static func snapshotRelays() -> [VeilRelay] {
        let addresses = VeilRelaySelector.cachedRelayAddresses()
        // obfs4 is retired (excluded from the probe race), so no bridge cert is needed.
        return addresses.map { buildRelay(address: $0, bridgeCert: "") }
    }

    /// One relay from its address, with the identity its source vouches for.
    private static func buildRelay(address: String, bridgeCert: String) -> VeilRelay {
        // EntryDirectory Source 3: a LAN-discovered island relay. Its identity was already
        // trust-gated by VeilLocalDiscovery (advertised SPKI matched a seed pin or a signed-
        // manifest pin), so we build it directly from the trust-gated fields — with the pin
        // ALWAYS applied. Handled as an explicit first case so the anti-redirection invariant
        // never depends on the SNI-coupled resolution below (which drops the pin when no SNI
        // is known). The discovered address is new by definition, so it appears in neither the
        // server manifest cache nor the hardcoded seed maps.
        if let disc = DiscoveredRelayStore.shared.relay(for: address) {
            let host = address.components(separatedBy: ":").first.flatMap { $0.isEmpty ? nil : $0 }
            return VeilRelay(
                address: address,
                bridgeCert: "",
                iatMode: .enabled,
                tlsServerName: disc.sni ?? host,
                pinnedSpki: disc.spki,
                wtPath: disc.wtPath,
                wtHostHeader: nil,
                alternativeSNIs: [],
                manifestId: nil,
                veilFrontTicket: VeilTicketStore.ticket(for: address),
                veilCapabilityV2: VeilCapabilityV2Store.capability(for: address),
                veilSkHex: VeilAccessKeyStore.shared.veilSkHex
            )
        }

        // EntryDirectory Source 1′: a front this device learned from a blob signed by
        // `relayConfigSigningKey`. Like the discovered case it is an explicit branch with
        // the pin ALWAYS applied, because the SNI-coupled resolution below drops the pin
        // for exactly this shape of address — unknown to both the seed maps and the
        // manifest, ending in `:443` — and would dial it unpinned. An unpinned dial of a
        // vouched front is the one outcome this whole path exists to prevent.
        //
        // Guarded on having no independent anchor, so a bundled or manifest pin still wins
        // for a seed relay (same precedence as `VeilRelayTrust.verify`).
        if VEILConfig.hardcodedRelaySPKIs[address] == nil,
           VeilCertFetcher.spkiPinSync(for: address) == nil,
           let learned = VeilLearnedFrontStore.shared.entry(for: address) {
            return VeilRelay(
                address: address,
                bridgeCert: "",
                iatMode: .enabled,
                tlsServerName: learned.sni,
                pinnedSpki: learned.spki,
                // A learned front is plain-TLS veil-front: it is absent from the manifest,
                // so there is no WebTunnel resource path to look up.
                wtPath: nil,
                wtHostHeader: nil,
                alternativeSNIs: [],
                manifestId: nil,
                veilFrontTicket: VeilTicketStore.ticket(for: address),
                veilCapabilityV2: VeilCapabilityV2Store.capability(for: address),
                veilSkHex: VeilAccessKeyStore.shared.veilSkHex
            )
        }

        let resolvedCert = VeilCertFetcher.bridgeCertSync(for: address) ?? bridgeCert
        let serverPushedSNI = VeilCertFetcher.sniSync(for: address)
        let hardcodedSNI    = VEILConfig.hardcodedRelaySNIs[address]
        let useTLS          = address.hasSuffix(":443")
                           || serverPushedSNI != nil
                           || hardcodedSNI != nil

        let sni: String?
        let pin: String?
        let wtPath: String?
        let wtHostHeader: String?

        if useTLS {
            // A binary-pinned relay's SPKI is the source of truth. `sniSync` falls back
            // to the hardcoded SNI, so `serverPushedSNI` is non-nil for every relay we
            // ship an SNI for — which made the cached-manifest pin (spkiPinSync) win
            // unconditionally and the hardcoded pin below dead code. A stale cached
            // manifest then handed `veil_start` a wrong SPKI → the relay's real cert
            // failed the pin check → `HandshakeFailure`. It is also a downgrade vector:
            // the untrusted server manifest must never override a pin baked into the
            // binary. So the hardcoded pin always wins; the manifest pin is only used
            // for relays we do not pin ourselves.
            let hardcodedPin = VEILConfig.hardcodedRelaySPKIs[address]
            if let s = serverPushedSNI, !s.isEmpty {
                sni = s
                pin = hardcodedPin ?? VeilCertFetcher.spkiPinSync(for: address)
            } else if let explicitSNI = hardcodedSNI {
                sni = explicitSNI
                pin = hardcodedPin
            } else {
                sni = address.components(separatedBy: ":").first.flatMap { $0.isEmpty ? nil : $0 }
                pin = nil
            }
            wtPath = VeilCertFetcher.wtPathSync(for: address)
            wtHostHeader = VeilCertFetcher.wtHostHeaderSync(for: address)
        } else {
            sni = nil; pin = nil; wtPath = nil; wtHostHeader = nil
        }

        let iatMode = VeilCertFetcher.iatModeSync(for: address) ?? .enabled
        let altSNIs = VeilCertFetcher.alternativeSNIsSync(for: address)

        return VeilRelay(
            address: address,
            bridgeCert: resolvedCert,
            iatMode: iatMode,
            tlsServerName: sni,
            pinnedSpki: pin,
            wtPath: wtPath,
            wtHostHeader: wtHostHeader,
            alternativeSNIs: altSNIs,
            manifestId: nil,
            // Per-user ticket imported out-of-band (signed config blob → Keychain);
            // never hardcoded in the binary. nil → coordinator excludes veil-front.
            veilFrontTicket: VeilTicketStore.ticket(for: address),
            // Ticket B1: key-bound capability, bootstrapped in-band once a B2 tunnel is
            // up (VeilTicketKeeper). nil until it comes — Rust
            // falls back to veilFrontTicket (AUTH v2) until then.
            veilCapabilityV2: VeilCapabilityV2Store.capability(for: address),
            veilSkHex: VeilAccessKeyStore.shared.veilSkHex
        )
    }
}
