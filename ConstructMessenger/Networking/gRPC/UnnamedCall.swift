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
    /// All tries, those the app cut itself included.
    static let tries = 3

    /// Runs `call` on the connection `lease` hands out, again on a fresh one when it fails.
    ///
    /// Many calls share the connection, and it fails them all at once. The first to notice replaces
    /// it and reports the failure; the rest only go again. Until 2026-12-10 each replaced whatever
    /// was held, so eight downloads cut one another's new connections, and each reported that as
    /// the path's failure: a front that worked was demoted within a second (todo 402).
    ///
    /// - Parameters:
    ///   - answered: the server answered, so the connection works and asking again gets the same.
    ///   - report: how it ended, nil for success. Not called for a failure that says nothing about
    ///     the path: the connection was already replaced, or the caller gave up.
    static func run<Route, Result>(
        on channel: RoutedChannel,
        isolation: isolated (any Actor)? = #isolation,
        lease: () throws -> RoutedChannel.Lease,
        route: () async -> Route,
        answered: (Error, Route) -> Bool,
        report: (Route, Error?) async -> Void,
        call: (RoutedChannel.Client) async throws -> Result
    ) async throws -> Result {
        var failed = 0
        var tried = 0
        while true {
            let lease = try lease()
            let route = await route()
            do {
                let result = try await call(lease.client)
                await report(route, nil)
                return result
            } catch {
                if Task.isCancelled { throw error }
                if answered(error, route) {
                    await report(route, error)
                    throw error
                }
                // Before the report: while it is awaited the other calls fail too.
                if channel.drop(ifGeneration: lease.generation) {
                    failed += 1
                    await report(route, error)
                }
                tried += 1
                if failed == pathFailures || tried == tries { throw error }
            }
        }
    }
}
