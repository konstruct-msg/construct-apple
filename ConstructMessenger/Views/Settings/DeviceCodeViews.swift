//
//  DeviceCodeViews.swift
//  Construct Messenger
//
//  The two screens of a check by code (TODO 465): one device shows its code, the other reads it.
//

import SwiftUI

/// This device's code, for another device of the account to scan.
struct DeviceCodeShowView: View {
    @State private var image: PlatformImage?
    @State private var failed = false

    var body: some View {
        ScrollView {
            VStack(spacing: CTLayout.sectionGap) {
                Text(LocalizedStringKey(failed ? "history_sync_local_keys_unavailable" : "device_check_show_body"))
                    .font(CTFont.body)
                    .foregroundStyle(Color.CT.textDim)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if let image {
                    Image(platformImage: image)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: DeviceLinkQRLayout.qrSize, height: DeviceLinkQRLayout.qrSize)
                        .padding(DeviceLinkQRLayout.qrPadding)
                        .background(Color.CT.qrPaper)
                        .clipShape(CTShape.card())
                        .overlay(CTShape.card().stroke(Color.CT.noise, lineWidth: DeviceLinkQRLayout.qrBorderWidth))
                        .accessibilityLabel(Text(LocalizedStringKey("device_check_show")))
                }
            }
            .frame(maxWidth: .infinity)
            .padding(CTLayout.edgePad)
        }
        .background(Color.CT.bg.ignoresSafeArea())
        .screenTitle(NSLocalizedString("device_check_show", comment: ""))
        .task {
            do {
                image = QRCodeGenerator.generate(from: try CryptoManager.shared.deviceCheckQR())
            } catch {
                Log.error("device_check no code to show: \(error)", category: "DeviceLink")
                failed = true
            }
        }
    }
}

/// Reads another device's code. `onKnown` is called once this device keeps its keys; every other
/// answer stays on the screen with what to do about it.
struct DeviceCodeScanView: View {
    let onKnown: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var check: DeviceCodeCheck

    init(userId: String, onKnown: @escaping () -> Void) {
        self.onKnown = onKnown
        _check = State(initialValue: DeviceCodeCheck(userId: userId))
    }

    var body: some View {
        content
            .onChange(of: check.state) { _, state in
                guard state == .known else { return }
                dismiss()
                onKnown()
            }
            #if os(macOS)
            .screenTitle(NSLocalizedString("device_check_scan", comment: ""))
            .sheetNavigation()
            #endif
    }

    @ViewBuilder
    private var content: some View {
        switch check.state {
        case .reading:
            QRScannerView(acceptsImages: Self.readsPictures, imageHint: "device_check_mac_hint") { text in
                Task { await check.read(text) }
            }
        case .checking, .known:
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.CT.bg.ignoresSafeArea())
        case .refused(let reason):
            refusal(reason)
        }
    }

    private func refusal(_ reason: String) -> some View {
        VStack(spacing: CTLayout.sectionGap) {
            Spacer()
            Image(systemName: "exclamationmark.circle.fill")
                .font(CTIcon.font(CTIcon.hero))
                .foregroundStyle(Color.CT.warning)
                .accessibilityHidden(true)
            Text(reason)
                .font(CTFont.body)
                .foregroundStyle(Color.CT.text)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            CTButton(label: NSLocalizedString("device_check_scan_again", comment: "")) { check.readAgain() }
            CTButton(label: NSLocalizedString("cancel", comment: ""), role: .secondary) { dismiss() }
        }
        .padding(CTLayout.edgePad)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.CT.bg.ignoresSafeArea())
    }

    /// The camera sees the other device; a picture only says somebody sent it. A Mac has no other way.
    #if os(macOS)
    private static let readsPictures = true
    #else
    private static let readsPictures = false
    #endif
}
