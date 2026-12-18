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

#if canImport(BasicContainers)
import BasicContainers
internal import DequeModule
#endif

#if canImport(CryptoKit)
import CryptoKit
#elseif canImport(Crypto)
import Crypto
#endif

// Tests that nested sends are deferred rather than overlapping the send that is already running
@available(Network 0.1.0, *)
let QUICTestOverlappingAccessTestsLogPrefixer: LogPrefixer = LogPrefixer("[QUICTestOverlappingAccessTests]")

@available(Network 0.1.0, *)
final class QUICTestOverlappingAccessTests: XCTestCase {
    var connection: QUICConnection!
    // The base linkages are storage-backed, so lower harnesses have to come from storage
    // rather than being wrapped in a bare linkage.
    let storage = TestNetworkProtocolStorage(context: .implicitContext)

    static let pathACID = QUICConnectionID([0xD1, 0xD2, 0xD3, 0xD4])!
    static let pathBCID = QUICConnectionID([0xD5, 0xD6, 0xD7, 0xD8])!
    static let pathCCID = QUICConnectionID([0xD9, 0xDA, 0xDB, 0xDC])!

    override func setUp() {
        connection = NetworkContext.implicitContext.onQueue {
            QUICConnection(context: .implicitContext)
        }
        let expectation = XCTestExpectation()
        connection.context.async {
            try? self.connection.setup(remote: nil, local: nil, parameters: nil, path: nil)
            self.connection.recovery = Recovery(logPrefixer: QUICTestOverlappingAccessTestsLogPrefixer)
            self.connection.recovery.connection = self.connection
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    override func tearDown() {
        self.connection.currentPathID = nil
        // Destroying the connection destroys the paths it holds
        self.connection.context.onQueue {
            self.connection.destroyFromExternalTest()
        }
    }

    // Builds a path open for sending, backed by a lower harness, with its DCID registered in
    // `remoteCIDs` so it can be retired. Mirrors `MigrationTests.makePath`.
    private func makePath(dcid: QUICConnectionID, sequenceNumber: UInt64, validated: Bool) -> MultiplexingPathIdentifier
    {
        let (lower, lowerLinkage) = storage.createDatagramLowerHarness(
            identifier: "\(sequenceNumber)",
            context: .implicitContext
        )
        lower.fromExternal { eventContext in
            lower.connect(in: &eventContext)
        }
        var path = QUICPath.makeFromExternalTest(parent: self.connection)
        path.set(interface: nil, priority: 1, isInitial: true)  // -> .routeEstablished
        connection.fromExternal { eventContext in
            path.assignDCID(dcid, in: &eventContext)  // -> .cidAssigned (open for sending)
        }
        if validated {
            path.state = .probing
            path.state = .validated
        }
        _ = try? path.attachLowerProtocol(lowerLinkage.base)
        // The path is reached through the connection's paths, so it is in the entries before its lower
        // protocol is given the linkage that leads back to it. The linkage names the path by the identifier
        // it gets when it is inserted.
        let pathID = connection.addTestPath(path)
        let upperLinkage = storage.completingQUICTestPathLinkage(
            connection.testPath(pathID) { (path: inout QUICPath) in path.asUpperLinkage() },
            connection: connection
        )
        try? lowerLinkage.base.invokeAttachUpperProtocol(
            upperLinkage,
            remote: nil,
            local: nil,
            parameters: nil,
            path: nil
        )
        try? connection.remoteCIDs.insert(
            sequenceNumber: sequenceNumber,
            connectionID: dcid,
            token: QUICStatelessResetToken(Array(repeating: UInt8(sequenceNumber & 0xff), count: 16))!
        )
        return pathID
    }

    // Mirrors `RecoveryTests.sentPacket`: records a packet as sent and in flight so the recovery
    // timer has something to find lost (and probe for) when it fires.
    private func recordSentPacket(_ sentPacket: consuming SentPacketRecord) {
        var packets = NetworkUniqueDeque<SentPacketRecord>()
        packets.append(sentPacket)
        connection.recovery.recordSentPackets(
            &packets,
            connection: connection,
            in: &connection.context.eventContext
        )
    }

    // Scenario: sendFrames(in:) -> QUICPath.addPendingItems -> addPathChallenge -> QUICConnection.resetMigrationTimer ->
    // sendPendingChallenges -> sendFrames(on: waitingPath)
    func testSendFramesOnCurrentPathTriggersChallengeOnWaitingPath() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let currentPath = self.makePath(dcid: Self.pathACID, sequenceNumber: 1, validated: false)
            let waitingPath = self.makePath(dcid: Self.pathBCID, sequenceNumber: 2, validated: false)
            self.connection.currentPathID = currentPath

            self.connection.fromExternal { eventContext in
                self.connection.testPath(currentPath) { $0.beginValidation(in: &eventContext) }
                self.connection.testPath(waitingPath) { $0.beginValidation(in: &eventContext) }
                // `sendFrames(in:)` bails out before building a packet if nothing is already
                // queued, which is exactly where `addPathChallenge` would run -- so queue
                // something trivial first, mirroring what `Migration.migrate` does.
                self.connection.withPendingItems(for: .applicationData) { $0.ping = true }
                self.connection.sendFrames(in: &eventContext)
            }

            XCTAssertEqual(self.connection.testPath(currentPath) { $0.challengesSent }, 1)
            XCTAssertEqual(self.connection.testPath(waitingPath) { $0.challengesSent }, 1)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // Scenario: serviceReceivedDatagrams -> inboundStopping -> sendFrames(in:) -> addPendingItems ->
    // addPathChallenge -> QUICConnection.resetMigrationTimer -> sendPendingChallenges ->
    // sendFrames(on: waitingPath)
    func testInboundStoppingTriggersChallengeOnWaitingPath() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let currentPath = self.makePath(dcid: Self.pathACID, sequenceNumber: 1, validated: false)
            let waitingPath = self.makePath(dcid: Self.pathBCID, sequenceNumber: 2, validated: false)
            self.connection.currentPathID = currentPath

            self.connection.fromExternal { eventContext in
                self.connection.testPath(currentPath) { $0.beginValidation(in: &eventContext) }
                self.connection.testPath(waitingPath) { $0.beginValidation(in: &eventContext) }
                // Simulate "a received frame unblocked a stream", which is what makes
                // `inboundStopping` decide there is something to flush. The nested `sendFrames(in:)`
                // still bails without a packet to build, so queue something trivial too.
                self.connection.applicationPendingItems.triggerAllStreamsUnblocked = true
                self.connection.withPendingItems(for: .applicationData) { $0.ping = true }
                self.connection.inboundStopping(path: currentPath, in: &eventContext)
            }

            XCTAssertEqual(self.connection.testPath(currentPath) { $0.challengesSent }, 1)
            XCTAssertEqual(self.connection.testPath(waitingPath) { $0.challengesSent }, 1)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // Scenario: fireRecoveryTimer -> Recovery.timerFired -> sendPTO -> retransmitOnePacketForced ->
    // sendFramesFromRecovery -> addPendingItems -> addPathChallenge -> QUICConnection.resetMigrationTimer ->
    // sendPendingChallenges -> sendFrames(on: waitingPath)
    func testRecoveryPTOTimerTriggersChallengeOnWaitingPath() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let currentPath = self.makePath(dcid: Self.pathACID, sequenceNumber: 1, validated: false)
            let waitingPath = self.makePath(dcid: Self.pathBCID, sequenceNumber: 2, validated: false)
            self.connection.currentPathID = currentPath

            self.connection.fromExternal { eventContext in
                self.connection.testPath(currentPath) { $0.beginValidation(in: &eventContext) }
                self.connection.testPath(waitingPath) { $0.beginValidation(in: &eventContext) }
            }

            // Record an outstanding ack-eliciting packet on `currentPath` so the recovery timer
            // has something to probe for when it fires.
            var packet = SentPacketRecord()
            packet.identifier = .init(space: .applicationData, number: 0)
            packet.isInFlightEligible = true
            packet.isAckEliciting = true
            packet.totalLength = 20 + 96
            packet.transmittedItems.ping = true
            packet.sentPath = currentPath
            self.recordSentPacket(packet)

            self.connection.fromExternal { eventContext in
                self.connection.fireRecoveryTimer(at: NetworkClock.Instant.systemNow, in: &eventContext)
            }

            XCTAssertEqual(self.connection.testPath(currentPath) { $0.challengesSent }, 1)
            XCTAssertEqual(self.connection.testPath(waitingPath) { $0.challengesSent }, 1)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // Scenario: fireDelayedAckTimer -> Ack.timerFired -> sendFrames(delayedACK:true) -> addPendingItems ->
    // addPathChallenge -> QUICConnection.resetMigrationTimer -> sendPendingChallenges ->
    // sendFrames(on: waitingPath)
    func testAckTimerTriggersChallengeOnWaitingPathWhileFlushingOwedAck() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let currentPath = self.makePath(dcid: Self.pathACID, sequenceNumber: 1, validated: false)
            let waitingPath = self.makePath(dcid: Self.pathBCID, sequenceNumber: 2, validated: false)
            self.connection.currentPathID = currentPath

            self.connection.fromExternal { eventContext in
                self.connection.testPath(currentPath) { $0.beginValidation(in: &eventContext) }
                self.connection.testPath(waitingPath) { $0.beginValidation(in: &eventContext) }
            }

            // Make the client owe the peer a delayed ACK for `.applicationData`, so the timer has
            // something to assemble and send.
            self.connection.ack.append(packetNumberSpace: .applicationData, packetNumber: 0)
            self.connection.ack.shouldTransmit(packetNumberSpace: .applicationData)
            // `sendFrames(delayedACK:true, in:)` still bails without a packet to build if the ACK
            // assembly didn't queue one, so queue something trivial too, same as the other tests.
            self.connection.withPendingItems(for: .applicationData) { $0.ping = true }

            self.connection.fromExternal { eventContext in
                self.connection.fireDelayedAckTimer(at: .systemNow, in: &eventContext)
            }

            XCTAssertEqual(self.connection.testPath(currentPath) { $0.challengesSent }, 1)
            XCTAssertEqual(self.connection.testPath(waitingPath) { $0.challengesSent }, 1)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // Adding a PATH_CHALLENGE re-arms the migration timer, which sends whatever is due on every
    // path. With a second path still waiting for its first challenge, that must not start a send
    // on it while the send on the first path is still running.
    func testChallengeWhileAnotherPathWaitsForItsFirstChallenge() {
        let probeCID = QUICConnectionID([0xC1, 0xC2, 0xC3, 0xC4])!
        let expectation = XCTestExpectation()
        connection.context.async {
            let currentPath = self.makePath(dcid: MigrationTests.oldCID, sequenceNumber: 1, validated: true)
            let firstPath = self.makePath(dcid: MigrationTests.newCID, sequenceNumber: 2, validated: false)
            let secondPath = self.makePath(dcid: probeCID, sequenceNumber: 3, validated: false)
            self.connection.currentPathID = currentPath
            for _ in [currentPath, firstPath, secondPath] {}

            self.connection.fromExternal { eventContext in
                self.connection.testPath(firstPath) { $0.beginValidation(in: &eventContext) }
                self.connection.testPath(secondPath) { $0.beginValidation(in: &eventContext) }
                self.connection.sendFrames(on: firstPath, in: &eventContext)
            }

            XCTAssertEqual(self.connection.testPath(firstPath) { $0.challengesSent }, 1)
            XCTAssertEqual(self.connection.testPath(secondPath) { $0.challengesSent }, 1)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }
}

#endif
