//
//  InAppNotificationService.swift
//  Construct Messenger
//
//  Fires local notification banners for incoming messages in non-active chats.
//
//  Flow:
//    MessageRouter.saveMessage() → InAppNotificationService.handle(...)
//    → skipped if chat is muted
//    → skipped if message banners are off in Settings (MessageAlertSettings)
//    → skipped if the chat is VISIBLE (open AND app on screen — see isChatVisible)
//    → fires UNNotificationRequest immediately
//
//  Ownership: whichever path actually SAVES a message posts its notification — this one for
//  the MessageStream, BackgroundFetchManager for its own fetch. Saving is deduplicated
//  (the core's duplicates + the "already saved" check in `saveMessage`), so a message yields
//  exactly one banner regardless of which path won the race. This file must therefore NOT
//  bail out just because the app is backgrounded: a silent push wakes both paths, and the
//  stream frequently wins, in which case nobody else would notify.
//
//  Which chat is open: `ChatOnScreen.chatId`, set and cleared by the chat screen itself
//  (`ChatView` / `DesktopChatView` appear and disappear). Backgrounding does NOT clear it —
//  hence the applicationState test in isChatVisible.
//

import Foundation
import UserNotifications

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

@MainActor
final class InAppNotificationService {

    static let shared = InAppNotificationService()

    // MARK: - Incoming message

    /// Called from MessageRouter after saving an incoming message.
    /// Privacy: always generic text — no sender name, no content preview.
    ///
    /// Suppression requires the chat to be open **and** the app to be on screen. The open chat
    /// is cleared when its screen disappears, which never happens when the user simply
    /// backgrounds the app with a chat open — so the flag stayed set for the whole background
    /// period and silently swallowed every banner for that conversation (observed 2026-07-31:
    /// 20+ minutes backgrounded, three messages, no notification, `unreadCount` stuck at 0).
    /// Same `applicationState` test `handleFloodAlert` below already applies.
    func handle(chatId: String, isMuted: Bool, senderName: String, preview: String) {
        guard !isMuted else { return }
        guard !Self.isChatVisible(chatId) else { return }

        LocalNotificationManager.shared.showNewMessageNotification(chatId: chatId)
    }

    /// True only when `chatId` is the open conversation AND the app is actually on screen.
    /// The single authority for "the user can already see this message".
    ///
    /// The open conversation is `ChatOnScreen`'s, the one the screen sets and clears. Until
    /// 2026-11-09 it was a second carrier here, registered by `ChatViewModel` on its first appear
    /// and cleared only in its `deinit`: a chat left while its view model lived on stayed
    /// "visible", so what arrived next was neither counted unread nor announced (todo 288).
    /// `appIsActive` is a parameter only so a test can hold it: under a full test run the live
    /// `applicationState` is not always `.active`.
    static func isChatVisible(_ chatId: String, appIsActive: Bool = InAppNotificationService.appIsActive) -> Bool {
        isChatVisible(chatId, chatOnScreen: ChatOnScreen.shared.chatId, appIsActive: appIsActive)
    }

    /// Pure decision, split from the live reads so the backgrounded branch is reachable from
    /// tests — `UIApplication.applicationState` is always `.active` under XCTest, and that is
    /// exactly the term whose absence caused the bug.
    nonisolated static func isChatVisible(_ chatId: String, chatOnScreen: String?, appIsActive: Bool) -> Bool {
        chatId == chatOnScreen && appIsActive
    }

    /// Live app-foreground state.
    static var appIsActive: Bool {
        #if canImport(UIKit)
        return UIApplication.shared.applicationState == .active
        #elseif canImport(AppKit)
        return MacOnScreen.isOnScreen(
            appIsActive: NSApp.isActive,
            windows: NSApp.windows.map {
                .init(showsChats: MacChatWindows.contains($0), isVisible: $0.isVisible,
                      isMiniaturized: $0.isMiniaturized,
                      isUnoccluded: $0.occlusionState.contains(.visible))
            }
        )
        #else
        return true
        #endif
    }

    // MARK: - Flood alert

    /// Called when the burst detector fires for the first time for a sender.
    /// Privacy: generic title — no sender name exposed in notification.
    func handleFloodAlert(chatId: String, senderName: String, messageCount: Int) {
        guard chatId != ChatOnScreen.shared.chatId else { return }
        // A burst of messages is about messages: the same two switches.
        let settings = MessageAlertSettings(defaults: .standard)
        guard settings.shows else { return }

        #if canImport(UIKit)
        guard UIApplication.shared.applicationState == .active else { return }
        #endif

        let content = UNMutableNotificationContent()
        content.title = NSLocalizedString("construct_app_name", comment: "")
        content.body  = String(format: NSLocalizedString("flood_alert_body", comment: ""), messageCount)
        content.sound = settings.sounds ? .defaultCritical : nil
        content.userInfo = ["chatID": chatId, "floodAlert": true]

        let request = UNNotificationRequest(
            identifier: "flood-\(chatId)",   // stable ID → replaces previous flood alert for same chat
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                Log.error("InAppNotification: flood alert failed — \(error)", category: "Notifications")
            }
        }
    }
}

/// Whether a Mac shows the app: macOS has no `applicationState`. Until 2026-10-29 the answer was
/// always yes, so a message in the open chat made no banner while the window was minimised or
/// another app was in front. On screen means the app is frontmost and a window that shows chats
/// is shown, not minimised and not fully covered. Pure, so the iOS test target can test it.
enum MacOnScreen {
    struct Window: Equatable {
        /// The chats window. The call, Studio, Synapses and Recents windows, panels and the
        /// ringer show no chat: one of them in front with the chats window minimised is not
        /// "on screen" (until 2026-10-29 any window that could become main counted).
        let showsChats: Bool
        let isVisible: Bool
        let isMiniaturized: Bool
        let isUnoccluded: Bool
    }

    /// The open chat came back on screen: what arrived while it was hidden has now been seen,
    /// and the list's unread count must go. Only on the change, not on every window event.
    static func cameBack(wasOnScreen: Bool, isOnScreen: Bool) -> Bool {
        isOnScreen && !wasOnScreen
    }

    static func isOnScreen(appIsActive: Bool, windows: [Window]) -> Bool {
        appIsActive && windows.contains {
            $0.showsChats && $0.isVisible && !$0.isMiniaturized && $0.isUnoccluded
        }
    }
}

#if canImport(AppKit) && !canImport(UIKit)
/// The windows that show chats, registered by the view that hosts them (`DesktopRootView`).
/// Weak: a closed window leaves by itself. SwiftUI owns `NSWindow.identifier` for restoration,
/// so the mark lives here rather than on the window.
@MainActor
enum MacChatWindows {
    private static let windows = NSHashTable<NSWindow>.weakObjects()

    static func add(_ window: NSWindow) { windows.add(window) }
    static func contains(_ window: NSWindow) -> Bool { windows.contains(window) }

    /// The window that shows chats, over the app's others. When it was closed, the app is opened
    /// again, as a click in the Dock does, and makes one.
    static func bringToFront() {
        if let window = windows.allObjects.first(where: { $0.isVisible || $0.isMiniaturized }) {
            window.makeKeyAndOrderFront(nil)
        } else {
            NSWorkspace.shared.open(Bundle.main.bundleURL)
        }
    }
}
#endif
