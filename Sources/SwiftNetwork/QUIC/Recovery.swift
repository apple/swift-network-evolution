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
struct PacketContainerEntry: ~Copyable, NetworkComparable {
    var packet: SentPacketRecord
    var sentTime: NetworkClock.Instant
    var lostTime: NetworkClock.Instant = .zero
    var reducedCongestionWindow: Bool = false

    init(_ packet: consuming SentPacketRecord, sentTime: NetworkClock.Instant) {
        self.packet = packet
        self.sentTime = sentTime
    }

    static func < (lhs: borrowing Self, rhs: borrowing Self) -> Bool {
        lhs.packet.number.value < rhs.packet.number.value
    }
    static func == (lhs: borrowing Self, rhs: borrowing Self) -> Bool {
        lhs.packet.number.value == rhs.packet.number.value
    }
}

@available(Network 0.1.0, *)
struct Recovery: ~Copyable, PrefixedLoggable, NonCopyableTimerUser {
    struct InnerState: ~Copyable, PrefixedLoggable {
        var log: LogPrefixer
        /// The packet number space this state tracks. Packet numbers are only comparable within one
        /// space, so a packet belongs here only if it was built for this space.
        let packetNumberSpace: PacketNumberSpace
        var ackElicitingPacketsInFlight = 0
        var timeOfLastSentAckElicitingPacket = NetworkClock.Instant.zero
        var largestSentPacketNumber = PacketNumber.none
        var largestAckedPNSentTime = NetworkClock.Instant.zero
        var lossTime = NetworkClock.Instant.zero
        var currentAckBitstring = AckBitstring()
        var prevAckBitstring = AckBitstring()
        // Reused storage for the XOR of the two bitstrings above.
        var ackXorScratch = [UInt64]()
        var largerPacketCount = 0

        // Persistent Congestion Detection Variables
        var largestLostPacketNumber = PacketNumber.none
        var largestLostSentTime = NetworkClock.Instant.zero
        var smallestLostSentTime = NetworkClock.Instant.maximum

        // Non-ack Eliciting Packets
        var oldestNonAckElicitingSentTime = NetworkClock.Instant.zero

        // Number of packets acknowledged in this packet number space that were sent with ECT(0) or
        // ECT(1), counted from the start of the connection or the last reset. Prague needs this
        // running total to compute the fraction of packets marked with CE.
        var totalEctAcked = 0

        // Reordering Thresholds.
        var packetThreshold = Constants.packetReorderThreshold
        var timeThreshold = Constants.timeReorderThreshold

        // Entries are always added in order of packet number (larger numbers appended to the end)
        var outstandingPackets = NetworkUniqueDeque<PacketContainerEntry>(minimumCapacity: 10)

        // Number of entries in `outstandingPackets` that have been declared lost. Lost packets
        // stay for at least one RTT, until the next ACK that newly acknowledges something, so
        // that a late ACK for one can be recognized as a spurious loss.
        var lostPacketCount = 0

        // Whether any packet is still awaiting acknowledgment.
        var hasOutstandingPackets: Bool {
            outstandingPackets.count > lostPacketCount
        }

        // The number of the oldest packet that is still awaiting acknowledgment and hasn't
        // been declared lost.
        var oldestUnlostPacketNumber: PacketNumber? {
            for index in 0..<outstandingPackets.count where outstandingPackets[index].lostTime == .zero {
                return outstandingPackets[index].packet.number
            }
            return nil
        }

        mutating func iterateSentPacketEntries(_ access: (inout PacketContainerEntry) -> Bool) {
            let count = outstandingPackets.count
            for i in 0..<count {
                let shouldContinue = access(&outstandingPackets[i])
                if !shouldContinue { break }
            }
        }

        mutating func insertSentPacket(_ packet: consuming SentPacketRecord, sentTime: NetworkClock.Instant) {
            log.datapath("Adding \(packet.number) in space \(packet.numberSpace)")
            if packet.largerPacket {
                largerPacketCount += 1
            }
            outstandingPackets.append(PacketContainerEntry(packet, sentTime: sentTime))
        }

        /// Finds the index of `packetNumber` in `outstandingPackets`, or `nil`.
        ///
        /// Entries are sorted by packet number but sparse — acknowledged and
        /// retransmitted packets are removed from the middle — so index and packet
        /// number drift apart. The strict ordering still means packet numbers rise
        /// by at least one per slot, which lets the first and last entries bound
        /// the search window arithmetically before probing anything else:
        ///
        /// - from the front: `index <= frontIndex + (target - frontNumber)`
        /// - from the back:  `index >= backIndex - (backNumber - target)`
        ///
        /// When no packets have been dropped between the two ends, those bounds
        /// meet on the answer and no binary search runs at all. That covers the
        /// dominant case of acknowledgements arriving in ascending order. Any gaps
        /// only widen the window, so the binary search below stays a fallback
        /// rather than the common path.
        @_optimize(speed)
        func indexOfPacketNumber(_ packetNumber: PacketNumber) -> Int? {
            let entryCount = outstandingPackets.count
            guard entryCount > 0 else { return nil }

            let target = packetNumber.value

            // Front entry: the overwhelmingly common lookup, since packets are
            // acknowledged oldest-first.
            let frontNumber = outstandingPackets[0].packet.number.value
            if frontNumber == target { return 0 }
            if frontNumber > target { return nil }

            var right = entryCount &- 1
            let backNumber = outstandingPackets[right].packet.number.value
            if backNumber == target { return right }
            if backNumber < target { return nil }

            // Both ends are strictly inside the range now, so narrow the window
            // using the density bounds described above.
            var left = 1
            let fromFront = target &- frontNumber
            if fromFront < Int64(right) {
                right = Int(fromFront)
            }
            let fromBack = backNumber &- target
            if fromBack < Int64(entryCount &- 1 &- left) {
                left = entryCount &- 1 &- Int(fromBack)
            }

            while left <= right {
                let middle = left &+ (right &- left) / 2
                let middleNumber = outstandingPackets[middle].packet.number.value
                if middleNumber == target {
                    return middle
                } else if middleNumber < target {
                    left = middle &+ 1
                } else {
                    right = middle &- 1
                }
            }
            return nil
        }

        @_optimize(speed)
        mutating func removeSentPacket(_ packetNumber: PacketNumber) -> PacketContainerEntry? {
            if let index = indexOfPacketNumber(packetNumber) {
                return removeSentPacket(at: index)
            }
            return nil
        }

        @_optimize(speed)
        mutating func removeSentPacket(at index: Int) -> PacketContainerEntry {
            // `remove(at:)` is O(count) and runs the full gap-closing analysis
            // even when there is nothing to shift. Acknowledgements arrive
            // oldest-first, so the front case dominates; `removeFirst()` is
            // documented O(1) and just advances the head slot.
            let removedEntry =
                index == 0
                ? outstandingPackets.removeFirst()
                : outstandingPackets.remove(at: index)
            if removedEntry.packet.largerPacket, largerPacketCount > 0 {
                largerPacketCount &-= 1
            }
            if removedEntry.lostTime != .zero, lostPacketCount > 0 {
                lostPacketCount &-= 1
            }
            return removedEntry
        }

        // Keeps a packet that was declared lost after its contents have been queued for
        // retransmission. Its frames now belong to the retransmission, so they are cleared to
        // keep a late ACK for this packet from acknowledging them a second time.
        mutating func retainLostPacket(_ packetNumber: PacketNumber) {
            guard let index = indexOfPacketNumber(packetNumber) else { return }
            // A lost packet no longer counts as a large packet in flight for PMTUD.
            if outstandingPackets[index].packet.largerPacket {
                outstandingPackets[index].packet.largerPacket = false
                if largerPacketCount > 0 {
                    largerPacketCount &-= 1
                }
            }
            outstandingPackets[index].packet.transmittedItems = TransmittedItems()
        }

        func findSentPacketEntry<R>(index: Int, access: (borrowing PacketContainerEntry) -> R) -> R {
            access(outstandingPackets[index])
        }

        @discardableResult
        func findSentPacketEntry(
            packetNumber: PacketNumber,
            access: (borrowing PacketContainerEntry) -> Void
        ) -> Bool {
            guard let index = indexOfPacketNumber(packetNumber) else { return false }
            access(outstandingPackets[index])
            return true
        }

        mutating func modifySentPacketEntry(
            packetNumber: PacketNumber,
            access: (inout PacketContainerEntry) -> Void
        ) {
            guard let index = indexOfPacketNumber(packetNumber) else { return }
            access(&outstandingPackets[index])
        }

        mutating func reset(connection: QUICConnection?) {
            reset(connection: connection) { (pathID: MultiplexingPathIdentifier, bytes: Int) in
                connection?.refundCongestionControlCharge(bytes: bytes, on: pathID)
            }
        }

        /// Resets the state, handing each discarded in-flight packet to `refund` to be taken out of the congestion
        /// control of the path it was sent on.
        mutating func reset(
            connection: QUICConnection?,
            refund: (_ pathID: MultiplexingPathIdentifier, _ bytes: Int) -> Void
        ) {
            iterateSentPacketEntries { entry in
                guard entry.packet.isInFlightEligible, entry.lostTime == .zero else {
                    return true
                }

                let sentPathID = entry.packet.sentPath
                guard let connection, sentPathID != .none else {
                    return true
                }

                let sentLength = entry.packet.totalLength
                connection.log.datapath("Discarding packet of length \(sentLength)")
                refund(sentPathID, sentLength)
                return true
            }
            outstandingPackets.removeAll()
            lostPacketCount = 0
            ackElicitingPacketsInFlight = 0
            timeOfLastSentAckElicitingPacket = .zero
            largestSentPacketNumber = PacketNumber.none
            largestAckedPNSentTime = .zero
            lossTime = .zero
            currentAckBitstring = AckBitstring()
            prevAckBitstring = AckBitstring()
            largerPacketCount = 0

            // Persistent Congestion Detection Variables.
            largestLostPacketNumber = PacketNumber.none
            largestLostSentTime = .zero
            smallestLostSentTime = .maximum

            // Non-ack Eliciting Packets.
            oldestNonAckElicitingSentTime = .zero

            // Number of packets acknowledged that were sent with ECT.
            totalEctAcked = 0

            // Reorder Threshold.
            packetThreshold = Constants.packetReorderThreshold
            timeThreshold = Constants.timeReorderThreshold
        }

