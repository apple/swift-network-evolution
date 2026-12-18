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
typealias AckBlock = (start: PacketNumber, end: PacketNumber)

// ACK state per packet number space.
@available(Network 0.1.0, *)
struct AckSpace: ~Copyable, PrefixedLoggable {
    var log: LogPrefixer
    var blocks: [AckBlock] = []
    var largestTimestamp: NetworkClock.Instant = .zero
    var delay = UInt64(0)
    var lastCECount = 0
    var lastGenerationCountUpdate: NetworkClock.Instant = .zero
    var largestAckElicitingPNReceived: PacketNumber = .none
    var largestPNReceived: PacketNumber = .none
    var generationCount = 0
    // Do we need to send this ACK?  If we just added a non
    // ACK-eliciting packet to the list, then we don't need to send an
    // ACK.
    var needsTransmission = true

    init(logPrefixer: LogPrefixer) {
        self.log = logPrefixer
    }

    mutating func append(
        _ packetNumber: PacketNumber,
        packetNumberSpace: PacketNumberSpace,
        now: NetworkClock.Instant
    ) {
        log.datapath(
            "Appending pn \(packetNumber) for space \(packetNumberSpace)"
        )

        var oldLargest: PacketNumber
        if let last = blocks.last {
            oldLargest = last.end
        } else {
            oldLargest = PacketNumber.max
            largestTimestamp = now
        }
        // Case 0: empty list.
        // N.B.: we return early in this case.
        if blocks.isEmpty {
            let block = AckBlock(packetNumber, packetNumber)
            blocks.append(block)
            largestTimestamp = now
            evaluateCompression(packetNumber: packetNumber, oldLargest: oldLargest)
            // N.B.: no need to call coalesce()
            return
        }
        // Case 1: extends an existing block
        // N.B.: we walk the array backwards because it's likely that we'll
        // find a matching block at the end of the array.
        var handled = false
        for index in blocks.indices.reversed() {
            if packetNumber >= blocks[index].start && packetNumber <= blocks[index].end {
                // Duplicate packet number, ignore.
                handled = true
                break
            }
            if blocks[index].start != 0 && packetNumber == blocks[index].start - Int64(1) {
                blocks[index].start -= 1
                handled = true
                // Merge both blocks
                if index > 0 && blocks[index - 1].end == blocks[index].start - 1 {
                    // Absorb blocks[index] into blocks[index - 1] and drop the now-redundant block.
                    blocks[index - 1].end = blocks[index].end
                    blocks.remove(at: index)
                }
                break
            }

            if blocks[index].end != PacketNumber.max
                && packetNumber == blocks[index].end + Int64(1)
            {
                blocks[index].end += 1
                handled = true
                // Merge both blocks
                if index + 1 < blocks.count && blocks[index + 1].start == blocks[index].end + 1 {
                    blocks[index].end = blocks[index + 1].end
                    blocks.remove(at: index + 1)
                }
                break
            }
            if packetNumber > blocks[index].end {
                // Since the blocks are in order, we can stop
                // iterating here as the next blocks are not
                // going to match.
                break
            }
        }
        if !handled {
            // Case 2: insert a new ACK block in the list.
            let block = AckBlock(packetNumber, packetNumber)
            var candidateBlockIndex = 0
            for index in blocks.indices.reversed() {
                if blocks[index].end < packetNumber {
                    candidateBlockIndex = index + 1
                    break
                }
            }
            blocks.insert(block, at: candidateBlockIndex)
        }
        if packetNumber > oldLargest {
            largestTimestamp = now
        }
        evaluateCompression(packetNumber: packetNumber, oldLargest: oldLargest)
    }

    // Received an ACK for our ACK.
    mutating func acknowledged(between startPN: PacketNumber, and endPN: PacketNumber) {
        let index = blocks.firstIndex(where: { $0.start == startPN && $0.end == endPN })
        if let index {
            log.datapath(
                "Removing ACK block \(startPN.value)-\(endPN.value) at index \(index), current block count: \(blocks.count)"
            )
            blocks.remove(at: index)
            // The next ACK must not be compressed.
            generationCount += 1
        }
        // N.B.: don't set needsTransmission to true because we
        // are removing a packet number and we are sure the
        // peer received our ACK (this is the ACK-of-an-ACK
        // routine after all).
    }

    mutating func evaluateCompression(
        packetNumber: PacketNumber,
        oldLargest: PacketNumber
    ) {
        if oldLargest == PacketNumber.max {
            // We haven't yet sent an ACK or we have no
            // existing blocks so don't compress.
            generationCount += 1
        } else if packetNumber == oldLargest {
            // Already processed.
            return
        } else if packetNumber.value != oldLargest.value + 1 {
            // We're only allowed to compress ACKs that
            // increment the `largest` field.
            // Since this ACK changes a range, we shouldn't
            // compress it.
            generationCount += 1
        } else if _slowPath(packetNumber < oldLargest) {
            log.fault("PacketNumber \(packetNumber) < oldest \(oldLargest)")
        }
    }

    fileprivate func consistencyCheck() -> Bool {
        for (index, block) in blocks.enumerated() {
            if block.start > block.end {
                return false
            }
            var next: AckBlock? = nil
            if index < blocks.count - 1 {
                next = blocks[index + 1]
            }
            if let next = next, block.end >= next.start {
                return false
            }
        }
        return true
    }

    mutating func updateLargestAckElicitingPacketNumber(_ packetNumber: PacketNumber) {
        if packetNumber > largestAckElicitingPNReceived {
            largestAckElicitingPNReceived = packetNumber
        }
    }

