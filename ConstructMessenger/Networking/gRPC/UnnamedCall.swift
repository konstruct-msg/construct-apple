//
//  UnnamedCall.swift
//  Construct Messenger
//
//  One call over a connection that carries no token (`GRPCChannelManager.performSealedRPC`), apart
//  from the network: which failure is tried again, and which one the router hears of.
//

import Foundation

enum UnnamedCall {
    /// Times the path itself may fail one call.
    static let pathFailures = 2
    /// All tries, those the app cut itself included: a path that dies, the route leaving it, the
    /// front coming up, and the call on the front.
    static let tries = 4

    /// Runs `call` on the connection `lease` hands out, again on a fresh one when it fails.
    ///
    /// Many calls share the connection, and it fails them all at once. The first to notice replaces
    /// it and reports the failure; the rest only go again. Until 2026-12-10 each replaced whatever
    /// was held, so eight downloads cut one another's new connections, and each reported that as
    /// the path's failure: a front that worked was demoted within a second (todo 402).
    ///
    /// - Parameters:
    ///   - classify: what a failure says of the path.
    ///   - report: how it ended, nil for success; `wentSilent` when the connection did. Not called for a failure that says nothing about
    ///     the path: the connection was already replaced, or the caller gave up.
    static func run<Route, Result>(
        on channel: RoutedChannel,
        isolation: isolated (any Actor)? = #isolation,
        lease: () throws -> RoutedChannel.Lease,
        route: () async -> Route,
        classify: (Error, Route) -> RPCFailureKind,
        report: (Route, RPCFailureKind?) async -> Void,
        call: (RoutedChannel.Client) async throws -> Result
    ) async throws -> Result {
        var failed = 0
        var tried = 0
        while true {
            let lease = try lease()
            let route = await route()
            let started = ContinuousClock.now
            do {
                let result = try await call(lease.client)
                lease.answers.note()
                await report(route, nil)
                return result
            } catch {
                if Task.isCancelled { throw error }
                switch channel.end(of: lease, failed: classify(error, route), waited: started.duration(to: .now)) {
                case .answer(let kind):
                    await report(route, kind)
                    throw error
                case .death(let kind):
                    failed += 1
                    await report(route, kind)
                case .alreadyReplaced:
                    break
                }
                tried += 1
                if failed == pathFailures || tried == tries { throw error }
            }
        }
    }
}

/// What the failure of one call says of the connection it went over.
enum ConnectionEnd: Equatable {
    /// The server answered: the connection works.
    case answer(RPCFailureKind)
    /// The connection died, and this call is the first to notice: the router hears of it.
    case death(RPCFailureKind)
    /// Another call noticed first, or the route moved: nothing is known against what is held now.
    case alreadyReplaced
}

extension RoutedChannel {
    /// A call on `lease` failed after `waited`. A connection carries many calls and fails them all at
    /// once, so its death is counted once, by the call that replaces it — here, before anyone is
    /// told: while a report is awaited the other calls fail too.
    func end(of lease: Lease, failed kind: RPCFailureKind, waited: Duration) -> ConnectionEnd {
        if UnnamedCall.isAnswer(kind) {
            lease.answers.note()
            return .answer(kind)
        }
        let silent = UnnamedCall.wentSilent(kind, quiet: lease.answers.quiet, waited: waited)
        guard drop(ifGeneration: lease.generation) else { return .alreadyReplaced }
        return .death(silent ? .wentSilent : kind)
    }
}

extension UnnamedCall {
    /// The server answered — NOT_FOUND for expired media, a refused token: the connection works, and
    /// asking again gets the same. Until 2026-09-30 every failure replaced the connection, so a
    /// download that found its item expired tore down the one sends were using.
    static func isAnswer(_ kind: RPCFailureKind) -> Bool {
        switch kind {
        case .applicationError, .authRejected, .serverNotReady: return true
        default: return false
        }
    }

    /// The connection had answered and now carries nothing: a filter that freezes a connection
    /// looks like this (construct-docs todo 434). `quiet` is how long nothing has come on it, nil
    /// when nothing ever did; with others answered a moment ago it is one slow call. grpc-swift
    /// closes a connection whose ping went unanswered with the words it has for any close, so a
    /// call that failed sooner than a ping may wait was not cut by one.
    static func wentSilent(_ kind: RPCFailureKind, quiet: Duration?, waited: Duration) -> Bool {
        guard kind == .streamTimeout || kind == .transportUnknown, let quiet else { return false }
        return min(quiet, waited) >= .seconds(NetworkTiming.GRPC.keepaliveTimeoutSeconds)
    }
}