        // `largestLostSentTime` must be the sent time of the largest packet in the loss batch
        // being reported. Congestion control compares it to the start of its recovery period, so
        // passing a time from an earlier batch can hide a new congestion event.
        func notifyLossToPath(
            packetNumber: PacketNumber,
            sentPathID: MultiplexingPathIdentifier,
            bytesLost: Int,
            largestLostSentTime: NetworkClock.Instant,
            connection: QUICConnection
        ) -> Bool {
            log.datapath(
                "In-flight bytes declared lost on path \(sentPathID), largest lost packet \(packetNumber) was sent at \(largestLostSentTime)"
            )
            guard
                let reducedCongestionWindow = connection.withPath(
                    sentPathID,
                    { (path: inout QUICPath) -> Bool in
                        path.congestionControlPacketsLost(
                            bytesLost: bytesLost,
                            largestLostSentTime: largestLostSentTime,
                            mss: path.mss,
                            smoothedRTT: path.rtt.smoothedRTT
                        )
                    }
                )
            else {
                return false
            }
            if reducedCongestionWindow {
                log.datapath(
                    "\(packetNumber) detected lost on path \(sentPathID) and caused congestion window reduction"
                )
            }
            return reducedCongestionWindow
        }

        mutating func updateCongestionOnPath(
            _ sentPathID: MultiplexingPathIdentifier,
            connection: QUICConnection
        ) {
            //
            // Collapse congestion window if in persistent congestion.
            //
            // RFC 9002 says:
            // "Since network congestion is not affected by packet
            // number spaces, persistent congestion SHOULD consider
            // packets sent across packet number spaces. A sender that
            // does not have state for all packet number spaces or an
            // implementation that cannot compare send times across
            // packet number spaces MAY use state for just the packet
            // number space that was acknowledged. This might result in
            // erroneously declaring persistent congestion, but it will
            // not lead to a failure to detect persistent congestion."
            //
            // It's not clear why it will not lead to a failure to detect
            // persistent congestion but one assumption is that other
            // limits (lack of decryption keys and anti-amplification)
            // imply that it will be unlikely that limited number of
            // packets sent during handshake will cause persistent
            // congestion. Due to this and due to historical reasons we
            // opted to continue tracking persistent congestion per-PN
            // space.
            //

            let largestLostSentTime = self.largestLostSentTime
            let smallestLostSentTime = self.smallestLostSentTime
            let log = self.log
            let inPersistentCongestion =
                connection.withPath(sentPathID) { (path: inout QUICPath) -> Bool in
                    guard
                        Recovery.inPersistentCongestion(
                            rtt: path.rtt,
                            largestTime: largestLostSentTime,
                            smallestTime: smallestLostSentTime
                        )
                    else {
                        return false
                    }
                    log.datapath(
                        "Persistent congestion detected on path \(path.pathIdentifier), setting congestion window to minimum"
                    )
                    path.congestionControlPersistentCongestion(mss: path.mss, qlog: nil)
                    log.datapath(
                        "Congestion window of path \(path.pathIdentifier) is now \(path.congestionControlWindow)"
                    )
                    if path.pacer.enabled {
                        path.resetPacer()
                    }
                    // Endpoints SHOULD set the minRTT to the newest RTT sample after persistent congestion is established.
                    path.rtt.minRTT = path.rtt.latestRTT
                    return true
                } ?? false
            if inPersistentCongestion {
                // Reset the smallest lost sent time.
                self.smallestLostSentTime = NetworkClock.Instant.maximum
            }
        }

        // Reports the lost packets to the path each of them was sent on.
        mutating func declarePacketLost(
            _ lostPackets: [PacketIdentifier],
            connection: QUICConnection
        ) {
            // We assume that the packets are in packet-number order. Verify that
            // the sent time of each packet is after that of the earlier packet.
            var totalLength = 0
            var previousSentPathID: MultiplexingPathIdentifier = .none
            var lastPacketNumber = PacketNumber.none

            for lostPacketIdentifier in lostPackets {
                var sentPathID: MultiplexingPathIdentifier = .none
                var sentTime: NetworkClock.Instant = .zero
                var isPmtudProbe = false
                var packetLength = 0

                let found = findSentPacketEntry(packetNumber: lostPacketIdentifier.number) { entry in
                    sentPathID = entry.packet.sentPath
                    sentTime = entry.sentTime
                    isPmtudProbe = entry.packet.transmittedItems.pmtudProbeMSS != nil
                    if entry.packet.isInFlightEligible {
                        packetLength = entry.packet.totalLength
                    }

                    if entry.packet.isECNValidationPacket {
                        _ = connection.withPath(sentPathID) { (path: inout QUICPath) in
                            path.ecnState.validationPacketLost()
                        }
                    }

                    Recovery.logPacketLost(
                        packet: entry.packet,
                        trigger: .reordering,
                        connection: connection
                    )
                }
                guard found else { continue }

                // If the path is now different, stop counting totalLength.
                if sentPathID != previousSentPathID {
                    if previousSentPathID != .none {
                        let reducedCongestionWindow = notifyLossToPath(
                            packetNumber: lastPacketNumber,
                            sentPathID: previousSentPathID,
                            bytesLost: totalLength,
                            largestLostSentTime: largestLostSentTime,
                            connection: connection
                        )
                        if reducedCongestionWindow {
                            modifySentPacketEntry(packetNumber: lastPacketNumber) { entry in
                                entry.reducedCongestionWindow = true
                            }
                        }
                        updateCongestionOnPath(previousSentPathID, connection: connection)
                    }
                    totalLength = 0
                }

                totalLength += packetLength
                previousSentPathID = sentPathID
                lastPacketNumber = lostPacketIdentifier.number

                // The loss of a PMTUD probe is not a reliable signal of congestion (RFC 9000
                // section 14.4), so a probe does not update the persistent congestion
                // detection variables.
                if isPmtudProbe {
                    continue
                }

                if largestLostPacketNumber + 1 != lostPacketIdentifier.number {
                    // Not a continuous loss, reset sent times.
                    smallestLostSentTime = sentTime
                } else {
                    smallestLostSentTime = min(
                        smallestLostSentTime,
                        sentTime
                    )
                }

                if _slowPath(largestLostSentTime > sentTime) {
                    connection.log.fault("Later packets should always be sent later")
                }
                largestLostSentTime = sentTime
                largestLostPacketNumber = lostPacketIdentifier.number

                if _slowPath(largestLostSentTime < smallestLostSentTime) {
                    connection.log.fault("Later packets should have later sent time")
                }
            }

            // Report the final run of lost packets to the path it was sent on.
            if previousSentPathID != .none {
                let reducedCongestionWindow = notifyLossToPath(
                    packetNumber: lastPacketNumber,
                    sentPathID: previousSentPathID,
                    bytesLost: totalLength,
                    largestLostSentTime: largestLostSentTime,
                    connection: connection
                )
                if reducedCongestionWindow {
                    modifySentPacketEntry(packetNumber: lastPacketNumber) { entry in
                        entry.reducedCongestionWindow = true
                    }
                }
                updateCongestionOnPath(previousSentPathID, connection: connection)
            }
        }

        /// Bytes acked on one path during an ACK frame, reported to its congestion controller in one
        /// call instead of one per packet. The path is the one the ACK arrived on; packets sent on
        /// any other path are not added, see `packetAcked`.
        struct AckedBytesBatch {
            let pathID: MultiplexingPathIdentifier
            private var recoveryStartTime: NetworkClock.Instant
            private var bytesAcked = 0
            private var creditedBytes = 0

            init(pathID: MultiplexingPathIdentifier, connection: QUICConnection) {
                self.pathID = pathID
                self.recoveryStartTime = .zero
                refreshRecoveryStartTime(connection: connection)
            }

            /// Whether a packet grows the window depends on its sent time against the recovery start
            /// time. A spurious-loss undo can change that time mid-ACK, so it is read again after one
            /// (`refreshRecoveryStartTime`), rather than from the path for every packet.
            mutating func add(bytes: Int, sentTime: NetworkClock.Instant) {
                bytesAcked += bytes
                if sentTime > recoveryStartTime {
                    creditedBytes += bytes
                }
            }

            mutating func refreshRecoveryStartTime(connection: QUICConnection) {
                recoveryStartTime =
                    connection.withPath(pathID) { (path: inout QUICPath) in path.congestionControlRecoveryStartTime }
                    ?? recoveryStartTime
            }

            /// Must run before anything that can read or change the controller mid-ACK, and before
            /// the ACK bracket closes.
            mutating func flush(connection: QUICConnection) {
                guard bytesAcked != 0 || creditedBytes != 0 else { return }
                let bytesAcked = self.bytesAcked
                let creditedBytes = self.creditedBytes
                _ = connection.withPath(pathID) { (path: inout QUICPath) in
                    path.congestionControlPacketsAcked(bytesAcked: bytesAcked, creditedBytes: creditedBytes)
                }
                self.bytesAcked = 0
                self.creditedBytes = 0
            }
        }

