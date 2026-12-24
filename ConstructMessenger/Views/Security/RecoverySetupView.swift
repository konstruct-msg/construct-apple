//
//  RecoverySetupView.swift
//  ConstructMessenger
//
//  Two flows on one screen (`AccountRecoveryViewModel.SetupMode`):
//  - create: show 12 new words → pick 3 of them → set the key on the server. Runs where the key
//    could not be made silently (no passcode on the device).
//    In both flows the words may go into a file instead: it is read back in place of the quiz.
//  - backupHeld: the key was made silently at registration; unlock the phrase → show it → pick 3
//    → the phrase leaves the device. Nothing is sent.
//  - alreadySet: the account has its key and this device has no phrase to show. The screen says
//    so; it does not offer a new phrase the server would refuse.
//  - confirm: the account has its key and this device does not know its address: enter the
//    phrase once.
//  - unavailable: the status did not load, so whether there is a key is unknown: try again.
//

import SwiftUI
import UniformTypeIdentifiers

struct RecoverySetupView: View {
    @Environment(AccountRecoveryViewModel.self) private var vm
    @Environment(AuthViewModel.self) private var authVM
    @Environment(\.dismiss) private var dismiss
    @State private var askingAboutFile = false
    @State private var exportingFile = false

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch vm.setupStep {
                case .idle:
                    if !vm.statusLoaded {
                        ProgressView()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        switch vm.setupMode {
                        case .create, .backupHeld: introView
                        case .alreadySet: alreadySetView
                        case .confirm: confirmView
                        case .unavailable: unavailableView
                        }
                    }
                case .displayWords:
                    wordDisplayView
                case .quiz:
                    quizView
                case .fileSaved:
                    fileSavedView
                case .uploading:
                    uploadingView
                case .done(let fingerprint):
                    doneView(fingerprint: fingerprint)
                case .failed(let msg):
                    failedView(message: msg)
                }
            }
        }
        .background(Color.CT.bg)
        .screenTitle(NSLocalizedString("recovery_gate_nav_title", comment: ""))
        // Its own cancel, not `sheetNavigation`'s close: cancelling resets the setup, and there
        // is none while the key uploads or once it is done.
        .toolbar {
            if showsCancelButton {
                ToolbarItem(placement: .cancellationAction) {
                    Button(NSLocalizedString("cancel", comment: "")) {
                        vm.resetSetup()
                        vm.resetConfirm()
                        dismiss()
                    }
                    .barItem()
                }
            }
        }
        // The mode reads the server's answer, so it waits for it.
        .task {
            await vm.loadStatus()
            if case .idle = vm.setupStep { vm.prepareSetup() }
        }
        .onChange(of: vm.confirmStep) { _, step in
            guard step == .done else { return }
            vm.resetConfirm()
            Task { await vm.refreshStatus() }
            dismiss()
        }
    }

    private var showsCancelButton: Bool {
        switch vm.setupStep {
        case .done, .uploading: return false
        default: return true
        }
    }

    // MARK: - Intro

    private var introView: some View {
        VStack(spacing: 24) {
            Spacer()
            Image(systemName: "key.fill")
                .font(CTIcon.font(CTIcon.hero, weight: .regular))
                .foregroundStyle(Color.CT.accent)
                .accessibilityHidden(true)
            Text(NSLocalizedString(
                vm.setupMode == .backupHeld ? "recovery_backup_intro_title" : "recovery_intro_title",
                comment: ""
            ))
                .font(CTFont.title)
                .foregroundColor(Color.CT.text)
                .multilineTextAlignment(.center)
            Text(NSLocalizedString(
                vm.setupMode == .backupHeld ? "recovery_backup_intro_body" : "recovery_intro_body",
                comment: ""
            ))
                .font(CTFont.body)
                .foregroundColor(Color.CT.textDim)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            Spacer()
            Button {
                switch vm.setupMode {
                case .create: vm.startSetup()
                case .backupHeld: Task { await vm.startBackup() }
                case .alreadySet, .confirm, .unavailable: break   // their own views stand in
                }
            } label: {
                Text(NSLocalizedString(
                    vm.setupMode == .backupHeld ? "recovery_backup_show" : "recovery_generate",
                    comment: ""
                ))
                    .font(CTFont.body)
                    .foregroundColor(Color.CT.text)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.CT.bgMsg)
                    .overlay(CTShape.card().stroke(Color.CT.accent, lineWidth: 1))
            }
            .padding(.horizontal)
            .padding(.bottom)
        }
    }

    // MARK: - Already set

    private var alreadySetView: some View {
        VStack(spacing: 24) {
            Spacer()
            Image(systemName: vm.phraseLost ? "exclamationmark.triangle.fill" : "checkmark.shield.fill")
                .font(CTIcon.font(CTIcon.hero, weight: .regular))
                .foregroundStyle(vm.phraseLost ? Color.CT.danger : Color.CT.accent)
                .accessibilityHidden(true)
            Text(NSLocalizedString(
                vm.phraseLost ? "recovery_reminder_lost_title" : "recovery_set_title",
                comment: ""
            ))
                .font(CTFont.title)
                .foregroundColor(Color.CT.text)
                .multilineTextAlignment(.center)
            Text(NSLocalizedString(
                vm.phraseLost ? "recovery_reminder_lost_body" : "recovery_set_body",
                comment: ""
            ))
                .font(CTFont.body)
                .foregroundColor(Color.CT.textDim)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            if let fingerprint = vm.fingerprint, !fingerprint.isEmpty {
                fingerprintBlock(fingerprint)
            }
            Spacer()
            Button {
                vm.resetSetup()
                dismiss()
            } label: {
                Text(NSLocalizedString("done", comment: ""))
                    .font(CTFont.body)
                    .foregroundColor(Color.CT.text)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.CT.bgMsg)
                    .overlay(CTShape.card().stroke(Color.CT.accent, lineWidth: 1))
            }
            .padding(.horizontal)
            .padding(.bottom)
        }
    }

    // MARK: - Confirm

    private var confirmView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: CTLayout.sectionGap) {
                Image(systemName: "key.fill")
                    .font(CTFont.title)
                    .foregroundStyle(Color.CT.accent)
                    .accessibilityHidden(true)
                Text(NSLocalizedString("recovery_set_title", comment: ""))
                    .font(CTFont.title)
                    .foregroundColor(Color.CT.text)
                RecoveryPhraseConfirmForm()
            }
            .padding(CTLayout.edgePad)
        }
    }

    // MARK: - Unavailable

    private var unavailableView: some View {
        VStack(spacing: 24) {
            Spacer()
            Image(systemName: "wifi.exclamationmark")
                .font(CTIcon.font(CTIcon.hero, weight: .regular))
                .foregroundStyle(Color.CT.warning)
                .accessibilityHidden(true)
            Text(NSLocalizedString("recovery_status_unavailable_title", comment: ""))
                .font(CTFont.title)
                .foregroundColor(Color.CT.text)
                .multilineTextAlignment(.center)
            Text(NSLocalizedString("recovery_status_unavailable_body", comment: ""))
                .font(CTFont.body)
                .foregroundColor(Color.CT.textDim)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            Spacer()
            CTButton(label: NSLocalizedString("try_again", comment: "")) {
                Task {
                    await vm.refreshStatus()
                    vm.prepareSetup()
                }
            }
            .padding(.horizontal)
            .padding(.bottom)
        }
    }

    private func fingerprintBlock(_ fingerprint: String) -> some View {
        VStack(spacing: 4) {
            Text(NSLocalizedString("recovery_fingerprint", comment: ""))
                .font(CTFont.caption)
                .foregroundColor(Color.CT.textDim)
            Text(fingerprint)
                .font(CTFont.mono(12))
                .foregroundColor(Color.CT.text)
                .padding(8)
                .background(Color.CT.bgMsg)
                .overlay(CTShape.card().stroke(Color.CT.noise, lineWidth: 1))
        }
    }

    // MARK: - Word Display (12 words grid)

    private var phraseFile: RecoveryPhraseFile {
        RecoveryPhraseFile(
            words: vm.mnemonic,
            username: authVM.currentUsername,
            accountId: authVM.currentUserId ?? ""
        )
    }

    private var wordDisplayView: some View {
        ScrollView {
            wordDisplayContent
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: CTLayout.chromeGap) {
                CTButton(label: NSLocalizedString("recovery_wrote_it_down", comment: "")) {
                    vm.proceedToQuiz()
                }
                CTButton(
                    label: NSLocalizedString("recovery_file_save", comment: ""),
                    systemImage: "square.and.arrow.down",
                    role: .secondary
                ) {
                    askingAboutFile = true
                }
            }
            .padding()
            .background(Color.CT.bg)
        }
        .alert(NSLocalizedString("recovery_file_ask_title", comment: ""), isPresented: $askingAboutFile) {
            Button(NSLocalizedString("recovery_file_ask_action", comment: "")) { exportingFile = true }
            Button(NSLocalizedString("cancel", comment: ""), role: .cancel) {}
        } message: {
            Text(NSLocalizedString("recovery_file_ask_body", comment: ""))
        }
        .fileExporter(
            isPresented: $exportingFile,
            document: phraseFile,
            contentType: .plainText,
            defaultFilename: RecoveryPhraseFile.name
        ) { result in
            guard case .success(let url) = result else { return }
            vm.fileExported(phraseFile, to: url)
        }
    }

    private var wordDisplayContent: some View {
        VStack(spacing: 16) {
            Text(NSLocalizedString("recovery_write_down", comment: ""))
                .font(CTFont.headline)
                .foregroundColor(Color.CT.text)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                forEachIndexed(vm.mnemonic) { i, word in
                    wordCell(index: i, word: word)
                }
            }
            .padding(.horizontal)

            Text(NSLocalizedString("recovery_never_share", comment: ""))
                .font(CTFont.caption)
                .foregroundColor(Color.CT.warning)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            accountBlock

            if vm.fileUnreadable {
                Label(
                    NSLocalizedString("recovery_file_unreadable", comment: ""),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(CTFont.secondary)
                .foregroundColor(Color.CT.danger)
                .padding(.horizontal)
            }
        }
        .padding(.vertical)
    }

    /// What the words alone do not say: whose account they open. The username when there is one;
    /// it is optional, and without it only the id finds the account.
    private var accountBlock: some View {
        let username = authVM.currentUsername
        return VStack(spacing: CTSpace.xs) {
            Text(NSLocalizedString("recovery_account_needed", comment: ""))
                .font(CTFont.caption)
                .foregroundColor(Color.CT.textDim)
                .multilineTextAlignment(.center)
            Text(username.isEmpty ? (authVM.currentUserId ?? "") : username)
                .font(CTFont.mono(12))
                .foregroundColor(Color.CT.text)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .padding(8)
                .background(Color.CT.bgMsg)
                .overlay(CTShape.card().stroke(Color.CT.noise, lineWidth: 1))
        }
        .padding(.horizontal)
    }

    // MARK: - File saved

    private var fileSavedView: some View {
        VStack(spacing: CTSpace.xl) {
            Spacer()
            Image(systemName: "checkmark.circle.fill")
                .font(CTIcon.font(CTIcon.hero, weight: .regular))
                .foregroundStyle(Color.CT.accent)
                .accessibilityHidden(true)
            Text(NSLocalizedString("recovery_file_saved_title", comment: ""))
                .font(CTFont.title)
                .foregroundColor(Color.CT.text)
                .multilineTextAlignment(.center)
            Text(NSLocalizedString("recovery_file_saved_body", comment: ""))
                .font(CTFont.body)
                .foregroundColor(Color.CT.textDim)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            Spacer()
            VStack(spacing: CTLayout.chromeGap) {
                CTButton(label: NSLocalizedString("recovery_file_elsewhere", comment: "")) {
                    Task { await vm.confirmFileCopy(userId: authVM.currentUserId ?? "") }
                }
                CTButton(label: NSLocalizedString("recovery_file_again", comment: ""), role: .secondary) {
                    vm.showWordsAgain()
                }
            }
            .padding()
        }
    }

    private func wordCell(index: Int, word: String) -> some View {
        HStack(spacing: 4) {
            Text("\(index + 1).")
                .font(CTFont.caption)
                .foregroundColor(Color.CT.textDim)
                .frame(width: 22, alignment: .trailing)
            Text(word)
                .font(CTFont.body)
                .minimumScaleFactor(0.7)
                .foregroundColor(Color.CT.text)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(Color.CT.bgMsg)
        .overlay(CTShape.card().stroke(Color.CT.noise, lineWidth: 1))
    }

    // Safe indexed iteration over potentially mutating @Observable arrays.
    // Always snapshot first to prevent "Index out of range" during SwiftUI/Observation updates.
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

    // MARK: - Quiz

    private var quizView: some View {
        ScrollView {
            VStack(spacing: 24) {
                Text(NSLocalizedString("recovery_quiz_title", comment: ""))
                    .font(CTFont.headline)
                    .foregroundColor(Color.CT.text)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)

                let quizIdxs = vm.quizIndices
                ForEach(quizIdxs, id: \.self) { idx in
                    quizWordField(index: idx)
                }

                Spacer(minLength: 20)

                Button {
                    Task { await vm.submitSetup(userId: authVM.currentUserId ?? "") }
                } label: {
                    Text(NSLocalizedString("recovery_confirm", comment: ""))
                        .font(CTFont.body)
                        .foregroundColor(vm.quizPassed ? Color.CT.text : Color.CT.textDim)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color.CT.bgMsg)
                        .overlay(CTShape.card().stroke(vm.quizPassed ? Color.CT.accent : Color.CT.noise, lineWidth: 1))
                }
                .disabled(!vm.quizPassed)
                .padding(.horizontal)
                .padding(.bottom)
            }
            .padding(.top)
        }
    }

    private func quizWordField(index idx: Int) -> some View {
        QuizWordField(vm: vm, index: idx)
    }

    // MARK: - Uploading

    private var uploadingView: some View {
        VStack(spacing: 16) {
            Spacer()
            ProgressView()
                .scaleEffect(1.4)
            Text(NSLocalizedString("recovery_uploading", comment: ""))
                .foregroundColor(.secondary)
            Spacer()
        }
    }

    // MARK: - Done

    private func doneView(fingerprint: String) -> some View {
        VStack(spacing: 24) {
            Spacer()
            Image(systemName: "checkmark.circle.fill")
                .font(CTIcon.font(CTIcon.hero, weight: .regular))
                .foregroundStyle(Color.CT.accent)
                .accessibilityHidden(true)
            Text(NSLocalizedString("recovery_done_title", comment: ""))
                .font(CTFont.title)
                .foregroundColor(Color.CT.text)
            Text(NSLocalizedString("recovery_done_body", comment: ""))
                .font(CTFont.body)
                .foregroundColor(Color.CT.textDim)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            if !fingerprint.isEmpty {
                fingerprintBlock(fingerprint)
            }
            Spacer()
            Button {
                vm.resetSetup()
                dismiss()
            } label: {
                Text(NSLocalizedString("done", comment: ""))
                    .font(CTFont.body)
                    .foregroundColor(Color.CT.text)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.CT.bgMsg)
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
                vm.resetSetup()
            } label: {
                Text(NSLocalizedString("try_again", comment: ""))
                    .font(CTFont.body)
                    .foregroundColor(Color.CT.text)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.CT.bgMsg)
                    .overlay(CTShape.card().stroke(Color.CT.accent, lineWidth: 1))
            }
            .padding(.horizontal)
            .padding(.bottom)
        }
    }
}

