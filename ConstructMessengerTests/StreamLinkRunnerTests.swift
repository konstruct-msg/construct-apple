//
//  StreamLinkRunnerTests.swift
//  ConstructMessengerTests
//
//  The message stream as the phone carries it out. What to do when is the core's and is tested there
//  (`construct-rules`, `stream_link`); here is that each command is done, in order, and that what
//  happened reaches the machine. The clock is the test's: nothing here waits.
//

import XCTest
@testable import Construct_Messenger

final class StreamLinkRunnerTests: XCTestCase {

    private let phone = FakePhone()
    private lazy var runner = StreamLinkRunner(work: phone) { [phone] in try await phone.sleep($0) }

    private func start(fastUdp: Bool = false) async {
        runner.start(fastUdp: fastUdp)
        await phone.answered(runner)
    }

    /// Mutation: forget the first route — nothing opens.
    func testItOpensOnTheWayCallsTakeAndIsOpenAtTheFirstFrame() async {
        await start()
        XCTAssertEqual(phone.opened, [.init(1, .direct)])
        XCTAssertEqual(phone.standings.last, .opening)

        await phone.frame(1, runner)
        XCTAssertEqual(phone.standings.last, .open)
        XCTAssertEqual(phone.reports, [.streamOpened(via: .direct)])
    }

    /// The next stream resets the cursor's tracking, so the one before it must be over.
    /// Mutation: do not wait for the task in `.close`.
    func testTheNextStreamOpensWhenTheLastIsOver() async {
        await start()
        phone.slowToEnd = true
        phone.set(route: StreamRoute(network: 1, channel: 0, state: phone.route.state))
        runner.routeMoved()
        await phone.answered(runner)
        XCTAssertEqual(phone.log, ["open 1", "over 1", "closed 1 routeChanged", "open 2"])
    }

    /// What the route answers to a report decides the next way, before anything else is done.
    /// Mutation: do not tell the route after a report.
    func testAFailedStreamGoesWhereTheRouteSays() async {
        await start()
        phone.onReport = { phone in
            phone.set(route: StreamRoute(network: 0, channel: 1, state: .veilActive(
                relay: "front", port: 7, sinceMs: 0, softFails: .init(auth: 0, sealed: 0), frontFails: 0, recoveringSilentStream: false
            )))
        }
        await phone.end(1, .transportUnknown, runner)
        XCTAssertEqual(phone.reports, [.streamFailed(failure: .transportUnknown, via: .direct)])
        XCTAssertEqual(phone.opened.last, .init(2, .veil))
    }

    /// Mutation: never set the timer.
    func testAStreamThatSaysNothingIsLeft() async {
        await start()
        await phone.pass(20_000, runner)
        XCTAssertTrue(phone.log.contains("closed 1 openTimeout"), "\(phone.log)")
        XCTAssertEqual(phone.standings.last, .paused)
        await phone.pass(2_000, runner)
        XCTAssertEqual(phone.opened.last?.attempt, 2)
    }

    /// A timer that fires a moment early is set again. Mutation: keep the old one for the same time.
    func testATimerThatFiresEarlyIsSetAgain() async {
        await start()
        await phone.frame(1, runner)
        await phone.fireEarly(runner)
        XCTAssertEqual(phone.sleeping, 1, "one timer, set anew")
        await phone.pass(45_000, runner)
        XCTAssertEqual(phone.probed, [1])
        await phone.pass(8_000, runner)
        XCTAssertTrue(phone.log.contains("closed 1 silent"), "\(phone.log)")
    }

    /// Every frame puts the silence off. Mutation: drop the frames of an open stream.
    func testFramesKeepAStreamOpen() async {
        await start()
        await phone.frame(1, runner)
        for _ in 0..<4 {
            await phone.pass(30_000, runner)
            await phone.frame(1, runner)
        }
        XCTAssertEqual(phone.opened.count, 1)
        XCTAssertEqual(phone.standings.last, .open)
    }

    /// The page of missed messages goes beside a stream that is slow to open, and again later.
    /// Mutation: do not say that the page has ended.
    func testAPageIsAskedForBesideASlowStream() async {
        await start()
        await phone.pass(2_000, runner)
        XCTAssertEqual(phone.pages, 1)
        await phone.pass(18_000, runner)
        await phone.pass(2_000, runner)
        await phone.pass(2_000, runner)
        XCTAssertEqual(phone.pages, 2)
    }