        // The path the packet was sent on may have been torn down since, for example after a migration.
        // The packet is still retired, but there is no path to credit.
        mutating func packetAcked(
            sentPath sentPathID: MultiplexingPathIdentifier,
            sentEntry: borrowing PacketContainerEntry,
            ackedBytes: inout AckedBytesBatch,
            connection: QUICConnection,
            in eventContext: inout NetworkContext.EventContext
        ) {
            if sentEntry.lostTime == .zero && sentEntry.packet.isInFlightEligible {
                if sentEntry.packet.isAckEliciting {
                    if ackElicitingPacketsInFlight > 0 {
                        ackElicitingPacketsInFlight -= 1
                    } else {
                        log.fault("Cannot decrement ackElicitingPacketsInFlight below zero")
                    }
                    let number = sentEntry.packet.number
                    log.datapath(
                        "Ack eliciting packet \(number) acked, decrementing ackElicitingPacketsInFlight to: \(ackElicitingPacketsInFlight)"
                    )

                    Recovery.logAckElicitingPacketsInFlight(
                        packetCount: ackElicitingPacketsInFlight,
                        connection: connection
                    )
                } else {
                    let number = sentEntry.packet.number

                    log.datapath("Non-Ack eliciting packet \(number) acked")
                }
                let bytes = sentEntry.packet.isInFlightEligible ? sentEntry.packet.totalLength : 0
                if sentPathID == ackedBytes.pathID {
                    ackedBytes.add(bytes: bytes, sentTime: sentEntry.sentTime)
                } else {
                    // An ACK is expected to cover only packets sent on the path it arrived on. If
                    // that ever changes, credit the other path directly and continue on.
                    let sentTime = sentEntry.sentTime
                    _ = connection.withPath(sentPathID) { (sentPath: inout QUICPath) in
                        sentPath.congestionControlPacketsAcked(bytesAcked: bytes, sentTime: sentTime)
                    }
                }
            }

            // A PMTUD probe ack checks congestion control, so it has to see the bytes already acked.
            if sentEntry.packet.transmittedItems.pmtudProbeMSS != nil {
                ackedBytes.flush(connection: connection)
            }

            // Acknowledge the data sent with the packet
            connection.acknowledged(
                sentEntry.packet,
                packetNumber: sentEntry.packet.number,
                packetNumberSpace: sentEntry.packet.numberSpace,
                sentPath: sentPathID,
                in: &eventContext
            )
        }

        mutating func spuriousLoss(
            packetNumber: PacketNumber,
            packetNumberSpace: PacketNumberSpace,
            packetSentTime: NetworkClock.Instant,
            ackedTime: NetworkClock.Instant,
            sRTT: NetworkDuration,
            latestRTT: NetworkDuration,
            connection: QUICConnection
        ) {
            if Recovery.adaptiveTimeThreshold {
                let timeNeeded = packetSentTime.duration(to: ackedTime)
                let maxRTT = max(latestRTT, sRTT)
                while maxRTT + (maxRTT >> timeThreshold) < timeNeeded
                    && timeThreshold > 2
                {
                    // This will ensure that time resilience is RTT + 1/4 RTT.
                    timeThreshold -= 1
                    log.datapath(
                        "Updated reorder time threshold to \(timeThreshold)"
                    )
                }
            }
            if Recovery.adaptivePacketThreshold {
                let largestAckedPacketNumber = connection.largestAckedPacketNumber(
                    space: packetNumberSpace
                )
                let newThreshold =
                    (largestAckedPacketNumber - packetNumber) + Int64(1)
                if packetThreshold < newThreshold
                    && newThreshold < Recovery.maxPacketReorderThreshold
                {
                    // Less than 20
                    packetThreshold = max(packetThreshold, newThreshold)
                    log.datapath(
                        "Updated reorder packet threshold to \(packetThreshold)"
                    )
                }
            }
        }

        private mutating func findNewlyAckedPackets(
            ackFrame: borrowing FrameAck
        ) -> AckBitstringSequence {
            var oldestSentPacketNumber: PacketNumber? = nil
            if !outstandingPackets.isEmpty {
                oldestSentPacketNumber = outstandingPackets[0].packet.number
            }
            guard let oldestSentPacketNumber else {
                log.datapath(
                    "No outstanding packets for number space \(ackFrame.packetNumberSpace)"
                )
                return AckBitstringSequence.empty
            }
            if oldestSentPacketNumber > ackFrame.largest {
                log.datapath(
                    "Oldest sent \(oldestSentPacketNumber) after largest acked \(ackFrame.largest), stopping"
                )
                return AckBitstringSequence.empty
            }
            precondition(oldestSentPacketNumber.isValid())
            currentAckBitstring.reinit(
                frame: ackFrame,
                oldestPN: oldestSentPacketNumber
            )

            return prevAckBitstring.xor(
                other: &currentAckBitstring,
                firstPN: oldestSentPacketNumber,
                lastPN: ackFrame.largest,
                scratch: &ackXorScratch
            )
        }

        // `previousLargestAcked` is the largest acknowledged packet number in this space before
        // this ACK, or `.none` if none was acknowledged yet. ECN validation needs it to ignore
        // ACKs that do not acknowledge a newer packet, so the caller must read it before updating
        // the largest acknowledged packet number.
        @inline(always)
        mutating func findNewlyAckedPackets(
            ackFrame: borrowing FrameAck,
            previousLargestAcked: PacketNumber,
            pathID: MultiplexingPathIdentifier,
            now: NetworkClock.Instant,
            connection: QUICConnection,
            in eventContext: inout NetworkContext.EventContext
        ) -> Bool {
            let packetNumberSpace = ackFrame.packetNumberSpace
            var newlyECTAcked: UInt64 = 0
            var ackedBytes = AckedBytesBatch(pathID: pathID, connection: connection)

            let newlyAckedPacketNumbers = findNewlyAckedPackets(ackFrame: ackFrame)

            for newlyAckedPacketNumber in newlyAckedPacketNumbers {
                let ackedEntry = removeSentPacket(newlyAckedPacketNumber)
                guard let ackedEntry else { continue }

                // We should count all newly acked packets that were originally
                // sent with either ECT(0) or ECT(1).
                // Non-ack eliciting packets (ACK, PADDING, CONNECTION_CLOSE)
                // are currently only checked for congestion marks on them for
                // L4S
                if ackedEntry.packet.ectMarked, ackedEntry.packet.sentPath != .none {
                    newlyECTAcked += 1
                }

                let sentPathID = ackedEntry.packet.sentPath
                if ackedEntry.lostTime != .zero,
                    let (sRTT, latestRTT) = connection.withPath(
                        sentPathID,
                        { (sentPath: inout QUICPath) in (sentPath.rtt.smoothedRTT, sentPath.rtt.latestRTT) }
                    )
                {
                    connection.stats.increment(.txSpuriousLostPackets)
                    let lostPacketNumber = ackedEntry.packet.number
                    log.datapath(
                        "Packet \(lostPacketNumber) was acknowledged after being declared lost (spurious loss)"
                    )
                    spuriousLoss(
                        packetNumber: lostPacketNumber,
                        packetNumberSpace: packetNumberSpace,
                        packetSentTime: ackedEntry.sentTime,
                        ackedTime: now,
                        sRTT: sRTT,
                        latestRTT: latestRTT,
                        connection: connection
                    )
                    if ackedEntry.reducedCongestionWindow {
                        log.datapath(
                            "Spurious loss of \(lostPacketNumber) undoes the congestion window reduction on path \(sentPathID)"
                        )
                        // The undo restores the recovery start time that later packets are judged by.
                        ackedBytes.flush(connection: connection)
                        let qLog = connection.qLog
                        _ = connection.withPath(sentPathID) { (sentPath: inout QUICPath) in
                            sentPath.congestionControlSpuriousRetransmit(qlog: qLog)
                        }
                        ackedBytes.refreshRecoveryStartTime(connection: connection)
                    }
                }

                packetAcked(
                    sentPath: sentPathID,
                    sentEntry: ackedEntry,
                    ackedBytes: &ackedBytes,
                    connection: connection,
                    in: &eventContext
                )
            }
            ackedBytes.flush(connection: connection)

            // Process ECN after packet_acked.
            totalEctAcked += Int(newlyECTAcked)

            let largestAckedPacketNumber = connection.largestAckedPacketNumber(
                space: packetNumberSpace
            )

            // `ceCount` is the peer's running CE count for this space, so the statistic grows by
            // `newCEMarks`, how much it increased, not by the whole count on every ACK.
            let totalEctAcked = self.totalEctAcked
            let largestSentPacketNumber = self.largestSentPacketNumber
            let largestAckedPNSentTime = self.largestAckedPNSentTime
            let newCEMarks =
                connection.withPath(pathID) { (path: inout QUICPath) -> Int in
                    let (ceCount, newCEMarks) = path.ecnState.validateAckCountingNewCEMarks(
                        ecn: connection.ecn,
                        frame: ackFrame,
                        previousLargestAcked: previousLargestAcked,
                        newlyAckedECNPackets: newlyECTAcked
                    )
                    // Process ECN only after we reach capable, and only if there are any newly
                    // ACKed ECT packets
                    if path.ecnState.state == .capable, newlyECTAcked > 0 {
                        let sRTT = path.rtt.smoothedRTT
                        path.congestionControlProcessECN(
                            ceCount: ceCount,
                            packetsAcked: totalEctAcked,
                            largestSentPN: largestSentPacketNumber.value,
                            largestAckedPN: largestAckedPacketNumber.value,
                            largestAckedSentTime: largestAckedPNSentTime,
                            mss: path.mss,
                            smoothedRTT: sRTT
                        )
                    }
                    return newCEMarks
                } ?? 0
            connection.stats.increment(
                .ecnCapablePacketsAcknowledged,
                by: Int(newlyECTAcked)
            )
            if newCEMarks > 0 {
                connection.stats.increment(.ecnCapablePacketsMarked, by: newCEMarks)
            }
            swap(&prevAckBitstring, &currentAckBitstring)
            return true
        }

