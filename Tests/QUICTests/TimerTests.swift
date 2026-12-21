//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift open source project
//
// Copyright (c) 2026 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of Swift project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

#if !NETWORK_NO_SWIFT_QUIC

import XCTest

#if canImport(SwiftNetwork)
@_spi(Essentials) @_spi(ProtocolProvider) @testable import SwiftNetwork
@available(Network 0.1.0, *)
typealias QUICTimer = SwiftNetwork.Timer
#elseif canImport(Network)
@_spi(Essentials) @_spi(ProtocolProvider) @testable import Network
typealias QUICTimer = Network.Timer
#endif

#if canImport(SwiftNetworkTestHarness)
@_spi(TestHarness) @_spi(Essentials) @_spi(ProtocolProvider) import SwiftNetworkTestHarness
#endif

@available(Network 0.1.0, *)
let timerTestsLogPrefixer = LogPrefixer("[TimerTests]")

@available(Network 0.1.0, *)
final class TimerTests: XCTestCase {

    func testOneTimer() {
        let timer = QUICTimer(timerReference: TimerReference(), logPrefixer: timerTestsLogPrefixer)
        let semaphore = DispatchSemaphore(value: 0)
        let oneId = NetworkContext.implicitContext.onQueue {
            timer.insert(
                description: "one",
                fromNow: .milliseconds(1000),
                timerNow: .zero,
                in: &NetworkContext.implicitContext.eventContext
            ) { _, _ in
                semaphore.signal()
            }
        }
        XCTAssertEqual(timer.nextDeadline, .init(milliseconds: 1000))
        NetworkContext.implicitContext.onQueue {
            timer.timerFired(
                at: .init(milliseconds: 1000),
                in: &NetworkContext.implicitContext.eventContext
            )
        }
        XCTAssertEqual(
            semaphore.wait(timeout: DispatchTime.now() + .seconds(1)),
            DispatchTimeoutResult.success
        )
        timer.remove(oneId)
    }

    func testReschedule() {
        let timer = QUICTimer(timerReference: TimerReference(), logPrefixer: timerTestsLogPrefixer)
        let semaphore = DispatchSemaphore(value: 0)
        let oneId = NetworkContext.implicitContext.onQueue {
            timer.insert(
                description: "one-reschedule",
                timerNow: .zero,
                in: &NetworkContext.implicitContext.eventContext
            ) { _, _ in
                semaphore.signal()
            }
        }
        XCTAssertEqual(timer.nextDeadline, .zero)
        NetworkContext.implicitContext.onQueue {
            timer.reschedule(
                identifier: oneId,
                fromNow: .milliseconds(1000),
                timerNow: .zero,
                in: &NetworkContext.implicitContext.eventContext
            )
        }
        XCTAssertEqual(timer.nextDeadline, .init(milliseconds: 1000))
        NetworkContext.implicitContext.onQueue {
            timer.timerFired(
                at: .init(milliseconds: 1000),
                in: &NetworkContext.implicitContext.eventContext
            )
        }
        XCTAssertEqual(
            semaphore.wait(timeout: DispatchTime.now() + .seconds(1)),
            DispatchTimeoutResult.success
        )
        timer.remove(oneId)
    }

    func testTwoTimersAtSameTime() throws {
        let timer = QUICTimer(timerReference: TimerReference(), logPrefixer: timerTestsLogPrefixer)
        let semaphore = DispatchSemaphore(value: 0)
        let oneId = NetworkContext.implicitContext.onQueue {
            timer.insert(
                description: "one",
                fromNow: .milliseconds(1000),
                timerNow: .zero,
                in: &NetworkContext.implicitContext.eventContext
            ) { _, _ in
                semaphore.signal()
            }
        }
        let twoId = NetworkContext.implicitContext.onQueue {
            timer.insert(
                description: "two",
                fromNow: .milliseconds(1000),
                timerNow: .zero,
                in: &NetworkContext.implicitContext.eventContext
            ) { _, _ in
                semaphore.signal()
            }
        }
        XCTAssertEqual(timer.nextDeadline, .init(milliseconds: 1000))
        NetworkContext.implicitContext.onQueue {
            timer.timerFired(
                at: .init(milliseconds: 1000),
                in: &NetworkContext.implicitContext.eventContext
            )
        }
        XCTAssertNotEqual(oneId, twoId)
        XCTAssertEqual(
            semaphore.wait(timeout: DispatchTime.now() + .seconds(2)),
            DispatchTimeoutResult.success
        )
        XCTAssertEqual(
            semaphore.wait(timeout: DispatchTime.now() + .seconds(2)),
            DispatchTimeoutResult.success
        )
        timer.remove(oneId)
        timer.remove(twoId)
    }

