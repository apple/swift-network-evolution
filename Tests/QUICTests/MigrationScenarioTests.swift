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
#elseif canImport(Network)
// Internal build note: libnetcore compiles the harness into the Network module, so the harness SPI
// comes from there rather than from a separate module.
@_spi(TestHarness) import Network
#endif

/// A client, and sometimes a server, going through what happens to its paths: routes coming and going, the system's
/// advice to fall back, loss, priorities, and the server's preferred address. Each test drives the connection the way
/// the owner of its paths does, and the peer answers the connection's challenges.
@available(Network 0.1.0, *)
final class MigrationScenarioTests: MigrationTestCase {
    let wifi = Interface(index: 1, name: "en0", type: .wifi, subtype: .wifiInfrastructure)
    let cell = Interface(index: 2, name: "pdp_ip0", type: .cellular, subtype: .other)
    let wired = Interface(index: 3, name: "en1", type: .wiredEthernet, subtype: .other)
    let awdl = Interface(index: 4, name: "awdl0", type: .wifi, subtype: .other)
    let relay = Interface(index: 5, name: "utun4", type: .other, subtype: .other)

    private func useStrategy(_ service: Parameters.MultipathServiceType, probeSimultaneously: Bool = false) {
        connection.migration.strategy = Migration.strategy(
            isServer: false,
            multipathService: service,
            probeSimultaneously: probeSimultaneously
        )
    }

    // MARK: - Path events

