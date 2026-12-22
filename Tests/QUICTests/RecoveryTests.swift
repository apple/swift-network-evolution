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
#elseif canImport(Network)
@_spi(Essentials) @_spi(ProtocolProvider) @testable import Network
#endif

#if canImport(SwiftNetworkTestSupport)
@_spi(Essentials) import SwiftNetworkTestSupport
#endif

#if canImport(SwiftNetworkTestHarness)
@_spi(TestHarness) @_spi(Essentials) @_spi(ProtocolProvider) import SwiftNetworkTestHarness
#endif

#if canImport(CryptoKit)
import CryptoKit
#elseif canImport(Crypto)
import Crypto
#endif

#if canImport(BasicContainers)
import BasicContainers
internal import DequeModule
#endif

@available(Network 0.1.0, *)
let recoveryTestsLogPrefixer: LogPrefixer = LogPrefixer("[RecoveryTests]")

@available(Network 0.1.0, *)
final class RecoveryTests: XCTestCase {
    var connection: QUICConnection!
    var pathID: MultiplexingPathIdentifier = 0
    // The base linkages are storage-backed, so lower harnesses have to come from storage
    // rather than being wrapped in a bare linkage.
    let storage = TestNetworkProtocolStorage(context: .implicitContext)

    override func setUp() {
        connection = NetworkContext.implicitContext.onQueue {
            QUICConnection(context: .implicitContext)
        }
        let expectation = XCTestExpectation()
        self.connection.context.async {
            self.pathID =
                self.connection.attachTestDatagramPath(
                    storage: self.storage,
                    dcid: QUICConnectionID(0),
                    scid: QUICConnectionID(0),
                    logPrefixer: recoveryTestsLogPrefixer
                ).pathID
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    override func tearDown() {
        self.connection.currentPathID = nil
        self.connection.context.onQueue {
            self.connection.destroyAllPaths(in: &self.connection.context.eventContext)
        }
    }

    func sentPacket(_ sentPacket: consuming SentPacketRecord, connection: QUICConnection) {
        var sentPacket = sentPacket
        // The packet builder tells the path about a packet it builds, before Recovery records it
        connection.notePathSent(&sentPacket)
        var packets = NetworkUniqueDeque<SentPacketRecord>()
        packets.append(sentPacket)
        // Driven straight from the test body rather than from the context queue, so
        // acquire the state directly instead of going through `fromExternal`.
        connection.recovery.recordSentPackets(
            &packets,
            connection: connection,
            in: &connection.context.eventContext
        )
    }

    func testInitialValues() {
        connection.testCurrentPath { (path: inout QUICPath) in
            XCTAssertEqual(path.recoveryState.PTOPeriod, .zero)
        }
        XCTAssertEqual(
            connection.recovery.getLargestAckedPN(packetNumberSpace: .initial),
            PacketNumber.none
        )
        XCTAssertEqual(
            connection.recovery.getLargestAckedPN(packetNumberSpace: .handshake),
            PacketNumber.none
        )
        XCTAssertEqual(
            connection.recovery.getLargestAckedPN(packetNumberSpace: .applicationData),
            PacketNumber.none
        )
        XCTAssertEqual(
            connection.recovery.getLargestSentPN(packetNumberSpace: .initial),
            PacketNumber.none
        )
        XCTAssertEqual(
            connection.recovery.getLargestSentPN(packetNumberSpace: .handshake),
            PacketNumber.none
        )
        XCTAssertEqual(
            connection.recovery.getLargestSentPN(packetNumberSpace: .applicationData),
            PacketNumber.none
        )
        for space in PacketNumberSpace.allCases {
            connection.recovery.withImmutableInnerState(packetNumberSpace: space) {
                innerState in
                XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 0)
            }
        }
    }

    func testSentPacket() {
        let space = connection.context.onQueue {
            var packet = SentPacketRecord()
            packet.identifier = .init(space: .initial, number: 1)
            packet.isInFlightEligible = true
            packet.isAckEliciting = true
            packet.totalLength = 20 + 96
            let sentPath = connection.currentPathID ?? .none
            packet.sentPath = sentPath
            let space = packet.identifier.space
            sentPacket(packet, connection: connection)
            return space
        }
        XCTAssertEqual(
            connection.recovery.getLargestSentPN(packetNumberSpace: space),
            1
        )
        //path.withCongestionControl { XCTAssertEqual($0.bytesInFlight, 116) }
        XCTAssertEqual(connection.testPath(pathID) { $0.congestionControlBytesInFlight }, 116)
        connection.recovery.withImmutableInnerState(packetNumberSpace: space) {
            innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 1)
        }
    }

