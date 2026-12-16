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
class QUICPathValidationMessageTests: XCTestCase {
    let logString = "PathValidationTests"
    var connection: QUICConnection!
    // NOTE: This path immediately transitions to cid assigned due to setup()/
    var pathID: MultiplexingPathIdentifier = 0

    override func setUp() {
        connection = NetworkContext.implicitContext.onQueue {
            QUICConnection(context: NetworkContext.implicitContext)
        }
        pathID = connection.makeTestPath { path in
            path.set(interface: nil, priority: 0, isInitial: true)
        }
        connection.context.onQueue {
            connection.fromExternal { eventContext in
                self.connection.testPath(self.pathID) { $0.assignDCID(QUICConnectionID(8), in: &eventContext) }
            }
        }
    }

    override func tearDown() {
        // The path and the connection were both built outside a protocol stack, so nothing else
        // releases their event states.
        connection.context.onQueue {
            self.connection.destroyFromExternalTest()
        }
        connection = nil
    }

    func testIncomingPathChallenge() {
        // challenge received from a path that is not validated
        let challenge = FramePathChallenge(data: 1)
        XCTAssertEqual(connection.testPath(pathID) { $0.challengesSent }, 0)
        let _ = connection.context.onQueue {
            connection.fromExternal { eventContext in
                connection.handlePathChallengeFrame(challenge, pathID: pathID, in: &eventContext)
            }
        }
        XCTAssertEqual(connection.testPath(pathID) { $0.pendingInboundChallenges.count }, 1)
        XCTAssertEqual(connection.testPath(pathID) { $0.state }, .probing)
        XCTAssertEqual(connection.testPath(pathID) { $0.pendingOutboundChallenges.count }, 0)

        // challenge received on a path that is validated, should just generate response
        connection.testPath(pathID) { $0.state = .validated }
        let challenge2 = FramePathChallenge(data: 2)
        let _ = connection.context.onQueue {
            connection.fromExternal { eventContext in
                connection.handlePathChallengeFrame(challenge2, pathID: pathID, in: &eventContext)
            }
        }
        // pending challenges are not cleared until they are processed
        XCTAssertEqual(connection.testPath(pathID) { $0.pendingInboundChallenges.count }, 2)
        // we remain validated when the peer re-probes
        XCTAssertEqual(connection.testPath(pathID) { $0.state }, .validated)
    }

    func testOutgoingPathChallenge() {
        self.connection.context.onQueue {
            XCTAssertEqual(connection.testPath(pathID) { $0.state }, .cidAssigned)

            let startTime = NetworkClock.Instant.systemNow
            var pendingItems = PendingItems(packetNumberSpace: .applicationData)
            connection.fromExternal { eventContext in
                connection.testPath(pathID) { $0.addPendingItems(&pendingItems, now: startTime, in: &eventContext) }
            }  // should be empty
            XCTAssertTrue(pendingItems.pathChallenges.isEmpty)
            XCTAssertTrue(pendingItems.pathResponses.isEmpty)

            // Add incoming and outgoing challenges. These will produce path-specific PendingItems
            connection.fromExternal { eventContext in
                connection.testPath(pathID) { $0.beginValidation(in: &eventContext) }
            }
            XCTAssertEqual(connection.testPath(pathID) { $0.state }, .probing)
            XCTAssertEqual(connection.testPath(pathID) { $0.pendingOutboundChallenges.count }, 0)
            connection.fromExternal { eventContext in
                connection.testPath(pathID) { $0.handlePathChallenge(1, in: &eventContext) }
            }
            XCTAssertEqual(connection.testPath(pathID) { $0.pendingInboundChallenges.count }, 1)
            connection.fromExternal { eventContext in
                connection.testPath(pathID) { $0.addPendingItems(&pendingItems, now: startTime, in: &eventContext) }
            }

            XCTAssertFalse(pendingItems.pathChallenges.isEmpty)
            XCTAssertFalse(pendingItems.pathResponses.isEmpty)
            XCTAssertEqual(connection.testPath(pathID) { $0.pendingInboundChallenges.count }, 0)

            let outboundChallenge = pendingItems.pathChallenges.first?.data ?? 0

            XCTAssertEqual(connection.testPath(pathID) { $0.lastChallengeSentTime }, startTime)
            XCTAssertEqual(connection.testPath(pathID) { $0.nextChallengeDuration }, .milliseconds(250))

            pendingItems = PendingItems(packetNumberSpace: .applicationData)  // clear items
            // simulate send on the path before the challenge retransmission time is met
            var interval = NetworkDuration.milliseconds(100)
            connection.fromExternal { eventContext in
                connection.testPath(pathID) {
                    $0.addPendingItems(&pendingItems, now: startTime + interval, in: &eventContext)
                }
            }
            XCTAssertTrue(pendingItems.pathChallenges.isEmpty)
            XCTAssertTrue(pendingItems.pathResponses.isEmpty)

            // simulate a retransmission of the challenge
            interval = NetworkDuration.milliseconds(250)
            connection.fromExternal { eventContext in
                connection.testPath(pathID) {
                    $0.addPendingItems(&pendingItems, now: startTime + interval, in: &eventContext)
                }
            }
            XCTAssertFalse(pendingItems.pathChallenges.isEmpty)
            XCTAssertTrue(pendingItems.pathResponses.isEmpty)

            connection.fromExternal { eventContext in
                self.connection.handlePathChallengeResponse(path: pathID, data: outboundChallenge, in: &eventContext)
            }
            XCTAssertEqual(connection.testPath(pathID) { $0.state }, .validated)
            XCTAssertEqual(connection.testPath(pathID) { $0.pendingOutboundChallenges.count }, 0)
        }
    }

