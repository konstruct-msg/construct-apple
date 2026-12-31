//
//  PushNotificationManager.swift
//  Construct Messenger
//
//  APNs Push Notifications Manager
//  Handles device token registration and push notification permissions
//

#if os(iOS)
import Foundation
import UserNotifications
import UIKit
import GRPCCore

/// Manages Apple Push Notifications (APNs) integration
/// 
/// Responsibilities:
/// - Request push notification permissions
/// - Register device token with APNs and backend server
/// - Track permission status
/// - Provide observable state for UI
@MainActor
@Observable
class PushNotificationManager: NSObject {
    
    static let shared = PushNotificationManager()
    
    // MARK: - Published State
    
    /// Current push notification permission status
    private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    
    /// Whether push notifications are enabled (authorized + device token registered)
    private(set) var isPushEnabled: Bool = false
    
    /// Current device token (hex string)
    private(set) var deviceToken: String?

    /// Fires each time a silent push is received (for stream reconnection)
    private(set) var lastSilentPushDate: Date?

    /// Whether the current token has been successfully registered with the server **for the
    /// account signed in now**. Resets when a new token arrives and when the account leaves this
    /// device (`forgetServerRegistration`, from `LocalDataWipe`).
    private(set) var isRegisteredWithServer: Bool = false

    func signalSilentPush() {
        lastSilentPushDate = Date()
    }
    
    // MARK: - Private Properties
    
    private let notificationCenter = UNUserNotificationCenter.current()
    private var sessionObserverTask: Task<Void, Never>?
    
    // MARK: - Initialization
    
