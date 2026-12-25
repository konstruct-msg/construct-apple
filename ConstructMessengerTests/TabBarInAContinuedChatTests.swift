//
//  TabBarInAContinuedChatTests.swift
//  ConstructMessengerTests
//
//  The tab bar stays away in a chat that goes on with a new account (todo 459). The open chat is
//  one view per account, so continuing it puts a new screen in the old one's place: the new one hid
//  the tab bar as it appeared, and the old one, leaving after it, brought the bar back over the
//  composer (seen on an iPhone 13 mini, 0.37.4 (834), 2026-12-25).
//

import SwiftUI
import UIKit
import XCTest
@testable import Construct_Messenger

@MainActor
final class TabBarInAContinuedChatTests: XCTestCase {
    @Observable
    final class Model {
        var path: [String] = []
        var account = 1
    }

    private struct Tabs: View {
        @Bindable var model: Model

        var body: some View {
            TabView {
                Tab("Chats", systemImage: "message") {
                    NavigationStack(path: $model.path) {
                        Text(verbatim: "list").navigationDestination(for: String.self) { _ in
                            // As `OpenChat` does it: one screen per account.
                            Text(verbatim: "chat with \(model.account)").hidesTabBar().id(model.account)
                        }
                    }
                }
                Tab("Settings", systemImage: "gear") { Text(verbatim: "settings") }
            }
        }
    }

    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        try await super.tearDown()
    }

    private func show(_ model: Model) throws -> UITabBarController {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Tabs(model: model))
        window.makeKeyAndVisible()
        self.window = window
        window.layoutIfNeeded()
        func find(_ controller: UIViewController?) -> UITabBarController? {
            guard let controller else { return nil }
            return controller as? UITabBarController ?? controller.children.lazy.compactMap(find).first
        }
        return try XCTUnwrap(find(window.rootViewController), "the tab view has no tab bar controller")
    }

    private func settle(_ bar: UITabBarController, hidden: Bool) async throws {
        for _ in 0..<100 where bar.isTabBarHidden != hidden { try await Task.sleep(for: .milliseconds(20)) }
    }

    func testTheBarStaysAwayWhenTheChatGoesOnWithANewAccount() async throws {
        let model = Model()
        let bar = try show(model)
        XCTAssertFalse(bar.isTabBarHidden, "the list has its tab bar")

        model.path = ["chat"]
        try await settle(bar, hidden: true)
        XCTAssertTrue(bar.isTabBarHidden, "an open chat hides the tab bar")
        try await Task.sleep(for: .milliseconds(600))

        model.account = 2
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertTrue(bar.isTabBarHidden, "the old account's screen brought the tab bar back over the chat")

        model.path = []
        try await settle(bar, hidden: false)
        XCTAssertFalse(bar.isTabBarHidden, "the list lost its tab bar")
    }
}
