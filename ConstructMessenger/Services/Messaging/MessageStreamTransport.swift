//
//  MessageStreamTransport.swift
//  Construct Messenger
//
//  The gRPC call under the message stream: which connection it goes over, and its frames.
//  Injectable, so tests replace it without touching real networking code.
//

import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2TransportServices

protocol StreamTransport: AnyObject, Sendable {
    /// One stream, from placing the call to its end: returns when the server ended it without an
    /// error. `over` is the core's choice. `onFrame` for every message of the server, with what it
    /// says if this app reads it.
    func open(
        over: StreamOpenPath,
        outbound: AsyncStream<Shared_Proto_Services_V1_MessageStreamRequest>,
        onFrame: @escaping @Sendable (StreamEvent?) -> Void
    ) async throws
}

final class GRPCStreamTransport: StreamTransport {

    func open(
        over: StreamOpenPath,
        outbound: AsyncStream<Shared_Proto_Services_V1_MessageStreamRequest>,
        onFrame: @escaping @Sendable (StreamEvent?) -> Void
    ) async throws {
        // A write to a stream that is being torn down is an assertionFailure in
        // GRPCStreamStateMachine, so the producer looks first.
        let request = StreamingClientRequest<Shared_Proto_Services_V1_MessageStreamRequest>(
            metadata: [],
            producer: { writer in
                for await msg in outbound {
                    guard !Task.isCancelled else { return }
                    do { try await writer.write(msg) } catch { return }
                }
            }
        )
#if os(iOS)
        // Nil when the pinned gateway certificate is missing: H2 then, under the same attempt.
        if over == .fastUdp, let quic = GRPCChannelManager.shared.acquireEngineQuicChannel() {
            try await run(.init(wrapping: quic), request, onFrame)
            return
        }
#endif
        try await run(.init(wrapping: GRPCChannelManager.shared.acquireChannel()), request, onFrame)
    }

    private func run<T: ClientTransport & Sendable>(
        _ client: Shared_Proto_Services_V1_MessagingService.Client<T>,
        _ request: StreamingClientRequest<Shared_Proto_Services_V1_MessageStreamRequest>,
        _ onFrame: @escaping @Sendable (StreamEvent?) -> Void
    ) async throws {
        try await client.messageStream(request: request) { response async throws -> Void in
            for try await part in try response.accepted.get().bodyParts {
                if case .message(let frame) = part { onFrame(MessageStreamParser.parse(frame)) }
            }
        }
    }
}
