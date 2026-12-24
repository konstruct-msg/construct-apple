//
//  NotificationsSettingsView.swift
//  ConstructMessenger
//
//  Created by Maxim Eliseyev on 02.01.2026.
//

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
import UserNotifications

struct NotificationsSettingsView: View {
    var showNavBar: Bool = true

    /// Every switch here has a reader (`MessageAlertSettings`). Adding one means adding what
    /// obeys it: until 2026-12-24 six stood here and none did anything.
    @AppStorage(MessageAlertSettings.showsKey) private var showsMessages: Bool = true
    @AppStorage(MessageAlertSettings.soundsKey) private var sounds: Bool = true

    // MARK: - State
    @State private var authorizationStatus: UNAuthorizationStatus = .notDetermined
    private let notificationCenter = UNUserNotificationCenter.current()

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
            LazyVStack(spacing: NotificationsSettingsLayout.compactSectionSpacing) {

                // MARK: - Message Notifications
                CTSettingsSectionHeader(title: NSLocalizedString("message_notifications", comment: ""))
                CTSectionGroup {
                    switchRow("show_message_notifications", isOn: $showsMessages)
                    if showsMessages {
                        ConstructRowDivider(indent: CTLayout.edgePad)
                        switchRow("notification_sound", isOn: $sounds)
                    }
                }
                CTSectionFooter("message_notifications_footer")

                // MARK: - System Permission Status
                CTSettingsSectionHeader(title: NSLocalizedString("system_notification_settings", comment: ""))
                CTSectionGroup {
                    HStack {
                        Text(LocalizedStringKey("status"))
                            .font(CTFont.body)
                            .foregroundColor(SettingsLayout.rowLabel)
                        Spacer()
                        Text(statusText)
                            .font(CTFont.body)
                            .foregroundColor(statusColor)
                        CTStatusBadge(status: statusBadge)
                    }
                    .padding(.horizontal, NotificationsSettingsLayout.rowHorizontalPadding)
                    .padding(.vertical, NotificationsSettingsLayout.rowVerticalPadding)

                    if authorizationStatus == .denied {
                        ConstructRowDivider(indent: CTLayout.edgePad)
                        Button(action: openSystemSettings) {
                            HStack {
                                Text(LocalizedStringKey("open_system_settings"))
                                    .font(CTFont.body)
                                    .foregroundColor(SettingsLayout.rowLabel)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(CTFont.body)
                                    .foregroundColor(Color.CT.accent)
                            }
                            .padding(.horizontal, NotificationsSettingsLayout.rowHorizontalPadding)
                            .padding(.vertical, NotificationsSettingsLayout.rowVerticalPadding)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else if authorizationStatus == .notDetermined {
                        ConstructRowDivider(indent: CTLayout.edgePad)
                        Button(action: requestNotificationPermission) {
                            HStack {
                                Text(LocalizedStringKey("grant_permission"))
                                    .font(CTFont.body)
                                    .foregroundColor(Color.CT.accent)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(CTFont.body)
                                    .foregroundColor(Color.CT.accent)
                            }
                            .padding(.horizontal, NotificationsSettingsLayout.rowHorizontalPadding)
                            .padding(.vertical, NotificationsSettingsLayout.rowVerticalPadding)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                if authorizationStatus == .denied {
                    CTSectionFooter("notification_permissions_required", color: .orange)
                } else {
                    CTSectionFooter("system_settings_footer")
                }

                // MARK: - Push Notifications
                // The Desktop app takes no push: it has no entitlement for one, and hears of a
                // message over its own connection.
                #if os(iOS)
                CTSettingsSectionHeader(title: NSLocalizedString("push_notifications", comment: ""))
                CTSectionGroup {
                    VStack(alignment: .leading, spacing: NotificationsSettingsLayout.pushDetailSpacing) {
                        Text(LocalizedStringKey("push_privacy_notice"))
                            .font(CTFont.body)
                            .foregroundColor(Color.CT.textDim)
                        Text(LocalizedStringKey("push_privacy_notice_text"))
                            .font(CTFont.caption)
                            .foregroundColor(Color.CT.textDim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, NotificationsSettingsLayout.rowHorizontalPadding)
                    .padding(.vertical, NotificationsSettingsLayout.rowVerticalPadding)
                }
                #endif
            }
            .padding(.vertical, NotificationsSettingsLayout.sectionVerticalPadding)
            #if os(iOS)
            .screenTitle(NSLocalizedString("notifications", comment: ""), shown: showNavBar)
            #endif
        }
            .onAppear {
                checkNotificationAuthorization()
            }
            .onChange(of: [showsMessages, sounds]) { _, _ in
                LocalNotificationManager.publishSettingsForExtension()
            }
            }
        .background(Color.CT.bg.ignoresSafeArea())
    }

    private func switchRow(_ title: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title)
                .font(CTFont.body)
                .foregroundColor(SettingsLayout.rowLabel)
        }
        .toggleStyle(.switch)
        .tint(Color.CT.accent)
        .padding(.horizontal, NotificationsSettingsLayout.rowHorizontalPadding)
        .padding(.vertical, NotificationsSettingsLayout.rowVerticalPadding)
    }

    // MARK: - Computed Properties
    private var statusBadge: CTStatus {
        switch authorizationStatus {
        case .authorized:    return .ok
        case .denied:        return .error
        case .notDetermined: return .warning
        case .provisional:   return .ok
        case .ephemeral:     return .ok
        @unknown default:    return .unknown
        }
    }

    private var statusColor: Color {
        switch authorizationStatus {
        case .authorized:
            return Color.CT.accent
        case .denied:
            return Color.CT.danger
        case .notDetermined:
            return .orange
        case .provisional:
            return Color.CT.accent
        case .ephemeral:
            return Color.CT.accent
        @unknown default:
            return Color.CT.textDim
        }
    }

    private var statusText: LocalizedStringKey {
        switch authorizationStatus {
        case .authorized:
            return "authorized"
        case .denied:
            return "denied"
        case .notDetermined:
            return "not_determined"
        case .provisional:
            return "authorized"
        case .ephemeral:
            return "authorized"
        @unknown default:
            return "unknown"
        }
    }

    // MARK: - Methods
    private func checkNotificationAuthorization() {
        notificationCenter.getNotificationSettings { settings in
            let status = settings.authorizationStatus
            Task { @MainActor in
                authorizationStatus = status
            }
        }
    }

    private func requestNotificationPermission() {
        notificationCenter.requestAuthorization(options: [.alert, .badge, .sound]) { granted, _ in
            Task { @MainActor in
                checkNotificationAuthorization()
                if granted {
                    showsMessages = true
                }
            }
        }
    }

    private func openSystemSettings() {
        #if canImport(UIKit)
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
        #else
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Library/PreferencePanes/Notifications.prefPane"))
        #endif
    }
}

// MARK: - Preview
#Preview {
    NavigationStack {
        NotificationsSettingsView()
    }
        .preferredColorScheme(.dark)
}
