//
//  DesktopAccountSettingsView.swift
//  Construct Desktop
//
//  The account on macOS: avatar, display name, username, export, sign-out, deletion.
//  Account deletion uses the shared DeleteAccountConfirmationView (abort window).
//

import SwiftUI
import CoreData
import AppKit
import UniformTypeIdentifiers

struct DesktopAccountSettingsView: View {
    @Environment(\.managedObjectContext) private var viewContext
    @Environment(AuthViewModel.self) private var authViewModel
    @Environment(AccountRecoveryViewModel.self) private var recoveryVM

    @State private var viewModel = SettingsViewModel()
    @State private var showingRecoverySetup = false
    @State private var recoveryBannerDismissed = UserDefaults.standard.bool(forKey: "recovery_banner_dismissed")
    @State private var originalUsername: String = ""
    @State private var showDeleteConfirm = false
    @State private var showSignOutConfirm = false
    @State private var showExportAlert = false

    var body: some View {
        @Bindable var vm = viewModel
        ScrollView {
            VStack(spacing: 0) {
                if recoveryVM.statusLoaded && !recoveryVM.isSetup && !recoveryBannerDismissed {
                    recoveryBanner
                }
                avatarSection
                identitySection
                privacySection
                sessionSection
                dangerSection
            }
            .padding(.bottom, CTSpace.xl)
        }
        .background(Color.CT.bg)
        .onAppear {
            viewModel.setContext(viewContext)
            if viewModel.needsUserInfoRefresh(from: authViewModel) {
                viewModel.loadUserInfo(from: authViewModel)
            }
            originalUsername = viewModel.username
        }
        .onReceive(NotificationCenter.default.publisher(for: .ownProfileDidChange)) { _ in
            viewModel.loadUserInfo(from: authViewModel)
            originalUsername = viewModel.username
        }
        .task { await authViewModel.refreshOwnUsernameFromServer() }
        .task { await recoveryVM.loadStatus() }
        .sheet(isPresented: $showingRecoverySetup) {
            RecoverySetupView().sheetNavigation(closes: false)
                .environment(recoveryVM)
                .frame(minWidth: 480, minHeight: 520)
                .onDisappear { Task { await recoveryVM.refreshStatus() } }
        }
        .onChange(of: viewModel.usernameSaved) { _, saved in
            if saved { originalUsername = viewModel.username }
        }
        .alert(NSLocalizedString("export_my_data", comment: ""), isPresented: $showExportAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(NSLocalizedString("export_coming_soon_message", comment: ""))
        }
        // Signing out erases this Mac's copy of everything: the undo window of deleting, as on iOS.
        .sheet(isPresented: $showSignOutConfirm) {
            SignOutConfirmationView()
                .environment(authViewModel)
        }
        .sheet(isPresented: $showDeleteConfirm) {
            DeleteAccountConfirmationView(
                onDelete: { authViewModel.deleteAccount() },
                onCancel: { showDeleteConfirm = false }
            )
            .environment(authViewModel)
        }
    }

    // MARK: - Recovery banner

