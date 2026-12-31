//
//  HistoryNearbyChannel.swift
//  Construct Messenger
//
//  CTT1 v2 over the same Bonjour/TCP pipe the v1 backup uses. One connection per phase (K18):
//  the offering device advertises, sends the opening, reads the reply, streams CTH1; the new
//  device browses, verifies, replies, imports as records arrive. The frames, the checks and the
//  chunk stream are the core's (`HistorySender` / `HistoryReceiver`); the directory lookups are
//  HistoryChannel's. This file only moves bytes and orders the calls. No PIN: the discovery tag
//  is scope, the hybrid signatures and the QR pin are the authentication.
//

import CoreData
import Foundation
import Network

// MARK: - NWConnection as a byte pipe

/// The other device going silent ends a call after `silence`; the caller's cancellation, at once.
/// Either way whoever holds the transport closes it.
final class NWConnectionTransport: HistoryByteTransport, @unchecked Sendable {
    private let conn: NWConnection
    private let silence: Duration

    init(_ conn: NWConnection, silence: Duration = NetworkTiming.HistoryNearby.silence) {
        self.conn = conn
        self.silence = silence
    }

    /// Starts `conn` and waits until it carries bytes; one that does not is closed.
    static func opening(
        _ conn: NWConnection,
        on queue: DispatchQueue,
        within limit: Duration = NetworkTiming.HistoryNearby.connect
    ) async throws -> NWConnectionTransport {
        do {
            try await NearbyWait.within(limit) {
                try await NearbyWait.first { (ready: NearbyWait.Answer<Void>) in
                    conn.stateUpdateHandler = { state in
                        switch state {
                        case .ready: ready.yield(())
                        case .failed(let error): ready.finish(throwing: error)
                        // Nobody listens there any more, and the system does not ask again: between
                        // its two connections the other device takes a new port.
                        case .waiting(let error) where error == .posix(.ECONNREFUSED): ready.finish(throwing: error)
                        case .cancelled: ready.finish(throwing: NearbyTransferError.connectionClosed)
                        default: break
                        }
                    }
                    conn.start(queue: queue)
                }
            }
        } catch {
            conn.cancel()
            throw error
        }
        return NWConnectionTransport(conn)
    }

    func send(_ data: Data) async throws {
        try await NearbyWait.within(silence) { [conn] in
            try await NearbyWait.first { (sent: NearbyWait.Answer<Void>) in
                conn.send(content: data, completion: .contentProcessed { error in
                    if let error { sent.finish(throwing: error) } else { sent.yield(()) }
                })
            }
        }
    }

    func receiveExact(_ count: Int) async throws -> Data {
        try await receive(count, silence: silence, or: NearbyTransferError.connectionClosed)
    }

    func receiveExact(_ count: Int, within limit: Duration) async throws -> Data {
        try await receive(count, silence: limit, or: HistoryByteTransportError.silent)
    }

    private func receive(_ count: Int, silence: Duration, or error: any Error) async throws -> Data {
        var buffer = Data()
        buffer.reserveCapacity(count)
        while buffer.count < count {
            let remaining = count - buffer.count
            buffer.append(try await NearbyWait.within(silence, or: error) { [conn] in
                try await NearbyWait.first { (received: NearbyWait.Answer<Data>) in
                    conn.receive(minimumIncompleteLength: 1, maximumLength: remaining) { data, _, isComplete, error in
                        if let error {
                            received.finish(throwing: error)
                        } else if let data, !data.isEmpty {
                            received.yield(data)
                        } else if isComplete {
                            received.finish(throwing: NearbyTransferError.connectionClosed)
                        } else {
                            received.yield(Data())
                        }
                    }
                }
            })
        }
        return buffer
    }

    func close() {
        conn.cancel()
    }
}

// MARK: - Waiting on the network

/// Why the listener or the browser is not getting anywhere. Until 2026-10-25 neither said
/// anything before a connection: a refused Local Network permission, a VPN that keeps the
/// devices apart, and a slow network all looked the same — two devices waiting in silence.
enum NearbyWait {
    typealias Answer<Value> = AsyncThrowingStream<Value, Error>.Continuation

