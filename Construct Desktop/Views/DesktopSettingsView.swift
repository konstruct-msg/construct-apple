//
//  DesktopSettingsView.swift
//  Construct Desktop
//
//  The Settings window (⌘,): the system's sidebar over our panes, every pane built of the same
//  cards as the shared iOS ones — section header, `CTSectionGroup`, `CTSectionFooter`.
//

import SwiftUI

enum DesktopSettingsSelection {
    static let selectedSectionKey = "desktopSettingsSelectedSection"
    static var securitySectionRawValue: String { DesktopSettingsView.Section.security.rawValue }
}

struct DesktopSettingsView: View {

    enum Section: String, CaseIterable, Identifiable {
        case account
        case devices
        case appearance
        case general
        case security
        case notifications
        case storage
        case transcription
        case network
        case legal
        case diagnostics

        var id: String { rawValue }

        var titleKey: String {
            switch self {
            case .account:       return "desktop_settings_account"
            case .devices:       return "desktop_settings_devices"
            case .appearance:    return "appearance"
            case .general:       return "general"
            case .security:      return "security"
            case .notifications: return "notifications"
            case .storage:       return "desktop_settings_storage"
            case .transcription: return "stt_section_title"
            case .network:       return "network"
            case .legal:         return "legal_title"
            case .diagnostics:   return "diagnostics"
            }
        }

        /// The symbols of the iOS settings list, where it has the row.
        var symbol: String {
            switch self {
            case .account:       return "person.crop.circle"
            case .devices:       return "laptopcomputer"
            case .appearance:    return "paintbrush"
            case .general:       return "gearshape"
            case .security:      return "lock"
            case .notifications: return "bell"
            case .storage:       return "externaldrive"
            case .transcription: return "mic"
            case .network:       return "globe"
            case .legal:         return "hand.raised"
            case .diagnostics:   return "stethoscope"
            }
        }
    }

    @AppStorage(DesktopSettingsSelection.selectedSectionKey) private var selectedRawValue = Section.account.rawValue

    private var selected: Section { Section(rawValue: selectedRawValue) ?? .account }

    /// The list's selection. A click on the empty part of the sidebar clears it; the pane stays.
    private var selection: Binding<Section?> {
        Binding(
            get: { selected },
            set: { if let section = $0 { selectedRawValue = section.rawValue } }
        )
    }

    var body: some View {
        NavigationSplitView {
            List(selection: selection) {
                ForEach(Section.allCases) { section in
                    Label {
                        Text(LocalizedStringKey(section.titleKey))
                            .font(CTFont.body)
                    } icon: {
                        Image(systemName: section.symbol)
                            .foregroundStyle(Color.CT.text)
                    }
                    .foregroundStyle(Color.CT.text)
                    .background(SidebarSelectionTone())
                    .tag(section)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .background(Color.CT.bg)
            .toolbar(removing: .sidebarToggle)
            .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 300)
        } detail: {
            // MARK: Content pane
            Group {
                switch selected {
                case .account:       DesktopAccountSettingsView()
                case .devices:       DesktopDevicesSettingsTab()
                case .appearance:    DesktopAppearanceSettingsTab()
                case .general:       DesktopGeneralSettingsTab()
                case .security:      DesktopSecuritySettingsTab()
                case .notifications:  DesktopNotificationsSettingsTab()
                case .storage:        DesktopStorageSettingsTab()
                case .transcription:  DesktopTranscriptionSettingsTab()
                case .network:        DesktopNetworkSettingsTab()
                case .legal:          LegalView(showNavBar: false)
                case .diagnostics:   DesktopDiagnosticsSettingsTab()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color.CT.bg)
            // A setting that is on or off is a switch, as in System Settings; the Mac's default
            // here is a checkbox, which belongs before its label, not at the row's far end.
            .toggleStyle(.switch)
            .controlSize(.small)
            .navigationTitle(LocalizedStringKey(selected.titleKey))
        }
        .tint(Color.CT.accent)
        // Grows with the window; 720×560 is the floor, not the size (vault todo 107, C10).
        .frame(minWidth: 720, idealWidth: 720, maxWidth: .infinity,
               minHeight: 560, idealHeight: 560, maxHeight: .infinity)
    }
}

/// One row of a settings card: the label, and what sets or shows its value.
struct DesktopSettingsRow<Trailing: View>: View {
    let label: String
    var labelColor: Color = Color.CT.text
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(spacing: CTLayout.chromeGap) {
            Text(label)
                .font(CTFont.body)
                .foregroundStyle(labelColor)
            Spacer(minLength: CTLayout.inlinePad)
            trailing
        }
        .padding(.horizontal, CTLayout.edgePad)
        .padding(.vertical, CTLayout.chromeGap)
        .contentShape(Rectangle())
    }
}

/// The disclosure at the end of a row that opens something.
struct DesktopRowChevron: View {
    var color: Color = Color.CT.textDim