    mutating func updateLargestPacketNumber(_ packetNumber: PacketNumber) {
        if packetNumber > largestPNReceived {
            largestPNReceived = packetNumber
        }
    }

    mutating func build(
        packetNumberSpace: PacketNumberSpace,
        delayExponent: Int,
        delaySize: Int = 0,
        setAckFrame: (PacketNumberSpace, consuming QUICFrame, Bool) -> Void,
        ecnCounter: ECNCounter?,
        now: NetworkClock.Instant
    ) -> Int {
        guard blocks.first != nil && needsTransmission == true, let lastBlock = blocks.last else {
            log.datapath(
                "No ACKs to send for \(packetNumberSpace) (needsTransmission \(needsTransmission))"
            )
            return 0
        }
        guard _slowPath(largestTimestamp != .zero) else {
            log.debug("Largest PN receive time can't be 0 (\(packetNumberSpace))")
            return 0
        }
        let largest = lastBlock.end
        log.datapath("Processing ACKs for \(packetNumberSpace)")
        // The ACK delay is measured from the receipt of the largest packet
        // number to the time this frame is built (RFC 9000 Section 13.2.5).
        switch packetNumberSpace {
        case .initial, .handshake:
            delay = 0
        case .applicationData:
            // ACK Delay is an unsigned varint (RFC 9000 Section 19.3), and `UInt64` traps on a
            // negative `Int64`. Clamp rather than widen: a delay measured as negative has no
            // representation on the wire other than zero.
            let elapsed = max(.zero, largestTimestamp.duration(to: now))
            delay = UInt64(elapsed.microseconds) >> delayExponent
        }
        var ackFrame: FrameAck? = nil
        var len = FrameType.ack.rawValue.variableLengthSize
        if delaySize > 0 {
            len += UInt64(largest.value).variableLengthSize + delaySize
        } else {
            len += UInt64(largest.value).variableLengthSize
            len += UInt64(delay).variableLengthSize
            var ack = FrameAck(
                packetNumberSpace: packetNumberSpace,
                largest: largest,
                delay: UInt64(delay)
            )
            if let ecnCounter {
                ack.ecnCounter = ecnCounter
            }
            ackFrame = consume ack
        }
        var blockCount = 0
        for index in blocks.indices.reversed() {
            let currentBlock = blocks[index]
            let blockSpan = currentBlock.end - currentBlock.start
            len += blockSpan.value.variableLengthSize
            blockCount += 1
            // N.B.: we're reversing the list
            if index > 0 {
                let prevBlock = blocks[index - 1]
                let gap = currentBlock.start - prevBlock.end - 2
                len += gap.value.variableLengthSize
                ackFrame?.addRange(gap: gap, range: blockSpan)
            } else {
                ackFrame?
                    .addRange(
                        gap: PacketNumber.initial,
                        range: blockSpan
                    )
            }
        }
        len += UInt64(blockCount).variableLengthSize
        if let ecnCounter {
            let ackECN = ecnCounter.ce > 0 || ecnCounter.ect0 > 0 || ecnCounter.ect1 > 0
            if ackECN {
                len += UInt64(ecnCounter.ect0).variableLengthSize
                len += UInt64(ecnCounter.ect1).variableLengthSize
                len += UInt64(ecnCounter.ce).variableLengthSize
                if lastCECount != ecnCounter.ce {
                    // Increase the generation count when the CE
                    // marking changes.
                    generationCount += 1
                }
                lastCECount = ecnCounter.ce
            }
        }
        var frame: QUICFrame? = nil
        if let ackFrame {
            frame = .ack(frame: ackFrame)
        }
        if let frame {
            setAckFrame(packetNumberSpace, frame, (blockCount > Ack.pingThreshold))
        }
        if blockCount > Ack.maxAckBlocks {
            blocks.removeFirst()
            generationCount += 1
        }

        return len
    }

    func packetsMissingBetween(
        packetNumberLow: PacketNumber,
        packetNumberHigh: PacketNumber
    ) -> Bool {
        // TODO: While this algorithm is O(1), which is great, it does not
        // correctly handle the case where the both packetNumberLow and packetNumberHigh
        // are earlier than all of the packets in the largestBlock.
        // As a consequence it will return true in some case where it should
        // not. We should evaluate the tradeoff between making this code
        // slower but detecting gaps correctly.
        guard packetNumberLow < packetNumberHigh else {
            return false
        }
        guard let largestBlock = self.blocks.last else {
            // No packets have been received.
            return false
        }
        guard packetNumberHigh <= largestBlock.end + Int64(1) else {
            // There is a gap between the previously highest received
            // packet and packetNumberHigh.
            return true
        }
        guard packetNumberLow < largestBlock.end else {
            // No packets have been received which have higher numbers
            // than packetNumberLow, so there can not be a gap.
            return false
        }
        guard largestBlock.start > packetNumberLow + Int64(1) else {
            // All packets with higher numbers than packetNumberLow are in the last
            // block and have been received, or packetNumberLow is covered by the
            // last block.
            return false
        }
        return true
    }
}

@available(Network 0.1.0, *)
struct AckBlockIterator: IteratorProtocol {
    typealias Element = AckBlock

    var index = 0
    var largest: PacketNumber
    let oldestPacketNumber: PacketNumber
    let ranges: ArraySlice<FrameAckRange>

    @inlinable
    @inline(always)
    init(_ sequence: AckBlockSequence) {
        self.ranges = sequence.ranges[...]
        self.largest = sequence.largest
        self.oldestPacketNumber = sequence.oldestPacketNumber
    }

