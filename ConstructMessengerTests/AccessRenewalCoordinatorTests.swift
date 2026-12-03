import XCTest
import GRPCCore
@testable import Construct_Messenger

/// `TokenRefreshCoordinator` does what the core's `access_renewal` rule says — one sign-in at a
/// time, at most one a minute on a route, none for a token already replaced — the same rule as
/// Android and construct-client (vault todo 378, B1). The rule's own tests are in the core; these
/// check that iOS asks it with the right facts and acts on the answer.
final class AccessRenewalCoordinatorTests: XCTestCase {

    /// Values the coordinator reads through its closures, changed by the test between calls.
    private final class Facts: @unchecked Sendable {
        private let lock = NSLock()
        private var _held: String? = "t1"
        private var _route: UInt64 = 1
        private var _nowMs: Int64 = 1_000_000
        private var _signIns = 0
        var held: String? { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
        var route: UInt64 { get { lock.withLock { _route } } set { lock.withLock { _route = newValue } } }
        var nowMs: Int64 { get { lock.withLock { _nowMs } } set { lock.withLock { _nowMs = newValue } } }
        var signIns: Int { lock.withLock { _signIns } }
        func signedIn() { lock.withLock { _signIns += 1 } }
    }

    private func coordinator(
        _ facts: Facts,
        signIn: @escaping @Sendable () async throws -> Bool = { true }
    ) -> TokenRefreshCoordinator {
        TokenRefreshCoordinator(
            performRefresh: { facts.signedIn(); return try await signIn() },
            isDirectPath: { true },
            endHeldSession: {},
            heldToken: { facts.held },
            route: { facts.route },
            nowMs: { facts.nowMs }
        )
    }

    /// A parallel call's sign-in replaced the refused token: call again with the new one, no
    /// second sign-in. Mutation: ask with `heldIsTheRefused: true` — this reddens.
    func testATokenReplacedMeanwhileIsNotSignedInAgain() async throws {
        let facts = Facts()
        facts.held = "t2"
        let answer = try await coordinator(facts).renew(refused: "t1")
        XCTAssertEqual(answer, .renewed)
        XCTAssertEqual(facts.signIns, 0)
    }

    /// Calls refused together share one sign-in. Mutation: answer `.join` with `.notRenewed`, or
    /// start a task of its own — this reddens.
    func testCallsRefusedTogetherShareOneSignIn() async throws {
        let facts = Facts()
        let coordinator = coordinator(facts) {
            try await Task.sleep(for: .milliseconds(300))
            return true
        }
        async let first = coordinator.renew(refused: "t1")
        async let second = coordinator.renew(refused: "t1")
        let answers = try await [first, second]
        XCTAssertEqual(answers, [.renewed, .renewed])
        XCTAssertEqual(facts.signIns, 1)
    }

    /// The server refuses even the token it just issued: one sign-in a minute on a route, and a new
    /// route may try at once. Mutations: a constant route; no `landed()` — this reddens.
    func testASecondSignInWithinTheMinuteOnARouteIsHeld() async throws {
        let facts = Facts()
        let coordinator = coordinator(facts)
        let started = try await coordinator.renew(refused: "t1")
        XCTAssertEqual(started, .renewed)

        facts.nowMs += 59_000
        let held = try await coordinator.renew(refused: "t1")
        XCTAssertEqual(held, .notRenewed)
        XCTAssertEqual(facts.signIns, 1)

        facts.route = 2
        let newRoute = try await coordinator.renew(refused: "t1")
        XCTAssertEqual(newRoute, .renewed)
        XCTAssertEqual(facts.signIns, 2, "a new route signs in at once")
    }

    /// No token held, nothing to renew: a sign-in without a session is the device auth's.
    /// Mutation: drop the `guard let refused` — this reddens.
    func testNoTokenStartsNoSignIn() async throws {
        let facts = Facts()
        facts.held = nil
        let answer = try await coordinator(facts).renew(refused: nil)
        XCTAssertEqual(answer, .notRenewed)
        XCTAssertEqual(facts.signIns, 0)
    }

    /// No key to sign with goes to the device auth. Mutation: map `false` to `.renewed` — reddens.
    func testNoDeviceKeyIsSaidSo() async throws {
        let facts = Facts()
        let answer = try await coordinator(facts) { false }.renewHeld()
        XCTAssertEqual(answer, .noDeviceKey)
    }

    /// A refused sign-in reaches the caller as the RPC's error, so it can tell the network from a
    /// refusal and rotate a VEIL relay. Mutation: swallow the error — this reddens.
    func testARefusedSignInThrowsItsError() async {
        let facts = Facts()
        do {
            _ = try await coordinator(facts) { throw RPCError(code: .unauthenticated, message: "no") }.renewHeld()
            XCTFail("a refused sign-in must throw")
        } catch {
            XCTAssertTrue(TokenRefreshCoordinator.isRefusal(error))
        }
    }
}
