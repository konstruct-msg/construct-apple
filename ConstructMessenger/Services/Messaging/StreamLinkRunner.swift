//
//  StreamLinkRunner.swift
//  Construct Messenger
//
//  Carries out what the core's `StreamLink` says: when to open the message stream, over what, how
//  long to wait, what an end means and what comes next are decided there, the same for iOS and
//  Android (construct-docs decisions/one-connection-loop-in-the-core.md). Here are the tasks and the
//  one timer. Events go to the machine one at a time, in the order they came.
//
//  An actor of its own: at launch the main actor is busy, and the stream must not wait for it.
//

import Foundation

/// How a stream came to its end by itself.
enum StreamEnd: Sendable {
    /// `failure` nil: the server ended it without an error.
    case over(failure: RouteRpcFailure?)
    /// Cut by our own change of route, which says nothing of the path: the new route says the rest.
    case superseded
}

/// What the machine's commands take in this app; `StreamLinkRunner` calls it.
protocol StreamLinkWork: Sendable {
    /// One stream, from placing the call to its end. `onFrame` for every frame. Cancelled, it
    /// returns soon and nothing more comes of it: the next one resets the cursor's tracking.
    func stream(attempt: UInt64, over: StreamOpenPath, onFrame: @escaping @Sendable () -> Void) async -> StreamEnd
    /// The stream was ended from this side; `stream` has returned.
    func closed(attempt: UInt64, why: StreamCloseReason) async
    func probe(attempt: UInt64)
    /// Whether the QUIC connection moved to the new network.
    func migrate() async -> Bool
    /// One page of the messages missed.
    func fetchPage() async
    func renewToken() async -> Bool
    /// Gives `event` to the route and returns once it has answered.
    func report(_ event: RouteEvent) async
    func route() async -> StreamRoute
    func now() async -> StreamLinkNow
    /// The same clock alone: it is asked for every frame.
    func nowMs() -> Int64
    func stands(_ standing: StreamStanding)
}

actor StreamLinkRunner {

    private enum Input {
        case event(StreamLinkEvent)
        /// Read when its turn comes: an older route behind a newer one would look like a way back.
        case routeMoved
        case frame(attempt: UInt64, atMs: Int64)
        case settled(CheckedContinuation<Void, Never>)
    }

    private struct Running {
        let attempt: UInt64
        let task: Task<Void, Never>
    }

    private let link = StreamLink()
    private let work: any StreamLinkWork
    private let sleep: @Sendable (Duration) async throws -> Void
    private nonisolated let inbox: AsyncStream<Input>.Continuation

    private var running: Running?
    private var page: Task<Void, Never>?
    private var wake: Task<Void, Never>?
    private var wakeAtMs: Int64?
    private var standing: StreamStanding?

    init(
        work: any StreamLinkWork,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0, clock: .continuous) }
    ) {
        self.work = work
        self.sleep = sleep
        let (inputs, inbox) = AsyncStream<Input>.makeStream()
        self.inbox = inbox
        Task { [weak self] in
            for await input in inputs { await self?.take(input) }
        }
    }

    deinit { inbox.finish() }

    // MARK: - What happened

    /// Messages are wanted. Idempotent; another `fastUdp` starts over.
    nonisolated func start(fastUdp: Bool) {
        inbox.yield(.routeMoved)
        inbox.yield(.event(.start(fastUdp: fastUdp)))
    }

    nonisolated func stop() { inbox.yield(.event(.stop)) }

    /// Something hangs on the stream now: prove it alive, or open it without the rest of a pause.
    nonisolated func check() { inbox.yield(.event(.check)) }

    nonisolated func routeMoved() { inbox.yield(.routeMoved) }

    /// Returns when everything reported before it has been acted on.
    nonisolated func settled() async {
        await withCheckedContinuation { inbox.yield(.settled($0)) }
    }

    // MARK: - The loop

    private func take(_ input: Input) async {
        switch input {
        case .event(let event):
            switch event {
            case .ended(let attempt, _) where running?.attempt == attempt:
                running = nil
            case .wake:
                // A timer may fire a millisecond early, and is then set for the same time again.
                wake = nil
            case .stop:
                page?.cancel()
            default:
                break
            }
            await carryOut(link.step(event: event, now: await work.now()))
        case .routeMoved:
            await carryOut(await tellRoute())
        case .frame(let attempt, let atMs):
            await carryOut(link.frame(attempt: attempt, nowMs: atMs))
        case .settled(let done):
            done.resume()
        }
    }

    private func tellRoute() async -> StreamLinkStep {
        let route = await work.route()
        let event = StreamLinkEvent.route(network: route.network, channel: route.channel, state: route.state)
        return link.step(event: event, now: await work.now())
    }

    private func carryOut(_ step: StreamLinkStep) async {
        var last = step
        var commands = step.commands[...]
        while let command = commands.popFirst() {
            if case .report(let event) = command {
                await work.report(event)
                last = await tellRoute()
                commands += last.commands
            } else {
                await carryOut(command)
            }
        }
        wakeAt(last.wakeAtMs)
        if last.standing != standing {
            standing = last.standing
            work.stands(last.standing)
        }
    }

    private func carryOut(_ command: StreamLinkCommand) async {
        let (work, inbox) = (work, inbox)
        switch command {
        case .open(let attempt, let over):
            let task = Task {
                let end = await work.stream(attempt: attempt, over: over) {
                    inbox.yield(.frame(attempt: attempt, atMs: work.nowMs()))
                }
                if case .over(let failure) = end {
                    inbox.yield(.event(.ended(attempt: attempt, failure: failure)))
                }
            }
            running = Running(attempt: attempt, task: task)
        case .close(let attempt, let why):
            // One that ended by itself meanwhile is closed too: its connection may be the dead one.
            if let stream = running, stream.attempt == attempt {
                running = nil
                stream.task.cancel()
                await stream.task.value
            }
            await work.closed(attempt: attempt, why: why)
        case .probe(let attempt):
            work.probe(attempt: attempt)
        case .migrate(let attempt):
            Task { inbox.yield(.event(.migrated(attempt: attempt, kept: await work.migrate()))) }
        case .fetchPage(let number):
            page?.cancel()
            page = Task {
                await work.fetchPage()
                inbox.yield(.event(.pageEnded(page: number)))
            }
        case .renewToken:
            Task { inbox.yield(.event(.token(renewed: await work.renewToken()))) }
        case .report:
            assertionFailure("taken in carryOut(_: StreamLinkStep)")
        }
    }

    private func wakeAt(_ ms: Int64?) {
        if ms == wakeAtMs, wake != nil { return }
        wake?.cancel()
        wake = nil
        wakeAtMs = ms
        guard let ms else { return }
        let left = Duration.milliseconds(ms - work.nowMs())
        wake = Task { [inbox, sleep] in
            do { try await sleep(left) } catch { return }
            inbox.yield(.event(.wake))
        }
    }
}
