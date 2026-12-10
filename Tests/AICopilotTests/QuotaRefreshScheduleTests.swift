import Foundation
import XCTest
@testable import AICopilot

/// Synthetic timing checks only: no clock, no engine, no Keychain, no network.
final class QuotaRefreshScheduleTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func deadline(
        _ trigger: QuotaRefreshSchedule.Trigger,
        interval: TimeInterval,
        lastCheckAt: Date? = nil,
        lastFinishedAt: Date? = nil
    ) -> Date {
        QuotaRefreshSchedule.nextDeadline(
            trigger: trigger,
            now: now,
            interval: interval,
            lastCheckAt: lastCheckAt,
            lastFinishedAt: lastFinishedAt
        )
    }

    func testLaunchLeavesThePersistedCacheOnScreenFirst() {
        let next = deadline(
            .launch,
            interval: 300,
            lastCheckAt: now,
            lastFinishedAt: now
        )
        XCTAssertEqual(
            next.timeIntervalSince(now),
            QuotaRefreshSchedule.launchDelay,
            accuracy: 0.0001
        )
    }

    func testNormalCycleWaitsOneIntervalAfterTheLastCheck() {
        let next = deadline(.afterCheck, interval: 300, lastCheckAt: now)
        XCTAssertEqual(
            next.timeIntervalSince(now),
            300,
            accuracy: 0.0001
        )
    }

    func testLongRunMovesTheNextCheckToIntervalAfterFinish() {
        let check = now
        let finish = now.addingTimeInterval(90)
        let next = deadline(
            .afterCheck,
            interval: 60,
            lastCheckAt: check,
            lastFinishedAt: finish
        )
        XCTAssertEqual(next.timeIntervalSince(finish), 60, accuracy: 0.0001)
        XCTAssertGreaterThan(next, check.addingTimeInterval(60))
    }

    func testOverdueAnchorIsCoalescedInsteadOfSpinning() {
        // A check that found every target in 429/backoff must not re-enter
        // immediately just because the last finish is old.
        let next = deadline(
            .afterCheck,
            interval: 60,
            lastCheckAt: now.addingTimeInterval(-3_600),
            lastFinishedAt: now.addingTimeInterval(-3_500)
        )
        XCTAssertEqual(
            next.timeIntervalSince(now),
            QuotaRefreshSchedule.coalesceDelay,
            accuracy: 0.0001
        )
    }

    func testIntervalChangeUsesTheNewIntervalWithoutABurst() {
        let next = deadline(
            .intervalChange,
            interval: 90,
            lastCheckAt: now.addingTimeInterval(-3_600)
        )
        XCTAssertEqual(
            next.timeIntervalSince(now),
            QuotaRefreshSchedule.coalesceDelay,
            accuracy: 0.0001
        )

        let future = deadline(
            .intervalChange,
            interval: 300,
            lastCheckAt: now
        )
        XCTAssertEqual(future.timeIntervalSince(now), 300, accuracy: 0.0001)
    }

    func testWakeWaitsForOneSettleWindowWhenDue() {
        let next = deadline(
            .wake,
            interval: 300,
            lastCheckAt: now.addingTimeInterval(-600)
        )
        XCTAssertEqual(
            next.timeIntervalSince(now),
            QuotaRefreshSchedule.wakeSettleDelay,
            accuracy: 0.0001
        )
    }

    func testWakeKeepsTheFutureCadenceWhenNotDue() {
        let check = now.addingTimeInterval(-10)
        let next = deadline(.wake, interval: 300, lastCheckAt: check)
        XCTAssertEqual(
            next.timeIntervalSince(check),
            300,
            accuracy: 0.0001
        )
    }
}