    private override init() {
        super.init()
        
        // Set delegate for handling notifications
        notificationCenter.delegate = self
        
        // Check initial authorization status
        Task {
            await checkAuthorizationStatus()
        }

        // Retry device token registration once a session becomes available.
        // APNs often delivers the token before the user is authenticated, so the
        // first registerWithServer attempt fails silently. This observer re-fires
        // whenever sessionToken becomes non-nil and the token isn't yet registered.
        sessionObserverTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await withCheckedContinuation { continuation in
                    withObservationTracking {
                        _ = AuthSessionManager.shared.sessionToken
                    } onChange: {
                        continuation.resume()
                    }
                }
                guard !Task.isCancelled else { break }
                await self.retryServerRegistrationIfNeeded()
            }
        }
        
        Log.info("PushNotificationManager initialized", category: "Push")
    }
    
    // MARK: - Public API
    
    /// Request push notification permission from user
    /// - Returns: Whether permission was granted
    @discardableResult
    func requestPermission() async -> Bool {
        Log.info("Requesting push notification permission", category: "Push")
        
        do {
            let granted = try await notificationCenter.requestAuthorization(
                options: [.alert, .sound, .badge]
            )
            
            await checkAuthorizationStatus()
            
            if granted {
                Log.info("Push notification permission granted", category: "Push")
                await MainActor.run {
                    UIApplication.shared.registerForRemoteNotifications()
                }
            } else {
                Log.info("Push notification permission denied", category: "Push")
            }
            
            return granted
            
        } catch {
            Log.error("Failed to request push notification permission: \(error)", category: "Push")
            return false
        }
    }
    
    /// An account is signed in on this device (`AuthViewModel.onSignedIn`). The token goes first: it
    /// needs no permission, and the question may stay unanswered on the screen.
    ///
    /// From 2026-02-24 to build 841 nothing asked after registration, only the next launch did. A
    /// new account got no notifications until the app was closed and opened again.
    func accountSignedIn() async {
        await ensureTokenRegistered()
        await requestPermission()
    }

    /// Check current authorization status
    func checkAuthorizationStatus() async {
        
        let settings = await notificationCenter.notificationSettings()
        authorizationStatus = settings.authorizationStatus
        
        isPushEnabled = (authorizationStatus == .authorized || authorizationStatus == .provisional)
                        && deviceToken != nil
        
        Log.debug("Push authorization status: \(authorizationStatus.description)", category: "Push")

        await registerForRemoteNotificationsIfAuthorized()

        if authorizationStatus == .notDetermined && AuthSessionManager.shared.sessionToken != nil {
            Log.info("Permission not yet requested but user is authenticated — requesting now", category: "Push")
            await requestPermission()
        }
    }

    private func registerForRemoteNotificationsIfAuthorized() async {
        guard authorizationStatus == .authorized || authorizationStatus == .provisional else { return }
        // Apple recommends calling registerForRemoteNotifications() on every launch.
        // APNs returns the same token if unchanged (no-op), or a new one if rotated
        // (e.g. after reinstall). In either case registerDeviceToken() will handle it.
        await MainActor.run {
            Log.info("Requesting APNs token (re-register on every launch)", category: "Push")
            UIApplication.shared.registerForRemoteNotifications()
        }
    }
    
    /// Register device token with backend server
    /// Called from AppDelegate after APNs provides device token
    func registerDeviceToken(_ tokenData: Data) async {
        let tokenString = tokenData.map { String(format: "%02.2hhx", $0) }.joined()
        Log.info("Registering device token (length: \(tokenString.count))", category: "Push")

        // New token from APNs — mark as not yet registered with server
        if deviceToken != tokenString {
            isRegisteredWithServer = false
        }
        self.deviceToken = tokenString

        // Register with backend server (may fail if user not authenticated yet)
        await registerWithServer(tokenString)

        // APNs delivered a token → authorization is confirmed. Set isPushEnabled directly
        // instead of calling checkAuthorizationStatus(), which would call
        // registerForRemoteNotifications() again and create an infinite loop:
        // registerDeviceToken → checkAuthorizationStatus → registerForRemoteNotifications
        // → APNs callback → registerDeviceToken → …
        isPushEnabled = true
    }
    
    /// Unregister device token (e.g., on logout)
    func unregisterDeviceToken() async {
        guard let token = deviceToken else {
            Log.debug("No device token to unregister", category: "Push")
            return
        }
        
        Log.info("Unregistering device token", category: "Push")
        
        // Unregister from server
        await unregisterFromServer(token)
        
        // Clear local token
        self.deviceToken = nil
        self.isPushEnabled = false
        self.isRegisteredWithServer = false
    }
    
    /// The account went away from this device. The APNs token belongs to the install and stays;
    /// its registration belonged to that account, and the server deleted the row with it.
    ///
    /// Without this the flag stayed true from the previous account, so a new one registered in
    /// the same process never sent its token — `ensureTokenRegistered` and the session observer
    /// both skip a registered token — and got no pushes until the app was relaunched. Build 712,
    /// 2026-10-05: account deleted and registered again, first token registration only after a
    /// relaunch.
    func forgetServerRegistration() {
        isRegisteredWithServer = false
    }

    /// Handle failed registration
    func handleRegistrationError(_ error: Error) {
        Log.error("Failed to register for remote notifications: \(error)", category: "Push")
        isPushEnabled = false
    }
    
    // MARK: - Server Communication

    /// Public entry point: ensure the current token is registered with the server.
    /// Call this after login and on every foreground transition so the DB record is
    /// always current even if a previous attempt failed or the server DB was cleared.
    func ensureTokenRegistered() async {
        // If we don't have a token yet, ask APNs for one.
        // APNs will call didRegisterForRemoteNotificationsWithDeviceToken which
        // calls registerDeviceToken(_:) → registerWithServer.
        guard let token = deviceToken else {
            Log.info("ensureTokenRegistered — no token, requesting from APNs", category: "Push")
            await MainActor.run { UIApplication.shared.registerForRemoteNotifications() }
            return
        }
        // Token exists but not yet confirmed on server (e.g. previous attempt failed,
        // app reinstalled, or server DB was cleared).
        if !isRegisteredWithServer {
            Log.info("ensureTokenRegistered — token exists but not on server, retrying", category: "Push")
            await registerWithServer(token)
        }
    }

    /// Retry registering with the server if we have a token but haven't succeeded yet.
    /// Called whenever AuthSessionManager.sessionToken changes to non-nil.
    private func retryServerRegistrationIfNeeded() async {
        guard AuthSessionManager.shared.sessionToken != nil else { return }
        // userId must be present — the server requires x-user-id on this RPC.
        // If userId is still nil (e.g. race between token refresh and userId restore),
        // we'll be called again on the next sessionToken change once userId is set.
        guard AuthSessionManager.shared.currentUserId != nil else {
            Log.debug("Device token retry deferred — userId not yet available", category: "Push")
            return
        }
        guard let token = deviceToken, !isRegisteredWithServer else { return }
        Log.info("Retrying device token registration (session now available)", category: "Push")
        await registerWithServer(token)
    }
    
    /// Register device token with backend server
    private func registerWithServer(_ token: String) async {
        guard AuthSessionManager.shared.sessionToken != nil else {
            Log.info("Device token registration deferred — no session yet", category: "Push")
            return
        }
        // Registering without a device id is worse than not registering: the server keys
        // the row on the token instead of the device, so it becomes a duplicate that no
        // later per-device registration can replace, and it lives until APNs rejects it —
        // at which point the sender deletes tokens. Retried on the next foreground, which
        // re-registers unconditionally.
        guard KeychainManager.shared.loadDeviceID()?.isEmpty == false else {
            Log.info("Device token registration deferred — device id not available yet", category: "Push")
            return
        }
        for attempt in 0..<3 {
            do {
                Log.info("Registering device token with server", category: "Push")
                let response = try await NotificationServiceClient.shared.registerDeviceToken(token: token)
                isRegisteredWithServer = true
                Log.info("Device token registered with server: success=\(response.success)", category: "Push")
                return
            } catch {
                let shouldRetry = await TokenRegistrationRetry.shouldRetry(after: error, label: "Push")
                if shouldRetry && attempt < 2 {
                    let delay = Double(attempt + 1) * 2.0
                    Log.info("Push token registration failed (attempt \(attempt + 1)/3), retrying in \(Int(delay))s", category: "Push")
                    try? await Task.sleep(for: .seconds(delay))
                } else {
                    Log.error("Failed to register device token with server: \(error)", category: "Push")
                    return
                }
            }
        }
    }
    
    /// Unregister device token from backend server
    private func unregisterFromServer(_ token: String) async {
        do {
            Log.info("Unregistering device token from server", category: "Push")
            
            try await NotificationServiceClient.shared.unregisterDeviceToken(token: token)
            
            Log.info("Device token unregistered from server", category: "Push")
            
        } catch {
            Log.error("Failed to unregister device token from server: \(error)", category: "Push")
        }
    }
}