    /// The first thing `start` hands over. Network's callbacks know nothing of task cancellation, and
    /// a continuation over them outlived the screen that waited: this ends with it.
    static func first<Value: Sendable>(
        isolation: isolated (any Actor)? = #isolation,
        _ start: (Answer<Value>) -> Void
    ) async throws -> Value {
        try await next(of: AsyncThrowingStream(bufferingPolicy: .bufferingOldest(1), start))
    }

    /// The next one of `values`; the stream goes on for whoever asks after.
    static func next<Value: Sendable>(of values: AsyncThrowingStream<Value, Error>) async throws -> Value {
        for try await value in values { return value }
        throw CancellationError()
    }

    /// `work`, ended with `error` once `limit` has passed. `work` has to answer to cancellation.
    static func within<Value: Sendable>(
        _ limit: Duration,
        or error: any Error = NearbyTransferError.connectionClosed,
        _ work: @Sendable @escaping () async throws -> Value
    ) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { group in
            defer { group.cancelAll() }
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(for: limit)
                throw error
            }
            guard let value = try await group.next() else { throw CancellationError() }
            return value
        }
    }

    /// `kDNSServiceErr_PolicyDenied`: the system refuses this app the local network.
    static let policyDenied: DNSServiceErrorType = -65_570

    static func isLocalNetworkDenied(_ error: NWError) -> Bool {
        if case .dns(let code) = error { return code == policyDenied }
        return false
    }

    /// A line for the log.
    static func describe(_ state: NWListener.State) -> String {
        switch state {
        case .setup: return "setup"
        case .waiting(let error): return "waiting(\(error)\(isLocalNetworkDenied(error) ? ", local network denied" : ""))"
        case .ready: return "ready"
        case .failed(let error): return "failed(\(error))"
        case .cancelled: return "cancelled"
        @unknown default: return "unknown"
        }
    }

    static func describe(_ state: NWBrowser.State) -> String {
        switch state {
        case .setup: return "setup"
        case .waiting(let error): return "waiting(\(error)\(isLocalNetworkDenied(error) ? ", local network denied" : ""))"
        case .ready: return "ready"
        case .failed(let error): return "failed(\(error))"
        case .cancelled: return "cancelled"
        @unknown default: return "unknown"
        }
    }
}

// MARK: - Channel

@MainActor
final class HistoryNearbyChannel {

    enum OfferKind: Equatable {
        case transcript
        case media
        case skip
    }

    enum ReceiveOutcome: Equatable {
        /// The offering device sent type 0x03: continue without history.
        case skipped
        /// One phase imported; `manifestPhase` says whether media follows on a second connection.
        case imported(HistoryAppliedSummary, manifestPhase: UInt32)
    }

    /// Spec §6 race after ConfirmDeviceLink: the directory may not list the new device's keys
    /// yet. 2 s × 15, then the caller offers a file. A refusal by rate says nothing about the keys:
    /// it is waited out and costs no attempt.
    static let peerKeysAttempts = 15
    static let peerKeysRetryDelay: Duration = .seconds(2)

    private let queue = DispatchQueue(label: "com.construct.history.transfer", qos: .userInitiated)

    // MARK: - Offering device

    static func waitForPeerKeys(
        ownUserId: String,
        peerDeviceId: String,
        pinnedIdentity: Data?
    ) async throws -> HistoryPeer {
        try await waitForPeerKeys(sleep: { try await Task.sleep(for: $0) }) {
            try await HistoryChannel.fetchPeerKeys(
                ownUserId: ownUserId,
                peerDeviceId: peerDeviceId,
                pinnedIdentity: pinnedIdentity
            )
        }
    }