    @inlinable
    @inline(always)
    mutating func next() -> AckBlock? {
        while true {
            guard index < ranges.count else {
                return nil
            }
            let range = ranges[index].range
            let nextGap: PacketNumber? = index + 1 != ranges.count ? ranges[index + 1].gap : nil
            guard let block = Ack.decodeStep(largest: &largest, range: range, nextGap: nextGap) else {
                return nil
            }
            index += 1
            if block.end < oldestPacketNumber {
                continue
            } else {
                return block
            }
        }
    }
}

@available(Network 0.1.0, *)
struct AckBlockSequence: Sequence {
    let largest: PacketNumber
    let oldestPacketNumber: PacketNumber
    let ranges: [FrameAckRange]

    @inlinable
    @inline(always)
    init(largest: PacketNumber, ranges: [FrameAckRange], oldestPacketNumber: PacketNumber) {
        self.largest = largest
        self.ranges = ranges
        self.oldestPacketNumber = oldestPacketNumber
    }

    @inlinable
    @inline(always)
    func makeIterator() -> AckBlockIterator {
        AckBlockIterator(self)
    }
}

@available(Network 0.1.0, *)
struct Ack: ~Copyable, PrefixedLoggable, NonCopyableTimerUser {
    var log: LogPrefixer

    // When an outgoing ACK reports more than this many blocks (i.e. this many gaps
    // in the packet numbers we've received), we piggyback a PING frame. An ACK
    // frame is not ack-eliciting on its own, so the peer is not obliged to
    // acknowledge it; the PING makes the packet ack-eliciting, forcing the peer to
    // ACK it. That ack-of-ack lets us confirm the peer saw our gap report and prune
    // the corresponding ACK blocks, keeping the list from growing.
    static let pingThreshold = 5

    // Upper bound on the number of ACK blocks (ranges) we track per packet number
    // space. A peer that sends highly fragmented or persistently reordered traffic
    // would otherwise grow this list without bound, inflating both memory use and
    // the size of the ACK frames we emit. When the count exceeds this limit we drop
    // the oldest (lowest-PN) block as each ACK is built, trimming the list back
    // toward the cap.
    static let maxAckBlocks = 256

    // Number of consecutive packets to ACK immediately (bypassing the ACK delay
    // timer) after entering aggressive-ACK mode via ackAgressively(). The
    // counter is seeded with this value and decremented on each ACK sent; while it
    // is non-zero we send ACKs without waiting, which speeds up loss recovery and
    // RTT sampling during sensitive phases.
    static let immediateAcks = 8

    static let defaultPacketThreshold = 128
    static let defaultDelayExponent = 3 /* 2 ** 3 */

    static let defaultMaxDelay: NetworkDuration = .milliseconds(25)

    static let maxDelayExponent = 20  // Values above 20 are invalid
    static let maxDelay: NetworkDuration = .milliseconds(1 << 14)  // Values above 2^14ms are invalid

    private var initialAckSpace: AckSpace
    private var handshakeAckSpace: AckSpace
    private var applicationAckSpace: AckSpace

    var localDelayExponent = Ack.defaultDelayExponent
    var remoteDelayExponent = Ack.defaultDelayExponent

    var unackedPacketCount = 0
    var lastSentTime: NetworkClock.Instant = .zero
    var timerID: Timer.TimerID? = nil
    var connection: QUICConnection?
    var disableAckCompression: Bool = false

    struct Flags: OptionSet {
        init(rawValue: Self.RawValue) {
            self.rawValue = rawValue
        }
        var rawValue: UInt8
        static let timerScheduled = Flags(rawValue: 1 << 0)
    }
    var flags: Flags = Flags()
    var timerScheduled: Bool {
        get { flags.contains(.timerScheduled) }
        set { if newValue { flags.insert(.timerScheduled) } else { flags.remove(.timerScheduled) } }
    }

    // Fixed size used for ack delay.
    // MUST be used only for testing
    var delaySize = 0

    var immediateAcks = 0
    var packetThreshold = Ack.defaultPacketThreshold
    var sentFrequencyThreshold = 0
    // Our max ACK delay. (microseconds)
    var maxDelay = Ack.defaultMaxDelay
    // Timestamp when last ACK_FREQUENCY frame was sent.
    var sentFrequencyTimestamp = UInt64(0)
    // Next ACK_FREQUENCY sequence number to send.
    var nextFrequencySequence = 0
    // Sequence number of the last received ACK_FREQUENCY frame.
    var receivedFrequencySequence = 0

    init(connection: QUICConnection? = nil, timerID: Timer.TimerID? = 0, logPrefixer: LogPrefixer) {
        self.connection = connection
        self.timerID = timerID
        self.log = logPrefixer
        self.initialAckSpace = AckSpace(logPrefixer: logPrefixer)
        self.handshakeAckSpace = AckSpace(logPrefixer: logPrefixer)
        self.applicationAckSpace = AckSpace(logPrefixer: logPrefixer)
    }

    mutating func reset(in eventContext: inout NetworkContext.EventContext) {
        connection?.timer.stop(in: &eventContext)
        connection = nil
    }

    deinit {
        if let timerID = timerID {
            connection?.timer.remove(timerID)
        }
    }

