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

#if canImport(SwiftNetworkTestHarness)
@_spi(TestHarness) @_spi(Essentials) @_spi(ProtocolProvider) import SwiftNetworkTestHarness
#endif

#if canImport(CollectionsInternal)
import CollectionsInternal
#elseif canImport(BasicContainers)
import BasicContainers
internal import DequeModule
#endif

@available(Network 0.1.0, *)
final class SendItemsTests: XCTestCase {

    /// `PendingItems.write` finds the next item to send from the flags, so each flag has to sit at the
    /// bit that is its item's sending priority. The flags are built from `PrioritizedSendableItems`, so this
    /// checks that each one was built from the right item.
    func testPresentItemsMaskFollowsSendingPriority() {
        let setters: [(PrioritizedSendableItems, (inout PendingItems) -> Void)] = [
            (.crypto, { $0.sendCrypto = true }),
            (.newToken, { $0.newToken = true }),
            (.newConnectionID, { $0.newConnectionID = true }),
            (.retireConnectionID, { $0.retireConnectionID = true }),
            (.pathChallenge, { $0.pathChallenge = true }),
            (.pathResponse, { $0.pathResponse = true }),
            (.handshakeDone, { $0.handshakeDone = true }),
            (.ack, { $0.ack = true }),
            (.ping, { $0.ping = true }),
            (.datagram, { $0.datagram = true }),
            (.dataBlocked, { $0.dataBlocked = true }),
            (.streamDataBlocked, { $0.streamDataBlocked = true }),
            (.streamsBlockedBidirectional, { $0.streamsBlockedBidirectional = true }),
            (.streamsBlockedUnidirectional, { $0.streamsBlockedUnidirectional = true }),
            (.maxData, { $0.maxData = true }),
            (.maxStreamData, { $0.maxStreamData = true }),
            (.maxStreamsBidirectional, { $0.maxStreamsBidirectional = true }),
            (.maxStreamsUnidirectional, { $0.maxStreamsUnidirectional = true }),
            (.stream, { $0.stream = true }),
            (.resetStream, { $0.resetStream = true }),
            (.stopSending, { $0.stopSendingFlag = true }),
            (.connectionClose, { $0.connectionClose = true }),
            (.applicationClose, { $0.applicationClose = true }),
            (.padding, { $0.paddingApproach = .padToEnd }),
        ]
        XCTAssertEqual(setters.count, PrioritizedSendableItems.allCases.count)
        for (item, set) in setters {
            let priority = PrioritizedSendableItems.allCases.firstIndex(of: item)!
            XCTAssertEqual(item.rawValue, priority, "\(item)")
            XCTAssertEqual(item.flag?.rawValue ?? item.maskBit, item.maskBit, "\(item)")
            var pendingItems = PendingItems(packetNumberSpace: .applicationData)
            XCTAssertEqual(pendingItems.presentItemsMask, 0)
            set(&pendingItems)
            XCTAssertEqual(pendingItems.presentItemsMask, UInt32(1) << UInt32(priority), "\(item)")
        }

        // The keepalive marker is not an item
        var pendingItems = PendingItems(packetNumberSpace: .applicationData)
        pendingItems.isKeepalive = true
        XCTAssertEqual(pendingItems.presentItemsMask, 0)
    }

    func testHasFrames() {
        var pendingItems = PendingItems(packetNumberSpace: .initial)
        XCTAssertFalse(pendingItems.hasPendingItems)

        pendingItems.ping = true
        XCTAssertTrue(pendingItems.hasPendingItems)
    }

    func testHasAckElicitingFrame() {
        var pendingItems = PendingItems(packetNumberSpace: .initial)
        XCTAssertFalse(pendingItems.hasAckElicitingPendingItems)

        // all ack, padding, app close and connection close packets are not ack eliciting
        let ackFrame = FrameAck(packetNumberSpace: .initial, largest: 128, delay: 10)
        pendingItems.setAckFrame(.ack(frame: ackFrame), ping: false)
        XCTAssertFalse(pendingItems.hasAckElicitingPendingItems)

        pendingItems.paddingApproach = .fixedSize(1)
        XCTAssertFalse(pendingItems.hasAckElicitingPendingItems)

        // ping is ack eliciting
        pendingItems.ping = true
        XCTAssertTrue(pendingItems.hasAckElicitingPendingItems)
    }

    func runPendingItemsTest(
        _ pendingItems: consuming PendingItems,
        transmittedItems: inout TransmittedItems,
        isAckEliciting: inout Bool,
        isInFlightEligible: inout Bool
    ) {
        var frame = Frame(count: 1200)
        defer { frame.finalize(success: true) }
        let clock = TestClockContext("SendItemsTests")
        let connection = clock.onQueue {
            QUICConnection(context: clock.context)
        }
        defer { clock.onQueue { connection.destroyFromExternalTest() } }
        var shorthandFrames: [QUICShorthandFrame]? = nil
        XCTAssertNoThrow(
            try pendingItems.write(
                into: &frame,
                connection: connection,
                stats: &connection.stats,
                keyState: .phase0,
                transmittedItems: &transmittedItems,
                availableCongestionWindow: 10000,
                isAckEliciting: &isAckEliciting,
                isInFlightEligible: &isInFlightEligible,
                shorthandFrames: &shorthandFrames
            )
        )

    }

