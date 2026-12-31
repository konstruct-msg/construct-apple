//
//  VeilTicketKeeperTests.swift
//  ConstructMessengerTests
//
//  Which front to ask by is the core's rule, tested there (`veil_tickets`). Here: that what the
//  server and the network answered reaches the rule, and that nothing is asked twice at once.
//

import GRPCCore
import XCTest
@testable import Construct_Messenger

@MainActor
final class VeilTicketKeeperTests: XCTestCase {

    private static let start = Date(timeIntervalSince1970: 1_000_000)
    private static let farAhead: Int64 = 100_000_000

    /// The device and the server the keeper sees.
    @MainActor
    private final class World {
        var now = VeilTicketKeeperTests.start
        var addresses: [String] = []
        var bearer: [String: Int64] = [:]
        var keyBound: [String: Int64] = [:]
        var disputed: Set<String> = []
        var signedIn = true
        var answer: (String, FrontTicket) async throws -> [String] = { _, _ in [] }
        var unnamedAnswer: () async throws -> String? = { nil }
        private(set) var asked: [String] = []
        private(set) var unnamedAsks = 0
        private(set) var changes = 0

        func keeper() -> VeilTicketKeeper {
            VeilTicketKeeper(dependencies: .init(
                addresses: { self.addresses },
                bearerUntil: { self.bearer[$0] },
                keyBoundUntil: { self.keyBound[$0] },
                isDisputed: { self.disputed.contains($0) },
                isSignedIn: { self.signedIn },
                ask: { self.asked.append("\($0) \($1)"); return try await self.answer($0, $1) },
                askUnnamed: { self.unnamedAsks += 1; return try await self.unnamedAnswer() },
                changed: { self.changes += 1 },
                now: { self.now }
            ))
        }

        /// One more look, `seconds` later, and its request to the end.
        func look(_ keeper: VeilTicketKeeper, after seconds: TimeInterval = 0, inUse: String? = nil) async {
            now += seconds
            keeper.keep(inUse: inUse)
            await keeper.settle()
        }
    }

    private static let notFound = RPCError(code: .notFound, message: "unknown relay")
    private static let unavailable = RPCError(code: .unavailable, message: "no route")

    /// iPhone, 2026-12-20: the front that came back with a new key was not asked by, since two
    /// others passed for spares. Mutation: say no front is disputed.
    func testAFrontThatChangedItsKeyIsAskedBySparesOrNot() async {
        let world = World()
        world.addresses = ["a:443", "b:443", "changed:443"]
        for address in world.addresses { world.bearer[address] = Self.farAhead; world.keyBound[address] = Self.farAhead }
        let keeper = world.keeper()
        await world.look(keeper)
        XCTAssertEqual(world.asked, [])
        world.disputed = ["changed:443"]
        await world.look(keeper, after: 600)
        XCTAssertEqual(world.asked, ["changed:443 spares"])
    }

    /// The owner's phone, 2026-12-19: the retired front was asked for at every look.
    func testAFrontTheServerDoesNotHaveIsNotAskedByAgain() async {
        let world = World()
        world.addresses = ["retired:443", "live:443"]
        world.answer = { address, _ in
            if address == "retired:443" { throw Self.notFound }
            world.bearer[address] = Self.farAhead
            world.keyBound[address] = Self.farAhead
            return [address]
        }
        let keeper = world.keeper()

        for _ in 0..<5 { await world.look(keeper, after: 3_600) }

        XCTAssertEqual(world.asked.filter { $0.hasPrefix("retired") }.count, 1)
        XCTAssertEqual(world.asked.dropFirst().first, "live:443 bearer")
        XCTAssertEqual(keeper.heldFronts().first?.unknown, true)
    }

    /// Any other refusal may pass: the front goes behind the rest and is asked by again.
    func testAFrontAskedInVainWaitsBehindTheOthers() async {
        let world = World()
        world.addresses = ["a:443", "b:443"]
        world.answer = { _, _ in throw Self.unavailable }
        let keeper = world.keeper()

        for _ in 0..<4 { await world.look(keeper, after: 60) }

        XCTAssertEqual(world.asked, ["a:443 bearer", "b:443 bearer", "a:443 bearer", "b:443 bearer"])
        XCTAssertEqual(keeper.heldFronts().map(\.unknown), [false, false])
    }

