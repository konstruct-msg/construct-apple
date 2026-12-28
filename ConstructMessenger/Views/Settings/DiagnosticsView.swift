//
//  DiagnosticsView.swift
//  ConstructMessenger
//
//  In-app log viewer + share sheet for debugging without Xcode.
//

import SwiftUI
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

struct DiagnosticsView: View {
    var showNavBar: Bool = true

    init(showNavBar: Bool = true) {
        self.showNavBar = showNavBar
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(ChatsViewModel.self) private var chatsViewModel
    @State private var pickingLogChat = false
    
    @State private var recording = LogCollector.shared.recording
    @State private var confirmingRecordingOff = false
    @State private var logText: String = ""
    @State private var logSize: String = ""
    /// Bumped when a preview read is no longer the screen's. A read started on
    /// appear finishes on a background queue; writing that result into a view
    /// that is already being popped is the update that lands inside the
    /// dismissal. Leaving the screen retires the generation.
    @State private var logPreviewGeneration = 0
    @State private var push = PushNotificationManager.shared
    #if DEBUG
    /// The transcript path. Sampled once per chat push, so this lands on the *next* chat you open,
    /// not on the one behind this screen.
    @State private var ownedInsetStackEnabled = ChatViewportConfiguration.ownedInsetStackEnabled
    @AppStorage(CallsFeature.videoSwitchKey) private var videoCallsEnabled = CallsFeature.videoDefault

    /// What is holding the stream cursor back right now, sampled when the screen appears.
    @State private var heldEntry: (messageId: String, state: String, age: TimeInterval)?
    /// The cursor a skip forced, kept on screen so the action leaves a visible trace.
    @State private var skipResult: String?

    @AppStorage("stealth_mode_enabled") private var stealthOverrideEnabled = true
    // Stealth Privacy Pass token diagnostics — snapshotted on refresh (BlindTokenService
    // is not @Observable). Makes an empty wallet diagnosable: shows balance, the last
    // issuance outcome (e.g. "server issuance disabled" when TOKEN_ISSUER_KEY is unset),
    // and the count of sealed sends that went out token-less (anti-abuse degraded).
    @State private var tokenBalance: Int = 0
    @State private var tokenOutcome: String = "—"
    @State private var tokenOutcomeOk: Bool = true
    @State private var tokenlessSends: Int = 0
    // Silent re-init: contacts we currently hold a session with, offered as targets.
    @State private var reinitTargets: [ReinitTarget] = []
    @State private var showReinitPicker = false
    @State private var reinitStatus: String = "—"
    @State private var reinitOk = true
    /// PR-0 spike sheet. Goes away with `ScrollPositionSpikeView`.
    @State private var showScrollSpike = false

    private struct ReinitTarget: Identifiable {
        let id: String
        let name: String
    }

    // One-shot OTPK pool replace — recovery for pools poisoned before 74b6aff6.
    @State private var otpkReplaceStatus: String = "—"
    @State private var otpkReplaceOk = true
    @State private var isReplacingOtpks = false
    #endif
    private var isPushPermissionGranted: Bool {
        push.authorizationStatus == .authorized || push.authorizationStatus == .provisional
    }
    private var hasPushToken: Bool {
        push.deviceToken != nil
    }
    private var pushTokenStatusText: String {
        guard let token = push.deviceToken else {
            return NSLocalizedString("diagnostics_apns_token_missing", comment: "")
        }
        let prefix = String(token.prefix(DiagnosticsConfig.apnsTokenPreviewPrefixLength))
        return String(format: NSLocalizedString("diagnostics_apns_token_received_format", comment: ""), prefix)
    }
    private enum RecordingChoice: Hashable { case off, threeDays, untilTurnedOff }

    private var recordingChoice: Binding<RecordingChoice> {
        Binding {
            switch recording {
            case .off: return .off
            case .until: return .threeDays
            case .untilTurnedOff: return .untilTurnedOff
            }
        } set: { choice in
            switch choice {
            case .off: confirmingRecordingOff = recording != .off
            case .threeDays: record(.threeDays(from: Date()))
            case .untilTurnedOff: record(.untilTurnedOff)
            }
        }
    }

    private var recordingNote: String {
        switch recording {
        case .off:
            return NSLocalizedString("diagnostics_record_hint", comment: "")
        case .until(let end):
            return String(format: NSLocalizedString("diagnostics_record_until", comment: ""),
                          end.formatted(date: .abbreviated, time: .shortened))
        case .untilTurnedOff:
            return NSLocalizedString("diagnostics_record_open_hint", comment: "")
        }
    }

    private func record(_ new: LogRecording) {
        LogCollector.shared.setRecording(new) {
            // A crash from before is still with MetricKit, which keeps it for a week.
            CrashDiagnosticsCollector.shared.collectPastPayloads()
            refresh()
        }
        recording = LogCollector.shared.recording
    }
    private var registrationStatusText: String {
        push.isRegisteredWithServer
        ? NSLocalizedString("diagnostics_yes", comment: "")
        : NSLocalizedString("diagnostics_not_registered_with_server", comment: "")
    }

    var body: some View {
        ScrollView {
            // VStack, not LazyVStack. This screen is popped while its scroll view
            // is still decelerating — that is what "crash on the way out" is, and
            // a lazy stack recycles rows during that deceleration. The page is a
            // handful of sections, not a long list. One scroll view: a second,
            // nested one around the log preview was in the tree only once the
            // preview had loaded, which is the "sometimes".
            VStack(spacing: SettingsLayout.sectionSpacing) {
                

                // Push state and developer tools are Debug only: a Beta build gives testers the
                // log and nothing else (owner, 2026-11-03).
                #if DEBUG
                // MARK: - Push Notifications
                VStack(alignment: .leading, spacing: DiagnosticsLayout.sectionHintSpacing) {
                    VStack(alignment: .leading, spacing: 0) {
                        CTSettingsSectionHeader(title: NSLocalizedString("push_notifications", comment: ""), color: .orange)
                        CTSectionGroup {
                            diagRow(
                                label: NSLocalizedString("diagnostics_permission", comment: ""),
                                value: push.authorizationStatus.description,
                                ok: isPushPermissionGranted
                            )
                            ConstructRowDivider(indent: SettingsLayout.rowDividerIndent)
                            diagRow(
                                label: NSLocalizedString("diagnostics_apns_token", comment: ""),
                                value: pushTokenStatusText,
                                ok: hasPushToken
                            )
                            ConstructRowDivider(indent: SettingsLayout.rowDividerIndent)
                            diagRow(
                                label: NSLocalizedString("diagnostics_registered_with_server", comment: ""),
                                value: registrationStatusText,
                                ok: push.isRegisteredWithServer
                            )
                        }
                    }
                    if !push.isRegisteredWithServer {
                        Text(LocalizedStringKey("diagnostics_server_token_warning"))
                            .font(CTFont.mono(11))
                            .foregroundStyle(Color.CT.debug)
                            .padding(.horizontal, SettingsLayout.footerHorizontalPadding)
                    }
                }
                
                // MARK: - Dev Tools
                VStack(alignment: .leading, spacing: DiagnosticsLayout.sectionHintSpacing) {
                    VStack(alignment: .leading, spacing: 0) {
                        CTSettingsSectionHeader(title: NSLocalizedString("developer", comment: ""), color: .orange)
                        CTSectionGroup {
                            // The stream cursor, and the way out when it stops moving.
                            //
                            // Shows the head blocker rather than only offering the button: a
                            // destructive action whose target the user cannot see is one they can
                            // only press on faith. If nothing is held there is nothing to skip,
                            // and the row says so.
                            Button {
                                let skipped = StreamCursorTracker.shared.skipHeldBacklog()
                                heldEntry = nil
                                skipResult = skipped
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(LocalizedStringKey("diagnostics_skip_backlog_title"))
                                        .font(CTFont.mono(14))
                                        .foregroundStyle(Color.CT.debug)
                                    Text(heldEntry.map {
                                        String(
                                            format: NSLocalizedString("diagnostics_skip_backlog_held", comment: ""),
                                            String($0.messageId.prefix(8)), $0.state, Int($0.age)
                                        )
                                    } ?? NSLocalizedString("diagnostics_skip_backlog_clear", comment: ""))
                                        .font(CTFont.mono(11))
                                        .foregroundStyle(Color.CT.textDim)
                                    if let skipResult {
                                        Text(String(
                                            format: NSLocalizedString("diagnostics_skip_backlog_done", comment: ""),
                                            String(skipResult.prefix(20))
                                        ))
                                        .font(CTFont.mono(11))
                                        .foregroundStyle(Color.CT.danger)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(heldEntry == nil)
                            .padding(.horizontal, SettingsLayout.rowHorizontalPadding)
                            .padding(.vertical, SettingsLayout.rowVerticalPadding)
                            .onAppear { heldEntry = StreamCursorTracker.shared.headBlocker() }

                            Toggle(isOn: $ownedInsetStackEnabled) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(LocalizedStringKey("diagnostics_owned_inset_title"))
                                        .font(CTFont.mono(14))
                                        .foregroundStyle(Color.CT.debug)
                                    Text(LocalizedStringKey("diagnostics_owned_inset_hint"))
                                        .font(CTFont.mono(11))
                                        .foregroundStyle(Color.CT.textDim)
                                }
                            }
                            .tint(Color.CT.debug)
                            .padding(.horizontal, SettingsLayout.rowHorizontalPadding)
                            .padding(.vertical, SettingsLayout.rowVerticalPadding)
                            .onChange(of: ownedInsetStackEnabled) { _, on in
                                ChatViewportConfiguration.ownedInsetStackEnabled = on
                            }
                            Toggle(isOn: $videoCallsEnabled) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(LocalizedStringKey("diagnostics_video_calls_title"))
                                        .font(CTFont.mono(14))
                                        .foregroundStyle(Color.CT.debug)
                                    Text(LocalizedStringKey("diagnostics_video_calls_hint"))
                                        .font(CTFont.mono(11))
                                        .foregroundStyle(Color.CT.textDim)
                                }
                            }
                            .tint(Color.CT.debug)
                            .padding(.horizontal, SettingsLayout.rowHorizontalPadding)
                            .padding(.vertical, SettingsLayout.rowVerticalPadding)
                            Toggle(isOn: $stealthOverrideEnabled) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(LocalizedStringKey("diagnostics_stealth_override_title"))
                                        .font(CTFont.mono(14))
                                        .foregroundStyle(Color.CT.debug)
                                    Text(LocalizedStringKey("diagnostics_stealth_override_hint"))
                                        .font(CTFont.mono(11))
                                        .foregroundStyle(Color.CT.textDim)
                                }
                            }
                            .tint(Color.CT.debug)
                            .padding(.horizontal, SettingsLayout.rowHorizontalPadding)
                            .padding(.vertical, SettingsLayout.rowVerticalPadding)
                            ConstructActionRow(systemImage: "arrow.clockwise", title: LocalizedStringKey("diagnostics_force_spk_rotation"), role: .secondary) {
                                Task {
                                    await PreKeyRotationService.shared.forceRotate()
                                }
                            }
                            ConstructActionRow(systemImage: "arrow.triangle.2.circlepath", title: LocalizedStringKey("diagnostics_force_silent_reinit"), role: .secondary) {
                                loadReinitTargets()
                            }
                            ConstructRowDivider(indent: SettingsLayout.rowDividerIndent)
                            diagRow(label: "Last silent re-init", value: reinitStatus, ok: reinitOk)
                            ConstructRowDivider(indent: SettingsLayout.rowDividerIndent)
                            ConstructActionRow(
                                systemImage: "key.horizontal",
                                title: LocalizedStringKey("diagnostics_replace_otpk_pool"),
                                role: .secondary,
                                isLoading: isReplacingOtpks
                            ) {
                                replaceOtpkPool()
                            }
                            ConstructRowDivider(indent: SettingsLayout.rowDividerIndent)
                            diagRow(label: "Last OTPK pool replace", value: otpkReplaceStatus, ok: otpkReplaceOk)
                            ConstructRowDivider(indent: SettingsLayout.rowDividerIndent)
                            ConstructRowDivider(indent: SettingsLayout.rowDividerIndent)
                            // PR-0 of the chat viewport migration. Measures whether
                            // `.scrollPosition(id:)` or `.defaultScrollAnchor(.bottom)` wins when
                            // both are applied and the bottom pad moves. Remove with the spike —
                            // see client/ios/CHAT_VIEWPORT_MIGRATION.md.
                            ConstructActionRow(systemImage: "ruler", title: "SCROLL POSITION SPIKE", role: .secondary) {
                                showScrollSpike = true
                            }
                            ConstructRowDivider(indent: SettingsLayout.rowDividerIndent)
                            ConstructActionRow(systemImage: "exclamationmark.triangle", title: LocalizedStringKey("diagnostics_reset_local_data_keychain"), role: .destructive) {
                                resetLocalData()
                            }
                        }
                    }
                    Text(LocalizedStringKey("diagnostics_silent_reinit_footer"))
                        .font(CTFont.mono(12))
                        .foregroundStyle(Color.CT.textDim)
                        .padding(.horizontal, SettingsLayout.footerHorizontalPadding)
                    Text(LocalizedStringKey("diagnostics_dev_tools_footer"))
                        .font(CTFont.mono(12))
                        .foregroundStyle(Color.CT.textDim)
                        .padding(.horizontal, SettingsLayout.footerHorizontalPadding)
                }

