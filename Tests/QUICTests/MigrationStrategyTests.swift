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

// The strategy only sees value snapshots, so none of these tests need a connection.
@available(Network 0.1.0, *)
final class MigrationStrategyTests: XCTestCase {
    typealias PathSnapshot = MigrationContext.PathSnapshot

    let clientStrategy = FollowPrimaryStrategy()
    let serverStrategy = FollowPeerStrategy()

    // Wi-Fi is the path the connection starts on, cell is the one that comes and goes.
    static let wifi: MultiplexingPathIdentifier = 1
    static let cell: MultiplexingPathIdentifier = 2
    static let other: MultiplexingPathIdentifier = 3

    private func decide(
        _ event: MigrationEvent,
        isServer: Bool = false,
        current: PathSnapshot,
        others: [PathSnapshot],
        peerPathID: MultiplexingPathIdentifier? = nil,
        connectionIsIdle: Bool = false
    ) -> [MigrationDecision] {
        let context = MigrationContext(
            currentPath: current,
            otherPaths: others,
            connectionIsIdle: connectionIsIdle,
            peerPathID: peerPathID
        )
        if isServer {
            return serverStrategy.pathEvent(event, now: .zero, context: context)
        }
        return clientStrategy.pathEvent(event, now: .zero, context: context)
    }

    func testMigrationPicksTheStrategyForItsRoleAndMultipathService() {
        XCTAssertEqual(Migration(isServer: false).strategy, .followPrimary(FollowPrimaryStrategy()))
        XCTAssertEqual(
            Migration(isServer: false, multipathService: .disabled).strategy,
            .disabled(DisabledStrategy())
        )
        for service in [Parameters.MultipathServiceType.handover, .targetBased, .pureHandover] {
            XCTAssertEqual(
                Migration(isServer: false, multipathService: service).strategy,
                .followPrimary(FollowPrimaryStrategy()),
                "\(service)"
            )
        }
        for service in [Parameters.MultipathServiceType.interactive, .aggregate] {
            XCTAssertEqual(
                Migration(isServer: false, multipathService: service).strategy,
                .followPriority(FollowPriorityStrategy()),
                "\(service)"
            )
        }
        // A server follows its peer whatever the multipath service is
        for service in [Parameters.MultipathServiceType.disabled, .interactive] {
            XCTAssertEqual(
                Migration(isServer: true, multipathService: service).strategy,
                .followPeer(FollowPeerStrategy()),
                "\(service)"
            )
        }
        XCTAssertEqual(
            Migration(strategy: .followPeer(FollowPeerStrategy())).strategy,
            .followPeer(FollowPeerStrategy())
        )
        XCTAssertEqual(
            Migration(strategy: .followPriority(FollowPriorityStrategy())).strategy,
            .followPriority(FollowPriorityStrategy())
        )
    }

    // MARK: - Client