    private var recoveryBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(CTFont.ui(16, weight: .semibold))
                .foregroundStyle(Color.CT.danger)
            VStack(alignment: .leading, spacing: 6) {
                Text(NSLocalizedString("recovery_not_configured_title", comment: "").uppercased())
                    .font(CTFont.badge)
                    .foregroundStyle(Color.CT.danger)
                Text(NSLocalizedString("recovery_banner_subtitle", comment: ""))
                    .font(CTFont.caption)
                    .foregroundStyle(Color.CT.textDim)
                Button { showingRecoverySetup = true } label: {
                    HStack(spacing: 4) {
                        Text(NSLocalizedString("recovery_setup_action", comment: ""))
                            .font(CTFont.badge)
                        Image(systemName: "chevron.right")
                            .font(CTFont.ui(10, weight: .semibold))
                    }
                    .foregroundStyle(Color.CT.accent)
                }
                .buttonStyle(.plain)
            }
            Spacer()
            Button {
                recoveryBannerDismissed = true
                UserDefaults.standard.set(true, forKey: "recovery_banner_dismissed")
            } label: {
                Image(systemName: "xmark")
                    .font(CTFont.ui(11))
                    .foregroundStyle(Color.CT.textDim)
            }
            .accessibilityLabel(Text(LocalizedStringKey("close")))
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(Color.CT.danger.opacity(0.08))
    }

    // MARK: - Avatar

    private var avatarSection: some View {
        VStack(spacing: CTSpace.m) {
            let seed = viewModel.userId
            let initials: String = {
                let name = viewModel.displayName.isEmpty
                    ? DisplayNameGenerator.generate(from: viewModel.userId)
                    : viewModel.displayName
                let parts = name.split(separator: " ")
                if parts.count >= 2 {
                    return String(parts[0].prefix(1) + parts[1].prefix(1)).uppercased()
                }
                return String(name.prefix(2)).uppercased()
            }()

            if let img = viewModel.profileImage {
                CTHexAvatar(initials: initials,
                            image: Image(nsImage: img),
                            size: CTAvatarSize.hero,
                            colorSeed: seed)
                    .onTapGesture { pickAvatar() }
                    .accessibilityHidden(true)  // the button below does the same
            } else {
                CTHexAvatar(initials: initials, size: CTAvatarSize.hero, colorSeed: seed)
                    .onTapGesture { pickAvatar() }
                    .accessibilityHidden(true)  // the button below does the same
            }

            HStack(spacing: CTSpace.s) {
                Button(NSLocalizedString("change_photo", comment: "")) { pickAvatar() }
                if viewModel.profileImage != nil {
                    Button(NSLocalizedString("remove_avatar", comment: ""), role: .destructive) { removeAvatar() }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, CTSpace.xl)
        .padding(.bottom, CTSpace.s)
    }

    // MARK: - Identity

    private var identitySection: some View {
        @Bindable var vm = viewModel
        return VStack(alignment: .leading, spacing: 0) {
            CTSettingsSectionHeader(title: NSLocalizedString("identity_section", comment: ""))

            CTSectionGroup {
                // User ID (read-only)
                HStack {
                    Text(NSLocalizedString("user_id", comment: ""))
                        .font(CTFont.body)
                        .foregroundStyle(Color.CT.text)
                        .frame(width: Self.fieldLabelWidth, alignment: .leading)
                    let uid = viewModel.userId
                    let short = uid.count > 16 ? "\(uid.prefix(8))…\(uid.suffix(4))" : uid
                    Text(short.isEmpty ? "—" : short)
                        .font(CTFont.mono(11))
                        .foregroundStyle(Color.CT.textDim)
                        .textSelection(.enabled)
                    Spacer()
                }
                .padding(.horizontal, CTLayout.edgePad).padding(.vertical, CTSpace.m)

                ConstructRowDivider(indent: CTLayout.edgePad)

                // Display Name (editable)
                HStack {
                    Text(NSLocalizedString("display_name", comment: ""))
                        .font(CTFont.body)
                        .foregroundStyle(Color.CT.text)
                        .frame(width: Self.fieldLabelWidth, alignment: .leading)
                    TextField("", text: $vm.displayName)
                        .accessibilityLabel(Text("display_name"))
                        .font(CTFont.body)
                        .foregroundStyle(Color.CT.text)
                        .textFieldStyle(.plain)
                        .ctInputChrome(.compact)
                        .onChange(of: vm.displayName) { _, val in
                            viewModel.saveDisplayName(val, authViewModel: authViewModel)
                        }
                }
                .padding(.horizontal, CTLayout.edgePad).padding(.vertical, CTSpace.m)

                ConstructRowDivider(indent: CTLayout.edgePad)

                // Username (editable, server-validated)
                HStack {
                    Text(NSLocalizedString("username", comment: ""))
                        .font(CTFont.body)
                        .foregroundStyle(Color.CT.text)
                        .frame(width: Self.fieldLabelWidth, alignment: .leading)
                    TextField("", text: $vm.username)
                        .accessibilityLabel(Text("username"))
                        .font(CTFont.body)
                        .foregroundStyle(Color.CT.text)
                        .textFieldStyle(.plain)
                        .ctInputChrome(
                            .compact,
                            strokeColor: viewModel.usernameSaveError == nil ? Color.CT.noise : Color.CT.danger
                        )
                        .autocorrectionDisabled()
                        .onSubmit { Task { await saveUsernameIfNeeded() } }
                    if viewModel.isSavingUsername {
                        ProgressView().scaleEffect(0.6)
                    } else if viewModel.username != originalUsername {
                        Button(NSLocalizedString("save", comment: "")) {
                            Task { await saveUsernameIfNeeded() }
                        }
                        .font(CTFont.caption)
                        .foregroundStyle(Color.CT.accent)
                        .buttonStyle(.plain)
                    } else if viewModel.usernameSaved {
                        CTStatusBadge(status: .ok, size: 13)
                    }
                }
                .padding(.horizontal, CTLayout.edgePad).padding(.vertical, CTSpace.m)
            }

            if let error = viewModel.usernameSaveError {
                Text(error)
                    .font(CTFont.caption)
                    .foregroundStyle(Color.CT.danger)
                    .padding(.horizontal, CTLayout.edgePad + CTLayout.inlinePad)
                    .padding(.top, CTSpace.xs)
            } else if originalUsername.isEmpty {
                CTSectionFooter("username_hint_restored")
            }
            CTSectionFooter("changes_encrypted_footer")
        }
    }

    /// Wide enough for "Отображаемое имя" on one line.
    private static let fieldLabelWidth: CGFloat = 150

    // MARK: - Privacy, session, danger zone

    private var privacySection: some View {
        VStack(spacing: 0) {
            CTSettingsSectionHeader(title: NSLocalizedString("privacy", comment: ""))
            CTSectionGroup {
                actionRow("export_my_data") { showExportAlert = true }
            }
        }
    }

    private var sessionSection: some View {
        VStack(spacing: 0) {
            CTSettingsSectionHeader(title: NSLocalizedString("session_section", comment: ""))
            CTSectionGroup {
                actionRow("sign_out", isDestructive: true) { showSignOutConfirm = true }
            }
        }
    }

    private var dangerSection: some View {
        VStack(spacing: 0) {
            CTSettingsSectionHeader(title: NSLocalizedString("danger_zone", comment: ""), color: Color.CT.danger)
            CTSectionGroup {
                actionRow("delete_account_row", isDestructive: true) { showDeleteConfirm = true }
            }
        }
    }

    private func actionRow(_ key: String, isDestructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            DesktopSettingsRow(
                label: NSLocalizedString(key, comment: ""),
                labelColor: isDestructive ? Color.CT.danger : Color.CT.text
            ) {
                DesktopRowChevron(color: isDestructive ? Color.CT.danger : Color.CT.textDim)
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Actions

    private func pickAvatar() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = NSLocalizedString("save", comment: "")
        guard panel.runModal() == .OK, let url = panel.url,
              let image = NSImage(contentsOf: url) else { return }
        viewModel.saveAvatar(image, authViewModel: authViewModel)
    }

    /// The shared path: the avatar goes, the profile version moves, and contacts are sent
    /// "removed". Until 2026-10-02 this cleared the picture here only — no version, no rebroadcast —
    /// so every contact kept showing it.
    private func removeAvatar() {
        viewModel.removeAvatar()
    }

    private func saveUsernameIfNeeded() async {
        await viewModel.saveUsername(viewModel.username, authViewModel: authViewModel)
    }
}

#Preview {
    DesktopAccountSettingsView()
        .environment(AuthViewModel(context: PersistenceController.shared.container.viewContext))
        .environment(\.managedObjectContext, PersistenceController.shared.container.viewContext)
        .frame(width: 500, height: 600)
}
