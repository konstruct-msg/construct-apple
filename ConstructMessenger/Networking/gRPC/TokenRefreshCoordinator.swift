import Foundation
import GRPCCore

/// Serializes access-token renewals so multiple concurrent RPCs that hit `.unauthenticated`
/// don't stampede the server.
///
/// A renewal is a sign-in with the device key (`AuthenticateDevice`): refresh tokens are gone
/// (`decisions/access-renews-by-device-signature.md`). Until 2026-12-02 this presented the stored
/// refresh token to `RefreshToken`, which the server now always refuses, so every renewal cost a
/// refusal and then the sign-in; and the server dropping `RefreshToken` would have answered
/// `UNIMPLEMENTED`, which nothing here reads as "sign in" — the outage of server #202 again.
actor TokenRefreshCoordinator {
    static let shared = TokenRefreshCoordinator()

    /// Returns `true` when the server refused the renewal itself (the device's sign-in, or an
    /// old refresh token): not a lost race and not the network.
    /// Callers should wipe stored tokens and trigger device re-auth on `true`.
    /// On `false` the error is a transient network/connectivity failure and the
    /// existing tokens should be kept for the next retry.
    static func isRefreshTokenPermanentlyInvalid(_ error: Error) -> Bool {
        guard let rpc = error as? RPCError else { return false }
        switch rpc.code {
        case .unauthenticated, .permissionDenied:
            return true
        case .internalError:
            // Server returns internalError for "Refresh token was already used or revoked"
            let msg = rpc.message.lowercased()
            return msg.contains("revoked") || msg.contains("already used")
        default:
            return false
        }
    }

    /// Max number of VEIL relay rotations to attempt before honoring an auth rejection
    /// as real. A rejection forwarded by a VEIL relay can't be trusted (a hostile relay
    /// could forge it), so we rotate and retry on a clean relay — but only this many times.
    /// Past it, the rejection is treated as genuine (wipe + device re-auth) so a truly dead
    /// token recovers instead of churning the relay forever.
    static let maxSuspectRotations = 2

    /// A refresh refused because the server deactivated this device's row: the access token held
    /// here is still within its local lifetime, but it names a device that no longer exists.
    /// Until 2026-11-09 nothing read this, and every caller's race guard (`isSessionValid`) saw a
    /// valid session, so the device-auth answer that wipes it was never asked for: a device removed
    /// while closed kept its data until the token expired (todo 265). `.removed` is permanent, so
    /// it is never a lost refresh race. The same rule as the wipe itself, including "direct TLS
    /// only": a relay that forges it only gets a device re-auth, which still decides on its own.
    static func refusalEndsHeldSession(_ error: Error, overDirectTLS: Bool) -> Bool {
        AuthViewModel.isRemovedDevice(DeviceRefusalReading.refusal(of: error), overDirectTLS: overDirectTLS)
    }

    private let performRefresh: @Sendable () async throws -> Bool
    private let isDirectPath: @Sendable () -> Bool
    private let endHeldSession: @Sendable () async -> Void

    init(
        performRefresh: @escaping @Sendable () async throws -> Bool = { try await TokenRefreshCoordinator.renewWithDeviceKey() },
        isDirectPath: @escaping @Sendable () -> Bool = { GRPCChannelManager.shared.veilProxyPort() == nil },
        // Dropping the tokens wakes `AuthViewModel` (`isSessionInvalidated`), which authenticates
        // the device and wipes it on the server's answer — the one path that decides a wipe.
        endHeldSession: @escaping @Sendable () async -> Void = {
            await MainActor.run { AuthSessionManager.shared.invalidateTokensForReauth() }
        }
    ) {
        self.performRefresh = performRefresh
        self.isDirectPath = isDirectPath
        self.endHeldSession = endHeldSession
    }

    private var inFlight: Task<Bool, Error>?
    // Set when the server permanently rejects the token (revoked / already used).
    // Prevents redundant network requests from concurrent callers after the first rejection.
    // Cleared by resetInvalidation() when new tokens are saved.
    private var permanentlyInvalid = false
    // Consecutive auth rejections received over a VEIL relay. Bounds suspect-relay rotation
    // (see maxSuspectRotations). Reset on any successful token save via resetInvalidation().
    private var suspectRejectionCount = 0

    func resetInvalidation() {
        permanentlyInvalid = false
        suspectRejectionCount = 0
    }

    /// Records one auth rejection seen over a VEIL relay and returns the running count.
    func recordSuspectRejection() -> Int {
        suspectRejectionCount += 1
        return suspectRejectionCount
    }

    /// Renews the access token by signing in with the device key.
    /// - Returns: `true` if the renewal succeeded and tokens were updated; `false` when there is
    ///   no device key to sign with (the caller's device auth then says which: absent or unreadable).
    @discardableResult
    func refreshIfPossible() async throws -> Bool {
        if permanentlyInvalid { return false }

        // Join an in-flight refresh if one is already running. The task is shared
        // by all concurrent callers so each gets the same success/failure outcome.
        if let inFlight {
            return try await inFlight.value
        }

        // Create + register the task synchronously, *before* any await. Otherwise a
        // second caller arriving at this actor during the suspension would also see
        // inFlight == nil and launch a parallel refresh — both would race on the
        // same stored refresh token and one would be rejected as "already used".
        let task = Task<Bool, Error> { [performRefresh, isDirectPath, endHeldSession] in
            let directBefore = isDirectPath()
            do {
                return try await performRefresh()
            } catch {
                // Inside the shared task, so the session is gone before any caller — this one or
                // one that joined — reaches its race guard.
                if Self.refusalEndsHeldSession(error, overDirectTLS: directBefore && isDirectPath()) {
                    Log.error("Refresh refused: the server removed this device — dropping the held session", category: "Auth")
                    await endHeldSession()
                }
                throw error
            }
        }
        inFlight = task

        defer { inFlight = nil }
        do {
            let ok = try await task.value
            // A successful refresh un-poisons any latched invalidation and clears the
            // suspect-rotation budget — the token is demonstrably good again.
            if ok {
                permanentlyInvalid = false
                suspectRejectionCount = 0
            }
            return ok
        } catch {
            if TokenRefreshCoordinator.isRefreshTokenPermanentlyInvalid(error) {
                permanentlyInvalid = true
            }
            throw error
        }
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


/// What a scheduled refresh does with its result. A pure decision so the rule "a failed refresh
/// never signs out" is a test, not a comment (`TokenRefreshOutcomeTests`).
enum TokenRefreshOutcome: Equatable {
    case refreshed
    /// The server refused the refresh token (revoked / already used / unauthenticated).
    case refused
    /// Network, timeout, relay — the token may still be good.
    case transient

    enum Action: Equatable {
        case reschedule
        case retry(after: TimeInterval)
        /// Sign the device in again with its own key: same identity, nothing wiped.
        case reauthenticateDevice
    }

    static let transientRetryDelay: TimeInterval = 60

    var action: Action {
        switch self {
        case .refreshed: return .reschedule
        case .transient: return .retry(after: Self.transientRetryDelay)
        case .refused: return .reauthenticateDevice
        }
    }
}
