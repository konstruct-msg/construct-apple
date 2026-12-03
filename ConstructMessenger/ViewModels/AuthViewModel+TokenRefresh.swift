//
//  AuthViewModel+TokenRefresh.swift
//  Construct Messenger
//
//  Part of AuthViewModel: access-token refresh scheduling and the timer-driven refresh.
//

import Foundation
import CoreData
import GRPCCore
#if canImport(UIKit)
import UIKit
#endif

extension AuthViewModel {
    // FIXED: Monitor token expiration (single scheduled refresh)
    func startTokenRefreshMonitoring() {
        scheduleTokenRefresh()
    }

    /// Wake when the core says the held token is due (`accessRenewInSecs`: five minutes before
    /// its expiry, at once when that is past).
    func scheduleTokenRefresh() {
        tokenRefreshTimer?.invalidate()

        guard isAuthenticated else { return }
        guard let expiresAt = AuthSessionManager.shared.sessionExpires else { return }
        let timerExpiresAt = Int64(expiresAt.timeIntervalSince1970)
        let inSecs = accessRenewInSecs(expiresAt: timerExpiresAt, now: Int64(Date().timeIntervalSince1970))

        tokenRefreshTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(inSecs), repeats: false) { [weak self] _ in
            Task { @MainActor in
                // A sign-in since (a refused call's) replaced the token this timer was for: wake
                // for the one held now instead.
                let held = AuthSessionManager.shared.sessionExpires.map { Int64($0.timeIntervalSince1970) }
                guard accessTimerIsForHeldToken(timerExpiresAt: timerExpiresAt, heldExpiresAt: held) else {
                    self?.scheduleTokenRefresh()
                    return
                }
                Log.info("Token refresh timer fired", category: "Auth")
                await self?.refreshAccessToken()
            }
        }
    }

    /// The timer's renewal, through the coordinator like every other one: until 2026-10-16 this
    /// called `refreshToken` itself, and on 2026-10-15 it fired in the same second as the
    /// foreground restore's refresh; the loser's rejection ran `handleSessionExpired`, which wiped
    /// the session *and the stream cursor*, and the stream replayed the whole backlog.
    ///
    /// A failure here never signs out: the tokens stay, and the next try is when the core's
    /// `accessNextRenewalInSecs` says. A device the server removed is ended inside the
    /// coordinator; one with no key to sign with goes to the device auth.
    func refreshAccessToken() async {
        let answer: TokenRefreshCoordinator.Answer
        do {
            answer = try await TokenRefreshCoordinator.shared.renewHeld()
        } catch {
            Log.error("Token renewal failed: \(error.localizedDescription)", category: "Auth")
            answer = .notRenewed
        }
        switch answer {
        case .renewed:
            Log.info("Access token renewed (timer)", category: "Auth")
            scheduleTokenRefresh()
        case .notRenewed:
            // Signed out meanwhile (a removed device ends the session): nothing to renew.
            guard isAuthenticated, AuthSessionManager.shared.sessionToken != nil else { return }
            guard let after = accessNextRenewalInSecs(outcome: .failed, now: Int64(Date().timeIntervalSince1970)) else { return }
            Log.info("Token renewal will retry in \(after)s; tokens kept", category: "Auth")
            tokenRefreshTimer?.invalidate()
            tokenRefreshTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(after), repeats: false) { [weak self] _ in
                Task { @MainActor in await self?.refreshAccessToken() }
            }
        case .noDeviceKey:
            Log.info("No device key to renew with — authenticating the device (no sign-out)", category: "Auth")
            await restoreOrAuthenticateDevice()
        }
    }
}
