//
//  SignOutEndsTheCallTests.swift
//  ConstructMessengerTests
//
//  A device the account leaves is in no call (todo/406). 2026-12-10: a Mac was removed from its
//  account and wiped at 15:14:50, and its video call went on until a person ended it at 15:17:59.
//

import XCTest
@testable import Construct_Messenger

@MainActor
final class SignOutEndsTheCallTests: XCTestCase {

    private let manager = CallManager.shared

    override func setUp() async throws {
        try await super.setUp()
        // The end records the call; not in the simulator's app store.
        LocalRepositories.useCallsForTesting(PersistenceController(inMemory: true).container)
    }

    override func tearDown() async throws {
        manager.endActiveCall(reason: .local("test"), reportToCallKit: false)
        manager.dismissEndedCall()
        LocalRepositories.useCallsForTesting(nil)
        try await super.tearDown()
    }

    func testTheCallEndsAndThePeerIsTold() async throws {
        let session = CallSession(id: "signed-out", uuid: UUID(), peerUserId: "peer",
                                  peerName: "", direction: .outgoing)
        manager.begin(session: session, initialState: .dialing(session))
        XCTAssertEqual(manager.withMachine { $0.dial(callId: session.id, peerUserId: "peer", nowMs: CallManager.nowMs()) }, .start)
        manager.withMachine { $0.offerSent(devices: ["d1"]) }
        let (sent, outbound) = AsyncStream<Shared_Proto_Signaling_V1_SignalRequest>.makeStream()
        try XCTUnwrap(manager.active).stream = SignalStream(
            streamTask: Task {}, outboundContinuation: outbound,
            accepted: AsyncStream { _ in }, incoming: AsyncStream { _ in }
        )

        AuthViewModel.endCallBeforeTeardown()

        outbound.finish()
        XCTAssertNil(manager.active)
        XCTAssertNil(manager.machine.active())
        var hangups = 0
        for await request in sent {
            if case .routedSignal(let routed) = request.request, case .hangup = routed.signal.signal { hangups += 1 }
        }
        XCTAssertEqual(hangups, 1)
    }

    /// The three ways an account leaves a device. The call ends before what its hangup needs —
    /// the session, the stream, the keys — is taken apart.
    func testEveryTeardownEndsTheCallFirst() throws {
        try assertEndsTheCall(
            in: "AuthViewModel+Teardown.swift", function: "func logout() {",
            before: "AuthServiceClient.shared.logout()"
        )
        try assertEndsTheCall(
            in: "AuthViewModel+Teardown.swift", function: "func performLocalSignOut() {",
            before: "MessageStreamManager.shared.disconnect()"
        )
        try assertEndsTheCall(
            in: "AuthViewModel.swift", function: "func handleDeleteAccountSuccess() {",
            before: "AuthSessionManager.shared.clearSession()"
        )
    }

    private func assertEndsTheCall(in file: String, function: String, before step: String) throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("ConstructMessenger/ViewModels/\(file)"),
            encoding: .utf8
        )
        let start = try XCTUnwrap(source.range(of: function))
        let body = source[start.upperBound...]
        let end = try XCTUnwrap(body.range(of: "\n    }\n"))
        let lines = body[..<end.lowerBound].split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let call = try XCTUnwrap(lines.firstIndex(of: "Self.endCallBeforeTeardown()"), "\(function) does not end the call")
        let other = try XCTUnwrap(lines.firstIndex { $0.contains(step) }, "\(function) has no \(step)")
        XCTAssertLessThan(call, other, function)
    }
}
