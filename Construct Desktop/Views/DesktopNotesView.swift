//
//  DesktopNotesView.swift
//  Construct Desktop
//
//  A window host for the shared notes list, editor and encrypted store.
//

import SwiftUI
import Combine

struct DesktopNotesView: View {
    @State private var storeIdentity = UUID()
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        NavigationStack {
            NotesView()
        }
        // NotesModel holds its store. Drop the whole stack, including an editor with unsaved
        // text, when that store is replaced; reopening must never show the previous account.
        .id(storeIdentity)
        .onReceive(NotificationCenter.default.publisher(for: .localStoreReplaced).receive(on: DispatchQueue.main)) { _ in
            storeIdentity = UUID()
            dismissWindow(id: DesktopWindowID.notes)
        }
        .errorToast()
    }
}