    /// An answer that did not pass the checks stores nothing and counts as none.
    func testAnAnswerThatWasNotKeptIsInVain() async {
        let world = World()
        world.addresses = ["a:443", "b:443"]
        let keeper = world.keeper()

        await world.look(keeper)

        XCTAssertEqual(keeper.heldFronts().map(\.askedInVain), [1, 0])
        XCTAssertEqual(world.changes, 0)
    }

    func testAStoredTicketClearsWhatWasHeldAgainstTheFront() async {
        let world = World()
        world.addresses = ["a:443", "b:443"]
        world.answer = { address, _ in
            if address == "a:443" { throw Self.notFound }
            return ["b:443", "a:443"]   // the retired front is back, as an alternate
        }
        let keeper = world.keeper()

        await world.look(keeper)
        XCTAssertEqual(keeper.heldFronts().first?.unknown, true)
        await world.look(keeper, after: 60)

        XCTAssertEqual(keeper.heldFronts().map(\.unknown), [false, false])
        XCTAssertEqual(keeper.heldFronts().map(\.askedInVain), [0, 0])
        XCTAssertEqual(world.changes, 1, "the router dials from a snapshot of the fronts")
    }

    func testNothingIsAskedBetweenIntervals() async {
        let world = World()
        world.addresses = ["a:443"]
        world.answer = { _, _ in throw Self.unavailable }
        let keeper = world.keeper()

        await world.look(keeper)
        await world.look(keeper, after: 59)
        XCTAssertEqual(world.asked.count, 1)
        await world.look(keeper, after: 1)
        XCTAssertEqual(world.asked.count, 2)
    }

    /// Spares wait ten minutes; a ticket that runs out meanwhile does not wait with them.
    func testSparesHaveAnIntervalOfTheirOwn() async {
        let world = World()
        world.addresses = ["a:443"]
        world.keyBound["a:443"] = Self.farAhead
        world.answer = { address, _ in [address] }
        let keeper = world.keeper()

        await world.look(keeper)
        await world.look(keeper, after: 599)
        XCTAssertEqual(world.asked, ["a:443 spares"])
        world.keyBound["a:443"] = nil
        await world.look(keeper)
        XCTAssertEqual(world.asked, ["a:443 spares", "a:443 bearer"])
    }

    /// Every request needs a session. Asked without one it would fail and take the interval.
    func testWithoutASessionNothingIsAskedAndNoIntervalIsSpent() async {
        let world = World()
        world.addresses = ["a:443"]
        world.signedIn = false
        let keeper = world.keeper()

        await world.look(keeper)
        XCTAssertEqual(world.asked, [])
        world.signedIn = true
        await world.look(keeper)
        XCTAssertEqual(world.asked.count, 1)
    }

    func testOneRequestAtATime() async {
        let world = World()
        world.addresses = ["a:443", "b:443"]
        world.answer = { _, _ in try await Task.sleep(for: .seconds(30)); return [] }
        let keeper = world.keeper()

        keeper.keep(inUse: nil)
        while world.asked.isEmpty { await Task.yield() }
        world.now += 3_600
        keeper.keep(inUse: nil)
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(world.asked.count, 1)
        keeper.cancel()
        await keeper.settle()
    }

    /// Switching VEIL off ends the request, and that says nothing about the front.
    func testARequestWeStoppedIsNotHeldAgainstTheFront() async {
        let world = World()
        world.addresses = ["a:443"]
        world.answer = { _, _ in try await Task.sleep(for: .seconds(30)); return [] }
        let keeper = world.keeper()

        keeper.keep(inUse: nil)
        while world.asked.isEmpty { await Task.yield() }
        let stopped = Date()
        keeper.cancel()
        await keeper.settle()

        XCTAssertLessThan(Date().timeIntervalSince(stopped), 5)
        XCTAssertEqual(keeper.heldFronts().first?.askedInVain, 0)
    }