    func testClientFollowsPrimaryPathUntilItMigrates() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated)
        let steps: [(state: QUICPathState, expected: [MigrationDecision])] = [
            (.routeAvailable, [.bringUp(Self.cell)]),
            (.routeEstablished, [.assignCID(Self.cell)]),
            (.cidAssigned, [.probe(Self.cell)]),
            (.probing, []),
            (.validated, [.migrateTo(Self.cell)]),
        ]
        for step in steps {
            let cell = PathSnapshot(identifier: Self.cell, state: step.state, isPrimary: true)
            XCTAssertEqual(
                decide(.pathChanged(Self.cell), current: wifi, others: [cell]),
                step.expected,
                "Primary path in \(step.state)"
            )
        }
    }

    func testClientMigratesWhenAValidatedPathBecomesPrimary() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated)
        let cell = PathSnapshot(identifier: Self.cell, state: .validated, isPrimary: true)
        XCTAssertEqual(decide(.pathChanged(Self.cell), current: wifi, others: [cell]), [.migrateTo(Self.cell)])
    }

    func testClientProbesAnEstablishedPathThatBecomesPrimary() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated)
        let cell = PathSnapshot(identifier: Self.cell, state: .cidAssigned, isPrimary: true)
        XCTAssertEqual(decide(.pathChanged(Self.cell), current: wifi, others: [cell]), [.probe(Self.cell)])
    }

    func testClientOnlyBringsUpThePrimaryPath() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated, isPrimary: true)
        let cell = PathSnapshot(identifier: Self.cell, state: .routeAvailable)
        XCTAssertEqual(decide(.pathChanged(Self.cell), current: wifi, others: [cell]), [])
    }

    // Connecting is only worth asking for when the primary path is announced, not every time
    // something happens to another path while it is still coming up.
    func testClientBringsUpOnlyForEventsAboutThePrimaryPath() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated)
        let cell = PathSnapshot(identifier: Self.cell, state: .routeAvailable, isPrimary: true)
        let other = PathSnapshot(identifier: Self.other, state: .routeEstablished)
        XCTAssertEqual(decide(.pathChanged(Self.other), current: wifi, others: [cell, other]), [])
        XCTAssertEqual(decide(.pathChanged(Self.wifi), current: wifi, others: [cell, other]), [])
    }

    func testClientKeepsValidatedPathsThatAreNotPrimary() {
        let cell = PathSnapshot(identifier: Self.cell, state: .validated, isPrimary: true)
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated)
        XCTAssertEqual(decide(.pathChanged(Self.wifi), current: cell, others: [wifi]), [])
    }

    // Losing the current path moves the client to whichever validated path is now primary. Tearing
    // down the path it left is up to the connection, not the strategy.
    func testClientFailsOverWhenTheCurrentPathGoesAway() {
        let lostCell = PathSnapshot(identifier: Self.cell, state: .routeUnavailable)
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated, isPrimary: true)
        XCTAssertEqual(
            decide(.pathChanged(Self.cell), current: lostCell, others: [wifi]),
            [.migrateTo(Self.wifi)]
        )
        XCTAssertEqual(decide(.pathChanged(Self.cell), current: wifi, others: [lostCell]), [])
    }

    func testClientIgnoresAnUnusablePrimaryPath() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated)
        let cell = PathSnapshot(identifier: Self.cell, state: .unreachable, isPrimary: true)
        XCTAssertEqual(decide(.pathChanged(Self.cell), current: wifi, others: [cell]), [])
    }

    // MARK: - Priority

    private func decideByPriority(
        _ event: MigrationEvent,
        current: PathSnapshot,
        others: [PathSnapshot],
        probeSimultaneously: Bool = false
    ) -> [MigrationDecision] {
        let context = MigrationContext(currentPath: current, otherPaths: others)
        return FollowPriorityStrategy(probeSimultaneously: probeSimultaneously)
            .pathEvent(event, now: .zero, context: context)
    }

    func testPriorityFollowsAHigherPriorityPathUntilItMigrates() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated, priority: 1)
        let steps: [(state: QUICPathState, expected: [MigrationDecision])] = [
            (.routeAvailable, [.bringUp(Self.cell)]),
            (.routeEstablished, [.assignCID(Self.cell)]),
            (.cidAssigned, [.probe(Self.cell)]),
            (.probing, []),
            (.validated, [.migrateTo(Self.cell)]),
        ]
        for step in steps {
            let cell = PathSnapshot(identifier: Self.cell, state: step.state, priority: 2)
            XCTAssertEqual(
                decideByPriority(.pathChanged(Self.cell), current: wifi, others: [cell]),
                step.expected,
                "Higher-priority path in \(step.state)"
            )
        }
    }

    // Neither an equal nor a lower priority is worth moving for, and being primary does not count.
    func testPriorityIgnoresPathsThatDoNotRankAbove() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated, priority: 2)
        for state in [QUICPathState.routeAvailable, .routeEstablished, .cidAssigned, .validated] {
            let cell = PathSnapshot(identifier: Self.cell, state: state, isPrimary: true, priority: 2)
            let other = PathSnapshot(identifier: Self.other, state: state, priority: 1)
            XCTAssertEqual(
                decideByPriority(.pathChanged(Self.cell), current: wifi, others: [cell, other]),
                [],
                "Other paths in \(state)"
            )
        }
    }

    // A path without a priority sits between the positive priorities, which take over from it, and
    // the negative ones, which it takes over from. Once the current path is gone, though, any path
    // with a priority, even a negative one, ranks above one without.
    func testPriorityPlacesNoPriorityBetweenPositiveAndNegative() {
        let unranked = PathSnapshot(identifier: Self.wifi, state: .validated)
        let positive = PathSnapshot(identifier: Self.cell, state: .validated, priority: 1)
        let negative = PathSnapshot(identifier: Self.cell, state: .validated, priority: -1)
        XCTAssertEqual(
            decideByPriority(.pathChanged(Self.cell), current: unranked, others: [positive]),
            [.migrateTo(Self.cell)]
        )
        XCTAssertEqual(decideByPriority(.pathChanged(Self.cell), current: unranked, others: [negative]), [])
        XCTAssertEqual(
            decideByPriority(.pathChanged(Self.wifi), current: negative, others: [unranked]),
            [.migrateTo(Self.wifi)]
        )

        let lost = PathSnapshot(identifier: Self.other, state: .routeUnavailable, priority: 1)
        XCTAssertEqual(
            decideByPriority(.pathChanged(Self.other), current: lost, others: [unranked, negative]),
            [.migrateTo(Self.cell)]
        )
    }

    func testPriorityMovesToTheBestValidatedPath() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated, priority: 1)
        let cell = PathSnapshot(identifier: Self.cell, state: .validated, priority: 2)
        let other = PathSnapshot(identifier: Self.other, state: .validated, priority: 3)
        XCTAssertEqual(
            decideByPriority(.pathChanged(Self.cell), current: wifi, others: [cell, other]),
            [.migrateTo(Self.other)]
        )

        let tiedOther = PathSnapshot(identifier: Self.other, state: .validated, priority: 2)
        XCTAssertEqual(
            decideByPriority(.pathChanged(Self.other), current: wifi, others: [cell, tiedOther]),
            [.migrateTo(Self.cell)]
        )
    }

    // A validated path that is better than the current one is worth moving to now, even while an
    // even better one is still being validated.
    func testPriorityMovesToAValidatedPathWhileABetterOneComesUp() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated, priority: 1)
        let cell = PathSnapshot(identifier: Self.cell, state: .validated, priority: 2)
        let other = PathSnapshot(identifier: Self.other, state: .probing, priority: 3)
        XCTAssertEqual(
            decideByPriority(.pathChanged(Self.other), current: wifi, others: [cell, other]),
            [.migrateTo(Self.cell)]
        )
    }

    func testPriorityValidatesEveryEstablishedCandidate() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated, priority: 1)
        let cell = PathSnapshot(identifier: Self.cell, state: .routeEstablished, priority: 2)
        let other = PathSnapshot(identifier: Self.other, state: .cidAssigned, priority: 3)
        XCTAssertEqual(
            decideByPriority(.pathChanged(Self.cell), current: wifi, others: [cell, other]),
            [.assignCID(Self.cell), .probe(Self.other)]
        )
    }

    // Losing the current path makes every usable path a candidate, whatever its priority.
    func testPriorityFailsOverWhenTheCurrentPathGoesAway() {
        let lostWifi = PathSnapshot(identifier: Self.wifi, state: .routeUnavailable, priority: 3)
        let validatedCell = PathSnapshot(identifier: Self.cell, state: .validated, priority: 1)
        let unreachable = PathSnapshot(identifier: Self.other, state: .unreachable, priority: 2)
        XCTAssertEqual(
            decideByPriority(.pathChanged(Self.wifi), current: lostWifi, others: [validatedCell, unreachable]),
            [.migrateTo(Self.cell)]
        )

        let availableCell = PathSnapshot(identifier: Self.cell, state: .routeAvailable, priority: 1)
        XCTAssertEqual(
            decideByPriority(.pathChanged(Self.wifi), current: lostWifi, others: [availableCell, unreachable]),
            [.bringUp(Self.cell)]
        )
    }

    func testPriorityBringsUpTheBestAvailablePath() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated, priority: 1)
        let cell = PathSnapshot(identifier: Self.cell, state: .routeAvailable, priority: 2)
        let other = PathSnapshot(identifier: Self.other, state: .routeAvailable, priority: 3)
        XCTAssertEqual(
            decideByPriority(.pathChanged(Self.other), current: wifi, others: [cell, other]),
            [.bringUp(Self.other)]
        )
    }

    // Another route being announced is no reason to connect the best one again, but a change to the
    // current path or to the best route is.
    func testPriorityBringsUpOnlyForEventsThatCanChangeTheChoice() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated, priority: 1)
        let cell = PathSnapshot(identifier: Self.cell, state: .routeAvailable, priority: 2)
        let other = PathSnapshot(identifier: Self.other, state: .routeAvailable, priority: 3)
        XCTAssertEqual(decideByPriority(.pathChanged(Self.cell), current: wifi, others: [cell, other]), [])
        XCTAssertEqual(
            decideByPriority(.pathChanged(Self.wifi), current: wifi, others: [cell, other]),
            [.bringUp(Self.other)]
        )

        let lowerRoute = PathSnapshot(identifier: Self.cell, state: .routeAvailable)
        XCTAssertEqual(decideByPriority(.pathChanged(Self.cell), current: wifi, others: [lowerRoute, other]), [])
    }

    // A failed candidate lets the next one come up.
    func testPriorityBringsUpTheNextPathWhenACandidateFails() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated, priority: 1)
        let cell = PathSnapshot(identifier: Self.cell, state: .routeAvailable, priority: 2)
        let other = PathSnapshot(identifier: Self.other, state: .unreachable, priority: 3)
        XCTAssertEqual(
            decideByPriority(.pathChanged(Self.other), current: wifi, others: [cell, other]),
            [.bringUp(Self.cell)]
        )
    }

    // One priority comes up at a time, even when a better one is announced meanwhile.
    func testPriorityWaitsForTheCandidateComingUp() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated, priority: 1)
        let other = PathSnapshot(identifier: Self.other, state: .routeAvailable, priority: 3)
        for state in [QUICPathState.cidAssigned, .probing] {
            let cell = PathSnapshot(identifier: Self.cell, state: state, priority: 2)
            let expected: [MigrationDecision] = state == .cidAssigned ? [.probe(Self.cell)] : []
            XCTAssertEqual(
                decideByPriority(.pathChanged(Self.other), current: wifi, others: [cell, other]),
                expected,
                "Candidate in \(state)"
            )
        }
    }

    func testPriorityBringsUpEqualPrioritiesTogether() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated, priority: 1)
        let cell = PathSnapshot(identifier: Self.cell, state: .routeAvailable, priority: 2)
        let other = PathSnapshot(identifier: Self.other, state: .routeAvailable, priority: 2)
        XCTAssertEqual(
            decideByPriority(
                .pathChanged(Self.other),
                current: wifi,
                others: [cell, other],
                probeSimultaneously: true
            ),
            [.bringUp(Self.cell), .bringUp(Self.other)]
        )
    }

    // Unless it probes paths of the same priority together, the client brings up one of them, and the other waits.
    func testPriorityBringsUpOneOfEqualPrioritiesAtATime() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated, priority: 1)
        let cell = PathSnapshot(identifier: Self.cell, state: .routeAvailable, priority: 2)
        let other = PathSnapshot(identifier: Self.other, state: .routeAvailable, priority: 2)
        XCTAssertEqual(
            decideByPriority(.pathChanged(Self.other), current: wifi, others: [cell, other]),
            [.bringUp(Self.cell)]
        )
        let probingCell = PathSnapshot(identifier: Self.cell, state: .probing, priority: 2)
        XCTAssertEqual(
            decideByPriority(.pathChanged(Self.other), current: wifi, others: [probingCell, other]),
            []
        )
    }

    // A path announced while another of the same priority is being probed joins it.
    func testPriorityBringsUpAnEqualPriorityPathWhileOneComesUp() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated, priority: 1)
        let cell = PathSnapshot(identifier: Self.cell, state: .probing, priority: 2)
        let other = PathSnapshot(identifier: Self.other, state: .routeAvailable, priority: 2)
        XCTAssertEqual(
            decideByPriority(
                .pathChanged(Self.other),
                current: wifi,
                others: [cell, other],
                probeSimultaneously: true
            ),
            [.bringUp(Self.other)]
        )
    }

    // The connection starts on AWDL, which has no priority, with injected Wi-Fi and a relay as
    // fallbacks at negative priorities. Nothing comes up until AWDL goes away; then the client works
    // down the fallbacks in order.
    func testPriorityFailsOverThroughNegativePrioritiesInOrder() {
        let awdlID: MultiplexingPathIdentifier = 1
        let wifiID: MultiplexingPathIdentifier = 2
        let relayID: MultiplexingPathIdentifier = 3
        let awdl = PathSnapshot(identifier: awdlID, state: .validated)
        let wifi = PathSnapshot(identifier: wifiID, state: .routeAvailable, priority: -10)
        let relay = PathSnapshot(identifier: relayID, state: .routeAvailable, priority: -20)
        for event in [MigrationEvent.pathChanged(awdlID), .pathChanged(wifiID), .pathChanged(relayID)] {
            XCTAssertEqual(decideByPriority(event, current: awdl, others: [wifi, relay]), [], "\(event)")
        }

        let lostAWDL = PathSnapshot(identifier: awdlID, state: .routeUnavailable)
        XCTAssertEqual(
            decideByPriority(.pathChanged(awdlID), current: lostAWDL, others: [wifi, relay]),
            [.bringUp(wifiID)]
        )
        let validatedWiFi = PathSnapshot(identifier: wifiID, state: .validated, priority: -10)
        XCTAssertEqual(
            decideByPriority(.pathChanged(wifiID), current: lostAWDL, others: [validatedWiFi, relay]),
            [.migrateTo(wifiID)]
        )

        let lostWiFi = PathSnapshot(identifier: wifiID, state: .routeUnavailable, priority: -10)
        XCTAssertEqual(
            decideByPriority(.pathChanged(wifiID), current: lostWiFi, others: [lostAWDL, relay]),
            [.bringUp(relayID)]
        )
        let validatedRelay = PathSnapshot(identifier: relayID, state: .validated, priority: -20)
        XCTAssertEqual(
            decideByPriority(.pathChanged(relayID), current: lostWiFi, others: [lostAWDL, validatedRelay]),
            [.migrateTo(relayID)]
        )
    }

    // System routes have no priority, so once the current path is gone they lose to the injected
    // ones, and announcing one again does not bring it up while an injected path is being probed.
    func testPriorityPrefersInjectedPathsToSystemRoutesWhenFailingOver() {
        let systemWiFiID: MultiplexingPathIdentifier = 1
        let cellID: MultiplexingPathIdentifier = 2
        let relayID: MultiplexingPathIdentifier = 3
        let injectedWiFiID: MultiplexingPathIdentifier = 4
        let systemWiFi = PathSnapshot(identifier: systemWiFiID, state: .routeAvailable, isPrimary: true)
        let cell = PathSnapshot(identifier: cellID, state: .routeAvailable)
        let lostWiFi = PathSnapshot(identifier: injectedWiFiID, state: .routeUnavailable, priority: -10)

        let relay = PathSnapshot(identifier: relayID, state: .routeAvailable, priority: -20)
        XCTAssertEqual(
            decideByPriority(.pathChanged(injectedWiFiID), current: lostWiFi, others: [systemWiFi, cell, relay]),
            [.bringUp(relayID)]
        )

        let probingRelay = PathSnapshot(identifier: relayID, state: .probing, priority: -20)
        XCTAssertEqual(
            decideByPriority(.pathChanged(systemWiFiID), current: lostWiFi, others: [systemWiFi, cell, probingRelay]),
            []
        )

        let validatedSystemWiFi = PathSnapshot(identifier: systemWiFiID, state: .validated, isPrimary: true)
        let validatedRelay = PathSnapshot(identifier: relayID, state: .validated, priority: -20)
        XCTAssertEqual(
            decideByPriority(
                .pathChanged(relayID),
                current: lostWiFi,
                others: [validatedSystemWiFi, cell, validatedRelay]
            ),
            [.migrateTo(relayID)]
        )
    }

    // Fallbacks of the same priority wait for the current path to go away, then come up together,
    // and the client moves to whichever validates first and stays there.
    func testPriorityBringsUpEqualFallbacksTogetherOnceTheCurrentPathGoesAway() {
        let awdl = PathSnapshot(identifier: Self.wifi, state: .validated)
        let ethernet = PathSnapshot(identifier: Self.cell, state: .routeAvailable, priority: -10)
        let wifi = PathSnapshot(identifier: Self.other, state: .routeAvailable, priority: -10)
        XCTAssertEqual(
            decideByPriority(.pathChanged(Self.other), current: awdl, others: [ethernet, wifi]),
            []
        )

        let lostAWDL = PathSnapshot(identifier: Self.wifi, state: .routeUnavailable)
        XCTAssertEqual(
            decideByPriority(
                .pathChanged(Self.wifi),
                current: lostAWDL,
                others: [ethernet, wifi],
                probeSimultaneously: true
            ),
            [.bringUp(Self.cell), .bringUp(Self.other)]
        )

        let probingEthernet = PathSnapshot(identifier: Self.cell, state: .probing, priority: -10)
        let validatedWiFi = PathSnapshot(identifier: Self.other, state: .validated, priority: -10)
        XCTAssertEqual(
            decideByPriority(.pathChanged(Self.other), current: lostAWDL, others: [probingEthernet, validatedWiFi]),
            [.migrateTo(Self.other)]
        )
        XCTAssertEqual(
            decideByPriority(.pathChanged(Self.other), current: validatedWiFi, others: [lostAWDL, probingEthernet]),
            []
        )
    }

    // The best path failed validation, so the next one announced is brought up instead.
    func testPriorityBringsUpALowerPathAnnouncedAfterTheBestFails() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated)
        let best = PathSnapshot(identifier: Self.cell, state: .unreachable, priority: 100)
        let next = PathSnapshot(identifier: Self.other, state: .routeAvailable, priority: 99)
        XCTAssertEqual(
            decideByPriority(.pathChanged(Self.other), current: wifi, others: [best, next]),
            [.bringUp(Self.other)]
        )
        let validatedNext = PathSnapshot(identifier: Self.other, state: .validated, priority: 99)
        XCTAssertEqual(
            decideByPriority(.pathChanged(Self.other), current: wifi, others: [best, validatedNext]),
            [.migrateTo(Self.other)]
        )
    }

    // A better path announced while another is being probed waits for the client to move, then
    // comes up.
    func testPriorityBringsUpABetterPathOnceTheClientHasMoved() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated)
        let probingWired = PathSnapshot(identifier: Self.cell, state: .probing, priority: 99)
        let best = PathSnapshot(identifier: Self.other, state: .routeAvailable, priority: 100)
        XCTAssertEqual(decideByPriority(.pathChanged(Self.other), current: wifi, others: [probingWired, best]), [])

        let wired = PathSnapshot(identifier: Self.cell, state: .validated, priority: 99)
        XCTAssertEqual(
            decideByPriority(.pathChanged(Self.cell), current: wifi, others: [wired, best]),
            [.migrateTo(Self.cell)]
        )
        XCTAssertEqual(
            decideByPriority(.pathChanged(Self.cell), current: wired, others: [wifi, best]),
            [.bringUp(Self.other)]
        )
    }

    // MARK: - Client: fallback

    // The path the system advises falling back to is moved to even when the current path is fine.
    func testPrimaryFollowsAFallbackPathUntilItMigrates() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated, isPrimary: true)
        let steps: [(state: QUICPathState, expected: [MigrationDecision])] = [
            (.routeAvailable, [.bringUp(Self.cell)]),
            (.routeEstablished, [.assignCID(Self.cell)]),
            (.cidAssigned, [.probe(Self.cell)]),
            (.probing, []),
            (.validated, [.migrateTo(Self.cell)]),
        ]
        for step in steps {
            let cell = PathSnapshot(identifier: Self.cell, state: step.state, isFallback: true)
            XCTAssertEqual(
                decide(.pathChanged(Self.cell), current: wifi, others: [cell]),
                step.expected,
                "Fallback path in \(step.state)"
            )
        }
    }

    func testPrimaryIgnoresAnUnusableFallbackPath() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated, isPrimary: true)
        let cell = PathSnapshot(identifier: Self.cell, state: .unreachable, isFallback: true)
        XCTAssertEqual(decide(.pathChanged(Self.cell), current: wifi, others: [cell]), [])
    }

    // While the advice stands, the fallback path comes ahead of the primary path.
    func testPrimaryMovesToAValidatedFallbackPathWhenTheCurrentPathIsGone() {
        let lostWifi = PathSnapshot(identifier: Self.wifi, state: .routeUnavailable)
        let cell = PathSnapshot(identifier: Self.cell, state: .validated, isFallback: true)
        let other = PathSnapshot(identifier: Self.other, state: .validated, isPrimary: true)
        XCTAssertEqual(
            decide(.pathChanged(Self.wifi), current: lostWifi, others: [cell, other]),
            [.migrateTo(Self.cell)]
        )
    }

    // The client stays on the path the system advised falling back to. The primary path it left is validated and
    // primary, but is not a reason to go back while the advice stands.
    func testPrimaryStaysOnAFallbackPathItMovedTo() {
        let cell = PathSnapshot(identifier: Self.cell, state: .validated, isFallback: true)
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated, isPrimary: true)
        XCTAssertEqual(decide(.pathChanged(Self.cell), current: cell, others: [wifi]), [])
        XCTAssertEqual(decide(.pathChanged(Self.wifi), current: cell, others: [wifi]), [])
    }

    func testPrimaryLeavesAFallbackPathOnceTheAdviceIsWithdrawn() {
        let cell = PathSnapshot(identifier: Self.cell, state: .validated)
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated, isPrimary: true)
        XCTAssertEqual(decide(.pathChanged(Self.cell), current: cell, others: [wifi]), [.migrateTo(Self.wifi)])
    }

    // A path nothing needs yet waits until the connection has data, or the current path stops working.
    func testPrimaryDelaysValidatingAPathUntilItIsNeeded() {
        let primaryCell = PathSnapshot(identifier: Self.cell, state: .routeEstablished, isPrimary: true)
        let idleWifi = PathSnapshot(identifier: Self.wifi, state: .validated)
        XCTAssertEqual(
            decide(.pathChanged(Self.cell), current: idleWifi, others: [primaryCell], connectionIsIdle: true),
            []
        )
        XCTAssertEqual(
            decide(.pathChanged(Self.cell), current: idleWifi, others: [primaryCell]),
            [.assignCID(Self.cell)]
        )
        let lostWifi = PathSnapshot(identifier: Self.wifi, state: .routeUnavailable)
        XCTAssertEqual(
            decide(.pathChanged(Self.cell), current: lostWifi, others: [primaryCell], connectionIsIdle: true),
            [.assignCID(Self.cell)]
        )
    }

    // MARK: - Client: priority and loss

    private func decideByPriorityAndLoss(
        _ event: MigrationEvent,
        current: PathSnapshot,
        others: [PathSnapshot]
    ) -> [MigrationDecision] {
        let context = MigrationContext(currentPath: current, otherPaths: others)
        return FollowPriorityStrategy().pathEvent(event, now: .zero, context: context)
    }

    // Which path is primary is not a reason to move.
    func testPriorityIgnoresThePrimaryBit() {
        let cell = PathSnapshot(identifier: Self.cell, state: .validated, priority: 2)
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated, isPrimary: true)
        XCTAssertEqual(decideByPriorityAndLoss(.pathChanged(Self.wifi), current: cell, others: [wifi]), [])
        let lostCell = PathSnapshot(identifier: Self.cell, state: .routeUnavailable, isPrimary: true)
        let validatedOther = PathSnapshot(identifier: Self.other, state: .validated)
        let validatedWifi = PathSnapshot(identifier: Self.wifi, state: .validated, priority: 1)
        XCTAssertEqual(
            decideByPriorityAndLoss(
                .pathChanged(Self.cell),
                current: lostCell,
                others: [validatedWifi, validatedOther]
            ),
            [.migrateTo(Self.wifi)]
        )
    }

    func testPriorityMovesOffALossyPathToAValidatedOne() {
        let lossyWifi = PathSnapshot(identifier: Self.wifi, state: .validated, isLossy: true)
        let cell = PathSnapshot(identifier: Self.cell, state: .validated)
        XCTAssertEqual(
            decideByPriorityAndLoss(.pathChanged(Self.wifi), current: lossyWifi, others: [cell]),
            [.migrateTo(Self.cell)]
        )
    }

    func testPriorityStaysOnALossyPathWhenTheOtherIsLossyToo() {
        let lossyWifi = PathSnapshot(identifier: Self.wifi, state: .validated, isLossy: true)
        let lossyCell = PathSnapshot(identifier: Self.cell, state: .validated, isLossy: true)
        XCTAssertEqual(decideByPriorityAndLoss(.pathChanged(Self.wifi), current: lossyWifi, others: [lossyCell]), [])
    }

    // Losing packets on both, the client moves to the validated one that ranks above its own, and not back.
    func testPriorityMovesToALossyPathThatRanksAboveTheLossyCurrentPath() {
        let lossyWifi = PathSnapshot(identifier: Self.wifi, state: .validated, isLossy: true)
        let lossyCell = PathSnapshot(identifier: Self.cell, state: .validated, priority: 5, isLossy: true)
        XCTAssertEqual(
            decideByPriorityAndLoss(.pathChanged(Self.wifi), current: lossyWifi, others: [lossyCell]),
            [.migrateTo(Self.cell)]
        )
        XCTAssertEqual(decideByPriorityAndLoss(.pathChanged(Self.wifi), current: lossyCell, others: [lossyWifi]), [])
        // Not one that is still coming up
        let probingLossyCell = PathSnapshot(identifier: Self.cell, state: .probing, priority: 5, isLossy: true)
        XCTAssertEqual(
            decideByPriorityAndLoss(.pathChanged(Self.wifi), current: lossyWifi, others: [probingLossyCell]),
            []
        )
    }

    func testPriorityDoesNotMoveToALossyPathForItsPriority() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated, priority: 1)
        let lossyCell = PathSnapshot(identifier: Self.cell, state: .validated, priority: 9, isLossy: true)
        XCTAssertEqual(decideByPriorityAndLoss(.pathChanged(Self.cell), current: wifi, others: [lossyCell]), [])
    }

    func testPriorityPrefersAPathThatIsNotLossyOverTheOtherOnesPriority() {
        let lost = PathSnapshot(identifier: Self.wifi, state: .routeUnavailable)
        let lossyCell = PathSnapshot(identifier: Self.cell, state: .validated, priority: 9, isLossy: true)
        let other = PathSnapshot(identifier: Self.other, state: .validated, priority: 1)
        XCTAssertEqual(
            decideByPriorityAndLoss(.pathChanged(Self.wifi), current: lost, others: [lossyCell, other]),
            [.migrateTo(Self.other)]
        )
    }

    // Advice to fall back is for a client that follows the primary path.
    func testPriorityIgnoresAFallbackPath() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated)
        let cell = PathSnapshot(identifier: Self.cell, state: .validated, isFallback: true)
        XCTAssertEqual(decideByPriorityAndLoss(.pathChanged(Self.cell), current: wifi, others: [cell]), [])
    }

    // MARK: - Server

    func testServerValidatesPathsThePeerProbes() {
        let current = PathSnapshot(identifier: Self.wifi, state: .validated, isPrimary: true)
        let cases: [(state: QUICPathState, expected: [MigrationDecision])] = [
            (.routeEstablished, [.assignCID(Self.cell)]),
            (.cidAssigned, [.probe(Self.cell)]),
        ]
        for testCase in cases {
            let peerPath = PathSnapshot(identifier: Self.cell, state: testCase.state)
            XCTAssertEqual(
                decide(.peerProbed(Self.cell), isServer: true, current: current, others: [peerPath]),
                testCase.expected,
                "Peer path in \(testCase.state)"
            )
        }
    }

    // Probing waits for the CID; the connection reports getting one as a change to the path.
    func testServerProbesAPathOnceItHasACID() {
        let current = PathSnapshot(identifier: Self.wifi, state: .validated)
        let cell = PathSnapshot(identifier: Self.cell, state: .cidAssigned)
        XCTAssertEqual(
            decide(.pathChanged(Self.cell), isServer: true, current: current, others: [cell]),
            [.probe(Self.cell)]
        )
    }

    // A route coming up is not a reason to validate it; the peer has to use it first.
    func testServerDoesNotValidateARouteThePeerHasNotUsed() {
        let current = PathSnapshot(identifier: Self.wifi, state: .validated)
        let cell = PathSnapshot(identifier: Self.cell, state: .routeEstablished)
        XCTAssertEqual(
            decide(.pathChanged(Self.cell), isServer: true, current: current, others: [cell]),
            []
        )
    }

    func testServerBringsUpEveryAnnouncedPath() {
        let current = PathSnapshot(identifier: Self.wifi, state: .validated, isPrimary: true)
        let peerPath = PathSnapshot(identifier: Self.cell, state: .routeAvailable)
        XCTAssertEqual(
            decide(.pathChanged(Self.cell), isServer: true, current: current, others: [peerPath]),
            [.bringUp(Self.cell)]
        )
    }

    // Being primary means nothing to a server; only the peer's packets move it.
    func testServerIgnoresThePrimaryPath() {
        let current = PathSnapshot(identifier: Self.wifi, state: .validated)
        let cell = PathSnapshot(identifier: Self.cell, state: .validated, isPrimary: true)
        XCTAssertEqual(
            decide(.pathChanged(Self.cell), isServer: true, current: current, others: [cell]),
            []
        )
    }

    func testServerMovesToAValidatedPeerPath() {
        let current = PathSnapshot(identifier: Self.wifi, state: .validated)
        let cell = PathSnapshot(identifier: Self.cell, state: .validated)
        XCTAssertEqual(
            decide(.pathChanged(Self.cell), isServer: true, current: current, others: [cell], peerPathID: Self.cell),
            [.migrateTo(Self.cell)]
        )
    }

    // The server moves as soon as it starts validating the peer's path, rather than waiting for
    // validation to finish (RFC 9000 9.3).
    func testServerMovesToThePeerPathOnceProbingStarts() {
        let current = PathSnapshot(identifier: Self.wifi, state: .validated)
        let steps: [(state: QUICPathState, expected: [MigrationDecision])] = [
            (.routeEstablished, [.assignCID(Self.cell)]),
            (.cidAssigned, [.probe(Self.cell)]),
            (.probing, [.migrateTo(Self.cell)]),
            (.validated, [.migrateTo(Self.cell)]),
        ]
        for step in steps {
            let cell = PathSnapshot(identifier: Self.cell, state: step.state)
            XCTAssertEqual(
                decide(
                    .pathChanged(Self.cell),
                    isServer: true,
                    current: current,
                    others: [cell],
                    peerPathID: Self.cell
                ),
                step.expected,
                "Peer path in \(step.state)"
            )
        }
    }

    // The peer went back to the current path before the other one validated, so validating it
    // later must not move the server.
    func testServerStaysWhenThePeerComesBack() {
        let current = PathSnapshot(identifier: Self.wifi, state: .validated)
        let cell = PathSnapshot(identifier: Self.cell, state: .validated)
        XCTAssertEqual(
            decide(
                .pathChanged(Self.cell),
                isServer: true,
                current: current,
                others: [cell],
                peerPathID: Self.wifi
            ),
            []
        )
    }

    // RFC 9000 9.3.2: a peer path that fails validation leaves the server where it was.
    func testServerStaysWhenThePeerPathFailsValidation() {
        let current = PathSnapshot(identifier: Self.wifi, state: .validated)
        let cell = PathSnapshot(identifier: Self.cell, state: .unreachable)
        XCTAssertEqual(
            decide(
                .pathChanged(Self.cell),
                isServer: true,
                current: current,
                others: [cell],
                peerPathID: Self.cell
            ),
            []
        )
    }

    // The server followed the peer onto a path that then failed validation, or went away. It goes
    // back to the validated path it left (RFC 9000 9.3.2).
    func testServerGoesBackWhenThePathItMovedToFails() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated)
        for state in [QUICPathState.unreachable, .routeUnavailable] {
            let cell = PathSnapshot(identifier: Self.cell, state: state)
            XCTAssertEqual(
                decide(.pathChanged(Self.cell), isServer: true, current: cell, others: [wifi], peerPathID: Self.cell),
                [.migrateTo(Self.wifi)],
                "Current path in \(state)"
            )
        }
    }

    // With nothing validated to go back to, the server stays on the failed path.
    func testServerStaysOnAFailedPathWithNothingToGoBackTo() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .cidAssigned)
        let cell = PathSnapshot(identifier: Self.cell, state: .unreachable)
        XCTAssertEqual(
            decide(.pathChanged(Self.cell), isServer: true, current: cell, others: [wifi], peerPathID: Self.cell),
            []
        )
    }

    // The peer went back to the validated path before the server finished validating the one it
    // followed the peer onto.
    func testServerFollowsThePeerBackToTheValidatedPath() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated)
        let cell = PathSnapshot(identifier: Self.cell, state: .probing)
        XCTAssertEqual(
            decide(.pathChanged(Self.wifi), isServer: true, current: cell, others: [wifi], peerPathID: Self.wifi),
            [.migrateTo(Self.wifi)]
        )
    }

    // The path it left stays until the one the server moved to is validated.
    func testServerKeepsThePathItLeftUntilTheNewOneValidates() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated)
        let cell = PathSnapshot(identifier: Self.cell, state: .probing)
        XCTAssertEqual(
            decide(.pathChanged(Self.cell), isServer: true, current: cell, others: [wifi], peerPathID: Self.cell),
            []
        )
    }

    func testServerTearsDownOtherPathsOnceThePeerPathValidates() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated)
        let other = PathSnapshot(identifier: Self.other, state: .probing)
        let cell = PathSnapshot(identifier: Self.cell, state: .validated)
        XCTAssertEqual(
            decide(
                .pathChanged(Self.cell),
                isServer: true,
                current: cell,
                others: [wifi, other],
                peerPathID: Self.cell
            ),
            [.tearDown(Self.wifi), .tearDown(Self.other)]
        )
    }

    // A path the peer starts probing while the server is on a validated path is not torn down:
    // the event is about that path, not the current one.
    func testServerKeepsAPathThePeerStartsProbing() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated)
        let cell = PathSnapshot(identifier: Self.cell, state: .probing)
        XCTAssertEqual(
            decide(.pathChanged(Self.cell), isServer: true, current: wifi, others: [cell], peerPathID: Self.wifi),
            []
        )
    }

    // The peer has moved but the server has not caught up yet, so the path it is on is not one to
    // tidy up around.
    func testServerKeepsOtherPathsWhileThePeerIsElsewhere() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated)
        let cell = PathSnapshot(identifier: Self.cell, state: .unreachable)
        let other = PathSnapshot(identifier: Self.other, state: .validated)
        XCTAssertEqual(
            decide(
                .pathChanged(Self.wifi),
                isServer: true,
                current: wifi,
                others: [cell, other],
                peerPathID: Self.cell
            ),
            []
        )
    }

    // MARK: - Failing over, disabled, and the preferred address

    // A client whose current path is gone moves to a validated path at once, the primary one first, without waiting
    // for a path to become primary.
    func testClientFailsOverToAValidatedPathThatIsNotPrimary() {
        let lostWifi = PathSnapshot(identifier: Self.wifi, state: .routeUnavailable, isPrimary: true)
        let cell = PathSnapshot(identifier: Self.cell, state: .validated)
        XCTAssertEqual(decide(.pathChanged(Self.wifi), current: lostWifi, others: [cell]), [.migrateTo(Self.cell)])

        let primaryOther = PathSnapshot(identifier: Self.other, state: .validated, isPrimary: true)
        XCTAssertEqual(
            decide(.pathChanged(Self.wifi), current: lostWifi, others: [cell, primaryOther]),
            [.migrateTo(Self.other)]
        )
        // A primary path that is still coming up does not stop the client moving to the validated one
        let comingUp = PathSnapshot(identifier: Self.other, state: .routeAvailable, isPrimary: true)
        XCTAssertEqual(
            decide(.pathChanged(Self.wifi), current: lostWifi, others: [cell, comingUp]),
            [.migrateTo(Self.cell)]
        )
    }

    // What a strategy still has to try once the current path is gone.
    func testStrategiesSayWhetherTheyHaveAPathLeftToTry() {
        let lostWifi = PathSnapshot(identifier: Self.wifi, state: .routeUnavailable)
        let availableCell = PathSnapshot(identifier: Self.cell, state: .routeAvailable)
        let primaryCell = PathSnapshot(identifier: Self.cell, state: .routeAvailable, isPrimary: true)
        let validatedCell = PathSnapshot(identifier: Self.cell, state: .validated)

        func context(_ others: [PathSnapshot]) -> MigrationContext {
            MigrationContext(currentPath: lostWifi, otherPaths: others)
        }
        XCTAssertFalse(FollowPrimaryStrategy().hasCandidate(context: context([availableCell])))
        XCTAssertTrue(FollowPrimaryStrategy().hasCandidate(context: context([primaryCell])))
        XCTAssertTrue(FollowPrimaryStrategy().hasCandidate(context: context([validatedCell])))
        XCTAssertTrue(FollowPriorityStrategy().hasCandidate(context: context([availableCell])))
        XCTAssertFalse(FollowPriorityStrategy().hasCandidate(context: context([])))
        XCTAssertFalse(DisabledStrategy().hasCandidate(context: context([validatedCell])))
        XCTAssertFalse(FollowPeerStrategy().hasCandidate(context: context([validatedCell])))
    }

    // A client whose multipath service is disabled brings up nothing and moves nowhere.
    func testDisabledClientDoesNothing() {
        let lostWifi = PathSnapshot(identifier: Self.wifi, state: .routeUnavailable, isPrimary: true)
        let cell = PathSnapshot(identifier: Self.cell, state: .validated, isPrimary: true)
        let context = MigrationContext(currentPath: lostWifi, otherPaths: [cell])
        XCTAssertEqual(
            MigrationStrategy.disabled(DisabledStrategy()).pathEvent(
                .pathChanged(Self.cell),
                now: .zero,
                context: context
            ),
            []
        )
    }

    // Whatever its strategy, a client takes a path to the server's preferred address through validation, and moves
    // there once it is validated, before anything else.
    func testClientFollowsThePathToThePreferredAddress() {
        let wifi = PathSnapshot(identifier: Self.wifi, state: .validated, isPrimary: true)
        let steps: [(state: QUICPathState, expected: [MigrationDecision])] = [
            (.routeAvailable, [.bringUp(Self.cell)]),
            (.routeEstablished, [.assignCID(Self.cell)]),
            (.cidAssigned, [.probe(Self.cell)]),
            (.probing, []),
            (.validated, [.migrateTo(Self.cell)]),
        ]
        for strategy in [
            MigrationStrategy.disabled(DisabledStrategy()),
            .followPrimary(FollowPrimaryStrategy()),
            .followPriority(FollowPriorityStrategy()),
        ] {
            for (state, expected) in steps {
                let preferred = PathSnapshot(identifier: Self.cell, state: state, isPreferredAddress: true)
                let context = MigrationContext(currentPath: wifi, otherPaths: [preferred])
                XCTAssertEqual(
                    strategy.pathEvent(.pathChanged(Self.cell), now: .zero, context: context),
                    expected,
                    "\(strategy) \(state)"
                )
            }
        }
        // A server moves to it only when its peer does
        let preferred = PathSnapshot(identifier: Self.cell, state: .validated, isPreferredAddress: true)
        XCTAssertEqual(
            decide(.pathChanged(Self.cell), isServer: true, current: wifi, others: [preferred]),
            []
        )
    }
}

#endif