    mutating func timerFired(at timeNow: NetworkClock.Instant, in eventContext: inout NetworkContext.EventContext) {
        log.datapath("Delayed ACK timer fired")
        if let connection = connection {
            if sendPending(
                isAckSet: connection.isAckSet,
                setAckFrame: connection.scheduleAckFrame,
                ecn: connection.ecn,
                now: timeNow,
                in: &eventContext
            ) {
                connection.sendFrames(delayedACK: true, in: &eventContext)

                // An ACK-only packet is not ack-eliciting, so once it is sent
                // there is nothing left in pending items or in recovery to
                // observe. This is the only place that can return the
                // connection to idle after a delayed ACK.
                connection.checkConnectionIdle(unackedPacketCount: unackedPacketCount, in: &eventContext)
            }
        }
    }

    @discardableResult
    mutating func withAckSpace<Result: ~Copyable>(
        for packetNumberSpace: PacketNumberSpace,
        closure: (_: inout AckSpace) -> Result
    ) -> Result {
        switch packetNumberSpace {
        case .applicationData:
            return closure(&applicationAckSpace)
        case .handshake:
            return closure(&handshakeAckSpace)
        case .initial:
            return closure(&initialAckSpace)
        }
    }

    mutating func append(
        packetNumberSpace: PacketNumberSpace,
        packetNumber: PacketNumber,
        now: NetworkClock.Instant
    ) {
        withAckSpace(for: packetNumberSpace) { ackSpace in
            ackSpace.append(packetNumber, packetNumberSpace: packetNumberSpace, now: now)
        }
    }

    mutating func packetsMissingBetween(
        packetNumberSpace: PacketNumberSpace,
        packetNumberLow: PacketNumber,
        packetNumberHigh: PacketNumber
    ) -> Bool {
        withAckSpace(for: packetNumberSpace) { ackSpace in
            ackSpace.packetsMissingBetween(
                packetNumberLow: packetNumberLow,
                packetNumberHigh: packetNumberHigh
            )
        }
    }

    @inline(always)
    func ackRequiresAssembly(
        packetNumberSpace: PacketNumberSpace
    ) -> Bool {
        switch packetNumberSpace {
        case .applicationData:
            return (applicationAckSpace.needsTransmission && applicationAckSpace.blocks.count > 0)
        case .handshake:
            return (handshakeAckSpace.needsTransmission && handshakeAckSpace.blocks.count > 0)
        case .initial:
            return (initialAckSpace.needsTransmission && initialAckSpace.blocks.count > 0)
        }
    }

    mutating func assemble(
        for packetNumberSpace: PacketNumberSpace,
        isAckSet: Bool,
        setAckFrame: (PacketNumberSpace, consuming QUICFrame, Bool) -> Void,
        ecnCounter: ECNCounter?,
        now: NetworkClock.Instant
    ) -> Bool {
        var shouldSend = false
        if isAckSet {
            log.datapath("ACK frame already in the builder")
            shouldSend = true
        } else {
            let delayExponent = localDelayExponent
            withAckSpace(for: packetNumberSpace) {
                ackSpace in
                // We may be bundling an ACK, so set this to false to avoid sending
                // another ACK when the delayed ACK timer fires.
                let ackSize = ackSpace.build(
                    packetNumberSpace: packetNumberSpace,
                    delayExponent: delayExponent,
                    setAckFrame: setAckFrame,
                    ecnCounter: ecnCounter,
                    now: now
                )
                shouldSend = ackSize > 0
                ackSpace.needsTransmission = false
            }
        }
        return shouldSend
    }

    mutating func assemble(
        for path: inout QUICPath,
        delayExponent: Int,
        isAckSet: (PacketNumberSpace) -> Bool,
        setAckFrame: (PacketNumberSpace, consuming QUICFrame, Bool) -> Void,
        ecn: borrowing ECN,
        now: NetworkClock.Instant
    ) -> Bool {
        var shouldSend = false
        for packetNumberSpace in PacketNumberSpace.allCases {
            // if ACK is already set, would we want to replace it?
            if isAckSet(packetNumberSpace) {
                log.datapath("ACK frame already in the builder")
                shouldSend = true
            } else {
                withAckSpace(for: packetNumberSpace) {
                    ackSpace in
                    if ackSpace.needsTransmission {
                        var ecnCounter: ECNCounter? = nil
                        path.withECNState { ecnState in
                            let ecnCounters = ecnState.ecnCounters(
                                ecn: ecn,
                                packetNumberSpace: packetNumberSpace
                            )
                            if !ecnCounters.rxECNPackets.isEmpty {
                                ecnCounter = ecnCounters.rxECNPackets
                            }
                        }
                        let ackSize = ackSpace.build(
                            packetNumberSpace: packetNumberSpace,
                            delayExponent: delayExponent,
                            setAckFrame: setAckFrame,
                            ecnCounter: ecnCounter,
                            now: now
                        )
                        shouldSend = shouldSend || ackSize > 0
                        ackSpace.needsTransmission = false
                    }
                }
            }
        }
        return shouldSend
    }

    mutating func sent(_ sentTime: NetworkClock.Instant) {
        unackedPacketCount = 0
        lastSentTime = sentTime
        if immediateAcks > 0 {
            immediateAcks -= 1
        }
    }

    private mutating func schedulePending(
        on path: inout QUICPath,
        isAckSet: (PacketNumberSpace) -> Bool,
        setAckFrame: (PacketNumberSpace, consuming QUICFrame, Bool) -> Void,
        ecn: borrowing ECN,
        now: NetworkClock.Instant
    ) -> Bool {
        // N.B.: sent() is called by the connection once the ACK is actually
        // written into a packet.
        let shouldSend = assemble(
            for: &path,
            delayExponent: localDelayExponent,
            isAckSet: isAckSet,
            setAckFrame: setAckFrame,
            ecn: ecn,
            now: now
        )
        log.datapath("\(shouldSend)")
        return shouldSend
    }

