//
//  TokenWalletTests.swift
//  ConstructMessengerTests
//
//  The wallet and its rule are the core's (construct-docs todo 378, B2), tested there. Here: the
//  one read of the earlier Keychain JSON, and how a failed issuance reaches the core's rule.
//

import GRPCCore
import XCTest
@testable import Construct_Messenger

final class TokenWalletTests: XCTestCase {

    private func earlier(_ tokens: [(nonce: Data, token: Data)]) -> Data {
        let rows = tokens.map { "{\"nonce\":\"\($0.nonce.base64EncodedString())\",\"token\":\"\($0.token.base64EncodedString())\"}" }
        return Data("[\(rows.joined(separator: ","))]".utf8)
    }

    /// The JSON the earlier `TokenWalletService` wrote, as the records the core imports. Mutations
    /// that redden it: token before nonce; a short token kept; the JSON keys renamed.
    func testTheEarlierJsonPacksAsNonceThenTokenWholeRecordsOnly() {
        let packed = TokenWalletService.packEarlier(earlier([
            (Data(repeating: 1, count: 32), Data(repeating: 101, count: 32)),
            (Data(repeating: 2, count: 31), Data(repeating: 102, count: 32)),
            (Data(repeating: 3, count: 32), Data(repeating: 103, count: 32)),
        ]))
        XCTAssertEqual(packed.count, 128)
        XCTAssertEqual(packed.prefix(32), Data(repeating: 1, count: 32))
        XCTAssertEqual(packed.subdata(in: 32..<64), Data(repeating: 101, count: 32))
        XCTAssertEqual(packed.subdata(in: 64..<96), Data(repeating: 3, count: 32))
        XCTAssertEqual(TokenWalletService.packEarlier(Data("not json".utf8)), Data())

        let wallet = TokenWallet()
        XCTAssertEqual(wallet.importEarlier(packed: packed), 2, "the core takes the records whole")
    }

    /// Rule 11: the earlier format is read until 2027-03-01. On that day this reddens: remove the
    /// read of `earlierKeychainKey` and `packEarlier`, and this test.
    func testTheEarlierWalletReadHasNotOutlivedItsDate() {
        XCTAssertEqual(TokenWalletService.earlierReadUntil.timeIntervalSince1970, 1_803_859_200)
        XCTAssertLessThan(Date(), TokenWalletService.earlierReadUntil, "2027-03-01: remove the earlier wallet read")
    }

    /// Mutations that redden it: the core's refusal of an answer read as a transport failure; the
    /// status code not passed; a failure without a status read as the cap.
    func testAFailedIssuanceIsReadAsTheCoreReadsIt() {
        XCTAssertEqual(BlindTokenService.outcome(of: TokenBatchError.Refused(reason: "issued 0 of 20")), .rejected)
        XCTAssertEqual(BlindTokenService.outcome(of: RPCError(code: .resourceExhausted, message: "")), .rateLimited)
        XCTAssertEqual(BlindTokenService.outcome(of: RPCError(code: .unauthenticated, message: "")), .unauthenticated)
        XCTAssertEqual(
            BlindTokenService.outcome(of: RPCError(code: .unavailable, message: "token issuance not configured")),
            .disabled
        )
        XCTAssertEqual(BlindTokenService.outcome(of: RPCError(code: .unavailable, message: "")), .transport)
        XCTAssertEqual(BlindTokenService.outcome(of: URLError(.networkConnectionLost)), .transport)
    }

    /// The server's refusal of a payment, read by the core. Mutations that redden it: another
    /// status read as a refusal; the label left with its prefix.
    func testOnlyThePrivacyPassRefusalIsRecognised() {
        XCTAssertEqual(
            StealthSendRecovery.rejectionLabel(RPCError(code: .failedPrecondition, message: "privacy_pass:double_spent")),
            "double_spent"
        )
        XCTAssertNil(StealthSendRecovery.rejectionLabel(RPCError(code: .unavailable, message: "privacy_pass:x")))
        XCTAssertNil(StealthSendRecovery.rejectionLabel(RPCError(code: .failedPrecondition, message: "other")))
    }
}
