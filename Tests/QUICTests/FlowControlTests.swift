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

@available(Network 0.1.0, *)
private let flowControlLogPrefixer = LogPrefixer("[FlowControlTests]")

@available(Network 0.1.0, *)
final class FlowControlTests: XCTestCase {
    func testOutboundFlowControl() {
        let logPrefixer = LogPrefixer("[FlowControlTests]")
        let clock = TestClockContext("test context")
        let connection = clock.onQueue {
            QUICConnection(context: clock.context)
        }
        defer { clock.onQueue { connection.destroyFromExternalTest() } }
        clock.onQueue {
            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(
                streamID: QUICStreamID(0),
                logPrefixer: logPrefixer
            )

            let unsetMaxStreamDataSize = stream.maximumStreamDataSize
            XCTAssertEqual(unsetMaxStreamDataSize, Int.max)

            stream.updateOutboundFlowControlCredit(connection: connection)

            // Initial size is initial MSS * 10
            let initialMaxStreamDataSize = stream.maximumStreamDataSize
            XCTAssertEqual(initialMaxStreamDataSize, 1200 * 10)

            var updated = stream.updateOutboundMaxData(to: 40000)
            XCTAssertTrue(updated)

            updated = connection.updateOutboundMaxData(to: 100000)
            XCTAssertTrue(updated)

            stream.updateFlowControlWithEnqueuedBytesToSend(8000, connection: connection)
            stream.updateFlowControlWithSentBytes(3000, connection: connection)

            stream.updateOutboundFlowControlCredit(connection: connection)

            // Check that pending outbound data is accounted for
            let updatedMaxStreamDataSize = stream.maximumStreamDataSize
            XCTAssertEqual(updatedMaxStreamDataSize, 1200 * 10 - (8000 - 3000))
        }
    }

    func testInboundFlowControl() {
        let logPrefixer = LogPrefixer("[FlowControlTests]")
        let clock = TestClockContext("test context")
        let connection = clock.onQueue {
            QUICConnection(context: clock.context)
        }
        defer { clock.onQueue { connection.destroyFromExternalTest() } }
        clock.onQueue {
            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(
                streamID: QUICStreamID(0),
                logPrefixer: logPrefixer
            )
            var newPath = QUICPath.makeFromExternalTest(parent: connection)

            newPath.mss = 1200
            connection.installCurrentPath(newPath)

            stream.receiveState = .receive

            stream.sendInboundFlowControlCreditIfNeeded(connection: connection)
            let initialReceiveSpace: UInt64 = 2 * 1024 * 1024

            var inboundMaxData = stream.flowControlState.inboundMaxData
            var maxUnreadInbound = stream.flowControlState.maximumUnreadInboundBytesAllowed
            XCTAssertEqual(maxUnreadInbound, initialReceiveSpace)

            stream.updateFlowControlWithTotalInOrderInboundBytesRead(1_500_000, connection: connection)
            stream.updateFlowControlWithInboundBytesDelivered(1_500_000, connection: connection)

            stream.sendInboundFlowControlCreditIfNeeded(connection: connection)

            inboundMaxData = stream.flowControlState.inboundMaxData
            maxUnreadInbound = stream.flowControlState.maximumUnreadInboundBytesAllowed
            XCTAssertEqual(inboundMaxData, initialReceiveSpace + 1_500_000)
            XCTAssertEqual(maxUnreadInbound, initialReceiveSpace)

            connection.currentPathID = nil
        }
    }

