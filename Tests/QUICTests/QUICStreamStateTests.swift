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

/// Runs `body` with a stream that has been set up, on a connection built outside a protocol stack.
@available(Network 0.1.0, *)
func withTestStream(_ body: (inout QUICStreamInstance) -> Void) {
    let connection = NetworkContext.implicitContext.onQueue {
        QUICConnection(context: NetworkContext.implicitContext)
    }
    connection.context.onQueue {
        var stream = QUICStreamInstance(parent: connection, inbound: false)
        stream.setup(streamID: QUICStreamID(0), logPrefixer: LogPrefixer("[QUICStreamStateTests]"))
        body(&stream)
        // Nothing else hands the stream's and the connection's event states back.
        stream.destroyFromExternalTest()
        connection.destroyFromExternalTest()
    }
}

@available(Network 0.1.0, *)
final class QUICSendStreamStateTests: XCTestCase {
    func testDefaultInitializedState() {
        let state = QUICSendStreamState()
        XCTAssertEqual(state, .invalid)
    }

    func checkAllowedStateTransitions(from: QUICSendStreamState, to: QUICSendStreamState) -> Bool {
        let allowedTransitions: [(from: QUICSendStreamState, to: QUICSendStreamState)] = [
            (from: .invalid, to: .ready),
            (from: .ready, to: .send),
            (from: .ready, to: .resetSent),
            (from: .send, to: .dataSent),
            (from: .send, to: .resetSent),
            (from: .dataSent, to: .resetSent),
            (from: .dataSent, to: .dataReceived),
            (from: .resetSent, to: .resetReceived),
            (from: .dataReceived, to: .resetSent),
        ]
        // If the combination (from state, to state) is the allowed list, then the result should be true, otherwise false
        for (allowedStartState, allowedDestinationState) in allowedTransitions {
            if allowedStartState == from && allowedDestinationState == to {
                return true
            }
        }
        return false
    }

    func testValidStateChanges() {
        // Check all state transition combinations
        for startState in QUICSendStreamState.allCases {
            for destinationState in QUICSendStreamState.allCases {
                let state = QUICSendStreamState(state: startState)
                let result = state.canTransition(to: destinationState)
                let expected = checkAllowedStateTransitions(from: startState, to: destinationState)

                XCTAssertEqual(
                    result,
                    expected,
                    "Check state transition from \(startState) to \(destinationState)"
                )
            }
        }
    }

    func testChangingState() {
        withTestStream { stream in
            for newState in QUICSendStreamState.allCases {
                // Currently there are not restrictions for how states can change
                // The disallowed state changes only cause log messages
                stream.sendState = newState
                XCTAssertEqual(stream.sendState, newState)
            }
        }
    }
}

@available(Network 0.1.0, *)
final class QUICReceiveStreamStateTests: XCTestCase {
    func testDefaultInitialState() {
        let state = QUICReceiveStreamState()
        XCTAssertEqual(state, .invalid)
    }

    func checkAllowedStateTransitions(
        from: QUICReceiveStreamState,
        to: QUICReceiveStreamState
    ) -> Bool {
        let allowedTransitions: [(QUICReceiveStreamState, QUICReceiveStreamState)] = [
            (from: .invalid, to: .receive),
            (from: .receive, to: .sizeKnown),
            (from: .receive, to: .resetReceived),
            (from: .sizeKnown, to: .dataReceived),
            (from: .sizeKnown, to: .resetReceived),
            (from: .dataReceived, to: .dataRead),
            (from: .dataReceived, to: .resetReceived),
            (from: .resetReceived, to: .dataReceived),
            (from: .resetReceived, to: .resetRead),
        ]
        // If the combination (from state, to state) is the allowed list, then the result should be true, otherwise false
        for (allowedStartState, allowedDestinationState) in allowedTransitions {
            if allowedStartState == from && allowedDestinationState == to {
                return true
            }
        }
        return false
    }

    func testValidStateChanges() {
        for startState in QUICReceiveStreamState.allCases {
            for destinationState in QUICReceiveStreamState.allCases {
                let state = QUICReceiveStreamState(state: startState)
                let result = state.canTransition(to: destinationState)
                let expected = checkAllowedStateTransitions(from: startState, to: destinationState)

                XCTAssertEqual(
                    result,
                    expected,
                    "Check state transition from \(startState) to \(destinationState)"
                )
            }
        }
    }

    func testChangingState() {
        withTestStream { stream in
            for newState in QUICReceiveStreamState.allCases {
                // Currently there are not restrictions for how states can change
                // The disallowed state changes only cause log messages
                stream.receiveState = newState
                XCTAssertEqual(stream.receiveState, newState)
            }
        }
    }
}

/// What a stream hands up for the bytes it received: only the FIN marks a frame complete, however the frames
/// arrived.
@available(Network 0.1.0, *)
final class QUICReceiveStateDequeueTests: XCTestCase {
    private let log = NetworkLoggerState("[QUICReceiveStateDequeueTests]")
    private let unreadLimit: UInt64 = 1 << 20

    /// A frame of stream bytes that keeps the marks of the packet it came in, which a datagram sets complete.
    private func packetFrame(_ bytes: [UInt8], marked: Bool = true) -> Frame {
        var frame = Frame(copyBuffer: bytes)
        frame.metadataComplete = marked
        frame.connectionComplete = marked
        return frame
    }