        /// Tracks `sentPacket`, which must have been built for this state's packet number space.
        // The path has already been told about the packet and has marked whether it is a large one: the
        // send that built the packet had the path in hand, so Recovery does not look it up here.
        @_optimize(speed)
        mutating func trackSentPacket(
            _ sentPacket: consuming SentPacketRecord,
            time: NetworkClock.Instant,
            connection: QUICConnection
        ) {
            assert(
                sentPacket.numberSpace == self.packetNumberSpace,
                "A \(sentPacket.numberSpace) packet must not be tracked in the \(self.packetNumberSpace) space"
            )
            let packetNumberSpace = sentPacket.numberSpace
            let packetNumber = sentPacket.number
            log.datapath("Loss recovery: sent \(packetNumberSpace) \(packetNumber)")

            guard largestSentPacketNumber == .none || packetNumber >= largestSentPacketNumber else {
                log.fault(
                    "Should not send \(packetNumber) after \(largestSentPacketNumber)"
                )
                // The send that built the packet has already charged the path for it, and nothing will ever
                // acknowledge or lose it, so take the charge back.
                if sentPacket.isInFlightEligible {
                    connection.refundCongestionControlCharge(
                        bytes: sentPacket.totalLength,
                        on: sentPacket.sentPath
                    )
                }
                return
            }

            largestSentPacketNumber = packetNumber
            // Remove old non-ack eliciting packets. Currently, non-ack eliciting packets are added only for L4S.
            if connection.isL4SEnabled {
                removeStalePackets(
                    packetNumberSpace: packetNumberSpace,
                    time: time
                )
            }
            // Save this sent packet in our list of transmitted packets.
            let isInFlightEligible = sentPacket.isInFlightEligible
            let isAckEliciting = sentPacket.isAckEliciting

            // Tracking all in-flight-eligible packets in recovery so their bytes
            // are counted in bytesInFlight and properly decremented on ACK or loss.
            // Non-in-flight packets (e.g. ACK-only) are skipped since they don't consume
            // congestion window. For L4S, we also track non-in-flight packets.
            guard isInFlightEligible || connection.isL4SEnabled else {
                return
            }
            insertSentPacket(
                sentPacket,
                sentTime: time
            )

            // By definition, any packet containing crypto or ack-eliciting frames counts for bytes in flight.
            if isInFlightEligible {
                if isAckEliciting {
                    timeOfLastSentAckElicitingPacket = time
                    ackElicitingPacketsInFlight += 1

                    log.datapath(
                        "Ack eliciting packet \(packetNumber) sent, incrementing ackElicitingPacketsInFlight to: \(ackElicitingPacketsInFlight)"
                    )

                } else {
                    log.datapath("Non-Ack eliciting packet \(packetNumber) sent")

                }
                Recovery.logAckElicitingPacketsInFlight(
                    packetCount: ackElicitingPacketsInFlight,
                    connection: connection
                )
            }
        }

        func removeStalePackets(
            packetNumberSpace: PacketNumberSpace,
            time: NetworkClock.Instant
        ) {
            // To be handled for L4S
        }
    }

    struct PathState: ~Copyable {
        var PTOCount: Int = 0
        var PTOPeriod: NetworkDuration = .zero
        var lossDelay: NetworkDuration = .zero

        func getMaxPTODrainTime(idleTimeout: NetworkDuration) -> NetworkDuration {
            // The closing and draining connection states exist to ensure that connections close cleanly
            // and that delayed or reordered packets are properly discarded. These states SHOULD persist
            // for at least three times the current PTO interval
            let ptoDrainPeriod = PTOPeriod * 3
            if ptoDrainPeriod < idleTimeout {
                return NetworkDuration.milliseconds(ptoDrainPeriod.milliseconds)
            } else {
                return idleTimeout
            }
        }
    }

    var log: LogPrefixer
    var connection: QUICConnection?
    private var initialInnerState: InnerState
    private var handshakeInnerState: InnerState
    private var applicationDataInnerState: InnerState
    var timerID: Timer.TimerID?
    var receivedHandshakeAck: Bool = false
    var received1RTTAck: Bool = false
    private(set) var computedTimeout: NetworkDuration = .zero
    private(set) var firstPTOTimestamp: NetworkClock.Instant?
    private(set) var ptoLimitReached: Bool = false

    static let adaptiveTimeThreshold: Bool = true
    static let adaptivePacketThreshold: Bool = true
    static let maxPacketReorderThreshold: Int64 = 20
    static let timerGranularity: NetworkDuration = .milliseconds(2)

    static let lossRecoveryBuckets: Int = 199
    static func lossRecoveryHash(pn: Int) -> Int {
        pn % Recovery.lossRecoveryBuckets
    }

    enum EarliestTimeType {
        case lossTime
        case lastSentAckElicitingTime
    }

    init(connection: QUICConnection? = nil, timerID: Timer.TimerID? = nil, logPrefixer: LogPrefixer) {
        self.connection = connection
        self.timerID = timerID
        self.log = logPrefixer
        self.initialInnerState = InnerState(log: log, packetNumberSpace: .initial)
        self.handshakeInnerState = InnerState(log: log, packetNumberSpace: .handshake)
        self.applicationDataInnerState = InnerState(log: log, packetNumberSpace: .applicationData)
    }

    /// Records `sentPacket` in the state of the packet number space it was built for.
    fileprivate mutating func recordSentPacket(
        _ sentPacket: consuming SentPacketRecord,
        time: NetworkClock.Instant,
        connection: QUICConnection
    ) {
        let packetNumberSpace = sentPacket.numberSpace
        withMutableInnerState(packetNumberSpace: packetNumberSpace, packet: sentPacket) {
            innerState,
            sentPacket in
            innerState.trackSentPacket(sentPacket, time: time, connection: connection)
        }
    }

    /// Records each packet in the state of the packet number space it was built for, without
    /// touching the timer. A send builds packets for every space with something pending, not only
    /// the space that prompted it.
    private mutating func recordSentPacketsInTheirOwnSpaces(
        _ packets: consuming NetworkUniqueDeque<SentPacketRecord>,
        connection: QUICConnection
    ) {
        let now = connection.now
        while !packets.isEmpty {
            let packet = packets.removeFirst()
            let time = packet.pacedSendTime ?? now
            recordSentPacket(packet, time: time, connection: connection)
        }
    }

    /// Moves `packets` to the end of `collected`, and returns whether there were any.
    private static func collect(
        _ packets: consuming NetworkUniqueDeque<SentPacketRecord>,
        into collected: inout NetworkUniqueDeque<SentPacketRecord>
    ) -> Bool {
        let hadPackets = !packets.isEmpty
        while !packets.isEmpty {
            collected.append(packets.removeFirst())
        }
        return hadPackets
    }

    private var inBatch = false
    private var shouldResetTimer = false

    mutating func startBatch() {
        inBatch = true
        shouldResetTimer = false
    }

    // Asks for the timer to be set again when the current batch ends.
    mutating func requestTimerReset() {
        shouldResetTimer = true
    }

    mutating func endBatch(
        connection: QUICConnection,
        in eventContext: inout NetworkContext.EventContext
    ) {
        inBatch = false
        if shouldResetTimer {
            shouldResetTimer = false
            resetTimer(now: connection.now, connection: connection, in: &eventContext)
        }
    }

    // Note: drains 'sentPackets', leaving the caller's storage empty and reusable.
    @_optimize(speed)
    mutating func recordSentPackets(
        _ sentPackets: inout NetworkUniqueDeque<SentPacketRecord>,
        connection: QUICConnection,
        in eventContext: inout NetworkContext.EventContext
    ) {
        let now = connection.now
        while !sentPackets.isEmpty {
            let packet = sentPackets.removeFirst()
            let time = packet.pacedSendTime ?? now
            recordSentPacket(packet, time: time, connection: connection)
        }
        if inBatch {
            shouldResetTimer = true
        } else {
            resetTimer(now: now, connection: connection, in: &eventContext)
        }
    }

    func applyToAllInnerStatesImmutable(
        closure: (borrowing InnerState, PacketNumberSpace) -> Void
    ) {
        closure(initialInnerState, .initial)
        closure(handshakeInnerState, .handshake)
        closure(applicationDataInnerState, .applicationData)
    }

    mutating func applyToAllInnerStatesMutable(
        closure: (inout InnerState, PacketNumberSpace) -> Void
    ) {
        closure(&initialInnerState, .initial)
        closure(&handshakeInnerState, .handshake)
        closure(&applicationDataInnerState, .applicationData)
    }

    @discardableResult
    mutating func withMutableInnerState<R>(
        packetNumberSpace: PacketNumberSpace,
        closure: (inout InnerState) -> R
    ) -> R {
        switch packetNumberSpace {
        case .initial: return closure(&initialInnerState)
        case .handshake: return closure(&handshakeInnerState)
        case .applicationData: return closure(&applicationDataInnerState)
        }
    }

    @discardableResult
    mutating func withMutableInnerState<R>(
        packetNumberSpace: PacketNumberSpace,
        packet: consuming SentPacketRecord,
        closure: (inout InnerState, consuming SentPacketRecord) -> R
    ) -> R {
        switch packetNumberSpace {
        case .initial: return closure(&initialInnerState, packet)
        case .handshake: return closure(&handshakeInnerState, packet)
        case .applicationData: return closure(&applicationDataInnerState, packet)
        }
    }

    @discardableResult
    func withImmutableInnerState<R>(
        packetNumberSpace: PacketNumberSpace,
        closure: (_: borrowing InnerState) -> R
    ) -> R {
        switch packetNumberSpace {
        case .initial: return closure(initialInnerState)
        case .handshake: return closure(handshakeInnerState)
        case .applicationData: return closure(applicationDataInnerState)
        }
    }

