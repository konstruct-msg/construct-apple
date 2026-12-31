//
//  DeleteAccountConfirmationView.swift
//  ConstructMessenger
//
//  Shared iOS + Desktop confirmation for identity deletion: the undo window of
//  `UndoWindowConfirmationView`, plus the local-only fallback after a server failure.
//

import SwiftUI

struct DeleteAccountConfirmationView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AuthViewModel.self) private var authViewModel

    let onDelete: () -> Void
    let onCancel: () -> Void

    @State private var showLocalDeleteConfirm = false

    var body: some View {
        UndoWindowConfirmationView(
            title: LocalizedStringKey("delete_my_account"),
            message: LocalizedStringKey("delete_account_confirmation_message"),
            actionTitle: LocalizedStringKey("delete_account"),
            isBusy: authViewModel.isLoading,
            onCommit: onDelete,
            onCancel: onCancel
        ) {
            if authViewModel.deleteAccountFailed {
                Button {
                    showLocalDeleteConfirm = true
                } label: {
                    Text(LocalizedStringKey("delete_account_local_only"))
                        .font(CTFont.secondary)
                        .underline()
                        .foregroundStyle(Color.CT.danger.opacity(UndoWindowSheetLayout.localDeleteWarningOpacity))
                }
                .buttonStyle(.plain)
                .padding(.bottom, UndoWindowSheetLayout.localDeleteActionBottomPadding)
            }
        }
        .alert("delete_account_local_only_title", isPresented: $showLocalDeleteConfirm) {
            Button("delete_account_local_only_confirm", role: .destructive) {
                authViewModel.deleteAccountLocally()
            }
            Button("cancel", role: .cancel) {}
        } message: {
            Text("delete_account_local_only_warning")
        }
        .onChange(of: authViewModel.isLoading) { _, loading in
            if loading { authViewModel.deleteAccountFailed = false }
        }
        .onChange(of: authViewModel.isAuthenticated) { _, isAuthenticated in
            if !isAuthenticated { dismiss() }
        }
    }
}
