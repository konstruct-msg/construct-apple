//
//  DevicesView.swift
//  ConstructMessenger
//
//  Device management: list linked devices, approve new devices, sign out of this device, and —
//  on the primary device only — take other devices out (vault decisions/
//  access-renews-by-device-signature п. 5; the server refuses it from a linked device).
//

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// History on its way to one device of the account.
struct HistorySend: Identifiable {
    enum Receiver: Equatable {
        case only(String)
        case ask
        case nobody
    }

    let kind: HistoryTransferSendView.Kind
    let deviceId: String
    var id: String { kind.id + deviceId }

    static func receiver(among others: [String]) -> Receiver {
        guard let first = others.first else { return .nobody }
        return others.count == 1 ? .only(first) : .ask
    }
}

struct DevicesView: View {

    var showNavBar: Bool = true

    @Environment(AuthViewModel.self) private var authViewModel
    @Environment(AccountRecoveryViewModel.self) private var recoveryVM

    @State private var devices: [AuthServiceClient.LinkedDevice] = []
    @State private var isLoading = false
    @State private var errorMessage: String? = nil
    @State private var showingQRSheet = false
    @State private var deviceToRevoke: AuthServiceClient.LinkedDevice? = nil
    @State private var showRevokeConfirm = false
    @State private var showSignOut = false
    @State private var showSignOutOthersConfirm = false
    @State private var historySend: HistorySend? = nil
    @State private var historyKindAwaitingDevice: HistoryTransferSendView.Kind? = nil
    @State private var showHistoryReceive = false
    @State private var showsCode = false
    @State private var scansCode = false
    @State private var showsLost = false

    /// What the account's key says of the devices listed (`AccountKeyService`).
    private var accountKey: AccountKeyService.State? { AccountKeyService.shared.state }

