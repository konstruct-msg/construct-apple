//
//  DesktopSecurityView.swift
//  Construct Desktop
//

import SwiftUI

struct DesktopSecurityView: View {
    @Environment(SecurityViewModel.self) private var securityViewModel
    @Environment(AccountRecoveryViewModel.self) private var recoveryVM

    @State private var showingRecoverySetup = false

    var body: some View {
        @Bindable var securityViewModel = securityViewModel
        VStack(spacing: 0) {

            // MARK: - App Lock
            CTSettingsSectionHeader(title: NSLocalizedString("security", comment: ""))

            CTSectionGroup {
                if securityViewModel.isBiometricAvailable {
                    DesktopSettingsRow(label: String(
                        format: NSLocalizedString("use_biometric", comment: ""),
                        securityViewModel.biometricDisplayName
                    )) {
                        Toggle(String(format: NSLocalizedString("use_biometric", comment: ""), securityViewModel.biometricDisplayName),
                               isOn: $securityViewModel.isBiometricEnabled)
                            .labelsHidden()
                            .tint(Color.CT.accent)
                    }

                    if securityViewModel.isBiometricEnabled {
                        ConstructRowDivider(indent: CTLayout.edgePad)

                        DesktopSettingsRow(label: NSLocalizedString("lock_delay", comment: "")) {
                            Picker("lock_delay", selection: $securityViewModel.lockDelay) {
                                ForEach(LockDelay.allCases) { delay in
                                    Text(delay.localizedTitle).tag(delay)
                                }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }

                        ConstructRowDivider(indent: CTLayout.edgePad)

                        // Acts at once and opens nothing, so no chevron.
                        Button {
                            securityViewModel.lockIfNeeded()
                        } label: {
                            DesktopSettingsRow(
                                label: NSLocalizedString("lock_now", comment: ""),
                                labelColor: Color.CT.accent
                            ) { EmptyView() }
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    DesktopSettingsRow(
                        label: NSLocalizedString("biometric_unavailable", comment: ""),
                        labelColor: Color.CT.textDim
                    ) { EmptyView() }
                }
            }

            // MARK: - Account Recovery
            CTSettingsSectionHeader(title: NSLocalizedString("account_recovery_seed", comment: ""))

            CTSectionGroup {
                Button { showingRecoverySetup = true } label: {
                    DesktopSettingsRow(label: NSLocalizedString("account_recovery_seed", comment: "")) {
                        if recoveryVM.isSetup, let fp = recoveryVM.fingerprint {
                            Text(fp)
                                .font(CTFont.mono(11))
                                .foregroundStyle(Color.CT.textDim)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else if recoveryVM.statusLoaded && !recoveryVM.isSetup {
                            Text(NSLocalizedString("recovery_not_configured", comment: ""))
                                .font(CTFont.caption)
                                .foregroundStyle(Color.CT.warning)
                        }
                        DesktopRowChevron()
                    }
                }
                .buttonStyle(.plain)
            }
            CTSectionFooter("account_recovery_seed_hint")

            Spacer()
        }
        .onAppear {
            securityViewModel.refreshBiometricAvailability()
            Task { await recoveryVM.refreshStatus() }
        }
        .sheet(isPresented: $showingRecoverySetup) {
            RecoverySetupView().sheetNavigation(closes: false)
                .environment(recoveryVM)
                .frame(minWidth: 480, minHeight: 520)
                .onDisappear {
                    Task { await recoveryVM.refreshStatus() }
                }
        }
    }
}