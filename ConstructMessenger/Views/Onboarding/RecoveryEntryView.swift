//
//  RecoveryEntryView.swift
//  ConstructMessenger
//
//  Used from Onboarding when user taps "Restore from recovery key".
//  Lets user enter their 12-word BIP39 phrase and recover their account
//  on a new device.
//

import SwiftUI

struct RecoveryEntryView: View {
    @Environment(AccountRecoveryViewModel.self) private var vm
    @Environment(AuthViewModel.self) private var authViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                switch vm.recoverStep {
                case .idle, .enterPhrase:
                    entryView
                case .recovering:
                    recoveringView
                case .done:
                    doneView
                        .onAppear {
                            // Not `.task`: finishing the session replaces this view, and the work
                            // must outlive it. Not on the Done button: until this runs, peers
                            // cannot open a session with this device.
                            Task { await authViewModel.completeAccountRecovery() }
                        }
                case .failed(let msg):
                    failedView(message: msg)
                }
            }
            .navigationTitle(NSLocalizedString("onboarding_restore", comment: ""))
            #if os(iOS)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if case .recovering = vm.recoverStep { EmptyView() }
                    else if case .done = vm.recoverStep { EmptyView() }
                    else {
                        Button(NSLocalizedString("cancel", comment: "")) {
                            vm.resetRecover()
                            dismiss()
                        }
                    }
                }
            }
            .onAppear { vm.startRecover() }
        }
        .softTopScrollEdge()
    }

    // MARK: - Entry

    @FocusState private var focusedField: Int?

    private var entryView: some View {
        @Bindable var vm = vm
        return ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(NSLocalizedString("recovery_entry_instructions", comment: ""))
                    .font(CTFont.ui(15))
                    .foregroundColor(.secondary)
                    .padding(.horizontal)

                // Identifier
                VStack(alignment: .leading, spacing: 6) {
                    Text(NSLocalizedString("recovery_identifier_label", comment: ""))
                        .font(CTFont.secondary)
                        .foregroundColor(.secondary)
                    TextField(NSLocalizedString("recovery_identifier_placeholder", comment: ""),
                              text: $vm.recoverIdentifier)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .ctInputChrome(.standard)
                }
                .padding(.horizontal)

                // 12-word grid
                Text(NSLocalizedString("recovery_enter_phrase", comment: ""))
                    .font(CTFont.secondary)
                    .foregroundColor(.secondary)
                    .padding(.horizontal)

                LazyVGrid(
                    columns: [GridItem(.flexible()), GridItem(.flexible())],
                    spacing: 8
                ) {
                    forEachIndexed(vm.enteredWords) { i, _ in
                        wordField(index: i)
                    }
                }
                .padding(.horizontal)

                if !vm.enteredMnemonic.isEmpty && !vm.enteredMnemonicValid {
                    Text(NSLocalizedString("recovery_invalid_phrase", comment: ""))
                        .font(CTFont.secondary)
                        .foregroundColor(Color.CT.danger)
                        .padding(.horizontal)
                }

                Button {
                    Task { await vm.submitRecover() }
                } label: {
                    Text(NSLocalizedString("recovery_restore_account", comment: ""))
                        .font(CTFont.body)
                        .foregroundColor(Color.CT.text)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color.CT.bgMsg)
                        .overlay(Rectangle().stroke(Color.CT.accent, lineWidth: 1))
                }
                .disabled(!vm.enteredMnemonicValid || vm.recoverIdentifier.isEmpty)
                .padding(.horizontal)
                .padding(.bottom)
            }
            .padding(.top)
        }
    }

    private func wordField(index: Int) -> some View {
        @Bindable var vm = vm
        return HStack(spacing: 4) {
            Text("\(index + 1).")
                .font(CTFont.mono(12))
                .foregroundColor(.secondary)
                .frame(width: 20, alignment: .trailing)
            TextField("", text: $vm.enteredWords[index])
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .submitLabel(index < 11 ? .next : .done)
                #endif
                .font(.system(.body, design: .monospaced))
                .focused($focusedField, equals: index)
                .onSubmit {
                    if index < 11 { focusedField = index + 1 }
                    else { focusedField = nil }
                }
        }
        .ctInputChrome(.compact)
    }

    // Safe indexed iteration snapshot for @Observable / @State arrays.
    @ViewBuilder
    private func forEachIndexed<T, Content: View>(
        _ items: [T],
        @ViewBuilder content: @escaping (Int, T) -> Content
    ) -> some View {
        let snapshot = items
        ForEach(Array(snapshot.enumerated()), id: \.offset) { pair in
            content(pair.offset, pair.element)
        }
    }

    // MARK: - Recovering

    private var recoveringView: some View {
        VStack(spacing: 16) {
            Spacer()
            ProgressView()
                .scaleEffect(1.4)
            Text(NSLocalizedString("recovery_in_progress", comment: ""))
                .foregroundColor(.secondary)
            Spacer()
        }
    }

    // MARK: - Done

    private var doneView: some View {
        VStack(spacing: 24) {
            Spacer()
            Image(systemName: "checkmark.circle.fill")
                .font(CTFont.ui(48))
                .foregroundColor(Color.CT.accent)
                .lineLimit(1).fixedSize()
            Text(NSLocalizedString("recovery_restored_title", comment: ""))
                .font(CTFont.title)
                .foregroundColor(Color.CT.text)
            Text(NSLocalizedString("recovery_restored_body", comment: ""))
                .font(CTFont.body)
                .foregroundColor(Color.CT.textDim)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            Spacer()
            Button {
                vm.resetRecover()
                dismiss()
            } label: {
                Text(NSLocalizedString("done", comment: ""))
                    .font(CTFont.body)
                    .foregroundColor(Color.CT.text)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.CT.bgMsg)
                    .clipShape(CTShape.card())
                    .overlay(CTShape.card().stroke(Color.CT.accent, lineWidth: 1))
            }
            .padding(.horizontal)
            .padding(.bottom)
        }
    }

    private func failedView(message: String) -> some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "exclamationmark.triangle.fill")
                .font(CTFont.ui(48))
                .foregroundColor(Color.CT.warning)
                .lineLimit(1).fixedSize()
            Text(NSLocalizedString("recovery_error_title", comment: ""))
                .font(CTFont.ui(16, weight: .bold))
                .foregroundColor(Color.CT.text)
            Text(message)
                .font(CTFont.body)
                .foregroundColor(Color.CT.textDim)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            Spacer()
            Button {
                vm.recoverStep = .enterPhrase
            } label: {
                Text(NSLocalizedString("try_again", comment: ""))
                    .font(CTFont.body)
                    .foregroundColor(Color.CT.text)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.CT.bgMsg)
                    .clipShape(CTShape.card())
                    .overlay(CTShape.card().stroke(Color.CT.accent, lineWidth: 1))
            }
            .padding(.horizontal)
            .padding(.bottom)

            // Escape hatch (DEBUG/internal only): recovery is the one flow that fails before
            // login, so the Settings → Diagnostics log export is unreachable. Surface it here so a
            // failed recovery can be diagnosed. Not shown in Release — production keeps no logs.
            #if DEBUG || INTERNAL_TOOLS
            Button {
                DiagnosticLogShare.present()
            } label: {
                Label(NSLocalizedString("diagnostics_share_logs", comment: ""),
                      systemImage: "square.and.arrow.up")
                    .font(CTFont.secondary)
                    .foregroundColor(Color.CT.textDim)
            }
            Text(NSLocalizedString("diagnostics_log_contents", comment: ""))
                .font(CTFont.caption)
                .foregroundColor(Color.CT.textDim)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
                .padding(.bottom)
            #endif
        }
    }
}