    func testConnectionStartsOnItsValidatedPath() {
        onConnectionQueue {
            self.connectInitialPath(over: self.wifi)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 0)
            XCTAssertEqual(self.pathCount(in: .routeEstablished), 0)
            XCTAssertEqual(self.pathCount(in: .validated), 1)
            XCTAssertEqual(self.pathCount(in: .unreachable), 0)
            XCTAssertEqual(self.telemetry.eventCounter, 0)
        }
    }

    // A route that is not primary waits until it is needed.
    func testAnnouncedPathWaitsUntilItIsNeeded() {
        onConnectionQueue {
            self.connectInitialPath(over: self.wifi)
            self.announcePath(over: self.cell)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 1)
            XCTAssertEqual(self.pathCount(in: .routeEstablished), 0)
            XCTAssertEqual(self.pathCount(in: .validated), 1)
            XCTAssertEqual(self.pathCount(in: .probing), 0)
        }
    }

    func testEstablishedPathWaitsUntilItIsNeeded() {
        onConnectionQueue {
            self.connectInitialPath(over: self.wifi)
            let cellPath = self.announcePath(over: self.cell)
            self.establish(cellPath)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 0)
            XCTAssertEqual(self.pathCount(in: .routeEstablished), 1)
            XCTAssertEqual(self.pathCount(in: .validated), 1)
            XCTAssertEqual(self.pathCount(in: .probing), 0)
        }
    }

    func testRouteThatGoesAwayIsUnavailable() {
        onConnectionQueue {
            self.connectInitialPath(over: self.wifi)
            let cellPath = self.announcePath(over: self.cell)
            self.establish(cellPath)
            self.pathGoesAway(cellPath)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 0)
            XCTAssertEqual(self.pathCount(in: .routeEstablished), 0)
            XCTAssertEqual(self.pathCount(in: .validated), 1)
            XCTAssertEqual(self.pathCount(in: .probing), 0)
            XCTAssertEqual(self.state(of: cellPath), .routeUnavailable)
        }
    }

    // A route announced again is left as it was.
    func testRouteAnnouncedAgainIsLeftAsItWas() {
        onConnectionQueue {
            self.connectInitialPath(over: self.wifi)
            self.receiveCID(sequence: 1)
            let cellPath = self.announcePath(over: self.cell)
            let before = self.connection.testPath(cellPath) { $0.migrationSnapshot }
            let interface = self.connection.testPath(cellPath) { $0.interface }

            self.reannounce(cellPath, isPrimary: false)
            XCTAssertEqual(self.connection.testPath(cellPath) { $0.migrationSnapshot }, before)
            XCTAssertEqual(self.connection.testPath(cellPath) { $0.interface }, interface)
        }
    }

    // A path being validated stays as it is when its route is reported established again.
    func testPathBeingValidatedIgnoresAnotherEstablishedEvent() {
        onConnectionQueue {
            let wifiPath = self.connectInitialPath(over: self.wifi)
            self.receiveCID(sequence: 1)
            let cellPath = self.announcePath(over: self.cell)
            self.pathGoesAway(wifiPath)
            self.reannounce(cellPath, isPrimary: true)
            XCTAssertEqual(self.state(of: cellPath), .probing)

            self.sendPathEvent(.established, on: cellPath)
            XCTAssertEqual(self.state(of: cellPath), .probing)
        }
    }

    // MARK: - Following the primary path

    // Wi-Fi goes away while cellular is available but not primary. Once the system makes cellular primary, the
    // client brings it up, validates it and moves there.
    func testClientMovesToTheNewPrimaryPathWhenItsPathGoesAway() {
        onConnectionQueue {
            let wifiPath = self.connectInitialPath(over: self.wifi)
            self.receiveCID(sequence: 1)
            let cellPath = self.announcePath(over: self.cell)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 1)
            XCTAssertEqual(self.pathCount(in: .probing), 0)

            self.pathGoesAway(wifiPath)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 1)
            XCTAssertEqual(self.pathCount(in: .validated), 0)
            XCTAssertEqual(self.pathCount(in: .probing), 0)
            XCTAssertEqual(self.pathCount(in: .routeUnavailable), 1)

            self.reannounce(cellPath, isPrimary: true)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 0)
            XCTAssertEqual(self.pathCount(in: .probing), 1)

            self.respondToChallenge(on: cellPath)
            XCTAssertEqual(self.pathCount(in: .validated), 1)
            XCTAssertEqual(self.pathCount(in: .probing), 0)
            XCTAssertEqual(self.connection.currentPathID, cellPath)
            XCTAssertEqual(self.telemetry.lastEvent?.result, .success)
        }
    }

    // Wi-Fi comes back as a new route and is primary again, so the client moves back, keeping cellular.
    func testClientMovesBackToWiFiWhenItReturns() {
        onConnectionQueue {
            let wifiPath = self.connectInitialPath(over: self.wifi)
            self.receiveCID(sequence: 1)
            self.receiveCID(sequence: 2)
            let cellPath = self.announcePath(over: self.cell)
            self.pathGoesAway(wifiPath)
            self.reannounce(cellPath, isPrimary: true)
            self.respondToChallenge(on: cellPath)
            XCTAssertEqual(self.connection.currentPathID, cellPath)

            let newWiFiPath = self.announcePath(over: self.wifi, isPrimary: true)
            XCTAssertEqual(self.pathCount(in: .validated), 1)
            XCTAssertEqual(self.pathCount(in: .probing), 1)

            self.respondToChallenge(on: newWiFiPath)
            XCTAssertEqual(self.pathCount(in: .validated), 2)
            XCTAssertEqual(self.pathCount(in: .probing), 0)
            XCTAssertEqual(self.connection.currentPathID, newWiFiPath)
            XCTAssertEqual(self.telemetry.lastEvent?.result, .success)
        }
    }

    // The path the client moved to fails, and it goes back to the validated one it left. Both moves succeeded:
    // losing the current path is not a failed migration when there was somewhere to go.
    func testClientMovesBackWhenThePathItMovedToFails() {
        onConnectionQueue {
            let wifiPath = self.connectInitialPath(over: self.wifi)
            self.receiveCID(sequence: 1)
            let cellPath = self.announcePath(over: self.cell)
            self.reannounce(cellPath, isPrimary: true)
            self.respondToChallenge(on: cellPath)
            XCTAssertEqual(self.connection.currentPathID, cellPath)

            self.failPath(cellPath, with: .posix(ENOTCONN))
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 0)
            XCTAssertEqual(self.pathCount(in: .validated), 1)
            XCTAssertEqual(self.connection.currentPathID, wifiPath)
            XCTAssertEqual(self.connection.state, .connected)

            XCTAssertEqual(self.telemetry.eventCounter, 2)
            XCTAssertEqual(self.telemetry.lastEvent?.result, .success)
            XCTAssertEqual(self.telemetry.failedCount, 0)
        }
    }

    // A server that does not let the client migrate keeps it where it is. Losing the path with nowhere to go is
    // recorded once.
    func testClientThatMayNotMigrateDoesNotBringUpTheNewPrimaryPath() {
        onConnectionQueue {
            let wifiPath = self.connectInitialPath(over: self.wifi)
            self.connection.disableActiveMigrationFromExternalTest()
            self.receiveCID(sequence: 1)
            let cellPath = self.announcePath(over: self.cell)

            self.pathGoesAway(wifiPath)
            self.reannounce(cellPath, isPrimary: true)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 1)
            XCTAssertEqual(self.pathCount(in: .routeEstablished), 0)
            XCTAssertEqual(self.pathCount(in: .validated), 0)
            XCTAssertEqual(self.pathCount(in: .probing), 0)
            XCTAssertEqual(self.pathCount(in: .routeUnavailable), 1)

            XCTAssertEqual(self.telemetry.eventCounter, 1)
            XCTAssertEqual(self.telemetry.lastEvent?.result, .noViablePath)
        }
    }

    func testClientThatMayNotMigrateSaysSo() {
        onConnectionQueue {
            XCTAssertFalse(self.connection.migration.activeMigrationDisabled)
            self.connection.disableActiveMigrationFromExternalTest()
            XCTAssertTrue(self.connection.migration.activeMigrationDisabled)
        }
    }

    // A client whose multipath service is disabled does not migrate, not even to a new primary path.
    func testDisabledClientDoesNotMigrate() {
        onConnectionQueue {
            self.useStrategy(.disabled)
            let wifiPath = self.connectInitialPath(over: self.wifi)
            self.receiveCID(sequence: 1)
            let cellPath = self.announcePath(over: self.cell)
            XCTAssertEqual(self.pathCount(in: .probing), 0)

            self.pathGoesAway(wifiPath)
            XCTAssertEqual(self.pathCount(in: .probing), 0)

            self.reannounce(cellPath, isPrimary: true)
            XCTAssertEqual(self.pathCount(in: .probing), 0)
            XCTAssertEqual(self.connection.currentPathID, wifiPath)
            XCTAssertTrue(self.connection.migration.notifiedLostPath)
        }
    }

    // A server is only given paths for the addresses its peer sends from, so it brings up every path it is given,
    // and waits for the peer before validating it.
    func testServerBringsUpThePathsItIsGiven() {
        onConnectionQueue {
            self.becomeServer()
            self.connectInitialPath(over: self.wifi)

            self.announcePath(over: self.cell)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 0)
            XCTAssertEqual(self.pathCount(in: .routeEstablished), 1)
            XCTAssertEqual(self.pathCount(in: .validated), 1)
            XCTAssertEqual(self.pathCount(in: .probing), 0)

            self.announcePath(over: self.wired, injected: true)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 0)
            XCTAssertEqual(self.pathCount(in: .routeEstablished), 2)
            XCTAssertEqual(self.pathCount(in: .validated), 1)
            XCTAssertEqual(self.pathCount(in: .probing), 0)
        }
    }

    // MARK: - Advice to fall back

    // Starts on Wi-Fi with cellular available, the current path's round trip time at `rtt`, and Wi-Fi and cellular at
    // the given link qualities.
    private func startForFallback(
        rtt: NetworkDuration,
        wifiLinkQuality: PathProperties.LinkQuality = .unknown,
        cellLinkQuality: PathProperties.LinkQuality = .unknown
    ) -> (wifi: MultiplexingPathIdentifier, cell: MultiplexingPathIdentifier, cellInterface: Interface) {
        let wifiInterface = makeInterface(1, name: "en0", type: .wifi, linkQuality: wifiLinkQuality)
        let cellInterface = makeInterface(2, name: "pdp_ip0", type: .cellular, linkQuality: cellLinkQuality)
        let wifiPath = connectInitialPath(over: wifiInterface)
        receiveCID(sequence: 1)
        let cellPath = announcePath(over: cellInterface)
        setRTT(rtt, on: wifiPath)
        return (wifiPath, cellPath, cellInterface)
    }

    // The current path is slow and its link poor, so the advice moves the client at once.
    func testStrongFallbackAdviceMovesToTheFallbackPath() {
        onConnectionQueue {
            let (_, cellPath, cellInterface) = self.startForFallback(
                rtt: .milliseconds(100),
                wifiLinkQuality: .minimal,
                cellLinkQuality: .good
            )
            self.adviseFallback(to: cellInterface)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 0)
            XCTAssertEqual(self.pathCount(in: .validated), 1)
            XCTAssertEqual(self.pathCount(in: .probing), 1)

            self.respondToChallenge(on: cellPath)
            XCTAssertEqual(self.pathCount(in: .validated), 2)
            XCTAssertEqual(self.pathCount(in: .probing), 0)
            XCTAssertEqual(self.connection.currentPathID, cellPath)
        }
    }

    // The current path is not slow and its link is not minimal, so the move waits for the round trip time to grow.
    func testStrongFallbackAdviceWaitsForTheCurrentPathToGetSlow() {
        onConnectionQueue {
            let (_, _, cellInterface) = self.startForFallback(
                rtt: .milliseconds(99),
                wifiLinkQuality: .moderate,
                cellLinkQuality: .good
            )
            self.adviseFallback(to: cellInterface)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 1)
            XCTAssertEqual(self.pathCount(in: .probing), 0)

            self.currentPathRTTChanged(to: .milliseconds(100))
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 0)
            XCTAssertEqual(self.pathCount(in: .validated), 1)
            XCTAssertEqual(self.pathCount(in: .probing), 1)
        }
    }

    func testWeakFallbackAdviceDoesNotBringUpThePath() {
        onConnectionQueue {
            let (wifiPath, _, cellInterface) = self.startForFallback(rtt: .milliseconds(20))
            self.adviseFallback(to: cellInterface, isWeak: true)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 1)
            XCTAssertEqual(self.pathCount(in: .validated), 1)
            XCTAssertEqual(self.pathCount(in: .probing), 0)
            XCTAssertEqual(self.connection.currentPathID, wifiPath)
        }
    }

    func testStrongAdviceAfterWeakAdviceMoves() {
        onConnectionQueue {
            let (wifiPath, cellPath, cellInterface) = self.startForFallback(
                rtt: .milliseconds(100),
                wifiLinkQuality: .minimal,
                cellLinkQuality: .good
            )
            self.adviseFallback(to: cellInterface, isWeak: true)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 1)
            XCTAssertEqual(self.pathCount(in: .probing), 0)
            XCTAssertEqual(self.connection.currentPathID, wifiPath)

            self.adviseFallback(to: cellInterface)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 0)
            XCTAssertEqual(self.pathCount(in: .probing), 1)

            self.respondToChallenge(on: cellPath)
            XCTAssertEqual(self.pathCount(in: .validated), 2)
            XCTAssertEqual(self.connection.currentPathID, cellPath)
        }
    }

    // Weak advice after strong advice clears the fallback, but keeps the path being validated: it is a working route.
    func testWeakAdviceAfterStrongAdviceKeepsTheFallbackPath() {
        onConnectionQueue {
            let (wifiPath, cellPath, cellInterface) = self.startForFallback(
                rtt: .milliseconds(100),
                wifiLinkQuality: .minimal,
                cellLinkQuality: .good
            )
            self.adviseFallback(to: cellInterface)
            XCTAssertEqual(self.pathCount(in: .probing), 1)

            self.adviseFallback(to: cellInterface, shouldFallback: false, isWeak: true)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 0)
            XCTAssertEqual(self.pathCount(in: .routeUnavailable), 0)
            XCTAssertEqual(self.pathCount(in: .validated), 1)
            XCTAssertEqual(self.state(of: cellPath), .probing)
            XCTAssertFalse(self.connection.testPath(cellPath) { $0.isFallback })
            XCTAssertFalse(self.connection.testPath(cellPath) { $0.pendingFallback })
            XCTAssertEqual(self.connection.currentPathID, wifiPath)
        }
    }

    // Withdrawn advice moves the client back to the primary path, and advice given again moves it to the fallback
    // path it kept, without probing it again.
    func testWithdrawnAdviceMovesBackAndRenewedAdviceMovesAgain() {
        onConnectionQueue {
            let (wifiPath, cellPath, cellInterface) = self.startForFallback(
                rtt: .milliseconds(100),
                wifiLinkQuality: .minimal,
                cellLinkQuality: .good
            )
            self.adviseFallback(to: cellInterface)
            self.respondToChallenge(on: cellPath)
            XCTAssertEqual(self.pathCount(in: .validated), 2)
            XCTAssertEqual(self.connection.currentPathID, cellPath)

            self.adviseFallback(to: nil, shouldFallback: false)
            XCTAssertEqual(self.pathCount(in: .validated), 2)
            XCTAssertEqual(self.pathCount(in: .probing), 0)
            XCTAssertEqual(self.connection.currentPathID, wifiPath)

            self.adviseFallback(to: cellInterface)
            XCTAssertEqual(self.pathCount(in: .validated), 2)
            XCTAssertEqual(self.pathCount(in: .probing), 0)
            XCTAssertEqual(self.connection.currentPathID, cellPath)
        }
    }

    // Advice withdrawn for the fallback interface itself, rather than for no interface, moves the client back too,
    // and it no longer counts as falling back to cellular.
    func testAdviceWithdrawnForTheFallbackInterfaceMovesBack() {
        onConnectionQueue {
            let (wifiPath, cellPath, cellInterface) = self.startForFallback(
                rtt: .milliseconds(100),
                wifiLinkQuality: .minimal,
                cellLinkQuality: .good
            )
            self.adviseFallback(to: cellInterface)
            XCTAssertEqual(self.pathCount(in: .probing), 1)
            XCTAssertTrue(self.connection.testPath(cellPath) { $0.isFallback })

            self.respondToChallenge(on: cellPath)
            XCTAssertEqual(self.connection.currentPathID, cellPath)
            XCTAssertTrue(self.connection.isCellularFallback(onPath: cellPath))
            XCTAssertEqual(self.state(of: wifiPath), .validated)
            XCTAssertTrue(self.connection.testPath(wifiPath) { $0.pathIsPrimary })

            self.adviseFallback(to: cellInterface, shouldFallback: false)
            XCTAssertFalse(self.connection.testPath(cellPath) { $0.isFallback })
            XCTAssertFalse(self.connection.testPath(cellPath) { $0.pendingFallback })
            XCTAssertFalse(self.connection.isCellularFallback(onPath: cellPath))
            XCTAssertEqual(self.pathCount(in: .validated), 2)
            XCTAssertEqual(self.pathCount(in: .probing), 0)
            XCTAssertEqual(self.connection.currentPathID, wifiPath)
        }
    }

    // On the fallback path, Wi-Fi goes away and comes back as a new primary route before the peer has issued a CID
    // for it. Withdrawn advice does not cost the client the path that works: it stays there until the new route can
    // be validated, then moves.
    func testFallbackPathIsKeptWhenThePrimaryPathReturnsWithoutACID() {
        onConnectionQueue {
            let (wifiPath, cellPath, cellInterface) = self.startForFallback(
                rtt: .milliseconds(100),
                wifiLinkQuality: .minimal,
                cellLinkQuality: .good
            )
            self.adviseFallback(to: cellInterface)
            XCTAssertEqual(self.pathCount(in: .probing), 1)
            XCTAssertTrue(self.connection.testPath(cellPath) { $0.isFallback })

            self.respondToChallenge(on: cellPath)
            XCTAssertEqual(self.state(of: cellPath), .validated)
            XCTAssertEqual(self.connection.currentPathID, cellPath)

            self.pathGoesAway(wifiPath)
            XCTAssertEqual(self.pathCount(in: .routeUnavailable), 1)
            XCTAssertEqual(self.connection.state, .connected)

            let newWiFiPath = self.announcePath(over: self.wifi, isPrimary: true)
            XCTAssertNotEqual(self.state(of: newWiFiPath), .probing)
            XCTAssertNotEqual(self.state(of: newWiFiPath), .cidAssigned)
            XCTAssertNotEqual(self.state(of: newWiFiPath), .validated)

            self.adviseFallback(to: cellInterface, shouldFallback: false)
            XCTAssertEqual(self.state(of: cellPath), .validated)
            XCTAssertFalse(self.connection.testPath(cellPath) { $0.isFallback })
            XCTAssertEqual(self.connection.currentPathID, cellPath)
            XCTAssertEqual(self.connection.state, .connected)

            XCTAssertTrue(self.newConnectionID(sequence: 2))
            XCTAssertEqual(self.state(of: newWiFiPath), .probing)
            XCTAssertEqual(self.pathCount(in: .probing), 1)

            self.respondToChallenge(on: newWiFiPath)
            XCTAssertEqual(self.state(of: newWiFiPath), .validated)
            XCTAssertEqual(self.connection.currentPathID, newWiFiPath)
            XCTAssertEqual(self.connection.state, .connected)
        }
    }

    // MARK: Link quality

    // Gives strong advice to fall back to cellular, and checks whether the client brings it up at once or waits.
    private func checkFallback(
        rtt: NetworkDuration,
        wifiLinkQuality: PathProperties.LinkQuality,
        cellLinkQuality: PathProperties.LinkQuality,
        shouldFallback: Bool = true,
        isPreferred: Bool = false,
        movesAtOnce: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        onConnectionQueue {
            let (_, cellPath, cellInterface) = self.startForFallback(
                rtt: rtt,
                wifiLinkQuality: wifiLinkQuality,
                cellLinkQuality: cellLinkQuality
            )
            self.adviseFallback(to: cellInterface, shouldFallback: shouldFallback, isPreferred: isPreferred)
            XCTAssertEqual(self.pathCount(in: .probing), movesAtOnce ? 1 : 0, "Probing", file: file, line: line)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), movesAtOnce ? 0 : 1, file: file, line: line)
            let waits = shouldFallback && !movesAtOnce
            XCTAssertEqual(
                self.connection.testPath(cellPath) { $0.pendingFallback },
                waits,
                "Waiting",
                file: file,
                line: line
            )
            XCTAssertEqual(self.telemetry.delayedByRTTCount, waits ? 1 : 0, file: file, line: line)
            XCTAssertEqual(self.telemetry.delayedByLQMCount, waits ? 1 : 0, file: file, line: line)
            // A move that is put off is not one that failed: the path is still a candidate
            XCTAssertEqual(self.telemetry.eventCounter, 0, file: file, line: line)
            XCTAssertEqual(self.telemetry.failedCount, 0, file: file, line: line)

            // The counts reach the data transfer snapshot
            var snapshot = DataTransferSnapshot()
            self.connection.updateDataTransferSnapshot(flow: .allFlows, &snapshot)
            guard case .quic(let statistics)? = snapshot.protocolSpecific else {
                XCTFail("No QUIC statistics in the snapshot", file: file, line: line)
                return
            }
            XCTAssertEqual(statistics.migrationDelayedByRTTCount, waits ? 1 : 0, file: file, line: line)
            XCTAssertEqual(statistics.migrationDelayedByLQMCount, waits ? 1 : 0, file: file, line: line)
        }
    }

    func testFallbackMovesWhenTheCurrentPathIsSlowAndItsLinkPoorer() {
        checkFallback(rtt: .milliseconds(150), wifiLinkQuality: .minimal, cellLinkQuality: .good, movesAtOnce: true)
    }

    func testFallbackMovesWhenTheCurrentPathIsSlowEvenIfItsLinkIsBetter() {
        checkFallback(rtt: .milliseconds(150), wifiLinkQuality: .good, cellLinkQuality: .minimal, movesAtOnce: true)
    }

    func testFallbackWaitsWhenTheCurrentPathIsFastAndItsLinkModerate() {
        checkFallback(rtt: .milliseconds(50), wifiLinkQuality: .moderate, cellLinkQuality: .good, movesAtOnce: false)
    }

    func testPreferredFallbackMovesWhenTheCurrentPathIsFastAndItsLinkModerate() {
        checkFallback(
            rtt: .milliseconds(50),
            wifiLinkQuality: .moderate,
            cellLinkQuality: .good,
            isPreferred: true,
            movesAtOnce: true
        )
    }

    func testFallbackMovesWhenTheCurrentLinkIsMinimalEvenIfThePathIsFast() {
        checkFallback(rtt: .milliseconds(50), wifiLinkQuality: .minimal, cellLinkQuality: .moderate, movesAtOnce: true)
    }

    func testFallbackMovesWhenTheCurrentPathIsSlowEvenIfItsLinkIsModerate() {
        checkFallback(rtt: .milliseconds(150), wifiLinkQuality: .moderate, cellLinkQuality: .good, movesAtOnce: true)
    }

    func testFallbackWaitsWhenBothLinksAreMinimalAndThePathIsFast() {
        checkFallback(rtt: .milliseconds(50), wifiLinkQuality: .minimal, cellLinkQuality: .minimal, movesAtOnce: false)
    }

    func testPreferredFallbackMovesWhenBothLinksAreMinimalAndThePathIsFast() {
        checkFallback(
            rtt: .milliseconds(50),
            wifiLinkQuality: .minimal,
            cellLinkQuality: .minimal,
            isPreferred: true,
            movesAtOnce: true
        )
    }

    func testPreferredFallbackMovesTheSameWhenThePathIsSlow() {
        checkFallback(
            rtt: .milliseconds(150),
            wifiLinkQuality: .moderate,
            cellLinkQuality: .good,
            isPreferred: true,
            movesAtOnce: true
        )
    }

    // Advice that is not to fall back does nothing, preferred or not.
    func testPreferredAdviceNotToFallBackDoesNothing() {
        checkFallback(
            rtt: .milliseconds(50),
            wifiLinkQuality: .moderate,
            cellLinkQuality: .good,
            shouldFallback: false,
            isPreferred: true,
            movesAtOnce: false
        )
    }

    // With link quality left out of the decision, it does not hold a fallback back.
    func testFallbackIgnoringLinkQualityMovesWhenThePathIsFast() {
        onConnectionQueue {
            self.connection.migration.ignoreLinkQuality = true
            let (_, _, cellInterface) = self.startForFallback(
                rtt: .milliseconds(50),
                wifiLinkQuality: .moderate,
                cellLinkQuality: .good
            )
            self.adviseFallback(to: cellInterface)
            XCTAssertEqual(self.pathCount(in: .probing), 1)
        }
    }

    // A slow current path with no fallback waiting for it changes nothing.
    func testSlowPathWithNothingWaitingChangesNothing() {
        onConnectionQueue {
            self.connectInitialPath(over: self.wifi)
            self.receiveCID(sequence: 1)
            let cellPath = self.announcePath(over: self.cell)
            self.establish(cellPath)

            self.currentPathRTTChanged(to: .milliseconds(500))
            XCTAssertEqual(self.state(of: cellPath), .routeEstablished)
            XCTAssertEqual(self.pathCount(in: .probing), 0)
        }
    }

    // MARK: - Priorities and loss

    // Three probe timeouts in a row make Wi-Fi lossy, and the client moves to cellular.
    func testInteractiveClientMovesAfterProbeTimeouts() {
        onConnectionQueue {
            self.useStrategy(.interactive)
            let wifiPath = self.connectInitialPath(over: self.wifi)
            self.receiveCID(sequence: 1)
            let cellPath = self.announcePath(over: self.cell)

            for count in 1..<self.connection.migration.ptoThreshold {
                self.simulateProbeTimeoutCount(count, on: wifiPath)
                XCTAssertEqual(self.pathCount(in: .routeAvailable), 1)
                XCTAssertEqual(self.pathCount(in: .probing), 0)
            }
            self.simulateProbeTimeoutCount(self.connection.migration.ptoThreshold, on: wifiPath)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 0)
            XCTAssertEqual(self.pathCount(in: .validated), 1)
            XCTAssertEqual(self.pathCount(in: .probing), 1)

            self.respondToChallenge(on: cellPath)
            XCTAssertEqual(self.pathCount(in: .validated), 2)
            XCTAssertEqual(self.connection.currentPathID, cellPath)
        }
    }

    // A handover client does not move off a path that is losing packets. It moved to cellular because the system
    // made it primary.
    func testHandoverClientStaysOnALossyPath() {
        onConnectionQueue {
            self.useStrategy(.handover)
            self.connectInitialPath(over: self.wifi)
            self.receiveCID(sequence: 1)
            let cellPath = self.announcePath(over: self.cell, isPrimary: true)
            XCTAssertEqual(self.pathCount(in: .probing), 1)
            self.respondToChallenge(on: cellPath)
            XCTAssertEqual(self.connection.currentPathID, cellPath)

            for count in 1...4 {
                self.simulateProbeTimeoutCount(count, on: cellPath)
            }
            XCTAssertEqual(self.connection.currentPathID, cellPath)
        }
    }

    // An interactive client moves to a path of higher priority, and back off it once it is losing packets.
    func testInteractiveClientMovesBackOffALossyPath() {
        onConnectionQueue {
            self.useStrategy(.interactive)
            let wifiPath = self.connectInitialPath(over: self.wifi)
            self.receiveCID(sequence: 1)
            let cellPath = self.announcePath(over: self.cell, priority: 5)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 0)
            XCTAssertEqual(self.pathCount(in: .probing), 1)

            self.respondToChallenge(on: cellPath)
            XCTAssertEqual(self.pathCount(in: .validated), 2)
            XCTAssertEqual(self.connection.currentPathID, cellPath)

            for count in 1...4 {
                self.simulateProbeTimeoutCount(count, on: cellPath)
            }
            XCTAssertEqual(self.connection.currentPathID, wifiPath)
        }
    }

    // When both paths are losing packets the client goes to the one of higher priority, which gets a fresh start
    // there, and does not go back while the other is still losing packets.
    func testClientDoesNotSwingBetweenTwoLossyPaths() {
        onConnectionQueue {
            self.useStrategy(.interactive)
            let wifiPath = self.connectInitialPath(over: self.wifi)
            self.receiveCID(sequence: 1)
            let cellPath = self.announcePath(over: self.cell, priority: 5)
            self.respondToChallenge(on: cellPath)
            XCTAssertEqual(self.pathCount(in: .validated), 2)
            XCTAssertEqual(self.connection.currentPathID, cellPath)

            self.simulateProbeTimeoutCount(3, on: cellPath)
            XCTAssertEqual(self.connection.currentPathID, wifiPath)
            XCTAssertTrue(self.isLossy(cellPath))
            XCTAssertFalse(self.isLossy(wifiPath))

            self.simulateProbeTimeoutCount(3, on: wifiPath)
            XCTAssertEqual(self.connection.currentPathID, cellPath)
            XCTAssertFalse(self.isLossy(cellPath))
            XCTAssertTrue(self.isLossy(wifiPath))

            self.simulateProbeTimeoutCount(3, on: cellPath)
            XCTAssertEqual(self.connection.currentPathID, cellPath)
        }
    }

    // AirDrop: the connection starts on AWDL with Wi-Fi and a relay as fallbacks at negative priorities. Loss moves
    // it down the fallbacks in order, and losing the relay sends it back to Wi-Fi, lossy or not.
    func testClientMovesDownItsFallbacksAsPathsLosePackets() {
        onConnectionQueue {
            self.useStrategy(.interactive, probeSimultaneously: true)
            let awdlPath = self.connectInitialPath(over: self.awdl)
            self.receiveCID(sequence: 1)
            self.receiveCID(sequence: 2)
            let relayPath = self.announcePath(over: self.relay, priority: -20)
            let wifiPath = self.announcePath(over: self.wifi, priority: -10)

            for count in 1...2 {
                self.simulateProbeTimeoutCount(count, on: awdlPath)
                XCTAssertEqual(self.pathCount(in: .routeAvailable), 2)
                XCTAssertEqual(self.pathCount(in: .probing), 0)
            }
            self.simulateProbeTimeoutCount(3, on: awdlPath)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 1)
            XCTAssertEqual(self.pathCount(in: .validated), 1)
            XCTAssertEqual(self.pathCount(in: .probing), 1)

            self.respondToChallenge(on: wifiPath)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 1)
            XCTAssertEqual(self.pathCount(in: .validated), 2)
            XCTAssertEqual(self.connection.currentPathID, wifiPath)

            for count in 1...2 {
                self.simulateProbeTimeoutCount(count, on: wifiPath)
                XCTAssertEqual(self.pathCount(in: .routeAvailable), 1)
                XCTAssertEqual(self.pathCount(in: .probing), 0)
            }
            self.simulateProbeTimeoutCount(3, on: wifiPath)
            self.respondToChallenge(on: relayPath)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 0)
            XCTAssertEqual(self.pathCount(in: .validated), 3)
            XCTAssertEqual(self.connection.currentPathID, relayPath)

            self.pathGoesAway(awdlPath)
            XCTAssertEqual(self.pathCount(in: .validated), 2)

            self.pathGoesAway(relayPath)
            XCTAssertEqual(self.pathCount(in: .validated), 1)
            XCTAssertEqual(self.pathCount(in: .probing), 0)
            XCTAssertEqual(self.connection.currentPathID, wifiPath)
        }
    }

    // The same fallbacks, taken as AWDL and then Wi-Fi go away.
    func testClientMovesDownItsFallbacksAsPathsGoAway() {
        onConnectionQueue {
            self.useStrategy(.interactive, probeSimultaneously: true)
            let awdlPath = self.connectInitialPath(over: self.awdl)
            self.receiveCID(sequence: 1)
            self.receiveCID(sequence: 2)
            let relayPath = self.announcePath(over: self.relay, priority: -20)
            let wifiPath = self.announcePath(over: self.wifi, priority: -10)

            self.pathGoesAway(awdlPath)
            self.respondToChallenge(on: wifiPath)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 1)
            XCTAssertEqual(self.pathCount(in: .validated), 1)
            XCTAssertEqual(self.pathCount(in: .probing), 0)
            XCTAssertEqual(self.pathCount(in: .routeUnavailable), 1)
            XCTAssertEqual(self.connection.currentPathID, wifiPath)

            self.pathGoesAway(wifiPath)
            self.respondToChallenge(on: relayPath)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 0)
            XCTAssertEqual(self.pathCount(in: .validated), 1)
            XCTAssertEqual(self.pathCount(in: .probing), 0)
            XCTAssertEqual(self.pathCount(in: .routeUnavailable), 2)
            XCTAssertEqual(self.connection.currentPathID, relayPath)
        }
    }

    // Routes from the system have no priority, so the injected fallbacks rank above them, in order, once the current
    // path goes away. A system route announced again while a fallback is being validated does not start another.
    // On a fallback, though, a route without a priority ranks above it and takes over.
    func testInjectedFallbacksRankAboveSystemRoutes() {
        onConnectionQueue {
            self.useStrategy(.interactive, probeSimultaneously: true)
            let awdlPath = self.connectInitialPath(over: self.awdl)
            let systemWiFiPath = self.announcePath(over: self.wifi)
            let systemCellPath = self.announcePath(over: self.cell)
            self.receiveCID(sequence: 1)
            self.receiveCID(sequence: 2)
            self.receiveCID(sequence: 3)
            self.receiveCID(sequence: 4)
            let relayPath = self.announcePath(over: self.relay, priority: -20)
            let injectedWiFi = Interface(index: 6, name: "en0", type: .wifi, subtype: .wifiInfrastructure)
            let injectedWiFiPath = self.announcePath(over: injectedWiFi, priority: -10)
            XCTAssertEqual(self.pathCount(in: .probing), 0)

            self.reannounce(systemWiFiPath, isPrimary: true)
            self.pathGoesAway(awdlPath)
            XCTAssertEqual(self.state(of: injectedWiFiPath), .probing)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 3)
            XCTAssertEqual(self.pathCount(in: .probing), 1)
            XCTAssertEqual(self.pathCount(in: .routeUnavailable), 1)

            self.pathGoesAway(injectedWiFiPath)
            XCTAssertEqual(self.state(of: relayPath), .probing)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 2)
            XCTAssertEqual(self.pathCount(in: .probing), 1)
            XCTAssertEqual(self.pathCount(in: .routeUnavailable), 2)

            self.reannounce(systemWiFiPath, isPrimary: true)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 2)
            XCTAssertEqual(self.pathCount(in: .probing), 1)

            self.respondToChallenge(on: relayPath)
            XCTAssertEqual(self.connection.currentPathID, relayPath)
            XCTAssertEqual(self.state(of: systemWiFiPath), .probing)
            XCTAssertEqual(self.state(of: systemCellPath), .probing)
        }
    }

    // A cable plugged in at a higher priority is brought up and moved to at once.
    func testClientMovesToAHigherPriorityPathAtOnce() {
        onConnectionQueue {
            self.useStrategy(.interactive, probeSimultaneously: true)
            self.connectInitialPath(over: self.awdl)
            self.receiveCID(sequence: 1)
            let wiredPath = self.announcePath(over: self.wired, priority: 10)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 0)
            XCTAssertEqual(self.pathCount(in: .probing), 1)

            self.respondToChallenge(on: wiredPath)
            XCTAssertEqual(self.pathCount(in: .validated), 2)
            XCTAssertEqual(self.connection.currentPathID, wiredPath)
        }
    }

    // Two fallbacks of the same priority are validated together, and the first to answer wins.
    func testClientValidatesFallbacksOfTheSamePriorityTogether() {
        onConnectionQueue {
            self.useStrategy(.interactive, probeSimultaneously: true)
            let awdlPath = self.connectInitialPath(over: self.awdl)
            self.receiveCID(sequence: 1)
            self.receiveCID(sequence: 2)
            self.announcePath(over: self.wired, priority: -10)
            let wifiPath = self.announcePath(over: self.wifi, priority: -10)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 2)
            XCTAssertEqual(self.pathCount(in: .probing), 0)

            self.pathGoesAway(awdlPath)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 0)
            XCTAssertEqual(self.pathCount(in: .probing), 2)

            self.respondToChallenge(on: wifiPath)
            XCTAssertEqual(self.pathCount(in: .validated), 1)
            XCTAssertEqual(self.pathCount(in: .probing), 1)
            XCTAssertEqual(self.connection.currentPathID, wifiPath)
        }
    }

    // A fallback of the same priority announced while another is being validated joins it.
    func testFallbackOfTheSamePriorityJoinsTheOneBeingValidated() {
        onConnectionQueue {
            self.useStrategy(.interactive, probeSimultaneously: true)
            let awdlPath = self.connectInitialPath(over: self.awdl)
            self.receiveCID(sequence: 1)
            self.receiveCID(sequence: 2)
            self.announcePath(over: self.wired, priority: -10)
            self.pathGoesAway(awdlPath)
            XCTAssertEqual(self.pathCount(in: .probing), 1)

            self.announcePath(over: self.wifi, priority: -10)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 0)
            XCTAssertEqual(self.pathCount(in: .probing), 2)
        }
    }

    // The best path runs out of probes, so the client moves to the next best one.
    func testClientMovesToTheNextBestPathWhenTheBestFailsValidation() {
        onConnectionQueue {
            self.useStrategy(.interactive)
            let interface = Interface(index: 23, name: "en23", type: .wifi, subtype: .wifiInfrastructure)
            self.connectInitialPath(over: interface)
            self.receiveCID(sequence: 1)
            self.receiveCID(sequence: 2)
            let bestPath = self.announcePath(over: interface, priority: 100, injected: true)
            XCTAssertEqual(self.state(of: bestPath), .probing)

            self.exhaustChallenges(on: bestPath)
            XCTAssertNotEqual(self.connection.currentPathID, bestPath)

            let wiredInterface = Interface(index: 15, name: "en15", type: .wiredEthernet, subtype: .other)
            let nextPath = self.announcePath(over: wiredInterface, priority: 99, injected: true)
            self.respondToChallenge(on: nextPath)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 0)
            XCTAssertEqual(self.pathCount(in: .validated), 2)
            XCTAssertEqual(self.connection.currentPathID, nextPath)
        }
    }

    // A better path announced while another is being validated waits for it, then is brought up once the client has
    // moved, and the client moves again when it validates.
    func testBetterPathWaitsForThePathBeingValidated() {
        onConnectionQueue {
            self.useStrategy(.interactive)
            let wifiPath = self.connectInitialPath(over: self.wifi)
            self.receiveCID(sequence: 1)
            self.receiveCID(sequence: 2)
            let wiredPath = self.announcePath(over: self.wired, priority: 99, injected: true)
            let injectedWiFiPath = self.announcePath(over: self.wifi, priority: 100, injected: true)
            XCTAssertEqual(self.state(of: wiredPath), .probing)
            XCTAssertEqual(self.state(of: injectedWiFiPath), .routeAvailable)

            self.respondToChallenge(on: wiredPath)
            XCTAssertEqual(self.connection.currentPathID, wiredPath)
            XCTAssertEqual(self.state(of: injectedWiFiPath), .probing)

            self.pathGoesAway(wifiPath)
            self.respondToChallenge(on: injectedWiFiPath)
            XCTAssertEqual(self.connection.currentPathID, injectedWiFiPath)
        }
    }

    // Unanswered keep-alives make the current path lossy at the threshold, not before.
    func testUnansweredKeepalivesMakeThePathLossyAtTheThreshold() {
        onConnectionQueue {
            self.useStrategy(.interactive)
            let wifiPath = self.connectInitialPath(over: self.wifi)
            self.receiveCID(sequence: 1)
            let cellPath = self.announcePath(over: self.cell)
            self.establish(cellPath)

            self.keepalivesOutstanding(self.connection.migration.keepaliveThreshold - 1)
            XCTAssertFalse(self.isLossy(wifiPath))
            XCTAssertEqual(self.pathCount(in: .probing), 0)

            self.keepalivesOutstanding(self.connection.migration.keepaliveThreshold)
            XCTAssertTrue(self.isLossy(wifiPath))
        }
    }

    // Wi-Fi scans hold up delivery on AWDL for a while without the path being lost, so probe timeouts there do not
    // make it lossy.
    func testProbeTimeoutsDoNotMakeAnAWDLPathLossy() {
        onConnectionQueue {
            self.useStrategy(.interactive)
            let awdlInterface = Interface(index: 4, name: "awdl0", type: .wifi, subtype: .wifiAWDL)
            let awdlPath = self.connectInitialPath(over: awdlInterface)
            self.simulateProbeTimeoutCount(self.connection.migration.ptoThreshold, on: awdlPath)
            XCTAssertFalse(self.isLossy(awdlPath))

            self.keepalivesOutstanding(self.connection.migration.keepaliveThreshold)
            XCTAssertTrue(self.isLossy(awdlPath), "Unanswered keep-alives still count")
        }
    }

    // MARK: - Running without a path

    private var deadline: NetworkClock.Instant? {
        connection.migration.pathRecoveryDeadline
    }

    // Connects over Wi-Fi with the given timeout and both idle timeouts set, leaves a CID for a second path, and
    // loses Wi-Fi. The path is gone rather than losing packets, so the timer applies to a connection that left the
    // timeout to the system as well as to one that set it.
    private func connectAndLosePath(
        pathRecoveryTimeout: QUICConnectionProtocol.Options.PathRecoveryTimeout,
        idleTimeout: NetworkDuration = .seconds(30)
    ) {
        connection.pathRecoveryTimeout = pathRecoveryTimeout
        connection.setIdleTimeoutsFromExternalTest(local: idleTimeout, remote: idleTimeout)
        let wifiPath = connectInitialPath(over: wifi)
        receiveCID(sequence: 1)
        pathGoesAway(wifiPath)
    }

    // Cellular appears and becomes primary, so it is brought up and probed.
    @discardableResult
    private func announceProbingCandidate() -> MultiplexingPathIdentifier {
        let cellPath = announcePath(over: cell, isPrimary: true)
        XCTAssertEqual(pathCount(in: .probing), 1)
        return cellPath
    }

    // Connects over Wi-Fi as an interactive client and makes Wi-Fi lossy with unanswered keep-alives: validated and
    // losing packets, but not gone, which is what a peer that stopped answering leaves behind.
    private func connectLossy(pathRecoveryTimeout: QUICConnectionProtocol.Options.PathRecoveryTimeout) {
        useStrategy(.interactive)
        connection.pathRecoveryTimeout = pathRecoveryTimeout
        connection.setIdleTimeoutsFromExternalTest(local: .seconds(30), remote: .seconds(30))
        let wifiPath = connectInitialPath(over: wifi)
        receiveCID(sequence: 1)
        keepalivesOutstanding(connection.migration.keepaliveThreshold)
        XCTAssertTrue(isLossy(wifiPath))
        XCTAssertFalse(state(of: wifiPath).isUnusable)
    }

    // The only path loses packets with nothing to move to. It still works, so the client keeps it and does not
    // start the timer, which would close a connection that is still alive.
    func testLossyOnlyPathDoesNotStartTheTimer() {
        onConnectionQueue {
            self.useStrategy(.interactive)
            self.connection.setIdleTimeoutsFromExternalTest(local: .seconds(30), remote: .seconds(30))
            let wifiPath = self.connectInitialPath(over: self.wifi)
            XCTAssertNil(self.deadline)

            self.keepalivesOutstanding(self.connection.migration.keepaliveThreshold)
            XCTAssertTrue(self.isLossy(wifiPath))
            XCTAssertFalse(self.state(of: wifiPath).isUnusable)
            XCTAssertEqual(self.connection.currentPathID, wifiPath)
            XCTAssertNil(self.deadline)

            self.keepalivesOutstanding(0)
            XCTAssertFalse(self.isLossy(wifiPath))
            XCTAssertNil(self.deadline)
            // The path was never lost, so no attempt to move failed
            XCTAssertEqual(self.telemetry.eventCounter, 0)
            XCTAssertEqual(self.telemetry.failedCount, 0)
        }
    }

    // A client that set a timeout keeps it counting while it probes: probing is an attempt to recover, not a recovery.
    func testProbingDoesNotSuspendATimeoutTheClientSet() {
        onConnectionQueue {
            self.connectAndLosePath(pathRecoveryTimeout: .timeout(.milliseconds(300)))
            let armed = self.deadline
            XCTAssertNotNil(armed)

            self.announceProbingCandidate()
            XCTAssertEqual(self.deadline, armed)
        }
    }

    // Without a timeout of its own, the timer starts once the search comes up empty, stands down for a probe, and
    // is not started again for the rest of the time without a path.
    func testProbingSuspendsTheSystemTimeout() {
        onConnectionQueue {
            self.connectAndLosePath(pathRecoveryTimeout: .systemDefault)
            XCTAssertNotNil(self.deadline)

            let cellPath = self.announceProbingCandidate()
            XCTAssertNil(self.deadline)

            self.pathGoesAway(cellPath)
            XCTAssertNil(self.deadline)
        }
    }

    // A path can still be injected, so a client that set a timeout waits it out rather than failing as soon as it
    // has nothing to try.
    func testTimerIsNotDueAtOnceWhilePathsCanBeInjected() {
        onConnectionQueue {
            self.connection.ignorePathErrors = true
            self.connectAndLosePath(pathRecoveryTimeout: .timeout(.milliseconds(300)))
            guard let deadline = self.deadline else {
                XCTFail("Timer not started")
                return
            }
            XCTAssertGreaterThan(deadline, self.connection.now)
        }
    }

    // Losing the only path with nothing to try makes the timer due at once, and a candidate that turns up later does
    // not give it a fresh timeout.
    func testTimerIsNotPutOffByALaterCandidate() {
        onConnectionQueue {
            let before = self.connection.now
            self.connectAndLosePath(pathRecoveryTimeout: .timeout(.milliseconds(300)))
            guard let dueAtOnce = self.deadline else {
                XCTFail("Timer not started")
                return
            }
            XCTAssertLessThanOrEqual(dueAtOnce, self.connection.now)
            XCTAssertLessThan(dueAtOnce, before.advanced(by: .milliseconds(300)))

            self.announceProbingCandidate()
            XCTAssertEqual(self.deadline, dueAtOnce)
        }
    }

    // A lossy path is degraded, not gone. Without a timeout of its own the client keeps it, also while a candidate is
    // being probed.
    func testLossyPathDoesNotStartTheSystemTimeout() {
        onConnectionQueue {
            self.connectLossy(pathRecoveryTimeout: .systemDefault)
            let wifiPath = self.connection.currentPathID
            XCTAssertNil(self.deadline)

            self.announceProbingCandidate()
            XCTAssertEqual(self.connection.currentPathID, wifiPath)
            XCTAssertNil(self.deadline)
        }
    }

    // A client that set a timeout puts a path that stopped delivering on the clock, with a candidate or without one.
    // It is how a peer that went silent is caught, since its path stays validated.
    func testLossyPathStartsATimeoutTheClientSet() {
        onConnectionQueue {
            self.connectLossy(pathRecoveryTimeout: .timeout(.milliseconds(300)))
            let armed = self.deadline
            XCTAssertNotNil(armed)

            self.announceProbingCandidate()
            XCTAssertEqual(self.deadline, armed)
        }
    }

    // A client that set no timeout gets the system's, without being failed at once.
    func testTimerUsesTheSystemTimeoutWhenTheClientSetNone() {
        onConnectionQueue {
            self.connectAndLosePath(pathRecoveryTimeout: .systemDefault)
            guard let deadline = self.deadline else {
                XCTFail("Timer not started")
                return
            }
            XCTAssertGreaterThan(
                deadline,
                self.connection.now.advanced(by: QUICPreferences.shared.pathRecoveryTimeout / 2)
            )
        }
    }

    // The path in use comes back while a candidate is still being probed, so the connection works again and the
    // timeout is stopped. The path that came back is not primary any more: the candidate took that.
    func testTimerStopsWhenTheCurrentPathComesBack() {
        onConnectionQueue {
            self.connectAndLosePath(pathRecoveryTimeout: .timeout(.milliseconds(300)))
            self.announceProbingCandidate()
            XCTAssertNotNil(self.deadline)

            guard let wifiPath = self.connection.currentPathID else {
                XCTFail("No current path")
                return
            }
            self.reannounce(wifiPath, isPrimary: false)
            XCTAssertFalse(self.state(of: wifiPath).isUnusable)
            XCTAssertNil(self.deadline)
        }
    }

    // A companion link comes and goes, so the connection waits for it.
    func testTimerDoesNotRunOverACompanionLink() {
        onConnectionQueue {
            self.connection.isOverCompanion = true
            self.connectAndLosePath(pathRecoveryTimeout: .systemDefault)
            XCTAssertNil(self.deadline)

            self.announceProbingCandidate()
            XCTAssertNil(self.deadline)
        }
    }

    // However short a timeout the client asked for.
    func testTimerDoesNotRunOverACompanionLinkWithATimeoutTheClientSet() {
        onConnectionQueue {
            self.connection.isOverCompanion = true
            self.connectAndLosePath(pathRecoveryTimeout: .timeout(.milliseconds(300)))
            XCTAssertNil(self.deadline)

            self.announceProbingCandidate()
            XCTAssertNil(self.deadline)
        }
    }

    // Without an idle timeout the connection would wait forever, so a timeout the client set is the only thing that
    // ends the wait.
    func testTimeoutTheClientSetRunsWithoutAnIdleTimeout() {
        onConnectionQueue {
            self.connectAndLosePath(pathRecoveryTimeout: .timeout(.milliseconds(300)), idleTimeout: .zero)
            XCTAssertNotNil(self.deadline)
        }
    }

    // Turned off, the timer never runs: not while a candidate is probed, nor when the search comes up empty.
    func testTimerTurnedOffNeverRuns() {
        onConnectionQueue {
            self.connectAndLosePath(pathRecoveryTimeout: .disabled)
            XCTAssertNil(self.deadline)

            self.announceProbingCandidate()
            XCTAssertNil(self.deadline)
        }
    }

    // When the timer fires the connection closes. It was still looking, so that counts as an attempt to move.
    func testTimerClosesTheConnection() {
        onConnectionQueue {
            self.connection.ignorePathErrors = true
            self.connectAndLosePath(pathRecoveryTimeout: .timeout(.milliseconds(300)))
            let cellPath = self.announceProbingCandidate()
            XCTAssertEqual(self.state(of: cellPath), .probing)
            self.connection.migration.notifiedLostPath = false

            self.firePathRecoveryTimer(after: .milliseconds(300))
            XCTAssertTrue(self.connection.state.isTerminal)
            XCTAssertEqual(self.connection.errorToReport, .posix(ETIMEDOUT))
            XCTAssertEqual(self.telemetry.lastEvent?.result, .pathValidationFailed)
        }
    }

    // MARK: - Path errors

    func testErrorOnAnotherPathTakesItAway() {
        onConnectionQueue {
            let wifiPath = self.connectInitialPath(over: self.wifi)
            self.receiveCID(sequence: 1)
            let cellPath = self.announcePath(over: self.cell)
            self.establish(cellPath)
            XCTAssertEqual(self.pathCount(in: .routeEstablished), 1)

            self.failPath(cellPath, with: .posix(ENOTCONN))
            XCTAssertEqual(self.pathCount(in: .routeEstablished), 0)
            XCTAssertEqual(self.connection.currentPathID, wifiPath)
            XCTAssertEqual(self.connection.state, .connected)
            XCTAssertNil(self.connection.errorToReport)
        }
    }

    // A connection that does not track paths gets no new one, so an error on its path fails it.
    func testPathErrorFailsAConnectionThatDoesNotTrackPaths() {
        onConnectionQueue {
            let wifiPath = self.connectInitialPath(over: self.wifi)
            let cellPath = self.announcePath(over: self.cell)
            self.establish(cellPath)
            self.connection.migration.ignoresEvents = true
            XCTAssertTrue(self.connection.hasAlternatePath(to: wifiPath))

            self.failPath(wifiPath, with: .posix(ENOTCONN))
            XCTAssertTrue(self.connection.state.isTerminal)
            XCTAssertEqual(self.connection.errorToReport, .posix(ENOTCONN))
        }
    }

    func testPathErrorIsWaitedOutWhileThereIsAnotherPath() {
        onConnectionQueue {
            let wifiPath = self.connectInitialPath(over: self.wifi)
            let cellPath = self.announcePath(over: self.cell)
            self.establish(cellPath)
            XCTAssertFalse(self.connection.migration.ignoresEvents)
            XCTAssertTrue(self.connection.hasAlternatePath(to: cellPath))

            self.failPath(cellPath, with: .posix(ENOTCONN))
            XCTAssertEqual(self.connection.state, .connected)
            XCTAssertNil(self.connection.errorToReport)
            XCTAssertEqual(self.connection.currentPathID, wifiPath)
        }
    }

    func testAnotherPathIsAnAlternate() {
        onConnectionQueue {
            let wifiPath = self.connectInitialPath(over: self.wifi)
            XCTAssertFalse(self.connection.hasAlternatePath(to: wifiPath))

            let cellPath = self.announcePath(over: self.cell)
            self.establish(cellPath)
            XCTAssertTrue(self.connection.hasAlternatePath(to: wifiPath))

            self.connection.disableActiveMigrationFromExternalTest()
            XCTAssertFalse(self.connection.hasAlternatePath(to: wifiPath), "A client that may not migrate has none")
        }
    }

    func testEstablishedPathIsNotValidated() {
        onConnectionQueue {
            let wifiPath = self.connectInitialPath(over: self.wifi)
            XCTAssertTrue(self.connection.testPath(wifiPath) { $0.isValidated })
            let cellPath = self.announcePath(over: self.cell)
            self.establish(cellPath)
            XCTAssertFalse(self.connection.testPath(cellPath) { $0.isValidated })
        }
    }

    // MARK: - Connection IDs

    // A path that runs out of probes is unreachable, and the failed validation is recorded as an attempt to move.
    func testPathThatRunsOutOfProbesIsAFailedAttempt() {
        onConnectionQueue {
            self.useStrategy(.interactive)
            self.connectInitialPath(over: self.wifi)
            self.receiveCID(sequence: 1)
            let cellPath = self.announcePath(over: self.cell, priority: 100, injected: true)
            XCTAssertEqual(self.state(of: cellPath), .probing)

            var now = self.connection.now
            for _ in 0...QUICPath.maximumPendingChallenges {
                now = now.advanced(by: .seconds(60))
                var pendingItems = PendingItems(packetNumberSpace: .applicationData)
                self.connection.fromExternal { eventContext in
                    self.connection.testPath(cellPath) {
                        $0.addPathChallenge(to: &pendingItems, now: now, in: &eventContext)
                    }
                }
            }
            XCTAssertEqual(self.state(of: cellPath), .unreachable)
            XCTAssertEqual(self.pathCount(in: .unreachable), 1)

            self.connection.fromExternal { eventContext in
                self.connection.migrationTimerFired(at: now, in: &eventContext)
            }
            XCTAssertEqual(self.telemetry.eventCounter, 1)
            XCTAssertEqual(self.telemetry.lastEvent?.result, .pathValidationFailed)
            XCTAssertEqual(self.telemetry.failedCount, 1)
        }
    }

    // A server tears down an injected path that ran out of probes, and records both that its validation failed and
    // that it went away.
    func testServerTearsDownAnInjectedPathThatRunsOutOfProbes() {
        onConnectionQueue {
            self.becomeServer()
            self.connectInitialPath(over: self.wifi)
            self.receiveCID(sequence: 1)
            let injectedPath = self.announcePath(over: self.cell, injected: true)
            XCTAssertTrue(self.connection.testPath(injectedPath) { $0.pathIsInjected })
            XCTAssertEqual(self.state(of: injectedPath), .routeEstablished)

            self.beginValidation(of: injectedPath)
            XCTAssertEqual(self.state(of: injectedPath), .probing)

            self.exhaustChallenges(on: injectedPath)
            XCTAssertFalse(self.connection.hasPath(injectedPath))
            XCTAssertEqual(self.pathCount(in: .unreachable), 0)

            XCTAssertEqual(self.telemetry.eventCounter, 2)
            XCTAssertEqual(self.telemetry.event(withIndex: 0)?.result, .pathValidationFailed)
            XCTAssertEqual(self.telemetry.lastEvent?.result, .pathLost)
        }
    }

    // A path that is closing waits for the peer to retire the CID it was reached with, and is gone once it has.
    func testClosingPathIsGoneOnceThePeerRetiresItsCID() {
        onConnectionQueue {
            self.connectInitialPath(over: self.wifi)
            let cellPath = self.announcePath(over: self.cell)
            self.establish(cellPath)
            let scid = Self.cid(0x77)
            self.connection.insertLocalCIDFromExternalTest(sequence: 1, connectionID: scid)
            self.connection.testPath(cellPath) { (path: inout QUICPath) in
                path.setSCID(scid)
                path.state = .cidAssigned
                path.state = .probing
                path.state = .validated
                path.state = .closing
            }
            XCTAssertEqual(self.state(of: cellPath), .closing)

            self.connection.fromExternal { eventContext in
                self.connection.retireConnectionID(sequenceNumber: 1, in: &eventContext)
            }
            XCTAssertEqual(self.state(of: cellPath), .routeUnavailable)
        }
    }

    // Validation cannot start on a path the peer has issued no CID for, and with no other path to use the connection
    // has none left.
    func testConnectionClosesWhenItsLastCandidateCannotGetACID() {
        onConnectionQueue {
            let wifiPath = self.connectInitialPath(over: self.wifi)
            XCTAssertEqual(self.pathCount(in: .validated), 1)
            let cellPath = self.announcePath(over: self.cell)
            self.establish(cellPath)
            XCTAssertEqual(self.pathCount(in: .routeEstablished), 1)

            self.pathGoesAway(wifiPath)
            XCTAssertEqual(self.pathCount(in: .validated), 0)
            XCTAssertEqual(self.state(of: cellPath), .routeEstablished)

            self.dropUnusedCIDs()
            self.beginValidation(of: cellPath)
            XCTAssertTrue(self.connection.state.isTerminal)
            XCTAssertEqual(
                self.connection.closeError?.code,
                QUICTransportError.QUICTransportErrorCode.noViablePath.rawValue
            )
            XCTAssertEqual(self.pathCount(in: .validated), 0)
            // The attempt failed for want of a CID; closing is the connection's outcome, not another attempt
            XCTAssertEqual(self.telemetry.lastEvent?.result, .noConnectionID)
        }
    }

    // Over a companion link the peer may not issue another CID, so a new path reuses the current path's.
    func testPathOverACompanionLinkReusesTheCurrentCID() {
        onConnectionQueue {
            let wifiPath = self.connectInitialPath(over: self.wifi)
            self.connection.isOverCompanion = true
            let currentDCID = self.connection.testPath(wifiPath) { $0.dcid }
            XCTAssertNotNil(currentDCID)
            let cellPath = self.announcePath(over: self.cell)
            self.establish(cellPath)
            XCTAssertEqual(self.state(of: cellPath), .routeEstablished)

            self.dropUnusedCIDs()
            self.beginValidation(of: cellPath)
            XCTAssertEqual(self.state(of: cellPath), .probing)
            XCTAssertEqual(self.connection.testPath(cellPath) { $0.dcid }, currentDCID)
            XCTAssertEqual(self.pathCount(in: .probing), 1)
        }
    }

    private func peerStillHasCID(_ dcid: QUICConnectionID?) -> Bool {
        connection.remoteCIDs.contains { $0.connectionID == dcid }
    }

    // Two paths over a companion link that send with the same CID: the path that was given it loses its route
    // first, and the CID is kept for the path still sending with it until that one gives it up too.
    func testSharedCIDOverACompanionLinkOutlivesThePathItWasGivenTo() {
        onConnectionQueue {
            let wifiPath = self.connectInitialPath(over: self.wifi)
            self.connection.isOverCompanion = true
            let sharedDCID = self.connection.testPath(wifiPath) { $0.dcid }
            let cellPath = self.announcePath(over: self.cell)
            self.establish(cellPath)
            self.dropUnusedCIDs()
            self.beginValidation(of: cellPath)
            XCTAssertEqual(self.connection.testPath(cellPath) { $0.dcid }, sharedDCID)

            self.pathGoesAway(wifiPath)
            XCTAssertEqual(self.state(of: wifiPath), .routeUnavailable)
            XCTAssertTrue(self.peerStillHasCID(sharedDCID), "Retired while another path sends with it")

            self.exhaustChallenges(on: cellPath)
            XCTAssertFalse(self.peerStillHasCID(sharedDCID), "Not retired once no path sends with it")
        }
    }

    // The same, with the path that reused the CID giving it up first.
    func testSharedCIDOverACompanionLinkIsRetiredWhenThePathItWasGivenToGivesItUp() {
        onConnectionQueue {
            let wifiPath = self.connectInitialPath(over: self.wifi)
            self.connection.isOverCompanion = true
            let sharedDCID = self.connection.testPath(wifiPath) { $0.dcid }
            let cellPath = self.announcePath(over: self.cell)
            self.establish(cellPath)
            self.dropUnusedCIDs()
            self.beginValidation(of: cellPath)

            self.exhaustChallenges(on: cellPath)
            XCTAssertTrue(self.peerStillHasCID(sharedDCID), "Retired while the current path sends with it")

            self.pathGoesAway(wifiPath)
            XCTAssertFalse(self.peerStillHasCID(sharedDCID), "Not retired once no path sends with it")
        }
    }

    // MARK: - The server's preferred address

    private static let preferredAddressCID = QUICConnectionID([0xDA, 0xDA, 0xDA, 0xDA])!

    private func receivePreferredAddressCID() {
        try? connection.remoteCIDs.insert(
            sequenceNumber: QUICConnectionIDList.preferredAddressSequenceNumber,
            connectionID: Self.preferredAddressCID,
            token: QUICStatelessResetToken(Array(repeating: 0xDA, count: 16))!,
            preferredAddress: true
        )
    }

    // A path to the server's preferred address is brought up and validated with the CID the server gave for it, and
    // the client moves there.
    func testClientMovesToThePreferredAddress() {
        onConnectionQueue {
            self.connectInitialPath(over: self.wifi)
            self.receivePreferredAddressCID()

            let preferredPath = self.announcePath(over: self.wifi, preferredAddress: true)
            XCTAssertEqual(self.pathCount(in: .routeAvailable), 0)
            XCTAssertEqual(self.pathCount(in: .validated), 1)
            XCTAssertEqual(self.pathCount(in: .probing), 1)
            XCTAssertEqual(self.connection.testPath(preferredPath) { $0.dcid }, Self.preferredAddressCID)

            self.respondToChallenge(on: preferredPath)
            // The path the handshake ran on is not used again
            XCTAssertEqual(self.pathCount(in: .validated), 1)
            XCTAssertEqual(self.pathCount(in: .probing), 0)
            XCTAssertEqual(self.connection.currentPathID, preferredPath)
        }
    }

    // Once on the preferred address, the client's strategy decides where it goes, and it does not go back to the path
    // to the preferred address after moving to a new primary path.
    func testClientDoesNotGoBackToThePreferredAddressPathOnceItMovedThere() {
        onConnectionQueue {
            self.connectInitialPath(over: self.wifi)
            self.receivePreferredAddressCID()
            let preferredPath = self.announcePath(over: self.wifi, preferredAddress: true)
            self.respondToChallenge(on: preferredPath)
            XCTAssertEqual(self.connection.currentPathID, preferredPath)

            // The server's preferred address CID has sequence number 1
            self.receiveCID(sequence: 2)
            let cellPath = self.announcePath(over: self.cell, isPrimary: true)
            self.respondToChallenge(on: cellPath)
            XCTAssertEqual(self.connection.currentPathID, cellPath)

            self.reannounce(preferredPath, isPrimary: false)
            XCTAssertEqual(self.connection.currentPathID, cellPath)
            XCTAssertEqual(self.state(of: preferredPath), .validated)
        }
    }

    // A client whose multipath service is disabled does not migrate on its own, but still follows the server to its
    // preferred address.
    func testDisabledClientStillMovesToThePreferredAddress() {
        onConnectionQueue {
            self.useStrategy(.disabled)
            self.connectInitialPath(over: self.wifi)
            self.receivePreferredAddressCID()

            let preferredPath = self.announcePath(over: self.wifi, preferredAddress: true)
            XCTAssertEqual(self.pathCount(in: .probing), 1)
            self.respondToChallenge(on: preferredPath)
            XCTAssertEqual(self.connection.currentPathID, preferredPath)
        }
    }

    // It does not have to be primary.
    func testClientMovesToAPreferredAddressThatIsNotPrimary() {
        onConnectionQueue {
            self.connectInitialPath(over: self.wifi)
            self.receivePreferredAddressCID()

            let preferredPath = self.announcePath(over: self.cell, preferredAddress: true)
            XCTAssertFalse(self.connection.testPath(preferredPath) { $0.pathIsPrimary })
            XCTAssertEqual(self.pathCount(in: .probing), 1)

            self.respondToChallenge(on: preferredPath)
            XCTAssertEqual(self.connection.currentPathID, preferredPath)
        }
    }

    // The path the handshake ran on is not used again once the client is on the preferred address. It is marked
    // unreachable rather than torn down, since packets may still be waiting on it.
    func testPathTheHandshakeRanOnIsKeptButNotUsedAfterMovingToThePreferredAddress() {
        onConnectionQueue {
            let initialPath = self.connectInitialPath(over: self.wifi)
            XCTAssertTrue(self.connection.testPath(initialPath) { $0.isInitial })
            self.receivePreferredAddressCID()
            let preferredPath = self.announcePath(over: self.wifi, preferredAddress: true)
            self.respondToChallenge(on: preferredPath)

            XCTAssertEqual(self.connection.currentPathID, preferredPath)
            XCTAssertTrue(self.connection.hasPath(initialPath))
            XCTAssertEqual(self.state(of: initialPath), .unreachable)
            XCTAssertEqual(self.telemetry.lastEvent?.result, .success, "Not a failed validation")
        }
    }

    // A server that does not let the client migrate can still move it to its preferred address. On the same interface
    // as the system's primary path, that path is primary too, so a new primary route there does not look like the
    // primary path was lost, and does not start the timer.
    func testPreferredAddressOverThePrimaryInterfaceIsPrimaryToo() {
        onConnectionQueue {
            self.connection.setIdleTimeoutsFromExternalTest(local: .seconds(30), remote: .seconds(30))
            self.connectInitialPath(over: self.wifi)
            self.connection.disableActiveMigrationFromExternalTest()
            self.receivePreferredAddressCID()

            let preferredPath = self.announcePath(over: self.wifi, preferredAddress: true)
            self.respondToChallenge(on: preferredPath)
            XCTAssertEqual(self.connection.currentPathID, preferredPath)
            XCTAssertNil(self.deadline)

            self.announcePath(over: self.wifi, isPrimary: true)
            let snapshot = self.connection.migrationPathStates.paths.first { $0.identifier == preferredPath }
            XCTAssertEqual(snapshot?.isPrimary, true)
            XCTAssertNil(self.deadline)
            XCTAssertNil(self.connection.closeError)
            XCTAssertEqual(self.connection.currentPathID, preferredPath)
        }
    }

    // Once the handshake is confirmed the client asks for a path to the preferred address of the family it is using,
    // and once it has moved there it says so, for new paths to lead there too.
    func testClientAsksForAPathToThePreferredAddress() {
        onConnectionQueue {
            let wifiPath = self.connectInitialPath(over: self.wifi)
            self.connection.testPath(wifiPath) {
                $0.remoteEndpoint = Endpoint(address: IPv4Address(UInt32(0xC000_0201).bigEndian), port: 443)
            }
            let preferredAddress = PreferredAddress(
                connectionID: Self.preferredAddressCID,
                statelessResetToken: QUICStatelessResetToken(Array(repeating: 0xDA, count: 16))!,
                ipv4Port: 4433,
                ipv4Address: 0xC000_0202,
                ipv6Port: 0,
                ipv6Address: Array(repeating: 0, count: 16)
            )
            self.connection.addPreferredAddress(preferredAddress)
            XCTAssertEqual(
                self.connection.migration.preferredIPv4Address,
                AddressEndpoint(address: IPv4Address(UInt32(0xC000_0202).bigEndian), port: 4433)
            )
            XCTAssertNil(self.connection.migration.preferredIPv6Address)

            self.connection.fromExternal { eventContext in
                self.connection.requestPreferredAddressPath(in: &eventContext)
            }
            XCTAssertTrue(self.connection.migration.pendingPreferredAddressMigration)

            self.receivePreferredAddressCID()
            let preferredPath = self.announcePath(over: self.wifi, preferredAddress: true)
            self.respondToChallenge(on: preferredPath)
            XCTAssertEqual(self.connection.currentPathID, preferredPath)
            XCTAssertFalse(self.connection.migration.pendingPreferredAddressMigration)
            XCTAssertTrue(self.connection.migration.preferredAddressesInstalled)
        }
    }

    // MARK: - Migration statistics

    // Going back to a path validated long ago is a swap, and is reported as taking about no time, not the time since
    // the path was validated.
    func testMovingBackToAValidatedPathTakesNoTime() {
        onConnectionQueue {
            let wifiPath = self.connectInitialPath(over: self.wifi)
            self.receiveCID(sequence: 1)
            self.receiveCID(sequence: 2)
            let cellPath = self.announcePath(over: self.cell)

            self.pathGoesAway(wifiPath)
            self.reannounce(cellPath, isPrimary: true)
            self.respondToChallenge(on: cellPath)
            XCTAssertEqual(self.connection.currentPathID, cellPath)

            let newWiFiPath = self.announcePath(over: self.wifi, isPrimary: true)
            self.respondToChallenge(on: newWiFiPath)
            XCTAssertEqual(self.connection.currentPathID, newWiFiPath)

            usleep(200 * 1000)
            XCTAssertNil(self.telemetry.intent(for: cellPath), "The move to cellular did not take its start time")

            self.pathGoesAway(newWiFiPath)
            XCTAssertEqual(self.connection.currentPathID, cellPath)
            guard let event = self.telemetry.lastEvent else {
                XCTFail("No migration recorded")
                return
            }
            XCTAssertLessThan(event.migrationTime, .milliseconds(50))
            XCTAssertEqual(event.result, .success)
        }
    }

    // A connection started as a fallback counts as falling back to cellular, whether or not it moved to a fallback
    // path, and with no current path too.
    func testConnectionStartedAsAFallbackCountsAsFallingBack() {
        onConnectionQueue {
            let path = self.connectInitialPath(over: self.cell)

            self.connection.isFallbackConnection = false
            self.connection.testPath(path) { $0.isFallback = false }
            XCTAssertFalse(self.connection.isCellularFallback(onPath: path))

            self.connection.isFallbackConnection = true
            XCTAssertTrue(self.connection.isCellularFallback(onPath: path))

            self.connection.isFallbackConnection = false
            self.connection.testPath(path) { $0.isFallback = true }
            XCTAssertTrue(self.connection.isCellularFallback(onPath: path))

            self.connection.isFallbackConnection = true
            XCTAssertTrue(self.connection.isCellularFallback(onPath: nil))

            self.connection.isFallbackConnection = false
            XCTAssertFalse(self.connection.isCellularFallback(onPath: nil))
        }
    }

    // A cellular path the peer has issued no CID for, so validation fails to start on it.
    private func startWithCellularPathAndNoCID() -> MultiplexingPathIdentifier {
        useStrategy(.interactive)
        connectInitialPath(over: wifi)
        let cellPath = announcePath(over: cell)
        establish(cellPath)
        XCTAssertEqual(state(of: cellPath), .routeEstablished)
        dropUnusedCIDs()
        return cellPath
    }

    // The same failure twice in a row is one event repeated, so one interface coming and going cannot push every
    // other attempt out. Each failure still counts.
    func testRepeatedFailureIsOneEvent() {
        onConnectionQueue {
            let cellPath = self.startWithCellularPathAndNoCID()
            self.beginValidation(of: cellPath)
            XCTAssertEqual(self.telemetry.eventCounter, 1)
            XCTAssertEqual(self.telemetry.lastEvent?.result, .noConnectionID)
            XCTAssertEqual(self.telemetry.lastEvent?.repeatCount, 0)

            XCTAssertEqual(self.state(of: cellPath), .routeEstablished)
            self.beginValidation(of: cellPath)
            XCTAssertEqual(self.telemetry.eventCounter, 1)
            XCTAssertEqual(self.telemetry.lastEvent?.result, .noConnectionID)
            XCTAssertEqual(self.telemetry.lastEvent?.repeatCount, 1)
            XCTAssertEqual(self.telemetry.failedCount, 2)
        }
    }

    // A different failure takes a slot of its own, and each event keeps the index of the attempt it is.
    func testDifferentFailuresAreSeparateEvents() {
        onConnectionQueue {
            let cellPath = self.startWithCellularPathAndNoCID()
            self.beginValidation(of: cellPath)
            XCTAssertEqual(self.telemetry.eventCounter, 1)
            XCTAssertEqual(self.telemetry.event(withIndex: 0)?.result, .noConnectionID)

            self.connection.testPath(cellPath) { $0.state = .routeUnavailable }
            self.beginValidation(of: cellPath)
            XCTAssertEqual(self.telemetry.eventCounter, 2)
            XCTAssertEqual(self.telemetry.event(withIndex: 1)?.result, .invalidPathState)
            XCTAssertEqual(self.telemetry.event(withIndex: 0)?.result, .noConnectionID)
            XCTAssertEqual(self.telemetry.failedCount, 2)
        }
    }

    // The index of an event keeps growing, so that events can be put back in order once the slots wrap around.
    func testEventIndexDoesNotWrap() {
        onConnectionQueue {
            let cellPath = self.startWithCellularPathAndNoCID()
            let iterations: UInt32 = 300
            for iteration in 0..<iterations {
                self.connection.testPath(cellPath) {
                    $0.state = iteration % 2 == 0 ? .routeEstablished : .routeUnavailable
                }
                self.beginValidation(of: cellPath)
            }
            XCTAssertEqual(self.telemetry.eventCounter, iterations)
            XCTAssertEqual(self.telemetry.failedCount, iterations)
            XCTAssertEqual(self.telemetry.event(withIndex: iterations - 1)?.result, .invalidPathState)
        }
    }

    // The events reach the data transfer snapshot with their result, how often they repeated and what they were
    // about. The slots no attempt has used are not valid, which tells them apart from a success.
    func testMigrationEventsReachTheSnapshot() {
        onConnectionQueue {
            let cellPath = self.startWithCellularPathAndNoCID()
            self.beginValidation(of: cellPath)
            self.beginValidation(of: cellPath)
            XCTAssertEqual(self.telemetry.eventCounter, 1)

            var snapshot = DataTransferSnapshot()
            self.connection.updateDataTransferSnapshot(flow: .allFlows, &snapshot)
            guard case .quic(let statistics)? = snapshot.protocolSpecific else {
                XCTFail("No QUIC statistics in the snapshot")
                return
            }
            XCTAssertEqual(statistics.migrationEvents.count, DataTransferSnapshot.QUICStatistics.maxMigrationEvents)
            let event = statistics.migrationEvents[0]
            XCTAssertTrue(event.isValid)
            XCTAssertEqual(event.result, .noConnectionID)
            XCTAssertEqual(event.repeatCount, 1)
            XCTAssertEqual(event.eventIndex, 0)
            XCTAssertEqual(event.destinationInterfaceType, .cellular)
            XCTAssertEqual(event.sourceInterfaceType, .wifi)
            for slot in statistics.migrationEvents.dropFirst() {
                XCTAssertFalse(slot.isValid)
            }
        }
    }

    // MARK: - Options

    // QUIC carried inside another protocol does not track its paths, unless it was asked to migrate.
    func testQUICInsideAnotherProtocolDoesNotTrackPaths() {
        for (isApplicationProtocol, migrationForNonTransport, ignoresEvents) in [
            (true, false, true),
            (true, true, false),
            (false, false, false),
        ] {
            let storage = TestNetworkProtocolStorage(context: .implicitContext)
            let (streamListener, _, _) = NetworkContext.implicitContext.onQueue {
                storage.createTestQUICInstance()
            }
            guard let quicConnection = storage.quicInstance(for: streamListener.base) else {
                XCTFail("Failed to create a QUIC connection")
                return
            }
            let parameters = Parameters()
            let quicOptions = QUICStreamProtocol.options()
            quicOptions.setProtocolInstance(streamListener.identifier)
            quicOptions.modifyConnectionOptions { $0.migrationForNonTransport = migrationForNonTransport }
            if isApplicationProtocol {
                parameters.defaultStack.prepend(applicationProtocol: .quic(quicOptions))
            } else {
                parameters.defaultStack.transport = .quic(quicOptions)
            }
            quicConnection.context.onQueue {
                try? quicConnection.setup(remote: nil, local: nil, parameters: parameters, path: nil)
                XCTAssertEqual(quicConnection.migration.ignoresEvents, ignoresEvents, "\(isApplicationProtocol)")
                if ignoresEvents {
                    XCTAssertEqual(quicConnection.migration.strategy, .disabled(DisabledStrategy()))
                } else {
                    XCTAssertEqual(quicConnection.migration.strategy, .followPrimary(FollowPrimaryStrategy()))
                }
                quicConnection.destroyFromExternalTest()
                storage.releaseHeldInstances()
            }
        }
    }

    // The migration options a connection reads at setup.
    func testConnectionReadsItsMigrationOptions() {
        let storage = TestNetworkProtocolStorage(context: .implicitContext)
        let (streamListener, _, _) = NetworkContext.implicitContext.onQueue {
            storage.createTestQUICInstance()
        }
        guard let quicConnection = storage.quicInstance(for: streamListener.base) else {
            XCTFail("Failed to create a QUIC connection")
            return
        }
        let parameters = Parameters()
        let quicOptions = QUICStreamProtocol.options()
        quicOptions.setProtocolInstance(streamListener.identifier)
        quicOptions.modifyConnectionOptions {
            $0.multipathService = .interactive
            $0.probeSimultaneously = true
            $0.ignorePathErrors = true
            $0.pathRecoveryTimeout = .timeout(.milliseconds(1500))
        }
        parameters.defaultStack.transport = .quic(quicOptions)
        quicConnection.context.onQueue {
            try? quicConnection.setup(remote: nil, local: nil, parameters: parameters, path: nil)
            XCTAssertEqual(
                quicConnection.migration.strategy,
                .followPriority(FollowPriorityStrategy(probeSimultaneously: true))
            )
            XCTAssertTrue(quicConnection.ignorePathErrors)
            XCTAssertEqual(quicConnection.pathRecoveryTimeout, .timeout(.milliseconds(1500)))
            XCTAssertTrue(quicConnection.hasExplicitPathRecoveryTimeout)
            XCTAssertEqual(quicConnection.pathRecoveryDuration, .milliseconds(1500))
            quicConnection.destroyFromExternalTest()
            storage.releaseHeldInstances()
        }
    }
}

#endif