    /// Mutation: leave the page running.
    func testStoppedItEndsEverything() async {
        phone.pageHangs = true
        await start()
        await phone.pass(2_000, runner)
        runner.stop()
        await phone.answered(runner)
        XCTAssertEqual(phone.standings.last, .stopped)
        XCTAssertEqual(phone.log.suffix(2), ["over 1", "closed 1 stopped"])
        let ended = await phone.pageEnded()
        XCTAssertTrue(ended)
        await phone.frame(1, runner)
        phone.set(route: StreamRoute(network: 5, channel: 5, state: phone.route.state))
        runner.routeMoved()
        await phone.answered(runner)
        XCTAssertEqual(phone.opened.count, 1)

        await start()
        XCTAssertEqual(phone.opened.count, 2)
    }

    func testAskedItProvesTheStream() async {
        await start()
        await phone.frame(1, runner)
        runner.check()
        await phone.answered(runner)
        XCTAssertEqual(phone.probed, [1])
        await phone.pass(8_000, runner)
        XCTAssertTrue(phone.log.contains("closed 1 silent"), "\(phone.log)")
    }

    /// Mutations: answer `kept` with the opposite; do not ask at all.
    func testAQuicStreamIsCarriedToTheNewNetworkOrReplaced() async {
        for kept in [true, false] {
            let phone = FakePhone()
            let runner = StreamLinkRunner(work: phone) { try await phone.sleep($0) }
            phone.migrates = kept
            runner.start(fastUdp: true)
            await phone.answered(runner)
            XCTAssertEqual(phone.opened, [.init(1, .fastUdp)])
            await phone.frame(1, runner)
            phone.set(route: StreamRoute(network: 1, channel: 1, state: phone.route.state))
            runner.routeMoved()
            await phone.answered(runner)
            XCTAssertEqual(phone.opened.count, kept ? 1 : 2)
        }
    }

    /// Mutation: answer the renewal with "not renewed".
    func testARefusedTokenIsRenewedAndTheStreamOpenedAtOnce() async {
        await start()
        await phone.end(1, .authRejected, runner)
        await phone.answered(runner)
        XCTAssertEqual(phone.renewals, 1)
        XCTAssertEqual(phone.opened.last?.attempt, 2)
    }

    /// Cut by our own change of route: the new route says what comes next.
    /// Mutation: report it as an end — the direct path is blamed.
    func testAStreamCutByUsIsNotAnEnd() async {
        await start()
        await phone.superseded(1, runner)
        XCTAssertEqual(phone.reports, [])
        XCTAssertEqual(phone.opened.count, 1)
    }
}

/// A phone whose streams, clock and network are the test's.
private final class FakePhone: StreamLinkWork, @unchecked Sendable {
    struct Opened: Equatable {
        let attempt: UInt64
        let over: StreamOpenPath
        init(_ attempt: UInt64, _ over: StreamOpenPath) { (self.attempt, self.over) = (attempt, over) }
    }

    private struct Live {
        let end: CheckedContinuation<StreamEnd, Never>
        let onFrame: @Sendable () -> Void
    }

    private let lock = NSRecursiveLock()
    private var live: [UInt64: Live] = [:]
    private var sleepers: [UUID: (untilMs: Int64, wake: CheckedContinuation<Void, any Error>)] = [:]
    private var clockMs: Int64 = 1_000
    private var _route = StreamRoute(network: 0, channel: 0, state: .direct(fails: 0, streamFails: 0))
    private var _opened: [Opened] = []
    private var _log: [String] = []
    private var _reports: [RouteEvent] = []
    private var _standings: [StreamStanding] = []
    private var _probed: [UInt64] = []
    private var _pages = 0
    private var _pageEnded = false
    private var _renewals = 0

    // Set before the runner reads them.
    var slowToEnd = false
    var pageHangs = false
    var migrates = false
    var onReport: ((FakePhone) -> Void)?

    var route: StreamRoute { lock.withLock { _route } }
    var opened: [Opened] { lock.withLock { _opened } }
    var log: [String] { lock.withLock { _log } }
    var reports: [RouteEvent] { lock.withLock { _reports } }
    var standings: [StreamStanding] { lock.withLock { _standings } }
    var probed: [UInt64] { lock.withLock { _probed } }
    var pages: Int { lock.withLock { _pages } }
    var renewals: Int { lock.withLock { _renewals } }
    var sleeping: Int { lock.withLock { sleepers.count } }

    func set(route: StreamRoute) { lock.withLock { _route = route } }

    // MARK: What the test does