    // MARK: - No front the server knows

    func testWhenTheServerKnowsNoneOfTheFrontsAnotherIsAskedFor() async {
        let world = World()
        world.addresses = ["retired:443"]
        world.answer = { _, _ in throw Self.notFound }
        world.unnamedAnswer = { world.addresses.insert("new:443", at: 0); return "new:443" }
        let keeper = world.keeper()

        await world.look(keeper)
        XCTAssertEqual(world.unnamedAsks, 0)
        await world.look(keeper, after: 60)
        XCTAssertEqual(world.unnamedAsks, 1)
        XCTAssertEqual(world.changes, 1)
        await world.look(keeper, after: 60)
        XCTAssertEqual(world.asked.last, "new:443 bearer")
    }

    /// The server gives an account three links a day.
    func testTheUnnamedRequestFitsItsDailyShare() async {
        let world = World()
        world.addresses = ["retired:443"]
        world.answer = { _, _ in throw Self.notFound }
        let keeper = world.keeper()

        await world.look(keeper)
        for _ in 0..<(23 * 60) { await world.look(keeper, after: 60) }

        XCTAssertEqual(world.unnamedAsks, 3)
    }

    func testADeviceThatNeverHadAFrontAsksForNone() async {
        let world = World()
        let keeper = world.keeper()
        await world.look(keeper)
        XCTAssertEqual(world.unnamedAsks, 0)
        XCTAssertEqual(world.asked, [])
    }

    // MARK: - What the rules read

    func testTheHeldFrontsSayWhatTheDeviceKnows() {
        let world = World()
        world.addresses = ["a:443", "", "b:443", "a:443"]
        world.bearer["a:443"] = 5
        world.keyBound["b:443"] = 7
        let keeper = world.keeper()
        keeper.frontFailed("b:443")

        let held = keeper.heldFronts(inUse: "c:443")

        XCTAssertEqual(held.map(\.address), ["a:443", "b:443", "c:443"])
        XCTAssertEqual(held.map(\.bearerUntilS), [5, nil, nil])
        XCTAssertEqual(held.map(\.keyBoundUntilS), [nil, 7, nil])
        XCTAssertEqual(held.map(\.inUse), [false, false, true])
        XCTAssertEqual(held.map(\.failing), [false, true, false])
    }

    func testAFrontStopsFailingWhenItComesUpOrTheNetworkChanges() {
        let world = World()
        world.addresses = ["a:443", "b:443"]
        let keeper = world.keeper()
        keeper.frontFailed("a:443")
        keeper.frontFailed("b:443")
        keeper.frontCameUp("a:443")
        XCTAssertEqual(keeper.heldFronts().map(\.failing), [false, true])
        keeper.networkChanged()
        XCTAssertEqual(keeper.heldFronts().map(\.failing), [false, false])
    }

    func testATicketWithNoEndNeverEndsAndOneThatDoesNotReadIsNone() {
        XCTAssertEqual(VeilTicketReading.end(0), .max)
        XCTAssertEqual(VeilTicketReading.end(42), 42)
        XCTAssertNil(VeilTicketReading.bearerUntil("YWJjZGVm"))
        XCTAssertNil(VeilTicketReading.keyBoundUntil("YWJjZGVm"))
    }

    /// The server is not trusted to choose: an answer about another front, or of another kind,
    /// is not an answer.
    func testOnlyWhatWasAskedForIsAnAnswer() {
        func answers(_ address: String, _ version: UInt32, withKey: Bool) -> Bool {
            VeilTicketIssue.answers(address: address, version: version, askedBy: "a:443", withKey: withKey)
        }
        XCTAssertTrue(answers("a:443", 1, withKey: false))
        XCTAssertTrue(answers("a:443", 2, withKey: true))
        XCTAssertFalse(answers("b:443", 1, withKey: false))
        XCTAssertFalse(answers("a:443", 2, withKey: false))
        XCTAssertFalse(answers("a:443", 1, withKey: true))
    }
}
