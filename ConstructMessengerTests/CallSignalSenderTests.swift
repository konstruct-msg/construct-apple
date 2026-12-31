import SwiftProtobuf
import XCTest
@testable import Construct_Messenger

/// A call signal reaches CallManager under the sender's account, never the device id the core
/// names it by.
///
/// CallManager gates every signal on an account — blocked, callable contact. The executor used to
/// dispatch `callSignalDecrypted` itself, with the action's contact id, which is the *device* the
/// core decrypted on: the gate failed and the signal was dropped as "non-callable". Harmless while
/// sealed signals went through the router's frame branch with the account; from core 0.29 every
/// sealed signal arrived as `callSignalDecrypted`, and every incoming call was dropped
/// (2026-10-02). Now only the router, which holds the account, dispatches it.
///
/// Mutation: hand `onCallSignal` the device in the account's place, or the message id in the
/// device's — the first test reddens.
@MainActor
final class CallSignalSenderTests: XCTestCase {

    private let device = "6f5e37ac6f5e37ac6f5e37ac6f5e37ac"
    private let account = "c0d3d4a1-0000-4000-8000-0000000000cc"
    private var heard: [(account: String, device: String, callId: String)] = []

    private func router() -> MessageRouter {
        let router = MessageRouter()
        router.onCallSignal = { [weak self] in self?.heard.append(($0, $1, $2.callID)) }
        return router
    }

    private func signal(_ bytes: Data, ownCopy: Bool = false) -> CfeAction {
        .callSignalDecrypted(
            contactId: device, messageId: "m-1", protoBytes: bytes, envelope: facts(from: account, ownCopy: ownCopy)
        )
    }

    /// The device a call answers is the one the core opened the signal under — carried beside the
    /// account, not instead of it (`decisions/a-call-rings-every-device.md`).
    func testASignalIsDispatchedUnderTheAccountWithItsDevice() throws {
        let router = router()
        let bytes = try Shared_Proto_Signaling_V1_WebRTCSignal.with { $0.callID = "call-1" }.serializedData()

        SessionActionExecutor.shared.execute([.notifyNewMessage(chatId: "c", preview: "p"), signal(bytes)])

        XCTAssertEqual(heard.map(\.account), [account])
        XCTAssertEqual(heard.map(\.device), [device])
        XCTAssertEqual(heard.map(\.callId), ["call-1"])
        _ = router
    }

    /// Our own devices do not call us. Mutation: drop the `isOwnCopy` check — this reddens.
    func testASignalInACopyOfOursIsDropped() throws {
        let bytes = try Shared_Proto_Signaling_V1_WebRTCSignal.with { $0.callID = "call-1" }.serializedData()
        router().handleOpened(signal(bytes, ownCopy: true))
        XCTAssertTrue(heard.isEmpty)
    }
}