    static func waitForPeerKeys(
        sleep: (Duration) async throws -> Void,
        fetch: () async throws -> HistoryPeer
    ) async throws -> HistoryPeer {
        var attempt = 0
        var throttledWaits = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await fetch()
            } catch HistoryError.QrPinMismatch(let message) {
                throw HistoryError.QrPinMismatch(message: message) // a hard stop, never a retry
            } catch where SessionInitializationService.isRateLimited(error) {
                guard throttledWaits < SessionInitializationService.maxThrottledWaits else { throw error }
                throttledWaits += 1
                Log.info("history_peer_keys_wait throttled wait=\(throttledWaits)", category: "HistorySync")
                try await sleep(SessionInitializationService.pause(after: error, usual: peerKeysRetryDelay))
            } catch {
                attempt += 1
                Log.info("history_peer_keys_wait attempt=\(attempt) reason=\(error)", category: "HistorySync")
                guard attempt < peerKeysAttempts else { throw error }
                try await sleep(peerKeysRetryDelay)
            }
        }
    }

    /// Advertise, run the CTT1 v2 opening/reply with whoever answers, then stream one phase.
    /// `context` is a background context; the encoder is driven on its queue. `limit` is how long to
    /// wait for the other device, none while the person may still be walking over to it.
    func offer(
        _ kind: OfferKind,
        peer: HistoryPeer,
        local: HistoryLocalKeys,
        coordinator: HistoryTransferCoordinator,
        context: NSManagedObjectContext,
        within limit: Duration? = nil
    ) async throws {
        let tag = historyDiscoveryTag(userIdDashed: local.userIdDashed, deviceIdHex: peer.deviceIdHex)
        let place = try place(named: historyDiscoveryInstanceName(tag: tag)) { denied in
            coordinator.markLocalNetwork(denied: denied)
        }
        defer { place.close() }
        try await Self.runOffer(
            kind,
            to: {
                guard let limit else { return try await place.next() }
                return try await NearbyWait.within(limit, or: NearbyTransferError.peerDidNotReturn, place.next)
            },
            peer: peer, local: local, coordinator: coordinator, context: context
        )
    }

    /// An offer on the local network until it is closed: `next` is the next connection opened to it.
    struct Place: Sendable {
        let next: @Sendable () async throws -> HistoryByteTransport
        let close: @Sendable () -> Void
    }

    func place(
        named instanceName: String,
        onLocalNetwork: @escaping @MainActor @Sendable (_ denied: Bool) -> Void
    ) throws -> Place {
        let (listener, arrivals) = try listen(as: instanceName, onLocalNetwork: onLocalNetwork)
        let queue = self.queue
        return Place(
            next: {
                while true {
                    let conn = try await NearbyWait.next(of: arrivals)
                    do {
                        return try await NWConnectionTransport.opening(conn, on: queue)
                    } catch {
                        try Task.checkCancellation()
                        Log.info("history_listen a connection did not open: \(error)", category: "HistorySync")
                    }
                }
            },
            close: { listener.cancel() }
        )
    }

    /// The offering side over any byte pipe — the in-process tests drive it over a duplex. `next` is
    /// the next connection somebody opens to us.
    static func runOffer(
        _ kind: OfferKind,
        to next: @Sendable () async throws -> HistoryByteTransport,
        peer: HistoryPeer,
        local: HistoryLocalKeys,
        coordinator: HistoryTransferCoordinator,
        context: NSManagedObjectContext
    ) async throws {
        let sender = try CryptoManager.shared.historyCore().historyOfferNearby(
            userId: local.userIdRaw,
            peer: peer.coreKeys,
            skip: kind == .skip,
            // The Flow B pin was checked against the directory when `peer` was fetched; the
            // reply is then checked against `peer`, so it is pinned too.
            pinnedReceiverIdentity: nil
        )
        let opening = sender.firstFrame()
        if kind == .skip {
            let transport = try await next()
            defer { transport.close() }
            try await transport.send(opening)
            Log.info("history_opening_sent kind=skip to=\(peer.deviceIdHex.prefix(8))…", category: "HistorySync")
            coordinator.markSkipped()
            return
        }

        let (transport, reply) = try await answer(to: opening, from: next)
        defer { transport.close() }
        Log.info("history_opening_answered kind=\(kind) snapshot=\(HistorySnapshotIdentity.tag(sender.snapshotId())) to=\(peer.deviceIdHex.prefix(8))…", category: "HistorySync")
        do {
            try sender.acceptReply(reply: reply)
        } catch {
            Log.error("history_reply_refused reason=\(error.localizedDescription)", category: "HistorySync")
            throw error
        }

        let identity = HistorySnapshotIdentity.make(
            userId: local.userIdDashed,
            sourceDeviceId: local.deviceIdHex,
            snapshotId: sender.snapshotId()
        )
        // The encoder walks Core Data when the stream is created, so it runs on the context's
        // queue; media are references, read from disk as they are sent.
        let (items, counters) = await context.perform {
            let encoder = HistorySnapshotEncoder(identity: identity)
            let items = kind == .transcript
                ? encoder.encodeTranscript(context: context)
                : encoder.encodeMedia(context: context)
            return (items, encoder.counters)
        }
        switch kind {
        case .transcript:
            try await coordinator.sendTranscript(items: items, through: sender, over: transport)
        case .media:
            try await coordinator.sendMedia(items: items, through: sender, over: transport)
        case .skip:
            break
        }
        Log.info(
            "history_phase_sent kind=\(kind) undecryptable=\(counters.messageUndecryptable) control=\(counters.messageControlSkipped) unconvertible=\(counters.messageLegacyUnconvertible) media_too_large=\(counters.mediaTooLarge)",
            category: "HistorySync"
        )
    }

    /// Whoever answers the opening. A device tries every address it was told at once and keeps the
    /// first that opens, so a connection that ends unanswered was not the other device: the next one
    /// gets the same opening (Android took such a connection for the media, 2026-12-27).
    nonisolated static func answer(
        to opening: Data,
        from next: @Sendable () async throws -> HistoryByteTransport
    ) async throws -> (HistoryByteTransport, Data) {
        while true {
            let transport = try await next()
            do {
                try await transport.send(opening)
                return (transport, try await transport.receiveExact(Int(historyReplyLen())))
            } catch {
                transport.close()
                try Task.checkCancellation()
                Log.info("history_opening a connection ended unanswered: \(error)", category: "HistorySync")
            }
        }
    }

    /// The offer on the local network, and the connections opened to it.
    private func listen(
        as instanceName: String,
        onLocalNetwork: @escaping @MainActor @Sendable (_ denied: Bool) -> Void
    ) throws -> (NWListener, AsyncThrowingStream<NWConnection, Error>) {
        let listener = try NWListener(using: Self.parameters())
        listener.service = NWListener.Service(name: instanceName, type: NearbyTransferService.serviceType)
        let (arrivals, arrived) = AsyncThrowingStream<NWConnection, Error>.makeStream()
        listener.stateUpdateHandler = { state in
            Log.info("history_listen state=\(NearbyWait.describe(state))", category: "HistorySync")
            switch state {
            case .waiting(let error):
                let denied = NearbyWait.isLocalNetworkDenied(error)
                Task { @MainActor in onLocalNetwork(denied) }
            case .ready:
                Task { @MainActor in onLocalNetwork(false) }
            case .failed(let error):
                arrived.finish(throwing: error)
            case .cancelled:
                arrived.finish()
            default:
                break
            }
        }
        // Whether the offer is on the network at all: the listener can be ready and still
        // not advertised.
        listener.serviceRegistrationUpdateHandler = { change in
            switch change {
            case .add: Log.info("history_listen advertised", category: "HistorySync")
            case .remove: Log.info("history_listen withdrawn", category: "HistorySync")
            @unknown default: break
            }
        }
        listener.newConnectionHandler = { connection in
            if case .terminated = arrived.yield(connection) { connection.cancel() }
        }
        listener.start(queue: queue)
        return (listener, arrivals)
    }

    // MARK: - New device

    /// Browse for the offering device, verify its opening, reply, import one phase. `limit` is how
    /// long to look for it, none for the first connection.
    func receive(
        local: HistoryLocalKeys,
        coordinator: HistoryTransferCoordinator,
        within limit: Duration? = nil
    ) async throws -> ReceiveOutcome {
        let tag = historyDiscoveryTag(userIdDashed: local.userIdDashed, deviceIdHex: local.deviceIdHex)
        let instanceName = historyDiscoveryInstanceName(tag: tag)
        let connect: @Sendable () async throws -> NWConnectionTransport = {
            try await self.connect(instanceName: instanceName) { denied in
                coordinator.markLocalNetwork(denied: denied)
            }
        }
        let transport = if let limit {
            try await NearbyWait.within(limit, or: NearbyTransferError.peerDidNotReturn, connect)
        } else {
            try await connect()
        }
        defer { transport.close() }
        return try await Self.runReceive(
            over: transport,
            local: local,
            finder: HistorySourceFinder(local: local),
            coordinator: coordinator
        )
    }

    /// The new device's side over any byte pipe.
    static func runReceive(
        over transport: HistoryByteTransport,
        local: HistoryLocalKeys,
        finder: HistorySourceFinder,
        coordinator: HistoryTransferCoordinator
    ) async throws -> ReceiveOutcome {
        let receiver = try CryptoManager.shared.historyCore().historyReceive(userId: local.userIdRaw, fromFile: false)
        let outcome: HistoryCoreStream.Outcome
        do {
            outcome = try await coordinator.receive(
                from: HistoryTransportSource(transport),
                into: receiver,
                expectedUserId: local.userIdDashed,
                // The frame names the offering device; its keys come from our own account's
                // directory entry, never from the frame.
                resolve: { try await finder.find($0) },
                reply: { try await transport.send($0) }
            )
        } catch {
            Log.error("history_receive_refused reason=\(error.localizedDescription)", category: "HistorySync")
            throw error
        }
        finder.settle()
        switch outcome {
        case .skipped:
            coordinator.markSkipped()
            return .skipped
        case .imported(let summary, let manifestPhase):
            Log.info(
                "history_snapshot_done source=nearby phase=\(manifestPhase) applied=\(summary.applied) conflicts=\(summary.conflictKeepExisting) skipped=\(summary.skipped.values.reduce(0, +))",
                category: "HistorySync"
            )
            NotificationCenter.default.post(name: .historyImported, object: nil)
            return .imported(summary, manifestPhase: manifestPhase)
        }
    }

    /// The connection to whoever offers `instanceName`. A place that does not answer is looked up and
    /// asked again: the network still remembers an offer that has ended.
    func connect(
        instanceName: String,
        onLocalNetwork: @escaping @MainActor @Sendable (_ denied: Bool) -> Void
    ) async throws -> NWConnectionTransport {
        while true {
            let endpoint = try await find(instanceName, onLocalNetwork: onLocalNetwork)
            do {
                return try await NWConnectionTransport.opening(NWConnection(to: endpoint, using: Self.parameters()), on: queue)
            } catch {
                try Task.checkCancellation()
                Log.info("history_browse the place found did not answer: \(error)", category: "HistorySync")
            }
            try await Task.sleep(for: NetworkTiming.HistoryNearby.retry)
        }
    }

    private func find(
        _ instanceName: String,
        onLocalNetwork: @escaping @MainActor @Sendable (_ denied: Bool) -> Void
    ) async throws -> NWEndpoint {
        let browser = NWBrowser(for: .bonjour(type: NearbyTransferService.serviceType, domain: nil), using: Self.parameters())
        defer { browser.cancel() }
        return try await NearbyWait.first { (found: NearbyWait.Answer<NWEndpoint>) in
            browser.browseResultsChangedHandler = { results, _ in
                let match = results.first(where: {
                    if case .service(let name, _, _, _) = $0.endpoint { return name == instanceName }
                    return false
                })
                // Other devices' offers are counted, never named: an instance name is a tag of
                // an account and a device.
                Log.info("history_browse results=\(results.count) ours=\(match != nil)", category: "HistorySync")
                if let match { found.yield(match.endpoint) }
            }
            browser.stateUpdateHandler = { state in
                Log.info("history_browse state=\(NearbyWait.describe(state))", category: "HistorySync")
                switch state {
                case .waiting(let error):
                    let denied = NearbyWait.isLocalNetworkDenied(error)
                    Task { @MainActor in onLocalNetwork(denied) }
                case .ready:
                    Task { @MainActor in onLocalNetwork(false) }
                case .failed(let error):
                    found.finish(throwing: error)
                default:
                    break
                }
            }
            browser.start(queue: queue)
        }
    }

    private static func parameters() -> NWParameters {
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        return params
    }
}
