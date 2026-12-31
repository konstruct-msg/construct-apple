import Foundation
import GRPCCore

/// Renews the access token: a sign-in with the device key (`AuthenticateDevice`), the only renewal
/// there is (`decisions/access-renews-by-device-signature.md`). Whether a refusal starts one, joins
/// the one running, finds the token already replaced, or holds, is the core's `access_renewal` rule
/// (`AccessRenewal`), the same on Android and construct-client; this actor does what it says.
///
/// Until 0.85.0 iOS wrote that rule itself, and differently: every refused call signed in again
/// with no pause, and a refused sign-in dropped the tokens and signed in a second time through
/// `DeviceAuthCoordinator`. Now a refused sign-in keeps the tokens (Android's behaviour, the one
/// todo 173 and 174 shaped): the next one is a minute later on the same route, or at once on a new
/// one. Only a refusal that removes the device ends the held session.
actor TokenRefreshCoordinator {
    static let shared = TokenRefreshCoordinator()

    /// What asking for a renewal came to, for the caller.
    enum Answer: Equatable, Sendable {
        /// A token other than the refused one is held now: call again with it.
        case renewed
        /// No new token: a sign-in on this route less than a minute ago, or one that got nothing.
        /// The tokens held stay; the failure stands.
        case notRenewed
        /// No device key to sign with. The device auth says which — absent or unreadable.
        case noDeviceKey
    }

    /// A sign-in the server refused (as opposed to one that never reached it). Over VEIL it may
    /// be the relay's: the caller rotates it, and a new route may sign in at once.
    static func isRefusal(_ error: Error) -> Bool {
        guard let rpc = error as? RPCError else { return false }
        return rpc.code == .unauthenticated || rpc.code == .permissionDenied
    }

    /// A sign-in refused because the server deactivated this device's row: the access token held
    /// here is still within its local lifetime, but it names a device that no longer exists.
    /// Until 2026-11-09 nothing read this, and every caller's race guard (`isSessionValid`) saw a
    /// valid session, so the device-auth answer that wipes it was never asked for: a device removed
    /// while closed kept its data until the token expired (todo 265). `.removed` is permanent. The
    /// same rule as the wipe itself, including "direct TLS only": a relay that forges it only gets
    /// a device re-auth, which still decides on its own.
    static func refusalEndsHeldSession(_ error: Error, overDirectTLS: Bool) -> Bool {
        AuthViewModel.isRemovedDevice(DeviceRefusalReading.refusal(of: error), overDirectTLS: overDirectTLS)
    }

    private let performRefresh: @Sendable () async throws -> Bool
    private let isDirectPath: @Sendable () -> Bool
    private let endHeldSession: @Sendable () async -> Void
    private let heldToken: @Sendable () -> String?
    private let route: @Sendable () -> UInt64
    private let nowMs: @Sendable () -> Int64

    init(
        performRefresh: @escaping @Sendable () async throws -> Bool = { try await TokenRefreshCoordinator.renewWithDeviceKey() },
        isDirectPath: @escaping @Sendable () -> Bool = { GRPCChannelManager.shared.veilProxyPort() == nil },
        // Dropping the tokens wakes `AuthViewModel` (`isSessionInvalidated`), which authenticates
        // the device and wipes it on the server's answer — the one path that decides a wipe.
        endHeldSession: @escaping @Sendable () async -> Void = {
            await MainActor.run { AuthSessionManager.shared.invalidateTokensForReauth() }
        },
        // The token calls carry (`AuthInterceptor` reads the same cache), not a copy of it: the one
        // a refusal names.
        heldToken: @escaping @Sendable () -> String? = { GRPCAuthCache.shared.snapshot.token },
        // Changes when the path does (VEIL up, the channel rebuilt): a new chance at once.
        route: @escaping @Sendable () -> UInt64 = { GRPCChannelManager.shared.captureConnectionGeneration() },
        nowMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.performRefresh = performRefresh
        self.isDirectPath = isDirectPath
        self.endHeldSession = endHeldSession
        self.heldToken = heldToken
        self.route = route
        self.nowMs = nowMs
    }

    private let renewal = AccessRenewal()
    /// The running sign-in, shared by every caller that joins it.
    private var inFlight: Task<Bool, Error>?

    /// A call the server refused for `refused` — the token it carried — asks for another.
    /// Throws the sign-in's own error, so callers still tell the network from a refusal.
    func renew(refused: String?) async throws -> Answer {
        // No token, nothing to renew: signing in without a session is the device auth's.
        guard let refused else { return .notRenewed }
        let ask = renewal.ask(heldIsTheRefused: heldToken() == refused, nowMs: nowMs(), route: route())
        switch ask {
        case .alreadyReplaced:
            return .renewed
        case .hold:
            Log.info("Token refused within a minute of a sign-in on this route — held", category: "Auth")
            return .notRenewed
        case .join:
            // Running is set only together with `inFlight`, inside this actor.
            guard let inFlight else { return .notRenewed }
            return try await inFlight.value ? .renewed : .noDeviceKey
        case .start:
            let task = Task<Bool, Error> { [performRefresh, isDirectPath, endHeldSession] in
                let directBefore = isDirectPath()
                do {
                    return try await performRefresh()
                } catch {
                    // Inside the shared task, so the session is gone before any caller — this one
                    // or one that joined — acts on the answer.
                    if Self.refusalEndsHeldSession(error, overDirectTLS: directBefore && isDirectPath()) {
                        Log.error("Sign-in refused: the server removed this device — dropping the held session", category: "Auth")
                        await endHeldSession()
                    }
                    throw error
                }
            }
            // Set before any await: a caller arriving while this one waits must find it.
            inFlight = task
            defer {
                inFlight = nil
                renewal.landed()
            }
            return try await task.value ? .renewed : .noDeviceKey
        }
    }

    /// The held token is due (the timer, the launch): renew it.
    func renewHeld() async throws -> Answer {
        try await renew(refused: heldToken())
    }

    /// The device's sign-in, which saves the new tokens. `false` when there is no key to sign with.
    /// A refusal is the RPC's own error, so `refusalEndsHeldSession` still reads a removed device.
    static func renewWithDeviceKey() async throws -> Bool {
        do {
            _ = try await DeviceAuthCoordinator.signInWithDeviceKey()
        } catch is DeviceAuthCoordinator.SignInUnavailable {
            return false
        }
        return await MainActor.run {
            AuthSessionManager.shared.sessionToken != nil && AuthSessionManager.shared.isSessionValid
        }
    }
}
