//
//  NetworkSettingsView.swift
//  Construct Messenger
//

import SwiftUI

/// The field an access link is pasted into.
private struct AccessLinkPaste: ViewModifier {
    @Binding var isPresented: Bool
    @Binding var text: String
    let take: (String) -> Void

    func body(content: Content) -> some View {
        content.alert(NSLocalizedString("access_paste_link", comment: ""), isPresented: $isPresented) {
            TextField(NSLocalizedString("access_paste_link", comment: ""), text: $text)
            Button(NSLocalizedString("veil_config_import", comment: "")) { take(text) }
            Button(NSLocalizedString("cancel", comment: ""), role: .cancel) {}
        }
    }
}

struct NetworkSettingsView: View {
    var showNavBar: Bool = true

    init(showNavBar: Bool = true) {
        self.showNavBar = showNavBar
    }

    @State private var connectionManager = ConnectionStatusManager.shared
    @State private var streamManager = MessageStreamManager.shared

    // Custom server (Debug only)
    @State private var customHost = GRPCChannelManager.shared.currentHost
    @State private var customPort = "\(GRPCChannelManager.shared.currentPort)"
    @State private var showingAppliedAlert = false

    @ObservedObject private var veilManager = VeilProxyManager.shared

    // VEIL access provisioning (per-user ticket imported out-of-band).
    @State private var showingVeilScanner = false
    @State private var showingVeilPaste = false
    @State private var veilPasteText = ""
    @State private var veilImportMessage: String?
    @State private var veilImportIsError = false
    /// Bumped after an import to refresh the configured-status row.
    @State private var veilTicketRefresh = 0
    /// Minting a bootstrap voucher for someone who has no way in yet. Hidden while the
    /// server reports the flow disabled — read once per appearance, not per redraw.
    @State private var showingVeilVoucher = false
    @State private var veilVoucherOffered = VeilVoucherAvailability.isOffered
    @State private var accessRequest = AccessRequest()
    #if DEBUG
    @State private var engineQuicOn = FeatureFlags.engineQuicExperimental
    #endif
    #if DEBUG
    @State private var engineQuicObfOn = FeatureFlags.engineQuicObfuscated
    #endif

    private var hasVeilAccessConfigured: Bool {
        _ = veilTicketRefresh
        return VeilAccessStatus.isConfigured
    }

