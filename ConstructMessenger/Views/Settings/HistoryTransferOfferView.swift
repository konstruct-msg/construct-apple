//
//  HistoryTransferOfferView.swift
//  Construct Messenger
//
//  Receive history: waits for the other device; a file is the way out, and right after a link so is
//  Skip. No PIN.
//

import CoreData
import SwiftUI
import UniformTypeIdentifiers

struct HistoryTransferOfferView: View {
    var userId: String
    var localDeviceId: String
    /// Called when the offer is over — skipped, or imported. The caller clears the link phase.
    var onFinish: () -> Void
    var offersSkip = true

    @Environment(\.dismiss) private var dismiss
    @State private var showImporter = false
    @State private var isImporting = false
    @State private var errorMessage: String?
    @State private var importedSummary: HistoryAppliedSummary?
    /// The file whose source this device does not know, and the same one while its code is being
    /// read: it is imported again after that.
    @State private var unknownSource: URL?
    @State private var awaitingCode: URL?

    /// No question here: the device that has the history decides whether to send it
    /// (2026-09-30). This one listens straight away and keeps a file and Skip as ways out.
    var body: some View {
        HistoryTransferReceiveView(
            userId: userId,
            localDeviceId: localDeviceId,
            // The receive screen dismisses itself; `onFinish` only clears the link phase.
            onDone: onFinish,
            onImportFile: { showImporter = true },
            offersSkip: offersSkip
        )
        .overlay {
            if isImporting {
                ZStack {
                    Color.CT.bg.opacity(0.9).ignoresSafeArea()
                    HStack(spacing: CTLayout.inlinePad) {
                        ProgressView()
                        Text(NSLocalizedString("history_sync_importing", comment: ""))
                            .font(CTFont.body)
                            .foregroundStyle(Color.CT.textDim)
                    }
                }
            }
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [UTType(filenameExtension: HistoryFiles.fileExtension) ?? .data]
        ) { result in
            switch result {
            case .success(let url):
                Task { await importFile(from: url) }
            case .failure(let err):
                errorMessage = err.userFacingMessage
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
        .alert(NSLocalizedString("history_sync_title_not_verified", comment: ""), isPresented: Binding(
            get: { unknownSource != nil },
            set: { if !$0 { unknownSource = nil } }
        ), presenting: unknownSource) { file in
            Button(NSLocalizedString("device_check_scan", comment: "")) { awaitingCode = file }
            Button(NSLocalizedString("cancel", comment: ""), role: .cancel) {}
        } message: { _ in
            Text(NSLocalizedString("history_sync_body_not_verified", comment: ""))
        }
        .sheet(isPresented: Binding(get: { awaitingCode != nil }, set: { if !$0 { awaitingCode = nil } })) {
            if let file = awaitingCode {
                DeviceCodeScanView(userId: userId) { Task { await importFile(from: file) } }
            }
        }
        .alert(NSLocalizedString("history_sync_done", comment: ""), isPresented: Binding(
            get: { importedSummary != nil },
            set: { if !$0 { importedSummary = nil } }
        )) {
            Button(NSLocalizedString("ok", comment: ""), role: .cancel) { finish() }
        } message: {
            // A count of records says nothing to a person; what moved is the chats.
            Text(NSLocalizedString("history_sync_imported_done", comment: ""))
        }
    }

    private func finish() {
        onFinish()
        dismiss()
    }

    // MARK: - File import

    /// Copy the picked file out of its security scope, verify + decapsulate + import on a
    /// background context. The copy goes either way: a retry makes another from the picked file.
    private func importFile(from picked: URL) async {
        isImporting = true
        defer { isImporting = false }
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        let local: HistoryLocalKeys
        let staging: URL
        do {
            local = try HistoryChannel.localKeys()
            staging = HistoryFiles.temporary("konstruct-import-\(UUID().uuidString).\(HistoryFiles.fileExtension)")
            try FileManager.default.copyItem(at: picked, to: staging)
        } catch {
            errorMessage = HistoryTransferUserMessage.text(for: error)
            return
        }
        defer { try? FileManager.default.removeItem(at: staging) }
        do {
            let summary = try await HistoryChannel.importFile(
                at: staging,
                local: local
            )
            importedSummary = summary
        } catch {
            if HistoryTransferUserMessage.asksForTheCode(error) {
                unknownSource = picked
            } else {
                errorMessage = HistoryTransferUserMessage.text(for: error)
            }
        }
    }
}