    mutating func sendPending(
        isAckSet: (PacketNumberSpace) -> Bool,
        setAckFrame: (PacketNumberSpace, consuming QUICFrame, Bool) -> Void,
        ecn: borrowing ECN,
        now: NetworkClock.Instant,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        guard let connection else {
            return false
        }
        let shouldSend =
            connection.withCurrentPath { (path: inout QUICPath) in
                schedulePending(
                    on: &path,
                    isAckSet: isAckSet,
                    setAckFrame: setAckFrame,
                    ecn: ecn,
                    now: now
                )
            } ?? false
        if timerScheduled, let timerID = timerID {
            connection.timer.reschedule(
                identifier: timerID,
                fromNow: .zero,
                timerNow: now,
                in: &eventContext
            )
            timerScheduled = false
        }
        return shouldSend
    }

    @inline(always)
    fileprivate static func decodeStep(
        largest: inout PacketNumber,
        range: PacketNumber,
        nextGap: PacketNumber?
    ) -> AckBlock? {
        guard range <= largest else {
            // Guard against underflow
            return nil
        }
        let smallest = largest - range
        let savedLargest = largest
        // Only recompute `largest` if we are iterating again.
        // Otherwise, we might end up with an integer underflow.
        if let nextGap {
            guard smallest >= 2 else {
                // Guard against underflow
                return nil
            }
            guard nextGap <= smallest - 2 else {
                // Guard against underflow
                return nil
            }
            largest = smallest - nextGap - 2
        }
        return (start: smallest, end: savedLargest)
    }

    /// Decodes the ACK ranges of `ranges`, calling `body` with each resulting
    /// block, without copying `ranges` out to a heap-allocated array.
    private static func withBlocks(
        largest startingLargest: PacketNumber,
        ranges: borrowing SmallArray<FrameAckRange>,
        oldestPacketNumber: PacketNumber,
        _ body: (AckBlock) -> Void
    ) {
        var largest = startingLargest
        var index = 0
        let count = ranges.count
        while index < count {
            let range = ranges[index].range
            let nextGap: PacketNumber? = index + 1 != count ? ranges[index + 1].gap : nil
            guard let block = decodeStep(largest: &largest, range: range, nextGap: nextGap) else {
                return
            }
            index += 1
            if block.end >= oldestPacketNumber {
                body(block)
            }
        }
    }

    /// Decodes the ACK ranges of a `FrameAck`, calling `body` with each block.
    static func withBlocks(
        frame: borrowing FrameAck,
        oldestPacketNumber: PacketNumber = .initial,
        _ body: (AckBlock) -> Void
    ) {
        withBlocks(
            largest: frame.largest,
            ranges: frame.ranges,
            oldestPacketNumber: oldestPacketNumber,
            body
        )
    }

    /// Decodes the ACK ranges of a `TransmittedAckFrame`, calling `body` with each block.
    static func withBlocks(
        frame: borrowing TransmittedItems.TransmittedAckFrame,
        oldestPacketNumber: PacketNumber = .initial,
        _ body: (AckBlock) -> Void
    ) {
        withBlocks(
            largest: frame.largest,
            ranges: frame.ranges,
            oldestPacketNumber: oldestPacketNumber,
            body
        )
    }

    static func blockSequence(
        shorthandFrame: ShorthandFrameAck,
        oldestPacketNumber: PacketNumber = .initial
    ) -> AckBlockSequence {
        AckBlockSequence(
            largest: shorthandFrame.largest,
            ranges: shorthandFrame.ranges,
            oldestPacketNumber: oldestPacketNumber
        )
    }

    mutating func scheduleDelayedAck(in eventContext: inout NetworkContext.EventContext) {
        // ACK timer is already scheduled
        if timerScheduled {
            return
        }
        timerScheduled = true
        log.datapath("Scheduling delayed ACK in \(maxDelay)")
        if let timerID = timerID {
            if let connection {
                connection.timer.reschedule(
                    identifier: timerID,
                    fromNow: maxDelay,
                    timerNow: connection.now,
                    in: &eventContext
                )
            }
        }
    }

    private mutating func processPending(
        on path: inout QUICPath,
        receiveWindow: Int,
        isAckSet: (PacketNumberSpace) -> Bool,
        setAckFrame: (PacketNumberSpace, consuming QUICFrame, Bool) -> Void,
        ecn: borrowing ECN,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        // If the peer asked us to, delay the ACK.
        // Otherwise, delay the ACK if we are not forcing ACKs immediately
        // and either a or b is true. a. Only one unacked packet (if only a.
        // is true, ACK every other packet.) b. All of the below are true:
        // 1. Receive window has grown more than 2 * conn initial recvspace
        // 2. Most recent BDP is more than 1/2 initial stream recvspace
        // (64K), i.e. the sender might already be past slow-start, whether
        // he was idle, app-limited etc.
        // 3. We have less than N (packet tolerance) unacked packets
        // 4. We haven't waited for 1/2 RTT (time tolerance)
        let delayedTime = min(maxDelay, path.rtt.smoothedRTT / 2)
        let now = path.parentProtocol.now
        if immediateAcks == 0
            && (unackedPacketCount == 1
                || receiveWindow > 2 * FlowControlGlobals.shared.initialConnectionReceiveSpace
                    && path.bdp.currentBDP > FlowControlGlobals.shared.initialStreamReceiveSpace
                        >> 1
                    && unackedPacketCount < packetThreshold
                    && now < lastSentTime.advanced(by: delayedTime))
        {
            scheduleDelayedAck(in: &eventContext)
            return false
        } else {
            log.datapath("Sending ACKs immediately")
            return schedulePending(
                on: &path,
                isAckSet: isAckSet,
                setAckFrame: setAckFrame,
                ecn: ecn,
                now: now
            )
        }
    }