    var body: some View {
        Image(systemName: "chevron.right")
            .font(CTIcon.font(CTIcon.caption, weight: .semibold))
            .foregroundStyle(color)
            .accessibilityHidden(true)
    }
}

// MARK: - Replicas (linked devices)

private struct DesktopDevicesSettingsTab: View {
    var body: some View {
        DevicesView(showNavBar: false)
    }
}

// MARK: - General

private struct DesktopGeneralSettingsTab: View {
    @AppStorage("desktopSendOnEnter") private var sendOnEnter: Bool = true
    @AppStorage("desktopShowTimestamps") private var showTimestamps: Bool = true
    @State private var loginItem = DesktopLoginItemController()

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                // In the background: the window closes, the app keeps receiving.
                CTSettingsSectionHeader(title: NSLocalizedString("desktop_background_section", comment: ""))
                CTSectionGroup {
                    toggleRow("desktop_open_at_login", isOn: Binding(
                        get: { loginItem.row.isOn }, set: { loginItem.setOn($0) }
                    ))
                    if loginItem.row.needsApproval {
                        ConstructRowDivider(indent: CTLayout.edgePad)
                        DesktopSettingsRow(
                            label: NSLocalizedString("desktop_login_item_needs_approval", comment: ""),
                            labelColor: Color.CT.textDim
                        ) {
                            Button(NSLocalizedString("open_settings", comment: "")) { loginItem.openSystemSettings() }
                                .controlSize(.small)
                        }
                    }
                }
                CTSectionFooter("desktop_open_at_login_footer")

                CTSettingsSectionHeader(title: NSLocalizedString("composing", comment: ""))
                CTSectionGroup { toggleRow("send_on_enter", isOn: $sendOnEnter) }

                CTSettingsSectionHeader(title: NSLocalizedString("message_section", comment: ""))
                CTSectionGroup { toggleRow("show_timestamps", isOn: $showTimestamps) }

                Spacer()
            }
            .padding(.bottom, CTSpace.xl)
        }
        .background(Color.CT.bg)
        // System Settings may have changed it while the tab was away.
        .onAppear { loginItem.refresh() }
    }

    private func toggleRow(_ key: String, isOn: Binding<Bool>) -> some View {
        DesktopSettingsRow(label: NSLocalizedString(key, comment: "")) {
            Toggle(NSLocalizedString(key, comment: ""), isOn: isOn)
                .labelsHidden()
                .tint(Color.CT.accent)
        }
    }
}

// Re-declare for Desktop (small enum; shared one lives in AppearanceSettingsView)
enum DesktopTextSize: String, CaseIterable {
    case compact = "compact"
    case standard = "standard"
    case large = "large"

    var displayName: String {
        switch self {
        case .compact:  return NSLocalizedString("text_size_compact", comment: "")
        case .standard: return NSLocalizedString("text_size_standard", comment: "")
        case .large:    return NSLocalizedString("text_size_large", comment: "")
        }
    }
}