    /// What a task of the runner's own has to do is done: it is off the runner's queue.
    func answered(_ runner: StreamLinkRunner) async {
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(2))
            await runner.settled()
        }
    }

    func frame(_ attempt: UInt64, _ runner: StreamLinkRunner) async {
        await placed(attempt)?.onFrame()
        await answered(runner)
    }

    func end(_ attempt: UInt64, _ failure: RouteRpcFailure?, _ runner: StreamLinkRunner) async {
        await finish(attempt, .over(failure: failure))
        await answered(runner)
    }

    func superseded(_ attempt: UInt64, _ runner: StreamLinkRunner) async {
        await finish(attempt, .superseded)
        await answered(runner)
    }

    private func finish(_ attempt: UInt64, _ end: StreamEnd) async {
        let stream = await placed(attempt)
        lock.withLock { live[attempt] = nil }
        stream?.end.resume(returning: end)
    }

    /// The stream is placed by a task of its own, a moment after the command.
    private func placed(_ attempt: UInt64) async -> Live? {
        for _ in 0..<200 {
            if let stream = lock.withLock({ live[attempt] }) { return stream }
            if lock.withLock({ _log.contains("over \(attempt)") }) { return nil }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return nil
    }

    /// Time goes by, and the timers due by then fire.
    func pass(_ ms: Int64, _ runner: StreamLinkRunner) async {
        await answered(runner)
        let due = lock.withLock {
            clockMs += ms
            let due = sleepers.filter { $0.value.untilMs <= clockMs }
            due.keys.forEach { sleepers[$0] = nil }
            return due.values.map(\.wake)
        }
        due.forEach { $0.resume() }
        await answered(runner)
    }

    /// The timer fires though its time has not come.
    func fireEarly(_ runner: StreamLinkRunner) async {
        await answered(runner)
        let wakes = lock.withLock {
            defer { sleepers = [:] }
            return sleepers.values.map(\.wake)
        }
        wakes.forEach { $0.resume() }
        await answered(runner)
    }

    func pageEnded() async -> Bool {
        for _ in 0..<200 where !lock.withLock({ _pageEnded }) { try? await Task.sleep(for: .milliseconds(1)) }
        return lock.withLock { _pageEnded }
    }

    func sleep(_ left: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { wake in
                lock.withLock {
                    let ms = left.components.seconds * 1_000 + left.components.attoseconds / 1_000_000_000_000_000
                    sleepers[id] = (clockMs + ms, wake)
                }
                if Task.isCancelled { drop(id) }
            }
        } onCancel: { drop(id) }
    }

    private func drop(_ id: UUID) {
        lock.withLock { sleepers.removeValue(forKey: id) }?.wake.resume(throwing: CancellationError())
    }

    // MARK: StreamLinkWork

    func stream(attempt: UInt64, over: StreamOpenPath, onFrame: @escaping @Sendable () -> Void) async -> StreamEnd {
        lock.withLock {
            _opened.append(.init(attempt, over))
            _log.append("open \(attempt)")
        }
        let end = await withTaskCancellationHandler {
            await withCheckedContinuation { end in
                lock.withLock { live[attempt] = Live(end: end, onFrame: onFrame) }
                if Task.isCancelled { cut(attempt) }
            }
        } onCancel: { cut(attempt) }
        if slowToEnd { try? await Task { try await Task.sleep(for: .milliseconds(50)) }.value }
        lock.withLock { _log.append("over \(attempt)") }
        return end
    }

    private func cut(_ attempt: UInt64) {
        lock.withLock { live.removeValue(forKey: attempt) }?.end.resume(returning: .superseded)
    }

    func closed(attempt: UInt64, why: StreamCloseReason) async {
        lock.withLock { _log.append("closed \(attempt) \(why)") }
    }

    func probe(attempt: UInt64) { lock.withLock { _probed.append(attempt) } }
    func migrate() async -> Bool { migrates }

    func fetchPage() async {
        lock.withLock { _pages += 1 }
        if pageHangs { try? await Task.sleep(for: .seconds(60)) }
        lock.withLock { _pageEnded = true }
    }

    func renewToken() async -> Bool {
        lock.withLock { _renewals += 1 }
        return true
    }

    func report(_ event: RouteEvent) async {
        lock.withLock { _reports.append(event) }
        onReport?(self)
    }

    func route() async -> StreamRoute { route }
    func now() async -> StreamLinkNow {
        StreamLinkNow(ms: nowMs(), unixS: 1_800_000_000, mode: .auto, mayEscalate: true, fronts: [])
    }
    func nowMs() -> Int64 { lock.withLock { clockMs } }
    func stands(_ standing: StreamStanding) { lock.withLock { _standings.append(standing) } }
}