    func testTwoTimersAtDifferentTimes() throws {
        let timer = QUICTimer(timerReference: TimerReference(), logPrefixer: timerTestsLogPrefixer)
        let semaphore = DispatchSemaphore(value: 0)
        let oneId = NetworkContext.implicitContext.onQueue {
            timer.insert(
                description: "one",
                fromNow: .milliseconds(2000),
                timerNow: .zero,
                in: &NetworkContext.implicitContext.eventContext
            ) { _, _ in
                semaphore.signal()
            }
        }
        XCTAssertEqual(timer.nextDeadline, .init(milliseconds: 2000))
        let twoId = NetworkContext.implicitContext.onQueue {
            timer.insert(
                description: "two",
                fromNow: .milliseconds(1000),
                timerNow: .zero,
                in: &NetworkContext.implicitContext.eventContext
            ) { _, _ in
                semaphore.signal()
            }
        }
        XCTAssertEqual(timer.nextDeadline, .init(milliseconds: 1000))
        NetworkContext.implicitContext.onQueue {
            timer.timerFired(
                at: .init(milliseconds: 1000),
                in: &NetworkContext.implicitContext.eventContext
            )
        }
        XCTAssertEqual(timer.nextDeadline, .init(milliseconds: 2000))
        NetworkContext.implicitContext.onQueue {
            timer.timerFired(
                at: .init(milliseconds: 2000),
                in: &NetworkContext.implicitContext.eventContext
            )
        }
        XCTAssertNotEqual(oneId, twoId)
        XCTAssertEqual(
            semaphore.wait(timeout: DispatchTime.now() + .seconds(2)),
            DispatchTimeoutResult.success
        )
        XCTAssertEqual(
            semaphore.wait(timeout: DispatchTime.now() + .seconds(2)),
            DispatchTimeoutResult.success
        )
        timer.remove(oneId)
        timer.remove(twoId)
    }

    func testRecalculateAfterMissingTimer() throws {
        let timer = QUICTimer(timerReference: TimerReference(), logPrefixer: timerTestsLogPrefixer)
        let semaphore = DispatchSemaphore(value: 0)
        let oneId = NetworkContext.implicitContext.onQueue {
            timer.insert(
                description: "one",
                fromNow: .milliseconds(1000),
                timerNow: .zero,
                in: &NetworkContext.implicitContext.eventContext
            ) { _, _ in
                semaphore.signal()
            }
        }
        XCTAssertEqual(timer.nextDeadline, .init(milliseconds: 1000))
        let twoId = NetworkContext.implicitContext.onQueue {
            timer.insert(
                description: "two",
                fromNow: .milliseconds(1000),
                timerNow: .init(milliseconds: 1500),
                in: &NetworkContext.implicitContext.eventContext
            ) { _, _ in
                semaphore.signal()
            }
        }
        // The earliest deadline (1000) is already overdue, so the pending wakeup at 1000 is kept.
        XCTAssertEqual(timer.nextDeadline, .init(milliseconds: 1000))
        NetworkContext.implicitContext.onQueue {
            timer.timerFired(
                at: .init(milliseconds: 1500),
                in: &NetworkContext.implicitContext.eventContext
            )
        }
        XCTAssertEqual(timer.nextDeadline, .init(milliseconds: 2500))
        NetworkContext.implicitContext.onQueue {
            timer.timerFired(
                at: .init(milliseconds: 2500),
                in: &NetworkContext.implicitContext.eventContext
            )
        }
        XCTAssertNotEqual(oneId, twoId)
        XCTAssertEqual(
            semaphore.wait(timeout: DispatchTime.now() + .seconds(2)),
            DispatchTimeoutResult.success
        )
        XCTAssertEqual(
            semaphore.wait(timeout: DispatchTime.now() + .seconds(2)),
            DispatchTimeoutResult.success
        )
        timer.remove(oneId)
        timer.remove(twoId)
    }