    func testPendingItems_ACK() {
        var pendingItems = PendingItems(packetNumberSpace: .applicationData)
        pendingItems.ack = true
        pendingItems.ackFrame = FrameAck(
            packetNumberSpace: .applicationData,
            largest: 2000,
            delay: 42
        )
        var transmittedItems = TransmittedItems()
        var isAckEliciting = false
        var isInFlightEligible = false

        runPendingItemsTest(
            pendingItems,
            transmittedItems: &transmittedItems,
            isAckEliciting: &isAckEliciting,
            isInFlightEligible: &isInFlightEligible
        )

        XCTAssertFalse(isAckEliciting)
        XCTAssertFalse(isInFlightEligible)

        XCTAssertTrue(transmittedItems.ackFrame != nil)
        let largest = transmittedItems.ackFrame?.largest
        let delay = transmittedItems.ackFrame?.delay
        XCTAssertEqual(largest, 2000)
        XCTAssertEqual(delay, 42)
    }

    func testPendingItems_PADDING() {
        var pendingItems = PendingItems(packetNumberSpace: .applicationData)
        pendingItems.paddingApproach = .fixedSize(100)
        var transmittedItems = TransmittedItems()
        var isAckEliciting = false
        var isInFlightEligible = false

        runPendingItemsTest(
            pendingItems,
            transmittedItems: &transmittedItems,
            isAckEliciting: &isAckEliciting,
            isInFlightEligible: &isInFlightEligible
        )

        XCTAssertFalse(isAckEliciting)
        XCTAssertTrue(isInFlightEligible)
    }

    // A frame limit, as `testSendingShortPackets` sets for long header packets, does not count PADDING:
    // an Initial packet holds its one frame and is still padded to fill the datagram (RFC 9000 14.1),
    // rather than leaving the padding for a packet of its own.
    func testPendingItems_frameLimitStillPadsInitial() {
        var pendingItems = PendingItems(packetNumberSpace: .initial)
        pendingItems.setAckFrame(.ack(frame: FrameAck(packetNumberSpace: .initial, largest: 7, delay: 0)), ping: false)
        pendingItems.ping = true
        var transmittedItems = TransmittedItems()
        var isAckEliciting = false
        var isInFlightEligible = false

        var frame = Frame(count: 1200)
        defer { frame.finalize(success: true) }
        let clock = TestClockContext("SendItemsTests")
        let connection = clock.onQueue {
            QUICConnection(context: clock.context)
        }
        defer { clock.onQueue { connection.destroyFromExternalTest() } }
        var shorthandFrames: [QUICShorthandFrame]? = nil
        XCTAssertNoThrow(
            try pendingItems.write(
                into: &frame,
                connection: connection,
                stats: &connection.stats,
                keyState: .initial,
                transmittedItems: &transmittedItems,
                availableCongestionWindow: 10000,
                isAckEliciting: &isAckEliciting,
                isInFlightEligible: &isInFlightEligible,
                maximumFrameCount: 1,
                shorthandFrames: &shorthandFrames
            )
        )

        XCTAssertTrue(transmittedItems.ackFrame != nil, "The ACK, first in priority, fills the one frame")
        XCTAssertFalse(transmittedItems.ping, "The PING must wait for the next packet")
        XCTAssertTrue(pendingItems.ping, "The PING must still be pending")
        XCTAssertEqual(frame.unclaimedLength, 0, "PADDING must fill the rest of the packet")
        XCTAssertFalse(pendingItems.hasPadding, "No PADDING may be left for a packet of its own")
    }

    func testPendingItems_PING() {
        var pendingItems = PendingItems(packetNumberSpace: .applicationData)
        pendingItems.ping = true
        var transmittedItems = TransmittedItems()
        var isAckEliciting = false
        var isInFlightEligible = false

        runPendingItemsTest(
            pendingItems,
            transmittedItems: &transmittedItems,
            isAckEliciting: &isAckEliciting,
            isInFlightEligible: &isInFlightEligible
        )

        XCTAssertTrue(isAckEliciting)
        XCTAssertTrue(isInFlightEligible)

        XCTAssertTrue(transmittedItems.ping)
    }

