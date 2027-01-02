//
//  Construct_DesktopApp.swift
//  Construct Desktop
//
//  macOS native entry point.
//  Shares Core Data stack, ViewModels and Services with the iOS target.
//

import SwiftUI
import CoreData
import UserNotifications

/// Scene identifiers for secondary Desktop windows (D2).
enum DesktopWindowID {
    static let synaps = "synaps"
    static let calls = "calls"
    static let notes = "notes"
    static let call = "call"
    static let media = "media"
    static let studioScreen = "studio-screen"
    static let studioCheck = "studio-check"
}

@main
struct Construct_DesktopApp: App {

    @NSApplicationDelegateAdaptor(DesktopAppDelegate.self) private var appDelegate

    /// First of the properties: the view models below call the core as they are made.
    private let coreLog: Void = CoreLogLines.install()

    @State private var authViewModel     = AuthViewModel(context: PersistenceController.shared.container.viewContext)
    @State private var chatsViewModel    = ChatsViewModel()
    @State private var securityViewModel = SecurityViewModel()
    @State private var recoveryViewModel = AccountRecoveryViewModel()
    @State private var deepLinkHandler   = DeepLinkHandler()

    // Command bridge — owned here, wired up in DesktopRootView
    @State private var commandBridge = DesktopCommandBridge()
    @State private var updater = DesktopUpdater()

    init() {
        DesktopScrollers.useThinOnes()
        // Every front this install knows leaves the logs before the first line could name one.
        LogRedaction.registerKnownFronts()
        // The store first: every repository stands on it, and a failure must be known before the
        // first screen and before the stream writes anything (`DesktopRootView`).
        LocalRepositories.openAppStoreIfNeeded()
        // What Core Data builds left, in the clear. Sandboxed only: unsandboxed, Application
        // Support is the user's own and shared with other apps (`LocalDataWipe` refuses it too).
        if ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil,
           let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            PersistenceController.removeLegacyStore(in: support)
        }

        // Foreground-state tracker — transport layer reads this to suppress futile VEIL
        // restarts while the app is inactive (mirrors iOS AppDelegate bootstrap).
        _ = AppActivityState.shared

        // Set UNUserNotificationCenterDelegate for macOS so foreground notifications
        // show as banners. On iOS this is handled by PushNotificationManager.
        UNUserNotificationCenter.current().delegate = LocalNotificationManager.shared