    // The client probes a new path that never answers, and builds a packet every millisecond. The
    // first PATH_CHALLENGE goes out at once and each later one after twice the previous interval,
    // starting at 250 ms: at 0, 250, 750, 1750, 3750 and 7750 ms. When the seventh would be due, at
    // 15750 ms, the path becomes unreachable instead. Each challenge carries new data; RFC 9000,
    // Section 8.2.1: "The endpoint MUST use unpredictable data in every PATH_CHALLENGE frame so that
    // it can associate the peer's response with the corresponding PATH_CHALLENGE."
    func testUnansweredPathChallengesDoubleTheirIntervalAndStopAfterSix() {
        connection.context.onQueue {
            connection.fromExternal { eventContext in
                connection.testPath(pathID) { $0.beginValidation(in: &eventContext) }
            }
            XCTAssertEqual(connection.testPath(pathID) { $0.state }, .probing)

            let start = NetworkClock.Instant.systemNow
            var sentAt: [Int64] = []
            var sentData: [UInt64] = []
            var unreachableAt: Int64?
            for millisecond in Int64(0)...20_000 {
                var pendingItems = PendingItems(packetNumberSpace: .applicationData)
                connection.fromExternal { eventContext in
                    connection.testPath(pathID) {
                        $0.addPendingItems(&pendingItems, now: start + .milliseconds(millisecond), in: &eventContext)
                    }
                }
                for challenge in pendingItems.pathChallenges {
                    sentAt.append(millisecond)
                    sentData.append(challenge.data)
                }
                if connection.testPath(pathID, { $0.state }) == .unreachable {
                    unreachableAt = millisecond
                    break
                }
            }

            XCTAssertEqual(sentAt, [0, 250, 750, 1750, 3750, 7750])
            XCTAssertEqual(Set(sentData).count, sentData.count, "A retransmitted challenge reused its data")
            XCTAssertEqual(unreachableAt, 15750)
        }
    }

    // MARK: The packet builder's stream borrow relies on the send path being claimed

    // Runs `body` with one stream in the connection's stream table, and removes it afterwards.
    private func withStream(_ body: (MultiplexedFlowIdentifier) -> Void) {
        connection.context.onQueue {
            let stream = QUICStreamInstance(parent: connection, inbound: true)
            let streamID = stream.flowIdentifier
            connection.insertFlow(stream, for: streamID)
            defer {
                connection.fromExternal { eventContext in
                    if var stream = connection.removeFlow(streamID) {
                        stream.releaseResources()
                        stream.unregisterEventManager(in: &eventContext)
                    }
                }
            }
            body(streamID)
        }
    }

