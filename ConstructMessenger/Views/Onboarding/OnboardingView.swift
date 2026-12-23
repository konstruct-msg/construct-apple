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
    @State private var usernameErrorKey: String? = nil
    @State private var isCheckingUsername = false
    @State private var usernameIsAvailable: Bool? = nil
    @State private var showingRegistration = false
    @State private var showingExistingIdentity = false
    @State private var showingNetworkSettings = false
    @State private var showingVeilBootstrap = false
    @State private var showingLegal = false
    @State private var availabilityTask: Task<Void, Never>? = nil
    
    var body: some View {
        NavigationStack {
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
                    .onChange(of: username) { _, newValue in
                        let lowered = newValue.lowercased()
                        if newValue != lowered {
                            username = lowered
                            return
                        }
                        validateUsername()
                        scheduleUsernameAvailabilityCheck()
                    }

                    if let errorKey = usernameErrorKey {
                        Text(NSLocalizedString(errorKey, comment: ""))
                            .font(CTFont.caption)
                            .foregroundColor(Color.CT.danger)
                    } else if isCheckingUsername {
                        Text(NSLocalizedString("username_checking", comment: ""))
                            .font(CTFont.caption)
                            .foregroundColor(Color.CT.textDim)
                    } else if let available = usernameIsAvailable {
                        Text(NSLocalizedString(
                            available ? "username_available" : "username_unavailable",
                            comment: ""
                        ))
                            .font(CTFont.caption)
                            .foregroundColor(available ? Color.CT.accentDim : Color.CT.danger)
                    }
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
                        isEnabled: canProceed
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
                RegistrationFlowView(username: username.isEmpty ? nil : username)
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

    private var canProceed: Bool {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return usernameErrorKey == nil
        }
        return usernameErrorKey == nil && usernameIsAvailable == true
    }

    private func validateUsername() {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            usernameErrorKey = nil
            usernameIsAvailable = nil
            return
        }

        if trimmed.count < 3 {
            usernameErrorKey = "username_too_short"
            usernameIsAvailable = nil
            return
        }

        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_"))
        if trimmed.rangeOfCharacter(from: allowed.inverted) != nil {
            usernameErrorKey = "username_invalid_chars"
            usernameIsAvailable = nil
        } else {
            usernameErrorKey = nil
        }
    }

    private func scheduleUsernameAvailabilityCheck() {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, usernameErrorKey == nil else {
            availabilityTask?.cancel()
            isCheckingUsername = false
            usernameIsAvailable = nil
            return
        }

        isCheckingUsername = true
        usernameIsAvailable = nil
        availabilityTask?.cancel()

        let requestedUsername = trimmed
        availabilityTask = Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            if Task.isCancelled {
                return
            }
            do {
                let result = try await UserServiceClient.shared.checkUsernameAvailability(username: requestedUsername)
                await MainActor.run {
                    if username.trimmingCharacters(in: .whitespacesAndNewlines) != requestedUsername {
                        return
                    }
                    isCheckingUsername = false
                    usernameIsAvailable = result.available
                    if !result.available, let reason = result.reason {
                        usernameErrorKey = reason
                    }
                }
            } catch {
                await MainActor.run {
                    if username.trimmingCharacters(in: .whitespacesAndNewlines) != requestedUsername {
                        return
                    }
                    isCheckingUsername = false
                    usernameIsAvailable = nil
                    usernameErrorKey = "username_check_failed"
                }
            }
        }
    }
}

#if DEBUG
#Preview {
    OnboardingView()
        .environment(AccountRecoveryViewModel())
}
#endif