    func getLargestAckedPN(packetNumberSpace: PacketNumberSpace) -> PacketNumber {
        connection?.largestAckedPacketNumber(space: packetNumberSpace) ?? .none
    }

    mutating func getLargestSentPN(packetNumberSpace: PacketNumberSpace) -> PacketNumber {
        withMutableInnerState(packetNumberSpace: packetNumberSpace) { innerState in
            innerState.largestSentPacketNumber
        }
    }

    static func logAckElicitingPacketsInFlight(packetCount: Int, connection: QUICConnection) {
        #if QlogOutput
        if let qLog = connection.qLog {
            qLog.congestionControlUpdated(packetsInFlight: UInt64(packetCount), timestamp: connection.now)
        }
        #endif
    }

    static func logPacketLost(
        packet: borrowing SentPacketRecord,
        trigger: QLogPacketLostTrigger,
        connection: QUICConnection
    ) {
        #if QlogOutput
        if let qLog = connection.qLog {
            qLog.packetLost(
                packet,
                trigger: trigger,
                timestamp: connection.now
            )
        }
        #endif
    }

    mutating func findLostPacketInner(
        pnSpace: PacketNumberSpace,
        timeNow: NetworkClock.Instant,
        connection: QUICConnection,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        connection.applyToAllMutablePaths { path in
            let maxRTT = max(path.rtt.latestRTT, path.rtt.smoothedRTT)
            let lossDelay = withImmutableInnerState(packetNumberSpace: pnSpace) {
                max(Recovery.timerGranularity, maxRTT + (maxRTT >> $0.timeThreshold))
            }
            path.recoveryState.lossDelay = lossDelay
        }
        connection.stats.increment(.retransmitTimeOut)

        var lostPacket = false
        var lostPackets: [PacketIdentifier] = []
        withMutableInnerState(packetNumberSpace: pnSpace) { innerState in

            var ackElicitingPacketsInFlight = innerState.ackElicitingPacketsInFlight
            let largestAckedPacketNumber = connection.largestAckedPacketNumber(space: pnSpace)
            let packetThreshold = innerState.packetThreshold
            var lossTime = NetworkClock.Instant.zero

            innerState.iterateSentPacketEntries { entry in
                let pn = entry.packet.number
                guard entry.lostTime == .zero,
                    pn <= largestAckedPacketNumber,
                    entry.sentTime <= timeNow
                else {
                    // Returning true continues looping
                    return true
                }

                var lostPacketSentTime: NetworkClock.Instant
                var pathLossDelay: NetworkDuration
                if let lossDelay = connection.withPath(
                    entry.packet.sentPath,
                    { (path: inout QUICPath) in path.recoveryState.lossDelay }
                ) {
                    pathLossDelay = lossDelay
                    lostPacketSentTime = timeNow - pathLossDelay
                } else {
                    // We lost the path where this packet was
                    // last sent, so assume this packet was lost.
                    lostPacketSentTime = .maximum
                    pathLossDelay = .zero
                }
                if entry.sentTime <= lostPacketSentTime
                    || (largestAckedPacketNumber != PacketNumber.none
                        && largestAckedPacketNumber >= pn
                            + packetThreshold)
                {
                    connection.log.datapath(
                        "Declaring packet lost \(pn) in \(entry.packet.numberSpace), sent time \(entry.sentTime) <= \(lostPacketSentTime), or sent packet number \(largestAckedPacketNumber) >= \(pn + packetThreshold)"
                    )
                    connection.stats.increment(.txLostPackets)
                    connection.stats.increment(.txLostBytes, by: entry.packet.totalLength)
                    if entry.packet.ectMarked {
                        connection.stats.increment(.ecnCapablePacketsLost)
                    }
                    // Defer removing from sent_packet for at least one
                    // RTT and set the lost time.
                    // See `retransmitPackets` and `removeLostPackets`.
                    entry.lostTime = timeNow
                    if entry.packet.isAckEliciting {
                        if ackElicitingPacketsInFlight > 0 {
                            ackElicitingPacketsInFlight -= 1
                        } else {
                            connection.log.fault("Cannot decrement ackElicitingPacketsInFlight below zero")
                        }
                    }
                    lostPackets.append(entry.packet.identifier)
                    Recovery.logAckElicitingPacketsInFlight(
                        packetCount: ackElicitingPacketsInFlight,
                        connection: connection
                    )
                } else if lossTime == .zero {
                    lossTime = entry.sentTime + pathLossDelay
                    connection.log.datapath("Reset lossTime to \(lossTime)")
                } else {
                    // Stop looping
                    return false
                }

                // Continue looping
                return true
            }
            innerState.ackElicitingPacketsInFlight = ackElicitingPacketsInFlight
            innerState.lossTime = lossTime
            innerState.lostPacketCount += lostPackets.count
        }

        if !lostPackets.isEmpty {
            log.datapath("Found \(lostPackets.count) lost packets")
            withMutableInnerState(packetNumberSpace: pnSpace) { innerState in
                innerState.declarePacketLost(lostPackets, connection: connection)
            }
            retransmitPackets(lostPackets, connection: connection, in: &eventContext)
            lostPacket = true
        }
        return lostPacket
    }

    mutating func retransmitPackets(
        _ lostPackets: [PacketIdentifier],
        connection: QUICConnection,
        in eventContext: inout NetworkContext.EventContext
    ) {
        for identifier in lostPackets {
            var discardInitialRecoveryState = false
            var sentPackets = NetworkUniqueDeque<SentPacketRecord>()
            withMutableInnerState(packetNumberSpace: identifier.space) {
                innerState in
                // The lost packet stays in `outstandingPackets` (see `removeLostPackets`), so a
                // late ACK for it is still recognized as a spurious loss.
                let found = innerState.findSentPacketEntry(packetNumber: identifier.number) { entry in
                    sentPackets = connection.retransmitPacket(
                        entry.packet,
                        discardInitialRecoveryState: &discardInitialRecoveryState,
                        in: &eventContext
                    )
                }
                guard found else {
                    return
                }
                innerState.retainLostPacket(identifier.number)
            }
            recordSentPacketsInTheirOwnSpaces(sentPackets, connection: connection)
            if discardInitialRecoveryState {
                self.resetPNSpace(packetNumberSpace: .initial, connection: connection)
                _ = connection.withCurrentPath { (path: inout QUICPath) in
                    self.resetPTOCount(path: &path)
                }
            }
        }

        // We may have lost a PMTUD probe, so check if we want to resend it
        resendPMTUDProbeIfNeeded(path: nil, connection: connection, in: &eventContext)
    }

    // Probing for the path MTU sends packets, so the path is borrowed for work while it does.
    private mutating func resendPMTUDProbeIfNeeded(
        path pathID: MultiplexingPathIdentifier?,
        connection: QUICConnection,
        in eventContext: inout NetworkContext.EventContext
    ) {
        guard let pathID = pathID ?? connection.currentPathID else { return }
        var sentPackets = NetworkUniqueDeque<SentPacketRecord>()
        let probed: Void? = connection.withPathWorkFromRecovery(pathID) { (path: inout QUICPath) in
            path.withPMTUDState { (state: inout PMTUDState, path: inout QUICPath) in
                state.tryToSend(on: &path, sentPackets: &sentPackets, in: &eventContext)
            }
        }
        guard probed != nil else { return }
        recordSentPackets(&sentPackets, connection: connection, in: &eventContext)
    }

    @discardableResult
    mutating func findLostPacket(
        pnSpace: PacketNumberSpace? = nil,
        path: MultiplexingPathIdentifier? = nil,
        timeNow: NetworkClock.Instant,
        connection: QUICConnection,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        var packetLost = false
        if let pnSpace {
            packetLost = findLostPacketInner(
                pnSpace: pnSpace,
                timeNow: timeNow,
                connection: connection,
                in: &eventContext
            )
        } else {
            if findLostPacketInner(
                pnSpace: .initial,
                timeNow: timeNow,
                connection: connection,
                in: &eventContext
            ) {
                packetLost = true
            }
            if findLostPacketInner(
                pnSpace: .handshake,
                timeNow: timeNow,
                connection: connection,
                in: &eventContext
            ) {
                packetLost = true
            }
            if findLostPacketInner(
                pnSpace: .applicationData,
                timeNow: timeNow,
                connection: connection,
                in: &eventContext
            ) {
                packetLost = true
            }
        }
        if packetLost {
            // We may have lost a PMTUD probe, so check if we
            // want to resend it.
            resendPMTUDProbeIfNeeded(path: path, connection: connection, in: &eventContext)
            connection.sendAllEnqueuedOutboundDatagrams(in: &eventContext)
        }
        return packetLost
    }

    // Drops packets that were declared lost more than one RTT ago, measured on the path they
    // were sent on. This only runs from ACK processing, when the ACK newly acknowledges
    // something, so a lost packet is kept for at least one RTT, until the next ACK.
    mutating func removeLostPackets(
        now: NetworkClock.Instant,
        connection: QUICConnection
    ) {
        applyToAllInnerStatesMutable { innerState, _ in
            // Nothing is ever lost in the common case, so skip the walk.
            guard innerState.lostPacketCount > 0 else { return }
            var index = 0
            while index < innerState.outstandingPackets.count {
                let lostTime = innerState.outstandingPackets[index].lostTime
                if lostTime != .zero {
                    let sentPathID = innerState.outstandingPackets[index].packet.sentPath
                    let smoothedRTT: NetworkDuration
                    if let sentPathRTT = connection.withPath(
                        sentPathID,
                        { (sentPath: inout QUICPath) in sentPath.rtt.smoothedRTT }
                    ) {
                        smoothedRTT = sentPathRTT
                    } else {
                        // An ACK can't be matched to a path that is gone, so remove it now.
                        smoothedRTT = .zero
                    }
                    if lostTime.duration(to: now) > smoothedRTT {
                        _ = innerState.removeSentPacket(at: index)
                        if innerState.lostPacketCount == 0 {
                            return
                        }
                        continue
                    }
                }
                index += 1
            }
        }
    }