    // Test that recalculating within 1ms for future times doesn't update the timer
    func testRecalculateWithinThreshold() throws {
        let timer = QUICTimer(timerReference: TimerReference(), logPrefixer: timerTestsLogPrefixer)
        let semaphore = DispatchSemaphore(value: 0)
        let oneId = NetworkContext.implicitContext.onQueue {
            timer.insert(
                description: "one",
                fromNow: .microseconds(1_000_000),
                timerNow: .zero,
                in: &NetworkContext.implicitContext.eventContext
            ) { _, _ in
                semaphore.signal()
            }
        }
        XCTAssertEqual(timer.nextDeadline, .init(microseconds: 1_000_000))

        // Start a similar timer only 2 microseconds in the future
        let twoId = NetworkContext.implicitContext.onQueue {
            timer.insert(
                description: "two",
                fromNow: .microseconds(1_000_000),
                timerNow: .init(microseconds: 2),
                in: &NetworkContext.implicitContext.eventContext
            ) { _, _ in
                semaphore.signal()
            }
        }

        // Timer should stay the same
        XCTAssertEqual(timer.nextDeadline, .init(microseconds: 1_000_000))
        NetworkContext.implicitContext.onQueue {
            timer.timerFired(
                at: .init(microseconds: 1_000_000),
                in: &NetworkContext.implicitContext.eventContext
            )
        }
        XCTAssertNotEqual(oneId, twoId)
        XCTAssertEqual(
            semaphore.wait(timeout: DispatchTime.now() + .seconds(2)),
            DispatchTimeoutResult.success
        )
        XCTAssertEqual(
            semaphore.wait(timeout: DispatchTime.now() + .seconds(2)),
            DispatchTimeoutResult.success
        )
        timer.remove(oneId)
        timer.remove(twoId)
    }

    func testAbsoluteNow() {
        XCTAssertGreaterThan(System.Time.nowAbsoluteNanoseconds(), 0)
    }

    func testSpuriousFireRearmsRemainingTimer() {
        let timer = QUICTimer(timerReference: TimerReference(), logPrefixer: timerTestsLogPrefixer)
        let semaphore = DispatchSemaphore(value: 0)

        // A, in 2s
        let idA = NetworkContext.implicitContext.onQueue {
            timer.insert(
                description: "A",
                fromNow: .seconds(2),
                timerNow: .zero,
                in: &NetworkContext.implicitContext.eventContext
            ) { _, _ in
                XCTFail("A was disabled and must not fire")
            }
        }
        XCTAssertEqual(timer.nextDeadline, .init(.seconds(2)))

        // B, 999us after A (crucially, just before the 1ms coalescing threshold)
        let idB = NetworkContext.implicitContext.onQueue {
            timer.insert(
                description: "B",
                fromNow: .seconds(2) + .microseconds(999),
                timerNow: .zero,
                in: &NetworkContext.implicitContext.eventContext
            ) { _, _ in
                semaphore.signal()
            }
        }
        // A was earlier, deadline is unchanged
        XCTAssertEqual(timer.nextDeadline, .init(.seconds(2)))

        // Disable A. B is now the earliest *enabled* entry but the scheduled
        // time should remain at 2s (as B was within the threshold of A).
        NetworkContext.implicitContext.onQueue {
            timer.reschedule(
                identifier: idA,
                fromNow: .zero,
                timerNow: .zero,
                in: &NetworkContext.implicitContext.eventContext
            )
        }
        XCTAssertEqual(timer.nextDeadline, .init(.seconds(2)))

        // Simulate a wakeup which is 0.5ms early. With the 1ms leeway,
        // post-leeway 'now' = 2s + 500us, which is still before B's
        // deadline (2s + 999us), so B doesn't fire and the spurious path runs.
        NetworkContext.implicitContext.onQueue {
            timer.timerFired(
                at: .init(.seconds(2) - .microseconds(500)),
                in: &NetworkContext.implicitContext.eventContext
            )
        }

        // timerFired needs to rearm the wakeup.
        XCTAssertEqual(timer.nextDeadline, .init(.seconds(2) + .microseconds(999)))

        // Make sure B fires.
        NetworkContext.implicitContext.onQueue {
            timer.timerFired(
                at: .init(.seconds(2) + .microseconds(999)),
                in: &NetworkContext.implicitContext.eventContext
            )
        }
        XCTAssertEqual(
            semaphore.wait(timeout: DispatchTime.now() + .seconds(1)),
            DispatchTimeoutResult.success
        )

        timer.remove(idA)
        timer.remove(idB)
    }

