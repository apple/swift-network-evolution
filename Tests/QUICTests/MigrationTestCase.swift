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
#elseif canImport(Network)
// Internal build note: libnetcore compiles the harness into the Network module, so the harness SPI
// comes from there rather than from a separate module.
@_spi(TestHarness) import Network
#endif

@available(Network 0.1.0, *)
let migrationTestsLogPrefixer: LogPrefixer = LogPrefixer("[MigrationTests]")

/// What the migration tests share: a client connection whose handshake is confirmed, and ways to give it paths and
/// tell it what happens to them.
@available(Network 0.1.0, *)
class MigrationTestCase: XCTestCase {
    var connection: QUICConnection!
    // The base linkages are storage-backed, so lower harnesses have to come from storage
    // rather than being wrapped in a bare linkage.
    let storage = TestNetworkProtocolStorage(context: .implicitContext)

    static let oldCID = QUICConnectionID([0xA1, 0xA2, 0xA3, 0xA4])!
    static let newCID = QUICConnectionID([0xB1, 0xB2, 0xB3, 0xB4])!
    static let otherCID = QUICConnectionID([0xC1, 0xC2, 0xC3, 0xC4])!

    override func setUp() {
        connection = NetworkContext.implicitContext.onQueue {
            QUICConnection(context: .implicitContext)
        }

        let expectation = XCTestExpectation()
        connection.context.async {
            self.setUpConnection(parameters: nil)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // These connections never run a handshake, so most tests confirm it straight away: the
    // migration strategy does not run before then.
    func setUpConnection(parameters: Parameters?, handshakeConfirmed: Bool = true) {
        try? self.connection.setup(remote: nil, local: nil, parameters: parameters, path: nil)
        self.connection.recovery = Recovery(logPrefixer: migrationTestsLogPrefixer)
        self.connection.recovery.connection = self.connection
        if handshakeConfirmed {
            confirmHandshake()
        }
    }

    // Confirms the handshake the way a real one does, minus the handshake itself, which
    // `confirmHandshake` otherwise waits for.
    func confirmHandshake() {
        connection.state = .connected
        connection.fromExternal { eventContext in
            self.connection.confirmHandshake(in: &eventContext)
        }
    }

    // Replaces the connection `setUp` made with a fresh one. The old connection holds itself through
    // its metadata handlers and its recovery, and only closing it breaks those cycles, so it is torn
    // down here. `tearDown` does the same for whichever connection the test ends with.
    func replaceConnection(parameters: Parameters?, handshakeConfirmed: Bool) {
        connection.destroyFromExternalTest()
        connection = QUICConnection(context: .implicitContext)
        setUpConnection(parameters: parameters, handshakeConfirmed: handshakeConfirmed)
    }

    // Replaces the client connection `setUp` made with a server one. Must be called before any
    // path is made.
    func becomeServer(handshakeConfirmed: Bool = true) {
        var parameters = Parameters(context: .implicitContext)
        parameters.isServer = true
        replaceConnection(parameters: parameters, handshakeConfirmed: handshakeConfirmed)
    }

    override func tearDown() {
        self.connection.currentPathID = nil
        // The paths built by `makePath` outlive the test body, and migration only destroys the
        // one it migrated away from. Destroying the connection releases whatever is left.
        self.connection.context.onQueue {
            self.connection.destroyFromExternalTest()
        }
    }

    // Builds a path that is open for sending, backed by a lower harness, with its DCID
    // registered in `remoteCIDs` so it can be retired. `validated` drives it to the
    // validated state so `migrate(to:)` will accept it. Without `assignCID` the path stays in
    // `routeEstablished` and its CID is left in `remoteCIDs` for the connection to hand out, unless
    // `registerCID` is false, in which case the peer never issued it. Paths are injected unless
    // `injected` is false, in which case they stand for paths that come from the system.
    func makePath(
        dcid: QUICConnectionID,
        sequenceNumber: UInt64,
        validated: Bool,
        assignCID: Bool = true,
        registerCID: Bool = true,
        injected: Bool = true
    ) -> MultiplexingPathIdentifier {
        makePathWithLower(
            dcid: dcid,
            sequenceNumber: sequenceNumber,
            validated: validated,
            assignCID: assignCID,
            registerCID: registerCID,
            injected: injected
        ).path
    }

    func makePathWithLower(
        dcid: QUICConnectionID,
        sequenceNumber: UInt64,
        validated: Bool,
        assignCID: Bool = true,
        registerCID: Bool = true,
        injected: Bool = true
    ) -> (path: MultiplexingPathIdentifier, lower: DatagramLowerHarness<TestDatagramLinkageFamily>) {
        let (lower, lowerLinkage) = storage.createDatagramLowerHarness(
            identifier: "\(sequenceNumber)",
            context: .implicitContext
        )
        lower.fromExternal { eventContext in
            lower.connect(in: &eventContext)
        }
        // Every caller builds its paths from inside `context.async`, so this runs on the context.
        var path = QUICPath.makeFromExternalTest(parent: self.connection)
        path.set(interface: nil, priority: 0, isInitial: true)  // -> .routeEstablished
        // A client tears down only injected paths once they become unusable.
        path.pathIsInjected = injected
        if assignCID {
            connection.fromExternal { eventContext in
                path.assignDCID(dcid, in: &eventContext)  // -> .cidAssigned (open for sending)
            }
        }
        if validated {
            path.state = .probing
            path.state = .validated
        }
        // The path is a framework protocol, so it is bound through the base form of the
        // harness's linkage.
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
        guard registerCID else {
            return (pathID, lower)
        }
        try? connection.remoteCIDs.insert(
            sequenceNumber: sequenceNumber,
            connectionID: dcid,
            token: QUICStatelessResetToken(Array(repeating: UInt8(sequenceNumber & 0xff), count: 16))!
        )
        if assignCID, let managedCID = connection.remoteCIDs.first(where: { $0.connectionID == dcid }) {
            connection.remoteCIDs.markUsed(managedCID)
        }
        return (pathID, lower)
    }

    // Makes `oldPath` current and `newPath` another path, then migrates to `newPath`.
    func migrate(from oldPath: MultiplexingPathIdentifier, to newPath: MultiplexingPathIdentifier) {
        connection.currentPathID = oldPath
        connection.fromExternal { eventContext in
            self.connection.migrate(to: newPath, in: &eventContext)
        }
    }

    func peerSentPacket(number: PacketNumber, isNonProbing: Bool = true, on path: MultiplexingPathIdentifier) {
        connection.fromExternal { eventContext in
            self.connection.peerSentPacket(number: number, isNonProbing: isNonProbing, on: path, in: &eventContext)
        }
    }

    // Reports `event` on `path` the way the path itself does.
    func sendPathEvent(_ event: MultiplexingPathEvent, on path: MultiplexingPathIdentifier) {
        let properties = connection.testPath(path) { $0.pathProperties }
        connection.fromExternal { eventContext in
            self.connection.handlePathChanged(
                path: path,
                event: event,
                pathProperties: properties,
                in: &eventContext
            )
        }
    }

    func queueApplicationData() {
        connection.applicationPendingItems.prependDatagramFlowToService(MultiplexedFlowIdentifier(testValue: 1))
    }

    func firePathRecoveryTimer(after timeout: NetworkDuration) {
        connection.fromExternal { eventContext in
            self.connection.timer.timerFired(at: self.connection.now.advanced(by: timeout), in: &eventContext)
        }
    }

    static func cid(_ value: UInt8) -> QUICConnectionID {
        QUICConnectionID([value, value, value, value])!
    }

    var queuedRetirements: [UInt64] {
        connection.queuedRetireConnectionIDSequences
    }

    func newConnectionID(sequence: UInt64, retirePriorTo: UInt64 = 0) -> Bool {
        let frame = FrameNewConnectionID(
            sequence: sequence,
            retirePriorToSequence: retirePriorTo,
            connectionID: Self.cid(UInt8(sequence)),
            statelessResetToken: QUICStatelessResetToken(Array(repeating: UInt8(sequence), count: 16))!
        )
        var result = false
        connection.fromExternal { eventContext in
            result = self.connection.processNewConnectionIDFrame(frame, in: &eventContext)
        }
        return result
    }

    func validate(_ path: MultiplexingPathIdentifier) {
        let challenge = PendingChallenge(sentTime: connection.now)
        connection.testPath(path) { $0.pendingOutboundChallenges.append(challenge) }
        connection.fromExternal { eventContext in
            self.connection.handlePathChallengeResponse(path: path, data: challenge.data, in: &eventContext)
        }
    }

    func makeInterface(_ index: Int) throws -> Interface {
        try Interface(index: index, name: "en\(index)")
    }

    // An interface of a kind, with a link quality, for paths that run over it.
    func makeInterface(
        _ index: Int,
        name: String,
        type: InterfaceType,
        subtype: InterfaceSubtype = .other,
        linkQuality: PathProperties.LinkQuality = .unknown
    ) -> Interface {
        Interface(index: index, name: name, type: type, subtype: subtype, linkQuality: linkQuality)
    }

    // Two validated paths: the first is current and the second is held in reserve.
    func makeCurrentAndStandbyPaths() -> (
        current: MultiplexingPathIdentifier, standby: MultiplexingPathIdentifier
    ) {
        let current = makePath(dcid: Self.oldCID, sequenceNumber: 1, validated: true, injected: false)
        let standby = makePath(dcid: Self.newCID, sequenceNumber: 2, validated: true, injected: false)
        connection.currentPathID = current
        return (current, standby)
    }

    // The probe timeout count of a path went up, as it does in the middle of Recovery, where the path is borrowed.
    // The strategy hears of it once the work is done.
    func simulateProbeTimeoutCount(_ count: Int, on path: MultiplexingPathIdentifier) {
        connection.testPath(path) { (path: inout QUICPath) in
            path.recoveryState.PTOCount = count
            self.connection.noteProbeTimeoutCountChanged(on: &path)
        }
        connection.fromExternal { eventContext in
            self.connection.runQueuedMigrationEvents(in: &eventContext)
        }
    }

    // Runs `body` on the connection's queue, as the connection's own events do, and waits for it.
    func onConnectionQueue(_ body: @escaping () -> Void) {
        let expectation = XCTestExpectation()
        connection.context.async {
            body()
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
    }

    // MARK: - Scenarios
    //
    // A scenario drives the connection the way the owner of its paths does: it announces routes, connects the ones
    // the connection brings up, takes them away, and answers the connection's challenges for the peer.

    // The lower protocols of the paths a scenario announced, so that it can connect or fail them later.
    var scenarioLowers: [MultiplexingPathIdentifier: DatagramLowerHarness<TestDatagramLinkageFamily>] = [:]
    private var nextScenarioSequence: UInt64 = 0

    // The connection's path that the handshake ran on: validated, current, and the system's primary path.
    @discardableResult
    func connectInitialPath(over interface: Interface) -> MultiplexingPathIdentifier {
        let (path, lower) = makePathWithLower(
            dcid: Self.cid(0xF0),
            sequenceNumber: 0,
            validated: true,
            injected: false
        )
        connection.testPath(path) { (path: inout QUICPath) in
            path.interface = interface
            path.pathIsPrimary = true
        }
        connection.currentPathID = path
        scenarioLowers[path] = lower
        return path
    }

    // The peer issues a CID that a new path can use.
    func receiveCID(sequence: UInt64) {
        try? connection.remoteCIDs.insert(
            sequenceNumber: sequence,
            connectionID: Self.cid(UInt8(truncatingIfNeeded: 0x10 + sequence)),
            token: QUICStatelessResetToken(Array(repeating: UInt8(truncatingIfNeeded: sequence), count: 16))!
        )
    }

    // The peer has no CID left for a new path to use.
    func dropUnusedCIDs() {
        while let unused = connection.remoteCIDs.first(where: { !$0.used }) {
            connection.remoteCIDs.retire(connectionID: unused.connectionID)
        }
    }

    // The system announces a route over `interface`. Its lower protocol connects when the connection brings the path
    // up. A primary route takes over as the system's primary path from the others.
    @discardableResult
    func announcePath(
        over interface: Interface,
        priority: Int = 0,
        isPrimary: Bool = false,
        injected: Bool = false,
        preferredAddress: Bool = false
    ) -> MultiplexingPathIdentifier {
        nextScenarioSequence += 1
        let (lower, lowerLinkage) = storage.createDatagramLowerHarness(
            identifier: "scenario-\(nextScenarioSequence)",
            context: .implicitContext
        )
        var path = QUICPath.makeFromExternalTest(parent: connection)
        path.pathIsInjected = injected
        _ = try? path.attachLowerProtocol(lowerLinkage.base)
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
        scenarioLowers[pathID] = lower
        if isPrimary {
            makePrimary(pathID)
        }
        connection.fromExternal { eventContext in
            self.connection.handlePathChanged(
                path: pathID,
                event: .available(local: nil, remote: nil, path: nil, parameters: nil),
                pathProperties: MultiplexingPathProperties(
                    isPrimary: isPrimary,
                    isInjected: injected,
                    priority: priority,
                    interface: interface,
                    isPreferredAddress: preferredAddress
                ),
                in: &eventContext
            )
        }
        return pathID
    }

    // The route of `path` is announced again, which is how it becomes, or stops being, the system's primary path.
    func reannounce(_ path: MultiplexingPathIdentifier, isPrimary: Bool) {
        if isPrimary {
            makePrimary(path)
        } else {
            connection.testPath(path) { $0.pathIsPrimary = false }
        }
        sendPathEvent(.available(local: nil, remote: nil, path: nil, parameters: nil), on: path)
    }

    private func makePrimary(_ pathID: MultiplexingPathIdentifier) {
        connection.applyToAllMutablePaths { (path: inout QUICPath) in
            path.pathIsPrimary = path.pathIdentifier == pathID
        }
    }

    // The lower protocol of `path` connects, as it does when the system establishes the route itself.
    func establish(_ path: MultiplexingPathIdentifier) {
        guard let lower = scenarioLowers[path] else {
            sendPathEvent(.established, on: path)
            return
        }
        lower.fromExternal { eventContext in
            lower.connect(in: &eventContext)
        }
    }

    // The route of `path` goes away.
    func pathGoesAway(_ path: MultiplexingPathIdentifier) {
        sendPathEvent(.unavailable, on: path)
    }

    // The lower protocol of `path` fails with `error`.
    func failPath(_ path: MultiplexingPathIdentifier, with error: NetworkError) {
        scenarioLowers[path]?.deliverDisconnectedEvent(error: error)
    }

    // The peer answers the challenge on `path`, which validates it.
    func respondToChallenge(on path: MultiplexingPathIdentifier) {
        validate(path)
    }

    // Probes `path` until it has used up its challenges, as the migration timer does, then lets the timer report it.
    func exhaustChallenges(on path: MultiplexingPathIdentifier) {
        var now = connection.now
        for _ in 0...QUICPath.maximumPendingChallenges {
            now = now.advanced(by: .seconds(60))
            var pendingItems = PendingItems(packetNumberSpace: .applicationData)
            connection.fromExternal { eventContext in
                self.connection.testPath(path) {
                    $0.addPathChallenge(to: &pendingItems, now: now, in: &eventContext)
                }
            }
        }
        connection.fromExternal { eventContext in
            self.connection.migrationTimerFired(at: now, in: &eventContext)
        }
    }

    func setRTT(_ rtt: NetworkDuration, on path: MultiplexingPathIdentifier) {
        connection.testPath(path) { $0.rtt.smoothedRTT = rtt }
    }

    // The round trip time of the current path changed, as an acknowledgement says.
    func currentPathRTTChanged(to rtt: NetworkDuration) {
        connection.testCurrentPath { $0.rtt.smoothedRTT = rtt }
        connection.checkFallbackRTT()
        connection.fromExternal { eventContext in
            self.connection.runQueuedMigrationEvents(in: &eventContext)
        }
    }

    func adviseFallback(
        to interface: Interface?,
        shouldFallback: Bool = true,
        isWeak: Bool = false,
        isPreferred: Bool = false
    ) {
        connection.fromExternal { eventContext in
            self.connection.handleFallbackChanged(
                FallbackAdvice(
                    interface: interface,
                    shouldFallback: shouldFallback,
                    isWeak: isWeak,
                    isPreferred: isPreferred
                ),
                in: &eventContext
            )
        }
    }

    // `count` keep-alives are waiting for an answer on the current path.
    func keepalivesOutstanding(_ count: Int) {
        let previous = connection.unackedKeepaliveCount
        connection.unackedKeepaliveCount = count
        if count > previous {
            connection.fromExternal { eventContext in
                self.connection.keepaliveOutstandingChanged(in: &eventContext)
            }
        } else {
            connection.keepaliveAcknowledged()
            connection.fromExternal { eventContext in
                self.connection.runQueuedMigrationEvents(in: &eventContext)
            }
        }
    }

    func beginValidation(of path: MultiplexingPathIdentifier) {
        connection.fromExternal { eventContext in
            self.connection.beginValidation(of: path, in: &eventContext)
        }
    }

    func pathCount(in state: QUICPathState) -> Int {
        var count = 0
        connection.applyToAllPaths { (path: borrowing QUICPath) in
            if path.state == state { count += 1 }
        }
        return count
    }

    func state(of path: MultiplexingPathIdentifier) -> QUICPathState {
        connection.testPath(path) { $0.state }
    }

    func isLossy(_ path: MultiplexingPathIdentifier) -> Bool {
        connection.testPath(path) { $0.isLossy }
    }

    var telemetry: MigrationTelemetry {
        connection.migration.telemetry
    }
}

#endif
