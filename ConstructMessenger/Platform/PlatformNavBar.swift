//
//  PlatformNavBar.swift
//  Construct Messenger
//
//  The toolbar placements that exist on one platform and not the other.
//

import SwiftUI

extension View {

    /// Paint the navigation bar, on the platform that has one.
    ///
    /// Used by the one screen that presents a sheet with a system bar it wants dark. On macOS the
    /// window chrome is the host's, not ours to colour.
    @ViewBuilder
    func navBarChrome(_ color: Color) -> some View {
        #if os(iOS)
        self
            .toolbarBackground(color, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
        #else
        self
        #endif
    }

    /// The soft edge under the system bar: content fades out instead of ending at a blurred band
    /// with a dividing line. Left to itself the system draws that hard edge on iOS 27, in SwiftUI
    /// lists too since the build with Xcode 27.2 (2026-12-22, iOS 27.0 and 27.2, no accessibility
    /// setting involved).
    ///
    /// Asked for at the roots, since everything below inherits it: the app's (`appRoot`) and each
    /// sheet's own navigation, which inherits nothing (`sheetNavigation`). A UIKit scroll view
    /// does not listen to it and sets its own (`ChatTranscriptScrollView`).
    @ViewBuilder
    func softTopScrollEdge() -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// A screen's title on the system bar, inline. `shown: false` where the screen is embedded in
    /// a host that names it (the Desktop settings pane).
    @ViewBuilder
    func screenTitle(_ title: String, shown: Bool = true) -> some View {
        if shown {
            self.navigationTitle(title).inlineNavTitle()
        } else {
            self
        }
    }

    /// A sheet's own navigation: a `NavigationStack` and a close item, so the screen inside
    /// declares only its title and actions and reads the same pushed or presented.
    /// `decisions/navigation-bars-are-the-systems.md`.
    /// `closes: false` where the screen has its own close — one that does more than dismiss.
    func sheetNavigation(closes: Bool = true) -> some View {
        SheetNavigation(content: self, closes: closes)
    }

    /// `navigationBarTitleDisplayMode(.inline)`, which does not exist on macOS.
    @ViewBuilder
    func inlineNavTitle() -> some View {
        #if os(iOS)
        self.navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }
}

private struct SheetNavigation<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    let content: Content
    let closes: Bool

    var body: some View {
        NavigationStack {
            content.toolbar {
                if closes {
                    ToolbarItem(placement: .cancellationAction) {
                        CloseButton { dismiss() }
                    }
                }
            }
        }
        .softTopScrollEdge()
        #if os(macOS)
        // A sheet on the Mac is as tall as its content asks, and a scroll view asks for nothing: the
        // emoji picker opened as its bar of groups, 160 pt tall, with no emoji (2027-01-01).
        .frame(minWidth: Self.minimum.width, minHeight: Self.minimum.height)
        #endif
    }

    #if os(macOS)
    private static var minimum: CGSize { CGSize(width: 400, height: 440) }
    #endif
}

/// The platform's close: the system's own button where it has one, else a symbol with a title.
struct CloseButton: View {
    let action: () -> Void

    var body: some View {
        Group {
            if #available(iOS 26.0, macOS 26.0, *) {
                Button(role: .close, action: action)
            } else {
                Button(action: action) {
                    Label(NSLocalizedString("close", comment: ""), systemImage: "xmark")
                }
            }
        }
        .barItem()
    }
}

/// A confirming bar action (Save, Done): the system's prominent confirm where it has one — the
/// one item in a bar that takes the accent — else a plain button with the title.
struct ConfirmButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            Button(title, role: .confirm, action: action)
        } else {
            Button(title, action: action)
        }
    }
}

extension View {
    /// A bar item in the label colour. iOS 26 draws the system back that way and the tab view
    /// tints everything under it with the accent, so without this a close or an edit beside the
    /// back would be the only blue in the bar. A confirming action is `ConfirmButton` instead.
    func barItem() -> some View {
        tint(Color.CT.text)
    }
}

#if os(iOS)
extension View {
    /// Hide the tab bar while this screen is on top: it leaves as the screen is pushed and comes
    /// back as it is popped, in the same transition.
    ///
    /// Not `.toolbar(.hidden, for: .tabBar)`: that restores the bar only after a pop has
    /// finished — about 0.3 s of the list without its tab bar, measured on video (2026-10-08).
    /// `hidesBottomBarWhenPushed` would be UIKit's own answer, but the push reads it before
    /// SwiftUI has built the screen that could set it. So the screen tells the tab bar itself, as
    /// it appears and disappears, and the change animates with the navigation transition.
    func hidesTabBar() -> some View {
        background(TabBarHider().frame(width: 0, height: 0))
    }
}

private struct TabBarHider: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController {
        /// The screens over a tab bar now. Two at once while one takes the other's place: a chat
        /// that goes on with a new account is a new screen, which appears before the old one
        /// leaves, and the old one must not bring the bar back over it (459).
        private static let covering = NSHashTable<Controller>.weakObjects()
        private weak var covered: UITabBarController?

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            // Only where the chat covers the list. Beside it (the iPad split view) the tab bar
            // is the sidebar, and the chat does not hide the way back to the other tabs.
            guard traitCollection.horizontalSizeClass == .compact else { return }
            covered = tabBarController
            Self.covering.add(self)
            tabBarController?.setTabBarHidden(true, animated: animated)
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            Self.covering.remove(self)
            guard let bar = tabBarController ?? covered,
                  !Self.covering.allObjects.contains(where: { $0.covered === bar }) else { return }
            bar.setTabBarHidden(false, animated: animated)
        }
    }
}
#endif