    // The packet builder borrows a stream while it holds the send path. That borrow does not mark a flow
    // as borrowed, because nothing it does can defer work, so only the send path keeps sends out.
    func testBuilderBorrowRunsUnderTheClaimedSendPathWithoutMarkingAFlowBorrowed() {
        withStream { streamID in
            let wasActive = connection.deferredWork.claimSendPath()
            var ran = false
            let borrowed: Void? = connection.withStreamBorrowed(streamID) { (_: inout QUICStreamInstance) in
                ran = true
                XCTAssertTrue(connection.deferredWork.isSendActive)
                XCTAssertFalse(connection.deferredWork.isFlowBorrowed)
                #if DEBUG
                XCTAssertTrue(connection.deferredWork.isBorrowed(.streams))
                #endif
            }
            XCTAssertNotNil(borrowed)
            XCTAssertTrue(ran)
            #if DEBUG
            XCTAssertFalse(connection.deferredWork.isBorrowed(.streams))
            #endif
            // Nothing waited, so releasing the send path has nothing to replay
            XCTAssertFalse(connection.deferredWork.releaseSendPath(wasActive: wasActive))
            XCTAssertFalse(connection.deferredWork.isSendActive)
        }
    }

    // A send asked for from inside the builder's borrow is held back by the claimed send path, even though
    // no flow is marked borrowed, and nothing reaches the stream table. It is ready when the path is released.
    func testSendRequestedInsideBuilderBorrowIsHeldBackBySendPath() {
        withStream { streamID in
            let wasActive = connection.deferredWork.claimSendPath()
            var sent = true
            _ = connection.withStreamBorrowed(streamID) { (_: inout QUICStreamInstance) in
                sent = connection.fromExternal { eventContext in
                    connection.sendFrames(ignoreCongestionWindow: true, delayedACK: false, in: &eventContext)
                }
            }
            XCTAssertFalse(sent)
            XCTAssertTrue(connection.deferredWork.hasDeferredSends)
            XCTAssertTrue(connection.deferredWork.releaseSendPath(wasActive: wasActive))
            XCTAssertEqual(connection.deferredWork.takePlainSend()?.ignoreCongestionWindow, true)
        }
    }

    // A caller that claims the send path without checking for a flow borrow, as the timers do, is safe when
    // a flow is borrowed: sends stay held back, releasing does not replay them (the flow borrow still
    // holds them), and the outermost flow borrow reports them when it ends.
    func testClaimingTheSendPathInsideAFlowBorrowLeavesTheReplayToTheBorrow() {
        withStream { streamID in
            var released = true
            _ = connection.performOnStream(streamID) { (_: inout QUICStreamInstance) in
                let wasActive = connection.deferredWork.claimSendPath()
                XCTAssertTrue(connection.deferredWork.isSendBlocked)
                connection.deferredWork.deferSend(ignoreCongestionWindow: false, delayedACK: false)
                released = connection.deferredWork.releaseSendPath(wasActive: wasActive)
                XCTAssertTrue(connection.deferredWork.isFlowBorrowed)
            }
            XCTAssertFalse(released)
            // The borrow's own end replayed the send, so nothing is left waiting
            XCTAssertFalse(connection.deferredWork.hasDeferredSends)
            XCTAssertFalse(connection.deferredWork.isFlowBorrowed)
            XCTAssertFalse(connection.deferredWork.isSendActive)
        }
    }

    // A send path claimed inside a flow borrow that ends first is still held by the claim, so the borrow
    // leaves the replay to the release.
    func testFlowBorrowEndingInsideAClaimedSendPathLeavesTheReplayToTheRelease() {
        withStream { streamID in
            let wasActive = connection.deferredWork.claimSendPath()
            let wasFlowBorrowed = connection.deferredWork.beginFlowBorrow(of: .streams)
            connection.deferredWork.deferSend(ignoreCongestionWindow: false, delayedACK: true)
            let work = connection.deferredWork.endFlowBorrow(of: .streams, wasFlowBorrowed: wasFlowBorrowed)
            XCTAssertNil(work)
            XCTAssertTrue(connection.deferredWork.releaseSendPath(wasActive: wasActive))
            XCTAssertEqual(connection.deferredWork.takePlainSend()?.delayedACK, true)
            _ = streamID
        }
    }
}

#endif