// MARK: - Quiz Word Choice

/// One of the three checks: which of these is word N. A native button per option, the picked
/// one marked — choosing, not typing (`decisions/recovery-key-backup-is-deferred-not-skipped.md`).
private struct QuizWordField: View {
    @Bindable var vm: AccountRecoveryViewModel
    let index: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(String(format: NSLocalizedString("recovery_quiz_word_n", comment: ""), index + 1))
                .font(CTFont.caption)
                .foregroundColor(Color.CT.textDim)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                ForEach(vm.quizOptions[index] ?? [], id: \.self) { word in
                    let picked = vm.quizAnswers[index] == word
                    Button {
                        vm.quizAnswers[index] = word
                    } label: {
                        HStack {
                            Text(word)
                                .font(CTFont.body)
                                .foregroundColor(Color.CT.text)
                            Spacer(minLength: 0)
                            if picked {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.CT.accent)
                            }
                        }
                        .padding(10)
                        .background(Color.CT.bgMsg)
                        .overlay(CTShape.card().stroke(picked ? Color.CT.accent : Color.CT.noise, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(picked ? .isSelected : [])
                }
            }
        }
        .padding(.horizontal)
    }
}

// MARK: - Previews

@MainActor
private func makePreviewVM(step: AccountRecoveryViewModel.SetupStep) -> AccountRecoveryViewModel {
    let vm = AccountRecoveryViewModel()
    let words = ["abandon", "ability", "able", "about", "above", "absent",
                 "absorb", "abstract", "absurd", "abuse", "access", "accident"]
    vm.mnemonic = words
    vm.quizIndices = [0, 5, 11]
    vm.setupStep = step
    vm.statusLoaded = true
    return vm
}

