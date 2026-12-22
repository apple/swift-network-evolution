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

#if canImport(BasicContainers)
import BasicContainers
internal import DequeModule
#endif

#if canImport(Glibc)
import Glibc
internal import Logging
#elseif canImport(Android)
import Android
internal import Logging
#elseif canImport(Musl)
import Musl
internal import Logging
#elseif canImport(os)
internal import os
#endif

@available(Network 0.1.0, *)
protocol TimerUser {
    var timerID: Timer.TimerID? { get set }
    func timerFired(at timeNow: NetworkClock.Instant, in eventContext: inout NetworkContext.EventContext)
}

@available(Network 0.1.0, *)
protocol NonCopyableTimerUser: ~Copyable {
    var timerID: Timer.TimerID? { get set }
    mutating func timerFired(at timeNow: NetworkClock.Instant, in eventContext: inout NetworkContext.EventContext)
}

@available(Network 0.1.0, *)
private struct TimerEntry: ~Copyable {
    let identifier: Timer.TimerID
    var deadline: NetworkClock.Instant = .zero
    let description: String
    let closure: (NetworkClock.Instant, inout NetworkContext.EventContext) -> Void

    init(
        identifier: Timer.TimerID,
        description: String,
        closure: @escaping (NetworkClock.Instant, inout NetworkContext.EventContext) -> Void
    ) {
        self.identifier = identifier
        self.description = description
        self.closure = closure
    }
    var isEnabled: Bool {
        deadline != .zero
    }
    mutating func disable() {
        deadline = .zero
    }
    mutating func schedule(fromNow: NetworkDuration, timerNow: NetworkClock.Instant) {
        // `.zero` is the disabled sentinel that `isEnabled` reads, so it cannot also mean a
        // deadline.
        precondition(fromNow != .zero)
        self.deadline = timerNow.advanced(by: fromNow)
    }
}

// TODO: convert timer to ~Copyable
@available(Network 0.1.0, *)
final class Timer: PrefixedLoggable {
    typealias TimerID = UInt16

    var log: LogPrefixer
    private var identifier: InstanceIdentifier? = nil
    private var context: NetworkContext? = nil
    private var timerReference: TimerReference
    private var nextID: TimerID = 1
    private var timerCancelled = false
    private var avoidRecalculate = false
    private var entries: NetworkUniqueDeque<TimerEntry> = .init(minimumCapacity: 4)
    #if DatapathLogging
    private let extraDebugging = true
    #else
    private let extraDebugging = false
    #endif
    var nextDeadline: NetworkClock.Instant {
        switch wakeup {
        case .armed(let instant):
            return instant
        case .idle:
            return .zero
        }
    }
    private var wakeup: WakeupState = .idle

    /// Whether the armed wakeup was left in place although the earliest deadline has since moved later.
    /// That wakeup will fire before anything is due, which is expected, not a spurious timer.
    private var isEarliestDeadlineAfterWakeup = false

    /// The block handed to the scheduler, built once and reused for every re-arm so re-arming allocates
    /// nothing. It captures the timer, so the timer holds itself until `stop(final: true)` drops it.
    private var wakeupBlock: WakeupBlock? = nil

    private enum WakeupState {
        case idle
        case armed(NetworkClock.Instant)
    }

    /// How far a deadline may move before the pending wakeup is re-armed.
    ///
    /// A deadline that shifts from e.g. 5ms out to 4.5ms out keeps the wakeup it already has, so this
    /// bounds re-arm precision independently of what the scheduler can express: the scheduler takes
    /// a `NetworkDuration` and so resolves nanoseconds, but a *revision* smaller than this is still
    /// ignored. Tightening it trades re-arms for precision and wants a benchmark behind it.
    ///
    /// It also decides whether that coalescing is attempted at all. A deadline nearer than this
    /// always re-arms, because tolerating up to a millisecond of error would dominate it: half a
    /// millisecond out, a coalesced wakeup could land after the deadline had already passed.
    static let timerThreshold = NetworkDuration.milliseconds(1)

    init(
        identifier: InstanceIdentifier,
        context: NetworkContext,
        timerReference: TimerReference,
        logPrefixer: LogPrefixer
    ) {
        self.log = logPrefixer
        self.identifier = identifier
        self.context = context
        self.timerReference = timerReference
    }