    var body: some View {
        let otherDevices = devices.filter { !$0.isCurrent }
        let removesOthers = AuthServiceClient.LinkedDevice.mayRemoveOthers(devices)
        VStack(spacing: 0) {

            ScrollView {
            LazyVStack(spacing: DevicesSettingsLayout.listSpacing) {
                if isLoading && devices.isEmpty {
                    CTSectionGroup {
                        HStack { Spacer(); ProgressView(); Spacer() }.padding()
                    }
                } else {
                    if accountKey?.standing == .disputed {
                        CTSectionGroup {
                            HStack(alignment: .firstTextBaseline, spacing: DevicesSettingsLayout.rowContentSpacing) {
                                CTStatusBadge(status: .error)
                                Text(LocalizedStringKey("account_key_disputed"))
                                    .font(CTFont.secondary)
                                    .foregroundStyle(Color.CT.text)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .deviceRowInsets()
                        }
                    }

                    if accountKey?.needsWords == true {
                        CTSectionGroup {
                            VStack(alignment: .leading, spacing: DevicesSettingsLayout.rowContentSpacing) {
                                HStack(alignment: .firstTextBaseline, spacing: DevicesSettingsLayout.rowContentSpacing) {
                                    CTStatusBadge(status: .warning)
                                    Text(LocalizedStringKey("account_key_needs_words"))
                                        .font(CTFont.secondary)
                                        .foregroundStyle(Color.CT.text)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Button(LocalizedStringKey("account_key_enter_words")) { showsLost = true }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .deviceRowInsets()
                        }
                    }

                    // MARK: - This Device (always first)
                    if let current = devices.first(where: { $0.isCurrent }) {
                        VStack(alignment: .leading, spacing: 0) {
                            CTSettingsSectionHeader(title: NSLocalizedString("this_device", comment: ""))
                            CTSectionGroup {
                                DeviceRow(device: current, isCurrent: true, onRevoke: nil)
                                    .deviceRowInsets()
                            }
                        }
                    }

                    // MARK: - Other Devices
                    if !otherDevices.isEmpty {
                        VStack(alignment: .leading, spacing: DevicesSettingsLayout.sectionSpacing) {
                            VStack(alignment: .leading, spacing: 0) {
                                CTSettingsSectionHeader(title: NSLocalizedString("other_devices", comment: ""))
                                CTSectionGroup {
                                    ForEach(Array(otherDevices.enumerated()), id: \.element.id) { index, device in
                                        if index > 0 { ConstructRowDivider(indent: DevicesSettingsLayout.dividerIndent) }
                                        DeviceRow(
                                            device: device,
                                            isCurrent: false,
                                            concern: DeviceConcern.of(device.id, in: accountKey),
                                            onVerify: { scansCode = true },
                                            onRevoke: removesOthers ? {
                                                deviceToRevoke = device
                                                showRevokeConfirm = true
                                            } : nil
                                        )
                                        .deviceRowInsets()
                                    }
                                }
                            }
                            ForEach(DeviceConcern.among(otherDevices.map(\.id), in: accountKey), id: \.self) { concern in
                                Text(LocalizedStringKey(concern.hint))
                                    .font(CTFont.secondary)
                                    .foregroundStyle(Color.CT.textDim)
                                    .settingsSectionHintInsets()
                            }
                            if removesOthers && otherDevices.count > 1 {
                                Text(LocalizedStringKey("other_devices_hint"))
                                    .font(CTFont.caption)
                                    .foregroundStyle(Color.CT.textDim)
                                    .settingsSectionHintInsets()
                            }
                        }
                    }

                    // MARK: - Link / Approve
                    VStack(alignment: .leading, spacing: DevicesSettingsLayout.sectionSpacing) {
                        CTSectionGroup {
                            DeviceLinkActions { showingQRSheet = true }
                        }
                        #if os(macOS)
                        .padding(.top, CTLayout.sectionTitleTop)
                        #endif
                        Text(LocalizedStringKey("linked_devices_hint"))
                            .font(CTFont.secondary)
                            .foregroundStyle(Color.CT.textDim)
                            .settingsSectionHintInsets()
                    }

                    // MARK: - History retry
                    VStack(alignment: .leading, spacing: DevicesSettingsLayout.sectionSpacing) {
                        CTSettingsSectionHeader(title: NSLocalizedString("history_sync_settings_section", comment: ""))
                        #if os(macOS)
                        historyButtons
                        #else
                        CTSectionGroup {
                            ConstructButtonRow(
                                systemImage: "bubble.left.and.bubble.right",
                                title: LocalizedStringKey("history_sync_settings_chats")
                            ) {
                                sendHistory(.chatsOnly)
                            }
                            ConstructRowDivider(indent: DevicesSettingsLayout.dividerIndent)
                            ConstructButtonRow(
                                systemImage: "photo.on.rectangle",
                                title: LocalizedStringKey("history_sync_settings_media")
                            ) {
                                sendHistory(.mediaOnly)
                            }
                            ConstructRowDivider(indent: DevicesSettingsLayout.dividerIndent)
                            // The other half of a retry: the device that is to receive
                            // listens here while the offering device picks Chats / Media only.
                            ConstructButtonRow(
                                systemImage: "wifi",
                                title: LocalizedStringKey("history_sync_receive_wifi")
                            ) {
                                showHistoryReceive = true
                            }
                            ConstructRowDivider(indent: DevicesSettingsLayout.dividerIndent)
                            ConstructButtonRow(
                                systemImage: "qrcode",
                                title: LocalizedStringKey("device_check_show")
                            ) {
                                showsCode = true
                            }
                        }
                        Text(LocalizedStringKey("history_sync_settings_hint"))
                            .font(CTFont.secondary)
                            .foregroundStyle(Color.CT.textDim)
                            .settingsSectionHintInsets()
                        #endif
                    }

                    // MARK: - Session management
                    VStack(alignment: .leading, spacing: DevicesSettingsLayout.sectionSpacing) {
                        VStack(alignment: .leading, spacing: 0) {
                            CTSettingsSectionHeader(title: NSLocalizedString("session_management", comment: ""))
                            CTSectionGroup {
                                ConstructActionRow(systemImage: "rectangle.portrait.and.arrow.right", title: LocalizedStringKey("sign_out_this_device"), role: .destructive) {
                                    showSignOut = true
                                }
                                if removesOthers && !otherDevices.isEmpty {
                                    ConstructRowDivider(indent: DevicesSettingsLayout.dividerIndent)
                                    ConstructActionRow(systemImage: "person.2.slash", title: LocalizedStringKey("sign_out_other_devices"), role: .destructive) {
                                        showSignOutOthersConfirm = true
                                    }
                                }
                                if !otherDevices.isEmpty {
                                    ConstructRowDivider(indent: DevicesSettingsLayout.dividerIndent)
                                    ConstructActionRow(systemImage: "exclamationmark.shield", title: LocalizedStringKey("device_lost"), role: .destructive) {
                                        showsLost = true
                                    }
                                }
                            }
                        }
                        if !otherDevices.isEmpty {
                            Text(LocalizedStringKey("device_lost_hint"))
                                .font(CTFont.secondary)
                                .foregroundStyle(Color.CT.textDim)
                                .settingsSectionHintInsets()
                        }
                        if !removesOthers && !otherDevices.isEmpty {
                            Text(LocalizedStringKey("sign_out_others_primary_only"))
                                .font(CTFont.secondary)
                                .foregroundStyle(Color.CT.textDim)
                                .settingsSectionHintInsets()
                        }
                    }
                }
            }
            .padding(.vertical, DevicesSettingsLayout.listVerticalPadding)
        } // ScrollView
        } // VStack
        .background(Color.CT.bg.ignoresSafeArea())
        #if os(iOS)
        .screenTitle(NSLocalizedString("linked_devices", comment: ""), shown: showNavBar)
        #endif
        .refreshable { await loadDevices() }
        .task { await loadDevices() }
        .task { AccountKeyService.shared.refresh() }

        // MARK: Sheets
        .sheet(isPresented: $showHistoryReceive) {
            HistoryTransferOfferView(
                userId: KeychainManager.shared.loadUserID() ?? "",
                localDeviceId: KeychainManager.shared.loadDeviceID() ?? "",
                onFinish: {},
                offersSkip: false
            )
            .sheetNavigation(closes: false)
        }
        .sheet(item: $historySend) { send in
            HistoryTransferSendView(
                kind: send.kind,
                userId: KeychainManager.shared.loadUserID() ?? "",
                peerDeviceId: send.deviceId
            )
            .sheetNavigation()
            .environment(\.managedObjectContext, PersistenceController.shared.container.viewContext)
        }
        .sheet(isPresented: $showsCode) { DeviceCodeShowView().sheetNavigation() }
        .sheet(isPresented: $scansCode) {
            // The device it knew by the code is told to `AccountKeyService` by the check itself.
            DeviceCodeScanView(userId: KeychainManager.shared.loadUserID() ?? "") {}
        }
        .sheet(isPresented: $showsLost) {
            DeviceLostView(model: lostDeviceModel()) { Task { await loadDevices() } }
                .sheetNavigation()
        }
        .sheet(isPresented: $showingQRSheet) { DeviceLinkQRSheet().sheetNavigation() }
        .confirmationDialog(
            LocalizedStringKey("history_sync_choose_device"),
            isPresented: Binding(
                get: { historyKindAwaitingDevice != nil },
                set: { if !$0 { historyKindAwaitingDevice = nil } }
            ),
            titleVisibility: .visible,
            presenting: historyKindAwaitingDevice
        ) { kind in
            ForEach(devices.filter { !$0.isCurrent }) { device in
                Button(device.nameWithId) { historySend = HistorySend(kind: kind, deviceId: device.id) }
            }
            Button(LocalizedStringKey("cancel"), role: .cancel) {}
        }

        // MARK: Confirmations — revoke device
        .confirmationDialog(
            LocalizedStringKey("device_revoke_confirm_title"),
            isPresented: $showRevokeConfirm,
            titleVisibility: .visible
        ) {
            if let device = deviceToRevoke {
                Button(LocalizedStringKey("device_revoke"), role: .destructive) {
                    Task { await revokeDevice(device) }
                }
            }
            Button(LocalizedStringKey("cancel"), role: .cancel) {}
        } message: {
            if let name = deviceToRevoke?.displayName {
                Text(String(format: NSLocalizedString("device_revoke_confirm_message", comment: ""), name))
            }
        }

        // MARK: Sign out this device — everything here is erased: the undo window of deleting
        .sheet(isPresented: $showSignOut) {
            SignOutConfirmationView()
                .environment(authViewModel)
        }

        // MARK: Confirmations — sign out other devices
        .confirmationDialog(
            LocalizedStringKey("sign_out_other_devices"),
            isPresented: $showSignOutOthersConfirm,
            titleVisibility: .visible
        ) {
            Button(LocalizedStringKey("sign_out_other_devices"), role: .destructive) {
                Task { await revokeAllOtherDevices() }
            }
            Button(LocalizedStringKey("cancel"), role: .cancel) {}
        } message: {
            Text(LocalizedStringKey("sign_out_other_devices_message"))
        }

        // MARK: Error alert
        .alert(LocalizedStringKey("error"), isPresented: .constant(errorMessage != nil)) {
            Button(LocalizedStringKey("ok"), role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    #if os(macOS)
    /// The ways to move history, as buttons under what they are for: a row each, as on the
    /// phone, was a third of the pane.
    private var historyButtons: some View {
        CTSectionGroup {
            VStack(alignment: .leading, spacing: CTSpace.m) {
                Text(LocalizedStringKey("history_sync_settings_hint"))
                    .font(CTFont.secondary)
                    .foregroundStyle(Color.CT.textDim)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: CTSpace.s) {
                    Button { sendHistory(.chatsOnly) } label: {
                        Label("history_sync_settings_chats", systemImage: "bubble.left.and.bubble.right")
                    }
                    Button { sendHistory(.mediaOnly) } label: {
                        Label("history_sync_settings_media", systemImage: "photo.on.rectangle")
                    }
                    Button { showHistoryReceive = true } label: {
                        Label("history_sync_receive_wifi", systemImage: "wifi")
                    }
                    Button { showsCode = true } label: {
                        Label("device_check_show", systemImage: "qrcode")
                    }
                }
                .controlSize(.regular)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(CTSpace.m)
        }
    }
    #endif

    // MARK: - History

    /// Who gets the history is the person's to say. Until 2026-12-27 it went to the first other
    /// device in the list, whichever one was waiting (TODO 460).
    private func sendHistory(_ kind: HistoryTransferSendView.Kind) {
        switch HistorySend.receiver(among: devices.filter { !$0.isCurrent }.map(\.id)) {
        case .only(let deviceId): historySend = HistorySend(kind: kind, deviceId: deviceId)
        case .ask: historyKindAwaitingDevice = kind
        case .nobody: errorMessage = NSLocalizedString("history_sync_no_other_device", comment: "")
        }
    }

    // MARK: - Lost or stolen

    private func lostDeviceModel() -> DeviceLostModel {
        DeviceLostModel(
            thisDevice: KeychainManager.shared.loadDeviceID() ?? "",
            others: devices.filter { !$0.isCurrent }.map {
                .init(id: $0.id, name: $0.nameWithId, concern: DeviceConcern.of($0.id, in: accountKey))
            },
            dependencies: .live(recoveryVM)
        )
    }

    // MARK: - Network

    private func loadDevices() async {
        isLoading = true
        defer { isLoading = false }
        do {
            devices = try await AuthServiceClient.shared.listDevices()
        } catch {
            // `.refreshable` cancels its task when the list under it redraws (`isLoading` swaps the
            // spinner for the rows), and `.task` starts the same load. A cancelled load is not a
            // failure: the other one is still running, and an alert for it says nothing true.
            if error is CancellationError || Task.isCancelled { return }
            errorMessage = error.userFacingMessage
            Log.error("listDevices failed: \(error)", category: "DevicesView")
        }
    }

    /// "Sign out of all other devices": the primary takes each one out in turn. One that stays is
    /// named to the person — a silent partial sign-out reads as done.
    private func revokeAllOtherDevices() async {
        let others = devices.filter { !$0.isCurrent }
        var stayed: [String] = []
        for device in others {
            do {
                try await AuthServiceClient.shared.revokeDevice(deviceId: device.id)
            } catch {
                stayed.append(device.nameWithId)
                Log.error("revokeDevice failed for \(device.id.prefix(8)): \(error)", category: "DevicesView")
            }
        }
        await loadDevices()
        if !stayed.isEmpty {
            errorMessage = String(
                format: NSLocalizedString("sign_out_others_failed", comment: ""),
                stayed.joined(separator: ", ")
            )
        }
    }

    private func revokeDevice(_ device: AuthServiceClient.LinkedDevice) async {
        do {
            try await AuthServiceClient.shared.revokeDevice(deviceId: device.id)
            await loadDevices()
        } catch {
            errorMessage = error.userFacingMessage
            Log.error("revokeDevice failed: \(error)", category: "DevicesView")
        }
    }
}

// MARK: - What is to be done about a device

/// Why a device in the list needs the person.
enum DeviceConcern: Hashable, CaseIterable {
    /// Nothing says it is ours.
    case unverified
    /// Its app is from before the account's key.
    case outdated

    static func of(_ deviceId: String, in state: AccountKeyService.State?) -> Self? {
        guard let state else { return nil }
        if state.unknown.contains(deviceId) { return .unverified }
        return state.outdated.contains(deviceId) ? .outdated : nil
    }

    /// Each once, however many devices it is about.
    static func among(_ devices: [String], in state: AccountKeyService.State?) -> [Self] {
        let found = Set(devices.compactMap { of($0, in: state) })
        return allCases.filter(found.contains)
    }

    var label: String {
        switch self {
        case .unverified: return "device_unverified"
        case .outdated: return "device_outdated"
        }
    }

    var hint: String {
        switch self {
        case .unverified: return "device_unverified_hint"
        case .outdated: return "device_outdated_hint"
        }
    }

    var whyItCannotStay: String {
        switch self {
        case .unverified: return "device_lost_unverified"
        case .outdated: return "device_lost_outdated"
        }
    }
}

// MARK: - Device Row

private struct DeviceRow: View {
    private static let addedDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()

    private static let relativeLastSeenFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    let device: AuthServiceClient.LinkedDevice
    let isCurrent: Bool
    var concern: DeviceConcern? = nil
    var onVerify: () -> Void = {}
    /// `nil` where this device may not take that one out: it is this device, or this device is not
    /// the primary.
    let onRevoke: (() -> Void)?

    var body: some View {
        HStack(spacing: DevicesSettingsLayout.rowContentSpacing) {
            CTRowIcon(sf: platformSFSymbol,
                      color: isCurrent ? Color.CT.accent : Color.CT.textDim)

            VStack(alignment: .leading, spacing: DevicesSettingsLayout.deviceMetaSpacing) {
                Text(device.displayName)
                    #if os(macOS)
                    .font(CTFont.bodyEmphasis)
                    #else
                    .font(CTFont.ui(16, weight: .bold))
                    #endif

                // The device id, in the same eight hex characters every log line prints.
                //
                // A name does not identify a device. This account went through three ids in two
                // days — `0d84b416`, `f1a3d746`, `38e653ec` — all of them the same Mac, relinked;
                // in a list keyed by name that is three identical rows, and there is no way to see
                // which one is still alive. The one that had been revoked kept running for a day
                // and its handshakes archived the other device's session on every peer it talked
                // to, and nothing on this screen could have shown that.
                //
                // It is also the string `DEVICE_SET` prints at every authenticated session, so the
                // screen and the log are comparable without translating between them.
                Text(device.shortId)
                    .font(CTFont.mono(DevicesSettingsLayout.deviceIdFontSize))
                    .foregroundStyle(Color.CT.textDim)
                    .textSelection(.enabled)

                if isCurrent {
                    HStack(spacing: DevicesSettingsLayout.currentStatusSpacing) {
                        Text("●")
                            .font(.system(size: DevicesSettingsLayout.currentStatusDotSize))
                            .foregroundStyle(Color.CT.accent)
                        Text(LocalizedStringKey("device_active_now"))
                            .font(CTFont.secondary)
                            .foregroundStyle(Color.CT.accent)
                    }
                } else {
                    Text(lastSeenText)
                        .font(CTFont.secondary)
                        .foregroundStyle(Color.CT.textDim)
                }

                if let concern {
                    HStack(spacing: DevicesSettingsLayout.currentStatusSpacing) {
                        CTStatusBadge(status: .warning, size: DevicesSettingsLayout.concernBadgeSize)
                        Text(LocalizedStringKey(concern.label))
                            .font(CTFont.secondary)
                            .foregroundStyle(Color.CT.text)
                    }
                    if concern == .unverified {
                        Button(LocalizedStringKey("device_verify"), action: onVerify)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
            }

            Spacer()

            if !isCurrent, let onRevoke {
                Button(role: .destructive, action: onRevoke) {
                    Image(systemName: "xmark.circle.fill")
                        .font(CTFont.headline)
                        .foregroundStyle(Color.CT.danger)
                }
                .buttonStyle(.plain)
                // Without one the symbol is read out by its own name, "Close".
                .accessibilityLabel(Text(LocalizedStringKey("device_revoke")))
            }
        }
    }

    private var platformSFSymbol: String {
        // The sealed description first — `device.platform` is what the server sent, and the
        // server holds no platform either. It stays as the fallback for the day a federated peer
        // sends one.
        switch device.described?.platform ?? device.platform {
        case .ios:     return "iphone"
        case .desktop: return "laptopcomputer"
        case .android: return "candybarphone"
        default:       return "desktopcomputer"
        }
    }

    private var lastSeenText: String {
        if abs(device.lastSeen.timeIntervalSince(device.createdAt)) < 5 {
            return String(
                format: NSLocalizedString("device_added_%@", comment: ""),
                Self.addedDateFormatter.string(from: device.createdAt)
            )
        }
        return Self.relativeLastSeenFormatter.localizedString(for: device.lastSeen, relativeTo: Date())
    }
}

extension AuthServiceClient.LinkedDevice {
    /// The device's own description, opened from `sealed_metadata`, or `nil` when there is none
    /// to open.
    ///
    /// `nil` is ordinary, not an error: a device that has not published yet, or published before
    /// this device was linked and has not re-sealed since, leaves no copy we can open. The row
    /// then shows what it showed before any of this existed — the short id, which identifies it
    /// either way.
    var described: Shared_Proto_Services_V1_DeviceMetadata? {
        guard !sealedMetadata.isEmpty else { return nil }
        return DeviceMetadataService.open(sealedMetadata, openingWith: CryptoManager.shared.openSealedToDevice)
    }

    var displayName: String {
        // `name` is the localised placeholder: the server holds no name and never will.
        if let name = described?.deviceName, !name.isEmpty { return name }
        return name
    }

    var shortId: String { String(id.prefix(8)) }

    /// Where a device is chosen or named with no row beside it: two that have not described
    /// themselves have one name (2026-12-27: "Device" and "Device", and one was to get the history).
    var nameWithId: String { "\(displayName) · \(shortId)" }
}

private extension View {
    func settingsSectionHintInsets() -> some View {
        padding(.horizontal, DevicesSettingsLayout.hintHorizontalPadding)
    }

    func deviceRowInsets() -> some View {
        padding(.horizontal, DevicesSettingsLayout.rowHorizontalPadding)
            .padding(.vertical, DevicesSettingsLayout.rowVerticalPadding)
    }
}

#if DEBUG
#Preview {
    let container = PreviewHelpers.createPreviewContainer()
    let context = container.viewContext
    let authViewModel = AuthViewModel(context: context)
    authViewModel.configureMockAuth()
    return NavigationStack {
        DevicesView()
            .environment(authViewModel)
            .environment(AccountRecoveryViewModel())
    }
    .preferredColorScheme(.dark)
}
#endif