// MARK: - UNUserNotificationCenterDelegate

extension PushNotificationManager: UNUserNotificationCenterDelegate {
    
    /// Handle notification when app is in foreground.
    ///
    ///   - Silent push (content-available only)   → suppress (app handles it)
    ///   - APNs alert push ("New message" by key) → suppress; the same push's content-available
    ///                                              fetch, or the live stream, delivers the
    ///                                              message and decides on a banner itself
    ///   - Local notification (from our own code)  → show as-is
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let userInfo = notification.request.content.userInfo
        let aps = userInfo["aps"] as? [AnyHashable: Any]
        let construct = userInfo["construct"] as? [AnyHashable: Any]

        // Silent push — wake the app but don't show a banner; our
        // didReceiveRemoteNotification handler fetches messages and posts
        // its own local notification.
        if aps?["content-available"] as? Int == 1 && aps?["alert"] == nil {
            Log.debug("Silent push received in foreground — suppressed", category: "Push")
            completionHandler([])
            return
        }

        // APNs alert push (UNPushNotificationTrigger). On screen the app knows better than the
        // generic banner: the message reaches MessageRouter, which skips the banner when its
        // chat is open. Posting one here as well gave two for every message.
        if notification.request.trigger is UNPushNotificationTrigger {
            Log.debug("APNs alert push in foreground (\(construct?["type"] as? String ?? "?")) — suppressed", category: "Push")
            completionHandler([])
            return
        }