    internal init(timerReference: TimerReference, logPrefixer: LogPrefixer) {
        self.log = logPrefixer
        self.timerReference = timerReference
    }
    func insert(
        description: String,
        fromNow: NetworkDuration = .zero,
        timerNow: NetworkClock.Instant,
        in eventContext: inout NetworkContext.EventContext,
        closure: @escaping (NetworkClock.Instant, inout NetworkContext.EventContext) -> Void
    ) -> TimerID {
        let identifier = nextID
        var entry = TimerEntry(identifier: nextID, description: description, closure: closure)
        if fromNow != .zero {
            entry.schedule(fromNow: fromNow, timerNow: timerNow)
        }
        entries.append(entry)
        nextID += 1
        if !avoidRecalculate {
            recalculate(timerNow, in: &eventContext)
        }
        log.datapath("Added timer [T\(identifier)]")
        return identifier
    }

    func remove(_ identifier: TimerID) {
        // In theory, this should use find(), but that swaps entries which we don't want to do here.
        let entryCount = entries.count
        for i in 0..<entryCount {
            if entries[i].identifier == identifier {
                entries.remove(at: i)
                break
            }
        }
        log.datapath("Removing timer [T\(identifier)]")
    }

    func stop(final: Bool = true, in eventContext: inout NetworkContext.EventContext) {
        if !timerCancelled {
            log.debug("Stopping timer")
            timerCancelled = true
            wakeup = .idle
            isEarliestDeadlineAfterWakeup = false
            if let identifier {
                identifier.unscheduleWakeup(
                    timerReference: timerReference,
                    in: &eventContext
                )
            }
        }
        if final {
            // Only a final stop drops the block. A stop for "no more timers" is followed by re-arming, and
            // dropping the block there would allocate a new one.
            wakeupBlock = nil
            entries.removeAll()
            identifier = nil
        }
    }

    private func recalculate(_ now: NetworkClock.Instant, in eventContext: inout NetworkContext.EventContext) {
        if extraDebugging {
            let entryCount = entries.count
            for i in 0..<entryCount {
                if entries[i].isEnabled {
                    var fromNow: NetworkDuration = .zero
                    if entries[i].deadline > now {
                        fromNow = now.duration(to: entries[i].deadline)
                    }
                    log.datapath(
                        "Timer [T\(entries[i].identifier)] desc \(entries[i].description) deadline \(entries[i].deadline) (\(fromNow) from now)"
                    )
                } else {
                    log.datapath(
                        "Timer [T\(entries[i].identifier)] desc \(entries[i].description) (no deadline)"
                    )
                }
            }
        }
        let entryCount = entries.count
        var earliestDeadline: NetworkClock.Instant? = nil
        for i in 0..<entryCount {
            if !entries[i].isEnabled {
                continue
            }
            if earliestDeadline == nil {
                earliestDeadline = entries[i].deadline
            } else if let compareDeadline = earliestDeadline, compareDeadline > entries[i].deadline {
                earliestDeadline = entries[i].deadline
            }
        }

        guard let earliestDeadline else {
            log.debug("No more timers to run")
            stop(final: false, in: &eventContext)
            return
        }

        var delta = now.duration(to: earliestDeadline)

        // Don't allow times in the past
        if delta < .zero {
            delta = .zero
        }

        if case .armed(let nextDeadline) = wakeup {
            if earliestDeadline >= nextDeadline {
                // The pending wakeup is at or before the deadline, so it cannot be late. Loss recovery moves
                // its deadline later on nearly every ACK and send; re-arming each time would cancel and
                // schedule a scheduler entry (and an OS timer) for nothing. Leave the wakeup: when it fires
                // with nothing due, `timerFired` re-arms for the deadline as it is by then.
                isEarliestDeadlineAfterWakeup = earliestDeadline > nextDeadline
                log.datapath("Timer already scheduled earlier")
                return
            }
            // If the timer is over one millisecond in the future,
            // check if it is redundant with the existing deadline (nextDeadline).
            // This optimisation is only valid if there's a pending wakeup, otherwise
            // the timer may never fire.
            if delta > Timer.timerThreshold {
                let deadlineDifference = earliestDeadline.duration(to: nextDeadline)
                if deadlineDifference < Timer.timerThreshold && deadlineDifference > (Timer.timerThreshold * -1) {
                    // Timer is already set to within a millisecond of where it needs to be, don't schedule it
                    log.datapath("Timer already scheduled")
                    return
                }
            }
        }
        isEarliestDeadlineAfterWakeup = false

        timerCancelled = false
        let oldDeadline = nextDeadline
        wakeup = .armed(now + delta)
        log.datapath(
            "Arming timer for the next \(delta) (now \(now)), new deadline \(nextDeadline) old deadline \(oldDeadline)"
        )
        if let identifier, let context {
            // The scheduler's block is built once and reused for every re-arm, so re-arming costs no
            // allocation. Building it needs the instance's event state, so it can be `nil` until then.
            if wakeupBlock == nil {
                wakeupBlock = identifier.makeWakeupBlock(context: context) { timerState in
                    self.timerFired(at: context.now, in: &timerState)
                }
            }
            let scheduled =
                if let wakeupBlock {
                    identifier.scheduleWakeup(
                        after: delta,
                        timerReference: timerReference,
                        in: &eventContext,
                        block: wakeupBlock
                    )
                } else {
                    false
                }
            if !scheduled {
                // Nothing is pending, so the timer must not claim a wakeup. Otherwise a later, later-deadline
                // `recalculate` would see "already scheduled" and the timer would never fire.
                wakeup = .idle
                log.debug("Timer wakeup could not be scheduled, no event state")
            }
        }
    }