    mutating func processPending(
        receiveWindow: Int,
        isAckSet: (PacketNumberSpace) -> Bool,
        setAckFrame: (PacketNumberSpace, consuming QUICFrame, Bool) -> Void,
        ecn: borrowing ECN,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        if unackedPacketCount < 1 {
            // If there are no unacked packets, do nothing
            return false
        }
        guard let connection else { return false }
        let result: Bool? = connection.withCurrentPath { (path: inout QUICPath) in
            processPending(
                on: &path,
                receiveWindow: receiveWindow,
                isAckSet: isAckSet,
                setAckFrame: setAckFrame,
                ecn: ecn,
                in: &eventContext
            )
        }
        // There is no current path, or it is borrowed. The ACKs are still owed, so make sure a timer will send them.
        guard let result else {
            log.datapath("No current path available; scheduling delayed ACK")
            scheduleDelayedAck(in: &eventContext)
            return false
        }
        return result
    }

    mutating func acknowledged(
        packetNumberSpace: PacketNumberSpace,
        between startPN: PacketNumber,
        and endPN: PacketNumber
    ) {
        withAckSpace(for: packetNumberSpace) { ackSpace in
            ackSpace.acknowledged(between: startPN, and: endPN)
        }
    }

    mutating func ackAgressively() {
        immediateAcks = Ack.immediateAcks
    }

    mutating func ackImmediately() {
        if immediateAcks == 0 {
            immediateAcks = 1
        }
    }

    mutating func shouldTransmit(packetNumberSpace: PacketNumberSpace) {
        withAckSpace(for: packetNumberSpace) { ackSpace in
            ackSpace.needsTransmission = true
        }
    }

    mutating func flush(for packetNumberSpace: PacketNumberSpace) {
        log.debug("Flushing all PN for \(packetNumberSpace)")
        withAckSpace(for: packetNumberSpace) { ackSpace in
            ackSpace.blocks = []
            ackSpace.needsTransmission = false
        }
    }

    mutating func getGenerationCount(
        for packetNumberSpace: PacketNumberSpace,
        now: NetworkClock.Instant
    ) -> Int {
        guard QUICPreferences.shared.ackCompressionEnabled && !disableAckCompression else {
            return 0
        }
        guard packetNumberSpace == .applicationData else {
            // Don't compress ACKs during the handshake.
            return 0
        }
        var generationCount = 0
        withAckSpace(for: packetNumberSpace) { ackSpace in
            // The generation counter needs to be updated at
            // least every 5 ms.
            let updateInterval: NetworkDuration = .milliseconds(5)
            if ackSpace.lastGenerationCountUpdate != .zero
                && now >= ackSpace.lastGenerationCountUpdate + updateInterval
            {
                ackSpace.generationCount += 1
                generationCount = ackSpace.generationCount
                ackSpace.lastGenerationCountUpdate = now
            } else if ackSpace.lastGenerationCountUpdate == .zero {
                ackSpace.lastGenerationCountUpdate = now
            }
            generationCount = ackSpace.generationCount
        }
        return generationCount
    }

    internal func consistencyCheck() -> Bool {
        guard initialAckSpace.consistencyCheck() else {
            return false
        }
        guard handshakeAckSpace.consistencyCheck() else {
            return false
        }
        guard applicationAckSpace.consistencyCheck() else {
            return false
        }
        return true
    }

    mutating func updateLargestAckElicitingPacketNumber(
        packetNumber: PacketNumber,
        packetNumberSpace: PacketNumberSpace,
    ) {
        withAckSpace(for: packetNumberSpace) { ackSpace in
            ackSpace.updateLargestAckElicitingPacketNumber(packetNumber)
        }
    }

    mutating func updateLargestPacketNumber(
        packetNumber: PacketNumber,
        packetNumberSpace: PacketNumberSpace
    ) {
        withAckSpace(for: packetNumberSpace) { ackSpace in
            ackSpace.updateLargestPacketNumber(packetNumber)
        }
    }

    mutating func getLargestReceivedPacketNumber(
        packetNumberSpace: PacketNumberSpace
    ) -> PacketNumber? {
        withAckSpace(for: packetNumberSpace) { ackSpace in
            ackSpace.largestPNReceived
        }
    }

    mutating func getLargestAckElicitingPacketNumber(
        packetNumberSpace: PacketNumberSpace
    ) -> PacketNumber {
        withAckSpace(for: packetNumberSpace) { ackSpace in
            ackSpace.largestAckElicitingPNReceived
        }
    }

    mutating func blocksForPacketNumberSpace(
        packetNumberSpace: PacketNumberSpace
    ) -> Int {
        withAckSpace(for: packetNumberSpace) { ackSpace in
            ackSpace.blocks.count
        }
    }
}

extension UInt64 {
    @inline(always)
    // Just like ffs().
    var indexOfFirstSetBit: UInt64 {
        self != 0 ? (UInt64(self.trailingZeroBitCount) &+ 1) : 0
    }
}

// This is a C bitstring.h inspired ACK bitstring, useful for finding out
// which packets are newly acked.
@available(Network 0.1.0, *)
struct AckBitstring: ~Copyable {
    private(set) var initialWord: UInt64 = 0
    // Store up to 512 packets
    private(set) var bitstring: NetworkUniqueArray<UInt64> = .init(repeating: 0, count: 64)
    var size: Int { bitstring.count }