        // Local notification (scheduled by our own code) — show it.
        Log.debug("Local notification in foreground — showing", category: "Push")
        if #available(iOS 14.0, *) {
            completionHandler([.banner, .sound, .badge])
        } else {
            completionHandler([.alert, .sound, .badge])
        }
    }
    
    /// Handle notification tap
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        Log.info("User tapped notification", category: "Push")
        
        let userInfo = response.notification.request.content.userInfo
        
        if let conversationId = userInfo["conversation_id"] as? String {
            Log.info("Opening conversation: \(conversationId)", category: "Push")
            Task { @MainActor in
                if let appDelegate = UIApplication.shared.delegate as? AppDelegate {
                    appDelegate.deepLinkHandler.deepLink = .openChat(chatId: conversationId)
                }
            }
        }
        
        completionHandler()
    }
}

// MARK: - UNAuthorizationStatus Extension

/// Whether a token registration that threw is worth another try — shared by the APNs and the VoIP
/// token, which until 2026-10-18 each carried a copy that knew only `unavailable` and
/// `deadlineExceeded` (TODO 166).
enum TokenRegistrationRetry {
    /// With VEIL `on`, the launch registers before the tunnel is up and got `VeilTunnelNotUp`;
    /// nothing tried again until the next launch (build 745, twice in one evening). Now it waits
    /// for the route, as an upload does, and then tries. Any other failure of the path — our own
    /// deadline, a client stopped by a route change — is retried; a session mid device-auth is
    /// waited for. A server's refusal is not.
    static func shouldRetry(
        after error: Error,
        label: String,
        waitForRoute: () async -> Bool = { await VeilTunnelWait.untilRouted() },
        waitForSession: () async -> Bool = {
            for _ in 0..<12 {
                if AuthSessionManager.shared.isSessionValid { return true }
                try? await Task.sleep(for: .milliseconds(250))
            }
            return AuthSessionManager.shared.isSessionValid
        }
    ) async -> Bool {
        if error is VeilTunnelNotUp {
            Log.info("\(label) token registration: waiting for the VEIL tunnel", category: label)
            return await waitForRoute()
        }
        if let rpcError = error as? RPCError, rpcError.code == .unauthenticated {
            // Session may be mid device-auth after a dead refresh — wait briefly for a valid token
            // (single-flight DeviceAuthCoordinator) then retry.
            Log.info("\(label) register UNAUTH — waiting for session recovery", category: label)
            return await waitForSession()
        }
        return SendFailure.isRetryableTransport(error)
    }
}

#else
// macOS native app uses different push delivery mechanism (or polling via stream).
// PushNotificationManager is a no-op on macOS.
import Foundation
import UserNotifications

// Main-actor like the iOS class, so callers on both platforms are isolated the same way.
@MainActor
final class PushNotificationManager {
    static let shared = PushNotificationManager()
    private init() {}
    // On macOS, push is delivered via persistent gRPC MessageStream — no APNs needed.
    var isPushEnabled: Bool { true }
    var lastSilentPushDate: Date? { nil }
    var authorizationStatus: UNAuthorizationStatus { .authorized }
    var deviceToken: String? { nil }
    var isRegisteredWithServer: Bool { true }
    func registerIfNeeded() {}
    func updateToken(_ token: Data) {}
    func signalSilentPush() {}
    func ensureTokenRegistered() async {}
    func registerDeviceToken(_ tokenData: Data) async {}
    func unregisterDeviceToken() async {}
    func forgetServerRegistration() {}
    func handleRegistrationError(_ error: Error) {}
    func accountSignedIn() async {}
    func requestPermission() async -> Bool { true }
    func checkAuthorizationStatus() async {}
}
#endif

extension UNAuthorizationStatus {
    var description: String {
        switch self {
        case .notDetermined: return "notDetermined"
        case .denied: return "denied"
        case .authorized: return "authorized"
        case .provisional: return "provisional"
        case .ephemeral: return "ephemeral"
        @unknown default: return "unknown"
        }
    }
}
