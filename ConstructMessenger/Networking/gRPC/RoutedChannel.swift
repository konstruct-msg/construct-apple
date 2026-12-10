//
//  RoutedChannel.swift
//  Construct Messenger
//
//  One persistent gRPC connection, replaced when the route changes. The message and sealed-sender
//  connections predate it and keep their own copies of this in `GRPCChannelManager`.
//

import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2TransportServices

/// `@unchecked`: every field is read and written under `lock`.
final class RoutedChannel: @unchecked Sendable {
    typealias Client = GRPCClient<HTTP2ClientTransport.TransportServices>

    private struct Held {
        let client: Client
        let task: Task<Void, Never>
        /// Routing identity — `TransportRoutingKey`.
        let key: String
    }

    private let lock = NSLock()
    private var held: Held?
    private var _generation: UInt64 = 0
    private let name: String

    init(name: String) { self.name = name }

    /// Bumped whenever the connection is replaced: a call that fails after it moved was cut by the
    /// switch and says nothing about the path.
    var generation: UInt64 { lock.withLock { _generation } }

    /// The connection for `key`, made by `make` when there is none or the route has moved.
    func client(key: String, make: () throws -> Client) rethrows -> Client {
        lock.lock()
        defer { lock.unlock() }
        if let held, held.key == key, !held.task.isCancelled { return held.client }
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
        held = Held(client: client, task: task, key: key)
        return client
    }

    /// No new call on the connection held; what is under way on it finishes. Never `task.cancel()`:
    /// see `GRPCChannelManager.invalidatePersistentClient`.
    func drop() {
        lock.withLock { dropLocked() }
    }

    private func drop(ifGeneration gen: UInt64) {
        lock.withLock { if _generation == gen { dropLocked() } }
    }

    private func dropLocked() {
        held?.client.beginGracefulShutdown()
        held = nil
        _generation &+= 1
    }
}
