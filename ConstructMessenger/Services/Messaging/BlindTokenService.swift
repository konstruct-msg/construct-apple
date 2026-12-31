//
//  BlindTokenService.swift
//  Construct Messenger
//
//  Privacy Pass issuance. When to ask the issuer is the core's rule (`TokenIssuance`,
//  construct-docs todo 378, B2), the same on Android and construct-client; a batch is the core's
//  (`TokenBatch`), and so is the check of the issuer's answer against the pinned key
//  (`TokenWalletService.deposit`). Here: the `IssueTokens` call and the waiting.
//
//  A token goes with every sealed envelope that carries no credential, so the wallet is a bank
//  kept toward the core's target, topped up after every spend, paced between successful batches,
//  and held back only when the issuer refuses.
//

import Foundation
import GRPCCore

extension PrivacyPassOutcome {
    /// For the DEBUG Diagnostics screen: an empty wallet is diagnosable instead of silent.
    var diagnosticLabel: String {
        switch self {
        case .issued(let n): return "ok(\(n))"
        case .disabled:
            // UNAVAILABLE "token issuance not configured": identity-service has no
            // TOKEN_ISSUER_KEY in this environment.
            return "server issuance disabled"
        case .rateLimited: return "hourly cap"
        case .unauthenticated: return "unauthenticated"
        case .rejected: return "issuer-key/verify rejected"
        case .transport: return "transport error"
        }
    }
}

@MainActor
final class BlindTokenService {
    static let shared = BlindTokenService()

    private let issuance = TokenIssuance()
    private static let tokenWaitPollMs: UInt64 = 40

    /// Result + timestamp of the most recent issuance attempt (for DEBUG Diagnostics).
    private(set) var lastOutcome: PrivacyPassOutcome?
    private(set) var lastOutcomeDate: Date?

    private init() {}

    private var balance: UInt32 { UInt32(TokenWalletService.shared.balance) }
    private var nowMs: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    // MARK: - Public API

    /// One batch, unless one is running or the core's gate holds it.
    func replenish() async {
        let balance = balance
        guard issuance.claim(balance: balance, nowMs: nowMs) == .start else { return }
        await perform(count: privacyPassBatchSize(balance: balance))
    }

    /// Give a send that needs a token the chance to have one, for at most the core's wait.
    ///
    /// The send path used to read the wallet once and step over an empty one, so a burst that
    /// outran issuance sent token-less past a batch that was already in flight — 93 of 271 sealed
    /// sends in one hour of the 2026-08-04 run. Never waits on an issuer back-off: the server
    /// already answered.
    @discardableResult
    func ensureTokenAvailable() async -> Bool {
        if TokenWalletService.shared.balance > 0 { return true }
        let balance = balance
        switch issuance.claim(balance: balance, nowMs: nowMs) {
        case .start:
            // Claimed before the await: a second send in the same burst waits for this batch.
            Task { [weak self] in await self?.perform(count: privacyPassBatchSize(balance: balance)) }
        case .waitForInFlight:
            break
        case .blockedByBackoff, .blockedByPacing, .banked:
            PerformanceMetrics.shared.record(.tokenWalletWait, label: "backoff")
            return false
        }
        let deadline = Date().addingTimeInterval(TimeInterval(privacyPassTokenWaitMs()) / 1000)
        while issuance.isInFlight(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(Self.tokenWaitPollMs))
        }
        let served = TokenWalletService.shared.balance > 0
        PerformanceMetrics.shared.record(.tokenWalletWait, label: served ? "served" : "timeout")
        return served
    }

    /// The server just refused an envelope's payment: whatever pacing or back-off is held is
    /// stale by definition. The core clears both, and a batch is pulled so the one sealed retry
    /// has a token.
    func forceReplenish() async {
        issuance.force()
        await replenish()
    }

    /// After a spend: chase the bank. Cheap — the core's gate answers `.banked` above it.
    func topUpIfLow() async {
        await replenish()
    }

    /// At launch, registration and on every foreground: a cold wallet fills toward the bank in as
    /// many batches as it has room for, a low one pulls one batch at the usual pace, a banked one
    /// nothing.
    func bootstrapInitialBatch() async {
        switch issuance.bootstrap(balance: balance, nowMs: nowMs) {
        case .skip:
            return
        case .bank:
            await replenish()
        case .coldStart(let batches):
            Log.info("BlindToken: cold start (wallet=\(balance), up to \(batches) batch(es))", category: "BlindToken")
            for _ in 0..<batches {
                guard !issuance.isInFlight() else { return }
                let before = balance
                issuance.coldBatch()
                await perform(count: privacyPassBatchSize(balance: before))
                if !privacyPassColdFillContinues(before: before, after: balance) { return }
            }
        }
    }

    // MARK: - The batch

    /// The core has marked a batch in flight; it ends, whatever happens, with `ended`.
    private func perform(count n: UInt32) async {
        var outcome = PrivacyPassOutcome.transport
        defer {
            issuance.ended(outcome: outcome, nowMs: nowMs)
            lastOutcome = outcome
            lastOutcomeDate = Date()
        }
        do {
            let batch = TokenBatch(count: n)
            let response = try await AuthServiceClient.shared.issueTokens(blindedPoints: batch.blindedPoints())
            let issued = try TokenWalletService.shared.deposit(
                batch: batch,
                evaluated: response.evaluatedPoints,
                serverPubkey: response.serverPubkey,
                dleqProof: response.dleqProof,
                keyVersion: response.issuerKeyVersion
            )
            outcome = .issued(count: UInt32(issued))
        } catch {
            outcome = Self.outcome(of: error)
            Log.error("BlindToken: issuance failed [\(outcome.diagnosticLabel)] — \(error)", category: "BlindToken")
        }
    }

    /// What a failed issuance was, as the core reads it: its refusal of the answer, or the
    /// status. The raw `RPCError` propagates from `GRPCCallExecutor`; anything else is transport.
    nonisolated static func outcome(of error: Error) -> PrivacyPassOutcome {
        if error is TokenBatchError { return .rejected }
        guard let rpc = error as? RPCError else { return privacyPassOutcomeOfStatus(status: nil, message: "") }
        return privacyPassOutcomeOfStatus(status: UInt32(rpc.code.rawValue), message: rpc.message)
    }
}