    func testCancellationFollowedByCloseInsertRearmsTimer() {
        let timer = QUICTimer(timerReference: TimerReference(), logPrefixer: timerTestsLogPrefixer)
        let semaphore = DispatchSemaphore(value: 0)

        let idA = NetworkContext.implicitContext.onQueue {
            timer.insert(
                description: "A",
                fromNow: .seconds(2),
                timerNow: .zero,
                in: &NetworkContext.implicitContext.eventContext
            ) { _, _ in
                XCTFail("A was cancelled and must not fire")
            }
        }
        XCTAssertEqual(timer.nextDeadline, .init(.seconds(2)))

        // Cancel A; disarm the wakeup.
        NetworkContext.implicitContext.onQueue {
            timer.reschedule(
                identifier: idA,
                fromNow: .zero,
                timerNow: .zero,
                in: &NetworkContext.implicitContext.eventContext
            )
        }

        // Schedule a new timer.
        let idB = NetworkContext.implicitContext.onQueue {
            timer.insert(
                description: "B",
                fromNow: .seconds(2) + .microseconds(500),
                timerNow: .zero,
                in: &NetworkContext.implicitContext.eventContext
            ) { _, _ in
                semaphore.signal()
            }
        }
        XCTAssertEqual(timer.nextDeadline, .init(.seconds(2) + .microseconds(500)))
        NetworkContext.implicitContext.onQueue {
            timer.timerFired(
                at: .init(.seconds(2) + .microseconds(500)),
                in: &NetworkContext.implicitContext.eventContext
            )
        }
        XCTAssertEqual(
            semaphore.wait(timeout: DispatchTime.now() + .seconds(1)),
            DispatchTimeoutResult.success
        )

        timer.remove(idA)
        timer.remove(idB)
    }

    // A deadline that moves later keeps the pending wakeup, which then fires early, finds nothing due,
    // and re-arms for the deadline as it is by then.
    func testDeadlineMovedLaterKeepsWakeupAndRearmsWhenFiredEarly() {
        let timer = QUICTimer(timerReference: TimerReference(), logPrefixer: timerTestsLogPrefixer)
        let semaphore = DispatchSemaphore(value: 0)
        let idA = NetworkContext.implicitContext.onQueue {
            timer.insert(
                description: "A",
                fromNow: .seconds(1),
                timerNow: .zero,
                in: &NetworkContext.implicitContext.eventContext
            ) { _, _ in
                semaphore.signal()
            }
        }
        XCTAssertEqual(timer.nextDeadline, .init(.seconds(1)))

        // Move the deadline well past the 1ms threshold; the armed wakeup stays at 1s.
        NetworkContext.implicitContext.onQueue {
            timer.reschedule(
                identifier: idA,
                fromNow: .seconds(5),
                timerNow: .zero,
                in: &NetworkContext.implicitContext.eventContext
            )
        }
        XCTAssertEqual(timer.nextDeadline, .init(.seconds(1)))

        // The early wakeup finds nothing due and re-arms for the moved deadline.
        NetworkContext.implicitContext.onQueue {
            timer.timerFired(at: .init(.seconds(1)), in: &NetworkContext.implicitContext.eventContext)
        }
        XCTAssertEqual(semaphore.wait(timeout: DispatchTime.now() + .milliseconds(100)), .timedOut)
        XCTAssertEqual(timer.nextDeadline, .init(.seconds(5)))

        NetworkContext.implicitContext.onQueue {
            timer.timerFired(at: .init(.seconds(5)), in: &NetworkContext.implicitContext.eventContext)
        }
        XCTAssertEqual(
            semaphore.wait(timeout: DispatchTime.now() + .seconds(1)),
            DispatchTimeoutResult.success
        )
        timer.remove(idA)
    }