    init() {}

    init(frame: borrowing FrameAck, oldestPN: PacketNumber) {
        reinit(frame: frame, oldestPN: oldestPN)
    }

    // Same as init, but does not zero out bitstring[]
    mutating func reinit(frame: borrowing FrameAck, oldestPN: PacketNumber) {
        Ack.withBlocks(frame: frame, oldestPacketNumber: oldestPN) { block in
            let start = max(block.start, oldestPN)
            nset(start: start, stop: block.end)
        }
    }

    // In this context, a word is 64 bit.
    private static func word(_ bits: PacketNumber) -> UInt64 {
        UInt64(bits.value >> 6)
    }

    private func validateInitial(start: PacketNumber, stop: PacketNumber) -> Bool {
        let startWord = AckBitstring.word(start)
        let stopWord = AckBitstring.word(stop)

        // The connection will stall if these two conditions occur.
        let initialWord = initialWord
        if _slowPath(startWord < initialWord) {
            outlinedProtoLogFault(
                "Initial word is lower than start; initial, start, packet number",
                initialWord,
                startWord,
                start.value
            )
            return false
        }
        if _slowPath(stopWord < initialWord) {
            outlinedProtoLogFault(
                "Initial word is lower than stop; initial, stop, packet number",
                initialWord,
                stopWord,
                stop.value
            )
            return false
        }
        return true
    }

    // Validates the size of the bitstring.
    private func validate(start: PacketNumber, stop: PacketNumber) -> Bool {
        if !validateInitial(start: start, stop: stop) {
            return false
        }

        let startWord = AckBitstring.word(start)
        let stopWord = AckBitstring.word(stop)

        let bitstringCount = UInt64(bitstring.count)
        let initialWord = initialWord
        if _slowPath(startWord > initialWord + bitstringCount) {
            outlinedProtoLogFault(
                "Bitstring size is lower than start; size, start, packet number",
                bitstringCount + initialWord,
                startWord,
                start.value
            )
            return false
        }
        if _slowPath(stopWord > initialWord + bitstringCount) {
            outlinedProtoLogFault(
                "Bitstring size is lower than stop; size, stop, packet number",
                bitstringCount + initialWord,
                stopWord,
                stop.value
            )
            return false
        }
        return true
    }

    mutating func nset(start: PacketNumber, stop: PacketNumber) {
        if !validateInitial(start: start, stop: stop) {
            return
        }

        // N.B.: note the subtraction
        let startWord = AckBitstring.word(start) - initialWord
        let stopWord = AckBitstring.word(stop) - initialWord

        if stopWord >= size {
            guard _slowPath(stopWord < UInt32.max / 2) else {
                outlinedProtoLogInfo("Refusing to grow bitstring further")
                return
            }
            let targetSize = Int(stopWord) + 1
            let newSize =
                targetSize <= size
                ? size : (1 << (Int.bitWidth - targetSize.leadingZeroBitCount))
            resize(to: newSize)
        }
        if startWord == stopWord {
            bitstring[Int(startWord)] |=
                (UInt64.max << (start.value & 0x3f)) & (UInt64.max >> (63 - (stop.value & 0x3f)))
        } else {
            bitstring[Int(startWord)] |= UInt64.max << (start.value & 0x3f)
            var w = Int(startWord + 1)
            while w < stopWord {
                bitstring[w] = UInt64.max
                w &+= 1
            }
            bitstring[Int(stopWord)] |= UInt64.max >> (63 - (stop.value & 0x3f))
        }
    }

    mutating func trim() {
        let size = self.size
        let middle = size / 2
        bitstring.removeSubrange(0..<middle)
        initialWord += UInt64(middle)
    }

    mutating func resize(to newSize: Int) {
        let size = self.size
        for _ in size..<newSize {
            bitstring.append(0)
        }
    }

    // XOR two ACK bitstrings and return a sequence of packet numbers.
    mutating func xor(
        other: inout AckBitstring,
        firstPN: PacketNumber,
        lastPN: PacketNumber
    ) -> AckBitstringSequence {
        var scratch = [UInt64]()
        return xor(other: &other, firstPN: firstPN, lastPN: lastPN, scratch: &scratch)
    }

    // Same as above, but reuses `scratch`'s storage for the XORed words.
    // As long as the caller holds the only reference to `scratch` (i.e. the
    // previously returned sequence is gone), no allocation takes place.
    mutating func xor(
        other: inout AckBitstring,
        firstPN: PacketNumber,
        lastPN: PacketNumber,
        scratch: inout [UInt64]
    ) -> AckBitstringSequence {
        guard initialWord == other.initialWord else {
            let initialWord = self.initialWord
            let otherInitialWord = other.initialWord
            outlinedProtoLogFault("Bitstring initial mismatch; self, other", initialWord, otherInitialWord)
            return AckBitstringSequence.empty
        }
        if size > other.size {
            other.resize(to: size)
        } else if size < other.size {
            resize(to: other.size)
        }
        // We only need to validate one bitstring since they should be
        // the same size by now.
        guard validate(start: firstPN, stop: lastPN) else {
            return AckBitstringSequence.empty
        }

        let startingWord = AckBitstring.word(firstPN) - initialWord
        let endingWord = AckBitstring.word(lastPN) - initialWord

        let sequence = AckBitstringSequence(
            initialWord: initialWord,
            startingWord: startingWord,
            endingWord: endingWord,
            bitstring: self.bitstring,
            otherBitstring: other.bitstring,
            scratch: &scratch
        )

        if startingWord > 0 && startingWord - 1 > size / 2 {
            trim()
            other.trim()
        }

        return sequence
    }
}

