//
//  OwnKeysAskedByNameTests.swift
//  ConstructMessengerTests
//
//  Two devices of one account at home asked for their account's keys without a name and spent one
//  budget between them; the first history transfer after a link was refused (todo/475, the run of
//  2026-12-29). Each test names the mutation that must redden it.
//

import GRPCCore
import XCTest
@testable import Construct_Messenger

@MainActor
final class OwnKeysAskedByNameTests: XCTestCase {
    private let own = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
    private let peer = "11111111-2222-4333-8444-555555555555"
    private let refused = RPCError(code: .resourceExhausted, message: "Too many bundle requests")

    private func session(token: String? = "t", userId: String?) -> AuthSnapshot {
        AuthSnapshot(token: token, userId: userId, deviceId: "d", expiresAt: nil)
    }

    /// Mutation: answer `.unnamed` always, or compare the ids as they are written.
    func testOurOwnKeysAreAskedAsThisDevice() {
        XCTAssertEqual(KeyCaller.asking(about: own, session: session(userId: own)), .thisDevice)
        XCTAssertEqual(KeyCaller.asking(about: own.uppercased(), session: session(userId: own)), .thisDevice)
    }

    /// The pair a sealed send hides is never named here. Mutation: answer `.thisDevice` always.
    func testAnotherAccountsKeysAreAskedWithoutAName() {
        XCTAssertEqual(KeyCaller.asking(about: peer, session: session(userId: own)), .unnamed)
    }

    /// A device that has not signed in yet can still read. Mutation: drop the check of the token, or
    /// of the empty id.
    func testWithoutASessionNobodyIsNamed() {
        XCTAssertEqual(KeyCaller.asking(about: own, session: session(token: nil, userId: own)), .unnamed)
        XCTAssertEqual(KeyCaller.asking(about: own, session: session(userId: nil)), .unnamed)
        XCTAssertEqual(KeyCaller.asking(about: "", session: session(userId: "")), .unnamed)
    }

    /// Mutation: give a read of its own channel instead of `read(keysOf:)`.
    func testEveryReadOfKeysChoosesTheNameInOnePlace() throws {
        let file = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "ConstructMessenger/Networking/gRPC/Services/KeyServiceClient.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        XCTAssertEqual(source.components(separatedBy: ".performSealedRPC(").count - 1, 1)
        XCTAssertEqual(source.components(separatedBy: "read(keysOf: userId,").count - 1, 3)
    }

    // MARK: - The wait for the other device's keys

    private func wait(answering answers: [Error?]) async -> (error: Error?, asked: Int, slept: [Duration]) {
        var asked = 0
        var slept: [Duration] = []
        do {
            _ = try await HistoryNearbyChannel.waitForPeerKeys(sleep: { slept.append($0) }) {
                defer { asked += 1 }
                if let error = asked < answers.count ? answers[asked] : answers.last ?? nil { throw error }
                return HistoryPeer(
                    deviceIdHex: "", deviceIdRaw: Data(), identityPublic: Data(),
                    hybridPublic: Data(), kyberSPKPublic: Data(), kyberSPKId: 0
                )
            }
            return (nil, asked, slept)
        } catch {
            return (error, asked, slept)
        }
    }

    /// Refused in the server's minute, it waits the minute out and goes on. Mutation: wait
    /// `peerKeysRetryDelay` after a refusal.
    func testARefusalByRateIsWaitedOut() async {
        let end = await wait(answering: [refused, refused, nil])
        XCTAssertNil(end.error)
        XCTAssertGreaterThan(end.slept.reduce(.zero, +), .seconds(60))
    }

    /// Mutation: the usual pause always, or the long one always.
    func testOnlyARefusalByRateIsWaitedOutLonger() {
        let usual = Duration.seconds(5)
        XCTAssertGreaterThan(SessionInitializationService.pause(after: refused, usual: usual), .seconds(30))
        XCTAssertEqual(SessionInitializationService.pause(after: RPCError(code: .unavailable, message: ""), usual: usual), usual)
    }

    /// Mutation: count a refusal as an attempt.
    func testARefusalByRateCostsNoAttempt() async {
        let absent = [Error?](repeating: HistoryChannelError.peerNotInDirectory, count: HistoryNearbyChannel.peerKeysAttempts - 1)
        let end = await wait(answering: [refused] + absent + [nil])
        XCTAssertNil(end.error)
    }

    /// Mutation: no limit on the waits — the test never ends.
    func testAServerThatOnlyRefusesEndsTheWait() async {
        let end = await wait(answering: [refused])
        XCTAssertEqual((end.error as? RPCError)?.code, .resourceExhausted)
        XCTAssertEqual(end.asked, SessionInitializationService.maxThrottledWaits + 1)
    }

    /// Mutation: no limit on the attempts, or `<=` for `<`.
    func testKeysThatNeverComeEndTheWait() async {
        let end = await wait(answering: [HistoryChannelError.peerNotInDirectory])
        XCTAssertNotNil(end.error)
        XCTAssertEqual(end.asked, HistoryNearbyChannel.peerKeysAttempts)
    }

    /// Mutation: drop the catch of `QrPinMismatch`.
    func testKeysOtherThanTheOnesInTheCodeStopItAtOnce() async {
        let end = await wait(answering: [HistoryError.QrPinMismatch(message: "qr_pin_mismatch")])
        guard case HistoryError.QrPinMismatch? = end.error else { return XCTFail("\(String(describing: end.error))") }
        XCTAssertEqual(end.asked, 1)
    }
}