    func peerCompletedValidation(connection: QUICConnection) -> Bool {
        connection.isServer || connection.isHandshakeConfirmed || receivedHandshakeAck
            || received1RTTAck
    }

    func updateEarliestTime(
        innerState: borrowing InnerState,
        innerPNSpace: PacketNumberSpace,
        earliestTimeType: EarliestTimeType,
        handshakeCompleted: Bool,
        currentEarliestTime: NetworkClock.Instant
    ) -> (NetworkClock.Instant, PacketNumberSpace)? {
        let timeVar =
            earliestTimeType == .lossTime
            ? innerState.lossTime : innerState.timeOfLastSentAckElicitingPacket
        if innerPNSpace == .initial {
            return (timeVar, innerPNSpace)
        } else {
            if innerPNSpace == .applicationData && !handshakeCompleted {
                return nil
            }
            if timeVar != .zero, currentEarliestTime == .zero || timeVar < currentEarliestTime {
                return (timeVar, innerPNSpace)
            }
        }
        return nil
    }

    func getEarliestTime(
        earliestTimeType: EarliestTimeType,
        connection: QUICConnection
    ) -> (time: NetworkClock.Instant, space: PacketNumberSpace) {
        var earliestTime: NetworkClock.Instant = .zero
        var pnSpace: PacketNumberSpace = .initial
        let handshakeCompleted = connection.state == .connected
        applyToAllInnerStatesImmutable { innerState, packetNumberSpace in
            (earliestTime, pnSpace) =
                updateEarliestTime(
                    innerState: innerState,
                    innerPNSpace: packetNumberSpace,
                    earliestTimeType: earliestTimeType,
                    handshakeCompleted: handshakeCompleted,
                    currentEarliestTime: earliestTime
                ) ?? (earliestTime, pnSpace)
        }
        return (earliestTime, pnSpace)
    }

    /// The space with ack-eliciting packets in flight whose last ack-eliciting packet was sent earliest.
    /// RFC 9002 Section 6.2.4 requires the probe in a space that is waiting for an acknowledgment, and
    /// a space whose packets were all acknowledged has no probe to send. The application data space
    /// is skipped until the handshake is confirmed (RFC 9002 Section 6.2.1). Returns `nil` when no space
    /// is eligible, for example when only application data is in flight before the handshake is
    /// confirmed.
    func spaceToProbeWithPacketsInFlight(connection: QUICConnection) -> PacketNumberSpace? {
        let handshakeConfirmed = connection.isHandshakeConfirmed
        var earliestTime: NetworkClock.Instant = .zero
        var earliestSpace: PacketNumberSpace?
        applyToAllInnerStatesImmutable { innerState, packetNumberSpace in
            guard innerState.ackElicitingPacketsInFlight > 0 else {
                return
            }
            if packetNumberSpace == .applicationData && !handshakeConfirmed {
                return
            }
            let sentTime = innerState.timeOfLastSentAckElicitingPacket
            if earliestSpace == nil || sentTime < earliestTime {
                earliestTime = sentTime
                earliestSpace = packetNumberSpace
            }
        }
        return earliestSpace
    }

    func setTimer(
        delay: NetworkDuration,
        now: NetworkClock.Instant,
        connection: QUICConnection,
        in eventContext: inout NetworkContext.EventContext
    ) {
        guard let timerID = timerID else {
            return
        }
        connection.timer.reschedule(
            identifier: timerID,
            fromNow: delay,
            timerNow: now,
            in: &eventContext
        )
        log.datapath("Reset loss recovery timer [T\(timerID)] to \(delay)")
    }

    mutating func resetPTOCount(path: inout QUICPath) {
        path.recoveryState.PTOCount = 0
        firstPTOTimestamp = nil
        log.datapath("PTO count reset to 0")
        connection?.noteProbeTimeoutCountReset(on: &path)
    }

    mutating func sendPTO(
        connection: QUICConnection,
        path: inout QUICPath,
        in eventContext: inout NetworkContext.EventContext
    ) {
        var sentPTO = false

        var discardInitialRecoveryState = false
        // Recording needs the whole `Recovery`, which the loop below holds exclusively, so the packets
        // every space's probe built are collected here and recorded once it ends.
        var probePackets = NetworkUniqueDeque<SentPacketRecord>(minimumCapacity: 2)
        // A PTO retransmits at most two packets in all, not two per space. Each space is searched from
        // its most recently sent packet backwards, in the order Initial, Handshake, Application Data.
        var retransmissionsLeft = 2
        let handshakeConfirmed = connection.isHandshakeConfirmed
        applyToAllInnerStatesMutable { innerState, packetNumberSpace in
            let ackElicitingPacketsInFlight = innerState.ackElicitingPacketsInFlight
            guard ackElicitingPacketsInFlight > 0 else {
                return
            }
            // RFC 9002, Section 6.2.1: "An endpoint MUST NOT set its PTO timer for the Application Data
            // packet number space until the handshake is confirmed." A PTO in another space must not
            // probe with it either. A client's 0-RTT packets are in this space, and a retransmission picks
            // its keys when it is built, so before the server accepts or rejects early data the 0-RTT data
            // could go out under 1-RTT keys. The packets stay outstanding and become eligible once the
            // handshake is confirmed.
            if packetNumberSpace == .applicationData && !handshakeConfirmed {
                connection.log.datapath("Handshake not confirmed, not probing with application data")
                return
            }

            connection.log.datapath(
                "PTO \(path.recoveryState.PTOCount) (\(packetNumberSpace)) fired on path \(path.pathIdentifier) with \(ackElicitingPacketsInFlight) ack-eliciting packets in flight"
            )

            let hasAckEliciting = connection.withPendingItems(for: packetNumberSpace) {
                $0.hasAckElicitingPendingItems
            }

            if hasAckEliciting {
                connection.log.datapath("Sending next frames with new data as PTOs")
                let packets = connection.sendFramesFromRecovery(
                    on: &path,
                    ignoreCongestionWindow: true,
                    discardInitialRecoveryState: &discardInitialRecoveryState,
                    in: &eventContext
                )
                // Only a collected packet counts as a probe; the pending items may write no payload.
                if Recovery.collect(packets, into: &probePackets) {
                    sentPTO = true
                } else {
                    connection.log.datapath(
                        "Unable to force send PTOs, likely flow-controlled or unavailable"
                    )
                }

            } else {
                guard retransmissionsLeft > 0 else { return }
                connection.log.datapath("Retransmitting up to \(retransmissionsLeft) tail packets as PTO")

                // Newest first: the tail packets are the ones most likely to have been lost without a
                // later packet being acknowledged to reveal it.
                var index = innerState.outstandingPackets.count - 1
                while index >= 0, retransmissionsLeft > 0 {
                    defer { index -= 1 }

                    var packets: NetworkUniqueDeque<SentPacketRecord>?
                    var packetIsAckEliciting: Bool?
                    var packetIsLost = false
                    innerState.findSentPacketEntry(index: index) { entry in
                        // Its contents were already queued for retransmission when it was
                        // declared lost.
                        guard entry.lostTime == .zero else {
                            packetIsLost = true
                            return
                        }
                        Recovery.logPacketLost(
                            packet: entry.packet,
                            trigger: .pto,
                            connection: connection
                        )
                        packetIsAckEliciting = entry.packet.isAckEliciting
                        guard entry.packet.isAckEliciting else {
                            return
                        }
                        packets = connection.retransmitOnePacketForced(
                            packet: entry.packet,
                            path: &path,
                            discardInitialRecoveryState: &discardInitialRecoveryState,
                            in: &eventContext
                        )
                    }
                    if packetIsLost {
                        continue
                    }

                    if let packets, Recovery.collect(packets, into: &probePackets) {
                        sentPTO = true
                        retransmissionsLeft -= 1
                    } else {
                        if let packetIsAckEliciting, !packetIsAckEliciting {
                            connection.log.datapath("Could not send PTO packet, not ack eliciting, trying next")
                        } else {
                            connection.log.error("Could not send first PTO packet")
                        }
                    }
                }
            }
        }
        recordSentPacketsInTheirOwnSpaces(probePackets, connection: connection)

        if !sentPTO {
            if totalAckElicitingPacketsInFlight == 0, peerCompletedValidation(connection: connection) {
                // Nothing is in flight to probe for, so the state must have changed between arming the
                // timer and it firing (e.g. the handshake completed and cleared the in-flight packets).
                // `resetTimer` cancels the timer for this state once we return.
                connection.log.fault("PTO fired after validation")
                return
            }

            // Send an ack-eliciting probe because either:
            // - packets are in flight, RFC 9002 Section 6.2.4 requires a probe
            // - nothing is in flight and the peer has not validated our address, RFC 9002 Section 6.2.2.1
            // requires an anti-deadlock packet to unblock the server.
            // The PING is padded when it goes out in an initial packet.
            connection.log.datapath("Sending a PING as PTO")
            // With packets in flight the probe goes in the space with the earliest ack-eliciting send time.
            // With none in flight, or none in an eligible space (RFC 9002 Section 6.2.2.1), a client sends a
            // Handshake packet if it has Handshake keys, and otherwise a padded Initial packet.
            let packetNumberSpace: PacketNumberSpace
            if let spaceWithPacketsInFlight = spaceToProbeWithPacketsInFlight(connection: connection) {
                packetNumberSpace = spaceWithPacketsInFlight
            } else if connection.protector.sealKeyReady(for: .handshake) {
                packetNumberSpace = .handshake
            } else {
                packetNumberSpace = .initial
            }
            connection.withPendingItems(for: packetNumberSpace) { item in
                item.ping = true
            }

            sentPTO = true

            let packets = connection.sendFramesFromRecovery(
                on: &path,
                ignoreCongestionWindow: true,
                discardInitialRecoveryState: &discardInitialRecoveryState,
                in: &eventContext
            )
            if packets.isEmpty {
                connection.log.datapath(
                    "Unable to force send PTOs, likely flow-controlled or unavailable"
                )
            }
            recordSentPacketsInTheirOwnSpaces(packets, connection: connection)
        }

        if discardInitialRecoveryState {
            self.resetPNSpace(packetNumberSpace: .initial, connection: connection, borrowedPath: &path)
            self.resetPTOCount(path: &path)
        }
        guard sentPTO else {
            log.error("Could not send PTO")
            return
        }
        path.recoveryState.PTOCount += 1
        connection.stats.increment(.probeTimeOuts)
        connection.noteProbeTimeoutCountChanged(on: &path)

        #if QlogOutput
        if let qLog = connection.qLog {
            qLog.recoveryUpdated(
                ptoCount: UInt64(path.recoveryState.PTOCount),
                inRecovery: nil,
                timestamp: connection.now
            )
        }
        #endif

        let hasLargerPacketCount = withImmutableInnerState(packetNumberSpace: .applicationData) {
            innerState in
            innerState.largerPacketCount > 0
        }
        if hasLargerPacketCount {
            var sentPackets = NetworkUniqueDeque<SentPacketRecord>()
            let ptoCount = path.recoveryState.PTOCount
            path.withPMTUDState { (state: inout PMTUDState, path: inout QUICPath) in
                state.ptoEvent(
                    on: &path,
                    ptoCount: ptoCount,
                    sentPackets: &sentPackets,
                    in: &eventContext
                )
            }
            recordSentPackets(&sentPackets, connection: connection, in: &eventContext)
        }
    }

