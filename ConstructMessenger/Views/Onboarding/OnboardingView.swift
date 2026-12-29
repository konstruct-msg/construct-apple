//
//  OnboardingView.swift
//  Construct Messenger
//
//  Passwordless onboarding with optional username
//

import SwiftUI

struct OnboardingView: View {
    @Environment(AccountRecoveryViewModel.self) private var recoveryVM
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #endif

    @State private var username: String = ""
    @State private var usernameAnswer: UsernameDraft.Answer?
    @State private var showingRegistration = false
    @State private var showingExistingIdentity = false
    @State private var showingNetworkSettings = false
    @State private var showingVeilBootstrap = false
    @State private var showingLegal = false

    private var draft: UsernameDraft { UsernameDraft(username) }

    var body: some View {
        let name = draft.name
        return NavigationStack {
            VStack(spacing: 0) {
                Spacer()

                // Branding
                VStack(spacing: 60) {
                    CTLogoView(size: 100, color: Color.CT.text)

                    Text("construct_title")
                        .font(CTFont.ui(26, weight: .bold))
                        .foregroundColor(Color.CT.text)
                        .tracking(8)

                    Text(LocalizedStringKey("onboarding_tagline"))
                        .font(CTFont.secondary)
                        .foregroundColor(Color.CT.textDim)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 42)

                Spacer()

                // Username input + status
                VStack(alignment: .leading, spacing: 6) {
                    CTTextField(
                        placeholder: NSLocalizedString("onboarding_username_placeholder", comment: ""),
                        text: $username,
                        alignment: .center
                    )
                    .accessibilityIdentifier(A11y.Onboarding.username)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    // By the name, not by `onChange`, and the field is never rewritten under the
                    // person typing: a change SwiftUI skipped left "Checking…" for good (todo/476).
                    .task(id: name) { await askWhetherFree(name) }

                    usernameStanding
                }
                .frame(maxWidth: 360)
                .padding(.horizontal, 24)
                .padding(.bottom, 16)

                // Actions — Create is the only primary path.
                // Restore / link live behind a single secondary entry so they share equal weight
                // and never read as a preselected pair under Create.
                VStack(spacing: 8) {
                    CTButton(
                        label: NSLocalizedString("onboarding_create_identity", comment: ""),
                        isEnabled: draft.standing(usernameAnswer).allowsAccount
                    ) {
                        showingRegistration = true
                    }
                    .frame(maxWidth: 360)
                    .accessibilityIdentifier(A11y.Onboarding.createIdentity)

                    // Opens the short text in the app, not the site: it has to be readable by
                    // someone who cannot reach the network yet.
                    Button { showingLegal = true } label: {
                        Text(NSLocalizedString("onboarding_legal", comment: ""))
                            .font(CTFont.caption)
                            .foregroundColor(Color.CT.textDim)
                            .underline()
                            .multilineTextAlignment(.center)
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: 360)
                    .padding(.bottom, 12)
                    .accessibilityIdentifier(A11y.Onboarding.legal)

                    Button { showingExistingIdentity = true } label: {
                        Text(NSLocalizedString("onboarding_already_have", comment: ""))
                            .font(CTFont.body)
                            .foregroundColor(Color.CT.textDim)
                            .multilineTextAlignment(.center)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(A11y.Onboarding.existingIdentity)
                    .accessibilityHint(NSLocalizedString("onboarding_existing_intro", comment: ""))

                    // Last-resort door for a device that cannot reach the server at all:
                    // redeem an access code from someone already connected. Plain secondary
                    // text on purpose — nobody who can reach clearnet needs to find it.
                    Button { showingVeilBootstrap = true } label: {
                        Text(NSLocalizedString("onboarding_cant_connect", comment: ""))
                            .font(CTFont.secondary)
                            .foregroundColor(Color.CT.textDim)
                            .multilineTextAlignment(.center)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 10)
                    .accessibilityIdentifier(A11y.Onboarding.cantConnect)

                    // Pre-login diagnostics escape hatch (DEBUG/internal only): lets onboarding /
                    // recovery failures be diagnosed without an account. Absent in Release —
                    // production collects no logs, so there is nothing to share and no debug surface.
                    #if DEBUG || INTERNAL_TOOLS
                    Button { DiagnosticLogShare.present() } label: {
                        Label(NSLocalizedString("diagnostics_share_logs", comment: ""),
                              systemImage: "square.and.arrow.up")
                            .font(CTFont.caption)
                            .foregroundColor(Color.CT.textDim)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 12)
                    Text(NSLocalizedString("diagnostics_log_contents", comment: ""))
                        .font(CTFont.caption)
                        .foregroundColor(Color.CT.textDim)
                        .multilineTextAlignment(.center)
                        .padding(.top, CTSpace.xs)
                    #endif
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 52)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ctBackground()
            #if os(iOS)
            // The welcome screen has no bar: nothing to title, nothing to go back to.
            .toolbar(.hidden, for: .navigationBar)
            #endif
            .navigationDestination(isPresented: $showingRegistration) {
                RegistrationFlowView(username: name.isEmpty ? nil : name)
            }
            .sheet(isPresented: $showingExistingIdentity) {
                ExistingIdentityChooserView()
                    .sheetNavigation()
                    .environment(recoveryVM)
            }
            .sheet(isPresented: $showingVeilBootstrap) {
                VeilBootstrapScanView().sheetNavigation()
            }
            .sheet(isPresented: $showingLegal) {
                LegalView().sheetNavigation()
            }
            .sheet(isPresented: $showingNetworkSettings) {
                NetworkSettingsView().sheetNavigation()
            }
        }
    }

    @ViewBuilder
    private var usernameStanding: some View {
        switch draft.standing(usernameAnswer) {
        case .empty:
            EmptyView()
        case .checking:
            standingText("username_checking", Color.CT.textDim)
        case .free:
            standingText("username_available", Color.CT.accentDim)
        case .refused(let key):
            standingText(key, Color.CT.danger)
        }
    }

    private func standingText(_ key: String, _ color: Color) -> some View {
        Text(NSLocalizedString(key, comment: ""))
            .font(CTFont.caption)
            .foregroundColor(color)
    }

    private func askWhetherFree(_ name: String) async {
        guard !name.isEmpty, UsernameDraft(name).problem == nil else { return }
        // Until the typing pauses.
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled else { return }
        let answer: UsernameDraft.Answer
        do {
            let said = try await UserServiceClient.shared.checkUsernameAvailability(username: name)
            answer = .init(name: name, available: said.available, reason: said.reason)
        } catch {
            answer = .init(name: name, refusal: "username_check_failed")
        }
        guard !Task.isCancelled else { return }
        usernameAnswer = answer
    }
}

#if DEBUG
#Preview {
    OnboardingView()
        .environment(AccountRecoveryViewModel())
}
#endif
