//
//  DeviceLinkShowQRView.swift
//  Construct Messenger
//
//  New-device flow (iOS): this device SHOWS a "link-to-me" QR that an already
//  signed-in device scans and approves. The mirror of DeviceLinkScanView.
//
//  Used for account transfer old → new: the new phone/iPad shows this code,
//  the old device (Settings → Devices → scan) approves it.
//
//  Backend is shared with DesktopLinkRequestView — DeviceLinkViewModel
//  .generateJoinRequestQR() submits the request and polls for approval.
//

import SwiftUI

#if os(iOS)
struct DeviceLinkShowQRView: View {

    @Environment(\.dismiss) private var dismiss
    @Environment(AuthViewModel.self) private var authViewModel

    @State private var vm = DeviceLinkViewModel()
    @State private var showError = false

    var body: some View {
        content
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.CT.bg.ignoresSafeArea())
        .screenTitle(NSLocalizedString("device_link_request_title", comment: ""))
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                CloseButton { vm.cancelPolling(); dismiss() }
            }
        }
        .task { await vm.generateJoinRequestQR(isAuthenticated: authViewModel.isAuthenticated) }
        // The join request saves keys the server does not know until the phone approves; a
        // restore in that window reads "Device not found" and replaces this screen with recovery.
        .onAppear { authViewModel.isRegistrationInProgress = true }
        .onDisappear {
            vm.cancelPolling()
            authViewModel.isRegistrationInProgress = false
        }
        .alert(vm.errorMessage ?? "", isPresented: $showError) {
            Button(LocalizedStringKey("ok"), role: .cancel) { vm.errorMessage = nil }
            Button(LocalizedStringKey("device_link_refresh")) {
                vm.errorMessage = nil
                Task { await vm.generateJoinRequestQR(isAuthenticated: authViewModel.isAuthenticated) }
            }
        }
        .onChange(of: vm.errorMessage) { _, msg in showError = msg != nil }
        // Signed in, the app itself goes on to receive the history (`AppRoot`), and this goes.
        .onChange(of: vm.linkOutcome) { _, outcome in
            guard let outcome else { return }
            Task {
                await authViewModel.completeDeviceLink(outcome)
                dismiss()
            }
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if let qrURL = vm.joinRequestQRContent {
            qrPanel(url: qrURL)
        } else {
            ProgressView()
                .tint(Color.CT.textDim)
                .scaleEffect(1.4)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func qrPanel(url: String) -> some View {
        ScrollView {
            VStack(spacing: CTLayout.sectionGap) {
                HStack(spacing: 6) {
                    Text(">")
                        .font(CTFont.badge)
                        .foregroundColor(Color.CT.accent)
                    Text(NSLocalizedString("device_link_section", comment: "").uppercased())
                        .font(CTFont.badge)
                        .foregroundColor(Color.CT.accent)
                        .tracking(2)
                    Spacer()
                }
                .padding(.horizontal, CTLayout.edgePad)
                .padding(.top, CTLayout.sectionGap)

                Text(NSLocalizedString("device_link_request_instruction", comment: ""))
                    .font(CTFont.body)
                    .foregroundColor(Color.CT.textDim)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, CTLayout.sectionGap)

                if let image = QRCodeGenerator.generate(from: url) {
                    qrImageView(image)
                }

                HStack(spacing: 8) {
                    if vm.isWaitingForApproval {
                        ProgressView()
                            .tint(Color.CT.textDim)
                            .scaleEffect(0.8)
                    }
                    Text(LocalizedStringKey(
                        vm.isWaitingForApproval
                            ? "device_link_waiting_approval"
                            : "device_link_request_steps"
                    ))
                    .font(CTFont.caption)
                    .foregroundColor(Color.CT.textDim)
                    .multilineTextAlignment(.center)
                }
                .padding(.horizontal, CTLayout.sectionGap)
                .padding(.bottom, CTLayout.sectionGap)
            }
        }
    }

    @ViewBuilder
    private func qrImageView(_ image: PlatformImage) -> some View {
        Image(uiImage: image)
            .interpolation(.none)
            .resizable()
            .scaledToFit()
            .frame(width: 240, height: 240)
            .padding(16)
            .background(Color.CT.qrPaper)
            .clipShape(CTShape.card())
            .overlay(CTShape.card().stroke(Color.CT.noise, lineWidth: 1))
    }
}
#endif