    func testRetireConnectionID_pendingFlagMirrorsDequeAfterPartialDequeue() {
        var pendingItems = PendingItems(packetNumberSpace: .applicationData)
        pendingItems.addRetireConnectionID(FrameRetireConnectionID(sequence: 0))
        pendingItems.addRetireConnectionID(FrameRetireConnectionID(sequence: 1))

        var transmittedItems = TransmittedItems()
        FrameRetireConnectionID.addToTransmittedItems(
            &transmittedItems,
            from: &pendingItems
        )

        XCTAssertEqual(pendingItems.retireConnectionIDs.count, 1)
        XCTAssertEqual(transmittedItems.retireConnectionIDs?.count ?? 0, 1)
        XCTAssertEqual(
            pendingItems.retireConnectionID,
            !pendingItems.retireConnectionIDs.isEmpty,
            "PendingItems.retireConnectionID flag must mirror retireConnectionIDs deque emptiness"
        )
    }

    func testPathChallenge_pendingFlagMirrorsDequeAfterPartialDequeue() {
        var pendingItems = PendingItems(packetNumberSpace: .applicationData)
        pendingItems.addPathChallenge(FramePathChallenge(data: 1))
        pendingItems.addPathChallenge(FramePathChallenge(data: 2))

        var transmittedItems = TransmittedItems()
        FramePathChallenge.addToTransmittedItems(
            &transmittedItems,
            from: &pendingItems
        )

        XCTAssertEqual(pendingItems.pathChallenges.count, 1)
        XCTAssertEqual(
            pendingItems.pathChallenge,
            !pendingItems.pathChallenges.isEmpty,
            "PendingItems.pathChallenge flag must mirror pathChallenges deque emptiness"
        )
    }

    func testPathResponse_pendingFlagMirrorsDequeAfterPartialDequeue() {
        var pendingItems = PendingItems(packetNumberSpace: .applicationData)
        pendingItems.addPathResponse(FramePathResponse(data: 1))
        pendingItems.addPathResponse(FramePathResponse(data: 2))

        var transmittedItems = TransmittedItems()
        FramePathResponse.addToTransmittedItems(
            &transmittedItems,
            from: &pendingItems
        )

        XCTAssertEqual(pendingItems.pathResponses.count, 1)
        XCTAssertEqual(
            pendingItems.pathResponse,
            !pendingItems.pathResponses.isEmpty,
            "PendingItems.pathResponse flag must mirror pathResponses deque emptiness"
        )
    }

    func testStreamReset_pendingFlagMirrorsDequeAfterPartialDequeue() {
        var pendingItems = PendingItems(packetNumberSpace: .applicationData)
        pendingItems.addStreamReset(streamID: QUICStreamID(0), code: 0, finalSize: 1000)
        pendingItems.addStreamReset(streamID: QUICStreamID(4), code: 0, finalSize: 1000)

        var transmittedItems = TransmittedItems()
        FrameResetStream.addToTransmittedItems(
            &transmittedItems,
            from: &pendingItems
        )

        XCTAssertEqual(pendingItems.streamResets.count, 1)
        XCTAssertEqual(transmittedItems.streamResets?.count ?? 0, 1)
        XCTAssertEqual(
            pendingItems.resetStream,
            !pendingItems.streamResets.isEmpty,
            "PendingItems.resetStream flag must mirror streamResets deque emptiness"
        )
    }

    func testStopSending_pendingFlagMirrorsDequeAfterPartialDequeue() {
        var pendingItems = PendingItems(packetNumberSpace: .applicationData)
        pendingItems.addStreamStopSending(streamID: QUICStreamID(0), code: 0)
        pendingItems.addStreamStopSending(streamID: QUICStreamID(4), code: 0)

        var transmittedItems = TransmittedItems()
        FrameStopSending.addToTransmittedItems(
            &transmittedItems,
            from: &pendingItems
        )

        XCTAssertEqual(pendingItems.streamStopSendings.count, 1)
        XCTAssertEqual(transmittedItems.streamStopSendings?.count ?? 0, 1)
        XCTAssertEqual(
            pendingItems.stopSendingFlag,
            !pendingItems.streamStopSendings.isEmpty,
            "PendingItems.stopSendingFlag must mirror streamStopSendings deque emptiness"
        )
    }

    func testStreamDataBlocked_pendingFlagMirrorsDequeAfterPartialDequeue() {
        var pendingItems = PendingItems(packetNumberSpace: .applicationData)
        pendingItems.appendStreamDataBlockedFlow(MultiplexedFlowIdentifier(testValue: 1))
        pendingItems.appendStreamDataBlockedFlow(MultiplexedFlowIdentifier(testValue: 2))

        var transmittedItems = TransmittedItems()
        FrameStreamDataBlocked.addToTransmittedItems(
            &transmittedItems,
            from: &pendingItems
        )

        XCTAssertEqual(pendingItems.streamDataBlockedFlows.count, 1)
        XCTAssertEqual(transmittedItems.streamDataBlockedFlows?.count ?? 0, 1)
        XCTAssertEqual(
            pendingItems.streamDataBlocked,
            !pendingItems.streamDataBlockedFlows.isEmpty,
            "PendingItems.streamDataBlocked flag must mirror streamDataBlockedFlows deque emptiness"
        )
    }