// MARK: - Appearance (top-level, as requested)
private struct DesktopAppearanceSettingsTab: View {
    @AppStorage("appTheme") private var appTheme: AppTheme = .dark
    @AppStorage("textSize") private var textSize: DesktopTextSize = .standard

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                // Theme
                CTSettingsSectionHeader(title: NSLocalizedString("theme", comment: ""))
                CTSectionGroup {
                    ForEach(AppTheme.allCases, id: \.self) { theme in
                        if theme != AppTheme.allCases.first { ConstructRowDivider(indent: CTLayout.edgePad) }
                        Button {
                            appTheme = theme
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: theme.iconName)
                                    .font(CTFont.ui(14))
                                    .foregroundStyle(appTheme == theme ? Color.CT.accent : Color.CT.textDim)
                                    .frame(width: 24, alignment: .leading)
                                Text(theme.displayName)
                                    .font(CTFont.body)
                                    .foregroundStyle(Color.CT.text)
                                Spacer()
                                if appTheme == theme {
                                    Image(systemName: "checkmark")
                                        .font(CTFont.ui(12, weight: .semibold))
                                        .foregroundStyle(Color.CT.accent)
                                }
                            }
                            .padding(.horizontal, CTLayout.edgePad)
                            .padding(.vertical, CTLayout.chromeGap)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                // Text size (controls CTFont scaling via UserDefaults "textSize")
                CTSettingsSectionHeader(title: NSLocalizedString("text_size", comment: ""))
                CTSectionGroup {
                    ForEach(DesktopTextSize.allCases, id: \.self) { size in
                        if size != DesktopTextSize.allCases.first { ConstructRowDivider(indent: CTLayout.edgePad) }
                        Button {
                            textSize = size
                        } label: {
                            HStack(spacing: 10) {
                                Text(size.displayName)
                                    .font(CTFont.body)
                                    .foregroundStyle(Color.CT.text)
                                Spacer()
                                if textSize == size {
                                    Image(systemName: "checkmark")
                                        .font(CTFont.ui(12, weight: .semibold))
                                        .foregroundStyle(Color.CT.accent)
                                }
                            }
                            .padding(.horizontal, CTLayout.edgePad)
                            .padding(.vertical, CTLayout.chromeGap)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                CTSectionFooter("text_size_footer")

                Spacer()
            }
            .padding(.bottom, CTSpace.xl)
        }
        .background(Color.CT.bg)
    }
}

// MARK: - Security

private struct DesktopSecuritySettingsTab: View {
    @Environment(AccountRecoveryViewModel.self) private var recoveryVM

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                // E2E Encryption info
                CTSettingsSectionHeader(title: NSLocalizedString("encryption_section", comment: ""))
                CTSectionGroup {
                    infoRow("e2e_protocol", value: "Double Ratchet + Kyber-768 (PQC)")
                    ConstructRowDivider(indent: CTLayout.edgePad)
                    infoRow("e2e_forward_secrecy", value: "Per-message ratchet")
                    ConstructRowDivider(indent: CTLayout.edgePad)
                    infoRow("e2e_key_agreement", value: "PQXDH (X25519 + Kyber KEM)")
                }

                DesktopSecurityView()
                    .environment(recoveryVM)

                Spacer()
            }
            .padding(.bottom, CTSpace.xl)
        }
        .background(Color.CT.bg)
    }

    private func infoRow(_ key: String, value: String) -> some View {
        DesktopSettingsRow(label: NSLocalizedString(key, comment: "")) {
            Text(value)
                .font(CTFont.caption)
                .foregroundStyle(Color.CT.textDim)
                .multilineTextAlignment(.trailing)
        }
    }
}

// MARK: - Notifications

private struct DesktopNotificationsSettingsTab: View {
    var body: some View {
        NotificationsSettingsView(showNavBar: false)
    }
}

// MARK: - Storage

private struct DesktopStorageSettingsTab: View {
    var body: some View {
        DataStorageSettingsView(showNavBar: false)
    }
}

// MARK: - Transcription

private struct DesktopTranscriptionSettingsTab: View {
    var body: some View {
        ScrollView {
            STTSettingsSection()
                .padding(.bottom, CTSpace.xl)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - Network

private struct DesktopNetworkSettingsTab: View {
    var body: some View {
        NetworkSettingsView(showNavBar: false)
    }
}

// MARK: - Diagnostics

private struct DesktopDiagnosticsSettingsTab: View {
    var body: some View {
        DiagnosticsView(showNavBar: false)
    }
}

#Preview {
    DesktopSettingsView()
        .environment(AuthViewModel(context: PersistenceController.shared.container.viewContext))
        .environment(SecurityViewModel())
        .environment(AccountRecoveryViewModel())
}
