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
final class MigrationTests: MigrationTestCase {
    // A path whose lower protocol disconnects (e.g. its netif was destroyed) is marked unavailable, but
    // stays the current path until a migration replaces it. Another path could still take over, so the error does
    // not fail the connection.
    func testDisconnectedCurrentPathIsKeptAndMarkedUnavailable() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let (path, lower) = self.makePathWithLower(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            _ = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: false)
            self.connection.currentPathID = path

            lower.deliverDisconnectedEvent(error: .posix(ENOTCONN))

            XCTAssertEqual(
                self.connection.testPath(path) { $0.state },
                .routeUnavailable,
                "Disconnected path not marked unavailable"
            )
            XCTAssertEqual(self.connection.currentPathID, path, "Current path changed")
            XCTAssertTrue(self.connection.hasPath(path), "Current path removed")
            XCTAssertEqual(self.connection.state, .connected, "The error failed the connection")
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // With no other path, and none that can still be injected, the error fails the connection.
    func testDisconnectedOnlyPathFailsTheConnection() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let (path, lower) = self.makePathWithLower(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            self.connection.currentPathID = path

            lower.deliverDisconnectedEvent(error: .posix(ENOTCONN))

            XCTAssertTrue(self.connection.state.isTerminal, "The error did not fail the connection")
            XCTAssertEqual(self.connection.errorToReport, .posix(ENOTCONN))
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // The same holds for a client that cannot migrate, which used to ignore the event. It has no path to wait for,
    // unless one can be injected.
    func testDisconnectedPathIsMarkedUnavailableWhenMigrationDisabled() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.connection.disableActiveMigrationFromExternalTest()
            self.connection.ignorePathErrors = true
            let (path, lower) = self.makePathWithLower(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            self.connection.currentPathID = path

            lower.deliverDisconnectedEvent(error: .posix(ENOTCONN))

            XCTAssertEqual(
                self.connection.testPath(path) { $0.state },
                .routeUnavailable,
                "Disconnected path not marked unavailable"
            )
            XCTAssertEqual(self.connection.currentPathID, path, "Current path changed")
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A server follows the peer, so once it is on a validated path the peer is using every other
    // path goes: the one it left, and any the peer was still probing.
    func testServerMigrationRemovesAllOtherPathsAndRetiresTheirCIDs() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.becomeServer()
            let oldPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            let newPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: true)
            let probedPath = self.makePath(dcid: Self.otherCID, sequenceNumber: 3, validated: false)
            self.connection.testPath(probedPath) { $0.state = .probing }
            self.connection.currentPathID = oldPath
            for _ in [oldPath, newPath, probedPath] {}

            self.peerSentPacket(number: 10, on: newPath)

            for (path, cid) in [(oldPath, Self.oldCID), (probedPath, Self.otherCID)] {
                XCTAssertFalse(
                    self.connection.hasPath(path),
                    "Path \(path) not removed"
                )
                XCTAssertNil(
                    self.connection.remoteCIDs.retire(connectionID: cid),
                    "CID \(cid) not retired"
                )
            }

            // Only the new path remains, and it is now the current path.
            XCTAssertEqual(
                self.connection.pathCount,
                1,
                "Unexpected path count"
            )
            XCTAssertEqual(
                self.connection.currentPathID,
                newPath,
                "Current path not switched"
            )

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A peer that chose a zero-length CID has no others to issue, so a server follows it onto a new
    // path with the zero-length CID, on any link.
    func testServerUsesTheZeroLengthCIDOnANewPath() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.becomeServer()
            self.connection.peerUsesZeroLengthCID = true
            let zeroLengthCID = QUICConnectionID([])!
            let oldPath = self.makePath(dcid: zeroLengthCID, sequenceNumber: 0, validated: true, registerCID: false)
            let newPath = self.makePath(
                dcid: Self.newCID,
                sequenceNumber: 1,
                validated: false,
                assignCID: false,
                registerCID: false
            )
            self.connection.currentPathID = oldPath

            self.peerSentPacket(number: 10, on: newPath)
            XCTAssertEqual(
                self.connection.testPath(newPath) { $0.dcid },
                zeroLengthCID,
                "Zero-length CID not used on the new path"
            )
            XCTAssertEqual(self.connection.currentPathID, newPath, "Did not follow the peer")

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A probing packet on a new path gets that path a CID and validated, but does not move the
    // server.
    func testServerValidatesPathThePeerProbes() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.becomeServer()
            let currentPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            let probedPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: false, assignCID: false)
            self.connection.currentPathID = currentPath
            XCTAssertEqual(self.connection.testPath(probedPath) { $0.state }, .routeEstablished)

            self.peerSentPacket(number: 10, isNonProbing: false, on: probedPath)