    mutating func timerFired(
        at timeNow: NetworkClock.Instant,
        in eventContext: inout NetworkContext.EventContext
    ) {
        guard let connection = connection else {
            return
        }
        let (lossTime, _) = getEarliestTime(
            earliestTimeType: EarliestTimeType.lossTime,
            connection: connection
        )
        if lossTime != .zero {
            log.datapath("Recovery timer fired, finding lost packets")
            findLostPacket(timeNow: timeNow, connection: connection, in: &eventContext)
        } else {
            log.datapath("Recovery timer fired, PTO")
            if connection.maxPTODuration > .zero, let firstPTOTimestamp {
                let ptoDuration = firstPTOTimestamp.duration(to: timeNow)
                if ptoDuration >= connection.maxPTODuration {
                    log.error("PTO limit reached after \(ptoDuration), closing connection")
                    ptoLimitReached = true
                    return
                }
            }
            firstPTOTimestamp = firstPTOTimestamp ?? timeNow
            // The PTO sends packets, so the current path is borrowed for work while it does. Sends that waited for
            // the path are replayed by whoever claimed the send path around the recovery timer.
            if let currentPathID = connection.currentPathID {
                let sentPTO: Void? = connection.withPathWorkFromRecovery(currentPathID) { (path: inout QUICPath) in
                    sendPTO(connection: connection, path: &path, in: &eventContext)
                }
                if sentPTO == nil {
                    connection.log.error("PTO timer fired after the current path was released")
                }
            }
        }
        resetTimer(now: timeNow, connection: connection, in: &eventContext)
    }

    static func PTOPeriod(
        sRTT: NetworkDuration,
        variance: NetworkDuration,
        ackDelay: NetworkDuration
    ) -> NetworkDuration {
        sRTT + max(4 * variance, Recovery.timerGranularity) + ackDelay
    }

    static func computedPTO(rtt: borrowing RTT) -> NetworkDuration {
        if rtt.hasInitialMeasurement {
            return PTOPeriod(
                sRTT: rtt.smoothedRTT,
                variance: rtt.RTTVariance,
                ackDelay: rtt.remoteMaxAckDelay
            )
        } else {
            let (sRTT, varRTT) = rtt.cachedRTT
            return PTOPeriod(sRTT: sRTT, variance: varRTT, ackDelay: rtt.remoteMaxAckDelay)
        }
    }

    static func inPersistentCongestion(
        rtt: borrowing RTT,
        largestTime: NetworkClock.Instant,
        smallestTime: NetworkClock.Instant
    ) -> Bool {
        //
        // RFC 9002: The persistent congestion period SHOULD NOT start
        // until there is at least one RTT sample. Before the first RTT
        // sample, a sender arms its PTO timer based on the initial RTT,
        // which could be substantially larger than the actual RTT.
        // Requiring a prior RTT sample prevents a sender from
        // establishing persistent congestion with potentially too few probes.
        //
        guard rtt.hasInitialMeasurement else {
            return false
        }
        // There is no persistent congestion period before a lost packet has updated the sent
        // times, when `smallestTime` still holds its initial (or post-persistent-congestion
        // reset) maximum and `largestTime` is zero or stale. Skipping here also keeps the
        // addition below from overflowing.
        guard largestTime >= smallestTime else {
            return false
        }
        let pto = Recovery.computedPTO(rtt: rtt)
        return (largestTime >= smallestTime + pto * Constants.persistentCongestionThreshold)
    }

    mutating func resetTimer(
        now: NetworkClock.Instant,
        connection: QUICConnection,
        in eventContext: inout NetworkContext.EventContext
    ) {
        // if there are ack eliciting packets on any of the innerStates, the L4S error should not be emitted
        if totalAckElicitingPacketsInFlight == 0 && peerCompletedValidation(connection: connection) {
            log.datapath("No ack eliciting packets in flight, cancelling timer")
            // Nothing is in flight to probe for, so no PTO episode is running.
            firstPTOTimestamp = nil
            setTimer(delay: .zero, now: now, connection: connection, in: &eventContext)
            _ = connection.withCurrentPath { (path: inout QUICPath) in
                guard path.isValidated else { return }
                var bytesInFlight: UInt64 = 0
                bytesInFlight = path.congestionControlBytesInFlight

                // We process non-ack eliciting packets in loss_recovery for
                // L4S as we want to do CE processing and loss recovery on
                // them. This ends up adding inflight eligible packets (such
                // as those containing PADDING frames) to bytes_in_flight.
                if !connection.isL4SEnabled && bytesInFlight != 0 {
                    log.error(
                        "No ack eliciting outstanding packets, bytesInFlight on path \(path.pathIdentifier) is \(bytesInFlight), and not 0"
                    )
                }
            }
            return
        }
        var timeout: NetworkDuration = .zero
        let (lossTime, _) = getEarliestTime(earliestTimeType: .lossTime, connection: connection)
        if lossTime != .zero {
            // Time threshold loss detection.
            if now < lossTime {
                timeout = now.duration(to: lossTime)
            } else {
                // lossTime has already passed
                timeout = .microseconds(1000)
            }
            setTimer(delay: timeout, now: now, connection: connection, in: &eventContext)
        } else if connection.isAtAntiAmplificationLimit(
            initialPacketsOnly: hasOnlyInitialAckElicitingPacketsInFlight
        ) {
            // A PTO sends nothing while the server is at the limit, and packets sent on PTO count against
            // it, so the timer stays unarmed until the client's datagrams raise the budget.
            log.debug("Server is at the anti-amplification limit, cancelling timer")
            // Time spent waiting for the client is not PTO time, so the next PTO starts a new episode
            // instead of finding the PTO duration limit already spent.
            firstPTOTimestamp = nil
            setTimer(delay: .zero, now: now, connection: connection, in: &eventContext)
        } else {
            // Arm PTO
            let (sentTime, pnSpace) = getEarliestTime(
                earliestTimeType: .lastSentAckElicitingTime,
                connection: connection
            )
            // Consider arming the PTO on the current path. A path that is being worked on, in the middle of
            // a send, is read from what was true when that work began.
            guard connection.currentPathID != nil else { return }
            if pnSpace == .applicationData && !connection.isHandshakeConfirmed {
                log.datapath("Handshake not confirmed, cancelling timer")
                setTimer(delay: .zero, now: now, connection: connection, in: &eventContext)
                _ = connection.withCurrentPath { (path: inout QUICPath) in
                    path.recoveryState.PTOPeriod = .zero
                }
                return
            }
            let (probeTimeout, ptoCount) =
                connection.withCurrentPath { (path: inout QUICPath) in
                    (Recovery.computedPTO(rtt: path.rtt), path.recoveryState.PTOCount)
                }
                ?? (connection.currentPathState.probeTimeout, connection.currentPathState.ptoCount)
            timeout = probeTimeout << ptoCount
            _ = connection.withCurrentPath { (path: inout QUICPath) in
                path.recoveryState.PTOPeriod = timeout
            }
            // Check if sentTime has already elapsed
            if sentTime + timeout > now {
                computedTimeout = now.duration(to: sentTime + timeout)
            } else {
                computedTimeout = timeout
            }
            // The limit is only checked when the timer fires, so do not let the backoff carry the timer past
            // it: the connection closes when the limit is reached, not at the first backed-off PTO after it.
            // A zero delay cancels the timer, so keep the delay at least a timer granularity.
            if connection.maxPTODuration > .zero, let firstPTOTimestamp {
                let untilLimit = now.duration(to: firstPTOTimestamp.advanced(by: connection.maxPTODuration))
                computedTimeout = min(computedTimeout, max(untilLimit, Recovery.timerGranularity))
            }
            log.datapath("Resetting recovery timer to \(computedTimeout)")
            setTimer(delay: computedTimeout, now: now, connection: connection, in: &eventContext)
        }
    }

