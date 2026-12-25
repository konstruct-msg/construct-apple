//
//  RoutedChannel.swift
//  Construct Messenger
//
//  One persistent gRPC connection, replaced when the route changes. The message connection predates
//  it and keeps its own copy of this in `GRPCChannelManager`.
//

import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2TransportServices
import os

/// `@unchecked`: every field is read and written under `lock`.
final class RoutedChannel: @unchecked Sendable {
    typealias Client = GRPCClient<HTTP2ClientTransport.TransportServices>

    /// The connection as one call took it: which one it was is known when the call fails.
    struct Lease: Sendable {
        let client: Client
        let generation: UInt64
        let answers: Answers
    }

    /// When one connection last answered. A call keeps its own connection's, so one opened in its
    /// place is not taken for it.
    final class Answers: Sendable {
        private let last = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)

        func note() { last.withLock { $0 = .now } }

        /// How long nothing has come; nil when nothing ever did.
        var quiet: Duration? { last.withLock { $0 }.map { $0.duration(to: .now) } }
    }

    private struct Held {
        let client: Client
        let task: Task<Void, Never>
        /// Routing identity — `TransportRoutingKey`.
        let key: String
        let answers: Answers
    }

    private let lock = NSLock()
    private var held: Held?
    private var _generation: UInt64 = 0
    private let name: String

    init(name: String) { self.name = name }

    /// Bumped whenever the connection is replaced: a call that fails after it moved was cut by the
    /// switch and says nothing about the path.
    var generation: UInt64 { lock.withLock { _generation } }

    /// Whether `client` is still the one new calls get. False once the route moved or the connection
    /// was given up: a call under way on it goes on alone.
    func holds(_ client: Client) -> Bool { lock.withLock { held?.client === client } }

    /// The server answered on `client` in the middle of a call.
    func noteAnswer(on client: Client) {
        lock.withLock { held?.client === client ? held?.answers : nil }?.note()
    }

    /// The connection for `key`, made by `make` when there is none or the route has moved.
    func client(key: String, make: () throws -> Client) rethrows -> Client {
        try lease(key: key, make: make).client
    }

    /// `client(key:make:)` with the generation it belongs to, read under the same lock.
    func lease(key: String, make: () throws -> Client) rethrows -> Lease {
        lock.lock()
        defer { lock.unlock() }
        if let held, held.key == key, !held.task.isCancelled {
            return Lease(client: held.client, generation: _generation, answers: held.answers)
        }
        dropLocked()
        let gen = _generation
        let client = try make()
        let task = Task.detached { [weak self, name] in
            // Dropped before it ran: `runConnections()` on a stopped client throws.
            guard let self, self.generation == gen else { return }
            do {
                try await client.runConnections()
            } catch is CancellationError {
            } catch {
                Log.error("\(name) gRPC connection closed: \(error)", category: "GRPCChannel")
                self.drop(ifGeneration: gen)
            }
        }
        let answers = Answers()
        held = Held(client: client, task: task, key: key, answers: answers)
        Log.debug("\(name) gRPC connection created (key=\(key) gen=\(gen))", category: "GRPCChannel")
        return Lease(client: client, generation: gen, answers: answers)
    }

    /// No new call on the connection held; what is under way on it finishes. Never `task.cancel()`:
    /// see `GRPCChannelManager.invalidatePersistentClient`.
    func drop() {
        lock.withLock { dropLocked() }
    }

    /// `drop()` by a call that failed on the connection of `gen`. False when that one is already
    /// gone: what is held now is another, and nothing is known against it.
    @discardableResult
    func drop(ifGeneration gen: UInt64) -> Bool {
        lock.withLock {
            guard _generation == gen else { return false }
            dropLocked()
            return true
        }
    }

    private func dropLocked() {
        held?.client.beginGracefulShutdown()
        held = nil
        _generation &+= 1
    }
}