    // A deadline that moves earlier must replace the pending wakeup.
    func testDeadlineMovedEarlierRearmsWakeup() {
        let timer = QUICTimer(timerReference: TimerReference(), logPrefixer: timerTestsLogPrefixer)
        let idA = NetworkContext.implicitContext.onQueue {
            timer.insert(
                description: "A",
                fromNow: .seconds(5),
                timerNow: .zero,
                in: &NetworkContext.implicitContext.eventContext
            ) { _, _ in }
        }
        XCTAssertEqual(timer.nextDeadline, .init(.seconds(5)))
        NetworkContext.implicitContext.onQueue {
            timer.reschedule(
                identifier: idA,
                fromNow: .seconds(1),
                timerNow: .zero,
                in: &NetworkContext.implicitContext.eventContext
            )
        }
        XCTAssertEqual(timer.nextDeadline, .init(.seconds(1)))
        timer.remove(idA)
    }

    // An instance without event state cannot schedule a wakeup, so the timer must not claim one is
    // pending; otherwise a later recalculation would treat it as already scheduled.
    func testNoEventStateDoesNotClaimWakeup() {
        let timer = QUICTimer(
            identifier: InstanceIdentifier(),
            context: NetworkContext.implicitContext,
            timerReference: TimerReference(),
            logPrefixer: timerTestsLogPrefixer
        )
        let idA = NetworkContext.implicitContext.onQueue {
            timer.insert(
                description: "A",
                fromNow: .seconds(1),
                timerNow: .zero,
                in: &NetworkContext.implicitContext.eventContext
            ) { _, _ in }
        }
        XCTAssertEqual(timer.nextDeadline, .zero)

        // A later deadline must not be mistaken for "already scheduled".
        NetworkContext.implicitContext.onQueue {
            timer.reschedule(
                identifier: idA,
                fromNow: .seconds(3),
                timerNow: .zero,
                in: &NetworkContext.implicitContext.eventContext
            )
        }
        XCTAssertEqual(timer.nextDeadline, .zero)
        timer.remove(idA)
    }

    // The armed timer holds its wakeup block, and the block holds the timer. A final stop has to break
    // that cycle, or a closed connection would never release its timer.
    func testFinalStopReleasesTimer() {
        weak var weakTimer: QUICTimer?
        NetworkContext.implicitContext.onQueue {
            var eventManager = ProtocolEventManager()
            let identifier = InstanceIdentifier(
                eventManager: &eventManager,
                in: &NetworkContext.implicitContext.eventContext
            )
            do {
                let timer = QUICTimer(
                    identifier: identifier,
                    context: NetworkContext.implicitContext,
                    timerReference: TimerReference(),
                    logPrefixer: timerTestsLogPrefixer
                )
                weakTimer = timer
                _ = timer.insert(
                    description: "one",
                    fromNow: .seconds(1),
                    timerNow: .zero,
                    in: &NetworkContext.implicitContext.eventContext
                ) { _, _ in }
                XCTAssertNotEqual(timer.nextDeadline, .zero, "The timer was not armed, so no block was built")
                timer.stop(in: &NetworkContext.implicitContext.eventContext)
            }
            eventManager.unregister(in: &NetworkContext.implicitContext.eventContext)
        }
        XCTAssertNil(weakTimer, "A final stop did not release the timer")
    }
}

#endif
