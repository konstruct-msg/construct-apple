//
//  StreamOpenWait.swift
//  Construct Messenger
//
//  How long a message stream may take to open. The rule is the core's (`streamOpenDeadlineMs`):
//  short only when the next attempt takes another way. This holds what the rule remembers and
//  reads the facts it needs.
//
//  Until 2026-12-19 the decision was here and did not ask whether there was another way: with
//  VEIL off every direct attempt after the first failure got 0.8 s, and a stream on a slow
//  network never opened (construct-docs decisions/short-wait-only-with-somewhere-to-go.md).
//

import Foundation

final class StreamOpenWait: @unchecked Sendable {
    static let shared = StreamOpenWait()

    private let lock = NSLock()
    private var memory = StreamOpenMemory(directFailed: false, veilFailed: false)

    /// The router and the stream both tell it, from different actors.
    func note(_ event: StreamOpenEvent) {
        lock.withLock { memory = streamOpenAfter(memory: memory, event: event) }
    }

    /// `fronts` is read only where it decides: it costs a Keychain lookup for each front.
    func seconds(
        over path: StreamOpenPath,
        mode: VeilMode,
        fronts: () -> [HeldFront],
        now: Date = Date()
    ) -> TimeInterval {
        let mayLeave = path == .direct && mode == .auto
        let milliseconds = streamOpenDeadlineMs(
            path: path,
            mode: mode.routeMode,
            mayEscalate: TransportConfig.default.allowDirectToVeilEscalation,
            memory: lock.withLock { memory },
            fronts: mayLeave ? fronts() : [],
            nowS: Int64(now.timeIntervalSince1970)
        )
        return TimeInterval(milliseconds) / 1000
    }
}

extension VeilMode {
    var routeMode: RouteMode {
        switch self {
        case .off: return .off
        case .auto: return .auto
        case .on: return .on
        }
    }
}