    struct DatagramWriteOutcome {
        var thrownError: QUICError?
        var wroteFrame = false
        var stillQueued = 0
        var flowsToService = 0
        var datagramsWritten = 0
        var bytesWritten = 0
        var framedSize = 0
    }

    // Queues `queued` identical datagrams on a fresh flow, then writes into a packet sized
    // to hold exactly `roomFor` of them and fall one byte short of the next — what a
    // co-resident frame such as an ACK does to an otherwise exactly-sized datagram.
    // `usableDatagramSize` is a maximum payload and excludes the DATAGRAM frame header, so
    // every queued payload is sendable as far as the flow is concerned, except the one at
    // `oversizedAtIndex`, which is a byte beyond it.
    //
    // With `onFinalize`, each queued datagram is a frame whose finalizer runs it, which is how a
    // sender-supplied finalizer behaves.
    func writeDatagrams(
        queued: Int,
        roomFor: Int,
        oversizedAtIndex: Int? = nil,
        onFinalize: ((QUICConnection, MultiplexedFlowIdentifier) -> Void)? = nil
    ) -> DatagramWriteOutcome {
        let clock = TestClockContext("SendItemsTests")
        let connection = clock.onQueue {
            QUICConnection(context: clock.context)
        }
        let flowID = QUICDatagramFlowID(4)
        let contextID: UInt64 = 0
        let flowIdentifier = clock.onQueue { () -> MultiplexedFlowIdentifier in
            var flow = QUICDatagramFlow(parent: connection, inbound: true)
            flow.setup(datagramFlowID: flowID, contextID: contextID, logPrefixer: LogPrefixer())
            let flowIdentifier = flow.flowIdentifier
            connection.insertSecondaryFlow(flow, for: flowIdentifier)
            return flowIdentifier
        }
        defer {
            clock.onQueue {
                connection.fromExternal { eventContext in
                    if var flow = connection.removeSecondaryFlow(flowIdentifier) {
                        flow.upperSendQueue.finalizeAllFramesAsFailed()
                        flow.unregisterEventManager(in: &eventContext)
                    }
                }
                connection.destroyFromExternalTest()
            }
        }

        let payload = [UInt8](repeating: 0xAB, count: 256)
        connection.withSecondaryFlow(flowIdentifier) { (flow: inout QUICDatagramFlow) in
            flow.usableDatagramSize = payload.count
            for index in 0..<queued {
                let count = index == oversizedAtIndex ? payload.count + 1 : payload.count
                if let onFinalize {
                    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: count, alignment: 1)
                    buffer.initializeMemory(as: UInt8.self, repeating: 0xAB)
                    flow.upperSendQueue.add(
                        frame: Frame(
                            buffer: buffer,
                            finalizer: { buffer in
                                buffer.deallocate()
                                onFinalize(connection, flowIdentifier)
                            }
                        )
                    )
                } else {
                    flow.upperSendQueue.add(frame: Frame(copyBuffer: [UInt8](repeating: 0xAB, count: count)))
                }
            }
        }

        // The length field already covers the flow and context IDs alongside the payload.
        let length = FrameDatagram.length(
            dataLength: UInt64(payload.count),
            flowID: flowID,
            contextID: contextID
        )
        let framedSize =
            FrameType.datagram(hasLength: true).rawValue.variableLengthSize
            + length.variableLengthSize
            + Int(length)

        var packet = Frame(count: (roomFor + 1) * framedSize - 1)
        defer { packet.finalize(success: true) }
        let roomBeforeWriting = packet.unclaimedLength

        var pendingItems = PendingItems(packetNumberSpace: .applicationData)
        pendingItems.prependDatagramFlowToService(flowIdentifier)
        var transmittedItems = TransmittedItems()
        var availableCongestionWindow: UInt64 = 10000
        var shorthandFrames: [QUICShorthandFrame]? = nil

        var outcome = DatagramWriteOutcome()
        do {
            outcome.wroteFrame = try FrameDatagram.write(
                into: &packet,
                pendingItems: &pendingItems,
                connection: connection,
                availableCongestionWindow: &availableCongestionWindow,
                stats: &connection.stats,
                transmittedItems: &transmittedItems,
                shorthandFrames: &shorthandFrames
            )
        } catch {
            outcome.thrownError = error
        }