@available(Network 0.1.0, *)
struct AckBitstringIterator: IteratorProtocol {
    typealias Element = PacketNumber

    var currentWord: UInt64
    let size: Int
    let startingWord: UInt64
    let initialWord: UInt64
    let bitstringXored: [UInt64]
    // Bits of bitstringXored[currentWord] not yet returned. Kept locally so
    // that bitstringXored is never mutated (which would trigger a CoW copy).
    var pendingBits: UInt64

    @inlinable
    @inline(always)
    init(_ sequence: AckBitstringSequence) {
        self.bitstringXored = sequence.bitstringXored
        self.pendingBits = 0
        self.currentWord = 0
        self.size = sequence.size
        self.startingWord = sequence.startingWord
        self.initialWord = sequence.initialWord
    }

    @inlinable
    @inline(always)
    mutating func next() -> PacketNumber? {
        var index: UInt64 = 0
        while currentWord < size {
            if pendingBits == 0 {
                pendingBits = bitstringXored[Int(currentWord)]
            }
            // N.B.: safe because packet numbers are only 62-bit.
            index = pendingBits.indexOfFirstSetBit
            if index <= 0 {
                currentWord += 1
            } else {
                break
            }
        }
        if currentWord >= size {
            return nil
        }
        pendingBits &= ~(1 << (index - 1))
        var packetNumber = index - 1 + ((startingWord + currentWord) * 64)
        packetNumber += initialWord * 64

        if pendingBits == 0 {
            currentWord += 1
        }

        return PacketNumber(packetNumber)
    }
}

@available(Network 0.1.0, *)
struct AckBitstringSequence: Sequence {
    let initialWord: UInt64
    let startingWord: UInt64
    let size: Int
    let bitstringXored: [UInt64]

    static let empty = AckBitstringSequence()

    private init() {
        self.initialWord = 0
        self.startingWord = 0
        self.size = 0
        self.bitstringXored = []
    }

    @inlinable
    @inline(always)
    init(
        initialWord: UInt64,
        startingWord: UInt64,
        endingWord: UInt64,
        bitstring: borrowing NetworkUniqueArray<UInt64>,
        otherBitstring: borrowing NetworkUniqueArray<UInt64>,
        scratch: inout [UInt64]
    ) {
        self.initialWord = initialWord
        self.startingWord = startingWord
        self.size = Int(endingWord - startingWord + 1)
        // Grow only if needed; words past `size` are stale and never read.
        if scratch.count < size {
            scratch.append(contentsOf: repeatElement(0, count: size - scratch.count))
        }
        // We are converting to base 0 indexing and copying only the necessary words.
        var index = Int(startingWord)
        var i = 0
        while index <= endingWord {
            scratch[i] = bitstring[index] ^ otherBitstring[index]
            index &+= 1
            i &+= 1
        }
        // Point to the current state held in `scratch`
        self.bitstringXored = scratch
    }

    @inlinable
    @inline(always)
    func makeIterator() -> AckBitstringIterator {
        AckBitstringIterator(self)
    }
}

// MARK: - Testing interface

@available(Network 0.1.0, *)
extension Ack {
    // Builds the ACK frame and inserts it in the packetBuilder, otherwise just calculates the size.
    // This function is only used in testing
    mutating func buildForTesting(
        for packetNumberSpace: PacketNumberSpace,
        setAckFrame: (PacketNumberSpace, consuming QUICFrame, Bool) -> Void,
        ecnCounter: ECNCounter? = nil,
        now: NetworkClock.Instant
    ) -> Int {
        var size = 0
        let delayExponent = localDelayExponent
        let delaySize = self.delaySize
        withAckSpace(for: packetNumberSpace) { ackSpace in
            size = ackSpace.build(
                packetNumberSpace: packetNumberSpace,
                delayExponent: delayExponent,
                delaySize: delaySize,
                setAckFrame: setAckFrame,
                ecnCounter: ecnCounter,
                now: now
            )
        }
        return size
    }
}

// MARK: - StreamAcknowledgementBatch

/// Stream acknowledgements from one ACK frame, held so that adjacent ranges of a stream are delivered together.
///
/// Holds at most one range, so it needs no storage beyond its own fields.
@available(Network 0.1.0, *)
struct StreamAcknowledgementBatch {
    private var flowID: MultiplexedFlowIdentifier?
    private var offset: UInt64 = 0
    private var length: UInt64 = 0
    private var isFinal = false

    /// Holds the range, first delivering the one held unless it ends where this range begins on the same stream.
    mutating func add(
        flowID: MultiplexedFlowIdentifier,
        offset: UInt64,
        length: UInt64,
        isFinal: Bool,
        connection: QUICConnection,
        in eventContext: inout NetworkContext.EventContext
    ) {
        // Nothing follows a FIN, so a range that carries one is never extended.
        if self.flowID == flowID, !self.isFinal, self.offset &+ self.length == offset {
            self.length &+= length
            self.isFinal = isFinal
            return
        }
        flush(connection: connection, in: &eventContext)
        self.flowID = flowID
        self.offset = offset
        self.length = length
        self.isFinal = isFinal
    }

    /// Delivers the held range, if any.
    mutating func flush(connection: QUICConnection, in eventContext: inout NetworkContext.EventContext) {
        guard let flowID else { return }
        self.flowID = nil
        connection.acknowledgedStream(
            flowID: flowID,
            offset: offset,
            length: length,
            isFinal: isFinal,
            in: &eventContext
        )
    }
}
#endif
