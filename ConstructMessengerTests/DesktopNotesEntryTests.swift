//
//  DesktopNotesEntryTests.swift
//  Construct MessengerTests
//
//  Notes compiled on macOS but had no door. These are source-wiring checks, not a claim that the
//  simulator exercised a Mac window. The shared store/model are covered by NotesStoreTests.
//

import XCTest

final class DesktopNotesEntryTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    private func contains(_ snippet: String, in source: String) -> Bool {
        func lines(_ text: String) -> String {
            text.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .joined(separator: "\n")
        }
        return lines(source).contains(lines(snippet))
    }

    /// Mutation: remove the command's openWindow call.
    func testNavigateHasANotesCommandThatOpensTheNotesWindow() throws {
        let commands = try source("Construct Desktop/DesktopCommands.swift")
        XCTAssertTrue(contains("""
            Button(NSLocalizedString("notes_title", comment: "")) {
                openWindow(id: DesktopWindowID.notes)
            }
            """, in: commands))
    }

    /// Mutation: replace the scene's DesktopNotesView with EmptyView.
    func testTheNotesSceneHostsTheSharedListInItsOwnNavigation() throws {
        let app = try source("Construct Desktop/Construct_DesktopApp.swift")
        XCTAssertTrue(contains("""
            Window(LocalizedStringKey("notes_title"), id: DesktopWindowID.notes) {
                DesktopNotesView()
            """, in: app))
        let host = try source("Construct Desktop/Views/DesktopNotesView.swift")
        XCTAssertTrue(contains("""
            NavigationStack {
                NotesView()
            }
            """, in: host))
    }

    /// NotesModel keeps its store and NoteEditorView keeps unsaved words. Neither may outlive
    /// that store in a retained secondary window. Mutation: keep storeIdentity on replacement.
    func testReplacingTheStoreDropsTheNotesStackAndAnyUnsavedEditor() throws {
        let host = try source("Construct Desktop/Views/DesktopNotesView.swift")
        XCTAssertTrue(host.contains(".id(storeIdentity)"))
        XCTAssertTrue(contains("""
            .onReceive(NotificationCenter.default.publisher(for: .localStoreReplaced).receive(on: DispatchQueue.main)) { _ in
                storeIdentity = UUID()
            """, in: host))
    }

    /// Mutation: leave the old account's notes window open on store replacement.
    func testReplacingTheStoreClosesTheNotesWindow() throws {
        let host = try source("Construct Desktop/Views/DesktopNotesView.swift")
        XCTAssertTrue(contains("""
                storeIdentity = UUID()
                dismissWindow(id: DesktopWindowID.notes)
            """, in: host))
    }
}