        connection.accessDatagramsToSend(flow: flowIdentifier) { outcome.stillQueued = $0.count }
        outcome.flowsToService = pendingItems.datagramFlowsToService.count
        outcome.datagramsWritten = connection.stats[.txDatagramFrameWithLength]
        outcome.bytesWritten = roomBeforeWriting - packet.unclaimedLength
        outcome.framedSize = framedSize
        return outcome
    }

    // A frame's finalizer is a closure the sender supplied. The write must not run it while the flow is
    // borrowed from the secondary flow table, or a finalizer that looks at the table overlaps the
    // borrow. Both ways a datagram is finished are covered: dropped for being too large, and written.
    func testDatagram_finalizersRunAfterTheFlowBorrowEnds() {
        final class Observations: @unchecked Sendable {
            var flowWasVisible = [Bool]()
        }
        let observations = Observations()

        let outcome = writeDatagrams(
            queued: 2,
            roomFor: 1,
            oversizedAtIndex: 0,
            onFinalize: { connection, flowIdentifier in
                // Looking a flow up is an access to the table that the write would be holding
                observations.flowWasVisible.append(connection.hasSecondaryFlow(flowIdentifier))
            }
        )

        XCTAssertNil(outcome.thrownError)
        XCTAssertTrue(outcome.wroteFrame)
        XCTAssertEqual(outcome.datagramsWritten, 1)
        // One finalizer for the datagram that was too large, one for the datagram that was written,
        // and each found the flow still in the table
        XCTAssertEqual(observations.flowWasVisible, [true, true])
    }

    func testDatagram_requeuedAndReportedFullWhenItDoesNotFit() {
        let outcome = writeDatagrams(queued: 1, roomFor: 0)

        guard case .frameWrite(.smallBuffer)? = outcome.thrownError else {
            return XCTFail(
                "A datagram that does not fit must report a full packet so the caller flushes it, "
                    + "got \(String(describing: outcome.thrownError))"
            )
        }
        // DATAGRAM frames are never retransmitted, so finalizing one as sent without
        // writing it to the wire loses it outright.
        XCTAssertEqual(outcome.stillQueued, 1, "The datagram that did not fit must stay queued")
        XCTAssertEqual(
            outcome.flowsToService,
            1,
            "The flow must stay scheduled so the requeued datagram is serviced again"
        )
    }

    func testDatagram_writtenDatagramIsReportedWhenALaterOneDoesNotFit() {
        let outcome = writeDatagrams(queued: 2, roomFor: 1)

        // The caller reads a throw as "no frame written", so a datagram that did fit has to
        // be reported by returning: throwing would leave it out of the packet's
        // ack-eliciting and in-flight-eligible accounting.
        XCTAssertNil(outcome.thrownError, "A datagram that fits must not report a full packet")
        XCTAssertTrue(outcome.wroteFrame, "The first datagram fits and must be reported as written")
        XCTAssertEqual(outcome.stillQueued, 1, "The datagram that did not fit must stay queued")
    }

    func testDatagram_oversizedDatagramIsDroppedWithoutBlockingLaterDatagrams() {
        // Three queued with room for all three, the middle one a byte over the flow's
        // maximum payload.
        let outcome = writeDatagrams(queued: 3, roomFor: 3, oversizedAtIndex: 1)

        // A datagram too large to ever fit is dropped rather than requeued, so it cannot
        // head-of-line block the flow: the datagram queued behind it is still written, and
        // the flow drains.
        XCTAssertNil(outcome.thrownError, "Dropping an oversized datagram is not a full packet")
        XCTAssertTrue(outcome.wroteFrame)
        XCTAssertEqual(outcome.datagramsWritten, 2, "Only the two sendable datagrams are written")
        XCTAssertEqual(
            outcome.bytesWritten,
            2 * outcome.framedSize,
            "The oversized datagram must contribute no bytes to the packet"
        )
        XCTAssertEqual(outcome.stillQueued, 0, "Nothing may be left queued behind the drop")
        XCTAssertEqual(outcome.flowsToService, 0, "The drained flow must be descheduled")
    }

    // MARK: - Connection-level flow control

    // Registers a stream holding `bytes` of unsent data, then writes `pendingItems` into one packet
    // while the connection has used up the peer's MAX_DATA. `configure` queues items once the stream
    // exists; `inspect` sees what the packet carried.
    func writeWhileDataBlocked(
        bytes: Int,
        configure: (inout PendingItems, MultiplexedFlowIdentifier) -> Void,
        inspect: (borrowing TransmittedItems, _ isAckEliciting: Bool) -> Void
    ) -> QUICError? {
        writeWhileDataBlocked(
            streamBytes: [bytes],
            configure: { pendingItems, flowIDs in configure(&pendingItems, flowIDs[0]) },
            inspect: inspect
        )
    }

    // As above, with one client bidirectional stream per entry of `streamBytes` (stream IDs 0, 4,
    // ...). `prepareStream` runs on each stream, with its index, before the connection takes it.
    func writeWhileDataBlocked(
        streamBytes: [Int],
        prepareStream: (inout QUICStreamInstance, Int) -> Void = { _, _ in },
        configure: (inout PendingItems, [MultiplexedFlowIdentifier]) -> Void,
        inspect: (borrowing TransmittedItems, _ isAckEliciting: Bool) -> Void
    ) -> QUICError? {
        let clock = TestClockContext("SendItemsTests")
        let connection = clock.onQueue {
            QUICConnection(context: clock.context)
        }
        let flowIDs = clock.onQueue { () -> [MultiplexedFlowIdentifier] in
            streamBytes.indices.map { index in
                var stream = QUICStreamInstance(parent: connection, inbound: false)
                stream.setup(streamID: QUICStreamID(UInt64(index) * 4)!, logPrefixer: LogPrefixer())
                stream.outboundStreamReady()
                stream.send.buffer.addSendData(
                    Frame(copyBuffer: [UInt8](repeating: 0xAB, count: streamBytes[index])),
                    isLast: false
                )
                prepareStream(&stream, index)
                let flowID = stream.flowIdentifier
                // The connection owns the stream from here on
                stream.destroyFromExternalTest()
                connection.insertFlow(stream, for: flowID)
                return flowID
            }
        }
        defer {
            clock.onQueue {
                for flowID in flowIDs {
                    if var stream = connection.removeFlow(flowID) {
                        stream.send.buffer.empty()
                    }
                }
                connection.destroyFromExternalTest()
            }
        }

        // Everything the peer allowed has been sent and DATA_BLOCKED has gone out
        XCTAssertEqual(connection.flowControlState.remainingOutboundBytesAllowed, 0)
        connection.hasSentDataBlocked = true

        var pendingItems = PendingItems(packetNumberSpace: .applicationData)
        configure(&pendingItems, flowIDs)

        var frame = Frame(count: 1200)
        defer { frame.finalize(success: true) }
        var transmittedItems = TransmittedItems()
        var isAckEliciting = false
        var isInFlightEligible = false
        var shorthandFrames: [QUICShorthandFrame]? = nil
        var thrownError: QUICError?
        // The packet builder borrows streams, which only the send path may do
        let wasActive = connection.deferredWork.claimSendPath()
        defer { connection.deferredWork.releaseSendPath(wasActive: wasActive) }
        do {
            try pendingItems.write(
                into: &frame,
                connection: connection,
                stats: &connection.stats,
                keyState: .phase0,
                transmittedItems: &transmittedItems,
                availableCongestionWindow: 10000,
                isAckEliciting: &isAckEliciting,
                isInFlightEligible: &isInFlightEligible,
                shorthandFrames: &shorthandFrames
            )
        } catch {
            thrownError = error
        }
        inspect(transmittedItems, isAckEliciting)
        return thrownError
    }

    // A stream that cannot send because of connection flow control must not keep the frames queued
    // after STREAM out of the packet. Otherwise RESET_STREAM waits for a MAX_DATA that a peer which
    // is not reading may never send.
    func testDataBlockedStreamDoesNotHoldBackResetStream() {
        var streamResets = 0
        let error = writeWhileDataBlocked(
            bytes: 100,
            configure: { pendingItems, flowID in
                pendingItems.streamsToService.append(flowID)
                pendingItems.stream = true
                pendingItems.addStreamReset(streamID: QUICStreamID(4), code: 0, finalSize: 0)
            },
            inspect: { transmittedItems, _ in
                streamResets = transmittedItems.streamResets?.count ?? 0
            }
        )
        XCTAssertNil(error, "RESET_STREAM fits, so the packet is not empty")
        XCTAssertEqual(streamResets, 1, "RESET_STREAM must be sent while the connection is data-blocked")
    }

    // Flow control limits the highest offset sent, which a retransmission does not raise. Holding
    // retransmissions back while blocked can deadlock: the peer cannot read past the lost data, so it
    // never consumes enough to send the MAX_DATA that would unblock us.
    func testDataBlockedConnectionStillRetransmitsStreamData() {
        var retransmittedLength: UInt64 = 0
        let error = writeWhileDataBlocked(
            bytes: 100,
            configure: { pendingItems, flowID in
                pendingItems.retransmitStreams.append(
                    TransmittedItems.SentStream(
                        flowID: flowID,
                        streamID: QUICStreamID(0),
                        offset: 0,
                        length: 100,
                        isFinal: false
                    )
                )
                pendingItems.stream = true
            },
            inspect: { transmittedItems, _ in
                for index in 0..<transmittedItems.sentStreams.count {
                    retransmittedLength += transmittedItems.sentStreams[index].length
                }
            }
        )
        XCTAssertNil(error)
        XCTAssertEqual(retransmittedLength, 100, "Lost stream data must be retransmitted while data-blocked")
    }

    // RFC 9000 Section 13.3: STREAM data is not retransmitted after RESET_STREAM. The reset empties
    // the send buffer, so a retransmission left queued for the reset stream cannot be written; it
    // must be dropped rather than stay at the front of the queue and hold up other streams.
    func testRetransmissionForResetStreamDoesNotHoldUpOtherStreams() {
        var sentStreamIDs: [UInt64] = []
        var retransmittedLength: UInt64 = 0
        let error = writeWhileDataBlocked(
            streamBytes: [100, 100],
            prepareStream: { stream, index in
                guard index == 0 else { return }
                // What handleStopWrite does when the application aborts a partially sent stream.
                // The receive side stays open, so the stream is still open.
                stream.send.buffer.empty()
                stream.sendState = .send
                stream.sendState = .resetSent
                stream.resetSent = true
            },
            configure: { pendingItems, flowIDs in
                for (index, flowID) in flowIDs.enumerated() {
                    pendingItems.retransmitStreams.append(
                        TransmittedItems.SentStream(
                            flowID: flowID,
                            streamID: QUICStreamID(UInt64(index) * 4)!,
                            offset: 0,
                            length: 100,
                            isFinal: false
                        )
                    )
                }
                pendingItems.stream = true
            },
            inspect: { transmittedItems, _ in
                for index in 0..<transmittedItems.sentStreams.count {
                    sentStreamIDs.append(transmittedItems.sentStreams[index].streamID.value)
                    retransmittedLength += transmittedItems.sentStreams[index].length
                }
            }
        )
        XCTAssertNil(error, "The live stream's retransmission fits, so the packet is not empty")
        XCTAssertEqual(sentStreamIDs, [4], "Only the live stream's data is retransmitted")
        XCTAssertEqual(retransmittedLength, 100)
    }

    // A stream that is dropped for lack of credit writes nothing, so a packet that otherwise only
    // carries an ACK must stay out of ack-eliciting and retransmission accounting.
    func testDataBlockedStreamAddsNothingToAnAckOnlyPacket() {
        var isAckEliciting = true
        var carriesStream = true
        var retransmissible = true
        let error = writeWhileDataBlocked(
            bytes: 100,
            configure: { pendingItems, flowID in
                pendingItems.setAckFrame(
                    .ack(frame: FrameAck(packetNumberSpace: .applicationData, largest: 10, delay: 0)),
                    ping: false
                )
                pendingItems.streamsToService.append(flowID)
                pendingItems.stream = true
            },
            inspect: { transmittedItems, ackEliciting in
                isAckEliciting = ackEliciting
                carriesStream = transmittedItems.stream
                retransmissible = transmittedItems.hasRetransmissibleItems
            }
        )
        XCTAssertNil(error)
        XCTAssertFalse(isAckEliciting, "A packet with only an ACK is not ack-eliciting")
        XCTAssertFalse(carriesStream)
        XCTAssertFalse(retransmissible)
    }

    // MARK: - CRYPTO retransmission

    // The client's first Initial (pn 0) carries the ClientHello, bytes 0..<208, and is lost. A PTO
    // sends the same bytes again in pn 1. The server acknowledges pn 1 only, and that ACK also
    // declares pn 0 lost. Its CRYPTO data must not be queued again: the server already has it, and
    // queuing it would make the client send an Initial with only ACK and PADDING in it. Bytes the
    // server has not acknowledged, 208..<308 here, must still be queued.
    func testLostCryptoAlreadyAcknowledgedInALaterPacketIsNotQueuedAgain() {
        let clock = TestClockContext("SendItemsTests")
        let connection = clock.onQueue {
            QUICConnection(context: clock.context)
        }
        let crypto = connection.crypto
        // `QUICCrypto.acknowledged` needs the parent connection, which is normally set at setup
        crypto.parentConnection = connection
        defer {
            clock.onQueue {
                crypto.initialOutboundData.empty()
                crypto.parentConnection = nil
                connection.destroyFromExternalTest()
            }
        }

        clock.onQueue {
            crypto.initialOutboundData.addSendData(
                Frame(copyBuffer: [UInt8](repeating: 0x16, count: 308)),
                isLast: false
            )
            // pn 1 is acknowledged
            crypto.acknowledged(offset: 0, length: 208, for: .initial)
        }
        XCTAssertEqual(crypto.storageOutboundStartOffset(for: .initial), 208)

        // pn 0 is declared lost
        var lostPacket = TransmittedItems()
        lostPacket.sendCrypto = true
        lostPacket.sentCrypto.append(TransmittedItems.SentCrypto(offset: 0, length: 208))
        lostPacket.sentCrypto.append(TransmittedItems.SentCrypto(offset: 208, length: 100))
        var pendingItems = PendingItems(packetNumberSpace: .initial)
        FrameCrypto.addToPendingItems(&pendingItems, from: lostPacket, connection: connection)

        XCTAssertEqual(pendingItems.retransmitCrypto.count, 1, "only the unacknowledged bytes are queued")
        if !pendingItems.retransmitCrypto.isEmpty {
            XCTAssertEqual(pendingItems.retransmitCrypto[0].offset, 208)
            XCTAssertEqual(pendingItems.retransmitCrypto[0].length, 100)
        }
        XCTAssertTrue(pendingItems.sendCrypto)

        // Once the rest is acknowledged too, losing the packet again queues nothing to send
        clock.onQueue {
            crypto.acknowledged(offset: 208, length: 100, for: .initial)
        }
        var nothingPending = PendingItems(packetNumberSpace: .initial)
        FrameCrypto.addToPendingItems(&nothingPending, from: lostPacket, connection: connection)
        XCTAssertTrue(nothingPending.retransmitCrypto.isEmpty)
        XCTAssertFalse(nothingPending.sendCrypto)
        XCTAssertFalse(nothingPending.hasPendingItems, "nothing is left to trigger a send")
    }

    // pn 0 carries CRYPTO bytes 0..<1150. pn 2 sends them again with 12 bytes less room, so it
    // carries 0..<1138, and 1138..<1150 is queued for the next packet. The peer acknowledges pn 2,
    // and that ACK also declares pn 0 lost. Only bytes 1138..<1150 of pn 0's range must be queued,
    // and since they are already queued, the queue must hold them once.
    func testLostCryptoRangeAcrossTheAcknowledgedOffsetIsTrimmed() {
        let clock = TestClockContext("SendItemsTests")
        let connection = clock.onQueue {
            QUICConnection(context: clock.context)
        }
        let crypto = connection.crypto
        // `QUICCrypto.acknowledged` needs the parent connection, which is normally set at setup
        crypto.parentConnection = connection
        defer {
            clock.onQueue {
                crypto.initialOutboundData.empty()
                crypto.parentConnection = nil
                connection.destroyFromExternalTest()
            }
        }

        clock.onQueue {
            crypto.initialOutboundData.addSendData(
                Frame(copyBuffer: [UInt8](repeating: 0x16, count: 1500)),
                isLast: false
            )
            // pn 2 is acknowledged
            crypto.acknowledged(offset: 0, length: 1138, for: .initial)
        }
        XCTAssertEqual(crypto.storageOutboundStartOffset(for: .initial), 1138)

        // The bytes that did not fit in pn 2 are waiting to be sent
        var pendingItems = PendingItems(packetNumberSpace: .initial)
        pendingItems.retransmitCrypto.append(TransmittedItems.SentCrypto(offset: 1138, length: 12))

        // pn 0 is declared lost
        var lostPacket = TransmittedItems()
        lostPacket.sendCrypto = true
        lostPacket.sentCrypto.append(TransmittedItems.SentCrypto(offset: 0, length: 1150))
        FrameCrypto.addToPendingItems(&pendingItems, from: lostPacket, connection: connection)

        XCTAssertEqual(pendingItems.retransmitCrypto.count, 1)
        if !pendingItems.retransmitCrypto.isEmpty {
            XCTAssertEqual(pendingItems.retransmitCrypto[0].offset, 1138)
            XCTAssertEqual(pendingItems.retransmitCrypto[0].length, 12)
        }
        XCTAssertTrue(pendingItems.sendCrypto)
    }

    // pn 0 carries CRYPTO bytes 0..<1150, is declared lost, and the whole range is queued again.
    // Before the next send, an ACK covers bytes 0..<1138, which another packet also carried. The
    // next send must carry bytes 1138..<1150 rather than drop the range as already acknowledged.
    func testQueuedCryptoRangeAcrossTheAcknowledgedOffsetIsTrimmedWhenWritten() {
        let clock = TestClockContext("SendItemsTests")
        let connection = clock.onQueue {
            QUICConnection(context: clock.context)
        }
        let crypto = connection.crypto
        // `QUICCrypto.acknowledged` needs the parent connection, which is normally set at setup
        crypto.parentConnection = connection
        defer {
            clock.onQueue {
                crypto.initialOutboundData.empty()
                crypto.parentConnection = nil
                connection.destroyFromExternalTest()
            }
        }

        clock.onQueue {
            crypto.initialOutboundData.addSendData(
                Frame(copyBuffer: [UInt8](repeating: 0x16, count: 1500)),
                isLast: false
            )
            // All of it has been sent once, so only the queued range can be written
            crypto.incrementOutboundOffset(for: .initial, by: 1500)
        }

        var pendingItems = PendingItems(packetNumberSpace: .initial)
        pendingItems.retransmitCrypto.append(TransmittedItems.SentCrypto(offset: 0, length: 1150))
        pendingItems.sendCrypto = true

        clock.onQueue {
            crypto.acknowledged(offset: 0, length: 1138, for: .initial)
        }
        XCTAssertEqual(crypto.storageOutboundStartOffset(for: .initial), 1138)

        var frame = Frame(count: 1200)
        defer { frame.finalize(success: true) }
        var shorthandFrames: [QUICShorthandFrame]? = nil
        clock.onQueue {
            do {
                try FrameCrypto.write(
                    into: &frame,
                    pendingItems: &pendingItems,
                    connection: connection,
                    stats: &connection.stats,
                    shorthandFrames: &shorthandFrames
                )
            } catch {
                XCTFail("CRYPTO write failed: \(error)")
            }
        }

        XCTAssertTrue(pendingItems.retransmitCrypto.isEmpty)
        XCTAssertFalse(pendingItems.transmittedCrypto.isEmpty, "a CRYPTO frame was written")
        for index in 0..<pendingItems.transmittedCrypto.count {
            XCTAssertEqual(pendingItems.transmittedCrypto[index].offset, 1138)
            XCTAssertEqual(pendingItems.transmittedCrypto[index].length, 12)
        }
    }

}

#endif