        // Default to more compact text on macOS Desktop (user can change in Settings/Appearance)
        if UserDefaults.standard.string(forKey: "textSize") == nil {
            UserDefaults.standard.set("compact", forKey: "textSize")
        }
    }

    var body: some Scene {
        // MARK: - Main window
        WindowGroup {
            DesktopRootView()
                .liveChatTextStyle()
                .environment(\.managedObjectContext, PersistenceController.shared.container.viewContext)
                .environment(authViewModel)
                .environment(chatsViewModel)
                .environment(securityViewModel)
                .environment(recoveryViewModel)
                .environment(deepLinkHandler)
                .environment(\.commandBridge, commandBridge)
                // A link goes to the window that is open. Without this SwiftUI opens another main
                // window for each one, and the start below runs again in it.
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .task {
                    if PreviewDetector.isRunningInPreview { return }
                    let viewContext = PersistenceController.shared.container.viewContext
                    chatsViewModel.setContext(viewContext)

                    MediaManager.shared.evictOldFiles()
                // Packs that ship in the app, into the store once. No network; first launch only.
                StickerService.shared.seedBundledPacks()
                    StorageMigrationService.shared.migrateIfNeeded(context: viewContext)
                    // Media from before 2026-09-30 lies in the clear in the container; seal it.
                    Task.detached(priority: .utility) {
                        HistoryFiles.removeLeftovers()
                        LegacyMlsStore.remove()
                        MediaManager.sealClearFiles()
                    }
                    Log.debug("Desktop launch bootstrap — storage migration complete", category: "Desktop")

                    // Direct path: construct-core (UniFFI) + gRPC-Swift + VEIL from core.
                    await VeilProxyManager.shared.startIfNeeded()
                    await TransportRouter.shared.bootstrap()

                    // Post-auth key maintenance lives in AuthViewModel; this task can run before
                    // async session restore completes.
                    _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])

                    // Calls on Desktop since 2026-10-21; no CallKit, WebRTC drives Core Audio itself.
                    if CallsFeature.isEnabled {
                        #if canImport(WebRTC)
                        WebRTCRuntime.bootstrap()
                        CallManager.makeStudioCapture = StudioProcessTap.make
                        CallManager.makeStudioOutput = StudioPlayoutOutput.make
                        CallManager.makeStudioScreen = StudioWindowCapture.make
                        #endif
                        DesktopIncomingCallRinger.shared.start()
                    }

                    await VoiceTranscriptionService.shared.prepare()
                }
        }
        // Native titlebar + unified toolbar (D1). Hidden titlebar was how the iOS
        // glass chat nav sat flush to the traffic lights; the toolbar now owns that slot.
        .windowToolbarStyle(.unified)
        .commands {
            ConstructCommands(bridge: commandBridge, updater: updater)
        }

        // Synapses is its own window — not a tab that replaces the open chat (D2).
        Window(LocalizedStringKey("synapses"), id: DesktopWindowID.synaps) {
            DesktopSynapsView()
                .environment(\.managedObjectContext, PersistenceController.shared.container.viewContext)
                .environment(chatsViewModel)
                .environment(authViewModel)
                .environment(deepLinkHandler)
                .frame(minWidth: 560, minHeight: 440)
                .desktopTheme()
        }
        .defaultSize(width: 720, height: 560)
        .windowToolbarStyle(.unified)

        // Recent calls, as the iOS Calls tab — its own window, like Synapses (D2).
        Window(LocalizedStringKey("calls_recents"), id: DesktopWindowID.calls) {
            CallHistoryView()
                .frame(minWidth: 380, minHeight: 420)
                .desktopTheme()
        }
        .defaultSize(width: 440, height: 600)
        .windowToolbarStyle(.unified)

        // Local notes have their own window; opening them never replaces the conversation.
        Window(LocalizedStringKey("notes_title"), id: DesktopWindowID.notes) {
            DesktopNotesView()
                .liveChatTextStyle()
                .frame(minWidth: 380, minHeight: 420)
                .desktopTheme()
        }
        .defaultSize(width: 560, height: 640)
        .windowToolbarStyle(.unified)

        // A photo or a video from a chat or a note. Opened by them and never by itself: it has
        // nothing to show at launch, so it is neither restored nor in the Window menu.
        Window(LocalizedStringKey("photo"), id: DesktopWindowID.media) {
            DesktopMediaViewer()
                .liveChatTextStyle()
                .environment(\.managedObjectContext, PersistenceController.shared.container.viewContext)
                .environment(chatsViewModel)
                .frame(minWidth: 480, minHeight: 360)
                .desktopTheme()
        }
        .defaultSize(width: 1100, height: 800)
        .windowToolbarStyle(.unified)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()

        // The call's own window (design: claude.ai/artifact/NjvFrSAuKZxc43tqxRJHdj). Opened by
        // DesktopRootView when a call starts or is answered; closes itself when the call is over.
        Window(LocalizedStringKey("call_window_title"), id: DesktopWindowID.call) {
            DesktopCallWindowView(model: DesktopCallModel.shared)
                .desktopTheme()
        }
        .defaultSize(width: 440, height: 600)
        .windowResizability(.contentMinSize)
        .defaultPosition(.topTrailing)

        // Guest: the host's DAW windows while Studio shows them. Opened by DesktopRootView,
        // closes itself when the screen is hidden or the studio ends.
        Window(LocalizedStringKey("studio_screen_window_title"), id: DesktopWindowID.studioScreen) {
            DesktopStudioScreenView()
                .frame(minWidth: 480, minHeight: 270)
                .desktopTheme()
        }
        .defaultSize(width: 1280, height: 760)

        // Studio's check before a call: the DAW's sound, windows and the talkback microphone, on
        // this Mac alone. Opened from the Call menu.
        Window(LocalizedStringKey("studio_check_window_title"), id: DesktopWindowID.studioCheck) {
            DesktopStudioCheckView()
                .frame(minWidth: 460, minHeight: 520)
                .desktopTheme()
        }
        .defaultSize(width: 520, height: 720)

        // MARK: - macOS Settings window (⌘,)
        Settings {
            DesktopSettingsView()
                .environment(\.managedObjectContext, PersistenceController.shared.container.viewContext)
                .environment(authViewModel)
                .environment(chatsViewModel)
                .environment(securityViewModel)
                .environment(recoveryViewModel)
                .desktopTheme()
        }
        .defaultSize(width: 860, height: 720)
        .windowResizability(.contentMinSize)
    }
}
