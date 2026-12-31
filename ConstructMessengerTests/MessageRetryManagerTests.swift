import XCTest
@testable import Construct_Messenger

/// What a retry may send.
final class MessageRetryManagerTests: XCTestCase {

    /// A held copy goes whatever the row looks like; without one, only what encrypts from the row.
    ///
    /// Mutations: drop `isHeld`, `hasPlaintext` or the media condition.
    func testARetrySendsWhatIsHeldOrWhatItCanEncryptAgain() {
        func can(_ type: MessageContentType, plaintext: Bool, held: Bool) -> Bool {
            MessageRetryManager.canSendAgain(contentType: type, hasPlaintext: plaintext, isHeld: held)
        }
        XCTAssertTrue(can(.regular, plaintext: true, held: false))
        XCTAssertTrue(can(.regular, plaintext: false, held: true))
        XCTAssertFalse(can(.regular, plaintext: false, held: false))
        XCTAssertTrue(can(.media, plaintext: true, held: true))
        XCTAssertTrue(can(.media, plaintext: false, held: true))
        XCTAssertFalse(can(.media, plaintext: true, held: false), "its uploads may be gone from the server")
    }
}
