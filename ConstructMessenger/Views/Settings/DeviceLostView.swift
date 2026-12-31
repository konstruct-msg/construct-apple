//
//  DeviceLostView.swift
//  Construct Messenger
//
//  "Device Lost or Stolen": which devices are gone, and the recovery phrase (`DeviceLostModel`).
//  With no other device in the list it is the phrase alone: the account was recovered, or its key
//  went with a device that is off the list already.
//

import SwiftUI

struct DeviceLostView: View {
    let onDone: () -> Void

    @Environment(AccountRecoveryViewModel.self) private var recovery
    @Environment(\.dismiss) private var dismiss
    @State private var model: DeviceLostModel
    @State private var words = ""
    @State private var showsSetup = false

    init(model: DeviceLostModel, onDone: @escaping () -> Void) {
        _model = State(initialValue: model)
        self.onDone = onDone
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: CTLayout.sectionGap) {
                note(model.others.isEmpty ? "account_key_new_note" : "device_lost_note")
                if !model.others.isEmpty { devices }
                if !recovery.statusLoaded {
                    ProgressView().frame(maxWidth: .infinity)
                } else if recovery.isSetup {
                    phrase
                } else {
                    note("device_lost_no_phrase")
                    CTButton(label: NSLocalizedString("recovery_gate_setup_action", comment: "")) { showsSetup = true }
                }
            }
            .padding(.vertical, CTLayout.edgePad)
        }
        .background(Color.CT.bg.ignoresSafeArea())
        .screenTitle(NSLocalizedString(model.others.isEmpty ? "account_key_new" : "device_lost", comment: ""))
        .interactiveDismissDisabled(model.step == .working)
        .task { await recovery.loadStatus() }
        .sheet(isPresented: $showsSetup, onDismiss: { Task { await recovery.refreshStatus() } }) {
            RecoverySetupView().sheetNavigation(closes: false)
        }
        .onChange(of: model.step) { _, step in
            guard step == .done else { return }
            words = ""
            dismiss()
            onDone()
        }
    }

    private var devices: some View {
        VStack(alignment: .leading, spacing: CTSpace.xs) {
            CTSettingsSectionHeader(title: NSLocalizedString("device_lost_which", comment: ""))
            CTSectionGroup {
                ForEach(Array(model.others.enumerated()), id: \.element.id) { index, device in
                    if index > 0 { ConstructRowDivider(indent: DevicesSettingsLayout.rowHorizontalPadding) }
                    Toggle(isOn: Binding(
                        get: { model.isGone(device) },
                        set: { model.mark(device, gone: $0) }
                    )) {
                        VStack(alignment: .leading, spacing: DevicesSettingsLayout.deviceMetaSpacing) {
                            Text(device.name)
                                .font(CTFont.body)
                                .foregroundStyle(Color.CT.text)
                            if let concern = device.concern {
                                Text(LocalizedStringKey(concern.whyItCannotStay))
                                    .font(CTFont.secondary)
                                    .foregroundStyle(Color.CT.textDim)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .toggleStyle(.switch)
                    .tint(Color.CT.accent)
                    .disabled(device.concern != nil || model.step == .working)
                    .padding(.horizontal, DevicesSettingsLayout.rowHorizontalPadding)
                    .padding(.vertical, DevicesSettingsLayout.rowVerticalPadding)
                }
            }
        }
    }

    private var phrase: some View {
        VStack(alignment: .leading, spacing: CTLayout.sectionGap) {
            if recovery.backupPending {
                note("device_lost_held_note")
            } else {
                RecoveryPhraseField(text: $words)
                    .disabled(model.step == .working)
            }
            if case .failed(let message) = model.step {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(CTFont.secondary)
                    .foregroundStyle(Color.CT.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            CTButton(
                label: NSLocalizedString(model.takesDevicesOff ? "device_lost_action" : "account_key_change", comment: ""),
                role: model.takesDevicesOff ? .destructive : .primary,
                isEnabled: model.step != .working
                    && (recovery.backupPending || !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty),
                isLoading: model.step == .working
            ) {
                Task { await submit() }
            }
        }
        .padding(.horizontal, CTLayout.edgePad)
    }

    private func submit() async {
        guard recovery.backupPending else { return await model.submit(words) }
        let reason = NSLocalizedString("device_lost_auth_reason", comment: "")
        guard let held = await recovery.heldPhrase(reason: reason) else { return }
        await model.submit(held)
    }

    private func note(_ key: String) -> some View {
        Text(LocalizedStringKey(key))
            .font(CTFont.body)
            .foregroundStyle(Color.CT.textDim)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, DevicesSettingsLayout.hintHorizontalPadding)
    }
}