            XCTAssertEqual(self.connection.testPath(probedPath) { $0.dcid }, Self.newCID, "Probed path not given a CID")
            XCTAssertTrue(self.connection.testPath(probedPath) { $0.isProbing }, "Probed path not validated")
            XCTAssertEqual(self.connection.currentPathID, currentPath, "Moved on a probing packet")

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // Only the highest-numbered non-probing packet moves the server, so an older one that was
    // reordered or replayed on another path is ignored (RFC 9000 9.3, 9.3.3).
    func testServerFollowsHighestNumberedNonProbingPacket() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.becomeServer()
            let firstPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            let peerPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: false)
            let stalePath = self.makePath(dcid: Self.otherCID, sequenceNumber: 3, validated: true)
            self.connection.currentPathID = firstPath
            for _ in [firstPath, peerPath, stalePath] {}

            // The peer's path is not validated yet, so the server keeps every other path.
            self.peerSentPacket(number: 10, on: peerPath)
            XCTAssertEqual(self.connection.currentPathID, peerPath, "Did not follow the peer")

            self.peerSentPacket(number: 5, on: stalePath)
            XCTAssertEqual(self.connection.currentPathID, peerPath, "Followed an older packet")

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // The peer moves to a new path and comes back before the server has validated it. The server
    // follows it both ways, and drops the new path once it is back on a validated one.
    func testServerFollowsThePeerBackBeforeValidation() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.becomeServer()
            let oldPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            let newPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: false)
            self.connection.currentPathID = oldPath

            self.peerSentPacket(number: 10, on: newPath)
            XCTAssertTrue(self.connection.testPath(newPath) { $0.isProbing }, "Peer path not validated")
            XCTAssertEqual(self.connection.currentPathID, newPath, "Did not follow the peer")

            self.peerSentPacket(number: 11, on: oldPath)
            XCTAssertEqual(self.connection.currentPathID, oldPath, "Did not follow the peer back")
            XCTAssertFalse(
                self.connection.hasPath(newPath),
                "Server kept the path the peer left"
            )

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A non-probing packet on a new path gets it a CID and validated, and the server moves to it
    // straight away (RFC 9000 9.3). It keeps the validated path it left until the new one
    // validates.
    func testServerMovesToThePeerPathBeforeValidatingIt() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.becomeServer()
            let oldPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            let newPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: false, assignCID: false)
            self.connection.currentPathID = oldPath

            self.peerSentPacket(number: 10, on: newPath)
            XCTAssertEqual(self.connection.testPath(newPath) { $0.dcid }, Self.newCID, "Peer path not given a CID")
            XCTAssertTrue(self.connection.testPath(newPath) { $0.isProbing }, "Peer path not validated")
            XCTAssertEqual(self.connection.currentPathID, newPath, "Did not move to the peer path")
            XCTAssertTrue(
                self.connection.hasPath(oldPath),
                "Server dropped the validated path before the new one validated"
            )

            let challenge = PendingChallenge(sentTime: self.connection.now)
            self.connection.testPath(newPath) { $0.pendingOutboundChallenges.append(challenge) }
            self.connection.fromExternal { eventContext in
                self.connection.handlePathChallengeResponse(path: newPath, data: challenge.data, in: &eventContext)
            }

            XCTAssertEqual(self.connection.currentPathID, newPath, "Left the validated peer path")
            XCTAssertFalse(
                self.connection.hasPath(oldPath),
                "Server kept the path it left"
            )

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // The path the server followed the peer onto runs out of probes. The server goes back to the
    // validated path it left (RFC 9000 9.3.2) and drops the one that failed. The path becomes
    // unreachable while a packet is being built, so it is the migration timer that reports it.
    func testServerGoesBackWhenThePeerPathFailsValidation() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.becomeServer()
            let oldPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            let newPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: false)
            self.connection.currentPathID = oldPath

            self.peerSentPacket(number: 10, on: newPath)
            XCTAssertEqual(self.connection.currentPathID, newPath, "Did not follow the peer")

            // Use up the challenges, then build one more packet, which marks the path unreachable.
            // Following the peer may already have sent the first challenge, at the connection's
            // clock.
            var now = self.connection.now
            for _ in 0...QUICPath.maximumPendingChallenges {
                now = now.advanced(by: .seconds(60))
                var pendingItems = PendingItems(packetNumberSpace: .applicationData)
                self.connection.fromExternal { eventContext in
                    self.connection.testPath(newPath) {
                        $0.addPathChallenge(to: &pendingItems, now: now, in: &eventContext)
                    }
                }
            }
            XCTAssertEqual(self.connection.testPath(newPath) { $0.state }, .unreachable)
            XCTAssertEqual(self.connection.currentPathID, newPath, "Moved while building a packet")

            self.connection.fromExternal { eventContext in
                self.connection.migrationTimerFired(at: now, in: &eventContext)
            }
            XCTAssertEqual(self.connection.currentPathID, oldPath, "Did not go back to the validated path")
            XCTAssertFalse(
                self.connection.hasPath(newPath),
                "Server kept the path that failed validation"
            )

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // The handshake validates the path it ran on, which is never probed, so confirming it leaves
    // that path validated on both sides. A path that is not current still has to be probed.
    private func checkHandshakeValidatesTheCurrentPath(isServer: Bool) {
        let expectation = XCTestExpectation()
        connection.context.async {
            if isServer {
                self.becomeServer(handshakeConfirmed: false)
            } else {
                self.replaceConnection(parameters: nil, handshakeConfirmed: false)
            }
            let handshakePath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: false)
            let otherPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: false)
            self.connection.currentPathID = handshakePath
            XCTAssertEqual(self.connection.testPath(handshakePath) { $0.state }, .cidAssigned)

            self.confirmHandshake()

            XCTAssertTrue(
                self.connection.testPath(handshakePath) { $0.isValidated },
                "Handshake path left in \(self.connection.testPath(handshakePath) { $0.state })"
            )
            XCTAssertFalse(
                self.connection.testPath(otherPath) { $0.isValidated },
                "Validated a path that was not probed"
            )

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    func testClientHandshakeValidatesTheCurrentPath() {
        checkHandshakeValidatesTheCurrentPath(isServer: false)
    }

    func testServerHandshakeValidatesTheCurrentPath() {
        checkHandshakeValidatesTheCurrentPath(isServer: true)
    }

    // As above, but the path the server goes back to is the one the handshake ran on, which was
    // never probed. The handshake validated it, so it is a path the server can return to.
    func testServerGoesBackToTheHandshakePathWhenThePeerPathFailsValidation() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.becomeServer(handshakeConfirmed: false)
            let handshakePath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: false)
            self.connection.currentPathID = handshakePath
            self.confirmHandshake()

            let newPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: false)
            self.peerSentPacket(number: 10, on: newPath)
            XCTAssertEqual(self.connection.currentPathID, newPath, "Did not follow the peer")
            XCTAssertTrue(
                self.connection.hasPath(handshakePath),
                "Server dropped the handshake path before the new one validated"
            )
            XCTAssertTrue(
                self.connection.testPath(handshakePath) { $0.isValidated },
                "Server probed the handshake path again"
            )

            var now = self.connection.now
            for _ in 0...QUICPath.maximumPendingChallenges {
                now = now.advanced(by: .seconds(60))
                var pendingItems = PendingItems(packetNumberSpace: .applicationData)
                self.connection.fromExternal { eventContext in
                    self.connection.testPath(newPath) {
                        $0.addPathChallenge(to: &pendingItems, now: now, in: &eventContext)
                    }
                }
            }
            XCTAssertEqual(self.connection.testPath(newPath) { $0.state }, .unreachable)

            self.connection.fromExternal { eventContext in
                self.connection.migrationTimerFired(at: now, in: &eventContext)
            }
            XCTAssertEqual(self.connection.currentPathID, handshakePath, "Did not go back to the handshake path")
            XCTAssertFalse(
                self.connection.hasPath(newPath),
                "Server kept the path that failed validation"
            )

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // Until it is validated, everything the server sends on the path it followed the peer onto
    // counts against three times what it received there. A path that is current without having
    // been validated is the handshake path before the handshake has been confirmed, and the
    // handshake enforces its own limit there. A client has no such limit.
    func testServerLimitsWhatItSendsOnAnUnvalidatedCurrentPath() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.becomeServer()
            let oldPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: false)
            let newPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: false)
            self.connection.currentPathID = oldPath
            XCTAssertEqual(self.connection.testPath(oldPath) { $0.state }, .cidAssigned)
            XCTAssertNil(
                self.connection.testPath(oldPath) {
                    self.connection.currentPathAmplificationBudget(on: $0, alreadySent: 0)
                },
                "Handshake path limited"
            )

            self.connection.testPath(newPath) { $0.pathStatistics.increment(.rxBytes, by: 100) }
            self.connection.testPath(newPath) { $0.pathStatistics.increment(.txBytes, by: 50) }
            XCTAssertNil(
                self.connection.testPath(newPath) {
                    self.connection.currentPathAmplificationBudget(on: $0, alreadySent: 0)
                },
                "Limited a path that is not current"
            )

            self.peerSentPacket(number: 10, on: newPath)
            XCTAssertEqual(self.connection.currentPathID, newPath, "Did not follow the peer")
            XCTAssertTrue(self.connection.testPath(newPath) { $0.isProbing })
            XCTAssertEqual(
                self.connection.testPath(newPath) {
                    self.connection.currentPathAmplificationBudget(on: $0, alreadySent: 0)
                },
                250
            )
            XCTAssertEqual(
                self.connection.testPath(newPath) {
                    self.connection.currentPathAmplificationBudget(on: $0, alreadySent: 200)
                },
                50
            )
            XCTAssertEqual(
                self.connection.testPath(newPath) {
                    self.connection.currentPathAmplificationBudget(on: $0, alreadySent: 400)
                },
                0
            )

            let challenge = PendingChallenge(sentTime: self.connection.now)
            self.connection.testPath(newPath) { $0.pendingOutboundChallenges.append(challenge) }
            self.connection.fromExternal { eventContext in
                self.connection.handlePathChallengeResponse(path: newPath, data: challenge.data, in: &eventContext)
            }
            XCTAssertNil(
                self.connection.testPath(newPath) {
                    self.connection.currentPathAmplificationBudget(on: $0, alreadySent: 0)
                },
                "Limited a validated path"
            )

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    func testClientDoesNotLimitWhatItSendsOnTheCurrentPath() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let path = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: false)
            self.connection.testPath(path) { $0.state = .probing }
            self.connection.currentPathID = path
            XCTAssertNil(
                self.connection.testPath(path) {
                    self.connection.currentPathAmplificationBudget(on: $0, alreadySent: 0)
                }
            )
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A client keeps the path it left so that it can go back to it without probing again.
    func testClientMigrationKeepsOldPath() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let oldPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            let newPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: true)

            self.migrate(from: oldPath, to: newPath)

            XCTAssertEqual(
                self.connection.currentPathID,
                newPath,
                "Current path not switched"
            )
            XCTAssertTrue(
                self.connection.hasPath(oldPath),
                "Old path removed"
            )
            XCTAssertTrue(self.connection.testPath(oldPath) { $0.isValidated }, "Old path no longer validated")
            XCTAssertNotNil(
                self.connection.remoteCIDs.retire(connectionID: Self.oldCID),
                "Old path CID retired"
            )

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A path that already has a CID becomes primary: the client probes it, and migrates once the
    // peer answers the challenge.
    func testClientMigratesToNewPrimaryPathOnceValidated() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let oldPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            let newPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: false)
            self.connection.currentPathID = oldPath
            self.connection.testPath(newPath) { $0.pathIsPrimary = true }

            self.connection.fromExternal { eventContext in
                self.connection.handlePathChanged(
                    path: newPath,
                    event: .established,
                    pathProperties: MultiplexingPathProperties(isPrimary: true, isInjected: true),
                    in: &eventContext
                )
            }
            XCTAssertTrue(self.connection.testPath(newPath) { $0.isProbing }, "New primary path not probed")
            XCTAssertEqual(self.connection.currentPathID, oldPath, "Migrated before validation")

            let challenge = PendingChallenge(sentTime: self.connection.now)
            self.connection.testPath(newPath) { $0.pendingOutboundChallenges.append(challenge) }
            self.connection.fromExternal { eventContext in
                self.connection.handlePathChallengeResponse(path: newPath, data: challenge.data, in: &eventContext)
            }

            XCTAssertEqual(self.connection.currentPathID, newPath, "Did not migrate to validated primary path")
            XCTAssertTrue(
                self.connection.hasPath(oldPath),
                "Validated old path removed"
            )

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A path that becomes primary during the handshake is left alone until the handshake is
    // confirmed, and picked up then.
    func testClientWaitsForHandshakeConfirmationBeforeMigrating() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.replaceConnection(parameters: nil, handshakeConfirmed: false)
            let oldPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            let newPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: false)
            self.connection.currentPathID = oldPath
            self.connection.testPath(newPath) { $0.pathIsPrimary = true }

            self.connection.fromExternal { eventContext in
                self.connection.handlePathChanged(
                    path: newPath,
                    event: .established,
                    pathProperties: MultiplexingPathProperties(isPrimary: true, isInjected: true),
                    in: &eventContext
                )
            }
            XCTAssertEqual(
                self.connection.testPath(newPath) { $0.state },
                .cidAssigned,
                "Path probed during the handshake"
            )

            self.confirmHandshake()
            XCTAssertTrue(
                self.connection.testPath(newPath) { $0.isProbing },
                "Path not probed once the handshake was confirmed"
            )

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    func testHandshakeConfirmedInAPacketRunsTheStrategyAfterThePacket() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.replaceConnection(parameters: nil, handshakeConfirmed: false)
            let oldPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            let newPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: false)
            self.connection.currentPathID = oldPath
            self.connection.testPath(newPath) { $0.pathIsPrimary = true }

            self.connection.isHandlingPacket = true
            self.confirmHandshake()
            XCTAssertEqual(
                self.connection.testPath(newPath) { $0.state },
                .cidAssigned,
                "Strategy ran in the middle of the packet"
            )

            self.connection.fromExternal { eventContext in
                self.connection.finishHandlingPacket(in: &eventContext)
            }
            XCTAssertTrue(
                self.connection.testPath(newPath) { $0.isProbing },
                "Path not probed once the packet was handled"
            )
            XCTAssertFalse(self.connection.isHandlingPacket)
            XCTAssertTrue(self.connection.pendingMigrationEvents.isEmpty)

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    func testPathValidatedInAPacketIsMigratedToAfterThePacket() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let oldPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            let newPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: false)
            self.connection.testPath(newPath) { $0.state = .probing }
            self.connection.currentPathID = oldPath
            self.connection.testPath(newPath) { $0.pathIsPrimary = true }

            self.connection.isHandlingPacket = true
            self.validate(newPath)
            XCTAssertTrue(self.connection.testPath(newPath) { $0.isValidated })
            XCTAssertEqual(self.connection.currentPathID, oldPath, "Migrated in the middle of the packet")

            self.connection.fromExternal { eventContext in
                self.connection.finishHandlingPacket(in: &eventContext)
            }
            XCTAssertEqual(self.connection.currentPathID, newPath, "Did not migrate once the packet was handled")

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // An unusable path is torn down by the connection, whatever the strategy, unless it is the
    // current path.
    private func checkPathThatGoesAwayIsTornDown() {
        let currentPath = makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
        let otherPath = makePath(dcid: Self.newCID, sequenceNumber: 2, validated: true)
        connection.currentPathID = currentPath

        connection.fromExternal { eventContext in
            self.connection.handlePathChanged(
                path: otherPath,
                event: .unavailable,
                pathProperties: MultiplexingPathProperties(isPrimary: false, isInjected: true),
                in: &eventContext
            )
        }
        XCTAssertFalse(connection.hasPath(otherPath), "Unavailable path kept")

        // The current path is kept even when it goes away, since there is nothing to move to.
        connection.fromExternal { eventContext in
            self.connection.handlePathChanged(
                path: currentPath,
                event: .unavailable,
                pathProperties: MultiplexingPathProperties(isPrimary: false, isInjected: true),
                in: &eventContext
            )
        }
        XCTAssertTrue(
            connection.hasPath(currentPath),
            "Current path removed"
        )
    }

    func testClientTearsDownPathThatGoesAway() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.checkPathThatGoesAwayIsTornDown()
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    func testServerTearsDownPathThatGoesAway() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.becomeServer()
            self.checkPathThatGoesAwayIsTornDown()
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A client that cannot migrate runs no strategy, but still has its unusable paths torn down.
    func testClientWithoutActiveMigrationTearsDownPathThatGoesAway() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.connection.disableActiveMigrationFromExternalTest()
            self.checkPathThatGoesAwayIsTornDown()
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // Paths that come from the system stay with the connection when they become unusable; only
    // injected paths are torn down.
    func testClientKeepsSystemPathThatGoesAway() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let currentPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            let systemPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: true, injected: false)
            let injectedPath = self.makePath(dcid: Self.otherCID, sequenceNumber: 3, validated: true)
            self.connection.currentPathID = currentPath

            for path in [systemPath, injectedPath] {
                self.sendPathEvent(.unavailable, on: path)
            }

            XCTAssertTrue(self.connection.hasPath(systemPath), "System path torn down")
            XCTAssertEqual(self.connection.testPath(systemPath) { $0.state }, .routeUnavailable)
            XCTAssertFalse(self.connection.hasPath(injectedPath), "Injected path kept")
            XCTAssertEqual(self.connection.currentPathID, currentPath)

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A system path that runs out of probes is reported by the migration timer like any other,
    // but is not torn down.
    func testClientKeepsSystemPathThatRunsOutOfProbes() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let currentPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            let systemPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: false, injected: false)
            self.connection.currentPathID = currentPath
            self.connection.testPath(systemPath) { $0.state = .probing }

            var now = self.connection.now
            for _ in 0...QUICPath.maximumPendingChallenges {
                now = now.advanced(by: .seconds(60))
                var pendingItems = PendingItems(packetNumberSpace: .applicationData)
                self.connection.fromExternal { eventContext in
                    self.connection.testPath(systemPath) {
                        $0.addPathChallenge(to: &pendingItems, now: now, in: &eventContext)
                    }
                }
            }
            XCTAssertEqual(self.connection.testPath(systemPath) { $0.state }, .unreachable)

            self.connection.fromExternal { eventContext in
                self.connection.migrationTimerFired(at: now, in: &eventContext)
            }
            XCTAssertTrue(self.connection.hasPath(systemPath), "System path torn down")
            XCTAssertEqual(self.connection.currentPathID, currentPath)

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A path that failed validation is not brought back by its route being announced again.
    func testUnreachablePathIgnoresAvailableEvent() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let currentPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            let systemPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: true, injected: false)
            self.connection.currentPathID = currentPath
            self.connection.testPath(systemPath) { $0.state = .unreachable }

            self.sendPathEvent(.available(local: nil, remote: nil, path: nil, parameters: nil), on: systemPath)
            XCTAssertEqual(self.connection.testPath(systemPath) { $0.state }, .unreachable)
            XCTAssertTrue(self.connection.hasPath(systemPath), "System path torn down")

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A server tears down unusable paths whether or not they were injected.
    func testServerTearsDownSystemPathThatGoesAway() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.becomeServer()
            let currentPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            let systemPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: true, injected: false)
            self.connection.currentPathID = currentPath

            self.sendPathEvent(.unavailable, on: systemPath)
            XCTAssertFalse(self.connection.hasPath(systemPath), "System path kept")
            XCTAssertEqual(self.connection.currentPathID, currentPath)

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    func testPathPropertiesReflectPath() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let path = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true, injected: false)
            XCTAssertEqual(
                self.connection.testPath(path) { $0.pathProperties },
                MultiplexingPathProperties(isPrimary: false, isInjected: false)
            )
            self.connection.testPath(path) { (path: inout QUICPath) in
                path.pathIsPrimary = true
                path.pathIsInjected = true
            }
            XCTAssertEqual(
                self.connection.testPath(path) { $0.pathProperties },
                MultiplexingPathProperties(isPrimary: true, isInjected: true)
            )

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // The peer sends a non-probing packet on a path that already failed validation. The path is
    // unusable and gets torn down, but not until the datagrams received on it have been handled,
    // since handling them still uses the path and its receive queue.
    func testServerDefersTearingDownThePathItIsReceivingOn() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.becomeServer()
            let currentPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            let failedPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: false)
            self.connection.testPath(failedPath) { $0.state = .probing }
            self.connection.testPath(failedPath) { $0.state = .unreachable }
            self.connection.currentPathID = currentPath

            self.connection.receivingPathID = failedPath
            self.peerSentPacket(number: 10, on: failedPath)
            XCTAssertTrue(
                self.connection.hasPath(failedPath),
                "Path torn down while its datagrams were being handled"
            )
            XCTAssertEqual(self.connection.deferredTeardownPathIDs, [failedPath])
            XCTAssertEqual(self.connection.currentPathID, currentPath, "Moved to an unusable path")

            self.connection.fromExternal { eventContext in
                self.connection.finishReceiving(in: &eventContext)
            }
            XCTAssertNil(self.connection.receivingPathID)
            XCTAssertTrue(self.connection.deferredTeardownPathIDs.isEmpty)
            XCTAssertFalse(
                self.connection.hasPath(failedPath),
                "Unusable path kept after its datagrams were handled"
            )
            XCTAssertEqual(self.connection.currentPathID, currentPath, "Current path changed")

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // Makes `currentPath` current with the peer on it, and asks for every other path to be torn
    // down while datagrams received on `receivingPath` are being handled.
    private func deferTearingDown(
        _ receivingPath: MultiplexingPathIdentifier,
        keeping currentPath: MultiplexingPathIdentifier
    ) {
        connection.currentPathID = currentPath
        connection.receivingPathID = receivingPath
        peerSentPacket(number: 10, on: currentPath)
        XCTAssertTrue(
            connection.hasPath(receivingPath),
            "Path torn down while its datagrams were being handled"
        )
        XCTAssertEqual(connection.deferredTeardownPathIDs, [receivingPath])
    }

    // A path the server no longer wants is torn down once its datagrams have been handled, even
    // though it is still usable.
    func testServerTearsDownADeferredPathItStillDoesNotWant() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.becomeServer()
            let currentPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            let otherPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: true)
            self.deferTearingDown(otherPath, keeping: currentPath)

            self.connection.fromExternal { eventContext in
                self.connection.finishReceiving(in: &eventContext)
            }
            XCTAssertFalse(self.connection.hasPath(otherPath), "Unwanted path kept")
            XCTAssertEqual(self.connection.currentPathID, currentPath, "Current path changed")

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // Later datagrams on the path the server was going to tear down move the peer, and the server,
    // back to it. It is the current path by the time they have been handled, so it stays.
    func testServerKeepsADeferredPathThatBecameCurrent() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.becomeServer()
            let currentPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            let otherPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: true)
            self.deferTearingDown(otherPath, keeping: currentPath)

            self.peerSentPacket(number: 11, on: otherPath)
            XCTAssertEqual(self.connection.currentPathID, otherPath, "Did not follow the peer")

            self.connection.fromExternal { eventContext in
                self.connection.finishReceiving(in: &eventContext)
            }
            XCTAssertTrue(
                self.connection.hasPath(otherPath),
                "Current path torn down"
            )
            XCTAssertEqual(self.connection.currentPathID, otherPath, "Current path changed")
            XCTAssertFalse(self.connection.hasPath(currentPath), "Path the peer left kept")

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // As above, but the server cannot follow the peer yet, as the peer has issued no spare CID.
    // The path the peer is on stays, waiting for one.
    func testServerKeepsADeferredPathThePeerMovedTo() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.becomeServer()
            let currentPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            let otherPath = self.makePath(
                dcid: Self.newCID,
                sequenceNumber: 2,
                validated: false,
                assignCID: false,
                registerCID: false
            )
            self.deferTearingDown(otherPath, keeping: currentPath)

            self.peerSentPacket(number: 11, on: otherPath)
            XCTAssertEqual(
                self.connection.testPath(otherPath) { $0.state },
                .routeEstablished,
                "Path got a CID the peer never issued"
            )
            XCTAssertEqual(self.connection.currentPathID, currentPath)

            self.connection.fromExternal { eventContext in
                self.connection.finishReceiving(in: &eventContext)
            }
            XCTAssertTrue(
                self.connection.hasPath(otherPath),
                "Path the peer moved to torn down"
            )
            XCTAssertEqual(self.connection.currentPathID, currentPath, "Current path changed")

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A closed connection has no current path. Its paths going away is not a migration event, and
    // they are cleaned up with the connection.
    func testNoMigrationWithoutACurrentPath() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let path = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            self.connection.currentPathID = nil

            self.connection.fromExternal { eventContext in
                self.connection.handlePathChanged(
                    path: path,
                    event: .unavailable,
                    pathProperties: MultiplexingPathProperties(isPrimary: false, isInjected: true),
                    in: &eventContext
                )
            }
            XCTAssertTrue(self.connection.hasPath(path), "Path torn down")

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A connection that received a CONNECTION_CLOSE keeps its current path while it waits to drain,
    // but it has already told the flows it disconnected, so a packet from the peer on another path
    // must not move it there.
    func testServerDoesNotMigrateWhileClosing() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.becomeServer()
            let currentPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            let newPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: false, assignCID: false)
            self.connection.currentPathID = currentPath
            self.connection.state = .closing

            self.peerSentPacket(number: 10, on: newPath)

            XCTAssertEqual(self.connection.currentPathID, currentPath, "Migrated while closing")
            XCTAssertEqual(
                self.connection.testPath(newPath) { $0.state },
                .routeEstablished,
                "Path probed while closing"
            )
            XCTAssertTrue(self.connection.hasPath(currentPath))
            XCTAssertTrue(self.connection.hasPath(newPath))

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // The system can report a path change while the connection drains. A client does not move to
    // a new primary path then either.
    func testClientDoesNotMigrateWhileDraining() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let currentPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            let newPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: true)
            self.connection.currentPathID = currentPath
            self.connection.testPath(newPath) { $0.pathIsPrimary = true }
            self.connection.state = .draining

            self.connection.fromExternal { eventContext in
                self.connection.handlePathChanged(
                    path: newPath,
                    event: .established,
                    pathProperties: MultiplexingPathProperties(isPrimary: true, isInjected: true),
                    in: &eventContext
                )
            }

            XCTAssertEqual(self.connection.currentPathID, currentPath, "Migrated while draining")

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // Losing the current path moves the client to the validated primary path, and the path it lost
    // is torn down once it is no longer current.
    func testClientFailsOverAndTearsDownTheLostPath() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let lostPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            let standbyPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: true)
            self.connection.currentPathID = lostPath
            self.connection.testPath(standbyPath) { $0.pathIsPrimary = true }

            self.connection.fromExternal { eventContext in
                self.connection.handlePathChanged(
                    path: lostPath,
                    event: .unavailable,
                    pathProperties: MultiplexingPathProperties(isPrimary: false, isInjected: true),
                    in: &eventContext
                )
            }

            XCTAssertEqual(self.connection.currentPathID, standbyPath, "Did not fail over")
            XCTAssertFalse(self.connection.hasPath(lostPath), "Lost path kept")

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // `Timer` fires an entry up to `Timer.timerThreshold` before its deadline and disables it
    // first, so the migration handler can be woken with an instant that precedes the challenge it
    // woke for. It must re-arm anyway; otherwise probing stalls on an otherwise idle path until an
    // unrelated event happens to arm the timer again.
    func testMigrationTimerRearmsWhenFiredInsideTimerLeeway() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let path = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: false)
            self.connection.currentPathID = path
            self.connection.testPath(path) { $0.state = .probing }

            // Send the first challenge, which sets the next challenge deadline and arms the timer.
            let base = NetworkClock.Instant.testBase
            var pendingItems = PendingItems(packetNumberSpace: .applicationData)
            self.connection.fromExternal { eventContext in
                self.connection.testPath(path) {
                    $0.addPathChallenge(to: &pendingItems, now: base, in: &eventContext)
                    self.connection.forwardMigrationTimerResetRequest(from: &$0)
                }
                // The path asks for the migration timer to be armed once it is no longer borrowed
                self.connection.resetMigrationTimerIfPending(in: &eventContext)
            }
            guard let nextChallengeTime = (self.connection.testPath(path) { $0.nextChallengeTime }) else {
                XCTFail("First challenge did not schedule a follow-up")
                expectation.fulfill()
                return
            }
            XCTAssertEqual(self.connection.timer.nextDeadline, nextChallengeTime)

            // Wake one microsecond early, which is inside the leeway window `Timer` allows. Go
            // through `Timer.timerFired`, since that is what disables the entry before handing the
            // instant to the handler.
            self.connection.fromExternal { eventContext in
                self.connection.timer.timerFired(
                    at: nextChallengeTime.advanced(by: .microseconds(-1)),
                    in: &eventContext
                )
            }

            XCTAssertEqual(
                self.connection.timer.nextDeadline,
                nextChallengeTime,
                "Migration timer left disarmed after an early fire"
            )

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A reset of the migration timer after a packet sends the challenges that are due. If that is more than a
    // probing path may send, the path becomes unreachable, and when it is the current path the
    // strategy has to be told, or the connection stays on a dead path with the timer disarmed.
    func testTimerResetAfterAPacketReportsAPathItMadeUnreachable() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let deadPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: false)
            let standbyPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: true)
            self.connection.currentPathID = deadPath
            self.connection.testPath(deadPath) { $0.state = .probing }
            self.connection.testPath(standbyPath) { $0.pathIsPrimary = true }

            // Use up every challenge the path may send, and then ask for one more, which is what the send
            // inside the timer reset does: the path gives up and becomes unreachable. The send builds
            // packets, where the strategy cannot run, so nothing has reported it.
            var now = self.connection.now
            for _ in 0...QUICPath.maximumPendingChallenges {
                now = now.advanced(by: .seconds(60))
                var pendingItems = PendingItems(packetNumberSpace: .applicationData)
                self.connection.fromExternal { eventContext in
                    self.connection.testPath(deadPath) {
                        $0.addPathChallenge(to: &pendingItems, now: now, in: &eventContext)
                    }
                }
            }
            XCTAssertEqual(self.connection.testPath(deadPath) { $0.state }, .unreachable)
            XCTAssertEqual(self.connection.currentPathID, deadPath)

            // The timer reset that follows a packet has to report the dead path
            now = now.advanced(by: .seconds(60))
            self.connection.migrationWork.migrationTimerResetPending = true
            self.connection.migrationWork.migrationTimerResetNow = now
            self.connection.fromExternal { eventContext in
                self.connection.resetMigrationTimerIfPending(in: &eventContext)
            }

            XCTAssertEqual(
                self.connection.currentPathID,
                standbyPath,
                "Stayed on a path the timer reset made unreachable"
            )

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // What a packet from the peer says about where the peer is: the newest one counts, an older one does not
    func testNotePeerPacketReportsWhereThePeerIs() {
        var migration = Migration(isServer: true)
        XCTAssertEqual(
            migration.notePeerPacket(number: 5, on: 1),
            .peerMovedToPath,
            "The first packet puts the peer on a path"
        )
        XCTAssertEqual(migration.notePeerPacket(number: 6, on: 1), .peerStayedOnPath)
        XCTAssertEqual(migration.notePeerPacket(number: 7, on: 2), .peerMovedToPath)
        XCTAssertEqual(migration.peerPathID, 2)
        // An older packet from the old path does not move the peer back
        XCTAssertEqual(migration.notePeerPacket(number: 6, on: 1), .olderThanLatest)
        XCTAssertEqual(migration.notePeerPacket(number: 7, on: 1), .olderThanLatest, "The same number is not newer")
        XCTAssertEqual(migration.peerPathID, 2)
    }

    // MARK: - Path recovery

    // A client that lost its path and has nothing to try starts the timer, at the system's timeout when it set none
    // of its own. Moving to a path stops it, so it does not close the connection later.
    func testPathRecoveryTimerIsCancelledWhenAPathComesBack() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.connection.setIdleTimeoutsFromExternalTest(local: .seconds(30), remote: .seconds(30))
            let lostPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            // Not validated yet: a client moves at once to a path it has validated, so this one has to be probed first
            let newPath = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: false)
            self.connection.currentPathID = lostPath

            self.sendPathEvent(.unavailable, on: lostPath)
            XCTAssertTrue(self.connection.isPathRecoveryTimerArmed, "Path recovery timer not armed")

            self.connection.testPath(newPath) { $0.pathIsPrimary = true }
            self.sendPathEvent(.established, on: newPath)
            self.validate(newPath)
            XCTAssertEqual(self.connection.currentPathID, newPath, "Did not migrate to the new path")
            XCTAssertFalse(self.connection.isPathRecoveryTimerArmed, "Path recovery timer not cancelled")

            self.firePathRecoveryTimer(after: self.connection.pathRecoveryDuration)
            XCTAssertEqual(self.connection.state, .connected, "Connection closed by a cancelled timer")

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // Without an idle timeout, a connection that left the timeout to the system waits for a path for as long as it
    // takes: nothing else would ever end the wait.
    func testPathRecoveryTimerIsNotArmedWithoutAnIdleTimeout() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let path = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            self.connection.currentPathID = path

            self.sendPathEvent(.unavailable, on: path)
            XCTAssertTrue(self.connection.migration.notifiedLostPath)
            XCTAssertFalse(self.connection.isPathRecoveryTimerArmed, "Armed with no idle timeout")

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A path can still be injected, so a client that set a timeout waits it out before closing.
    func testPathRecoveryTimerUsesTheConfiguredTimeout() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.connection.pathRecoveryTimeout = .timeout(.seconds(5))
            self.connection.ignorePathErrors = true
            let path = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            self.connection.currentPathID = path

            self.sendPathEvent(.unavailable, on: path)
            XCTAssertTrue(self.connection.isPathRecoveryTimerArmed, "Path recovery timer not armed")

            self.firePathRecoveryTimer(after: .seconds(4))
            XCTAssertEqual(self.connection.state, .connected, "Connection closed before the configured timeout")
            self.firePathRecoveryTimer(after: .seconds(5))
            XCTAssertEqual(self.connection.state, .closing, "Connection not closed at the configured timeout")
            XCTAssertEqual(self.connection.errorToReport, .posix(ETIMEDOUT))

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    func testDisabledPathRecoveryTimerIsNeverArmed() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.connection.pathRecoveryTimeout = .disabled
            self.connection.setIdleTimeoutsFromExternalTest(local: .seconds(30), remote: .seconds(30))
            let path = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            self.connection.currentPathID = path

            self.sendPathEvent(.unavailable, on: path)
            XCTAssertFalse(self.connection.isPathRecoveryTimerArmed, "Disabled path recovery timer armed")

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // MARK: - Connection IDs

    // Leaving any of the states that hold a CID retires it, once; moving between them does not.
    func testLeavingAStateThatHoldsACIDRetiresIt() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let transitions: [(from: QUICPathState, to: QUICPathState)] = [
                (.cidAssigned, .routeEstablished),
                (.cidAssigned, .routeUnavailable),
                (.probing, .unreachable),
                (.probing, .routeEstablished),
                (.probing, .routeUnavailable),
                (.validated, .unreachable),
                (.validated, .closing),
                (.validated, .routeEstablished),
                (.validated, .routeUnavailable),
            ]
            for (index, transition) in transitions.enumerated() {
                let sequence = UInt64(index + 1)
                let cid = Self.cid(UInt8(sequence))
                let path = self.makePath(dcid: cid, sequenceNumber: sequence, validated: false)
                if transition.from != .cidAssigned {
                    self.connection.testPath(path) { $0.state = .probing }
                }
                if transition.from == .validated {
                    self.connection.testPath(path) { $0.state = .validated }
                }
                XCTAssertEqual(self.connection.testPath(path) { $0.state }, transition.from)
                XCTAssertTrue(self.queuedRetirements.isEmpty, "Retired a CID while holding it")

                self.connection.testPath(path) { $0.state = transition.to }
                let label = "\(transition.from) -> \(transition.to)"
                XCTAssertEqual(self.queuedRetirements, [sequence], label)
                XCTAssertNil(self.connection.testPath(path) { $0.dcid }, label)
                XCTAssertNil(self.connection.remoteCIDs.find(connectionID: cid), label)

                // The CID is gone, so leaving the next state retires nothing more.
                self.connection.testPath(path) { $0.state = .routeUnavailable }
                XCTAssertEqual(self.queuedRetirements, [sequence], label)

                self.connection.queuedRetireConnectionIDSequences.removeAll()
                if let removed = self.connection.removePath(path) { removed.destroyFromExternalTest() }
            }
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A path that runs out of probes becomes unreachable while a packet is being built, and its
    // CID is retired like any other. It used to be looked up among our own CIDs and never retired.
    func testPathThatRunsOutOfProbesRetiresItsCID() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let currentPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            let path = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: false)
            self.connection.currentPathID = currentPath
            self.connection.testPath(path) { $0.state = .probing }

            var now = self.connection.now
            for _ in 0...QUICPath.maximumPendingChallenges {
                now = now.advanced(by: .seconds(60))
                var pendingItems = PendingItems(packetNumberSpace: .applicationData)
                self.connection.fromExternal { eventContext in
                    self.connection.testPath(path) {
                        $0.addPathChallenge(to: &pendingItems, now: now, in: &eventContext)
                    }
                }
            }
            XCTAssertEqual(self.connection.testPath(path) { $0.state }, .unreachable)
            XCTAssertEqual(self.queuedRetirements, [2])
            XCTAssertNil(self.connection.remoteCIDs.find(connectionID: Self.newCID))

            // The next send picks the frame up.
            var applicationPendingItems = PendingItems(packetNumberSpace: .applicationData)
            self.connection.addQueuedRetireConnectionIDs(to: &applicationPendingItems)
            XCTAssertEqual(applicationPendingItems.retireConnectionIDs.map(\.sequence), [2])
            XCTAssertTrue(self.queuedRetirements.isEmpty)

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A peer that issued only two CIDs: one each for Wi-Fi and cell. Going back and forth between
    // them needs no new CID, and neither path gives its CID up.
    func testClientMovesBetweenTwoKeptPathsWithoutNewCIDs() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let wifi = self.makePath(dcid: Self.cid(1), sequenceNumber: 1, validated: true)
            let cell = self.makePath(dcid: Self.cid(2), sequenceNumber: 2, validated: true)
            self.connection.currentPathID = wifi

            for (to, from) in [(cell, wifi), (wifi, cell), (cell, wifi), (wifi, cell)] {
                self.connection.testPath(from) { $0.pathIsPrimary = false }
                self.connection.testPath(to) { $0.pathIsPrimary = true }
                self.connection.fromExternal { eventContext in
                    self.connection.runMigrationStrategy(events: [.pathChanged(to)], in: &eventContext)
                }
                XCTAssertEqual(self.connection.currentPathID, to, "Did not move to path \(to)")
                XCTAssertTrue(self.connection.testPath(from) { $0.isValidated }, "Path left behind lost its validation")
            }
            XCTAssertEqual(self.connection.testPath(wifi) { $0.dcid }, Self.cid(1))
            XCTAssertEqual(self.connection.testPath(cell) { $0.dcid }, Self.cid(2))
            XCTAssertTrue(self.queuedRetirements.isEmpty, "Retired a CID")
            XCTAssertEqual(self.connection.remoteCIDs.count, 2)

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A third path becomes primary while the peer's two CIDs are held by Wi-Fi and cell. It waits
    // in routeEstablished until Wi-Fi goes away, which retires its CID, and the peer replaces it.
    func testNewPrimaryPathWaitsForACID() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let wifi = self.makePath(dcid: Self.cid(1), sequenceNumber: 1, validated: true)
            let cell = self.makePath(dcid: Self.cid(2), sequenceNumber: 2, validated: true)
            let newWifi = self.makePath(
                dcid: Self.cid(3),
                sequenceNumber: 3,
                validated: false,
                assignCID: false,
                registerCID: false
            )
            self.connection.currentPathID = wifi
            for _ in [wifi, cell, newWifi] {}
            self.connection.testPath(wifi) { $0.pathIsPrimary = false }
            self.connection.testPath(newWifi) { $0.pathIsPrimary = true }

            self.connection.fromExternal { eventContext in
                self.connection.runMigrationStrategy(events: [.pathChanged(newWifi)], in: &eventContext)
            }
            XCTAssertEqual(
                self.connection.testPath(newWifi) { $0.state },
                .routeEstablished,
                "Path got a CID the peer never issued"
            )
            XCTAssertEqual(self.connection.currentPathID, wifi)

            self.connection.fromExternal { eventContext in
                self.connection.handlePathChanged(
                    path: wifi,
                    event: .unavailable,
                    pathProperties: MultiplexingPathProperties(isPrimary: false, isInjected: true),
                    in: &eventContext
                )
            }
            // The client does not wait for the primary path with its own gone: it moves to the validated one
            XCTAssertEqual(self.connection.currentPathID, cell, "Did not fail over to the validated path")
            XCTAssertFalse(
                self.connection.remoteCIDs.contains(where: { $0.connectionID == Self.cid(1) }),
                "Lost path did not give up its CID"
            )
            XCTAssertEqual(self.connection.testPath(newWifi) { $0.state }, .routeEstablished)

            // The peer replaces the retired CID.
            XCTAssertTrue(self.newConnectionID(sequence: 4))
            XCTAssertEqual(
                self.connection.testPath(newWifi) { $0.dcid },
                Self.cid(4),
                "Waiting path did not get the new CID"
            )
            XCTAssertTrue(self.connection.testPath(newWifi) { $0.isProbing }, "Waiting path not probed")

            self.validate(newWifi)
            XCTAssertEqual(self.connection.currentPathID, newWifi, "Did not move to the new primary path")
            XCTAssertFalse(self.connection.hasPath(wifi), "Lost path kept")
            XCTAssertTrue(self.connection.testPath(cell) { $0.isValidated }, "Kept path lost its validation")
            XCTAssertEqual(self.connection.testPath(cell) { $0.dcid }, Self.cid(2))

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // The peer retires the CID a kept validated path is using. The path takes a spare one and
    // stays validated, like the current path does.
    func testRetiredCIDOnAKeptPathIsReplacedInPlace() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let wifi = self.makePath(dcid: Self.cid(1), sequenceNumber: 1, validated: true)
            let cell = self.makePath(dcid: Self.cid(2), sequenceNumber: 2, validated: true)
            try? self.connection.remoteCIDs.insert(
                sequenceNumber: 3,
                connectionID: Self.cid(3),
                token: QUICStatelessResetToken(Array(repeating: 3, count: 16))!
            )
            self.connection.currentPathID = wifi

            XCTAssertTrue(self.newConnectionID(sequence: 4, retirePriorTo: 3))

            let newCIDs = [Self.cid(3), Self.cid(4)]
            XCTAssertTrue(self.connection.testPath(wifi) { $0.isValidated })
            XCTAssertTrue(self.connection.testPath(cell) { $0.isValidated }, "Kept path lost its validation")
            XCTAssertTrue(
                newCIDs.contains { $0 == self.connection.testPath(wifi) { $0.dcid } },
                "Current path kept a retired CID"
            )
            XCTAssertTrue(
                newCIDs.contains { $0 == self.connection.testPath(cell) { $0.dcid } },
                "Kept path kept a retired CID"
            )
            XCTAssertNotEqual(
                self.connection.testPath(wifi) { $0.dcid },
                self.connection.testPath(cell) { $0.dcid },
                "Two paths share a CID"
            )
            XCTAssertTrue(self.queuedRetirements.isEmpty, "Retired a CID the peer already retired")

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // With no spare CID, the kept path whose CID the peer retired waits for one, and retires
    // nothing itself: the peer's retirement already did.
    func testKeptPathWithoutASpareCIDWaitsForOne() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let wifi = self.makePath(dcid: Self.cid(1), sequenceNumber: 1, validated: true)
            let cell = self.makePath(dcid: Self.cid(2), sequenceNumber: 2, validated: true)
            self.connection.currentPathID = wifi

            XCTAssertTrue(self.newConnectionID(sequence: 3, retirePriorTo: 3))

            XCTAssertEqual(
                self.connection.testPath(wifi) { $0.dcid },
                Self.cid(3),
                "Current path not given the new CID"
            )
            XCTAssertEqual(self.connection.testPath(cell) { $0.state }, .routeEstablished)
            XCTAssertNil(self.connection.testPath(cell) { $0.dcid })
            XCTAssertTrue(self.queuedRetirements.isEmpty, "Retired a CID the peer already retired")

            // The next CID goes to it. It is not primary, so the client does not probe it.
            XCTAssertTrue(self.newConnectionID(sequence: 4))
            XCTAssertEqual(
                self.connection.testPath(cell) { $0.state },
                .routeEstablished,
                "Client brought up a path that is not primary"
            )
            self.connection.testPath(cell) { $0.pathIsPrimary = true }
            self.connection.testPath(wifi) { $0.pathIsPrimary = false }
            self.connection.fromExternal { eventContext in
                self.connection.runMigrationStrategy(events: [.pathChanged(cell)], in: &eventContext)
            }
            XCTAssertEqual(self.connection.testPath(cell) { $0.dcid }, Self.cid(4))
            XCTAssertTrue(self.connection.testPath(cell) { $0.isProbing })

            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // MARK: - Priority, loss and fallback

    // A path's announcement carries the interface and priority it was added with, and priorities then decide
    // between paths in place of the system's idea of which is primary.
    func testAvailablePathTakesItsInterfaceAndPriority() throws {
        let interface = try makeInterface(2)
        let expectation = XCTestExpectation()
        connection.context.async {
            let currentPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            self.connection.currentPathID = currentPath
            let newPath = self.connection.addTestPath(QUICPath.makeFromExternalTest(parent: self.connection))

            self.connection.fromExternal { eventContext in
                self.connection.handlePathChanged(
                    path: newPath,
                    event: .available(local: nil, remote: nil, path: nil, parameters: nil),
                    pathProperties: MultiplexingPathProperties(
                        isPrimary: false,
                        isInjected: true,
                        priority: 7,
                        interface: interface
                    ),
                    in: &eventContext
                )
            }

            XCTAssertEqual(self.connection.testPath(newPath) { $0.priority }, 7)
            XCTAssertEqual(self.connection.testPath(newPath) { $0.interface }, interface)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    func testInteractiveClientMovesOffAPathAfterProbeTimeouts() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.connection.migration.strategy = Migration.strategy(isServer: false, multipathService: .interactive)
            let (current, standby) = self.makeCurrentAndStandbyPaths()

            self.simulateProbeTimeoutCount(self.connection.migration.ptoThreshold - 1, on: current)
            XCTAssertFalse(self.connection.testPath(current) { $0.isLossy }, "Path lossy before the threshold")
            XCTAssertEqual(self.connection.currentPathID, current)

            self.simulateProbeTimeoutCount(self.connection.migration.ptoThreshold, on: current)
            XCTAssertTrue(self.connection.testPath(current) { $0.isLossy }, "Path not lossy at the threshold")
            XCTAssertEqual(self.connection.currentPathID, standby, "Did not move off the lossy path")
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    func testHandoverClientIgnoresProbeTimeouts() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.connection.migration.strategy = Migration.strategy(isServer: false, multipathService: .handover)
            let (current, _) = self.makeCurrentAndStandbyPaths()
            self.simulateProbeTimeoutCount(self.connection.migration.ptoThreshold + 2, on: current)
            XCTAssertFalse(self.connection.testPath(current) { $0.isLossy })
            XCTAssertEqual(self.connection.currentPathID, current)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    func testServerIgnoresProbeTimeouts() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.becomeServer()
            self.connection.migration.strategy = Migration.strategy(isServer: false, multipathService: .interactive)
            let (current, _) = self.makeCurrentAndStandbyPaths()
            self.simulateProbeTimeoutCount(self.connection.migration.ptoThreshold, on: current)
            XCTAssertFalse(self.connection.testPath(current) { $0.isLossy })
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    func testUnansweredKeepalivesMarkTheCurrentPathLossyUntilTheyAreAnswered() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.connection.migration.strategy = Migration.strategy(isServer: false, multipathService: .interactive)
            let current = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true, injected: false)
            self.connection.currentPathID = current

            self.connection.unackedKeepaliveCount = self.connection.migration.keepaliveThreshold
            self.connection.fromExternal { eventContext in
                self.connection.keepaliveOutstandingChanged(in: &eventContext)
            }
            XCTAssertTrue(self.connection.testPath(current) { $0.isLossy })

            self.connection.unackedKeepaliveCount = 0
            self.connection.keepaliveAcknowledged()
            XCTAssertFalse(self.connection.testPath(current) { $0.isLossy })
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    func testUnansweredKeepalivesMoveTheClientToAnotherPath() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.connection.migration.strategy = Migration.strategy(isServer: false, multipathService: .interactive)
            let (current, standby) = self.makeCurrentAndStandbyPaths()
            self.connection.unackedKeepaliveCount = self.connection.migration.keepaliveThreshold
            self.connection.fromExternal { eventContext in
                self.connection.keepaliveOutstandingChanged(in: &eventContext)
            }
            XCTAssertTrue(self.connection.testPath(current) { $0.isLossy })
            XCTAssertEqual(self.connection.currentPathID, standby)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // Whichever way the probe timeout count goes back to zero, the path is no longer lossy for it.
    func testResettingTheProbeTimeoutCountClearsALossyPath() {
        let expectation = XCTestExpectation()
        connection.context.async {
            self.connection.migration.strategy = Migration.strategy(isServer: false, multipathService: .interactive)
            let current = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true, injected: false)
            self.connection.currentPathID = current

            self.simulateProbeTimeoutCount(self.connection.migration.ptoThreshold, on: current)
            XCTAssertTrue(self.connection.testPath(current) { $0.isLossy })

            self.connection.testPath(current) { (path: inout QUICPath) in
                self.connection.recovery.resetPTOCount(path: &path)
            }
            XCTAssertEqual(self.connection.testPath(current) { $0.recoveryState.PTOCount }, 0)
            XCTAssertFalse(
                self.connection.testPath(current) { $0.isLossy },
                "A path whose count was reset stayed lossy"
            )
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // The system advises falling back, and insists: the connection moves as soon as the path is validated.
    func testPreferredFallbackMovesToTheAdvisedPath() throws {
        let interface = try makeInterface(2)
        let expectation = XCTestExpectation()
        connection.context.async {
            let (current, standby) = self.makeCurrentAndStandbyPaths()
            self.connection.testPath(standby) { $0.interface = interface }

            self.connection.fromExternal { eventContext in
                self.connection.handleFallbackChanged(
                    FallbackAdvice(interface: interface, shouldFallback: true, isPreferred: true),
                    in: &eventContext
                )
            }
            XCTAssertTrue(self.connection.testPath(standby) { $0.isFallback })
            XCTAssertEqual(self.connection.currentPathID, standby, "Did not fall back")
            XCTAssertFalse(self.connection.testPath(current) { $0.isFallback })
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // The current path is not poor enough yet, so the fallback waits.
    func testFallbackWaitsForTheCurrentPathToGetSlow() throws {
        let interface = try makeInterface(2)
        let expectation = XCTestExpectation()
        connection.context.async {
            let (current, standby) = self.makeCurrentAndStandbyPaths()
            self.connection.testPath(standby) { $0.interface = interface }
            self.connection.testPath(current) { $0.rtt.smoothedRTT = .milliseconds(20) }

            self.connection.fromExternal { eventContext in
                self.connection.handleFallbackChanged(
                    FallbackAdvice(interface: interface, shouldFallback: true),
                    in: &eventContext
                )
            }
            XCTAssertTrue(self.connection.testPath(standby) { $0.pendingFallback })
            XCTAssertFalse(self.connection.testPath(standby) { $0.isFallback })
            XCTAssertEqual(self.connection.currentPathID, current, "Moved before the current path was poor")

            // Once the current path's round trips are slow the fallback goes ahead
            self.connection.testPath(current) { $0.rtt.smoothedRTT = .milliseconds(200) }
            self.connection.checkFallbackRTT()
            XCTAssertTrue(self.connection.testPath(standby) { $0.isFallback })
            XCTAssertFalse(self.connection.testPath(standby) { $0.pendingFallback })
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    func testWeakOrWithdrawnFallbackAdviceDoesNotMove() throws {
        let interface = try makeInterface(2)
        let expectation = XCTestExpectation()
        connection.context.async {
            let (current, standby) = self.makeCurrentAndStandbyPaths()
            self.connection.testPath(standby) { $0.interface = interface }

            self.connection.fromExternal { eventContext in
                self.connection.handleFallbackChanged(
                    FallbackAdvice(interface: interface, shouldFallback: true, isWeak: true, isPreferred: true),
                    in: &eventContext
                )
            }
            XCTAssertFalse(self.connection.testPath(standby) { $0.isFallback })
            XCTAssertFalse(self.connection.testPath(standby) { $0.pendingFallback })
            XCTAssertEqual(self.connection.currentPathID, current)

            self.connection.testPath(standby) { $0.pendingFallback = true }
            self.connection.fromExternal { eventContext in
                self.connection.handleFallbackChanged(
                    FallbackAdvice(interface: nil, shouldFallback: false),
                    in: &eventContext
                )
            }
            XCTAssertFalse(
                self.connection.testPath(standby) { $0.pendingFallback },
                "Withdrawn advice left a path pending"
            )
            XCTAssertEqual(self.connection.currentPathID, current)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    func testServerIgnoresFallbackAdvice() throws {
        let interface = try makeInterface(2)
        let expectation = XCTestExpectation()
        connection.context.async {
            self.becomeServer()
            let (current, standby) = self.makeCurrentAndStandbyPaths()
            self.connection.testPath(standby) { $0.interface = interface }
            self.connection.fromExternal { eventContext in
                self.connection.handleFallbackChanged(
                    FallbackAdvice(interface: interface, shouldFallback: true, isPreferred: true),
                    in: &eventContext
                )
            }
            XCTAssertFalse(self.connection.testPath(standby) { $0.isFallback })
            XCTAssertEqual(self.connection.currentPathID, current)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // A path that arrives after the advice about its interface is moved to.
    func testFallbackAdviceIsAppliedToAPathThatArrivesLater() throws {
        let interface = try makeInterface(2)
        let expectation = XCTestExpectation()
        connection.context.async {
            let currentPath = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true)
            self.connection.currentPathID = currentPath

            self.connection.fromExternal { eventContext in
                self.connection.handleFallbackChanged(
                    FallbackAdvice(interface: interface, shouldFallback: true, isPreferred: true),
                    in: &eventContext
                )
            }
            let newPath = self.connection.addTestPath(QUICPath.makeFromExternalTest(parent: self.connection))
            self.connection.fromExternal { eventContext in
                self.connection.handlePathChanged(
                    path: newPath,
                    event: .available(local: nil, remote: nil, path: nil, parameters: nil),
                    pathProperties: MultiplexingPathProperties(
                        isPrimary: false,
                        isInjected: true,
                        interface: interface
                    ),
                    in: &eventContext
                )
            }
            XCTAssertTrue(self.connection.testPath(newPath) { $0.isFallback })
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // Advice about another interface withdraws what the earlier advice set on the paths it was about.
    func testFallbackAdviceForAnotherInterfaceClearsTheEarlierPath() throws {
        let first = try makeInterface(2)
        let second = try makeInterface(3)
        let expectation = XCTestExpectation()
        connection.context.async {
            let (current, standby) = self.makeCurrentAndStandbyPaths()
            let third = self.makePath(dcid: Self.otherCID, sequenceNumber: 3, validated: true, injected: false)
            self.connection.testPath(current) { $0.rtt.smoothedRTT = .milliseconds(20) }
            self.connection.testPath(standby) { $0.interface = first }
            self.connection.testPath(third) { $0.interface = second }

            self.connection.fromExternal { eventContext in
                self.connection.handleFallbackChanged(
                    FallbackAdvice(interface: first, shouldFallback: true),
                    in: &eventContext
                )
            }
            XCTAssertTrue(self.connection.testPath(standby) { $0.pendingFallback })

            self.connection.fromExternal { eventContext in
                self.connection.handleFallbackChanged(
                    FallbackAdvice(interface: second, shouldFallback: true),
                    in: &eventContext
                )
            }
            XCTAssertFalse(
                self.connection.testPath(standby) { $0.pendingFallback },
                "The path of the earlier advice is still waiting to be fallen back to"
            )
            XCTAssertFalse(self.connection.testPath(standby) { $0.isFallback })
            XCTAssertTrue(self.connection.testPath(third) { $0.pendingFallback })
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // Advice about an interface with no path yet still withdraws the earlier advice.
    func testFallbackAdviceForAnInterfaceWithNoPathClearsTheEarlierPath() throws {
        let first = try makeInterface(2)
        let nowhere = try makeInterface(9)
        let expectation = XCTestExpectation()
        connection.context.async {
            let (current, standby) = self.makeCurrentAndStandbyPaths()
            self.connection.testPath(current) { $0.rtt.smoothedRTT = .milliseconds(20) }
            self.connection.testPath(standby) { $0.interface = first }

            self.connection.fromExternal { eventContext in
                self.connection.handleFallbackChanged(
                    FallbackAdvice(interface: first, shouldFallback: true),
                    in: &eventContext
                )
            }
            XCTAssertTrue(self.connection.testPath(standby) { $0.pendingFallback })
            self.connection.fromExternal { eventContext in
                self.connection.handleFallbackChanged(
                    FallbackAdvice(interface: nowhere, shouldFallback: true),
                    in: &eventContext
                )
            }
            XCTAssertFalse(self.connection.testPath(standby) { $0.pendingFallback })
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // Once on the fallback path, the connection does not go back to the primary path it left, and then out again.
    func testClientDoesNotBounceBetweenPrimaryAndFallbackPaths() throws {
        let interface = try makeInterface(2)
        let expectation = XCTestExpectation()
        connection.context.async {
            let (current, standby) = self.makeCurrentAndStandbyPaths()
            self.connection.testPath(current) { $0.pathIsPrimary = true }
            self.connection.testPath(standby) { $0.interface = interface }

            self.connection.fromExternal { eventContext in
                self.connection.handleFallbackChanged(
                    FallbackAdvice(interface: interface, shouldFallback: true, isPreferred: true),
                    in: &eventContext
                )
            }
            XCTAssertEqual(self.connection.currentPathID, standby, "Did not fall back")

            self.connection.fromExternal { eventContext in
                self.connection.runMigrationStrategyForAllPaths(in: &eventContext)
            }
            XCTAssertEqual(self.connection.currentPathID, standby, "Went back to the primary path")
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    func testMigrationOptionsTakePartInTheEqualityOfConnectionOptions() {
        let options = QUICConnectionProtocol.Options()
        var changed = options
        XCTAssertEqual(options, changed)
        changed.multipathService = .interactive
        XCTAssertNotEqual(options, changed)
        changed = options
        changed.migrationPTOThreshold += 1
        XCTAssertNotEqual(options, changed)
        changed = options
        changed.migrationKeepaliveThreshold += 1
        XCTAssertNotEqual(options, changed)
        changed = options
        changed.fallbackThreshold = .seconds(1)
        XCTAssertNotEqual(options, changed)
        changed = options
        changed.ignoreLinkQuality = true
        XCTAssertNotEqual(options, changed)
    }

    // MARK: - No viable path

    // Losing the only path tells the stack the connection is not viable. Closing the connection after a while is the
    // path recovery timer's.
    func testLosingTheOnlyPathMakesTheConnectionNotViable() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let path = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true, injected: false)
            self.connection.currentPathID = path

            self.sendPathEvent(.unavailable, on: path)

            XCTAssertTrue(self.connection.migration.notifiedLostPath)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    func testFindingAPathMakesTheConnectionViableAgain() {
        let expectation = XCTestExpectation()
        connection.context.async {
            let lost = self.makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true, injected: false)
            self.connection.currentPathID = lost
            self.sendPathEvent(.unavailable, on: lost)
            XCTAssertTrue(self.connection.migration.notifiedLostPath)

            let found = self.makePath(dcid: Self.newCID, sequenceNumber: 2, validated: true, injected: false)
            self.connection.testPath(found) { $0.pathIsPrimary = true }
            self.connection.fromExternal { eventContext in
                self.connection.runMigrationStrategy(events: [.pathChanged(found)], in: &eventContext)
            }

            XCTAssertEqual(self.connection.currentPathID, found)
            XCTAssertFalse(self.connection.migration.notifiedLostPath)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }
}

#endif