    // The packet builder charges the path's congestion control for a packet when it builds it. A packet that
    // Recovery then refuses, for being sent out of order, must not stay charged: nothing would ever
    // acknowledge or lose it.
    func testOutOfOrderSentPacketIsNotLeftInFlight() {
        connection.context.onQueue {
            for number: Int64 in [5, 3] {
                var packet = SentPacketRecord()
                packet.identifier = .init(space: .applicationData, number: PacketNumber(number))
                packet.isInFlightEligible = true
                packet.isAckEliciting = true
                packet.totalLength = Int(number) * 100
                packet.sentPath = connection.currentPathID ?? .none
                sentPacket(packet, connection: connection)
            }
        }
        XCTAssertEqual(connection.recovery.getLargestSentPN(packetNumberSpace: .applicationData), 5)
        // Only packet 5 (500 bytes) is in flight; packet 3 (300 bytes) was refused and refunded
        XCTAssertEqual(connection.testPath(pathID) { $0.congestionControlBytesInFlight }, 500)
        connection.recovery.withImmutableInnerState(packetNumberSpace: .applicationData) { innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 1)
        }
    }

    func testResetInitialSpace() throws {
        let space = connection.context.onQueue {
            var packet = SentPacketRecord()
            packet.identifier = .init(space: .initial, number: 10)
            packet.isInFlightEligible = true
            packet.isAckEliciting = true
            packet.totalLength = 500 + 500
            packet.sentPath = connection.currentPathID ?? .none
            let space = packet.identifier.space

            sentPacket(packet, connection: connection)
            return space
        }

        XCTAssertEqual(
            connection.recovery.getLargestSentPN(
                packetNumberSpace: space
            ),
            10
        )

        connection.recovery.withImmutableInnerState(packetNumberSpace: space) {
            innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 1)
        }

        XCTAssertEqual(
            connection.recovery.getLargestAckedPN(
                packetNumberSpace: space
            ),
            PacketNumber.none
        )

        connection.recovery.resetPNSpace(packetNumberSpace: space, connection: connection)

        XCTAssertEqual(
            connection.recovery.getLargestSentPN(
                packetNumberSpace: space
            ),
            .none
        )
        connection.recovery.withImmutableInnerState(packetNumberSpace: space) {
            innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 0)
        }
        XCTAssertEqual(
            connection.recovery.getLargestAckedPN(
                packetNumberSpace: space
            ),
            PacketNumber.none
        )
    }

    func testResetHandshakeSpace() throws {
        let space = connection.context.onQueue {
            var packet = SentPacketRecord()
            packet.identifier = .init(space: .handshake, number: 1)
            packet.isInFlightEligible = true
            packet.isAckEliciting = true
            packet.totalLength = 500 + 500
            packet.sentPath = connection.currentPathID ?? .none
            let space = packet.identifier.space

            sentPacket(packet, connection: connection)
            return space
        }

        XCTAssertEqual(
            connection.recovery.getLargestSentPN(
                packetNumberSpace: space
            ),
            1
        )

        connection.recovery.withImmutableInnerState(packetNumberSpace: space) {
            innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 1)
        }

        XCTAssertEqual(
            connection.recovery.getLargestAckedPN(
                packetNumberSpace: space
            ),
            PacketNumber.none
        )

        connection.recovery.resetPNSpace(packetNumberSpace: space, connection: connection)

        XCTAssertEqual(
            connection.recovery.getLargestSentPN(
                packetNumberSpace: space
            ),
            .none
        )
        connection.recovery.withImmutableInnerState(packetNumberSpace: space) {
            innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 0)
        }
        XCTAssertEqual(
            connection.recovery.getLargestAckedPN(
                packetNumberSpace: space
            ),
            PacketNumber.none
        )
    }

    func testResetApplicationDataSpace() throws {
        let space = connection.context.onQueue {
            var packet = SentPacketRecord()
            packet.identifier = .init(space: .applicationData, number: 4)
            packet.isInFlightEligible = true
            packet.isAckEliciting = true
            packet.totalLength = 500 + 500
            packet.sentPath = connection.currentPathID ?? .none
            let space = packet.identifier.space

            sentPacket(packet, connection: connection)
            return space
        }

        XCTAssertEqual(
            connection.recovery.getLargestSentPN(
                packetNumberSpace: space
            ),
            4
        )

        connection.recovery.withImmutableInnerState(packetNumberSpace: space) {
            innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 1)
        }

        XCTAssertEqual(
            connection.recovery.getLargestAckedPN(
                packetNumberSpace: space
            ),
            PacketNumber.none
        )

        connection.recovery.resetPNSpace(packetNumberSpace: space, connection: connection)

        XCTAssertEqual(
            connection.recovery.getLargestSentPN(
                packetNumberSpace: space
            ),
            .none
        )
        connection.recovery.withImmutableInnerState(packetNumberSpace: space) {
            innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 0)
        }
        XCTAssertEqual(
            connection.recovery.getLargestAckedPN(
                packetNumberSpace: space
            ),
            PacketNumber.none
        )
    }

    func testResetApplicationSpaceNonAckEliciting() throws {
        let space = connection.context.onQueue {
            var packet = SentPacketRecord()
            packet.identifier = .init(space: .applicationData, number: 10)
            packet.isInFlightEligible = true
            packet.isAckEliciting = false
            packet.totalLength = 500 + 516
            let sentPath = connection.currentPathID ?? .none
            packet.sentPath = sentPath
            let space = packet.identifier.space

            sentPacket(packet, connection: connection)
            return space
        }

        XCTAssertEqual(
            connection.recovery.getLargestSentPN(
                packetNumberSpace: space
            ),
            10
        )
        XCTAssertEqual(connection.testPath(pathID) { $0.congestionControlBytesInFlight }, 1016)
        connection.recovery.withImmutableInnerState(packetNumberSpace: space) {
            innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 0)
        }
        XCTAssertEqual(
            connection.recovery.getLargestAckedPN(
                packetNumberSpace: space
            ),
            PacketNumber.none
        )

        connection.recovery.resetPNSpace(packetNumberSpace: space, connection: connection)

        XCTAssertEqual(
            connection.recovery.getLargestSentPN(
                packetNumberSpace: space
            ),
            PacketNumber.none
        )
        XCTAssertEqual(
            connection.recovery.getLargestAckedPN(
                packetNumberSpace: space
            ),
            PacketNumber.none
        )

        connection.recovery.withImmutableInnerState(packetNumberSpace: space) {
            innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 0)
        }
    }

    func testPacketAcked() {
        let space = connection.context.onQueue {
            var packet = SentPacketRecord()
            packet.identifier = .init(space: .applicationData, number: 3)
            packet.isInFlightEligible = true
            packet.isAckEliciting = true
            packet.totalLength = 500 + 540
            let sentPath = connection.currentPathID ?? .none
            packet.sentPath = sentPath
            let space = packet.identifier.space
            sentPacket(packet, connection: connection)
            return space
        }
        XCTAssertEqual(
            connection.recovery.getLargestSentPN(
                packetNumberSpace: space
            ),
            3
        )
        XCTAssertEqual(connection.testPath(pathID) { $0.congestionControlBytesInFlight }, 1040)
        connection.recovery.withImmutableInnerState(packetNumberSpace: space) {
            innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 1)
        }
        XCTAssertEqual(
            connection.recovery.getLargestAckedPN(
                packetNumberSpace: space
            ),
            PacketNumber.none
        )

        // Validate that the congestion window starts at the default
        XCTAssertEqual(connection.testPath(pathID) { $0.congestionControlWindow }, 12000)

        connection.context.onQueue {
            let ackFrame = FrameAck(
                packetNumberSpace: .applicationData,
                largest: 3,
                delay: 0,
                ranges: [FrameAckRange(gap: 0, range: 3)]
            )
            connection.recovery.receivedAck(
                ack: ackFrame,
                ackedPath: connection.currentPathID!,
                connection: connection,
                in: &connection.context.eventContext
            )
        }

        // Validate that the congestion window has grown after the packet is acked
        XCTAssertGreaterThan(connection.testPath(pathID) { $0.congestionControlWindow }, 12000)

        XCTAssertEqual(
            connection.recovery.getLargestSentPN(
                packetNumberSpace: space
            ),
            3
        )
        XCTAssertEqual(connection.testPath(pathID) { $0.congestionControlBytesInFlight }, 0)
        connection.recovery.withImmutableInnerState(packetNumberSpace: space) {
            innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 0)
        }
        XCTAssertEqual(connection.recovery.getLargestAckedPN(packetNumberSpace: space), 3)
    }

    // MARK: - Loss detection and spurious losses

    /// The flow that the STREAM ranges recorded by `sendPackets` claim to belong to. No such flow
    /// is registered; the tests only read which ranges are queued for retransmission.
    private let unregisteredStreamFlowID = MultiplexedFlowIdentifier(testValue: 0x5EED)

    /// Records ack-eliciting packets in `space`, each `length` bytes, sent on `path` at `time`.
    /// With `streamLengths`, packet `i` carries the next `streamLengths[i]` bytes of stream 0,
    /// starting at offset 0.
    private func sendPackets(
        _ numbers: ClosedRange<Int64>,
        on pathID: MultiplexingPathIdentifier,
        length: Int = 1000,
        space: PacketNumberSpace = .applicationData,
        streamLengths: [UInt64] = [],
        at time: NetworkClock.Instant
    ) {
        // The context asserts that its event context is acquired on its queue, so hop there to
        // record the packets.
        connection.context.onQueue {
            connection.pinnedClock = .init(continuous: time, absolute: time)
            var streamOffset: UInt64 = 0
            for (index, number) in numbers.enumerated() {
                var packet = SentPacketRecord()
                packet.identifier = .init(space: space, number: PacketNumber(number))
                packet.isInFlightEligible = true
                packet.isAckEliciting = true
                packet.totalLength = length
                packet.sentPath = pathID
                if index < streamLengths.count {
                    packet.transmittedItems.sentStreams.append(
                        TransmittedItems.SentStream(
                            flowID: unregisteredStreamFlowID,
                            streamID: QUICStreamID(0),
                            offset: streamOffset,
                            length: streamLengths[index],
                            isFinal: false
                        )
                    )
                    packet.transmittedItems.stream = true
                    streamOffset += streamLengths[index]
                }
                sentPacket(packet, connection: connection)
            }
        }
    }

    /// Delivers, on `path` at `time`, an application data ACK frame with no ACK delay that
    /// acknowledges `ranges`, which must be given from the highest packet numbers down.
    private func receiveAck(
        _ ranges: ClosedRange<Int64>...,
        on pathID: MultiplexingPathIdentifier,
        at time: NetworkClock.Instant
    ) {
        var frameRanges = [FrameAckRange(gap: 0, range: PacketNumber(ranges[0].upperBound - ranges[0].lowerBound))]
        for index in ranges.indices.dropFirst() {
            // RFC 9000 Section 19.3.1: the gap counts the unacknowledged packets below the
            // previous range, less one.
            frameRanges.append(
                FrameAckRange(
                    gap: PacketNumber(ranges[index - 1].lowerBound - ranges[index].upperBound - 2),
                    range: PacketNumber(ranges[index].upperBound - ranges[index].lowerBound)
                )
            )
        }
        // As in `sendPackets`, the ACK is delivered on the context's queue.
        connection.context.onQueue {
            connection.pinnedClock = .init(continuous: time, absolute: time)
            connection.recovery.receivedAck(
                ack: FrameAck(
                    packetNumberSpace: .applicationData,
                    largest: PacketNumber(ranges[0].upperBound),
                    delay: 0,
                    ranges: frameRanges
                ),
                ackedPath: pathID,
                connection: connection,
                in: &connection.context.eventContext
            )
        }
    }

    private func slowStartThreshold(of pathID: MultiplexingPathIdentifier) -> UInt64 {
        var snapshot = DataTransferSnapshot()
        connection.testPath(pathID) { $0.congestionControlFilloutDataTransferSnapshot(snapshot: &snapshot) }
        return snapshot.transportSlowStartThreshold
    }

    /// Returns the lost time and congestion window flag of an outstanding packet, or `nil` if it
    /// is no longer outstanding.
    private func outstandingEntry(_ number: Int64) -> (lostTime: NetworkClock.Instant, reducedCongestionWindow: Bool)? {
        connection.recovery.withImmutableInnerState(packetNumberSpace: .applicationData) { innerState in
            var result: (lostTime: NetworkClock.Instant, reducedCongestionWindow: Bool)?
            innerState.findSentPacketEntry(packetNumber: PacketNumber(number)) { entry in
                result = (entry.lostTime, entry.reducedCongestionWindow)
            }
            return result
        }
    }

    private var lostPacketCount: Int {
        connection.recovery.withImmutableInnerState(packetNumberSpace: .applicationData) { $0.lostPacketCount }
    }

    // RFC 9002 Section 7.3.2: a loss of a packet sent after recovery started is a new congestion
    // event. Congestion control must be given the sent time of the packets lost in this round,
    // not of an earlier one; on a fresh connection that earlier time is zero and looks like it
    // predates every recovery period.
    func testFirstLossReducesCongestionWindow() {
        let start = NetworkClock.Instant.testBase
        defer { connection.pinnedClock = nil }
        let initialWindow = connection.testPath(pathID) { $0.congestionControlWindow }

        // Packet 0 is overtaken by three later packets, so it is lost by the packet threshold.
        sendPackets(0...4, on: pathID, at: start)
        receiveAck(1...4, on: pathID, at: start + .milliseconds(10))

        XCTAssertNotEqual(outstandingEntry(0)?.lostTime ?? .zero, .zero, "Packet 0 should have been declared lost")
        XCTAssertLessThan(connection.testPath(pathID) { $0.congestionControlWindow }, initialWindow)
        XCTAssertEqual(slowStartThreshold(of: pathID), connection.testPath(pathID) { $0.congestionControlWindow })
        XCTAssertEqual(
            outstandingEntry(0)?.reducedCongestionWindow,
            true,
            "The lost packet must record that it reduced the window, so a spurious loss can undo it"
        )
    }

    // A lost packet stays outstanding for up to an RTT, so a late ACK for it is recognized as a
    // spurious loss: the congestion window reduction is undone and the reordering threshold grows.
    func testLateAckForLostPacketUndoesCongestionWindowReduction() {
        let start = NetworkClock.Instant.testBase
        defer { connection.pinnedClock = nil }
        let initialWindow = connection.testPath(pathID) { $0.congestionControlWindow }

        sendPackets(0...4, on: pathID, at: start)
        receiveAck(1...4, on: pathID, at: start + .milliseconds(10))
        XCTAssertLessThan(connection.testPath(pathID) { $0.congestionControlWindow }, initialWindow)

        // The lost packet is kept, but no longer counts as awaiting acknowledgment.
        XCTAssertNotEqual(outstandingEntry(0)?.lostTime ?? .zero, .zero)
        XCTAssertEqual(lostPacketCount, 1)
        XCTAssertFalse(connection.recovery.hasOutstandingPackets)
        XCTAssertEqual(connection.recovery.totalAckElicitingPacketsInFlight, 0)
        XCTAssertEqual(connection.testPath(pathID) { $0.congestionControlBytesInFlight }, 0)

        // Packet 0 was only reordered: its ACK arrives within an RTT of the loss.
        receiveAck(0...4, on: pathID, at: start + .milliseconds(15))

        XCTAssertEqual(connection.testPath(pathID) { $0.congestionControlWindow }, initialWindow)
        XCTAssertEqual(slowStartThreshold(of: pathID), UInt64.max)
        XCTAssertNil(outstandingEntry(0))
        XCTAssertEqual(lostPacketCount, 0)
        // Packet 0 was overtaken by four packets, so a threshold of five would have tolerated it.
        connection.recovery.withImmutableInnerState(packetNumberSpace: .applicationData) { innerState in
            XCTAssertEqual(innerState.packetThreshold, 5)
        }
    }

    // A lost packet is no longer kept once an RTT has passed since its loss: an ACK for it is no
    // longer expected.
    func testLostPacketIsDroppedOneRTTAfterItsLoss() {
        let start = NetworkClock.Instant.testBase
        defer { connection.pinnedClock = nil }
        let initialWindow = connection.testPath(pathID) { $0.congestionControlWindow }

        sendPackets(0...4, on: pathID, at: start)
        receiveAck(1...4, on: pathID, at: start + .milliseconds(10))
        XCTAssertEqual(lostPacketCount, 1)

        // Less than an RTT after the loss, the lost packet is still kept.
        sendPackets(5...5, on: pathID, at: start + .milliseconds(10))
        receiveAck(1...5, on: pathID, at: start + .milliseconds(15))
        XCTAssertNotNil(outstandingEntry(0))
        XCTAssertEqual(lostPacketCount, 1)

        // More than an RTT after the loss, it is dropped.
        sendPackets(6...6, on: pathID, at: start + .milliseconds(15))
        receiveAck(1...6, on: pathID, at: start + .milliseconds(40))
        XCTAssertNil(outstandingEntry(0))
        XCTAssertEqual(lostPacketCount, 0)
        XCTAssertFalse(connection.recovery.hasOutstandingPackets)

        // An ACK for it now is no longer treated as a spurious loss: the window stays reduced.
        let windowBeforeLateAck = connection.testPath(pathID) { $0.congestionControlWindow }
        XCTAssertLessThan(windowBeforeLateAck, initialWindow)
        receiveAck(0...6, on: pathID, at: start + .milliseconds(45))
        XCTAssertEqual(connection.testPath(pathID) { $0.congestionControlWindow }, windowBeforeLateAck)
    }

    /// A packet declared lost on one path and then acknowledged on another must undo the
    /// congestion window reduction on the path it was sent on, not the path the ACK came in on.
    func testSpuriousLossUndoesCongestionWindowOnSentPath() {
        let start = NetworkClock.Instant.testBase
        defer { connection.pinnedClock = nil }

        // A second path that the spuriously lost packet goes out on. `path` (from setUp)
        // receives every ACK.
        let sentPathID = connection.makeTestPath { $0.set(interface: nil, priority: 1, isInitial: true) }
        defer {
            connection.context.onQueue {
                if let removed = connection.removePath(sentPathID) { removed.destroyFromExternalTest() }
            }
        }
        XCTAssertNotEqual(sentPathID, pathID)
        let ackPathInitialWindow = connection.testPath(pathID) { $0.congestionControlWindow }
        let sentPathInitialWindow = connection.testPath(sentPathID) { $0.congestionControlWindow }

        // A real loss on the ACK path puts it in recovery, so undoing the wrong path's
        // reduction would be visible.
        sendPackets(0...4, on: pathID, at: start)
        receiveAck(1...4, on: pathID, at: start + .milliseconds(10))
        XCTAssertLessThan(connection.testPath(pathID) { $0.congestionControlWindow }, ackPathInitialWindow)

        // Packet 5 goes out on the other path and is overtaken by three packets on the ACK path.
        sendPackets(5...5, on: sentPathID, at: start + .milliseconds(10))
        sendPackets(6...8, on: pathID, at: start + .milliseconds(10))
        receiveAck(6...8, on: pathID, at: start + .milliseconds(20))
        XCTAssertLessThan(connection.testPath(sentPathID) { $0.congestionControlWindow }, sentPathInitialWindow)
        XCTAssertEqual(outstandingEntry(5)?.reducedCongestionWindow, true)
        let ackPathWindow = connection.testPath(pathID) { $0.congestionControlWindow }
        let ackPathSlowStartThreshold = slowStartThreshold(of: pathID)

        // Packet 5 was only reordered; its ACK comes in on the ACK path.
        receiveAck(5...8, on: pathID, at: start + .milliseconds(25))

        // The reduction is undone on the path that sent the packet...
        XCTAssertEqual(connection.testPath(sentPathID) { $0.congestionControlWindow }, sentPathInitialWindow)
        XCTAssertEqual(slowStartThreshold(of: sentPathID), UInt64.max)
        // ...and the ACK path, whose own loss was real, stays in recovery.
        XCTAssertEqual(connection.testPath(pathID) { $0.congestionControlWindow }, ackPathWindow)
        XCTAssertEqual(slowStartThreshold(of: pathID), ackPathSlowStartThreshold)
        XCTAssertNil(outstandingEntry(5))
    }

    /// The packets lost by one ACK can span paths, so the lost bytes are reported to the path
    /// each packet was sent on, in packet-number runs. Both paths' bytes in flight must come
    /// down, and each path's window reduction must be attributed to the last packet of its run
    /// so a late ACK for it can undo that path's reduction.
    func testLostBytesAreReportedPerSentPath() {
        let start = NetworkClock.Instant.testBase
        defer { connection.pinnedClock = nil }

        let secondPathID = connection.makeTestPath { $0.set(interface: nil, priority: 1, isInitial: true) }
        defer {
            connection.context.onQueue {
                if let removed = connection.removePath(secondPathID) { removed.destroyFromExternalTest() }
            }
        }
        XCTAssertNotEqual(secondPathID, pathID)
        let initialWindow = connection.testPath(pathID) { $0.congestionControlWindow }
        let secondPathInitialWindow = connection.testPath(secondPathID) { $0.congestionControlWindow }

        // Packets 0-1 on the ACK path, 2-3 on the second path, 4-7 on the ACK path again: one
        // ACK for 4-7 declares 0-3 lost as a single batch spanning both paths.
        sendPackets(0...1, on: pathID, at: start)
        sendPackets(2...3, on: secondPathID, at: start)
        sendPackets(4...7, on: pathID, at: start)
        receiveAck(4...7, on: pathID, at: start + .milliseconds(10))
        XCTAssertEqual(lostPacketCount, 4)

        // Each path's own bytes came down.
        XCTAssertEqual(connection.testPath(pathID) { $0.congestionControlBytesInFlight }, 0)
        XCTAssertEqual(connection.testPath(secondPathID) { $0.congestionControlBytesInFlight }, 0)
        // The loss on each path reduced that path's window.
        XCTAssertLessThan(connection.testPath(pathID) { $0.congestionControlWindow }, initialWindow)
        XCTAssertLessThan(connection.testPath(secondPathID) { $0.congestionControlWindow }, secondPathInitialWindow)
        // The reduction of each path is attributed to the last packet of its run.
        XCTAssertEqual(outstandingEntry(0)?.reducedCongestionWindow, false)
        XCTAssertEqual(outstandingEntry(1)?.reducedCongestionWindow, true)
        XCTAssertEqual(outstandingEntry(2)?.reducedCongestionWindow, false)
        XCTAssertEqual(outstandingEntry(3)?.reducedCongestionWindow, true)
    }

    /// A lost packet is kept for the RTT of the path it was sent on, not the RTT of the path the
    /// ACK arrives on. Here the ACK path's RTT is short and the sent path's RTT is the long
    /// initial estimate: the lost packet must survive an ACK arriving long after the ACK path's
    /// RTT has passed, so the late ACK for it still undoes its sent path's window reduction.
    func testLostPacketIsKeptForTheSentPathsRTT() {
        let start = NetworkClock.Instant.testBase
        defer { connection.pinnedClock = nil }

        let sentPathID = connection.makeTestPath { $0.set(interface: nil, priority: 1, isInitial: true) }
        defer {
            connection.context.onQueue {
                if let removed = connection.removePath(sentPathID) { removed.destroyFromExternalTest() }
            }
        }
        XCTAssertNotEqual(sentPathID, pathID)
        let sentPathInitialWindow = connection.testPath(sentPathID) { $0.congestionControlWindow }

        // Packet 0 goes out on the sent path and is overtaken by packets on the ACK path.
        sendPackets(0...0, on: sentPathID, at: start)
        sendPackets(1...4, on: pathID, at: start)
        receiveAck(1...4, on: pathID, at: start + .milliseconds(10))
        XCTAssertNotEqual(outstandingEntry(0)?.lostTime ?? .zero, .zero)
        XCTAssertLessThan(connection.testPath(sentPathID) { $0.congestionControlWindow }, sentPathInitialWindow)
        XCTAssertEqual(outstandingEntry(0)?.reducedCongestionWindow, true)

        // An ACK on the ACK path 95 ms after the loss. The ACK path's RTT is ~10 ms, so the
        // lost packet would be dropped if the ACK path's RTT decided retention; the sent path's
        // RTT (the 333 ms initial estimate, never sampled) keeps it.
        sendPackets(9...9, on: pathID, at: start + .milliseconds(100))
        receiveAck(9...9, on: pathID, at: start + .milliseconds(105))
        XCTAssertNotNil(outstandingEntry(0), "The lost packet must be kept for its sent path's RTT")
        XCTAssertEqual(lostPacketCount, 1)

        // The late ACK for the lost packet is recognized as a spurious loss and undoes the
        // reduction on its sent path.
        receiveAck(0...9, on: pathID, at: start + .milliseconds(150))
        XCTAssertEqual(connection.testPath(sentPathID) { $0.congestionControlWindow }, sentPathInitialWindow)
        XCTAssertEqual(slowStartThreshold(of: sentPathID), UInt64.max)
        XCTAssertNil(outstandingEntry(0))
        XCTAssertEqual(lostPacketCount, 0)
        XCTAssertEqual(connection.stats[.txSpuriousLostPackets], 1)
    }

    /// A lost packet whose sent path is gone can no longer be matched to an RTT, so the next
    /// ACK drops it instead of keeping it for that path's RTT.
    func testLostPacketIsDroppedWhenItsSentPathIsRemoved() {
        let start = NetworkClock.Instant.testBase
        defer { connection.pinnedClock = nil }

        let sentPathID = connection.makeTestPath { $0.set(interface: nil, priority: 1, isInitial: true) }
        defer {
            connection.context.onQueue {
                if let removed = connection.removePath(sentPathID) { removed.destroyFromExternalTest() }
            }
        }
        XCTAssertNotEqual(sentPathID, pathID)

        // Packet 0 is declared lost on the sent path and would normally be kept for that
        // path's RTT.
        sendPackets(0...0, on: sentPathID, at: start)
        sendPackets(1...4, on: pathID, at: start)
        receiveAck(1...4, on: pathID, at: start + .milliseconds(10))
        XCTAssertEqual(lostPacketCount, 1)

        // The sent path goes away.
        connection.context.onQueue {
            if let removed = connection.removePath(sentPathID) { removed.destroyFromExternalTest() }
        }

        // The next ACK drops the lost packet: nothing retains it for a path that is gone.
        sendPackets(9...9, on: pathID, at: start + .milliseconds(15))
        receiveAck(9...9, on: pathID, at: start + .milliseconds(16))
        XCTAssertNil(outstandingEntry(0))
        XCTAssertEqual(lostPacketCount, 0)
    }

    /// RFC 9000 section 14.4: the loss of a PMTUD probe is not a reliable signal of congestion,
    /// so a lost probe must not trigger a congestion control reaction. As in the C
    /// implementation, probes are skipped when the largest lost sent time is updated, so the
    /// stale time (zero on a fresh connection) predates every recovery period and hides the
    /// congestion event. The probe's bytes still count as lost.
    func testLostPMTUDProbeDoesNotReduceCongestionWindow() {
        let start = NetworkClock.Instant.testBase
        defer { connection.pinnedClock = nil }
        let initialWindow = connection.testPath(pathID) { $0.congestionControlWindow }

        // Packet 0 is a PMTUD probe.
        connection.pinnedClock = .init(continuous: start, absolute: start)
        connection.context.onQueue {
            var probe = SentPacketRecord()
            probe.identifier = .init(space: .applicationData, number: 0)
            probe.isInFlightEligible = true
            probe.isAckEliciting = true
            probe.totalLength = 1000
            probe.sentPath = pathID
            probe.transmittedItems.pmtudProbeMSS = 1200
            sentPacket(probe, connection: connection)
        }

        // The probe is overtaken by regular packets and declared lost by the packet threshold.
        sendPackets(1...4, on: pathID, at: start)
        receiveAck(1...4, on: pathID, at: start + .milliseconds(10))
        XCTAssertNotEqual(outstandingEntry(0)?.lostTime ?? .zero, .zero, "The probe should have been declared lost")
        XCTAssertEqual(lostPacketCount, 1)

        // Its loss is not a congestion event: the window is unchanged.
        XCTAssertEqual(connection.testPath(pathID) { $0.congestionControlWindow }, initialWindow)
        XCTAssertEqual(slowStartThreshold(of: pathID), UInt64.max)
        XCTAssertEqual(outstandingEntry(0)?.reducedCongestionWindow, false)
        // Its bytes still count as lost.
        XCTAssertEqual(connection.testPath(pathID) { $0.congestionControlBytesInFlight }, 0)
    }

    func testPacketAckedNonAckEliciting() throws {
        func makeAckFrame() -> FrameAck {
            FrameAck(
                packetNumberSpace: .applicationData,
                largest: 3,
                delay: 0,
                ranges: [FrameAckRange(gap: 0, range: 3)]
            )
        }
        let space = connection.context.onQueue {
            var packet = SentPacketRecord()
            packet.identifier = .init(space: .applicationData, number: 3)
            packet.isInFlightEligible = true
            packet.isAckEliciting = false
            packet.totalLength = 500 + 524
            packet.sentPath = connection.currentPathID ?? .none
            packet.transmittedItems = TransmittedItems()
            packet.transmittedItems.ackFrame = .init(makeAckFrame())
            let space = packet.identifier.space
            sentPacket(packet, connection: connection)
            return space
        }

        XCTAssertEqual(
            connection.recovery.getLargestSentPN(packetNumberSpace: space),
            PacketNumber(3)
        )
        XCTAssertEqual(
            connection.recovery.getLargestAckedPN(packetNumberSpace: space),
            PacketNumber.none
        )
        connection.recovery.withMutableInnerState(packetNumberSpace: space) {
            innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 0)
        }

        connection.context.onQueue {
            connection.recovery.receivedAck(
                ack: makeAckFrame(),
                ackedPath: connection.currentPathID!,
                connection: connection,
                in: &connection.context.eventContext
            )
        }

        XCTAssertEqual(
            connection.recovery.getLargestSentPN(packetNumberSpace: space),
            PacketNumber(3)
        )
        XCTAssertEqual(
            connection.recovery.getLargestAckedPN(packetNumberSpace: space),
            PacketNumber(3)
        )
        connection.recovery.withMutableInnerState(packetNumberSpace: space) {
            innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 0)
        }

    }

    /// Sends one packet and acknowledges it with the given ACK Delay field, at pinned clock
    /// times relative to `start`.
    private func sendAndAck(
        _ number: Int64,
        start: NetworkClock.Instant,
        sentAt: NetworkDuration,
        ackedAt: NetworkDuration,
        delay: UInt64
    ) {
        connection.pinnedClock = .init(continuous: start + sentAt, absolute: start + sentAt)
        recordSparsePackets([number])
        connection.pinnedClock = .init(continuous: start + ackedAt, absolute: start + ackedAt)
        connection.recovery.receivedAck(
            ack: FrameAck(
                packetNumberSpace: .applicationData,
                largest: PacketNumber(number),
                delay: delay,
                ranges: [FrameAckRange(gap: 0, range: 0)]
            ),
            ackedPath: connection.currentPathID!,
            connection: connection,
            in: &connection.context.eventContext
        )
    }

    // RFC 9000 Section 19.3: the ACK Delay field is decoded by multiplying it by 2 to the
    // power of the ack_delay_exponent the peer advertised.
    func testAckDelayIsScaledByRemoteDelayExponent() {
        let start = connection.now
        defer { connection.pinnedClock = nil }
        connection.testPath(pathID) { $0.rtt.remoteMaxAckDelay = .milliseconds(25) }
        connection.ack.remoteDelayExponent = 5

        // The first sample only seeds the estimator, so it leaves the minimum RTT at 10 ms.
        connection.context.onQueue {
            sendAndAck(1, start: start, sentAt: .zero, ackedAt: .milliseconds(10), delay: 0)
        }
        // 625 on the wire is 625 << 5 = 20,000 microseconds.
        connection.context.onQueue {
            sendAndAck(2, start: start, sentAt: .milliseconds(10), ackedAt: .milliseconds(110), delay: 625)
        }

        XCTAssertEqual(connection.testPath(pathID) { $0.rtt.latestRTT }, .milliseconds(100))
        XCTAssertEqual(connection.testPath(pathID) { $0.rtt.adjustedRTT }, .milliseconds(80))
    }

    // RFC 9002 Section 5.3: the acknowledgment delay is limited to the peer's max_ack_delay,
    // and that comparison takes the decoded delay.
    func testDecodedAckDelayAboveRemoteMaxAckDelayIsLimited() {
        let start = connection.now
        defer { connection.pinnedClock = nil }
        connection.testPath(pathID) { $0.rtt.remoteMaxAckDelay = .milliseconds(25) }
        connection.ack.remoteDelayExponent = 5

        connection.context.onQueue {
            sendAndAck(1, start: start, sentAt: .zero, ackedAt: .milliseconds(10), delay: 0)
        }
        // 1,000 on the wire is 1,000 << 5 = 32,000 microseconds, above the 25 ms maximum. The
        // undecoded 1,000 microseconds would be below it.
        connection.context.onQueue {
            sendAndAck(2, start: start, sentAt: .milliseconds(10), ackedAt: .milliseconds(110), delay: 1000)
        }

        XCTAssertEqual(connection.testPath(pathID) { $0.rtt.latestRTT }, .milliseconds(100))
        XCTAssertEqual(connection.testPath(pathID) { $0.rtt.adjustedRTT }, .milliseconds(75))
    }

    // After a migration the old path is torn down while packets sent on it can still be in flight.
    // The ACK for such a packet must still take it out of the in-flight count, or the PTO timer is
    // armed for it forever, and must still mark what it carried as acknowledged.
    func testPacketAckedAfterSentPathTornDown() {
        let start = NetworkClock.Instant.testBase
        defer { connection.pinnedClock = nil }

        let oldPathID = connection.makeTestPath { $0.set(interface: nil, priority: 1, isInitial: true) }
        connection.unackedKeepaliveCount = 1
        connection.context.onQueue {
            connection.pinnedClock = .init(continuous: start, absolute: start)
            for number: Int64 in 0...1 {
                var packet = SentPacketRecord()
                packet.identifier = .init(space: .applicationData, number: PacketNumber(number))
                packet.isInFlightEligible = true
                packet.isAckEliciting = true
                packet.totalLength = 1200
                packet.sentPath = oldPathID
                packet.transmittedItems.isKeepalive = number == 0
                sentPacket(packet, connection: connection)
            }
        }
        XCTAssertEqual(connection.recovery.totalAckElicitingPacketsInFlight, 2)

        // `tearDownMigratedPath` removes the old path as soon as the connection has migrated away.
        connection.context.onQueue {
            if let removed = connection.removePath(oldPathID) { removed.destroyFromExternalTest() }
        }

        connection.context.onQueue {
            let ackTime = start + .milliseconds(10)
            connection.pinnedClock = .init(continuous: ackTime, absolute: ackTime)
            connection.recovery.receivedAck(
                ack: FrameAck(
                    packetNumberSpace: .applicationData,
                    largest: 1,
                    delay: 0,
                    ranges: [FrameAckRange(gap: 0, range: 1)]
                ),
                ackedPath: connection.currentPathID!,
                connection: connection,
                in: &connection.context.eventContext
            )
        }

        XCTAssertFalse(connection.recovery.hasOutstandingPackets)
        XCTAssertEqual(connection.recovery.totalAckElicitingPacketsInFlight, 0)
        XCTAssertEqual(connection.unackedKeepaliveCount, 0)
    }

    func testResetPNSpaceAndDiscard() {
        let space = connection.context.onQueue {
            var packet = SentPacketRecord()
            packet.identifier = .init(space: .applicationData, number: 3)
            packet.isInFlightEligible = true
            packet.isAckEliciting = true
            packet.totalLength = 540 + 500
            packet.sentPath = connection.currentPathID ?? .none
            let space = packet.identifier.space
            sentPacket(packet, connection: connection)
            return space
        }
        XCTAssertEqual(
            connection.recovery.getLargestSentPN(packetNumberSpace: space),
            PacketNumber(3)
        )
        XCTAssertEqual(
            connection.recovery.getLargestAckedPN(packetNumberSpace: space),
            PacketNumber.none
        )
        connection.recovery.withMutableInnerState(packetNumberSpace: space) {
            innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 1)
        }

        connection.recovery.withMutableInnerState(packetNumberSpace: space) {
            innerState in
            innerState.ackElicitingPacketsInFlight -= 1
        }

        connection.recovery.withMutableInnerState(packetNumberSpace: space) {
            innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 0)
        }
        let expectation = XCTestExpectation()
        self.connection.context.async {
            self.connection.fromExternal { eventContext in
                self.connection.recovery.resetAll(in: &eventContext)
            }
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)

        XCTAssertEqual(
            connection.recovery.getLargestSentPN(packetNumberSpace: space),
            PacketNumber.none
        )
        XCTAssertEqual(
            connection.recovery.getLargestAckedPN(packetNumberSpace: space),
            PacketNumber.none
        )
        connection.recovery.withMutableInnerState(packetNumberSpace: space) {
            innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 0)
        }

    }

    func testWithImmutableInnerState() {
        // This test validates the assumption that the closure will ALWAYS be invoked. If that assumption
        // changes and the closure MAY NOT be run under certain conditions, the above tests will need checks to
        // ensure the test asserts are run in order to assure correct operation.

        for space in PacketNumberSpace.allCases {
            var wasCalled = false
            connection.recovery.withImmutableInnerState(packetNumberSpace: space) { _ in
                wasCalled = true
            }
            XCTAssertTrue(wasCalled)
        }
    }

    func testWithMutableInnerState() {
        // This test validates the assumption that the closure will ALWAYS be invoked. If that assumption
        // changes and the closure MAY NOT be run under certain conditions, the above tests will need checks to
        // ensure the test asserts are run in order to assure correct operation.

        for space in PacketNumberSpace.allCases {
            var wasCalled = false
            connection.recovery.withMutableInnerState(packetNumberSpace: space) { _ in
                wasCalled = true
            }
            XCTAssertTrue(wasCalled)
        }
    }

    func testApplyToAllInnerStatesImmutable() {
        // This test validates the assumption that the closure will ALWAYS be invoked. If that assumption
        // changes and the closure MAY NOT be run under certain conditions, the above tests will need checks to
        // ensure the test asserts are run in order to assure correct operation.

        for space in PacketNumberSpace.allCases {
            var wasCalled = false
            connection.recovery.applyToAllInnerStatesImmutable { innerState, packetNumberSpace in
                if packetNumberSpace == space {
                    wasCalled = true
                }
            }
            XCTAssertTrue(wasCalled)
        }
    }

    func testApplyToAllInnerStatesMutable() {
        // This test validates the assumption that the closure will ALWAYS be invoked. If that assumption
        // changes and the closure MAY NOT be run under certain conditions, the above tests will need checks to
        // ensure the test asserts are run in order to assure correct operation.

        for space in PacketNumberSpace.allCases {
            var wasCalled = false
            connection.recovery.applyToAllInnerStatesMutable { innerState, packetNumberSpace in
                if packetNumberSpace == space {
                    wasCalled = true
                }
            }
            XCTAssertTrue(wasCalled)
        }
    }

    func testPTO() {
        var timeNow = connection.context.onQueue {
            var packet = SentPacketRecord()
            packet.identifier = .init(space: .initial, number: 0)
            packet.isInFlightEligible = true
            packet.isAckEliciting = true
            packet.totalLength = 20 + 96
            // Pretend there was an ACK eliciting frame inside the packet.
            packet.transmittedItems.ping = true
            let sentPath = connection.currentPathID ?? .none
            packet.sentPath = sentPath
            let timeNow = NetworkClock.Instant.systemNow
            sentPacket(packet, connection: connection)
            return timeNow
        }
        XCTAssertEqual(
            connection.recovery.getLargestSentPN(packetNumberSpace: .initial),
            0
        )
        connection.recovery.withImmutableInnerState(packetNumberSpace: .initial) { innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 1)
        }
        connection.recovery.withImmutableInnerState(packetNumberSpace: .handshake) { innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 0)
        }
        connection.recovery.withImmutableInnerState(packetNumberSpace: .applicationData) {
            innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 0)
        }
        XCTAssertEqual(connection.testPath(pathID) { $0.recoveryState.PTOCount }, 0)
        // `PTOPeriod` is the backed-off period; `computedTimeout` is what remains of it once the
        // fired instant is taken into account, and this test advances its own clock by whole
        // seconds between fires, so only the former doubles.
        XCTAssertGreaterThan(connection.testPath(pathID) { $0.recoveryState.PTOPeriod }, .milliseconds(900))

        var expectation = XCTestExpectation()
        self.connection.context.async {
            timeNow = timeNow.advanced(by: .seconds(1))
            self.connection.fromExternal { eventContext in
                self.connection.recovery.timerFired(at: timeNow, in: &eventContext)
            }
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)

        connection.recovery.withImmutableInnerState(packetNumberSpace: .initial) { innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 2)
        }
        connection.recovery.withImmutableInnerState(packetNumberSpace: .handshake) { innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 0)
        }
        connection.recovery.withImmutableInnerState(packetNumberSpace: .applicationData) {
            innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 0)
        }
        XCTAssertEqual(connection.testPath(pathID) { $0.recoveryState.PTOCount }, 1)
        XCTAssertGreaterThan(connection.testPath(pathID) { $0.recoveryState.PTOPeriod }, .milliseconds(1900))

        expectation = XCTestExpectation()
        self.connection.context.async {
            timeNow = timeNow.advanced(by: .seconds(2))
            self.connection.fromExternal { eventContext in
                self.connection.recovery.timerFired(at: timeNow, in: &eventContext)
            }
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)

        connection.recovery.withImmutableInnerState(packetNumberSpace: .initial) { innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 4)
        }
        connection.recovery.withImmutableInnerState(packetNumberSpace: .handshake) { innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 0)
        }
        connection.recovery.withImmutableInnerState(packetNumberSpace: .applicationData) {
            innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 0)
        }
        XCTAssertEqual(connection.testPath(pathID) { $0.recoveryState.PTOCount }, 2)
        XCTAssertGreaterThan(connection.testPath(pathID) { $0.recoveryState.PTOPeriod }, .milliseconds(3900))

        expectation = XCTestExpectation()
        self.connection.context.async {
            timeNow = timeNow.advanced(by: .seconds(4))
            self.connection.fromExternal { eventContext in
                self.connection.recovery.timerFired(at: timeNow, in: &eventContext)
            }
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)

        connection.recovery.withImmutableInnerState(packetNumberSpace: .initial) { innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 6)
        }
        connection.recovery.withImmutableInnerState(packetNumberSpace: .handshake) { innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 0)
        }
        connection.recovery.withImmutableInnerState(packetNumberSpace: .applicationData) {
            innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 0)
        }
        XCTAssertEqual(connection.testPath(pathID) { $0.recoveryState.PTOCount }, 3)
        XCTAssertGreaterThan(connection.testPath(pathID) { $0.recoveryState.PTOPeriod }, .milliseconds(7900))
    }

    // MARK: - PTO through the connection timer

    /// The probe timeout count of the test path.
    private var ptoCount: Int {
        Int(connection.testPath(pathID) { $0.recoveryState.PTOCount })
    }

    /// Registers the connection's Recovery entry with its timer, as `setup` does, so that Recovery arms a
    /// wakeup. `RecoveryTests` builds the connection without `setup`, which leaves Recovery with no timer.
    private func registerRecoveryTimer() {
        connection.context.onQueue {
            connection.fromExternal { eventContext in
                connection.recovery.timerID = connection.timer.insert(
                    description: "Recovery",
                    timerNow: connection.now,
                    in: &eventContext
                ) { [connection] firedAt, timerState in
                    connection?.fireRecoveryTimer(at: firedAt, in: &timerState)
                }
            }
        }
    }

    /// Delivers an Initial space ACK frame with no ACK delay for packet `number` on the test path at `time`.
    private func receiveInitialAck(_ number: Int64, at time: NetworkClock.Instant) {
        connection.context.onQueue {
            connection.pinnedClock = .init(continuous: time, absolute: time)
            connection.recovery.receivedAck(
                ack: FrameAck(
                    packetNumberSpace: .initial,
                    largest: PacketNumber(number),
                    delay: 0,
                    ranges: [FrameAckRange(gap: 0, range: 0)]
                ),
                ackedPath: pathID,
                connection: connection,
                in: &connection.context.eventContext
            )
        }
    }

    /// Fires the connection's timer at `time`, as the scheduler does when its wakeup runs, so the
    /// Recovery entry only runs if its own deadline is due.
    private func fireConnectionTimer(at time: NetworkClock.Instant) {
        connection.context.onQueue {
            connection.pinnedClock = .init(continuous: time, absolute: time)
            connection.fromExternal { eventContext in
                connection.timer.timerFired(at: time, in: &eventContext)
            }
        }
    }

    // An ACK that carries a large round trip time sample moves the PTO later. The armed wakeup stays where
    // it is, and when it fires early it must not count as a probe timeout; it re-arms for the PTO as it
    // is by then, and that one does count.
    func testAckThatMovesPTOLaterDoesNotProbeWhenTheEarlierWakeupFires() {
        let start = NetworkClock.Instant.testBase
        defer { connection.pinnedClock = nil }
        registerRecoveryTimer()
        sendPackets(0...1, on: pathID, space: .initial, at: start)
        let armedWakeup = connection.timer.nextDeadline
        XCTAssertGreaterThan(armedWakeup, start)

        let ackTime = start + .seconds(2)
        receiveInitialAck(0, at: ackTime)
        let movedPTO = ackTime.advanced(by: connection.recovery.computedTimeout)
        XCTAssertGreaterThan(movedPTO, armedWakeup, "The ACK did not move the PTO later")
        XCTAssertEqual(connection.timer.nextDeadline, armedWakeup, "A later deadline must keep the armed wakeup")

        // The wakeup fires with no PTO due. Nothing is probed, and the timer re-arms for the moved PTO.
        fireConnectionTimer(at: armedWakeup)
        XCTAssertEqual(ptoCount, 0, "An early wakeup counted as a probe timeout")
        XCTAssertEqual(connection.timer.nextDeadline, movedPTO)

        fireConnectionTimer(at: movedPTO)
        XCTAssertEqual(ptoCount, 1)
    }

    // Sending a later ack-eliciting packet moves the PTO later, since the PTO runs from the last
    // send. As with an ACK, the armed wakeup stays and fires early without a probe.
    func testSendThatMovesPTOLaterDoesNotProbeWhenTheEarlierWakeupFires() {
        let start = NetworkClock.Instant.testBase
        defer { connection.pinnedClock = nil }
        registerRecoveryTimer()
        sendPackets(0...0, on: pathID, space: .initial, at: start)
        let armedWakeup = connection.timer.nextDeadline
        XCTAssertGreaterThan(armedWakeup, start)

        let sendTime = start + .milliseconds(300)
        sendPackets(1...1, on: pathID, space: .initial, at: sendTime)
        let movedPTO = sendTime.advanced(by: connection.recovery.computedTimeout)
        XCTAssertGreaterThan(movedPTO, armedWakeup, "The send did not move the PTO later")
        XCTAssertEqual(connection.timer.nextDeadline, armedWakeup, "A later deadline must keep the armed wakeup")

        fireConnectionTimer(at: armedWakeup)
        XCTAssertEqual(ptoCount, 0, "An early wakeup counted as a probe timeout")
        XCTAssertEqual(connection.timer.nextDeadline, movedPTO)

        fireConnectionTimer(at: movedPTO)
        XCTAssertEqual(ptoCount, 1)
    }

    // An ACK with a small round trip time sample moves the PTO earlier. The armed wakeup has to be
    // replaced, or the probe would be sent late.
    func testAckThatMovesPTOEarlierRearmsTheWakeup() {
        let start = NetworkClock.Instant.testBase
        defer { connection.pinnedClock = nil }
        registerRecoveryTimer()
        sendPackets(0...1, on: pathID, space: .initial, at: start)
        let armedWakeup = connection.timer.nextDeadline
        XCTAssertGreaterThan(armedWakeup, start)

        let ackTime = start + .milliseconds(10)
        receiveInitialAck(0, at: ackTime)
        let movedPTO = ackTime.advanced(by: connection.recovery.computedTimeout)
        XCTAssertLessThan(movedPTO, armedWakeup, "The ACK did not move the PTO earlier")
        XCTAssertEqual(connection.timer.nextDeadline, movedPTO, "An earlier deadline must replace the armed wakeup")

        fireConnectionTimer(at: movedPTO)
        XCTAssertEqual(ptoCount, 1)
    }

    // Once the connection has been in PTO recovery for the default limit, the next PTO sends no probe and
    // flags the connection to be closed.
    func testPTOLimitReached() {
        connection.context.onQueue {
            var packet = SentPacketRecord()
            packet.identifier = .init(space: .initial, number: 0)
            packet.isInFlightEligible = true
            packet.isAckEliciting = true
            packet.totalLength = 20 + 96
            packet.transmittedItems.ping = true
            packet.sentPath = connection.currentPathID ?? .none
            sentPacket(packet, connection: connection)
        }

        let start = NetworkClock.Instant.systemNow
        let expectation = XCTestExpectation()
        self.connection.context.async {
            self.connection.fromExternal { eventContext in
                // The first PTO starts the clock.
                self.connection.recovery.timerFired(at: start, in: &eventContext)
                XCTAssertEqual(self.connection.recovery.firstPTOTimestamp, start)
                XCTAssertEqual(self.connection.testPath(self.pathID) { $0.recoveryState.PTOCount }, 1)

                // Still inside the limit, so it probes as usual.
                self.connection.recovery.timerFired(at: start.advanced(by: .seconds(10)), in: &eventContext)
                XCTAssertFalse(self.connection.recovery.ptoLimitReached)
                XCTAssertEqual(self.connection.testPath(self.pathID) { $0.recoveryState.PTOCount }, 2)
                let inFlight = self.connection.recovery.totalAckElicitingPacketsInFlight

                // The default limit after the first PTO: stop probing and flag the connection to close.
                self.connection.recovery.timerFired(
                    at: start.advanced(by: Constants.defaultMaxPTODuration),
                    in: &eventContext
                )
                XCTAssertTrue(self.connection.recovery.ptoLimitReached)
                XCTAssertEqual(
                    self.connection.testPath(self.pathID) { $0.recoveryState.PTOCount },
                    2,
                    "PTO counted after the limit"
                )
                XCTAssertEqual(
                    self.connection.recovery.totalAckElicitingPacketsInFlight,
                    inFlight,
                    "Probe sent after the limit"
                )
            }
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // The limit is per connection, so a connection can be given a longer one than the default.
    func testPTOLimitIsConfigurable() {
        XCTAssertEqual(connection.maxPTODuration, Constants.defaultMaxPTODuration, "Unexpected default PTO limit")
        connection.maxPTODuration = .seconds(30)

        connection.context.onQueue {
            var packet = SentPacketRecord()
            packet.identifier = .init(space: .initial, number: 0)
            packet.isInFlightEligible = true
            packet.isAckEliciting = true
            packet.totalLength = 20 + 96
            packet.transmittedItems.ping = true
            packet.sentPath = connection.currentPathID ?? .none
            sentPacket(packet, connection: connection)
        }

        let start = NetworkClock.Instant.systemNow
        let expectation = XCTestExpectation()
        self.connection.context.async {
            self.connection.fromExternal { eventContext in
                self.connection.recovery.timerFired(at: start, in: &eventContext)
                XCTAssertEqual(self.connection.recovery.firstPTOTimestamp, start)

                // Past the default but inside the configured limit, so it still probes.
                self.connection.recovery.timerFired(at: start.advanced(by: .seconds(29)), in: &eventContext)
                XCTAssertFalse(self.connection.recovery.ptoLimitReached)
                XCTAssertEqual(self.connection.testPath(self.pathID) { $0.recoveryState.PTOCount }, 2)

                // The configured limit.
                self.connection.recovery.timerFired(at: start.advanced(by: .seconds(30)), in: &eventContext)
                XCTAssertTrue(self.connection.recovery.ptoLimitReached)
                XCTAssertEqual(
                    self.connection.testPath(self.pathID) { $0.recoveryState.PTOCount },
                    2,
                    "PTO counted after the limit"
                )
            }
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A limit of zero disables it, so the connection keeps probing past the default.
    func testPTOLimitCanBeDisabled() {
        connection.maxPTODuration = .zero

        connection.context.onQueue {
            var packet = SentPacketRecord()
            packet.identifier = .init(space: .initial, number: 0)
            packet.isInFlightEligible = true
            packet.isAckEliciting = true
            packet.totalLength = 20 + 96
            packet.transmittedItems.ping = true
            packet.sentPath = connection.currentPathID ?? .none
            sentPacket(packet, connection: connection)
        }

        let start = NetworkClock.Instant.systemNow
        let expectation = XCTestExpectation()
        self.connection.context.async {
            self.connection.fromExternal { eventContext in
                self.connection.recovery.timerFired(at: start, in: &eventContext)
                XCTAssertEqual(self.connection.testPath(self.pathID) { $0.recoveryState.PTOCount }, 1)
                XCTAssertGreaterThan(
                    self.connection.recovery.computedTimeout,
                    Recovery.timerGranularity,
                    "Timer clamped to a disabled limit"
                )

                // Well past the default, and still probing.
                self.connection.recovery.timerFired(at: start.advanced(by: .minutes(10)), in: &eventContext)
                XCTAssertFalse(self.connection.recovery.ptoLimitReached)
                XCTAssertEqual(self.connection.testPath(self.pathID) { $0.recoveryState.PTOCount }, 2)
            }
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // The limit is checked when the PTO timer fires, and the backoff would otherwise arm that timer well past it. Each
    // time the timer fires the clock moves on by the delay it was armed with, so the connection has to be flagged to
    // close at exactly the limit.
    func testPTOTimerFiresAtTheLimit() {
        connection.maxPTODuration = .seconds(10)

        connection.context.onQueue {
            var packet = SentPacketRecord()
            packet.identifier = .init(space: .initial, number: 0)
            packet.isInFlightEligible = true
            packet.isAckEliciting = true
            packet.totalLength = 20 + 96
            packet.transmittedItems.ping = true
            packet.sentPath = connection.currentPathID ?? .none
            sentPacket(packet, connection: connection)
        }

        let start = NetworkClock.Instant.systemNow
        let expectation = XCTestExpectation()
        self.connection.context.async {
            self.connection.fromExternal { eventContext in
                var now = start
                var fires = 0
                repeat {
                    self.connection.recovery.timerFired(at: now, in: &eventContext)
                    fires += 1
                    if self.connection.recovery.ptoLimitReached { break }
                    now = now.advanced(by: self.connection.recovery.computedTimeout)
                } while fires < 20

                XCTAssertTrue(self.connection.recovery.ptoLimitReached, "The limit was never reached")
                XCTAssertEqual(start.duration(to: now), .seconds(10), "The timer did not fire at the limit")
            }
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A zero delay cancels the timer, so a limit that is already reached, or about to be, must still leave the timer
    // armed; otherwise the connection would never close.
    func testPTOTimerStaysArmedAtTheLimit() {
        connection.maxPTODuration = .seconds(10)

        connection.context.onQueue {
            var packet = SentPacketRecord()
            packet.identifier = .init(space: .initial, number: 0)
            packet.isInFlightEligible = true
            packet.isAckEliciting = true
            packet.totalLength = 20 + 96
            packet.transmittedItems.ping = true
            packet.sentPath = connection.currentPathID ?? .none
            sentPacket(packet, connection: connection)
        }

        let start = NetworkClock.Instant.systemNow
        let expectation = XCTestExpectation()
        self.connection.context.async {
            self.connection.fromExternal { eventContext in
                self.connection.recovery.timerFired(at: start, in: &eventContext)
                XCTAssertEqual(self.connection.recovery.firstPTOTimestamp, start)

                for remaining in [NetworkDuration.milliseconds(1), .zero, .seconds(-5)] {
                    let now = start.advanced(by: .seconds(10)).advanced(by: .zero - remaining)
                    self.connection.recovery.resetTimer(now: now, connection: self.connection, in: &eventContext)
                    XCTAssertEqual(
                        self.connection.recovery.computedTimeout,
                        Recovery.timerGranularity,
                        "Timer not left armed with \(remaining) to the limit"
                    )
                }
            }
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // An acknowledgment of new data ends the PTO episode, so the limit runs from the first PTO after
    // it rather than from the first PTO overall.
    func testPTOLimitClockRestartsAfterAck() {
        connection.recovery.received1RTTAck = true
        // An established connection, so the probe goes in the application data space.
        connection.context.onQueue {
            connection.state = .connected
        }
        connection.context.onQueue {
            recordSparsePackets([0, 1])
        }

        let start = NetworkClock.Instant.systemNow
        let expectation = XCTestExpectation()
        self.connection.context.async {
            self.connection.fromExternal { eventContext in
                self.connection.recovery.timerFired(at: start, in: &eventContext)
                XCTAssertEqual(self.connection.recovery.firstPTOTimestamp, start)
                XCTAssertEqual(self.connection.testPath(self.pathID) { $0.recoveryState.PTOCount }, 1)

                // Packet 1 stays in flight, so the timer is not cancelled.
                self.connection.recovery.receivedAck(
                    ack: FrameAck(
                        packetNumberSpace: .applicationData,
                        largest: 0,
                        delay: 0,
                        ranges: [FrameAckRange(gap: 0, range: 0)]
                    ),
                    ackedPath: self.pathID,
                    connection: self.connection,
                    in: &eventContext
                )
                XCTAssertNil(self.connection.recovery.firstPTOTimestamp, "ACK did not end the PTO episode")
                XCTAssertEqual(self.connection.testPath(self.pathID) { $0.recoveryState.PTOCount }, 0)
                XCTAssertGreaterThan(self.connection.recovery.totalAckElicitingPacketsInFlight, 0)

                // Three minutes after the first PTO overall, but the first of a new episode.
                self.connection.recovery.timerFired(at: start.advanced(by: .minutes(3)), in: &eventContext)
                XCTAssertFalse(self.connection.recovery.ptoLimitReached)
                XCTAssertEqual(self.connection.recovery.firstPTOTimestamp, start.advanced(by: .minutes(3)))
                XCTAssertEqual(self.connection.testPath(self.pathID) { $0.recoveryState.PTOCount }, 1)
            }
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A PTO that fires with nothing in flight starts no PTO episode, so it must not leave the clock
    // running for a later loss episode.
    func testSpuriousPTODoesNotStartPTOLimitClock() {
        connection.recovery.received1RTTAck = true
        // An established connection, so the probe goes in the application data space.
        connection.context.onQueue {
            connection.state = .connected
        }
        XCTAssertEqual(connection.recovery.totalAckElicitingPacketsInFlight, 0)

        let start = NetworkClock.Instant.systemNow
        let expectation = XCTestExpectation()
        self.connection.context.async {
            self.connection.fromExternal { eventContext in
                self.connection.recovery.timerFired(at: start, in: &eventContext)
                XCTAssertNil(self.connection.recovery.firstPTOTimestamp)
                XCTAssertEqual(self.connection.testPath(self.pathID) { $0.recoveryState.PTOCount }, 0)

                var packet = SentPacketRecord()
                packet.identifier = .init(space: .applicationData, number: 0)
                packet.isInFlightEligible = true
                packet.isAckEliciting = true
                packet.totalLength = 100
                packet.sentPath = self.connection.currentPathID ?? .none
                self.connection.notePathSent(&packet)
                var packets = NetworkUniqueDeque<SentPacketRecord>()
                packets.append(packet)
                self.connection.recovery.recordSentPackets(&packets, connection: self.connection, in: &eventContext)

                // The first PTO of this episode probes, however long after the spurious one.
                self.connection.recovery.timerFired(at: start.advanced(by: .minutes(3)), in: &eventContext)
                XCTAssertFalse(self.connection.recovery.ptoLimitReached)
                XCTAssertEqual(self.connection.recovery.firstPTOTimestamp, start.advanced(by: .minutes(3)))
                XCTAssertEqual(self.connection.testPath(self.pathID) { $0.recoveryState.PTOCount }, 1)
            }
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A PTO with ack-eliciting data in flight must emit a probe, even when the only outstanding
    // packet carries STREAM data for a now-closed flow (so it can't be rebuilt) and the connection
    // is validated; otherwise `sendPTO` sends nothing and the connection makes no progress until the
    // idle timeout closes it.
    func testValidatedPTOProbesWhenTailRetransmitProducesNothing() {
        // Register a flow and close it, so its STREAM data can never be rebuilt for retransmission.
        let streamFlowID = connection.context.onQueue { () -> MultiplexedFlowIdentifier in
            var stream = QUICStreamInstance(parent: connection, inbound: true)
            stream.setup(streamID: QUICStreamID(0), logPrefixer: recoveryTestsLogPrefixer)
            stream.closed = true
            XCTAssertFalse(stream.isOpen)
            let flowID = stream.flowIdentifier
            // Nothing else hands the stream's event state back, since it is built outside a protocol
            // stack. The connection owns the stream from here on.
            stream.destroyFromExternalTest()
            connection.insertFlow(stream, for: flowID)
            return flowID
        }

        // A single ack-eliciting application-data packet is outstanding, carrying only that flow's
        // STREAM data. This keeps ackElicitingPacketsInFlight > 0 (so the PTO stays armed) while
        // being unrebuildable once the flow is closed.
        connection.context.onQueue {
            var packet = SentPacketRecord()
            packet.identifier = .init(space: .applicationData, number: 0)
            packet.isInFlightEligible = true
            packet.isAckEliciting = true
            packet.totalLength = 20 + 96
            packet.sentPath = connection.currentPathID ?? .none
            packet.transmittedItems.sentStreams.append(
                TransmittedItems.SentStream(
                    flowID: streamFlowID,
                    streamID: QUICStreamID(0),
                    offset: 0,
                    length: 32,
                    isFinal: true
                )
            )
            XCTAssertTrue(packet.transmittedItems.hasRetransmissibleItems)
            sentPacket(packet, connection: connection)
        }

        connection.recovery.withImmutableInnerState(packetNumberSpace: .applicationData) { innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 1)
        }

        // Establish (address-validated) connection: peerCompletedValidation must be true. This is
        // the condition under which the anti-deadlock PING is incorrectly skipped.
        connection.recovery.received1RTTAck = true
        XCTAssertTrue(connection.recovery.peerCompletedValidation(connection: connection))
        XCTAssertEqual(connection.testPath(pathID) { $0.recoveryState.PTOCount }, 0)

        // Fire the PTO with no new ack-eliciting data pending.
        let expectation = XCTestExpectation()
        self.connection.context.async {
            self.connection.fromExternal { eventContext in
                _ = self.connection.withCurrentPath { (path: inout QUICPath) in
                    self.connection.recovery.sendPTO(
                        connection: self.connection,
                        path: &path,
                        in: &eventContext
                    )
                }
            }
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)

        // A probe must have been recorded, taking the packets in flight to two, and the PTO counted.
        XCTAssertEqual(
            connection.recovery.totalAckElicitingPacketsInFlight,
            2,
            "PTO produced no probe for a closed-flow tail packet"
        )
        XCTAssertEqual(connection.testPath(pathID) { $0.recoveryState.PTOCount }, 1)
    }

    // `sendPTO` must emit a probe; otherwise the PTO makes no progress. A pending item whose flow was
    // torn down writes no payload, so ensure the probe only counts once the packet is recorded.
    func testPTOProbesWhenNewDataProducesNothing() {
        // A stream queued for service whose flow has since been torn down: it is absent from
        // `multiplexedFlows`, so writing it produces no payload.
        let unregisteredFlowID = connection.context.onQueue { () -> MultiplexedFlowIdentifier in
            var stream = QUICStreamInstance(parent: connection, inbound: true)
            stream.setup(streamID: QUICStreamID(0), logPrefixer: recoveryTestsLogPrefixer)
            let flowID = stream.flowIdentifier
            stream.destroyFromExternalTest()
            return flowID
        }
        XCTAssertFalse(connection.hasFlow(unregisteredFlowID))
        connection.withPendingItems(for: .initial) { pendingItems in
            pendingItems.streamsToService.append(unregisteredFlowID)
            pendingItems.stream = true
        }

        // Recovery still sees new ack-eliciting data, so the PTO sends that rather than retransmitting.
        let hasPendingAckEliciting = connection.withPendingItems(for: .initial) {
            $0.hasAckElicitingPendingItems
        }
        XCTAssertTrue(hasPendingAckEliciting)

        // One ack-eliciting packet outstanding, so the PTO is armed and the per-space loop runs.
        connection.context.onQueue {
            var packet = SentPacketRecord()
            packet.identifier = .init(space: .initial, number: 0)
            packet.isInFlightEligible = true
            packet.isAckEliciting = true
            packet.totalLength = 20 + 96
            packet.sentPath = connection.currentPathID ?? .none

            sentPacket(packet, connection: connection)
        }

        connection.recovery.withImmutableInnerState(packetNumberSpace: .initial) { innerState in
            XCTAssertEqual(innerState.ackElicitingPacketsInFlight, 1)
        }

        let expectation = XCTestExpectation()
        self.connection.context.async {
            self.connection.fromExternal { eventContext in
                _ = self.connection.withCurrentPath { (path: inout QUICPath) in
                    self.connection.recovery.sendPTO(
                        connection: self.connection,
                        path: &path,
                        in: &eventContext
                    )
                }
            }
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)

        // Ensure a probe has been recorded, taking the packets in flight to two.
        connection.recovery.withImmutableInnerState(packetNumberSpace: .initial) { innerState in
            XCTAssertEqual(
                innerState.ackElicitingPacketsInFlight,
                2,
                "PTO reported a probe but no packet was sent"
            )
        }
    }

    /// Records an ack-eliciting packet that carries nothing to retransmit, so a PTO has to fall back to a PING.
    private func recordBareAckElicitingPacket(
        space: PacketNumberSpace,
        number: Int64,
        sentTime: NetworkClock.Instant
    ) {
        connection.context.onQueue {
            var packet = SentPacketRecord()
            packet.identifier = .init(space: space, number: PacketNumber(number))
            packet.isInFlightEligible = true
            packet.isAckEliciting = true
            packet.totalLength = 20 + 96
            packet.sentPath = connection.currentPathID ?? .none
            packet.pacedSendTime = sentTime
            sentPacket(packet, connection: connection)
        }
    }

    private func firePTO() {
        let expectation = XCTestExpectation()
        self.connection.context.async {
            self.connection.fromExternal { eventContext in
                _ = self.connection.withCurrentPath { (path: inout QUICPath) in
                    self.connection.recovery.sendPTO(
                        connection: self.connection,
                        path: &path,
                        in: &eventContext
                    )
                }
            }
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    private func pingIsPending(in space: PacketNumberSpace) -> Bool {
        connection.withPendingItems(for: space) { $0.ping }
    }

    private func ackElicitingPacketsInFlight(in space: PacketNumberSpace) -> Int {
        var count = 0
        connection.recovery.withImmutableInnerState(packetNumberSpace: space) { innerState in
            count = innerState.ackElicitingPacketsInFlight
        }
        return count
    }

    #if IMPORT_CRYPTO || IMPORT_SWIFTTLS
    // The tests below depend on key state. The first expects the PING to stay pending because the connection
    // holds no Handshake keys, and the second installs and drops keys, which needs the real `Protector`.
    // The stub used without a crypto implementation reports every key as ready and sends the PING.

    // The PTO probe must go in a space that has ack-eliciting packets in flight (RFC 9002 Section 6.2.4);
    // otherwise a space whose packets were all acknowledged, but which still holds an old send time, takes
    // the probe and the space that is waiting for an acknowledgment is never probed.
    func testPTOProbeSkipsSpaceWithNothingInFlight() {
        let start = connection.now
        recordBareAckElicitingPacket(space: .initial, number: 0, sentTime: start)
        recordBareAckElicitingPacket(space: .handshake, number: 0, sentTime: start.advanced(by: .milliseconds(1)))

        connection.context.onQueue {
            let ackFrame = FrameAck(
                packetNumberSpace: .initial,
                largest: 0,
                delay: 0,
                ranges: [FrameAckRange(gap: 0, range: 0)]
            )
            connection.recovery.receivedAck(
                ack: ackFrame,
                ackedPath: connection.currentPathID!,
                connection: connection,
                in: &connection.context.eventContext
            )
        }
        XCTAssertEqual(ackElicitingPacketsInFlight(in: .initial), 0)
        XCTAssertEqual(ackElicitingPacketsInFlight(in: .handshake), 1)

        firePTO()

        // This connection cannot build a Handshake packet, so the PING stays pending in the space that was chosen.
        XCTAssertTrue(pingIsPending(in: .handshake), "The probe was not queued in Handshake")
        XCTAssertFalse(pingIsPending(in: .initial), "The probe was queued in Initial")
    }

    // A client that holds Handshake keys has dropped its Initial keys. With only application data in flight
    // before the handshake completes, no space is eligible for the probe, so the PING must go in Handshake;
    // otherwise it is queued in Initial, which can no longer seal it, and the server stays blocked.
    func testPTOProbeUsesHandshakeWhenOnlyApplicationDataIsInFlightBeforeHandshakeCompletes() {
        connection.context.onQueue {
            connection.protector.keyUpdate(
                for: .handshake,
                cipherSuite: .aesGCM128SHA256,
                secret: SymmetricKey(data: Data(repeating: 0x42, count: 32)),
                isWrite: true
            )
            connection.protector.drop(keyState: .initial)
        }
        XCTAssertTrue(connection.protector.sealKeyReady(for: .handshake))
        XCTAssertFalse(connection.protector.sealKeyReady(for: .initial))

        recordBareAckElicitingPacket(space: .applicationData, number: 0, sentTime: connection.now)
        XCTAssertEqual(ackElicitingPacketsInFlight(in: .applicationData), 1)
        XCTAssertNotEqual(connection.state, .connected)

        firePTO()

        XCTAssertEqual(ackElicitingPacketsInFlight(in: .handshake), 1, "The probe was not sent in Handshake")
        XCTAssertEqual(ackElicitingPacketsInFlight(in: .initial), 0)
        XCTAssertFalse(pingIsPending(in: .initial), "The probe was queued in Initial")
    }

    // A Handshake PTO also sends a packet for the application data space, which has a pending ping.
    // That packet must be recorded in the application data space; otherwise its ACK finds nothing and
    // its data is never acknowledged.
    func testPTOProbeForAnotherSpaceIsRecordedInThatSpace() {
        connection.context.onQueue {
            for keyState in [TLSEncryptionLevel.handshake, TLSEncryptionLevel.earlyData] {
                connection.protector.keyUpdate(
                    for: keyState,
                    cipherSuite: .aesGCM128SHA256,
                    secret: SymmetricKey(size: .bits256),
                    isWrite: true
                )
            }
        }
        recordBareAckElicitingPacket(space: .handshake, number: 0, sentTime: connection.now)
        connection.withPendingItems(for: .handshake) { $0.ping = true }
        connection.withPendingItems(for: .applicationData) { $0.ping = true }

        firePTO()

        XCTAssertEqual(
            ackElicitingPacketsInFlight(in: .handshake),
            2,
            "the Handshake space holds the original packet and its own probe only"
        )
        XCTAssertEqual(
            ackElicitingPacketsInFlight(in: .applicationData),
            1,
            "the application data probe must be recorded in the application data space"
        )
    }
    #endif

    /// Makes the connection a server, which also gives it a recovery timer registered with the connection's
    /// timer, and records one ack-eliciting packet in `space` in flight after it has received `receivedBytes`.
    private func makeServerWithInitialPacketInFlight(
        receivedBytes: Int = 0,
        space: PacketNumberSpace = .initial
    ) {
        let expectation = XCTestExpectation()
        self.connection.context.async {
            var parameters = Parameters(context: .implicitContext)
            parameters.isServer = true
            do {
                try self.connection.setup(remote: nil, local: nil, parameters: parameters, path: nil)
            } catch {
                XCTFail("Failed to make the connection a server: \(error)")
            }
            self.connection.stats.increment(.rxBytes, by: receivedBytes)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
        XCTAssertTrue(connection.isServer)
        XCTAssertFalse(connection.receivedHandshakePacket)
        XCTAssertEqual(connection.timer.nextDeadline, .zero, "A timer was armed before anything was sent")

        connection.context.onQueue {
            var packet = SentPacketRecord()
            packet.identifier = .init(space: space, number: 0)
            packet.isInFlightEligible = true
            packet.isAckEliciting = true
            packet.totalLength = 20 + 96
            packet.sentPath = connection.currentPathID ?? .none
            sentPacket(packet, connection: connection)
        }
        XCTAssertEqual(connection.recovery.totalAckElicitingPacketsInFlight, 1)
    }

    // A server that has received nothing from an unvalidated client cannot send, and packets sent on PTO
    // count against that limit; its PTO timer must not be armed (RFC 9002 Section 6.2.2.1). Otherwise
    // each firing sends nothing yet backs the timer off.
    func testServerAtAntiAmplificationLimitDoesNotArmTimer() {
        makeServerWithInitialPacketInFlight()

        XCTAssertTrue(connection.isAtAntiAmplificationLimit(initialPacketsOnly: true))
        XCTAssertEqual(connection.timer.nextDeadline, .zero, "The timer was armed for a server that cannot send")
    }

    // Receiving a datagram raises the server's budget; the timer must then be set, otherwise a server that
    // waits on the client's reply is never woken to probe.
    func testServerArmsTimerOnceReceivedBytesRaiseTheBudget() {
        makeServerWithInitialPacketInFlight()
        XCTAssertEqual(connection.timer.nextDeadline, .zero)

        connection.context.onQueue {
            guard let pathIdentifier = self.connection.currentPathID else {
                XCTFail("The server has no path to receive on")
                return
            }
            // The datagram is not a valid packet; the connection counts its bytes before parsing it.
            self.connection.accessReceivedDatagrams(path: pathIdentifier) { receiveQueue in
                receiveQueue.add(frame: Frame(copyBuffer: [UInt8](repeating: 0, count: 1200)))
            }
            self.connection.fromExternal { eventContext in
                self.connection.serviceReceivedDatagrams(path: pathIdentifier, in: &eventContext)
            }
        }

        XCTAssertFalse(connection.isAtAntiAmplificationLimit(initialPacketsOnly: true))
        XCTAssertNotEqual(connection.timer.nextDeadline, .zero, "The timer was not armed after the budget rose")
    }

    // A server with budget left can send a probe, so its timer must be armed; otherwise a lost flight is
    // never retransmitted.
    func testServerBelowAntiAmplificationLimitArmsTimer() {
        makeServerWithInitialPacketInFlight(receivedBytes: 1200)

        XCTAssertFalse(connection.isAtAntiAmplificationLimit(initialPacketsOnly: true))
        XCTAssertNotEqual(connection.timer.nextDeadline, .zero, "The timer was not armed for a server that can send")
    }

    // A probe in the Initial space is padded to a full datagram, which the sender refuses unless the budget
    // covers the path's MSS; a server with less cannot probe, so its timer must not be armed. Otherwise
    // each firing sends nothing yet backs the timer off.
    func testServerWithBudgetBelowOneDatagramDoesNotArmTimerForInitialPackets() {
        makeServerWithInitialPacketInFlight(receivedBytes: 100)

        let budget = connection.antiAmplificationBudget ?? 0
        let mss = connection.currentPathState.mss
        XCTAssertGreaterThan(budget, 0)
        XCTAssertLessThan(budget, mss)
        XCTAssertTrue(connection.isAtAntiAmplificationLimit(initialPacketsOnly: true))
        XCTAssertEqual(connection.timer.nextDeadline, .zero, "The timer was armed for a server that cannot probe")
    }

    // Handshake packets are not padded, so a server with any budget left can probe in that space and must
    // arm its timer; otherwise a lost Handshake flight is never retransmitted.
    func testServerWithBudgetBelowOneDatagramArmsTimerForHandshakePackets() {
        makeServerWithInitialPacketInFlight(receivedBytes: 100, space: .handshake)

        let budget = connection.antiAmplificationBudget ?? 0
        let mss = connection.currentPathState.mss
        XCTAssertGreaterThan(budget, 0)
        XCTAssertLessThan(budget, mss)
        XCTAssertFalse(connection.isAtAntiAmplificationLimit(initialPacketsOnly: false))
        XCTAssertNotEqual(connection.timer.nextDeadline, .zero, "The timer was not armed for a server that can probe")
    }

    // A server with Initial and Handshake packets in flight can send an unpadded Handshake probe with any
    // budget left, so its timer must be armed even when the budget cannot cover a padded Initial probe;
    // otherwise a lost Handshake flight is never retransmitted.
    func testServerWithBudgetBelowOneDatagramArmsTimerForInitialAndHandshakePackets() {
        makeServerWithInitialPacketInFlight(receivedBytes: 100)
        XCTAssertEqual(
            connection.timer.nextDeadline,
            .zero,
            "The timer was armed for an Initial probe that cannot be sent"
        )

        connection.context.onQueue {
            var packet = SentPacketRecord()
            packet.identifier = .init(space: .handshake, number: 0)
            packet.isInFlightEligible = true
            packet.isAckEliciting = true
            packet.totalLength = 20 + 96
            packet.sentPath = connection.currentPathID ?? .none
            sentPacket(packet, connection: connection)
        }

        let budget = connection.antiAmplificationBudget ?? 0
        let mss = connection.currentPathState.mss
        XCTAssertGreaterThan(budget, 0)
        XCTAssertLessThan(budget, mss)
        XCTAssertFalse(connection.recovery.hasOnlyInitialAckElicitingPacketsInFlight)
        XCTAssertNotEqual(connection.timer.nextDeadline, .zero, "The timer was not armed for a server that can probe")
    }

    // Received bytes that lift the budget from below one datagram to one datagram must set the timer;
    // otherwise a server that waited for the client is never woken to probe.
    func testServerArmsTimerOnceReceivedBytesLiftBudgetToOneDatagram() {
        makeServerWithInitialPacketInFlight(receivedBytes: 100)
        XCTAssertEqual(connection.timer.nextDeadline, .zero)

        connection.context.onQueue {
            guard let pathIdentifier = self.connection.currentPathID else {
                XCTFail("The server has no path to receive on")
                return
            }
            self.connection.accessReceivedDatagrams(path: pathIdentifier) { receiveQueue in
                receiveQueue.add(frame: Frame(copyBuffer: [UInt8](repeating: 0, count: 1200)))
            }
            self.connection.fromExternal { eventContext in
                self.connection.serviceReceivedDatagrams(path: pathIdentifier, in: &eventContext)
            }
        }

        XCTAssertFalse(connection.isAtAntiAmplificationLimit(initialPacketsOnly: true))
        XCTAssertNotEqual(connection.timer.nextDeadline, .zero, "The timer was not armed after the budget rose")
    }

    // The PTO duration limit bounds how long consecutive PTOs keep expiring (RFC 9002 Section 6.2.1). Time
    // a server spends waiting at the anti-amplification limit is not PTO time; otherwise the first PTO
    // after the client's datagrams arrive would close the connection.
    func testServerBlockedPastPTODurationDoesNotReachPTOLimit() {
        makeServerWithInitialPacketInFlight(receivedBytes: 1200)

        let start = NetworkClock.Instant.systemNow
        let blockedUntil = start.advanced(by: connection.maxPTODuration + .minutes(1))
        connection.context.onQueue {
            connection.fromExternal { eventContext in
                // A PTO with budget left starts the PTO episode.
                connection.pinnedClock = .init(continuous: start, absolute: start)
                connection.recovery.timerFired(at: start, in: &eventContext)
                XCTAssertEqual(connection.recovery.firstPTOTimestamp, start)

                // The server then sends everything it is allowed to and waits for the client.
                let remainingBudget = connection.antiAmplificationBudget ?? 0
                connection.stats.increment(.txBytes, by: remainingBudget)
                XCTAssertTrue(connection.isAtAntiAmplificationLimit(initialPacketsOnly: true))
                connection.recovery.resetTimer(now: start, connection: connection, in: &eventContext)
                XCTAssertEqual(connection.timer.nextDeadline, .zero, "The timer was armed at the limit")
            }
        }

        connection.context.onQueue {
            guard let pathIdentifier = connection.currentPathID else {
                XCTFail("The server has no path to receive on")
                return
            }
            connection.pinnedClock = .init(continuous: blockedUntil, absolute: blockedUntil)
            connection.accessReceivedDatagrams(path: pathIdentifier) { receiveQueue in
                receiveQueue.add(frame: Frame(copyBuffer: [UInt8](repeating: 0, count: 1200)))
            }
            connection.fromExternal { eventContext in
                connection.serviceReceivedDatagrams(path: pathIdentifier, in: &eventContext)
            }
        }
        defer { connection.pinnedClock = nil }

        let deadline = connection.timer.nextDeadline
        XCTAssertNotEqual(deadline, .zero, "The timer was not armed after the budget rose")
        XCTAssertGreaterThan(
            blockedUntil.duration(to: deadline),
            Recovery.timerGranularity,
            "The timer was armed to fire at once"
        )

        connection.context.onQueue {
            connection.fromExternal { eventContext in
                connection.recovery.timerFired(at: deadline, in: &eventContext)
            }
        }
        XCTAssertFalse(connection.recovery.ptoLimitReached, "Time spent at the limit counted towards the PTO limit")
    }

    // MARK: - Packet index hints

    /// Records a sparse ascending run of packets in the application data space.
    private func recordSparsePackets(_ packetNumbers: [Int64]) {
        for number in packetNumbers {
            var packet = SentPacketRecord()
            packet.identifier = .init(space: .applicationData, number: PacketNumber(number))
            packet.isInFlightEligible = true
            packet.isAckEliciting = true
            packet.totalLength = 100
            packet.sentPath = connection.currentPathID ?? .none
            sentPacket(packet, connection: connection)
        }
    }

    /// Removes an outstanding packet, asserting it was present.
    private func removeOutstanding(
        _ innerState: inout Recovery.InnerState,
        _ number: Int64,
        _ message: String
    ) {
        guard let index = innerState.indexOfPacketNumber(PacketNumber(number)) else {
            XCTFail(message)
            return
        }
        _ = innerState.removeSentPacket(at: index)
    }

    /// Every recorded packet must be findable, and absent numbers must not be
    /// reported as present, regardless of the hints accumulated along the way.
    func testIndexOfPacketNumberFindsSparseEntries() {
        let numbers: [Int64] = [4, 5, 9, 10, 11, 20, 21, 40, 41, 42, 100]
        connection.context.onQueue {
            recordSparsePackets(numbers)
        }

        connection.recovery.withImmutableInnerState(packetNumberSpace: .applicationData) {
            innerState in
            for (expectedIndex, number) in numbers.enumerated() {
                XCTAssertEqual(
                    innerState.indexOfPacketNumber(PacketNumber(number)),
                    expectedIndex,
                    "Packet \(number) should be at index \(expectedIndex)"
                )
            }
            // Numbers in the gaps, and outside the range entirely, are absent.
            for absent: Int64 in [0, 3, 6, 8, 12, 19, 30, 43, 99, 101, 1000] {
                XCTAssertNil(
                    innerState.indexOfPacketNumber(PacketNumber(absent)),
                    "Packet \(absent) was never recorded"
                )
            }
        }
    }

    /// Removing from the front — the common in-order acknowledgement case — must
    /// keep the remaining lookups correct as cached indices shift down.
    func testIndexOfPacketNumberAfterFrontRemovals() {
        var remaining: [Int64] = [4, 5, 9, 10, 11, 20, 21, 40, 41, 42, 100]
        connection.context.onQueue {
            recordSparsePackets(remaining)
        }

        while !remaining.isEmpty {
            let removed = remaining.removeFirst()
            connection.recovery.withMutableInnerState(packetNumberSpace: .applicationData) {
                innerState in
                removeOutstanding(
                    &innerState,
                    removed,
                    "Packet \(removed) should still be outstanding"
                )
                XCTAssertNil(
                    innerState.indexOfPacketNumber(PacketNumber(removed)),
                    "Packet \(removed) was just removed"
                )
                for (expectedIndex, number) in remaining.enumerated() {
                    XCTAssertEqual(
                        innerState.indexOfPacketNumber(PacketNumber(number)),
                        expectedIndex,
                        "After removing \(removed), packet \(number) should be at \(expectedIndex)"
                    )
                }
            }
        }
    }

    /// Removing from the middle exercises hint invalidation: pairs above the
    /// removed index shift down, and the pair naming it must be dropped.
    func testIndexOfPacketNumberAfterInteriorRemovals() {
        var remaining: [Int64] = [1, 2, 3, 7, 8, 15, 16, 17, 30, 31, 60, 61, 62]
        connection.context.onQueue {
            recordSparsePackets(remaining)
        }

        // Prime the hints with lookups spread across the deque, then remove from
        // the middle so the cached indices must be adjusted.
        for removed: Int64 in [15, 8, 31, 60, 2, 17] {
            connection.recovery.withMutableInnerState(packetNumberSpace: .applicationData) {
                innerState in
                for number in remaining {
                    _ = innerState.indexOfPacketNumber(PacketNumber(number))
                }
                removeOutstanding(
                    &innerState,
                    removed,
                    "Packet \(removed) should still be outstanding"
                )
                remaining.removeAll { $0 == removed }
                for (expectedIndex, number) in remaining.enumerated() {
                    XCTAssertEqual(
                        innerState.indexOfPacketNumber(PacketNumber(number)),
                        expectedIndex,
                        "After removing \(removed), packet \(number) should be at \(expectedIndex)"
                    )
                }
                XCTAssertNil(innerState.indexOfPacketNumber(PacketNumber(removed)))
            }
        }
    }

    /// Appending after removals must not leave stale hints behind: the deque can
    /// drain to empty and refill with much larger packet numbers.
    func testIndexOfPacketNumberAcrossDrainAndRefill() {
        connection.context.onQueue {
            recordSparsePackets([1, 2, 3])
        }
        connection.recovery.withMutableInnerState(packetNumberSpace: .applicationData) {
            innerState in
            for number: Int64 in [1, 2, 3] {
                removeOutstanding(&innerState, number, "Packet \(number) should be outstanding")
            }
            XCTAssertTrue(innerState.outstandingPackets.isEmpty)
        }

        let refilled: [Int64] = [500, 501, 700]
        connection.context.onQueue {
            recordSparsePackets(refilled)
        }
        connection.recovery.withImmutableInnerState(packetNumberSpace: .applicationData) {
            innerState in
            for (expectedIndex, number) in refilled.enumerated() {
                XCTAssertEqual(
                    innerState.indexOfPacketNumber(PacketNumber(number)),
                    expectedIndex
                )
            }
            // The drained packet numbers must not resolve to the refilled entries.
            for absent: Int64 in [1, 2, 3] {
                XCTAssertNil(innerState.indexOfPacketNumber(PacketNumber(absent)))
            }
        }
    }

    // MARK: - Loss detection thresholds and lost packet bookkeeping

    /// The time `number` was declared lost, `.zero` if it is outstanding and not lost, or `nil` if
    /// Recovery no longer holds it.
    private func lostTime(of number: Int64) -> NetworkClock.Instant? {
        outstandingEntry(number)?.lostTime
    }

    /// The STREAM ranges queued in the application data space for retransmission. The connection
    /// holds no 1-RTT keys, so a retransmission that Recovery queues stays in the application data
    /// pending items, where a test can read it.
    private var queuedStreamRetransmissions: [(offset: UInt64, length: UInt64)] {
        connection.withPendingItems(for: .applicationData) { pendingItems in
            var ranges: [(offset: UInt64, length: UInt64)] = []
            for index in 0..<pendingItems.retransmitStreams.count {
                let retransmit = pendingItems.retransmitStreams[index]
                ranges.append((retransmit.offset, retransmit.length))
            }
            return ranges
        }
    }

    private var congestionWindow: UInt64 {
        connection.testPath(pathID) { $0.congestionControlWindow }
    }

    private var bytesInFlight: UInt64 {
        connection.testPath(pathID) { $0.congestionControlBytesInFlight }
    }

    // Packets 1 to 4 are sent together. An ACK for 2 and 3 must leave packet 1 outstanding; a
    // second ACK that adds 4 makes three later packets acknowledged, so packet 1 is declared lost by
    // the packet threshold (RFC 9002 Section 6.1.1) and its STREAM range is queued for retransmission.
    func testPacketThresholdLossNeedsThreeLaterPacketsAcknowledged() {
        let start = NetworkClock.Instant.testBase
        defer { connection.pinnedClock = nil }
        let initialWindow = congestionWindow
        sendPackets(1...4, on: pathID, streamLengths: [1000, 1000, 1000, 1000], at: start)

        receiveAck(2...3, on: pathID, at: start + .milliseconds(10))
        XCTAssertEqual(lostTime(of: 1), .zero, "Two later packets acknowledged must not make packet 1 lost")
        XCTAssertTrue(queuedStreamRetransmissions.isEmpty)
        XCTAssertEqual(congestionWindow, initialWindow + 2000)

        // About 11.8 ms (9/8 of the 10.5 ms RTT) must pass before the time threshold applies,
        // so only the packet threshold can declare the loss here.
        receiveAck(2...4, on: pathID, at: start + .microseconds(10_500))
        XCTAssertNotEqual(lostTime(of: 1) ?? .zero, .zero, "Packet 1 should be lost by the packet threshold")
        let queued = queuedStreamRetransmissions
        XCTAssertEqual(queued.count, 1)
        XCTAssertEqual(queued.first?.offset, 0)
        XCTAssertEqual(queued.first?.length, 1000)
        XCTAssertLessThan(congestionWindow, initialWindow + 2000, "The loss must reduce the congestion window")
        XCTAssertEqual(slowStartThreshold(of: pathID), congestionWindow)
        XCTAssertEqual(bytesInFlight, 0)
    }

    // Packets 1 to 3 are sent together, and an ACK 10 ms later acknowledges 1 and 3, which arms a
    // loss time for packet 2 at 9/8 of the 10 ms RTT after it was sent (RFC 9002 Section 6.1.2). The
    // loss timer firing a microsecond early must declare nothing; firing at the loss time must declare
    // packet 2 lost and queue its STREAM range for retransmission.
    func testTimeThresholdLossIsDeclaredWhenTheLossTimerFires() {
        let start = NetworkClock.Instant.testBase
        defer { connection.pinnedClock = nil }
        // Recovery only looks at the application data loss time once the handshake is complete.
        connection.context.onQueue { connection.state = .connected }
        sendPackets(1...3, on: pathID, streamLengths: [1166, 1165, 1069], at: start)

        receiveAck(3...3, 1...1, on: pathID, at: start + .milliseconds(10))
        XCTAssertEqual(lostTime(of: 2), .zero)
        let lossTime = connection.recovery.withImmutableInnerState(packetNumberSpace: .applicationData) {
            $0.lossTime
        }
        XCTAssertEqual(lossTime, start + .microseconds(11_250))
        let windowAfterAck = congestionWindow

        func fireLossTimer(at time: NetworkClock.Instant) {
            connection.context.onQueue {
                connection.pinnedClock = .init(continuous: time, absolute: time)
                connection.fromExternal { eventContext in
                    connection.recovery.timerFired(at: time, in: &eventContext)
                }
            }
        }

        fireLossTimer(at: lossTime - .microseconds(1))
        XCTAssertEqual(lostTime(of: 2), .zero, "Packet 2 must not be lost before its loss time")
        XCTAssertTrue(queuedStreamRetransmissions.isEmpty)

        fireLossTimer(at: lossTime)
        XCTAssertEqual(lostTime(of: 2), lossTime)
        let queued = queuedStreamRetransmissions
        XCTAssertEqual(queued.count, 1)
        XCTAssertEqual(queued.first?.offset, 1166)
        XCTAssertEqual(queued.first?.length, 1165)
        XCTAssertLessThan(congestionWindow, windowAfterAck)
        XCTAssertEqual(bytesInFlight, 0)
    }

    // A 500-byte Handshake packet and application data packets 1 to 5 are in flight, and an ACK for
    // packet 5 declares 1 and 2 lost. Recovery keeps lost packets, already out of bytes in flight, so
    // that a late ACK can still be matched to them; discarding the application data space must then
    // take out only packets 3 and 4, leaving the Handshake packet's 500 bytes in flight.
    func testDiscardingASpaceDoesNotTakeLostPacketsOutOfFlightTwice() {
        let start = NetworkClock.Instant.testBase
        defer { connection.pinnedClock = nil }
        sendPackets(0...0, on: pathID, length: 500, space: .handshake, at: start)
        sendPackets(1...5, on: pathID, at: start)
        XCTAssertEqual(bytesInFlight, 5500)

        receiveAck(5...5, on: pathID, at: start + .milliseconds(10))
        XCTAssertNotEqual(lostTime(of: 1) ?? .zero, .zero)
        XCTAssertNotEqual(lostTime(of: 2) ?? .zero, .zero)
        XCTAssertEqual(lostTime(of: 3), .zero)
        XCTAssertEqual(lostTime(of: 4), .zero)
        XCTAssertEqual(lostPacketCount, 2, "The lost packets should still be held")
        XCTAssertEqual(bytesInFlight, 2500)

        connection.context.onQueue {
            connection.recovery.resetPNSpace(packetNumberSpace: .applicationData, connection: connection)
        }
        XCTAssertEqual(bytesInFlight, 500, "Only packets 3 and 4 may be taken out of flight")
        XCTAssertNil(lostTime(of: 1))
        XCTAssertEqual(lostPacketCount, 0)
        connection.recovery.withImmutableInnerState(packetNumberSpace: .applicationData) { innerState in
            XCTAssertFalse(innerState.hasOutstandingPackets)
        }
    }

    // Three packets carrying only an ACK frame are sent, then one with data, and an ACK arrives for
    // the data packet alone. Recovery does not hold the ACK-only packets, since they are not in flight
    // (RFC 9002 Section 2), so none of them is declared lost and the congestion window grows instead
    // of being reduced.
    func testAckOnlyPacketsAreNotDeclaredLostAndDoNotReduceTheWindow() {
        let start = NetworkClock.Instant.testBase
        defer { connection.pinnedClock = nil }
        let initialWindow = congestionWindow
        connection.context.onQueue {
            connection.pinnedClock = .init(continuous: start, absolute: start)
            for number: Int64 in 0...2 {
                var packet = SentPacketRecord()
                packet.identifier = .init(space: .applicationData, number: PacketNumber(number))
                packet.isInFlightEligible = false
                packet.isAckEliciting = false
                packet.totalLength = 50
                packet.sentPath = pathID
                packet.transmittedItems.ackFrame = .init(
                    FrameAck(packetNumberSpace: .applicationData, largest: PacketNumber(number), delay: 0)
                )
                sentPacket(packet, connection: connection)
            }
        }
        sendPackets(3...3, on: pathID, streamLengths: [1000], at: start)
        connection.recovery.withImmutableInnerState(packetNumberSpace: .applicationData) { innerState in
            XCTAssertEqual(innerState.outstandingPackets.count, 1, "Only the data packet should be held")
        }

        receiveAck(3...3, on: pathID, at: start + .milliseconds(10))
        XCTAssertEqual(lostPacketCount, 0)
        connection.recovery.withImmutableInnerState(packetNumberSpace: .applicationData) { innerState in
            XCTAssertEqual(innerState.outstandingPackets.count, 0)
        }
        XCTAssertEqual(congestionWindow, initialWindow + 1000)
        XCTAssertEqual(slowStartThreshold(of: pathID), UInt64.max)
    }

    // MARK: - Pacing

    // An L4S path runs Prague with its pacer enabled, and the test moves it through the connection
    // and ECN states. Unless pacing was asked for explicitly, its packets must only be paced once the
    // connection is established and ECN has been validated on the path.
    func testPacingStartsOnceECNIsValidated() {
        connection.testPath(pathID) { $0.setupL4SState(l4sEnabled: true) }
        XCTAssertEqual(connection.testPath(pathID) { $0.congestionControlName }, "PRAGUE")
        func isPacing() -> Bool {
            connection.testPath(pathID) { (path: inout QUICPath) in connection.isPacing(on: path) }
        }

        connection.testPath(pathID) { $0.ecnState.state = .capable }
        XCTAssertFalse(isPacing(), "Packets must not be paced before the connection is established")

        connection.context.onQueue { connection.state = .connected }
        for state in [ECNState.probing, .validate, .handshakeValidationSuccess] {
            connection.testPath(pathID) { $0.ecnState.state = state }
            XCTAssertFalse(isPacing(), "Packets must not be paced while ECN is \(state)")
        }
        connection.testPath(pathID) { $0.ecnState.state = .capable }
        XCTAssertTrue(isPacing(), "Packets must be paced once ECN is validated")
    }

    // A first ACK gives a 100 ms RTT. Packets 1, 2 and 3 then go out 500 ms apart, packets 4 to 6 go
    // out with packet 3, and an ACK for 4 to 6 declares 1 to 3 lost. The lost packets span 1 s, more
    // than three PTOs (RFC 9002 Section 7.6), so the window must collapse to two packets and the pacer
    // must go back to its startup rate: the initial window per 100 ms, one MSS at a time, which spaces
    // full-size packets 10 ms apart.
    func testPersistentCongestionCollapsesTheWindowAndRestartsThePacer() {
        defer { connection.pinnedClock = nil }
        connection.testPath(pathID) { path in
            path.pacer = Pacer(enabled: true)
            path.resetCongestionControl()
        }
        let (startupRate, startupBurstSize) = connection.testPath(pathID) {
            ($0.pacer.startupRate, $0.pacer.startUpBurstSize)
        }
        XCTAssertEqual(startupRate, 12000 * 1_000_000 / 100_000)
        XCTAssertEqual(startupBurstSize, 1200)

        let start = NetworkClock.Instant.testBase
        sendPackets(0...0, on: pathID, at: start)
        receiveAck(0...0, on: pathID, at: start + .milliseconds(100))
        XCTAssertNotEqual(connection.testPath(pathID) { $0.pacer.rate }, startupRate)

        sendPackets(1...1, on: pathID, at: start + .milliseconds(100))
        sendPackets(2...2, on: pathID, at: start + .milliseconds(600))
        sendPackets(3...6, on: pathID, at: start + .milliseconds(1100))
        receiveAck(4...6, on: pathID, at: start + .milliseconds(1200))

        for number: Int64 in 1...3 {
            XCTAssertNotEqual(lostTime(of: number) ?? .zero, .zero, "Packet \(number) should be lost")
        }
        XCTAssertEqual(congestionWindow, UInt64(2 * Constants.initialMSS))
        connection.testPath(pathID) { path in
            XCTAssertEqual(path.pacer.rate, startupRate)
            XCTAssertEqual(path.pacer.burstSize, startupBurstSize)
            XCTAssertEqual(path.rtt.minRTT, path.rtt.latestRTT)

            let intervals = pacedSendIntervals(
                &path.pacer,
                lengths: [1200, 1200, 1200],
                now: start + .milliseconds(1200)
            )
            XCTAssertEqual(intervals, [.milliseconds(10), .milliseconds(10)])
        }
    }
}

#endif