    private func find(_ identifier: TimerID) -> Int? {
        let entryCount = entries.count
        for i in 0..<entryCount {
            if entries[i].identifier == identifier {
                if i != 0 {
                    entries.swapAt(0, i)
                }
                return 0
            }
        }
        return nil
    }

    func reschedule(
        identifier: TimerID,
        fromNow: NetworkDuration,
        timerNow: NetworkClock.Instant,
        in eventContext: inout NetworkContext.EventContext
    ) {
        guard let index = find(identifier) else {
            return
        }
        if fromNow == .zero {
            guard entries[index].isEnabled else {
                return
            }
            entries[index].disable()
        } else {
            let newDeadline = timerNow.advanced(by: fromNow)
            guard entries[index].deadline != newDeadline else {
                // Nothing moved, so there is nothing to recalculate.
                return
            }
            entries[index].schedule(fromNow: fromNow, timerNow: timerNow)
        }
        if !avoidRecalculate {
            recalculate(timerNow, in: &eventContext)
        }
    }

    public func timerFired(
        at timeNow: NetworkClock.Instant,
        in eventContext: inout NetworkContext.EventContext
    ) {
        // Timer fired means the kernel woke us up.
        wakeup = .idle

        if _slowPath(timerCancelled) {
            log.fault("Timer fired after it was cancelled")
            return
        }
        // Due to timer leeway, we might actually be running a bit early, so
        // allow 1ms of leeway.
        let now = timeNow.advanced(by: Timer.timerThreshold)
        var ranOne = false

        avoidRecalculate = true
        if extraDebugging {
            log.datapath("Running quic timer, now \(now)")
        }
        var index = 0
        while index < entries.count {
            if extraDebugging {
                if entries[index].isEnabled && entries[index].deadline > now {
                    log.datapath(
                        "Timer [T\(entries[index].identifier)] desc \(entries[index].description) has deadline \(entries[index].deadline) > now \(now)"
                    )
                }
            }

            if entries[index].isEnabled && entries[index].deadline <= now {
                if extraDebugging {
                    log.datapath(
                        "Calling timer closure for [T\(entries[index].identifier)] (\(entries[index].description)) (deadline \(entries[index].deadline) <= now \(now))"
                    )
                }
                entries[index].disable()
                entries[index].closure(timeNow, &eventContext)
                ranOne = true
            }
            index += 1
        }

        // A wakeup left in place for a deadline that moved later is expected to find nothing due.
        let isDeadlineAfterFiredWakeup = isEarliestDeadlineAfterWakeup
        isEarliestDeadlineAfterWakeup = false
        if _slowPath(!ranOne && !isDeadlineAfterFiredWakeup) {
            let entryCount = entries.count
            for i in 0..<entryCount {
                log.error(
                    "Timer [T\(entries[i].identifier)] deadline \(entries[i].deadline), now \(now)"
                )
            }
            log.fault(
                "Spurious timer at \(now)), next deadline \(nextDeadline), cancelled? \(timerCancelled)"
            )
        }
        recalculate(timeNow, in: &eventContext)
        avoidRecalculate = false
    }
}
#endif
