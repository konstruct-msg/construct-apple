//
//  FrontRace.swift
//  Construct Messenger
//
//  Dials fronts until one comes up. Which is dialled, when, and for how long is the core's rule
//  (`nextFrontDial`): the next front starts beside the last after a second of silence, and the
//  first handshake wins. This runs the dials and lets the losers go. One front alone is a race too:
//  a second connection beside a silent first.
//
//  Until 2026-12-20 fronts were dialled one after another, and with the first one down every start
//  took 13 s more (decisions/the-next-front-does-not-wait-for-the-last.md).
//

import Foundation

struct FrontRace<Value: Sendable>: Sendable {

    /// `won`: the front that came up, with `value`. Else `error` is why the last one tried did not.
    struct Outcome: Sendable {
        let won: String?
        let value: Value?
        let results: [FrontResult]
        let error: (any Error)?
    }

    private enum Step: Sendable {
        case ended(Int, Result<Value, any Error>)
        case woke
    }

    /// A native handshake. It gives up after the timeout, or as soon as its task is cancelled.
    let native: @Sendable (_ address: String, _ timeout: Duration) async throws -> Value
    /// rustls to this front; it bounds itself. Throws when it did not come up.
    var fallback: @Sendable (_ address: String) async throws -> Value = { _ in throw NoFallback() }
    /// A dial that came up although another had won, or the race was cancelled.
    let discard: @Sendable (Value) -> Void
    /// Tests run the core's seconds faster.
    var speed: Int64 = 1

    /// Until a front came up or all failed. Throws only `CancellationError`.
    func run(_ order: [String]) async throws -> Outcome {
        let began = ContinuousClock.now
        func nowMs() -> Int64 {
            let passed = (ContinuousClock.now - began).components
            return (passed.seconds * 1_000_000 + passed.attoseconds / 1_000_000_000_000) * speed / 1_000
        }

        let outcome: Outcome? = await withTaskGroup(of: Step.self) { group in
            var dials: [FrontDial] = []
            var lastError: (any Error)?
            var wakesAt: Int64?
            var outcome: Outcome?

            race: while !Task.isCancelled {
                switch nextFrontDial(order: order, dials: dials, nowMs: nowMs()) {
                case .native(let address, let timeoutMs):
                    let index = dials.count
                    let timeout = Duration.milliseconds(Int64(timeoutMs) / speed)
                    dials.append(FrontDial(address: address, way: .native, startedMs: nowMs(), ended: nil))
                    group.addTask { .ended(index, await Self.result { try await native(address, timeout) }) }
                    continue
                case .fallback(let address):
                    let index = dials.count
                    dials.append(FrontDial(address: address, way: .fallback, startedMs: nowMs(), ended: nil))
                    group.addTask { .ended(index, await Self.result { try await fallback(address) }) }
                    continue
                case .wait(let untilMs):
                    if let untilMs, untilMs != wakesAt {
                        wakesAt = untilMs
                        // Rounded up: woken a moment early, the rule would only say to wait again.
                        let pause = Duration.milliseconds((max(0, untilMs - nowMs()) + speed - 1) / speed)
                        group.addTask { try? await Task.sleep(for: pause); return .woke }
                    }
                case .allFailed:
                    outcome = Outcome(
                        won: nil, value: nil, results: frontDialResults(dials: dials, won: nil, nowMs: nowMs()), error: lastError
                    )
                    break race
                }

                guard let step = await group.next() else { break }
                guard case .ended(let index, let result) = step else { wakesAt = nil; continue }
                switch result {
                case .success(let value):
                    let won = dials[index].address
                    outcome = Outcome(
                        won: won, value: value, results: frontDialResults(dials: dials, won: won, nowMs: nowMs()), error: nil
                    )
                    break race
                case .failure(let error):
                    dials[index].ended = Self.end(error)
                    lastError = error
                }
            }

            group.cancelAll()
            for await step in group {
                if case .ended(_, .success(let late)) = step { discard(late) }
            }
            return outcome
        }
        guard let outcome else { throw CancellationError() }
        return outcome
    }

    private static func result(_ dial: () async throws -> Value) async -> Result<Value, any Error> {
        do { return .success(try await dial()) } catch { return .failure(error) }
    }

    /// rustls would meet the same key, so the core must know it from any other failure.
    private static func end(_ error: any Error) -> FrontDialEnd {
        if case VeilFrontExternalDialer.DialError.pinMismatch = error { return .anotherKey }
        return .failed
    }
}

private struct NoFallback: Error {}