                // MARK: - Stealth Tokens (Debug only)
                VStack(alignment: .leading, spacing: 0) {
                    CTSettingsSectionHeader(title: "STEALTH TOKENS", color: .orange)
                    CTSectionGroup {
                        diagRow(label: "Wallet balance", value: "\(tokenBalance)", ok: tokenBalance > 0)
                        ConstructRowDivider(indent: SettingsLayout.rowDividerIndent)
                        diagRow(label: "Last issuance", value: tokenOutcome, ok: tokenOutcomeOk)
                        ConstructRowDivider(indent: SettingsLayout.rowDividerIndent)
                        diagRow(label: "Token-less sends", value: "\(tokenlessSends)", ok: tokenlessSends == 0)
                    }
                }
                #endif


                // MARK: - Status
                CTSectionGroup {
                    HStack(spacing: SettingsLayout.rowContentSpacing) {
                        Image(systemName: "doc.text")
                            .font(CTIcon.font(CTIcon.row, weight: .semibold))
                            .foregroundStyle(recording != .off ? Color.CT.accent : Color.CT.textDim)
                            .lineLimit(1)
                            .fixedSize()
                            .frame(minWidth: SettingsLayout.rowIconMinWidth, alignment: .center)
                        Text(LocalizedStringKey("diagnostics_log_collection"))
                            .font(CTFont.mono(16, weight: .bold))
                            .foregroundStyle(Color.CT.text)
                        Spacer()
                        Picker(LocalizedStringKey("diagnostics_log_collection"), selection: recordingChoice) {
                            Text(LocalizedStringKey("diagnostics_status_off")).tag(RecordingChoice.off)
                            Text(LocalizedStringKey("diagnostics_record_days")).tag(RecordingChoice.threeDays)
                            Text(LocalizedStringKey("diagnostics_record_open")).tag(RecordingChoice.untilTurnedOff)
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .fixedSize()
                        .confirmationDialog(
                            LocalizedStringKey("diagnostics_record_off_title"),
                            isPresented: $confirmingRecordingOff, titleVisibility: .visible
                        ) {
                            Button(LocalizedStringKey("diagnostics_record_off_confirm"), role: .destructive) { record(.off) }
                            Button(LocalizedStringKey("cancel"), role: .cancel) {}
                        }
                    }
                    .padding(.horizontal, SettingsLayout.rowHorizontalPadding)
                    .padding(.vertical, SettingsLayout.rowVerticalPadding)

                    if !logSize.isEmpty {
                        ConstructRowDivider(indent: SettingsLayout.rowDividerIndent)
                        HStack(spacing: SettingsLayout.rowContentSpacing) {
                            Image(systemName: "externaldrive")
                                .font(CTIcon.font(CTIcon.row, weight: .semibold))
                                .foregroundStyle(Color.CT.textDim)
                                .lineLimit(1)
                                .fixedSize()
                                .frame(minWidth: SettingsLayout.rowIconMinWidth, alignment: .center)
                            Text(LocalizedStringKey("diagnostics_size"))
                                .font(CTFont.mono(16, weight: .bold))
                                .foregroundStyle(Color.CT.text)
                            Spacer()
                            Text(logSize)
                                .font(CTFont.mono(14))
                                .foregroundStyle(Color.CT.textDim)
                        }
                        .padding(.horizontal, SettingsLayout.rowHorizontalPadding)
                        .padding(.vertical, SettingsLayout.rowVerticalPadding)
                    }
                }

                CTSectionFooter(recordingNote)

                // MARK: - Actions
                CTSectionGroup {
                    
                    ConstructActionRow(systemImage: "square.and.arrow.up", title: LocalizedStringKey("diagnostics_share_logs"), role: .accent) {
                        shareArchive()
                    }
                    ConstructRowDivider(indent: SettingsLayout.rowDividerIndent)
                    ConstructActionRow(systemImage: "paperplane", title: LocalizedStringKey("diagnostics_send_logs_to_chat"), role: .accent) {
                        pickingLogChat = true
                    }
                }
                CTSectionFooter("diagnostics_log_contents")

                // MARK: - Recent Logs
                if !logText.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        CTSettingsSectionHeader(title: NSLocalizedString("diagnostics_recent_logs", comment: ""), color: .orange)
                        CTSectionGroup {
                            Text(logText)
                                .font(CTFont.mono(DiagnosticsLayout.recentLogFontSize))
                                .foregroundStyle(Color.CT.text)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(DiagnosticsLayout.recentLogPadding)
                                .textSelection(.enabled)
                        }
                    }
                }
                
                // MARK: - Actions
                CTSectionGroup {

                    ConstructActionRow(systemImage: "trash", title: LocalizedStringKey("diagnostics_clear_logs"), role: .destructive) {
                        clearLogs()
                    }
                }
            }
            .padding(.vertical, SettingsLayout.screenVerticalPadding)
        }
        .background(Color.CT.bg.ignoresSafeArea())
        #if os(iOS)
        .screenTitle(NSLocalizedString("diagnostics", comment: ""), shown: showNavBar)
        #endif
        .sheet(isPresented: $pickingLogChat) {
            ForwardPickerView(onPick: sendLogs(to:), title: NSLocalizedString("diagnostics_send_logs_to_chat", comment: ""))
                .sheetNavigation()
                #if os(macOS)
                .frame(minWidth: 420, minHeight: 480)
                #endif
        }
        .onAppear {
            // Pull MetricKit's retained window now. Its own delivery fires at most once every
            // 24h, which would mean a crash reported today is not shareable until tomorrow —
            // and this screen is exactly where someone goes after a crash.
            CrashDiagnosticsCollector.shared.collectPastPayloads()
            refresh()
        }
        .onDisappear {
            logPreviewGeneration += 1
        }
        #if DEBUG
        .confirmationDialog(
            LocalizedStringKey("diagnostics_force_silent_reinit"),
            isPresented: $showReinitPicker,
            titleVisibility: .visible
        ) {
            ForEach(reinitTargets) { target in
                Button(target.name) { forceSilentReinit(target) }
            }
            Button(LocalizedStringKey("cancel"), role: .cancel) {}
        }
        .sheet(isPresented: $showScrollSpike) {
            ScrollPositionSpikeView().sheetNavigation()
        }
        #endif
    }

    // MARK: - Helpers

    private func refresh() {
        #if DEBUG
        refreshStealthTokens()
        #endif
        recording = LogCollector.shared.recording
        let bytes = LogCollector.shared.getTotalLogSize()
        if bytes > 0 {
            logSize = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        } else {
            logSize = NSLocalizedString("diagnostics_empty", comment: "")
        }

        let files = LogCollector.shared.getAllLogFiles()
        guard let first = files.first else {
            logPreviewGeneration += 1
            logText = LogCollector.shared.recentLines(DiagnosticsConfig.recentLogLineLimit).joined(separator: "\n")
            return
        }

        logPreviewGeneration += 1
        let generation = logPreviewGeneration
        DispatchQueue.global(qos: .utility).async {
            let preview = Self.readLogPreview(from: first, lineLimit: DiagnosticsConfig.recentLogLineLimit)
            DispatchQueue.main.async {
                guard generation == logPreviewGeneration else { return }
                logText = preview
            }
        }
    }

    private func shareArchive() {
        DiagnosticLogShare.present()
    }

    /// The archive goes into the picked chat's composer; the person sends it there as an ordinary
    /// encrypted file. Nothing is sent from here.
    private func sendLogs(to chat: ChatRecord) {
        guard let archive = try? LogCollector.shared.createLogArchive() else {
            Log.error("Failed to create log archive for a chat", category: "Diagnostics")
            return
        }
        ComposerFileDrafts.shared.hand([archive], to: chat.id)
        chatsViewModel.selectedTab = 0
        chatsViewModel.chatToOpen = chat.id
        #if os(macOS)
        // Settings is a window of its own, over the one the chat opens in.
        MacChatWindows.bringToFront()
        #endif
    }

    private func clearLogs() {
        // Refresh when the deletion has actually happened, not after a fixed guess at how long it
        // takes. The 0.3 s timer raced the writer queue: under the log volume that makes a user
        // want to clear logs in the first place, it read the size before anything was removed.
        LogCollector.shared.clearLogs { refresh() }
    }

    private func diagRow(label: String, value: String, ok: Bool) -> some View {
        HStack(spacing: SettingsLayout.rowContentSpacing) {
            Circle()
                .fill(ok ? Color.CT.accent : Color.CT.danger)
                .frame(width: DiagnosticsLayout.statusDotSize, height: DiagnosticsLayout.statusDotSize)
                .frame(width: SettingsLayout.rowIconMinWidth, alignment: .center)
            Text(label)
                .font(CTFont.mono(16, weight: .bold))
                .foregroundStyle(Color.CT.text)
            Spacer()
            Text(value)
                .font(CTFont.mono(13))
                .foregroundStyle(ok ? Color.CT.textDim : Color.CT.danger)
        }
        .padding(.horizontal, SettingsLayout.rowHorizontalPadding)
        .padding(.vertical, SettingsLayout.rowVerticalPadding)
    }

    /// Last `lineLimit` lines of a log file, read from the end.
    ///
    /// This used to be `String(contentsOf:)` + `split` + `suffix` — the whole file (up to
    /// `LogCollector.maxFileSize`, 5 MB) decoded into a String and then sliced into ~50 000
    /// Substrings, to keep 200 of them. It ran on every `onAppear` of the screen people open
    /// *because* something is wrong. Now it reads a bounded tail and never touches the rest.
    ///
    /// This is not a claimed fix for the reported crash on leaving Diagnostics — that has no
    /// diagnosis yet and needs the crash report. It is a disproportionate read, fixed on its
    /// own merits.
    nonisolated private static func readLogPreview(from url: URL, lineLimit: Int) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return "" }

        // Enough for `lineLimit` lines at a generous average width, capped so a file of very long
        // lines cannot pull the old behaviour back in through the window size.
        let window = UInt64(min(DiagnosticsConfig.recentLogTailBytes, Int(end)))
        guard window > 0, (try? handle.seek(toOffset: end - window)) != nil,
              let data = try? handle.readToEnd()
        else { return "" }

        // A window boundary can land mid-character; drop up to 3 leading bytes to find a valid
        // start rather than returning nothing.
        var text: String?
        for skip in 0..<min(4, data.count) where text == nil {
            text = String(data: data.dropFirst(skip), encoding: .utf8)
        }
        guard let text else { return "" }

        // The first line is almost certainly cut in half by the window — drop it unless the
        // window covered the whole file.
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        if window < end, !lines.isEmpty { lines.removeFirst() }
        return lines.suffix(lineLimit).joined(separator: "\n")
    }

    #if DEBUG
    private func refreshStealthTokens() {
        tokenBalance = TokenWalletService.shared.balance
        tokenlessSends = PerformanceMetrics.shared.count(event: .stealthTokenlessSend)
        if let outcome = BlindTokenService.shared.lastOutcome {
            if case .issued = outcome { tokenOutcomeOk = true } else { tokenOutcomeOk = false }
            var label = outcome.diagnosticLabel
            if let at = BlindTokenService.shared.lastOutcomeDate {
                let mins = Int(Date().timeIntervalSince(at) / 60)
                label += mins <= 0 ? " (just now)" : " (\(mins)m ago)"
            }
            tokenOutcome = label
        } else {
            tokenOutcome = "no attempt yet"
            tokenOutcomeOk = false
        }
    }

    /// Contacts we currently hold a Double Ratchet session with — the only valid targets, since
    /// the point is to re-init *while the peer still holds the old session*.
    private func loadReinitTargets() {
        let chats = (try? LocalRepositories.chats.chats()) ?? []
        reinitTargets = chats.compactMap { chat in
            guard CryptoManager.shared.hasSessionWithAnyDevice(ofPeer: chat.peerId) else { return nil }
            let name = (try? LocalRepositories.contacts.contact(chat.peerId))?.resolvedDisplayName ?? chat.peerId
            return ReinitTarget(id: chat.peerId, name: name)
        }
        if reinitTargets.isEmpty {
            reinitStatus = "no contact has an active session"
            reinitOk = false
        } else {
            showReinitPicker = true
        }
    }

    /// Re-establish our session with `target` as INITIATOR **without telling the peer**.
    ///
    /// This manufactures, on demand, the asymmetry that otherwise only appears by chance: we hold
    /// a fresh ratchet, the peer still holds the old one, so our next message reaches them as a
    /// PQXDH v2 carrier (msgNum=0, KEM ciphertext in the header) on a session they already have —
    /// the input a host used to mishandle (see decisions/host-dropped-action-returns).
    ///
    /// The reopen is asked for by name: the bundle the key server serves names a device, and
    /// `initializeSession` replaces our session with that device (`reopenSession`). A proactive run
    /// would leave a held session alone (todo/253). Nothing is sent to the peer — announcing is
    /// precisely what we must not do here.
    ///
    /// Send **two** messages afterwards. The first proves the carrier was decrypted; the second,
    /// which still carries the handshake header until the peer answers, proves the peer kept the
    /// session it opened from the first.
    private func forceSilentReinit(_ target: ReinitTarget) {
        reinitStatus = "re-initialising…"
        reinitOk = true
        Task { @MainActor in
            do {
                let service = SessionInitializationService.shared
                let bundle = try await service.fetchPublicKeyWithRetry(
                    userId: target.id, consumeOneTimePrekey: true
                )
                try service.initializeSession(userId: target.id, bundle: bundle)
                reinitStatus = "OK → \(target.name): now send TWO messages"
                reinitOk = true
                Log.info("DIAG[silent_reinit]: re-initialised with \(target.id.prefix(8))… — peer still holds the old session", category: "Diagnostics")
            } catch {
                reinitStatus = "failed: \(error.localizedDescription)"
                reinitOk = false
                Log.error("DIAG[silent_reinit]: failed for \(target.id.prefix(8))…: \(error)", category: "Diagnostics")
            }
        }
    }

    /// Replace the whole server-side OTPK pool in one shot, and prune the local privates the
    /// replace just retired.
    ///
    /// Recovery, not maintenance. Before `74b6aff6` the append path pruned local privates by id
    /// cutoff while the server retires nothing, so the server still holds public halves whose
    /// privates we deleted. That fix stops new damage; it cannot restore deleted keys. The server
    /// hands out `ORDER BY uploaded_at ASC`, so those dead keys are exactly the ones it serves
    /// next — every one costs a peer a failed 4-DH init and a fall back to 3-DH.
    ///
    /// `replace_existing=true` is the only operation that retires the pool (`key-service` sets
    /// `is_expired` on every live row), which is what makes the poisoned entries unreachable and
    /// what makes the follow-up prune correct here.
    ///
    /// Cost, accepted deliberately: a bundle a peer fetched moments ago is invalidated too, so
    /// their next first-message goes to heal. `pruneGraceWindow` only protects our own side.
    /// Run it once per device, not routinely — see decisions/otpk-pool-lifecycle.
    private func replaceOtpkPool() {
        guard !isReplacingOtpks else { return }
        guard let deviceId = KeychainManager.shared.loadDeviceID(), !deviceId.isEmpty else {
            otpkReplaceStatus = "no device id"
            otpkReplaceOk = false
            return
        }
        isReplacingOtpks = true
        otpkReplaceStatus = "replacing…"
        otpkReplaceOk = true
        Task { @MainActor in
            defer { isReplacingOtpks = false }
            do {
                let uploaded = try await OtpkReplenishmentService.generateAndUpload(
                    count: OtpkReplenishmentService.replenishBatchSize,
                    deviceId: deviceId,
                    replaceExisting: true
                )
                let localCount = CryptoManager.shared.oneTimePrekeyCount()
                otpkReplaceStatus = "OK — \(uploaded) uploaded, \(localCount) local"
                otpkReplaceOk = true
                Log.info(
                    "DIAG[otpk_pool_replaced]: \(uploaded) keys uploaded with replaceExisting, \(localCount) privates held locally — poisoned server entries are now expired",
                    category: "Diagnostics"
                )
            } catch {
                otpkReplaceStatus = "failed: \(error.localizedDescription)"
                otpkReplaceOk = false
                Log.error("DIAG[otpk_pool_replaced]: failed: \(error)", category: "Diagnostics")
            }
        }
    }

    private func resetLocalData() {
        // --- Keychain: crypto keys ---
        KeychainManager.shared.deleteAllKeys()       // identity_key, signing_key, crypto_private_keys_json, sessions
        KeychainManager.shared.deleteDeviceKeys()    // deviceId, deviceSigningKey, deviceIdentityKey
        KeychainManager.shared.deleteOtpks()     // crypto_otpks (OTPK bundle)
        KeychainManager.shared.deleteMlsStore()  // mls_store (MLS group store snapshot)
        KeychainManager.shared.deleteSessionToken()
        KeychainManager.shared.deleteRefreshToken()

        // Kyber prekeys (the core's store) and whatever an older build kept outside it
        KeychainManager.shared.deleteKyberPrekeys()
        KyberPrekeyService.deleteLegacyItems()
        KyberPrekeyService.resetPublishState()

        // Orchestrator CFE state (session archive index, locks, etc.)
        CryptoManager.shared.clearOrchestratorStateCFE()

        // Clear in-memory session state so the app shows the registration screen
        AuthSessionManager.shared.clearSession()

        // --- UserDefaults: registration / migration flags ---
        let keysToRemove = [
            "construct.deviceId", "construct.userId",
            "pqcKyberSPKMigrationV1Done",
            "ice_bridge_cert", "veilActiveRelay", "ice_enabled",
            "recovery_is_setup", "recovery_banner_dismissed",
            "construct.kyber.otpk.nextKeyId",
        ]
        keysToRemove.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        Log.info("[DEV] Full Keychain + UserDefaults wipe complete (device will re-register on next launch)", category: "Diagnostics")
    }
    #endif
}

#Preview {
    NavigationStack { DiagnosticsView() }
        .preferredColorScheme(.dark)
}