    #if DEBUG
    /// Debug builds name the fronts; release builds must not. A front learned from a
    /// voucher exists in no public artifact by design, and a settings screen is one
    /// screenshot away from public.
    private var veilConfiguredAddressesDebug: [String] {
        _ = veilTicketRefresh
        return VeilAccessStatus.configuredAddresses()
    }
    #endif

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
            LazyVStack(spacing: NetworkSettingsLayout.compactSectionSpacing) {

                // MARK: - Connection Status
                CTSettingsSectionHeader(title: NSLocalizedString("status", comment: ""))
                let path = veilManager.currentTrafficPath
                CTSectionGroup {
                    HStack(spacing: NetworkSettingsLayout.statusRowSpacing) {
                        Image(systemName: connectionStatus)
                            .font(CTIcon.font(CTIcon.row))
                            .foregroundColor(statusColor)
                        VStack(alignment: .leading, spacing: NetworkSettingsLayout.statusDetailSpacing) {
                            Text(connectionManager.connectionStatus.text(localized: true))
                                .font(CTFont.ui(14))
                                .foregroundStyle(Color.CT.text)
                            #if DEBUG
                            if connectionManager.connectionStatus != .connected,
                               let phase = connectionManager.connectingPhase {
                                Text(phase)
                                    .font(CTFont.body)
                                    .foregroundStyle(Color.CT.debug)
                                    .textSelection(.enabled)
                                    .transition(.opacity)
                            }
                            #endif
                            // Neutral, information-free route indicator ("Защищено"/"Protected") in
                            // the external build; full transport detail only on internal builds.
                            Text(path.displayDetail)
                                .font(CTFont.body)
                                .foregroundStyle(Color.CT.textDim)
                                .textSelection(.enabled)
                        }

                        Spacer()

                        #if DEBUG
                        let displayTransport = streamManager.activeTransport.isEmpty
                            ? streamManager.lastActiveTransport
                            : streamManager.activeTransport
                        let isLive = !streamManager.activeTransport.isEmpty
                        if !displayTransport.isEmpty {
                            let isQUIC = displayTransport == "QUIC"
                            // Lock when the live transport is obfuscated QUIC — at-a-glance proof
                            // the direct traffic is DPI-obfuscated. Production ships plain QUIC, so
                            // this only ever shows in DEBUG when obfuscation is explicitly enabled.
                            #if DEBUG
                            let obfuscated = isLive && isQUIC
                                && FeatureFlags.engineQuicExperimental && FeatureFlags.engineQuicObfuscated
                            #else
                            let obfuscated = false
                            #endif
                            HStack(spacing: 4) {
                                if obfuscated {
                                    Image(systemName: "lock.fill").font(CTIcon.font(CTIcon.caption, weight: .regular))
                                }
                                Text(isQUIC ? NetworkSettingsLabels.quic : NetworkSettingsLabels.h2)
                                    .font(CTFont.body)
                            }
                                .foregroundColor(isLive
                                    ? (isQUIC ? Color.CT.accent : Color.CT.accentDim)
                                    : Color.CT.textDim)
                                .padding(.horizontal, NetworkSettingsLayout.transportBadgeHorizontalPadding)
                                .padding(.vertical, NetworkSettingsLayout.transportBadgeVerticalPadding)
                                .overlay(CTShape.badge().stroke(
                                    (isLive ? Color.CT.accent : Color.CT.textDim).opacity(NetworkSettingsLayout.transportBadgeStrokeOpacity),
                                    lineWidth: NetworkSettingsLayout.transportBadgeStrokeWidth))
                        }
                        #endif
                    }
                    .padding(.horizontal, NetworkSettingsLayout.rowHorizontalPadding)
                    .padding(.vertical, NetworkSettingsLayout.rowVerticalPadding)

                    if let heartbeat = streamManager.lastHeartbeatDate {
                        ConstructRowDivider(indent: CTLayout.edgePad)
                        HStack {
                            Text(LocalizedStringKey("last_heartbeat"))
                                .font(CTFont.body)
                                .foregroundStyle(Color.CT.textDim)
                            Spacer()
                            Text(heartbeat, style: .relative)
                                .font(CTFont.body)
                                .foregroundStyle(Color.CT.textDim)
                                .monospacedDigit()
                        }
                        .padding(.horizontal, NetworkSettingsLayout.rowHorizontalPadding)
                        .padding(.vertical, NetworkSettingsLayout.compactRowVerticalPadding)
                    }

                    #if DEBUG
                    if let error = connectionManager.lastError {
                        ConstructRowDivider(indent: CTLayout.edgePad)
                        Text(error)
                            .font(CTFont.mono(NetworkSettingsLayout.errorMonospacedFontSize))
                            .foregroundStyle(Color.CT.danger)
                            .textSelection(.enabled)
                            .padding(.horizontal, NetworkSettingsLayout.rowHorizontalPadding)
                            .padding(.vertical, NetworkSettingsLayout.compactRowVerticalPadding)
                    }
                    #endif
                }

                // Background refresh lives under Network (single production entry). iOS-only —
                // BGAppRefresh / Low Power Mode do not apply on Desktop.
                #if os(iOS)
                BackgroundFetchSettingsContent()
                #endif

                // MARK: - Censorship protection (all builds)
                // Product-facing control: off / auto / on. No VEIL name, no relay coords, no
                // path detail. Enabling auto/on silently fetches signed relay config from the
                // server then starts if the mode requires it. Technical diagnostics stay under
                // DEBUG below (silent-transport-ui); Beta shows what Release shows.
                #if !DEBUG
                censorshipProtectionSection
                #endif

                // Silent-transport (decisions/silent-transport-ui): the external build discloses
                // NO reachability data — no relay address, path, transport badges, or manual
                // import. Technical VEIL controls live only on internal builds.
                #if DEBUG
                // MARK: - Traffic Protection (VEIL) — internal
                CTSettingsSectionHeader(title: NSLocalizedString("traffic_protection", comment: ""))
                CTSectionGroup {
                    // Tri-state mode selector (same binding as production soft control)
                    HStack {
                        Text(LocalizedStringKey("veil_title"))
                            .font(CTFont.body)
                            .foregroundColor(SettingsLayout.rowLabel)
                        Spacer()
                        Picker(LocalizedStringKey("veil_title"), selection: veilModeBinding) {
                            ForEach(VeilMode.allCases, id: \.self) { mode in
                                Text(veilModeLabels[mode] ?? "").tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }
                    .padding(.horizontal, NetworkSettingsLayout.rowHorizontalPadding)
                    .padding(.vertical, NetworkSettingsLayout.rowVerticalPadding)

                    if (veilManager.mode != .off || veilManager.isRunning) && hasVeilAccessConfigured {
                        if veilManager.isOnCooldown {
                            ConstructRowDivider(indent: CTLayout.edgePad)
                            HStack {
                                Text(LocalizedStringKey("veil_retry"))
                                    .font(CTFont.body)
                                    .foregroundColor(Color.CT.textDim)
                                Spacer()
                                Image(systemName: "arrow.clockwise")
                                    .font(CTIcon.font(CTIcon.caption, weight: .regular))
                                    .foregroundColor(Color.CT.textDim)
                            }
                            .padding(.horizontal, NetworkSettingsLayout.rowHorizontalPadding)
                            .padding(.vertical, NetworkSettingsLayout.rowVerticalPadding)
                        } else if veilManager.isRunning, let relay = veilManager.activeRelay {
                            ConstructRowDivider(indent: CTLayout.edgePad)
                            HStack {
                                Image(systemName: pathSymbol(veilManager.currentTrafficPath))
                                    .font(CTIcon.font(CTIcon.caption, weight: .semibold))
                                    .foregroundStyle(pathColor(veilManager.currentTrafficPath))
                                    .accessibilityHidden(true)
                                Text(relay)
                                    .font(CTFont.mono(NetworkSettingsLayout.relayAddressFontSize))
                                    .foregroundColor(Color.CT.textDim)
                                    .textSelection(.enabled)
                                Spacer()
                                let quality = veilManager.qualityForRelay(relay)
                                relayBadge(label: quality.badge, color: quality.badgeColor)
                                if let method = veilManager.activeMethod {
                                    relayBadge(label: method.label, color: Color.CT.accentDim)
                                }
                            }
                            .padding(.horizontal, NetworkSettingsLayout.rowHorizontalPadding)
                            .padding(.vertical, NetworkSettingsLayout.relayRowVerticalPadding)

                        } else if veilManager.mode != .off && !veilManager.isRunning {
                            ConstructRowDivider(indent: CTLayout.edgePad)
                            Text(veilManager.lastError ?? NSLocalizedString("veil_establishing", comment: ""))
                                .font(CTFont.caption)
                                .foregroundStyle(Color.CT.textDim)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, NetworkSettingsLayout.rowHorizontalPadding)
                                .padding(.vertical, NetworkSettingsLayout.compactRowVerticalPadding)
                        }
                    }
                }

                veilAccessSection

                // QUIC/HTTP-3 transport (construct-transport). For the external release it is
                // always-on and automatic (plain QUIC, falls back to H2 on failure) with no
                // user-facing toggle — confirm it's live via the transport badge in the STATUS
                // section above ("QUIC" when active, "H2" otherwise).
                //
                // The QUIC kill-switch and the Salamander obfuscation toggle below are DEBUG only;
                // Beta and Release have neither. Obfuscation against the plain production gateway
                // just gets datagrams dropped (invalid CID) and falls back to H2. Direct path
                // only — ignored when VEIL is active.
                #if DEBUG
                CTSettingsSectionHeader(title: "EXPERIMENTAL", color: .orange)
                CTSectionGroup {
                    Toggle(isOn: $engineQuicOn) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("QUIC / HTTP-3 transport")
                                .font(CTFont.ui(14))
                                .foregroundStyle(Color.CT.debug)
                            Text("Route the message stream over QUIC instead of H2. Watch the transport badge above to confirm.")
                                .font(CTFont.caption)
                                .foregroundStyle(Color.CT.textDim)
                        }
                    }
                    .tint(Color.CT.debug)
                    .padding(.horizontal, NetworkSettingsLayout.rowHorizontalPadding)
                    .padding(.vertical, NetworkSettingsLayout.compactRowVerticalPadding)
                    .onChange(of: engineQuicOn) { _, newValue in
                        FeatureFlags.engineQuicExperimental = newValue
                        streamManager.reopen(reason: "QUIC switched")
                    }

                    #if DEBUG
                    ConstructRowDivider(indent: CTLayout.edgePad)

                    // Salamander obfuscation of the QUIC datagrams (DPI-evasion). DEBUG-only —
                    // needs a per-gateway PSK + an obf gateway; against the plain prod gateway it
                    // stays plain / drops.
                    Toggle(isOn: $engineQuicObfOn) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("QUIC obfuscation (Salamander)")
                                .font(CTFont.ui(14))
                                .foregroundStyle(Color.CT.debug)
                            Text("Obfuscate QUIC datagrams to evade DPI. Needs a provisioned gateway PSK; otherwise stays plain QUIC.")
                                .font(CTFont.caption)
                                .foregroundStyle(Color.CT.textDim)
                        }
                    }
                    .tint(Color.CT.debug)
                    .disabled(!engineQuicOn)
                    .opacity(engineQuicOn ? 1 : 0.4)
                    .padding(.horizontal, NetworkSettingsLayout.rowHorizontalPadding)
                    .padding(.vertical, NetworkSettingsLayout.compactRowVerticalPadding)
                    .onChange(of: engineQuicObfOn) { _, newValue in
                        FeatureFlags.engineQuicObfuscated = newValue
                        streamManager.reopen(reason: "QUIC switched")
                    }
                    #endif
                }
                #endif

                #if DEBUG
                // Live FSM diagnostics (internal builds only). Every transport routing decision
                // flows through one place; this screen is that place.
                CTSettingsSectionHeader(title: "DIAGNOSTICS (INTERNAL)", color: .orange)
                CTSectionGroup {
                    NavigationLink {
                        TransportDiagnosticsView()
                    } label: {
                        HStack {
                            Text("Transport router state + log")
                                .font(CTFont.body)
                                .foregroundStyle(Color.CT.debug)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(CTIcon.font(CTIcon.caption, weight: .semibold))
                                .foregroundStyle(Color.CT.debug)
                        }
                        .padding(.horizontal, NetworkSettingsLayout.rowHorizontalPadding)
                        .padding(.vertical, NetworkSettingsLayout.compactRowVerticalPadding)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                #endif

                // Footer — mode-specific
                if !hasVeilAccessConfigured {
                    Text(LocalizedStringKey("veil_config_none"))
                        .font(CTFont.caption)
                        .foregroundStyle(Color.CT.textDim)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, NetworkSettingsLayout.rowHorizontalPadding)
                        .padding(.bottom, NetworkSettingsLayout.footerVerticalPadding)
                } else {
                    Text(LocalizedStringKey(veilFooterKey))
                        .font(CTFont.caption)
                        .foregroundStyle(Color.CT.textDim)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, NetworkSettingsLayout.rowHorizontalPadding)
                        .padding(.vertical, NetworkSettingsLayout.footerVerticalPadding)
                }
                #endif
            }
            .padding(.vertical, NetworkSettingsLayout.sectionVerticalPadding)
            #if os(iOS)
            .screenTitle(NSLocalizedString("network", comment: ""), shown: showNavBar)
            #endif
            }
        .alert("server_applied_title", isPresented: $showingAppliedAlert) {
            Button("ok") { }
        } message: {
            Text("server_applied_message")
        }
        }
        .background(Color.CT.bg.ignoresSafeArea())
    }

    // MARK: - Actions

    private func applyCustomServer() {
        let host = customHost.trimmingCharacters(in: .whitespaces)
        let port = Int(customPort.trimmingCharacters(in: .whitespaces)) ?? 443
        GRPCChannelManager.shared.setCustomServer(host: host, port: port)
        showingAppliedAlert = true
    }

    // MARK: - Censorship protection (production soft control)

    /// Shared mode binding for production soft UI and DEBUG technical UI.
    /// On auto/on: silently refresh signed relay config from the server, then start if needed.
    private var veilModeBinding: Binding<VeilMode> {
        Binding(
            get: { veilManager.mode },
            set: { newMode in
                applyVeilMode(newMode)
            }
        )
    }

    private var veilModeLabels: [VeilMode: String] {
        [
            .off:  NSLocalizedString("veil_mode_off", comment: ""),
            .auto: NSLocalizedString("veil_mode_auto", comment: ""),
            .on:   NSLocalizedString("veil_mode_on", comment: "")
        ]
    }

    private func applyVeilMode(_ newMode: VeilMode) {
        let oldMode = veilManager.mode
        guard oldMode != newMode else { return }
        veilManager.mode = newMode
        switch newMode {
        case .off:
            break // didSet stops discovery and notifies the transport router.
        case .auto, .on:
            // Fetch cert/relay addresses from the server, then connect if the mode requires it.
            // Fully automatic — no coordinates or errors surface in production UI.
            Task { await veilManager.refreshConfigAndStartIfNeeded() }
        }
    }

    /// Production-only: product name for VEIL, no technical disclosure.
    @ViewBuilder
    private var censorshipProtectionSection: some View {
        CTSettingsSectionHeader(
            title: NSLocalizedString("censorship_protection", comment: "")
        )
        CTSectionGroup {
            HStack {
                Text(LocalizedStringKey("censorship_protection"))
                    .font(CTFont.body)
                    .foregroundColor(SettingsLayout.rowLabel)
                Spacer()
                Picker(LocalizedStringKey("censorship_protection"), selection: veilModeBinding) {
                    ForEach(VeilMode.allCases, id: \.self) { mode in
                        Text(veilModeLabels[mode] ?? "").tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            .padding(.horizontal, NetworkSettingsLayout.rowHorizontalPadding)
            .padding(.vertical, NetworkSettingsLayout.rowVerticalPadding)

            if accessSetup.showsAccess { accessRows }
        }
        .modifier(accessLinkPaste)

        Text(LocalizedStringKey(accessSetup.footerKey))
            .font(CTFont.caption)
            .foregroundStyle(Color.CT.textDim)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, NetworkSettingsLayout.rowHorizontalPadding)
            .padding(.vertical, NetworkSettingsLayout.footerVerticalPadding)
    }

    /// Whether there is access, never where to (decisions/silent-transport-ui.md).
    private var accessSetup: AccessSetup {
        AccessSetup(
            mode: veilManager.mode,
            configured: hasVeilAccessConfigured,
            signedIn: KeychainManager.shared.loadSessionToken() != nil,
            serverGives: veilVoucherOffered
        )
    }

    @ViewBuilder
    private var accessRows: some View {
        ConstructRowDivider(indent: CTLayout.edgePad)
        Text(LocalizedStringKey(hasVeilAccessConfigured ? "veil_config_active" : "veil_config_none"))
            .font(CTFont.body)
            .foregroundColor(hasVeilAccessConfigured ? Color.CT.accent : Color.CT.textDim)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, NetworkSettingsLayout.rowHorizontalPadding)
            .padding(.vertical, NetworkSettingsLayout.compactRowVerticalPadding)

        getAccessRow

        ConstructRowDivider(indent: CTLayout.edgePad)
        Button { veilPasteText = ""; showingVeilPaste = true } label: {
            veilAccessRow(icon: "doc.on.clipboard", title: NSLocalizedString("access_paste_link", comment: ""))
        }
        .buttonStyle(.plain)

        if let msg = veilImportMessage { accessNote(msg, isError: veilImportIsError) }
    }

    @ViewBuilder
    private var getAccessRow: some View {
        if accessSetup.offersRequest || accessRequest.state == .asking {
            ConstructRowDivider(indent: CTLayout.edgePad)
            Button {
                Task {
                    await accessRequest.send()
                    veilVoucherOffered = VeilVoucherAvailability.isOffered
                    veilTicketRefresh += 1
                }
            } label: {
                veilAccessRow(
                    icon: "key",
                    title: NSLocalizedString(accessRequest.state == .asking ? "access_getting" : "access_get", comment: "")
                )
            }
            .buttonStyle(.plain)
            .disabled(accessRequest.state == .asking)
        }
        if !hasVeilAccessConfigured, let key = accessRequest.messageKey {
            accessNote(NSLocalizedString(key, comment: ""), isError: true)
        }
    }

    @ViewBuilder
    private func accessNote(_ text: String, isError: Bool) -> some View {
        ConstructRowDivider(indent: CTLayout.edgePad)
        Text(text)
            .font(CTFont.caption)
            .foregroundStyle(isError ? Color.CT.danger : Color.CT.accent)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, NetworkSettingsLayout.rowHorizontalPadding)
            .padding(.vertical, NetworkSettingsLayout.compactRowVerticalPadding)
    }

    private var accessLinkPaste: AccessLinkPaste {
        AccessLinkPaste(isPresented: $showingVeilPaste, text: $veilPasteText, take: handleVeilImport)
    }

    // MARK: - VEIL access (per-user ticket import)

    @ViewBuilder
    private var veilAccessSection: some View {
        CTSettingsSectionHeader(title: NSLocalizedString("veil_config_section", comment: ""))
        CTSectionGroup {
            HStack {
                if hasVeilAccessConfigured {
                    // Status only — never the coordinates. The addresses are appended in
                    // debug builds, which do not leave the operator's own devices.
                    #if DEBUG
                    Text(NSLocalizedString("veil_config_active", comment: "")
                         + " — " + veilConfiguredAddressesDebug.joined(separator: ", "))
                        .font(CTFont.mono(11))
                        .foregroundColor(Color.CT.accent)
                        .textSelection(.enabled)
                    #else
                    Text(LocalizedStringKey("veil_config_active"))
                        .font(CTFont.caption)
                        .foregroundColor(Color.CT.accent)
                    #endif
                } else {
                    Text(LocalizedStringKey("veil_config_none"))
                        .font(CTFont.caption)
                        .foregroundColor(Color.CT.textDim)
                        
                }
            }
            .padding(.horizontal, NetworkSettingsLayout.rowHorizontalPadding)
            .padding(.vertical, NetworkSettingsLayout.rowVerticalPadding)

            getAccessRow

            ConstructRowDivider(indent: CTLayout.edgePad)
            Button { showingVeilScanner = true } label: {
                veilAccessRow(icon: "qrcode.viewfinder", title: NSLocalizedString("veil_config_scan", comment: ""))
            }
            .buttonStyle(.plain)

            ConstructRowDivider(indent: CTLayout.edgePad)
            Button { veilPasteText = ""; showingVeilPaste = true } label: {
                veilAccessRow(icon: "doc.on.clipboard", title: NSLocalizedString("veil_config_paste", comment: ""))
            }
            .buttonStyle(.plain)

            if veilVoucherOffered {
                ConstructRowDivider(indent: CTLayout.edgePad)
                Button { showingVeilVoucher = true } label: {
                    veilAccessRow(icon: "qrcode", title: NSLocalizedString("veil_voucher_row", comment: ""))
                }
                .buttonStyle(.plain)
            }

            if let msg = veilImportMessage { accessNote(msg, isError: veilImportIsError) }
        }
        .sheet(isPresented: $showingVeilScanner) {
            QRScannerView { code in
                showingVeilScanner = false
                handleVeilImport(code)
            }
        }
        .sheet(isPresented: $showingVeilVoucher, onDismiss: {
            // The sheet learns from the server whether the flow exists; pick that up so
            // the row disappears without waiting for the screen to be reopened.
            veilVoucherOffered = VeilVoucherAvailability.isOffered
        }) {
            VeilVoucherQRSheet().sheetNavigation()
        }
        .modifier(accessLinkPaste)
    }

    private func veilAccessRow(icon: String, title: String) -> some View {
        HStack {
            Image(systemName: icon)
                .font(CTIcon.font(CTIcon.row, weight: .regular))
                .foregroundColor(Color.CT.accent)
            Text(title)
                .font(CTFont.body)
                .foregroundColor(Color.CT.text)
            Spacer()
            Image(systemName: "chevron.right")
                .font(CTIcon.font(CTIcon.caption, weight: .semibold))
                .foregroundColor(Color.CT.textDim)
        }
        .padding(.horizontal, NetworkSettingsLayout.rowHorizontalPadding)
        .padding(.vertical, NetworkSettingsLayout.compactRowVerticalPadding)
        .contentShape(Rectangle())
    }

    private func handleVeilImport(_ text: String) {
        // Re-snapshotting the pool is `VeilVoucherRedemption`'s job: it pushes the
        // learned front into the router itself instead of relying on the manifest
        // fetch inside `startIfNeeded()`, which fails on a censored network.
        switch VeilVoucherRedemption.redeem(text) {
        case .success:
            veilImportIsError = false
            veilImportMessage = nil // the row above says that access is there now
            veilTicketRefresh += 1
        case .failure(let err):
            veilImportIsError = true
            veilImportMessage = err.userFacingMessage
        }
    }

    @ViewBuilder
    private func relayBadge(label: String, color: Color) -> some View {
        Text(label)
            .font(CTFont.ui(NetworkSettingsLayout.relayBadgeFontSize))
            .foregroundColor(color)
            .padding(.horizontal, NetworkSettingsLayout.transportBadgeHorizontalPadding)
            .padding(.vertical, NetworkSettingsLayout.transportBadgeVerticalPadding)
            .overlay(
                Rectangle().stroke(
                    color.opacity(NetworkSettingsLayout.transportBadgeStrokeOpacity),
                    lineWidth: NetworkSettingsLayout.transportBadgeStrokeWidth
                )
            )
    }

    // MARK: - Helpers

    private var veilFooterKey: String {
        switch veilManager.mode {
        case .off:
            // Production ships plain QUIC, so VEIL off == genuinely no obfuscation: tell the truth.
            // In DEBUG, obfuscated QUIC on the direct path IS DPI-evasion, so reflect the live
            // transport when obf is explicitly enabled.
            #if DEBUG
            if FeatureFlags.engineQuicExperimental && FeatureFlags.engineQuicObfuscated {
                let live = streamManager.activeTransport
                // "QUIC" live → obfuscated right now; otherwise on the H2 fallback/connecting.
                return live == "QUIC"
                    ? "veil_footer_off_obf_active"
                    : "veil_footer_off_obf_fallback"
            }
            #endif
            return "veil_footer_off"
        case .auto: return "veil_footer_auto"
        case .on:
            // On never goes direct (decisions/veil-on-never-goes-direct.md): with the relay down the
            // person is offline, and this is the one place that says why. The rest of the app
            // stays neutral ("Connecting…", silent-transport-ui).
            return veilManager.isOnCooldown ? "veil_footer_on_no_front" : "veil_footer_on"
        }
    }

    private var statusColor: Color {
        switch connectionManager.connectionStatus {
        case .connected:    return Color.CT.online
        case .disconnected: return Color.CT.danger
        case .connecting:   return .orange
        case .unknown:      return Color.CT.textDim
        }
    }

    private var connectionStatus: String {
        switch connectionManager.connectionStatus {
        case .connected:    return "checkmark.circle.fill"
        case .disconnected: return "xmark.circle.fill"
        case .connecting:   return "arrow.triangle.2.circlepath.circle.fill"
        case .unknown:      return "questionmark.circle.fill"
        }
    }
    
    /// Which path traffic is on right now, as state — a colour and a symbol, not a bracketed
    /// letter that needed the legend below it to mean anything.
    private func pathSymbol(_ path: TrafficPath) -> String {
        switch path {
        case .direct:          return "arrow.right.circle.fill"
        case .veilFront:       return "shield.fill"
        case .veilWebTunnel:   return "shield.lefthalf.filled"
        case .veilCooldown:    return "exclamationmark.circle.fill"
        case .veilConnecting:  return "arrow.triangle.2.circlepath"
        }
    }

    private func pathColor(_ path: TrafficPath) -> Color {
        switch path {
        case .direct:          return Color.CT.accentDim
        case .veilFront:        return Color.CT.accent
        case .veilWebTunnel:    return Color.CT.accent
        case .veilCooldown:     return .orange
        case .veilConnecting:   return .orange
        }
    }
}

#Preview {
    NavigationStack {
        NetworkSettingsView()
    }
        .preferredColorScheme(.dark)
}
