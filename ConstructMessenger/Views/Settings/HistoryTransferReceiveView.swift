//
//  HistoryTransferReceiveView.swift
//  Construct Messenger
//
//  New-device nearby receive. Additive import; no backup restore / restart alert.
//
//  Starts listening as soon as it appears: whether history moves is decided on the device
//  that has it (2026-09-30). This one waits, and offers only a way out — a file, or skipping.
//

import SwiftUI

struct HistoryTransferReceiveView: View {
    var userId: String
    var localDeviceId: String
    /// Called once the offer has ended — imported, skipped, or left with Back.
    var onDone: () -> Void = {}
    /// The other device chose to save a file, or never answers.
    let onImportFile: () -> Void
    /// Right after a link the person may go on without history. From Settings there is nothing to skip.
    var offersSkip = true

    @Environment(\.dismiss) private var dismiss
    @State private var coordinator = HistoryTransferCoordinator()
    @State private var channel = HistoryNearbyChannel()
    @State private var errorMessage: String?
    @State private var showsCode = false
    @State private var scansCode = false
    /// One more for each run: the first, and one after each code read.
    @State private var run = 0

    var body: some View {
        HistoryTransferLayout(
            screen: .of(phase: coordinator.phase, side: .receiving, localNetworkDenied: coordinator.localNetworkDenied),
            side: .receiving,
            progress: coordinator.progress
        ) {
            if coordinator.localNetworkDenied, isWaiting {
                HistoryLocalNetworkSettingsButton()
            }
            if coordinator.phase == .notVerified {
                CTSectionGroup {
                    ConstructButtonRow(
                        systemImage: "qrcode.viewfinder",
                        title: LocalizedStringKey("device_check_scan")
                    ) { scansCode = true }
                }
            }
            if isWaiting || coordinator.phase == .saveFileInstead {
                CTSectionGroup {
                    if isWaiting {
                        // The other device may be the one that does not know this one.
                        ConstructButtonRow(
                            systemImage: "qrcode",
                            title: LocalizedStringKey("device_check_show")
                        ) { showsCode = true }
                        ConstructRowDivider(indent: CTLayout.edgePad)
                    }
                    ConstructButtonRow(
                        systemImage: "folder",
                        title: LocalizedStringKey("history_sync_import_file"),
                        action: onImportFile
                    )
                    if offersSkip {
                        ConstructRowDivider(indent: CTLayout.edgePad)
                        ConstructButtonRow(
                            systemImage: "forward",
                            title: LocalizedStringKey("history_sync_offer_skip")
                        ) { onDone(); dismiss() }
                    }
                }
                if offersSkip {
                    Text(NSLocalizedString("history_sync_empty_explanation", comment: ""))
                        .font(CTFont.secondary)
                        .foregroundStyle(Color.CT.textDim)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .screenTitle(NSLocalizedString("history_sync_receive_title", comment: ""))
        // Its own close, not `sheetNavigation`'s: leaving also tells the caller (`onDone`).
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                CloseButton { onDone(); dismiss() }
            }
        }
        .task(id: run) { await receive() }
        .sheet(isPresented: $showsCode) { DeviceCodeShowView().sheetNavigation() }
        .sheet(isPresented: $scansCode) {
            DeviceCodeScanView(userId: userId) {
                coordinator.markWaiting()
                run += 1
            }
        }
        .alert(NSLocalizedString("transfer_error_title", comment: ""), isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button(NSLocalizedString("ok", comment: ""), role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var isWaiting: Bool { coordinator.phase == .idle }

    /// Phase 1 on the first connection; a phase-1 manifest means media follows on a second
    /// one (K18). A skip opening ends the offer. A drop in phase 2 keeps phase-1 rows and
    /// names the Settings retry.
    private func receive() async {
        do {
            let local = try HistoryChannel.localKeys()
            var expectMedia = true
            var limit: Duration?
            while expectMedia {
                let outcome = try await channel.receive(local: local, coordinator: coordinator, within: limit)
                switch outcome {
                case .skipped:
                    expectMedia = false
                case .imported(_, let manifestPhase):
                    switch manifestPhase {
                    case 1:
                        coordinator.markChatsTransferred()
                        coordinator.markMedia()
                        limit = NetworkTiming.HistoryNearby.comesBack
                    default:
                        coordinator.markComplete()
                        expectMedia = false
                    }
                }
            }
            try await Task.sleep(for: HistoryTransferCoordinator.resultHold)
            onDone()
            dismiss()
        } catch is CancellationError {
            // Sheet dismissed.
        } catch NearbyTransferError.peerDidNotReturn {
            // Sent as "Chats" from Settings, or the other device left: nothing here tells the two
            // apart, and the chats have arrived either way.
            coordinator.markChatsOnly()
        } catch {
            Log.error("history_receive_failed phase=\(coordinator.phase) error=\(error)", category: "HistorySync")
            coordinator.markReceiveFailed(error)
            if coordinator.phase != .notVerified { errorMessage = HistoryTransferUserMessage.text(for: error) }
        }
    }
}
