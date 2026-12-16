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

@available(Network 0.1.0, *)
let connectionIDRotationTestsLogPrefixer: LogPrefixer = LogPrefixer("[ConnectionIDRotationTests]")

@available(Network 0.1.0, *)
final class ConnectionIDRotationTests: XCTestCase {
    var connection: QUICConnection!

    override func setUp() {
        connection = NetworkContext.implicitContext.onQueue {
            QUICConnection(context: .implicitContext)
        }

        let expectation = XCTestExpectation()
        connection.context.async {
            try? self.connection.setup(remote: nil, local: nil, parameters: nil, path: nil)
            self.connection.recovery = Recovery(logPrefixer: connectionIDRotationTestsLogPrefixer)
            self.connection.recovery.connection = self.connection
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    override func tearDown() {
        self.connection.currentPathID = nil
        // The paths built by `makePath` outlive the test body, and destroying the connection releases them.
        self.connection.context.onQueue {
            self.connection.destroyFromExternalTest()
        }
    }

    // Builds a path with `dcid` assigned and registered in `remoteCIDs`, so it mirrors an active
    // path using that CID. Processing NEW_CONNECTION_ID frames doesn't send anything, so the path
    // needs no lower protocol. The path is registered in the connection's paths so `tearDown`
    // releases it.
    private func makePath(dcid: QUICConnectionID, sequenceNumber: UInt64, used: Bool) -> MultiplexingPathIdentifier {
        // Every caller builds its paths from inside `context.async`, so this runs on the context.
        var path = QUICPath.makeFromExternalTest(parent: self.connection)
        path.set(interface: nil, priority: 1, isInitial: true)  // -> .routeEstablished
        connection.fromExternal { eventContext in
            path.assignDCID(dcid, in: &eventContext)  // -> .cidAssigned (open for sending)
        }
        try? connection.remoteCIDs.insert(
            sequenceNumber: sequenceNumber,
            connectionID: dcid,
            token: QUICStatelessResetToken(),
            used: used
        )
        return connection.addTestPath(path)
    }

    // A RETIRE_CONNECTION_ID frame only leaves the queue once it is sent, and nothing is sent
    // here. A peer that keeps supplying NEW_CONNECTION_ID frames below its own Retire Prior To
    // gets one queued per frame, so the connection has to close once the queue reaches twice the
    // active connection ID limit instead of letting it grow with the peer's frame count.
    func testRetireConnectionIDQueueIsCapped() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let oldCID = QUICConnectionID([0xA1, 0xA2, 0xA3, 0xA4])!
            let newCID = QUICConnectionID([0xB1, 0xB2, 0xB3, 0xB4])!

            let path = self.makePath(dcid: oldCID, sequenceNumber: 0, used: true)
            self.connection.currentPathID = path

            let retireLimit = 2 * self.connection.remoteCIDs.activeConnectionIDLimit
            let frameCount = UInt64(4 * retireLimit)

            let maxQueued = self.connection.fromExternal { eventContext in
                // Raise the retire threshold above every sequence number sent below.
                let rotation = FrameNewConnectionID(
                    sequence: frameCount + 1,
                    retirePriorToSequence: frameCount + 1,
                    connectionID: newCID,
                    statelessResetToken: QUICStatelessResetToken()
                )
                _ = self.connection.processNewConnectionIDFrame(rotation, in: &eventContext)

                var maxQueued = 0
                for sequence in 1...frameCount {
                    let frame = FrameNewConnectionID(
                        sequence: sequence,
                        retirePriorToSequence: 0,
                        connectionID: QUICConnectionID([0xC0, UInt8(sequence >> 8), UInt8(sequence & 0xFF)])!,
                        statelessResetToken: QUICStatelessResetToken()
                    )
                    guard self.connection.processNewConnectionIDFrame(frame, in: &eventContext) else {
                        break
                    }
                    maxQueued = max(
                        maxQueued,
                        self.connection.withPendingItemsForKeyState { $0.retireConnectionIDs.count }
                    )
                }
                return maxQueued
            }

            XCTAssertEqual(
                self.connection.closeError?.code,
                QUICTransportError.QUICTransportErrorCode.connectionIDLimitError.rawValue,
                "Connection should close with CONNECTION_ID_LIMIT_ERROR once the queue reaches the limit"
            )
            // The check runs before a frame queues anything, so the frame that arrives with the
            // queue at the limit closes the connection instead of being queued.
            XCTAssertEqual(
                maxQueued,
                retireLimit,
                "Queue should stop growing at the limit"
            )

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // Queues `count` RETIRE_CONNECTION_ID frames: one for the DCID in use, retired by a frame that
    // raises Retire Prior To to `threshold`, and one for each later frame below `threshold`.
    private func queueRetireConnectionIDs(
        count: Int,
        threshold: UInt64,
        in eventContext: inout NetworkContext.EventContext
    ) {
        let rotation = FrameNewConnectionID(
            sequence: threshold,
            retirePriorToSequence: threshold,
            connectionID: QUICConnectionID([0xB1, 0xB2, 0xB3, 0xB4])!,
            statelessResetToken: QUICStatelessResetToken()
        )
        _ = connection.processNewConnectionIDFrame(rotation, in: &eventContext)
        for sequence in 1..<UInt64(count) {
            let frame = FrameNewConnectionID(
                sequence: sequence,
                retirePriorToSequence: 0,
                connectionID: QUICConnectionID([0xC0, UInt8(sequence)])!,
                statelessResetToken: QUICStatelessResetToken()
            )
            _ = connection.processNewConnectionIDFrame(frame, in: &eventContext)
        }
    }

    // With the queue at the limit, a NEW_CONNECTION_ID frame that retires nothing adds nothing
    // to it, so it has to be accepted instead of closing the connection.
    func testFrameRetiringNothingIsAcceptedAtRetireLimit() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let oldCID = QUICConnectionID([0xA1, 0xA2, 0xA3, 0xA4])!
            let path = self.makePath(dcid: oldCID, sequenceNumber: 0, used: true)
            self.connection.currentPathID = path

            let retireLimit = 2 * self.connection.remoteCIDs.activeConnectionIDLimit
            let threshold = UInt64(retireLimit) + 1

            let accepted = self.connection.fromExternal { eventContext in
                self.queueRetireConnectionIDs(count: retireLimit, threshold: threshold, in: &eventContext)
                let frame = FrameNewConnectionID(
                    sequence: threshold + 1,
                    retirePriorToSequence: threshold,
                    connectionID: QUICConnectionID([0xD1, 0xD2, 0xD3, 0xD4])!,
                    statelessResetToken: QUICStatelessResetToken()
                )
                return self.connection.processNewConnectionIDFrame(frame, in: &eventContext)
            }

            XCTAssertTrue(accepted, "A frame that retires nothing should be accepted")
            XCTAssertNil(self.connection.closeError, "Connection should stay open")
            XCTAssertEqual(
                self.connection.withPendingItemsForKeyState { $0.retireConnectionIDs.count },
                retireLimit,
                "Queue should stay at the limit"
            )

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // With the queue one below the limit, a NEW_CONNECTION_ID frame that retires two connection
    // IDs would take it past the limit, so the connection has to close before queueing either.
    func testFrameRetiringSeveralCannotOvershootRetireLimit() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let oldCID = QUICConnectionID([0xA1, 0xA2, 0xA3, 0xA4])!
            let path = self.makePath(dcid: oldCID, sequenceNumber: 0, used: true)
            self.connection.currentPathID = path

            let retireLimit = 2 * self.connection.remoteCIDs.activeConnectionIDLimit
            let threshold = UInt64(retireLimit) + 1

            let accepted = self.connection.fromExternal { eventContext in
                self.queueRetireConnectionIDs(count: retireLimit - 1, threshold: threshold, in: &eventContext)
                // A second active connection ID, next to the one the rotation frame supplied.
                let second = FrameNewConnectionID(
                    sequence: threshold + 1,
                    retirePriorToSequence: threshold,
                    connectionID: QUICConnectionID([0xD1, 0xD2, 0xD3, 0xD4])!,
                    statelessResetToken: QUICStatelessResetToken()
                )
                _ = self.connection.processNewConnectionIDFrame(second, in: &eventContext)
                let retiringBoth = FrameNewConnectionID(
                    sequence: threshold + 3,
                    retirePriorToSequence: threshold + 2,
                    connectionID: QUICConnectionID([0xE1, 0xE2, 0xE3, 0xE4])!,
                    statelessResetToken: QUICStatelessResetToken()
                )
                return self.connection.processNewConnectionIDFrame(retiringBoth, in: &eventContext)
            }

            XCTAssertFalse(accepted, "A frame that would take the queue past the limit should be rejected")
            XCTAssertEqual(
                self.connection.closeError?.code,
                QUICTransportError.QUICTransportErrorCode.connectionIDLimitError.rawValue,
                "Connection should close with CONNECTION_ID_LIMIT_ERROR"
            )
            // Closing drops the queue, so check the connection IDs the frame would have retired.
            XCTAssertEqual(
                self.connection.remoteCIDs.count,
                2,
                "Connection should close before retiring any connection ID"
            )

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // The peer issues seq 1-3, but loss drops those NEW_CONNECTION_ID frames, so remoteCIDs holds
    // only the in-use seq 0 when the rotation frame (seq=4, retirePriorTo=1) arrives. Retiring
    // seq 0 leaves only the CID carried by that frame, so the path has to move to it instead of
    // the connection closing for lack of a DCID.
    func testStarvedPoolRotationUsesReplacementFromSameFrame() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let oldCID = QUICConnectionID([0xA1, 0xA2, 0xA3, 0xA4])!
            let newCID = QUICConnectionID([0xB1, 0xB2, 0xB3, 0xB4])!

            let path = self.makePath(dcid: oldCID, sequenceNumber: 0, used: true)
            self.connection.currentPathID = path

            XCTAssertEqual(
                self.connection.remoteCIDs.count,
                1,
                "Pool should start starved down to just the in-use CID"
            )

            let frame = FrameNewConnectionID(
                sequence: 4,
                retirePriorToSequence: 1,
                connectionID: newCID,
                statelessResetToken: QUICStatelessResetToken()
            )
            self.connection.fromExternal { eventContext in
                _ = self.connection.processNewConnectionIDFrame(frame, in: &eventContext)
            }

            XCTAssertNil(
                self.connection.closeError,
                "Connection fatally closed instead of using the CID its own frame supplied"
            )
            XCTAssertEqual(
                self.connection.withCurrentPath { (path: inout QUICPath) in path.dcid } ?? nil,
                newCID,
                "Path should be re-pointed to the new CID"
            )
            XCTAssertEqual(
                self.connection.remoteCIDs.count,
                1,
                "Pool should hold exactly the new CID after rotation"
            )

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // Sends NEW_CONNECTION_ID frames from sequence 1 until `remoteCIDs` is full, and returns them
    // so a test can send them again.
    private func fillRemoteCIDsToLimit(in eventContext: inout NetworkContext.EventContext) -> [FrameNewConnectionID] {
        var frames: [FrameNewConnectionID] = []
        var sequence: UInt64 = 1
        while connection.remoteCIDs.count < connection.remoteCIDs.activeConnectionIDLimit {
            let frame = FrameNewConnectionID(
                sequence: sequence,
                retirePriorToSequence: 0,
                connectionID: QUICConnectionID([0xC0, UInt8(sequence)])!,
                statelessResetToken: QUICStatelessResetToken()
            )
            XCTAssertTrue(connection.processNewConnectionIDFrame(frame, in: &eventContext))
            frames.append(frame)
            sequence += 1
        }
        return frames
    }

    // RFC 9000, Section 5.1.1: a NEW_CONNECTION_ID that takes the active CIDs past our limit closes
    // the connection with CONNECTION_ID_LIMIT_ERROR, instead of the CID being silently dropped.
    func testNewConnectionIDOverLimitCloses() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let path = self.makePath(dcid: QUICConnectionID([0xA1, 0xA2, 0xA3, 0xA4])!, sequenceNumber: 0, used: true)
            self.connection.currentPathID = path

            let accepted = self.connection.fromExternal { eventContext in
                let frames = self.fillRemoteCIDsToLimit(in: &eventContext)
                // Resending a CID that is already active adds nothing, so it is accepted at the limit.
                for frame in frames {
                    XCTAssertTrue(self.connection.processNewConnectionIDFrame(frame, in: &eventContext))
                }
                XCTAssertNil(self.connection.closeError)
                let excess = FrameNewConnectionID(
                    sequence: UInt64(frames.count + 1),
                    retirePriorToSequence: 0,
                    connectionID: QUICConnectionID([0xD1, 0xD2, 0xD3, 0xD4])!,
                    statelessResetToken: QUICStatelessResetToken()
                )
                return self.connection.processNewConnectionIDFrame(excess, in: &eventContext)
            }

            XCTAssertFalse(accepted)
            XCTAssertEqual(
                self.connection.closeError?.code,
                QUICTransportError.QUICTransportErrorCode.connectionIDLimitError.rawValue,
                "Connection should close with CONNECTION_ID_LIMIT_ERROR"
            )

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // At the limit, a frame is still accepted if its Retire Prior To frees room for its own CID.
    func testNewConnectionIDRetiringToMakeRoomIsAcceptedAtLimit() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let path = self.makePath(dcid: QUICConnectionID([0xA1, 0xA2, 0xA3, 0xA4])!, sequenceNumber: 0, used: true)
            self.connection.currentPathID = path

            let accepted = self.connection.fromExternal { eventContext in
                let frames = self.fillRemoteCIDsToLimit(in: &eventContext)
                let rotation = FrameNewConnectionID(
                    sequence: UInt64(frames.count + 1),
                    retirePriorToSequence: 1,
                    connectionID: QUICConnectionID([0xD1, 0xD2, 0xD3, 0xD4])!,
                    statelessResetToken: QUICStatelessResetToken()
                )
                return self.connection.processNewConnectionIDFrame(rotation, in: &eventContext)
            }

            XCTAssertTrue(accepted)
            XCTAssertNil(self.connection.closeError)
            XCTAssertEqual(self.connection.remoteCIDs.count, self.connection.remoteCIDs.activeConnectionIDLimit)

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A resent NEW_CONNECTION_ID for a CID we already retired must not close the connection, even at
    // the limit (RFC 9000, Section 19.15), and must not bring the CID back.
    func testRetransmittedNewConnectionIDForRetiredCIDIsIgnored() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let path = self.makePath(dcid: QUICConnectionID([0xA1, 0xA2, 0xA3, 0xA4])!, sequenceNumber: 0, used: true)
            self.connection.currentPathID = path

            let (accepted, retiredCID) = self.connection.fromExternal { eventContext in
                let frames = self.fillRemoteCIDsToLimit(in: &eventContext)
                let retired = frames[0]
                self.connection.retireOutboundCID(retired.connectionID)
                // The peer replaces the retired CID, so we are at the limit again.
                let replacement = FrameNewConnectionID(
                    sequence: UInt64(frames.count + 1),
                    retirePriorToSequence: 0,
                    connectionID: QUICConnectionID([0xD1, 0xD2, 0xD3, 0xD4])!,
                    statelessResetToken: QUICStatelessResetToken()
                )
                XCTAssertTrue(self.connection.processNewConnectionIDFrame(replacement, in: &eventContext))
                return (self.connection.processNewConnectionIDFrame(retired, in: &eventContext), retired.connectionID)
            }

            XCTAssertTrue(accepted)
            XCTAssertNil(self.connection.closeError)
            XCTAssertNil(self.connection.remoteCIDs.find(connectionID: retiredCID), "A retired CID must stay retired")

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    private func newConnectionID(sequence: UInt64) -> FrameNewConnectionID {
        FrameNewConnectionID(
            sequence: sequence,
            retirePriorToSequence: 0,
            connectionID: QUICConnectionID([0xE0, UInt8(sequence)])!,
            statelessResetToken: QUICStatelessResetToken()
        )
    }

    // The frame for sequence 1 is delayed. Sequences 2 and 3 arrive and are retired meanwhile. Once
    // sequence 1 arrives, a resent frame for sequence 3 must still be recognized as retired.
    func testRetiredCIDAboveAGapStaysRetiredOnceTheGapFills() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let path = self.makePath(dcid: QUICConnectionID([0xA1, 0xA2, 0xA3, 0xA4])!, sequenceNumber: 0, used: true)
            self.connection.currentPathID = path

            let accepted = self.connection.fromExternal { eventContext in
                for sequence: UInt64 in [2, 3] {
                    let frame = self.newConnectionID(sequence: sequence)
                    XCTAssertTrue(self.connection.processNewConnectionIDFrame(frame, in: &eventContext))
                    self.connection.retireOutboundCID(frame.connectionID)
                }
                let missing = self.newConnectionID(sequence: 1)
                XCTAssertTrue(self.connection.processNewConnectionIDFrame(missing, in: &eventContext))
                return self.connection.processNewConnectionIDFrame(self.newConnectionID(sequence: 3), in: &eventContext)
            }

            XCTAssertTrue(accepted)
            XCTAssertNil(self.connection.closeError)
            XCTAssertEqual(self.connection.receivedRemoteCIDSequenceNumbers.contiguousEnd, 4)
            XCTAssertNil(self.connection.remoteCIDs.find(sequenceNumber: 3), "A retired CID must stay retired")

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // The peer must number its CIDs consecutively, so it can't keep sending new ones while one stays
    // missing. Only a limited number of early arrivals is remembered; going past that closes.
    func testTooManyCIDsAboveAMissingOneCloses() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let path = self.makePath(dcid: QUICConnectionID([0xA1, 0xA2, 0xA3, 0xA4])!, sequenceNumber: 0, used: true)
            self.connection.currentPathID = path
            let cap = 2 * self.connection.remoteCIDs.activeConnectionIDLimit

            let accepted = self.connection.fromExternal { eventContext in
                // Sequence 1 never arrives. Each CID is retired right away to stay under the limit.
                for sequence in UInt64(2)..<UInt64(2 + cap) {
                    let frame = self.newConnectionID(sequence: sequence)
                    XCTAssertTrue(self.connection.processNewConnectionIDFrame(frame, in: &eventContext))
                    self.connection.retireOutboundCID(frame.connectionID)
                }
                XCTAssertNil(self.connection.closeError)
                return self.connection.processNewConnectionIDFrame(
                    self.newConnectionID(sequence: UInt64(2 + cap)),
                    in: &eventContext
                )
            }

            XCTAssertFalse(accepted)
            XCTAssertEqual(
                self.connection.closeError?.code,
                QUICTransportError.QUICTransportErrorCode.connectionIDLimitError.rawValue
            )
            XCTAssertEqual(self.connection.receivedRemoteCIDSequenceNumbers.outOfOrder.count, cap)

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // The frame for sequence 1 is lost, and the next frame, sequence 2, retires everything below it
    // with Retire Prior To. The peer considers sequence 1 retired and does not resend it. More CIDs
    // than the out-of-order cap then arrive and are retired by us one by one. Retire Prior To closes
    // the gap at sequence 1, so none of this may close the connection. Each of our RETIRE_CONNECTION_ID
    // frames is treated as sent, so the retire queue limit is not reached. When the frame for
    // sequence 1 does arrive late, its CID must be retired (RFC 9000, Section 19.15), not ignored.
    func testRetirePriorToClosesAGapThePeerNeverFills() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let path = self.makePath(dcid: QUICConnectionID([0xA1, 0xA2, 0xA3, 0xA4])!, sequenceNumber: 0, used: true)
            self.connection.currentPathID = path
            let cap = 2 * self.connection.remoteCIDs.activeConnectionIDLimit

            let lateAccepted = self.connection.fromExternal { eventContext in
                let rotation = FrameNewConnectionID(
                    sequence: 2,
                    retirePriorToSequence: 2,
                    connectionID: QUICConnectionID([0xE0, 2])!,
                    statelessResetToken: QUICStatelessResetToken()
                )
                XCTAssertTrue(self.connection.processNewConnectionIDFrame(rotation, in: &eventContext))
                for sequence in UInt64(3)...UInt64(3 + cap) {
                    let frame = self.newConnectionID(sequence: sequence)
                    XCTAssertTrue(self.connection.processNewConnectionIDFrame(frame, in: &eventContext))
                    self.connection.retireOutboundCID(frame.connectionID)
                    self.connection.queuedRetireConnectionIDSequences.removeAll()
                }
                XCTAssertNil(self.connection.closeError)
                return self.connection.processNewConnectionIDFrame(self.newConnectionID(sequence: 1), in: &eventContext)
            }

            XCTAssertTrue(lateAccepted)
            XCTAssertNil(self.connection.closeError)
            XCTAssertEqual(self.connection.receivedRemoteCIDSequenceNumbers.contiguousEnd, UInt64(4 + cap))
            XCTAssertEqual(self.connection.receivedRemoteCIDSequenceNumbers.outOfOrder.count, 0)
            XCTAssertNil(
                self.connection.remoteCIDs.find(sequenceNumber: 1),
                "A CID below Retire Prior To must not be added"
            )
            XCTAssertTrue(
                self.connection.withPendingItemsForKeyState { $0.retireConnectionIDs.contains { $0.sequence == 1 } },
                "The late CID below Retire Prior To must be retired"
            )

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }
}

#endif
