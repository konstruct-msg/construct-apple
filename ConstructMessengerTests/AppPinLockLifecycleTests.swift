import XCTest
import enum SwiftUI.ScenePhase
@testable import Construct_Messenger

// Drive the scene transitions directly; these tests don't present system overlays or run Face ID.
final class AppPinLockLifecycleTests: XCTestCase {
    func testFaceIDInterruptionDoesNotRelockWithImmediateDelay() {
        var lifecycle = AppPinLockLifecycle()
        let now = ContinuousClock.Instant.now

        XCTAssertFalse(lifecycle.shouldLock(on: .inactive, delay: .immediate, now: now))
        XCTAssertFalse(lifecycle.shouldLock(on: .active, delay: .immediate, now: now))
    }

    func testControlCenterDoesNotStartDelayedLock() {
        var lifecycle = AppPinLockLifecycle()
        let now = ContinuousClock.Instant.now

        XCTAssertFalse(lifecycle.shouldLock(on: .inactive, delay: .thirtySeconds, now: now))
        XCTAssertFalse(lifecycle.shouldLock(on: .active, delay: .thirtySeconds, now: now.advanced(by: .seconds(31))))
    }

    func testRealBackgroundStillLocksImmediately() {
        var lifecycle = AppPinLockLifecycle()
        let now = ContinuousClock.Instant.now

        XCTAssertTrue(lifecycle.shouldLock(on: .background, delay: .immediate, now: now))
    }

    func testReturnViaInactiveStillLocksWhenBackgroundDelayExpires() {
        var lifecycle = AppPinLockLifecycle()
        let now = ContinuousClock.Instant.now
        let returnTime = now.advanced(by: .seconds(30))

        XCTAssertFalse(lifecycle.shouldLock(on: .background, delay: .thirtySeconds, now: now))
        XCTAssertFalse(lifecycle.shouldLock(on: .inactive, delay: .thirtySeconds, now: returnTime))
        XCTAssertTrue(lifecycle.shouldLock(on: .active, delay: .thirtySeconds, now: returnTime))
    }

    func testQuickReturnDoesNotLockOrLeaveAnOldBackgroundTimestamp() {
        var lifecycle = AppPinLockLifecycle()
        let now = ContinuousClock.Instant.now

        XCTAssertFalse(lifecycle.shouldLock(on: .background, delay: .thirtySeconds, now: now))
        XCTAssertFalse(lifecycle.shouldLock(on: .active, delay: .thirtySeconds, now: now.advanced(by: .seconds(29))))
        XCTAssertFalse(lifecycle.shouldLock(on: .active, delay: .thirtySeconds, now: now.advanced(by: .seconds(31))))
    }
}