    /// Runs `body` on the test clock with a connection, an outbound stream and a path whose
    /// maximum segment size is `maximumSegmentSize`.
    private func withOutboundStream(
        maximumSegmentSize: Int = 1200,
        _ body: (_ connection: QUICConnection, _ stream: inout QUICStreamInstance, _ pathID: MultiplexingPathIdentifier)
            -> Void
    ) {
        let logPrefixer = LogPrefixer("[FlowControlTests]")
        let clock = TestClockContext("test context")
        let connection = clock.onQueue {
            QUICConnection(context: clock.context)
        }
        defer { clock.onQueue { connection.destroyFromExternalTest() } }

        clock.onQueue {
            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }

            stream.setup(
                streamID: QUICStreamID(0),
                logPrefixer: logPrefixer
            )
            var path = QUICPath.makeFromExternalTest(parent: connection)
            defer {
                connection.currentPathID = nil
            }

            path.mss = maximumSegmentSize
            path.initialMSS = maximumSegmentSize
            path.resetCongestionControl()
            let pathID = connection.installCurrentPath(path)

            body(connection, &stream, pathID)
        }
    }

    func testOutboundRoomIsTargetMinusPendingBytes() {
        withOutboundStream { connection, stream, pathID in
            XCTAssertTrue(stream.updateOutboundMaxData(to: 8_000_000))
            XCTAssertTrue(connection.updateOutboundMaxData(to: 8_000_000))

            let window = Int(connection.testPath(pathID) { $0.congestionControlAvailableCongestionWindow })
            XCTAssertGreaterThan(window, 0, "An open window is what makes the room continuous")
            let minimumTarget = Int(FlowControlGlobals.sendQueueFactor) * connection.testPath(pathID) { $0.mss }
            let target = window + minimumTarget

            // The room must shrink by exactly the bytes enqueued, including across the minimum
            // target of pending bytes; otherwise a writer sees the room jump to zero.
            var pending = 0
            for nextPending in [0, minimumTarget - 1, minimumTarget, minimumTarget + 1, target - 1, target] {
                stream.updateFlowControlWithEnqueuedBytesToSend(UInt64(nextPending - pending), connection: connection)
                pending = nextPending
                stream.updateOutboundFlowControlCredit(connection: connection)
                XCTAssertEqual(stream.maximumStreamDataSize, target - pending, "pending bytes: \(pending)")
            }

            // Beyond the target there is no room, and sending the bytes restores it.
            stream.updateFlowControlWithEnqueuedBytesToSend(5000, connection: connection)
            stream.updateOutboundFlowControlCredit(connection: connection)
            XCTAssertEqual(stream.maximumStreamDataSize, 0)
            stream.updateFlowControlWithSentBytes(5000 + 1, connection: connection)
            stream.updateOutboundFlowControlCredit(connection: connection)
            XCTAssertEqual(stream.maximumStreamDataSize, 1)
        }
    }

    func testOutboundRoomIsLimitedByPeerFlowControl() {
        withOutboundStream { connection, stream, pathID in
            let window = Int(connection.testPath(pathID) { $0.congestionControlAvailableCongestionWindow })
            XCTAssertGreaterThan(window, 3000, "The window must not be what limits the room here")
            let minimumTarget = Int(FlowControlGlobals.sendQueueFactor) * connection.testPath(pathID) { $0.mss }

            // The connection may send 500 more bytes and the stream a lot more, so the connection's
            // limit plus the minimum target is the room.
            XCTAssertTrue(stream.updateOutboundMaxData(to: 8_000_000))
            XCTAssertTrue(connection.updateOutboundMaxData(to: 500))
            stream.updateOutboundFlowControlCredit(connection: connection)
            XCTAssertEqual(stream.maximumStreamDataSize, 500 + minimumTarget)

            // A stream limited to 3000 more bytes gets that limit plus the minimum target once the
            // connection's limit is the looser one.
            XCTAssertTrue(connection.updateOutboundMaxData(to: 8_000_000))
            var limitedStream = QUICStreamInstance(parent: connection, inbound: false)
            defer { limitedStream.destroyFromExternalTest() }

            limitedStream.setup(
                streamID: QUICStreamID(4),
                logPrefixer: LogPrefixer("[FlowControlTests]")
            )
            XCTAssertTrue(limitedStream.updateOutboundMaxData(to: 3000))
            limitedStream.updateOutboundFlowControlCredit(connection: connection)
            XCTAssertEqual(limitedStream.maximumStreamDataSize, 3000 + minimumTarget)
        }
    }

    func testOutboundRoomIsZeroWhilePeerLimitIsBelowBytesSent() {
        withOutboundStream { connection, stream, _ in
            XCTAssertTrue(stream.updateOutboundMaxData(to: 8_000_000))
            XCTAssertTrue(connection.updateOutboundMaxData(to: 8_000_000))
            stream.updateFlowControlWithEnqueuedBytesToSend(2000, connection: connection)
            stream.updateFlowControlWithSentBytes(2000, connection: connection)
            // A new transport parameter set can lower the limit, as when early data is rejected.
            stream.flowControlState.initializeMaxDataValues(remoteMaxData: 1000, localMaxData: 0)
            stream.updateOutboundFlowControlCredit(connection: connection)
            XCTAssertEqual(
                stream.maximumStreamDataSize,
                0,
                "A stream whose peer limit is below the bytes it sent must not keep an earlier room"
            )
        }
    }

    func testOutboundTargetIsCappedAtQueueLimit() {
        // A level nothing limits must not overflow when the headroom is added, and must stop at the
        // limit; otherwise a writer could queue without bound.
        XCTAssertEqual(
            FlowControlState.outboundTarget(
                allowedBytes: .max,
                headroom: 12_000,
                guaranteedQueueLength: 12_000,
                queueLimit: 50 * 1024
            ),
            50 * 1024
        )
    }

    func testOutboundTargetAddsHeadroomToAllowedBytes() {
        XCTAssertEqual(
            FlowControlState.outboundTarget(
                allowedBytes: 10_000,
                headroom: 12_000,
                guaranteedQueueLength: 12_000,
                queueLimit: 50 * 1024
            ),
            22_000
        )
    }

    func testOutboundTargetIsNeverBelowGuaranteedQueueLength() {
        // The headroom alone does not lift the target to the guarantee; otherwise a writer could
        // be held back for less than the guarantee.
        XCTAssertEqual(
            FlowControlState.outboundTarget(
                allowedBytes: 1000,
                headroom: 2000,
                guaranteedQueueLength: 12_000,
                queueLimit: 50 * 1024
            ),
            12_000
        )
    }

    func testGuaranteedQueueLengthWinsOverSmallerConfiguredQueueLimit() {
        // A configured limit below the guarantee must not shrink the room below it; otherwise a
        // writer could be held back for less than a few packets.
        var state = FlowControlState(isStream: true)
        state.initializeMaxDataValues(remoteMaxData: 8_000_000, localMaxData: 0)
        XCTAssertEqual(
            state.outboundRoomAvailable(
                congestionWindow: nil,
                headroom: 12_000,
                guaranteedQueueLength: 12_000,
                configuredQueueLimit: 1000
            ),
            12_000
        )
    }

    func testStreamThatCanNeverSendAgainDoesNotAwaitOutboundRoom() {
        withOutboundStream { connection, stream, _ in
            stream.writeClosed = true
            connection.awaitOutboundRoom(of: &stream)
            XCTAssertTrue(
                connection.streamsAwaitingOutboundRoom.isEmpty,
                "A write-closed stream has no room to wait for"
            )

            stream.writeClosed = false
            stream.closed = true
            connection.awaitOutboundRoom(of: &stream)
            XCTAssertTrue(connection.streamsAwaitingOutboundRoom.isEmpty, "A closed stream has no room to wait for")
            stream.closed = false

            connection.awaitOutboundRoom(of: &stream)
            XCTAssertFalse(
                connection.streamsAwaitingOutboundRoom.isEmpty,
                "A stream that can send must be remembered"
            )
        }
    }

    func testClosingTheConnectionForgetsStreamsAwaitingOutboundRoom() {
        withOutboundStream { connection, stream, _ in
            connection.awaitOutboundRoom(of: &stream)
            XCTAssertFalse(connection.streamsAwaitingOutboundRoom.isEmpty)

            connection.fromExternal { eventContext in
                connection.close(sendCloseFrame: false, in: &eventContext)
            }

            // A stream woken after the connection has closed would be told about room it can
            // never use.
            XCTAssertTrue(connection.streamsAwaitingOutboundRoom.isEmpty)
        }
    }

    func testSendPermitReopensAfterDrainWithoutMaxStreamData() {
        let logPrefixer = LogPrefixer("[FlowControlTests]")
        let selected = TestClockContext("test context")
        let context = selected.context
        context.activate()

        // Run on the context queue: reopening the permit delivers an upper-layer
        // event, which asserts it is running in-context.
        let done = XCTestExpectation(description: "permit reopen check complete")
        context.async {
            let connection = QUICConnection(context: context)
            var stream = QUICStreamInstance(parent: connection, inbound: false)
            stream.setup(
                streamID: QUICStreamID(0),
                logPrefixer: logPrefixer
            )

            // Ample peer credit at both levels, so this is not peer flow control
            _ = stream.updateOutboundMaxData(to: 8_000_000)
            _ = connection.updateOutboundMaxData(to: 8_000_000)

            // One 16 KB buffer exceeds the 10 * MSS (12,000 B) watermark, so the
            // permit latches to 0
            stream.updateFlowControlWithEnqueuedBytesToSend(16_384, connection: connection)
            stream.updateOutboundFlowControlCredit(connection: connection)
            XCTAssertEqual(stream.maximumStreamDataSize, 0)
            connection.fromExternal { eventContext in
                XCTAssertEqual(try? stream.getOutboundStreamDataRoomAvailable(in: &eventContext), 0)
            }

            // Send the bytes to drain the backlog, with no MAX_STREAM_DATA arriving.
            stream.updateFlowControlWithSentBytes(16_384, connection: connection)

            // Draining reopens the permit without an inbound MAX_STREAM_DATA. The room is
            // computed when the application asks for it.
            stream.updateOutboundFlowControlCredit(connection: connection)
            XCTAssertGreaterThan(stream.maximumStreamDataSize, 0)
            connection.fromExternal { eventContext in
                XCTAssertGreaterThan(
                    (try? stream.getOutboundStreamDataRoomAvailable(in: &eventContext)) ?? 0,
                    0
                )
            }

            stream.destroyFromExternalTest()
            connection.destroyFromExternalTest()
            done.fulfill()
        }
        // Nothing else runs the queue on a mock clock. The wait must still pass: otherwise a body that
        // never ran would skip its assertions and the test would pass on nothing.
        selected.manual?.run()
        XCTAssertEqual(
            XCTWaiter.wait(for: [done], timeout: selected.manual == nil ? 5.0 : 0),
            .completed
        )
    }

    func testDuplicateResetStreamOverflow() {
        let logPrefixer = LogPrefixer("[FlowControlTests]")
        let clock = TestClockContext("test context")
        let connection = clock.onQueue {
            QUICConnection(context: clock.context)
        }
        defer { clock.onQueue { connection.destroyFromExternalTest() } }
        clock.onQueue {
            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(
                streamID: QUICStreamID(0),
                logPrefixer: logPrefixer
            )

            // Baseline: both counters start at 0.
            XCTAssertEqual(stream.flowControlState.totalInOrderInboundBytesRead, 0)
            XCTAssertEqual(
                connection.flowControlState.totalInOrderInboundBytesRead,
                0
            )

            let finalSize = UInt64(4_611_686_018_427_387_903)

            // Loop 5 times to add a very large size to the flow control, without
            // updating the stream. The parsing of reset stream guards against this
            // but we also check here to ensure that the connection value doesn't overflow.
            for _ in 1...5 {
                stream.updateFlowControlWithTotalInOrderInboundBytesRead(
                    finalSize,
                    connection: connection,
                    updateStream: false,
                    updateConnection: true
                )
            }

            XCTAssertEqual(connection.flowControlState.totalInOrderInboundBytesRead, finalSize * 4)
        }
    }

    // MARK: Credit for inbound bytes the application never reads

    // Builds a connection with a single inbound stream that has already
    // received `byteCount` bytes, sitting unread in the upper receive queue.
    // The stream and connection each advertise `window` bytes of credit.
    private func makeStreamWithUnreadInboundBytes(
        byteCount: Int,
        window: UInt64,
        connection: QUICConnection,
        in eventContext: inout NetworkContext.EventContext
    ) -> QUICStreamInstance {
        let logPrefixer = LogPrefixer("[FlowControlTests]")
        var path = QUICPath(parent: connection, in: &eventContext)
        path.mss = 1200
        // The connection owns its paths, and tearing it down is what retires this one's event state.
        connection.installCurrentPath(path)
        connection.flowControlState.initializeMaxDataValues(
            remoteMaxData: window,
            localMaxData: window
        )

        var stream = QUICStreamInstance(parent: connection, inbound: true, in: &eventContext)
        stream.setup(streamID: QUICStreamID(0), logPrefixer: logPrefixer)
        stream.flowControlState.initializeMaxDataValues(
            remoteMaxData: window,
            localMaxData: window
        )
        stream.receiveState = .receive

        _ = stream.processIncomingStream(
            connection: connection,
            frame: FrameStreamReceived(
                id: QUICStreamID(0),
                offset: 0,
                data: [UInt8](repeating: 0x41, count: byteCount),
                isFinal: false
            ),
            in: &eventContext
        )

        // Move the bytes out of the reassembly queue and into the upper receive
        // queue, which is what the datapath does before the application reads.
        if let frames = stream.dequeueReassembledData(connection: connection) {
            try? stream.addToUpperReceiveQueue(frames)
        }
        return stream
    }

    // When the application reads the bytes, MAX_DATA advances past them: the
    // credit consumed by those bytes is returned to the peer. This is the
    // baseline that the "dropped" cases below are compared against.
    func testInboundCreditReturnedWhenApplicationReadsBytes() {
        let byteCount = 4000
        let window: UInt64 = 100_000
        let context = NetworkContext(identifier: "test context")
        context.activate()

        let done = XCTestExpectation(description: "read-all accounting complete")
        context.async {
            let connection = QUICConnection(context: context)
            var stream = connection.fromExternal {
                (eventContext: inout NetworkContext.EventContext) -> QUICStreamInstance in
                self.makeStreamWithUnreadInboundBytes(
                    byteCount: byteCount,
                    window: window,
                    connection: connection,
                    in: &eventContext
                )
            }

            // The application reads every byte.
            stream.deliveredInboundBytes(consumedLength: byteCount, connection: connection)
            stream.upperReceiveQueue.finalizeAllFramesAsFailed()

            XCTAssertEqual(
                connection.flowControlState.totalInOrderInboundBytesRead,
                UInt64(byteCount),
                "Connection should account for all in-order bytes that were read"
            )
            // MAX_DATA is anchored on the bytes delivered to the application, so
            // reading the data must push the advertised limit beyond them.
            XCTAssertGreaterThan(
                connection.flowControlState.inboundMaxData,
                UInt64(byteCount),
                "MAX_DATA should move past bytes the application has consumed"
            )
            connection.currentPathID = nil
            stream.destroyFromExternalTest()
            connection.destroyFromExternalTest()
            done.fulfill()
        }
        wait(for: [done], timeout: 5.0)
    }

    // The application closes the read side while inbound bytes are still buffered
    // and unread. Those bytes consumed receive window when they arrived, so
    // closing must return their credit; otherwise QUIC never gets it back and the
    // usable window shrinks for the rest of the connection.
    func testInboundCreditReturnedWhenUnreadBytesDroppedOnClose() {
        let byteCount = 4000
        let window: UInt64 = 100_000
        let context = NetworkContext(identifier: "test context")
        context.activate()

        let done = XCTestExpectation(description: "drop accounting complete")
        context.async {
            let connection = QUICConnection(context: context)
            var stream = connection.fromExternal {
                (eventContext: inout NetworkContext.EventContext) -> QUICStreamInstance in
                self.makeStreamWithUnreadInboundBytes(
                    byteCount: byteCount,
                    window: window,
                    connection: connection,
                    in: &eventContext
                )
            }
            XCTAssertEqual(
                stream.upperReceiveQueue.unclaimedLength,
                byteCount,
                "Bytes should be pending in the upper receive queue, unread"
            )
            let maxDataBeforeClose = connection.flowControlState.inboundMaxData

            // The application closes the read side without reading anything.
            connection.fromExternal { _ in
                connection.handleStopRead(for: &stream)
            }
            stream.readClosed = true

            // Closing the read side discards those buffered bytes, so their
            // credit must be returned immediately rather than waiting for the
            // peer's RESET_STREAM: the application is never going to read them.
            XCTAssertEqual(
                connection.flowControlState.totalInOrderInboundBytesRead,
                UInt64(byteCount),
                "Connection must account for inbound bytes dropped without being read"
            )
            XCTAssertEqual(
                stream.upperReceiveQueue.unclaimedLength,
                0,
                "Discarded frames should be released from the upper receive queue"
            )
            // MAX_DATA is anchored on consumed bytes, so it must now advance past
            // the discarded ones, handing the credit back to the peer.
            XCTAssertGreaterThan(
                connection.flowControlState.inboundMaxData,
                maxDataBeforeClose,
                "MAX_DATA must advance so the discarded bytes' credit is returned"
            )
            XCTAssertGreaterThan(
                connection.flowControlState.inboundMaxData,
                UInt64(byteCount),
                "MAX_DATA must move past the bytes that were dropped"
            )
            connection.currentPathID = nil
            stream.destroyFromExternalTest()
            connection.destroyFromExternalTest()
            done.fulfill()
        }
        wait(for: [done], timeout: 5.0)
    }

    // A stream torn down before its final size is known becomes a zombie. When
    // the final size finally arrives, the bytes that were in flight but never
    // read must be credited at the connection level.
    func testInboundCreditReturnedForZombieStreamFinalSize() {
        let context = NetworkContext(identifier: "test context")
        context.activate()

        let done = XCTestExpectation(description: "zombie accounting complete")
        context.async {
            let connection = QUICConnection(context: context)
            connection.flowControlState.initializeMaxDataValues(
                remoteMaxData: 100_000,
                localMaxData: 100_000
            )
            var zombies = QUICStreamZombieList()
            let streamID: QUICStreamID = QUICStreamID(0)

            // 4000 bytes had arrived when the application tore the stream down
            // unread; the peer later reports the stream really ended at 6000,
            // so 2000 further bytes were in flight and will never be read.
            let lastSize: UInt64 = 4000
            let finalSize: UInt64 = 6000

            connection.fromExternal { _ in
                zombies.append(
                    logIDString: "[FlowControlTests]",
                    streamID: streamID,
                    lastSize: lastSize,
                    localMaxStreamData: 100_000
                )
            }
            XCTAssertNotNil(zombies.find(streamID: streamID))
            XCTAssertEqual(connection.flowControlState.totalInOrderInboundBytesRead, 0)

            connection.fromExternal { eventContext in
                zombies.finalSizeReceived(
                    logIDString: "[FlowControlTests]",
                    streamID: streamID,
                    finalSize: finalSize,
                    connection: connection,
                    in: &eventContext
                )
            }

            // The gap between the last size we saw and the final size is the
            // set of bytes that were dropped, and must be credited back.
            XCTAssertEqual(
                connection.flowControlState.totalInOrderInboundBytesRead,
                finalSize - lastSize - 1,
                "Connection must credit the in-flight bytes a zombie stream never delivered"
            )
            XCTAssertNil(
                zombies.find(streamID: streamID),
                "Zombie should be retired once its final size is known"
            )
            connection.currentPathID = nil
            connection.destroyFromExternalTest()
            done.fulfill()
        }
        wait(for: [done], timeout: 5.0)
    }

    // MARK: Receiving stream data against the local limits

    /// Runs `body` on the test clock with a connection that is connected, has a path with a
    /// 1200-byte MSS, and allows the peer `localMaxData` bytes. Connected matters: a connection
    /// only decides to send MAX_DATA once it is connected.
    private func withConnectedConnection(
        localMaxData: UInt64 = UInt64(FlowControlGlobals.shared.initialMaxData),
        _ body: (TestClockContext, QUICConnection, inout NetworkContext.EventContext) -> Void
    ) {
        let clock = TestClockContext("FlowControlTests")
        let connection = clock.onQueue {
            QUICConnection(context: clock.context)
        }
        defer {
            clock.onQueue {
                connection.currentPathID = nil
                connection.destroyFromExternalTest()
            }
        }
        clock.onQueue {
            connection.fromExternal { eventContext in
                var path = QUICPath(parent: connection, in: &eventContext)
                path.mss = 1200
                connection.installCurrentPath(path)
                connection.flowControlState.initializeMaxDataValues(
                    remoteMaxData: UInt64(FlowControlGlobals.shared.initialMaxData),
                    localMaxData: localMaxData
                )
                connection.moveToConnectedFromExternalTest()
                XCTAssertEqual(connection.state, .connected)
                body(clock, connection, &eventContext)
            }
        }
    }

    /// A stream the peer opened, ready to receive, that allows the peer `localMaxStreamData` bytes.
    private func makeInboundStream(
        _ streamID: UInt32,
        localMaxStreamData: UInt64 = UInt64(FlowControlGlobals.shared.initialMaxBidirectionalStreamLocalData),
        connection: QUICConnection,
        in eventContext: inout NetworkContext.EventContext
    ) -> QUICStreamInstance {
        var stream = QUICStreamInstance(parent: connection, inbound: true, in: &eventContext)
        stream.setup(streamID: QUICStreamID(streamID), logPrefixer: flowControlLogPrefixer)
        stream.flowControlState.initializeMaxDataValues(
            remoteMaxData: UInt64(FlowControlGlobals.shared.initialMaxBidirectionalStreamRemoteData),
            localMaxData: localMaxStreamData
        )
        stream.receiveState = .receive
        return stream
    }

    /// Hands the stream a STREAM frame carrying bytes `offset..<(offset + length)`, and returns
    /// whether the stream accepted it.
    @discardableResult
    private func receive(
        _ stream: inout QUICStreamInstance,
        offset: Int,
        length: Int,
        fin: Bool = false,
        connection: QUICConnection,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        stream.processIncomingStream(
            connection: connection,
            frame: FrameStreamReceived(
                id: stream.streamID!,
                offset: UInt64(offset),
                data: testPatternBytes(offset..<(offset + length)),
                isFinal: fin
            ),
            in: &eventContext
        )
    }

    /// Moves every in-order byte the stream holds to the application and returns those bytes,
    /// as the datapath and an application read do together. With `read`, the application reads
    /// them, which is what returns their flow control credit.
    @discardableResult
    private func deliver(
        _ stream: inout QUICStreamInstance,
        read: Bool = true,
        connection: QUICConnection
    ) -> [UInt8] {
        connection.pendingReassemblyDequeue.remove(&stream)
        guard var frames = stream.dequeueReassembledData(connection: connection) else { return [] }
        var bytes: [UInt8] = []
        frames.iterateMutableFrames { (frame: inout Frame) -> Bool in
            var buffer = [UInt8]()
            let length = frame.unclaimedLength
            if length > 0 {
                _ = Deserializer.deserialize(&frame, claim: false) { read throws(DeserializationError) in
                    try read.buffer(&buffer, length: length)
                }
            }
            bytes += buffer
            frame.finalize(success: true)
            return true
        }
        if read {
            stream.deliveredInboundBytes(consumedLength: bytes.count, connection: connection)
        }
        return bytes
    }

    private func release(
        _ stream: inout QUICStreamInstance,
        connection: QUICConnection,
        in eventContext: inout NetworkContext.EventContext
    ) {
        connection.pendingReassemblyDequeue.remove(&stream)
        stream.upperReceiveQueue.finalizeAllFramesAsFailed()
        stream.releaseResources()
        stream.unregisterEventManager(in: &eventContext)
    }

    // MARK: Connection credit

    // The peer sends 1000 bytes with FIN on each of 77 streams, and the application reads each
    // stream to the end. No stream ever needs MAX_STREAM_DATA, as each ends well within its limit,
    // but the connection allows 153000 bytes and must send MAX_DATA once more than half of that
    // has been read: after the 77th stream, not the 76th.
    func testConnectionCreditIsSentWhenOnlyFinishedStreamsHaveBeenRead() {
        let localMaxData: UInt64 = 153_000
        withConnectedConnection(localMaxData: localMaxData) { _, connection, eventContext in
            for index in 0..<77 {
                var stream = makeInboundStream(UInt32(index * 4), connection: connection, in: &eventContext)
                XCTAssertTrue(
                    receive(&stream, offset: 0, length: 1000, fin: true, connection: connection, in: &eventContext)
                )
                XCTAssertEqual(deliver(&stream, connection: connection).count, 1000)
                release(&stream, connection: connection, in: &eventContext)

                XCTAssertTrue(
                    connection.applicationPendingItems.maxStreamDataFlows.isEmpty,
                    "A stream that has received its FIN never needs MAX_STREAM_DATA (stream \(index))"
                )
                if index < 76 {
                    XCTAssertFalse(
                        connection.applicationPendingItems.maxData,
                        "\((index + 1) * 1000) bytes read is not more than half of \(localMaxData)"
                    )
                    XCTAssertEqual(connection.flowControlState.inboundMaxData, localMaxData)
                }
            }

            XCTAssertTrue(connection.applicationPendingItems.maxData, "77000 bytes read is more than half of 153000")
            XCTAssertEqual(
                connection.flowControlState.inboundMaxData,
                77_000 + connection.flowControlState.maximumUnreadInboundBytesAllowed
            )
            XCTAssertNil(connection.closeError)
        }
    }

    // MARK: Final size

    // The peer sends stream 0 with two gaps, then a zero-length FIN at offset 14029 beyond them,
    // and then retransmits, some of it data the stream already has. The final size must be
    // established at 14029 without an error, the application must be able to read the 11074 bytes
    // that are contiguous, and once the last gap is filled the stream must have received all
    // 14029 bytes.
    func testFinalSizeBeyondAGapIsKeptWhileRetransmissionsFillTheGap() {
        withConnectedConnection { _, connection, eventContext in
            var stream = makeInboundStream(0, connection: connection, in: &eventContext)
            defer { release(&stream, connection: connection, in: &eventContext) }

            let firstFlight = [(0, 472), (472, 1178), (1650, 1178), (2828, 1178), (7540, 1178), (8718, 1178)]
            for (offset, length) in firstFlight {
                XCTAssertTrue(
                    receive(&stream, offset: offset, length: length, connection: connection, in: &eventContext)
                )
            }
            XCTAssertTrue(
                receive(&stream, offset: 14029, length: 0, fin: true, connection: connection, in: &eventContext)
            )
            XCTAssertEqual(stream.finalSize, 14029)
            XCTAssertEqual(stream.receiveState, .sizeKnown)

            let retransmissions = [
                (0, 472), (472, 1178), (1650, 1178), (4006, 1178), (5184, 1178), (6362, 1178), (9896, 1178),
            ]
            for (offset, length) in retransmissions {
                XCTAssertTrue(
                    receive(&stream, offset: offset, length: length, connection: connection, in: &eventContext)
                )
            }
            XCTAssertNil(connection.closeError)
            XCTAssertEqual(stream.finalSize, 14029)
            XCTAssertEqual(stream.receiveState, .sizeKnown, "Bytes 11074..<14029 are still missing")
            XCTAssertEqual(deliver(&stream, connection: connection), testPatternBytes(0..<11074))

            XCTAssertTrue(receive(&stream, offset: 11074, length: 2955, connection: connection, in: &eventContext))
            XCTAssertNil(connection.closeError)
            XCTAssertEqual(stream.receiveState, .dataReceived)
            XCTAssertEqual(deliver(&stream, connection: connection), testPatternBytes(11074..<14029))
        }
    }

    // A zero-length STREAM frame with FIN at offset 100 arrives before the 100 bytes at offset 0. The FIN
    // alone sets the final size to 100 and moves the receive side to Size Known with nothing readable; once
    // the bytes arrive, the receive side is in Data Recvd and all 100 bytes are delivered with FIN.
    func testEmptyFinAheadOfDataIsDeliveredWithTheData() {
        withConnectedConnection { _, connection, eventContext in
            var stream = makeInboundStream(0, connection: connection, in: &eventContext)
            defer { release(&stream, connection: connection, in: &eventContext) }

            XCTAssertTrue(
                receive(&stream, offset: 100, length: 0, fin: true, connection: connection, in: &eventContext)
            )
            XCTAssertEqual(stream.finalSize, 100)
            XCTAssertEqual(stream.receiveState, .sizeKnown)
            XCTAssertEqual(deliver(&stream, connection: connection), [], "Nothing is readable before offset 0")

            XCTAssertTrue(receive(&stream, offset: 0, length: 100, connection: connection, in: &eventContext))
            XCTAssertEqual(stream.receiveState, .dataReceived)
            XCTAssertEqual(deliver(&stream, connection: connection), testPatternBytes(0..<100))
            XCTAssertTrue(stream.markedInboundFINOnFrame, "The FIN must be delivered with the bytes")
            XCTAssertNil(connection.closeError)
        }
    }

    // MARK: When credit is sent

    // The peer sends 1000, then 2000, then 3000 bytes on stream 0, and the application reads each
    // batch as it arrives. Reading must not send MAX_STREAM_DATA or MAX_DATA each time: the
    // receiver sends credit only once more than half of the advertised window has been read, and
    // 6000 bytes is far from half of the default 2 MiB stream window.
    func testSmallApplicationReadsDoNotSendCredit() {
        withConnectedConnection { _, connection, eventContext in
            var stream = makeInboundStream(0, connection: connection, in: &eventContext)
            defer { release(&stream, connection: connection, in: &eventContext) }
            let streamMaxData = stream.flowControlState.inboundMaxData
            let connectionMaxData = connection.flowControlState.inboundMaxData

            let batches: [[(Int, Int)]] = [
                [(0, 1000)], [(1000, 1000), (2000, 1000)], [(3000, 1000), (4000, 1000), (5000, 1000)],
            ]
            var readOffset = 0
            for batch in batches {
                for (offset, length) in batch {
                    XCTAssertTrue(
                        receive(&stream, offset: offset, length: length, connection: connection, in: &eventContext)
                    )
                }
                let bytes = deliver(&stream, connection: connection)
                XCTAssertEqual(bytes, testPatternBytes(readOffset..<(readOffset + bytes.count)))
                readOffset += bytes.count

                XCTAssertTrue(
                    connection.applicationPendingItems.maxStreamDataFlows.isEmpty,
                    "after reading \(readOffset) bytes"
                )
                XCTAssertFalse(connection.applicationPendingItems.maxData, "after reading \(readOffset) bytes")
            }
            XCTAssertEqual(readOffset, 6000)
            XCTAssertEqual(stream.flowControlState.inboundMaxData, streamMaxData)
            XCTAssertEqual(connection.flowControlState.inboundMaxData, connectionMaxData)

            // Reading past half of the stream window is what sends MAX_STREAM_DATA.
            let pastHalf = Int(streamMaxData / 2) + 1
            XCTAssertTrue(receive(&stream, offset: 6000, length: pastHalf, connection: connection, in: &eventContext))
            XCTAssertEqual(deliver(&stream, connection: connection).count, pastHalf)
            XCTAssertEqual(connection.applicationPendingItems.maxStreamDataFlows.first, stream.flowIdentifier)
            XCTAssertGreaterThan(stream.flowControlState.inboundMaxData, streamMaxData)
        }
    }

    // The peer sends about 51 KiB on stream 0, two packets at a time, 30 ms apart, including a
    // retransmission of data already received and a gap. The application never reads. The
    // receiver must not send MAX_STREAM_DATA or MAX_DATA for data that only arrived: nothing was
    // read, and with the default 2 MiB window this rate is far too low to grow it.
    func testUnreadDataArrivingOverManyRoundTripsDoesNotSendCredit() {
        withConnectedConnection { clock, connection, eventContext in
            var stream = makeInboundStream(0, connection: connection, in: &eventContext)
            defer { release(&stream, connection: connection, in: &eventContext) }
            let streamMaxData = stream.flowControlState.inboundMaxData
            let streamWindow = stream.flowControlState.maximumUnreadInboundBytesAllowed
            let connectionMaxData = connection.flowControlState.inboundMaxData

            var segments: [(Int, Int)] = [(0, 1166), (1166, 1165)]
            var offset = 2331
            for length in [1165, 1165, 1165, 1165, 9, 1165] + Array(repeating: 1165, count: 8) {
                segments.append((offset, length))
                offset += length
            }
            for _ in 0..<8 {
                segments.append((offset, 1163))
                offset += 1163
            }
            segments += [(26789, 1163), (27952, 837), (26789, 1163), (27952, 837)]
            offset = 30789
            for _ in 0..<18 {
                segments.append((offset, 1163))
                offset += 1163
            }

            for (index, (segmentOffset, length)) in segments.enumerated() {
                if index % 2 == 0 {
                    clock.manual?.scheduler.advanceTime(by: .milliseconds(30))
                }
                XCTAssertTrue(
                    receive(&stream, offset: segmentOffset, length: length, connection: connection, in: &eventContext)
                )
            }

            XCTAssertNil(connection.closeError)
            XCTAssertEqual(stream.lastReceivedOffset, 51722)
            XCTAssertTrue(connection.applicationPendingItems.maxStreamDataFlows.isEmpty)
            XCTAssertFalse(connection.applicationPendingItems.maxData)
            XCTAssertEqual(stream.flowControlState.inboundMaxData, streamMaxData)
            XCTAssertEqual(stream.flowControlState.maximumUnreadInboundBytesAllowed, streamWindow)
            XCTAssertEqual(connection.flowControlState.inboundMaxData, connectionMaxData)
        }
    }

    // MARK: Final size of a zombie stream

    /// The application tore down client stream 4 before the peer sent anything on it, so stream 4 is
    /// a zombie with nothing received. The peer then reports `finalSize` for it, either with a
    /// STREAM frame carrying FIN or with a RESET_STREAM; both reach the zombie the same way.
    private func zombieReceivesFinalSize(
        _ finalSize: UInt64,
        connection: QUICConnection,
        in eventContext: inout NetworkContext.EventContext
    ) {
        var zombies = QUICStreamZombieList()
        let streamID = QUICStreamID(UInt32(4))
        zombies.append(
            logIDString: "[FlowControlTests]",
            streamID: streamID,
            lastSize: 0,
            localMaxStreamData: UInt64(FlowControlGlobals.shared.initialMaxBidirectionalStreamLocalData)
        )
        zombies.finalSizeReceived(
            logIDString: "[FlowControlTests]",
            streamID: streamID,
            finalSize: finalSize,
            connection: connection,
            in: &eventContext
        )
        XCTAssertNil(zombies.find(streamID: streamID), "The final size retires the zombie")
    }

    // The connection allows the peer 1024 bytes. A zombie stream receives a FIN with a final size
    // of 1000, bytes the application will never read. They must count against the connection
    // limit without an error, and the connection must send MAX_DATA right away to return their
    // credit.
    func testFinOnZombieStreamSendsMaxData() {
        withConnectedConnection(localMaxData: 1024) { _, connection, eventContext in
            zombieReceivesFinalSize(1000, connection: connection, in: &eventContext)
            XCTAssertNil(connection.closeError)
            XCTAssertTrue(connection.applicationPendingItems.maxData)
            XCTAssertGreaterThan(connection.flowControlState.inboundMaxData, 1024)
            XCTAssertGreaterThan(connection.flowControlState.totalInOrderInboundBytesRead, 0)
        }
    }

    // The connection allows the peer 102400 bytes. A zombie stream receives a RESET_STREAM with a
    // final size of 100000. The bytes must count against the connection limit without an error,
    // and the connection must send MAX_DATA right away to return their credit.
    func testResetStreamOnZombieStreamSendsMaxData() {
        withConnectedConnection(localMaxData: 102_400) { _, connection, eventContext in
            zombieReceivesFinalSize(100_000, connection: connection, in: &eventContext)
            XCTAssertNil(connection.closeError)
            XCTAssertTrue(connection.applicationPendingItems.maxData)
            XCTAssertGreaterThan(connection.flowControlState.inboundMaxData, 102_400)
            XCTAssertGreaterThan(connection.flowControlState.totalInOrderInboundBytesRead, 0)
        }
    }

    // A zombie stream receives a RESET_STREAM with a final size of 100000000, more than the
    // connection allows the peer. The connection must close with FLOW_CONTROL_ERROR.
    func testResetStreamOnZombieStreamBeyondConnectionLimitClosesWithFlowControlError() {
        withConnectedConnection { _, connection, eventContext in
            XCTAssertLessThan(connection.flowControlState.inboundMaxData, 100_000_000)
            zombieReceivesFinalSize(100_000_000, connection: connection, in: &eventContext)
            XCTAssertEqual(connection.closeError?.code, QUICTransportError(.flowControlError, "").code)
            XCTAssertEqual(connection.closeError?.reason, "exceeded flow control limits")
            XCTAssertTrue(connection.state.isTerminal)
        }
    }
}

#endif