    mutating func resetAll(in eventContext: inout NetworkContext.EventContext) {
        let connection = connection
        applyToAllInnerStatesMutable { innerState, _ in
            innerState.reset(connection: connection)
        }

        // TODO: Later, instead use a timer on the many-to-many to delay teardown on close
        self.connection?.timer.stop(in: &eventContext)
        self.connection = nil
    }

    /// Stops the packets sent on a path that has been torn down from being counted against another path.
    ///
    /// A path's identifier is reused as soon as the path is removed, so a packet that still names it would have its
    /// ack or loss taken out of the congestion control of whichever path is next given the identifier, which never
    /// counted the packet as in flight.
    mutating func detachPackets(from pathID: MultiplexingPathIdentifier) {
        applyToAllInnerStatesMutable { innerState, _ in
            innerState.iterateSentPacketEntries { entry in
                if entry.packet.sentPath == pathID {
                    entry.packet.sentPath = .none
                }
                return true
            }
        }
    }

    var hasOutstandingPackets: Bool {
        var hasOutstandingPackets = false
        applyToAllInnerStatesImmutable { innerState, _ in
            if innerState.hasOutstandingPackets {
                hasOutstandingPackets = true
            }
        }
        return hasOutstandingPackets
    }

    // The PTO timer is shared across packet number spaces, so decisions about whether there is
    // anything left to probe for consider every space.
    var totalAckElicitingPacketsInFlight: Int {
        var totalAckElicitingPacketsInFlight = 0
        applyToAllInnerStatesImmutable { innerState, _ in
            totalAckElicitingPacketsInFlight += innerState.ackElicitingPacketsInFlight
        }
        return totalAckElicitingPacketsInFlight
    }

    // Whether the only ack-eliciting packets in flight are in the Initial space.
    var hasOnlyInitialAckElicitingPacketsInFlight: Bool {
        let total = totalAckElicitingPacketsInFlight
        return total > 0 && total == initialInnerState.ackElicitingPacketsInFlight
    }

    mutating func resetPNSpace(
        packetNumberSpace: PacketNumberSpace,
        connection: QUICConnection
    ) {
        withMutableInnerState(packetNumberSpace: packetNumberSpace) {
            innerState in
            innerState.reset(connection: connection)
            Recovery.logAckElicitingPacketsInFlight(
                packetCount: innerState.ackElicitingPacketsInFlight,
                connection: connection
            )
        }
    }

    /// Like `resetPNSpace(packetNumberSpace:connection:)`, for a caller that has `borrowedPath` borrowed. No
    /// other path can be looked up while one is borrowed, so what was sent on that path is refunded directly.
    mutating func resetPNSpace(
        packetNumberSpace: PacketNumberSpace,
        connection: QUICConnection,
        borrowedPath: inout QUICPath
    ) {
        withMutableInnerState(packetNumberSpace: packetNumberSpace) {
            innerState in
            let qLog = connection.qLog
            innerState.reset(connection: connection) { (pathID: MultiplexingPathIdentifier, bytes: Int) in
                if pathID == borrowedPath.pathIdentifier {
                    borrowedPath.congestionControlPacketDiscarded(bytesSent: bytes, qlog: qLog)
                } else {
                    connection.refundCongestionControlCharge(bytes: bytes, on: pathID)
                }
            }
            Recovery.logAckElicitingPacketsInFlight(
                packetCount: innerState.ackElicitingPacketsInFlight,
                connection: connection
            )
        }
    }

    mutating func receivedAck(
        ack: consuming FrameAck,
        ackedPath ackedPathID: MultiplexingPathIdentifier,
        connection: QUICConnection,
        in eventContext: inout NetworkContext.EventContext
    ) {
        let packetNumberSpace = ack.packetNumberSpace
        if packetNumberSpace == PacketNumberSpace.handshake {
            receivedHandshakeAck = true
        } else if packetNumberSpace == PacketNumberSpace.applicationData {
            received1RTTAck = true
        }
        _ = connection.withPath(ackedPathID) { (ackedPath: inout QUICPath) in ackedPath.congestionControlAckBegin() }

        let timeNow = connection.now
        var foundNewlyAckedPackets = false
        withMutableInnerState(packetNumberSpace: packetNumberSpace) {
            innerState in
            let ackLargest = ack.largest
            // ECN validation needs the value from before this ACK, so it is saved before the
            // update below.
            let previousLargestAcked = connection.largestAckedPacketNumber(
                space: packetNumberSpace
            )
            var largestAckedPacketNumber = previousLargestAcked
            if largestAckedPacketNumber == .none {
                largestAckedPacketNumber = ackLargest
            } else {
                largestAckedPacketNumber = max(largestAckedPacketNumber, ackLargest)
            }
            connection.setLargestAckedPacketNumber(
                largestAckedPacketNumber,
                space: packetNumberSpace
            )

            // If this packet is newly acked (otherwise we wouldn't find it).
            var foundPacketSentTime: NetworkClock.Instant? = nil
            let found = innerState.findSentPacketEntry(
                packetNumber: largestAckedPacketNumber
            ) { largestAckedEntry in
                if largestAckedEntry.packet.isAckEliciting {
                    // Then we take a new RTT sample if it is valid
                    let sentPathID = largestAckedEntry.packet.sentPath
                    if connection.hasPath(sentPathID) {
                        if ack.packetNumberSpace != PacketNumberSpace.applicationData {
                            innerState.log.datapath("Using ack delay \(ack.delay)")
                            ack.setDelay(0)
                        }
                        // RFC 9000 Section 19.3: the ACK Delay field is decoded by multiplying it
                        // by 2 to the power of the peer's ack_delay_exponent.
                        let ackDuration = largestAckedEntry.sentTime.duration(to: timeNow)
                        let ackDelay = NetworkDuration.microseconds(ack.delay << connection.ack.remoteDelayExponent)
                        let qLog = connection.qLog
                        _ = connection.withPath(sentPathID) { (sentPath: inout QUICPath) in
                            sentPath.rtt.processNewSample(
                                ackDuration: ackDuration,
                                packetAckedTime: timeNow,
                                ackDelay: ackDelay
                            )
                            #if QlogOutput
                            if let qLog {
                                qLog.rttUpdated(
                                    minRTT: sentPath.rtt.minRTT,
                                    smoothedRTT: sentPath.rtt.smoothedRTT,
                                    latestRTT: sentPath.rtt.latestRTT,
                                    rttVariance: sentPath.rtt.RTTVariance,
                                    timestamp: timeNow
                                )
                            }
                            #endif
                        }
                    }
                } else {
                    innerState.log.datapath(
                        "Largest acked is newly acked but not ack-eliciting, not taking new RTT sample"
                    )
                }
                foundPacketSentTime = largestAckedEntry.sentTime
            }
            if let foundPacketSentTime {
                innerState.largestAckedPNSentTime = foundPacketSentTime
            }
            if !found {
                innerState.log.datapath(
                    "Largest acked is not newly acked (or unknown), not taking new RTT sample"
                )
            }

            foundNewlyAckedPackets = innerState.findNewlyAckedPackets(
                ackFrame: ack,
                previousLargestAcked: previousLargestAcked,
                pathID: ackedPathID,
                now: timeNow,
                connection: connection,
                in: &eventContext
            )
        }

        // Find newly acked packets
        if !foundNewlyAckedPackets {
            log.datapath("No newly acked packets, returning")
            // Update the congestion window based on the previously saved per ACK receive state
            let qLog = connection.qLog
            _ = connection.withPath(ackedPathID) { (ackedPath: inout QUICPath) in
                ackedPath.congestionControlAckEnd(mss: ackedPath.mss, packetsLost: false, qlog: qLog)
                connection.holdStateIfCurrent(ackedPath)
            }
            return
        }

        var oldestSentEntryPacketNumber: PacketNumber?
        let largestAckedPacketNumber = connection.largestAckedPacketNumber(space: packetNumberSpace)
        withImmutableInnerState(packetNumberSpace: packetNumberSpace) {
            innerState in
            // Packets already declared lost can't be declared lost again.
            oldestSentEntryPacketNumber = innerState.oldestUnlostPacketNumber
        }

        // Don't detect lost packets when this ACK has no impact on the list of outstanding packets.
        var packetsLost = false
        if let oldestSentEntryPacketNumber,
            oldestSentEntryPacketNumber.value < largestAckedPacketNumber
        {
            packetsLost = findLostPacket(
                pnSpace: packetNumberSpace,
                path: ackedPathID,
                timeNow: timeNow,
                connection: connection,
                in: &eventContext
            )
        }
        // Update the congestion window based on the previously saved per ACK received state
        let ackEndQLog = connection.qLog
        let anyPacketsLost = packetsLost
        _ = connection.withPath(ackedPathID) { (ackedPath: inout QUICPath) in
            ackedPath.congestionControlAckEnd(mss: ackedPath.mss, packetsLost: anyPacketsLost, qlog: ackEndQLog)
            connection.holdStateIfCurrent(ackedPath)
        }
        removeLostPackets(now: timeNow, connection: connection)
        connection.checkFallbackRTT()

        // Any work/frames to send triggered by receiving this ACK is scheduled
        // in pendingItems and will be sent as part after inboundStopping

        if peerCompletedValidation(connection: connection) {
            _ = connection.withPath(ackedPathID) { (ackedPath: inout QUICPath) in
                resetPTOCount(path: &ackedPath)
            }
            firstPTOTimestamp = nil
        }

        if inBatch {
            shouldResetTimer = true
        } else {
            resetTimer(now: timeNow, connection: connection, in: &eventContext)
        }

        // Now that we have deal with all the ACK'ed packets,
        // it's safe to ask PMTUD to send packets.
        connection.applicationPendingItems.triggerAllStreamsUnblocked = true
    }
}
#endif