#if DEBUG
#Preview("Intro") {
    let container = PreviewHelpers.createPreviewContainer()
    let authVM = AuthViewModel(context: container.viewContext)
    authVM.configureMockAuth()
    return RecoverySetupView()
        .environment(makePreviewVM(step: .idle))
        .environment(authVM)
}

#Preview("Already set") {
    let container = PreviewHelpers.createPreviewContainer()
    let authVM = AuthViewModel(context: container.viewContext)
    authVM.configureMockAuth()
    let vm = makePreviewVM(step: .idle)
    vm.isSetup = true
    vm.fingerprint = "A1B2:C3D4:E5F6:7890"
    return RecoverySetupView()
        .environment(vm)
        .environment(authVM)
}

#Preview("Word display") {
    let container = PreviewHelpers.createPreviewContainer()
    let authVM = AuthViewModel(context: container.viewContext)
    authVM.configureMockAuth()
    return RecoverySetupView()
        .environment(makePreviewVM(step: .displayWords))
        .environment(authVM)
}

#Preview("File saved") {
    let container = PreviewHelpers.createPreviewContainer()
    let authVM = AuthViewModel(context: container.viewContext)
    authVM.configureMockAuth()
    return RecoverySetupView()
        .environment(makePreviewVM(step: .fileSaved))
        .environment(authVM)
}

#Preview("Quiz") {
    let container = PreviewHelpers.createPreviewContainer()
    let authVM = AuthViewModel(context: container.viewContext)
    authVM.configureMockAuth()
    return RecoverySetupView()
        .environment(makePreviewVM(step: .quiz))
        .environment(authVM)
}

#Preview("Done") {
    let container = PreviewHelpers.createPreviewContainer()
    let authVM = AuthViewModel(context: container.viewContext)
    authVM.configureMockAuth()
    return RecoverySetupView()
        .environment(makePreviewVM(step: .done(fingerprint: "A1B2:C3D4:E5F6:7890")))
        .environment(authVM)
}

#Preview("Failed") {
    let container = PreviewHelpers.createPreviewContainer()
    let authVM = AuthViewModel(context: container.viewContext)
    authVM.configureMockAuth()
    return RecoverySetupView()
        .environment(makePreviewVM(step: .failed("Server unavailable. Please try again later.")))
        .environment(authVM)
}

#endif