    private func append(
        _ receive: inout QUICReceiveState,
        _ frame: consuming Frame,
        offset: Int,
        fin: Bool = false
    ) {
        // The frame is consumed here rather than inside the assertion's autoclosure, which cannot consume a capture
        let result = receive.tryAppend(
            frame: frame,
            offset: offset,
            fin: fin,
            maximumUnreadInboundBytesAllowed: unreadLimit
        )
        XCTAssertNotNil(result)
    }

    private func marks(
        of frames: borrowing FrameArray
    ) -> [(length: Int, metadataComplete: Bool, connectionComplete: Bool)] {
        var result: [(length: Int, metadataComplete: Bool, connectionComplete: Bool)] = []
        frames.iterateImmutableFrames { frame in
            result.append((frame.unclaimedLength, frame.metadataComplete, frame.connectionComplete))
            return true
        }
        return result
    }

    /// Frames that still carry a packet's marks come up unmarked when no FIN has arrived.
    func testBytesWithoutFINAreNotMarkedComplete() {
        var receive = QUICReceiveState()
        var markedFIN = false
        append(&receive, packetFrame([1, 2, 3]), offset: 0)
        append(&receive, packetFrame([4, 5]), offset: 3)

        guard var frames = receive.dequeueReassembled(markedFIN: &markedFIN, log: log) else {
            return XCTFail("Nothing was available to dequeue")
        }
        let received = marks(of: frames)
        XCTAssertEqual(received.map(\.length), [3, 2])
        XCTAssertEqual(received.map(\.metadataComplete), [false, false])
        XCTAssertEqual(received.map(\.connectionComplete), [false, false])
        XCTAssertFalse(markedFIN)
        frames.finalizeAllFramesAsFailed()
    }

    /// The FIN marks the last frame, and the frames before it stay unmarked.
    func testFINMarksOnlyTheLastFrame() {
        var receive = QUICReceiveState()
        var markedFIN = false
        append(&receive, packetFrame([1, 2, 3]), offset: 0)
        append(&receive, packetFrame([4, 5]), offset: 3, fin: true)

        guard var frames = receive.dequeueReassembled(markedFIN: &markedFIN, log: log) else {
            return XCTFail("Nothing was available to dequeue")
        }
        let received = marks(of: frames)
        XCTAssertEqual(received.map(\.length), [3, 2])
        XCTAssertEqual(received.map(\.metadataComplete), [false, true])
        XCTAssertEqual(received.map(\.connectionComplete), [false, true])
        XCTAssertTrue(markedFIN)
        frames.finalizeAllFramesAsFailed()
    }

    /// A FIN that arrives in a frame of its own marks that empty frame, after the bytes were handed up unmarked.
    func testFINInSeparateFrameMarksTheEmptyFrame() {
        var receive = QUICReceiveState()
        var markedFIN = false
        append(&receive, packetFrame([1, 2, 3]), offset: 0)
        guard var first = receive.dequeueReassembled(markedFIN: &markedFIN, log: log) else {
            return XCTFail("Nothing was available to dequeue")
        }
        XCTAssertEqual(marks(of: first).map(\.connectionComplete), [false])
        XCTAssertFalse(markedFIN)
        first.finalizeAllFramesAsFailed()

        append(&receive, packetFrame([], marked: false), offset: 3, fin: true)
        guard var last = receive.dequeueReassembled(markedFIN: &markedFIN, log: log) else {
            return XCTFail("Nothing was available to dequeue")
        }
        let received = marks(of: last)
        XCTAssertEqual(received.map(\.length), [0])
        XCTAssertEqual(received.map(\.metadataComplete), [true])
        XCTAssertEqual(received.map(\.connectionComplete), [true])
        XCTAssertTrue(markedFIN)
        last.finalizeAllFramesAsFailed()
    }

    /// Bytes that fill a gap are reassembled in order, and only the frame that holds the FIN is marked.
    func testOutOfOrderBytesAreMarkedOnlyAtTheFIN() {
        var receive = QUICReceiveState()
        var markedFIN = false
        append(&receive, packetFrame([4, 5, 6]), offset: 3, fin: true)
        append(&receive, packetFrame([1, 2, 3]), offset: 0)

        guard var frames = receive.dequeueReassembled(markedFIN: &markedFIN, log: log) else {
            return XCTFail("Nothing was available to dequeue")
        }
        let received = marks(of: frames)
        XCTAssertEqual(received.map(\.length), [3, 3])
        XCTAssertEqual(received.map(\.connectionComplete), [false, true])
        XCTAssertEqual(received.map(\.metadataComplete), [false, true])
        frames.finalizeAllFramesAsFailed()
    }

    /// Once the FIN has been handed up, a later empty entry for it is not marked a second time.
    func testFINIsMarkedOnce() {
        var receive = QUICReceiveState()
        var markedFIN = true
        append(&receive, packetFrame([1, 2], marked: false), offset: 0, fin: true)

        guard var frames = receive.dequeueReassembled(markedFIN: &markedFIN, log: log) else {
            return XCTFail("Nothing was available to dequeue")
        }
        let received = marks(of: frames)
        XCTAssertEqual(received.map(\.length), [2])
        XCTAssertEqual(received.map(\.metadataComplete), [false])
        XCTAssertEqual(received.map(\.connectionComplete), [false])
        frames.finalizeAllFramesAsFailed()
    }
}

#endif
