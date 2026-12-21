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

#if canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#elseif canImport(Musl)
import Musl
#elseif canImport(os)
internal import os
#endif

// Advice around when to fall back between interfaces based on quality
@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public struct FallbackAdvice: Equatable, Sendable {
    // The interface to move to. Nil withdraws the advice.
    public var interface: Interface?
    public var shouldFallback: Bool
    // Weak advice only starts looking at whether the current path works; it does not move the connection.
    public var isWeak: Bool
    // The system wants the move whatever the current path looks like.
    public var isPreferred: Bool

    public init(interface: Interface?, shouldFallback: Bool, isWeak: Bool = false, isPreferred: Bool = false) {
        self.interface = interface
        self.shouldFallback = shouldFallback
        self.isWeak = isWeak
        self.isPreferred = isPreferred
    }
}

@available(Network 0.1.0, *)
struct Migration: ~Copyable {
    static let defaultMigrationVersion = 9
    static let defaultPTOThreshold = 3
    static let defaultKeepaliveThreshold = 2
    static let defaultFallbackThresholdMilliseconds = 100
    static let defaultPathRecoveryTimeoutSeconds = 10

    var timerID: Timer.TimerID?
    var pathRecoveryTimerID: Timer.TimerID?

    var primaryPathID: MultiplexingPathIdentifier = .none

    // Chosen in `QUICConnection.setup`, once the options are known.
    var strategy: MigrationStrategy

    // The system's latest advice about falling back, kept so a path that arrives after it is advised on.
    var fallbackAdvice: FallbackAdvice?
    // A fallback is waiting for the current path to get poor enough, or for the fallback to prove better.
    var needsFallbackEvaluation = false
    var fallbackThreshold: NetworkDuration = .milliseconds(Migration.defaultFallbackThresholdMilliseconds)
    var ignoreLinkQuality = false

    // The connection has no path it can use and has said so; set again when it has one.
    var notifiedLostPath = false

    // A QUIC connection carried inside another protocol does not track paths, unless it was asked to migrate.
    var ignoresEvents = false

    // Timeout to close a connection without paths. Nil when the timer is not running.
    var pathRecoveryDeadline: NetworkClock.Instant?

    // The migration attempts reported in the data transfer snapshot
    var telemetry = MigrationTelemetry()

    // The addresses the server asked the client to move to (RFC 9000 9.6), and whether the client is moving there
    var preferredIPv4Address: AddressEndpoint?
    var preferredIPv6Address: AddressEndpoint?
    var pendingPreferredAddressMigration = false
    var preferredAddressesInstalled = false
    // The client moved to the server's preferred address, after which its strategy alone decides where it goes
    var hasMovedToPreferredAddress = false

    // A path is lossy at this many consecutive probe timeouts, or this many
    // unanswered keep-alives.
    var ptoThreshold = Migration.defaultPTOThreshold
    var keepaliveThreshold = Migration.defaultKeepaliveThreshold
    // The current path's keep-alives were answered while it was borrowed, so whether it is lossy is looked at again
    var lossinessRefreshPending = false

    init(isServer: Bool, multipathService: Parameters.MultipathServiceType = .handover) {
        self.init(strategy: Self.strategy(isServer: isServer, multipathService: multipathService))
    }

    init(strategy: MigrationStrategy) {
        self.strategy = strategy
    }

    // A server follows its peer. A client follows the priorities of its paths when its multipath service is
    // interactive or aggregate, does not migrate when it is disabled, and follows the primary path otherwise.
    static func strategy(
        isServer: Bool,
        multipathService: Parameters.MultipathServiceType,
        probeSimultaneously: Bool = false
    ) -> MigrationStrategy {
        if isServer {
            return .followPeer(FollowPeerStrategy())
        }
        switch multipathService {
        case .disabled:
            return .disabled(DisabledStrategy())
        case .interactive, .aggregate:
            return .followPriority(FollowPriorityStrategy(probeSimultaneously: probeSimultaneously))
        default:
            return .followPrimary(FollowPrimaryStrategy())
        }
    }

    // Only a client that follows the primary path takes the system's advice to fall back.
    var followsFallbackAdvice: Bool {
        if case .followPrimary = strategy { return true }
        return false
    }

    // Only a client that follows priorities moves off a path that is losing packets.
    var movesOffLossyPaths: Bool {
        if case .followPriority = strategy { return true }
        return false
    }

    // Where the peer sent its highest-numbered non-probing packet.
    private(set) var peerPathID: MultiplexingPathIdentifier?
    private var largestNonProbingPacketNumber: PacketNumber?

    // Whether a non-probing packet from the peer moves the peer to a different path. Only the
    // highest-numbered one counts (RFC 9000 9.3).
    func nonProbingPacketMovesPeer(number: PacketNumber, on pathID: MultiplexingPathIdentifier) -> Bool {
        if let largestNonProbingPacketNumber, number <= largestNonProbingPacketNumber {
            return false
        }
        return peerPathID != pathID
    }

    /// What a non-probing packet from the peer means for where the peer is.
    enum PeerPacketResult: Equatable {
        /// The packet is older than the highest-numbered non-probing packet so far, so it says nothing about
        /// where the peer is now (RFC 9000 9.3).
        case olderThanLatest
        /// The packet is the newest, and came from the path the peer was already on.
        case peerStayedOnPath
        /// The packet is the newest, and came from a different path than the one the peer was on.
        case peerMovedToPath
    }

    // Records a non-probing packet from the peer, and reports what it means for where the peer is. Only the
    // highest-numbered one counts, so an older one is ignored. One look at the state does what
    // `nonProbingPacketMovesPeer` and `recordNonProbingPacket` do in two.
    mutating func notePeerPacket(number: PacketNumber, on pathID: MultiplexingPathIdentifier) -> PeerPacketResult {
        if let largestNonProbingPacketNumber, number <= largestNonProbingPacketNumber {
            return .olderThanLatest
        }
        largestNonProbingPacketNumber = number
        let moved = peerPathID != pathID
        peerPathID = pathID
        return moved ? .peerMovedToPath : .peerStayedOnPath
    }

    // Records a non-probing packet from the peer. An older one than the highest-numbered so far
    // is ignored.
    mutating func recordNonProbingPacket(number: PacketNumber, on pathID: MultiplexingPathIdentifier) {
        if let largestNonProbingPacketNumber, number <= largestNonProbingPacketNumber {
            return
        }
        largestNonProbingPacketNumber = number
        peerPathID = pathID
    }

    private(set) var activeMigrationDisabled = false
    mutating func disableActiveMigration() {
        activeMigrationDisabled = true
    }

    func probingPathCount(_ connection: QUICConnection) -> Int {
        var probingPaths = 0
        connection.applyToAllPaths { (path: borrowing QUICPath) in
            if path.state.isProbing {
                probingPaths += 1
            }
        }
        return probingPaths
    }
}

/// What waits for the frames of a packet to have been processed.
///
/// A path's update cannot look at the other paths or run the migration strategy, and the strategy
/// must not run in the middle of a packet. The work is noted here and done once the packet is handled.
/// It is one value so that the per-packet bookkeeping is one look at it, not one for each field.
@available(Network 0.1.0, *)
struct PacketMigrationWork {
    /// Migration events wait for the end of the packet, while this is set
    var isHandlingPacket = false
    var pendingMigrationEvents: [MigrationEvent] = []
    /// A path changed what the migration timer waits for, and the timer is reset at the end of the packet or send.
    var migrationTimerResetPending = false
    /// The time the path that asked for the reset was working at, which the reset is measured from
    var migrationTimerResetNow: NetworkClock.Instant = .zero

    /// Ends a packet whose handling was cut short. Whatever waited for its end is dropped.
    @inline(always)
    mutating func abandonPacket() {
        isHandlingPacket = false
        if !pendingMigrationEvents.isEmpty {
            pendingMigrationEvents.removeAll()
        }
    }

    /// Ends a packet, and hands back the work that waited for its end, or `nil` if nothing did.
    @inline(always)
    mutating func finishPacket() -> (events: [MigrationEvent], timerResetPending: Bool)? {
        isHandlingPacket = false
        guard !pendingMigrationEvents.isEmpty || migrationTimerResetPending else { return nil }
        let events = pendingMigrationEvents
        if !events.isEmpty {
            pendingMigrationEvents.removeAll()
        }
        return (events, migrationTimerResetPending)
    }

    /// Takes the request to reset the migration timer, with the time it was made at, if there is one.
    @inline(always)
    mutating func takeTimerReset() -> NetworkClock.Instant? {
        guard migrationTimerResetPending else { return nil }
        migrationTimerResetPending = false
        defer { migrationTimerResetNow = .zero }
        return migrationTimerResetNow
    }
}

// Every path's state, taken before a change so that the strategy can be told what changed.
@available(Network 0.1.0, *)
struct MigrationPathStates {
    let currentPathID: MultiplexingPathIdentifier?
    let paths: [MigrationContext.PathSnapshot]
}

@available(Network 0.1.0, *)
extension QUICPath {
    // A path to the server's preferred address that runs over the same interface as the system's primary path is
    // primary too, since it is the same route to a different address.
    func migrationSnapshot(primaryInterfaceIndex: Int? = nil) -> MigrationContext.PathSnapshot {
        let inheritsPrimary =
            isPreferredAddress && primaryInterfaceIndex != nil && primaryInterfaceIndex != 0
            && interface?.index == primaryInterfaceIndex
        return MigrationContext.PathSnapshot(
            identifier: pathIdentifier,
            state: state,
            isPrimary: pathIsPrimary || inheritsPrimary,
            priority: priority,
            isLossy: isLossy,
            isFallback: isFallback,
            isPreferredAddress: isPreferredAddress
        )
    }

    var migrationSnapshot: MigrationContext.PathSnapshot {
        migrationSnapshot()
    }
}

/// The migration attempts a connection reports in its data transfer snapshot, and the migrations it put off.
///
/// An attempt that failed with the same result towards the same kind of interface as the one before it is folded
/// into that one's slot, so that one interface coming and going cannot push every other attempt out.
@available(Network 0.1.0, *)
struct MigrationTelemetry {
    typealias Event = DataTransferSnapshot.QUICStatistics.MigrationEvent

    static let maximumRepeatCount: UInt8 = 7

    /// What an attempt records about a path at the time of the attempt.
    struct PathDetails {
        let rtt: NetworkDuration
        let interfaceType: InterfaceType
        let linkQuality: Event.LinkQuality
        let priority: Int
        let isLossy: Bool
        let isFallback: Bool

        init(_ path: borrowing QUICPath) {
            rtt = path.rtt.latestRTT
            interfaceType = path.interface?.interfaceType ?? .other
            switch path.interface?.details.linkQuality ?? .unknown {
            case .unknown: linkQuality = .unknown
            case .minimal: linkQuality = .minimal
            case .moderate: linkQuality = .moderate
            case .good: linkQuality = .good
            }
            priority = path.priority
            isLossy = path.isLossy
            isFallback = path.isFallback
        }
    }

    // Each attempt goes in the slot of its index modulo the number of slots.
    private(set) var events = [Event](
        repeating: Event(),
        count: DataTransferSnapshot.QUICStatistics.maxMigrationEvents
    )
    // How many slots have been taken, which is also the index of the next attempt
    private(set) var eventCounter: UInt32 = 0
    var delayedByRTTCount: UInt32 = 0
    var delayedByLQMCount: UInt32 = 0
    // Every failed attempt, including the ones folded into the slot of the one before
    private(set) var failedCount: UInt32 = 0

    // When the connection set out to move to each path it has not moved to yet
    private var intents: [(pathID: MultiplexingPathIdentifier, time: NetworkClock.Instant)] = []
    // Paths whose failed validation is already recorded
    var unreachablePathIDs: [MultiplexingPathIdentifier] = []

    mutating func markIntent(_ pathID: MultiplexingPathIdentifier, at time: NetworkClock.Instant) {
        guard !intents.contains(where: { $0.pathID == pathID }) else { return }
        intents.append((pathID, time))
    }

    func intent(for pathID: MultiplexingPathIdentifier) -> NetworkClock.Instant? {
        intents.first(where: { $0.pathID == pathID })?.time
    }

    mutating func takeIntent(for pathID: MultiplexingPathIdentifier) -> NetworkClock.Instant? {
        guard let index = intents.firstIndex(where: { $0.pathID == pathID }) else { return nil }
        return intents.remove(at: index).time
    }

    // The path is gone, so nothing is kept about it
    mutating func forget(_ pathID: MultiplexingPathIdentifier) {
        intents.removeAll { $0.pathID == pathID }
        unreachablePathIDs.removeAll { $0 == pathID }
    }

    func event(withIndex index: UInt32) -> Event? {
        let event = events[Int(index % UInt32(events.count))]
        guard event.isValid, event.eventIndex == index else { return nil }
        return event
    }

    var lastEvent: Event? {
        eventCounter == 0 ? nil : event(withIndex: eventCounter - 1)
    }

    // A failed attempt reads when the connection set out without taking it, so that moving there later reports
    // all the time spent trying.
    mutating func record(
        result: Event.Result,
        source: PathDetails?,
        destination: PathDetails?,
        destinationPathID: MultiplexingPathIdentifier?,
        connectionLifetime: NetworkDuration,
        now: NetworkClock.Instant
    ) {
        let failed = result != .success
        let destinationType = destination?.interfaceType ?? .other
        if failed {
            failedCount += 1
        }

        var slot = Int(eventCounter % UInt32(events.count))
        var coalesced = false
        if failed, eventCounter > 0, let previous = event(withIndex: eventCounter - 1), previous.result == result,
            previous.destinationInterfaceType == destinationType
        {
            slot = Int((eventCounter - 1) % UInt32(events.count))
            coalesced = true
        }
        var event = coalesced ? events[slot] : Event()
        if coalesced {
            if event.repeatCount < Self.maximumRepeatCount {
                event.repeatCount += 1
            }
        } else {
            event.eventIndex = eventCounter
        }

        event.result = result
        event.connectionLifetime = connectionLifetime
        var intent: NetworkClock.Instant?
        if let destinationPathID {
            intent = failed ? self.intent(for: destinationPathID) : takeIntent(for: destinationPathID)
        }
        event.migrationTime = intent.map { $0.duration(to: now) } ?? .zero

        event.fromFallback = false
        event.fromPriority = false
        event.fromLoss = false
        if let source {
            event.sourceRTT = source.rtt
            event.sourceInterfaceType = source.interfaceType
            event.sourceLinkQuality = source.linkQuality
            if let destination, destination.priority > source.priority {
                event.fromPriority = true
            } else if source.isLossy {
                event.fromLoss = true
            }
        } else {
            event.sourceRTT = .zero
            event.sourceInterfaceType = .other
            event.sourceLinkQuality = .unknown
        }
        event.destinationInterfaceType = destinationType
        if let destination {
            event.destinationRTT = destination.rtt
            event.destinationLinkQuality = destination.linkQuality
            if destination.isFallback {
                event.fromFallback = true
            }
        } else {
            event.destinationRTT = .zero
            event.destinationLinkQuality = .unknown
        }
        // A change of primary interface is what is left when no other reason shows
        event.fromPrimary = !event.fromFallback && !event.fromPriority && !event.fromLoss
        event.isValid = true
        events[slot] = event
        if !coalesced {
            eventCounter += 1
        }
    }
}

@available(Network 0.1.0, *)
extension QUICConnection {
    // A strategy that keeps asking for changes after this many events is not settling.
    static let maximumMigrationEvents = 32

    public func handlePathChanged(
        path pathID: MultiplexingPathIdentifier,
        event: MultiplexingPathEvent,
        pathProperties: MultiplexingPathProperties,
        in eventContext: inout NetworkContext.EventContext
    ) {
        // The path is kept up to date whether or not active migration is enabled; the strategy does not bring
        // up or move to it unless it may.
        let pathIsGone = if case .unavailable = event { true } else { false }

        log.debug("Path \(pathID.description) changed to \(event), primary: \(pathProperties.isPrimary)")

        guard hasPath(pathID) else {
            // `hasPath` is also false while a path is borrowed, so the path may be busy rather than missing.
            log.error("Path \(pathID.description) not found or busy, ignoring")
            return
        }

        // A new path starts out with what the current path has learned about the peer. The current path is
        // looked at first, since the new path is borrowed for the update.
        let inheritedRemoteMaxAckDelay = withCurrentPath { (path: inout QUICPath) in path.rtt.remoteMaxAckDelay }
        let before = migrationPathStates
        let pacingEnabled = self.pacingEnabled
        let result: (isValidated: Bool, previousState: QUICPathState)? = withPath(pathID) { (path: inout QUICPath) in
            let previousState = path.state
            switch event {
            case .available:
                if path.state.isInvalid {
                    // Set before `set()`, which creates the pacer based on `pacePackets`.
                    path.pacePackets = pacingEnabled
                    path.set(
                        interface: pathProperties.interface,
                        priority: pathProperties.priority,
                        isInitial: false,
                        inheriting: QUICPath.Inheritance(
                            remoteMaxAckDelay: inheritedRemoteMaxAckDelay,
                            sharedInterfaceMSS: nil
                        )
                    )
                    path.isPreferredAddress = pathProperties.isPreferredAddress
                    setupL4S(on: &path)
                    path.state = .routeAvailable
                } else if path.state == .routeUnavailable {
                    // The route came back
                    path.state = .routeAvailable
                }
            case .established:
                if !path.isRouteEstablished {
                    path.state = .routeEstablished
                }
            case .unavailable:
                path.state = .routeUnavailable
            }
            return (path.isValidated, previousState)
        }
        guard let (isValidated, previousState) = result else {
            log.fault("Path \(pathID.description) is busy or gone, dropping path event \(event)")
            return
        }
        logExistingPaths()

        // A path the client was validating or using that goes away is a migration that will not happen
        if pathIsGone, previousState.isPastCIDAssignment, pathID != currentPathID {
            recordMigrationAttempt(to: pathID, result: .pathLost)
        }

        // Notify the stack about a path change event
        if case .available(let local, let remote, _, _) = event,
            let local, let remote,
            case .address(let localAddress) = local.type,
            case .address(let remoteAddress) = remote.type
        {
            let pathInfo = QUICPathInfo(
                isValidated: isValidated,
                remote: remoteAddress,
                local: localAddress
            )
            deliverNetworkProtocolEvent(
                flow: .allFlows,
                event: .init(quicEvent: .pathChanged(pathInfo)),
                in: &eventContext
            )
        }

        var events = migrationEvents(since: before)
        if !events.contains(.pathChanged(pathID)) {
            events.append(.pathChanged(pathID))
        }
        runMigrationStrategy(events: events, in: &eventContext)

        if case .available = event {
            applyStoredFallbackAdvice(toPath: pathID, in: &eventContext)
        }
    }

    func logExistingPaths() {
        log.debug("Existing paths:")
        applyToAllPaths { (path: borrowing QUICPath) in
            log.debug(
                "Path \(path.pathIdentifier) \(path.state) over \(path.interface?.description ?? "nil")"
            )
        }
    }

    // The interface of a usable path the system says is primary, which a path to the server's preferred address over
    // the same interface is primary along with.
    private var primaryInterfaceIndex: Int? {
        var index: Int?
        applyToAllPaths { (path: borrowing QUICPath) in
            if index == nil, path.pathIsPrimary, !path.state.isUnusable, let interface = path.interface {
                index = interface.index
            }
        }
        return index
    }

    func migrationContext(currentPathID: MultiplexingPathIdentifier) -> MigrationContext? {
        let primaryInterfaceIndex = self.primaryInterfaceIndex
        var currentSnapshot: MigrationContext.PathSnapshot?
        var otherPaths: [MigrationContext.PathSnapshot] = []
        otherPaths.reserveCapacity(pathCount)
        applyToAllPaths { (path: borrowing QUICPath) in
            let snapshot = path.migrationSnapshot(primaryInterfaceIndex: primaryInterfaceIndex)
            if path.pathIdentifier == currentPathID {
                currentSnapshot = snapshot
            } else {
                otherPaths.append(snapshot)
            }
        }
        guard let currentSnapshot else { return nil }
        otherPaths.sort { $0.identifier < $1.identifier }
        return MigrationContext(
            currentPath: currentSnapshot,
            otherPaths: otherPaths,
            connectionIsIdle: isIdleForMigration,
            peerPathID: migration.peerPathID,
            hasMovedToPreferredAddress: migration.hasMovedToPreferredAddress
        )
    }

    // What the paths look like now, so that `migrationEvents(since:)` can tell what changed.
    var migrationPathStates: MigrationPathStates {
        let primaryInterfaceIndex = self.primaryInterfaceIndex
        var paths: [MigrationContext.PathSnapshot] = []
        paths.reserveCapacity(pathCount)
        applyToAllPaths { (path: borrowing QUICPath) in
            paths.append(path.migrationSnapshot(primaryInterfaceIndex: primaryInterfaceIndex))
        }
        return MigrationPathStates(currentPathID: currentPathID, paths: paths)
    }

    // The changes made to the connection's paths since `before` was taken.
    func migrationEvents(since before: MigrationPathStates) -> [MigrationEvent] {
        let after = migrationPathStates
        var events: [MigrationEvent] = []
        for oldPath in before.paths {
            guard let newPath = after.paths.first(where: { $0.identifier == oldPath.identifier }) else {
                continue
            }
            let wasCurrent = oldPath.identifier == before.currentPathID
            let isCurrent = newPath.identifier == after.currentPathID
            if newPath != oldPath || wasCurrent != isCurrent {
                events.append(.pathChanged(oldPath.identifier))
            }
        }
        return events
    }

    // Reports every path as changed, for when the strategy could not run while they did.
    func runMigrationStrategyForAllPaths(in eventContext: inout NetworkContext.EventContext) {
        var pathIDs: [MultiplexingPathIdentifier] = []
        allPathIdentifiers { pathIDs.append($0) }
        runMigrationStrategy(events: pathIDs.sorted().map { .pathChanged($0) }, in: &eventContext)
    }

    // Gives `events` to the migration strategy and applies what it decides. The changes each
    // decision makes are fed back as further events until the strategy has nothing left to do.
    func runMigrationStrategy(events: [MigrationEvent], in eventContext: inout NetworkContext.EventContext) {
        // Neither side may migrate during the handshake. Confirming it reports every path as
        // changed, which lets the strategy catch up on everything dropped here.
        guard isHandshakeConfirmed else {
            return
        }
        guard !isHandlingPacket else {
            for event in events where !pendingMigrationEvents.contains(event) {
                pendingMigrationEvents.append(event)
            }
            return
        }
        // A connection that does not track paths has nothing to decide, and never loses its path to the strategy
        guard !migration.ignoresEvents else {
            return
        }
        recordUnreachablePaths()
        // A client that may not migrate on its own still moves to the server's preferred address
        let preferredAddressOnly = migration.activeMigrationDisabled && !isServer
        applyMigrationStrategy(events: events, preferredAddressOnly: preferredAddressOnly, in: &eventContext)
        if currentPathID != nil, !state.isTerminal {
            tearDownUnusablePaths(in: &eventContext)
        }
        evaluatePathRecovery(in: &eventContext)
    }

    // Called once a packet's frames have been handled.
    func finishHandlingPacket(in eventContext: inout NetworkContext.EventContext) {
        refreshPendingLossiness()
        // Nearly every packet has nothing waiting, which this finds in one look at the state
        guard let work = migrationWork.finishPacket() else { return }
        if !work.events.isEmpty {
            runMigrationStrategy(events: work.events, in: &eventContext)
        }
        // Running the strategy can ask for a reset too
        resetMigrationTimerIfPending(in: &eventContext)
    }

    private func sendPendingChallenges(
        now: NetworkClock.Instant,
        in eventContext: inout NetworkContext.EventContext
    ) {
        allPathIdentifiers { pathID in
            let hasPendingItems =
                withPath(pathID) { (path: inout QUICPath) -> Bool in
                    path.hasPendingItems(now: now)
                } ?? false
            if hasPendingItems {
                sendFrames(on: pathID, in: &eventContext)
            }
        }
    }

    // Sends the challenges that are due and arms the timer for the next one. It lives on the connection: sending
    // can run the migration strategy, which changes `migration`.
    func resetMigrationTimer(
        now: NetworkClock.Instant,
        in eventContext: inout NetworkContext.EventContext
    ) {
        guard let timerID = migration.timerID else {
            log.fault("Attempt to arm the migration timer when timer ID is unset")
            return
        }

        sendPendingChallenges(now: now, in: &eventContext)

        var firstChallengeTime: NetworkClock.Instant?
        applyToAllPaths { (path: borrowing QUICPath) in
            if let nextChallengeTime = path.nextChallengeTime {
                guard now < nextChallengeTime else {
                    return
                }
                if let time = firstChallengeTime {
                    if nextChallengeTime < time {
                        firstChallengeTime = nextChallengeTime
                    }
                } else {
                    firstChallengeTime = nextChallengeTime
                }
            }
        }

        guard let firstChallengeTime else {
            // Disable the migration timer in place rather than remove() it: the entry
            // is inserted once at connection setup and reused, so a later resetTimer()
            // re-arms it via reschedule(fromNow: duration) below. remove() would orphan
            // the id, and that later reschedule would silently no-op (find() returns nil).
            timer.reschedule(
                identifier: timerID,
                fromNow: .zero,
                timerNow: now,
                in: &eventContext
            )
            return
        }

        let duration = now.duration(to: firstChallengeTime)
        guard duration >= .zero else {
            log.fault("Unexpectedly negative duration (\(duration)) for migration timer")
            return
        }
        timer.reschedule(
            identifier: timerID,
            fromNow: duration,
            timerNow: now,
            in: &eventContext
        )
    }

    // These live on the connection rather than on `Migration`: they run the strategy, which changes
    // `migration`, so they must not be called while `migration` is borrowed to call a method on it.
    func migrationTimerFired(at firedAt: NetworkClock.Instant, in eventContext: inout NetworkContext.EventContext) {
        log.debug("Migration timer fired")

        // The timer must be re-armed even when no challenge is due: `Timer` fires up to
        // `Timer.timerThreshold` early and has already disabled the entry, so an early wakeup would
        // otherwise stall probing. `resetTimer` sends whatever is due before arming.
        resetMigrationTimerAndReportPaths(now: firedAt, in: &eventContext)
    }

    /// Resets the timer, and runs the migration strategy for what the reset found out.
    func resetMigrationTimerAndReportPaths(
        now: NetworkClock.Instant,
        in eventContext: inout NetworkContext.EventContext
    ) {
        let before = migrationPathStates
        resetMigrationTimer(now: now, in: &eventContext)

        // Sending a challenge can find a path has run out of probes and mark it unreachable.
        // That happens while frames are being built, where the strategy cannot run, so report it
        // from here. The send that did it may also have been an ordinary one before this timer
        // fired, so report every unusable path, not only the ones that changed just now: if it is
        // the current path, the strategy has to move off it.
        var events = migrationEvents(since: before)
        applyToAllPaths { (path: borrowing QUICPath) in
            if path.state.isUnusable, !events.contains(.pathChanged(path.pathIdentifier)) {
                events.append(.pathChanged(path.pathIdentifier))
            }
        }
        runMigrationStrategy(events: events, in: &eventContext)
    }

    // A path that sent a challenge, or got the answer to one, changed when the migration timer is due.
    // The timer looks at every path, which a path cannot do from inside its own update, so the path asks
    // for the reset and it runs here, once the paths are all back in the entries.
    func resetMigrationTimerIfPending(in eventContext: inout NetworkContext.EventContext) {
        guard var resetNow = migrationWork.takeTimerReset() else { return }
        guard migration.timerID != nil else { return }
        // Resetting the timer sends the challenges that are due, which can find that a path has run out of
        // probes, so the strategy is run for that, as it is when the timer fires. It can ask for another reset.
        var remainingResets = Self.maximumMigrationEvents
        while true {
            resetMigrationTimerAndReportPaths(now: resetNow == .zero ? now : resetNow, in: &eventContext)
            remainingResets -= 1
            guard remainingResets > 0, let again = migrationWork.takeTimerReset() else { return }
            resetNow = again
        }
    }

    private func applyMigrationStrategy(
        events: [MigrationEvent],
        preferredAddressOnly: Bool,
        in eventContext: inout NetworkContext.EventContext
    ) {
        let strategy = migration.strategy
        var events = events
        var remainingEvents = Self.maximumMigrationEvents
        while !events.isEmpty {
            guard !state.isTerminal, let currentPathID else {
                return
            }
            guard remainingEvents > 0 else {
                log.fault("Migration strategy did not settle, dropping \(events.count) events")
                return
            }
            remainingEvents -= 1
            let event = events.removeFirst()
            guard let context = migrationContext(currentPathID: currentPathID) else {
                return
            }
            let decisions =
                preferredAddressOnly
                ? PreferredAddressStep.pathEvent(event, context: context)
                : strategy.pathEvent(event, now: now, context: context)
            for decision in decisions {
                let before = migrationPathStates
                apply(decision, in: &eventContext)
                events += migrationEvents(since: before)
            }
        }
    }

    // A client keeps the paths that come from the system and only tears down injected ones. A
    // server's paths follow the peer, so it has no use for unusable ones.
    private func tearDownUnusablePaths(in eventContext: inout NetworkContext.EventContext) {
        var unusablePathIDs: [MultiplexingPathIdentifier] = []
        let currentPathID = self.currentPathID
        let isServer = self.isServer
        applyToAllPaths { (path: borrowing QUICPath) in
            if path.state.isUnusable, path.pathIdentifier != currentPathID, isServer || path.pathIsInjected {
                unusablePathIDs.append(path.pathIdentifier)
            }
        }
        for pathID in unusablePathIDs {
            tearDownPath(pathID, in: &eventContext)
        }
    }

    private func apply(_ decision: MigrationDecision, in eventContext: inout NetworkContext.EventContext) {
        switch decision {
        case .bringUp(let pathID):
            guard withPath(pathID, { (path: inout QUICPath) in path.state == .routeAvailable }) == true else { return }
            log.debug("Bringing up path \(pathID.description)")
            migration.telemetry.markIntent(pathID, at: now)
            invokeEstablish(path: pathID, in: &eventContext)
        case .assignCID(let pathID):
            let currentPathDCID = reusableCurrentPathDCID
            let assigned = withPath(pathID) { (path: inout QUICPath) -> Bool? in
                guard path.state == .routeEstablished else { return nil }
                return assignNewDCID(to: &path, reusing: currentPathDCID, in: &eventContext)
            }
            if assigned == false {
                validationCouldNotStart(on: pathID, result: .noConnectionID, in: &eventContext)
            }
        // If it succeeds, the migration will get an event.
        case .probe(let pathID):
            let isReady = withPath(pathID) { (path: inout QUICPath) -> Bool in
                guard path.state == .cidAssigned else { return false }
                path.beginValidation(in: &eventContext)
                return true
            }
            guard isReady == true else { return }
            log.debug("Probing path \(pathID.description)")
            suspendPathRecoveryTimerForProbe(in: &eventContext)
            sendFrames(on: pathID, in: &eventContext)
            resetMigrationTimer(now: now, in: &eventContext)
        case .migrateTo(let pathID):
            let isEligible = withPath(pathID) { (path: inout QUICPath) -> Bool in
                path.isValidated || (isServer && path.isProbing)
            }
            guard isEligible == true, pathID != currentPathID else { return }
            if withPath(pathID, { (path: inout QUICPath) in path.isFallback }) == true, !fallbackIsBetter(pathID) {
                // Stay put; the round trip times are looked at again as acknowledgements come in
                log.debug("Fallback path \(pathID.description) is not better than the current path yet")
                migration.needsFallbackEvaluation = true
                return
            }
            migration.telemetry.markIntent(pathID, at: now)
            migrate(to: pathID, in: &eventContext)
            sendFrames(on: pathID, in: &eventContext)
        case .tearDown(let pathID):
            guard pathID != currentPathID else { return }
            tearDownPath(pathID, in: &eventContext)
        }
    }

    // A path gave up `dcid`. A path over a companion link can be sending with the CID another path was given, so
    // the CID is only retired once the last path sending with it gives it up, whichever path that is.
    func releaseOutboundCID(_ dcid: QUICConnectionID) {
        if let index = sharedDCIDHolders.firstIndex(of: dcid) {
            sharedDCIDHolders.remove(at: index)
            return
        }
        retireOutboundCID(dcid)
    }

    // Retires one of the peer's CIDs that a path has given up, unless the peer has retired it
    // already. A path can give up its CID while a packet is being built, when the pending items
    // are in use, so the RETIRE_CONNECTION_ID frame is queued here and added on the next send.
    func retireOutboundCID(_ dcid: QUICConnectionID) {
        guard let retiredCID = remoteCIDs.retire(connectionID: dcid) else {
            return
        }
        queuedRetireConnectionIDSequences.append(retiredCID.sequenceNumber)
    }

    func addQueuedRetireConnectionIDs(to applicationPendingItems: inout PendingItems) {
        guard !queuedRetireConnectionIDSequences.isEmpty else {
            return
        }
        for sequence in queuedRetireConnectionIDSequences {
            applicationPendingItems.addRetireConnectionID(FrameRetireConnectionID(sequence: sequence))
        }
        queuedRetireConnectionIDSequences.removeAll()
    }

    // Destroys a path and removes it from the connection; its CID goes with its state. A path
    // whose datagrams are being handled waits until they have been; then `finishReceiving` asks the
    // strategy again whether it should go.
    func tearDownPath(
        _ pathID: MultiplexingPathIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        guard pathID != currentPathID else {
            log.fault("Refusing to tear down the current path \(pathID)")
            return
        }
        guard pathID != receivingPathID else {
            log.debug("Deferring teardown of path \(pathID) until its datagrams are handled")
            if !deferredTeardownPathIDs.contains(pathID) {
                deferredTeardownPathIDs.append(pathID)
            }
            return
        }
        // A path that was being validated or used going away is a migration that will not happen. A client that
        // tears down a path that ran out of probes has recorded that already; a server records the path going
        // away as well.
        let isServer = self.isServer
        if withPath(
            pathID,
            { (path: inout QUICPath) in
                path.state.isPastCIDAssignment && (isServer || path.state != .unreachable)
            }
        ) == true {
            recordMigrationAttempt(to: pathID, result: .pathLost)
        }
        guard var path = removePath(pathID) else {
            return
        }
        migration.telemetry.forget(pathID)
        recovery.detachPackets(from: pathID)
        log.notice("Tearing down path \(pathID) (\(path.state))")
        path.state = .routeUnavailable
        path.destroy(in: &eventContext)
        sendFrames(in: &eventContext)
    }

    // Called once the datagrams received on `receivingPathID` have been handled.
    func finishReceiving(in eventContext: inout NetworkContext.EventContext) {
        receivingPathID = nil
        let pathIDs = deferredTeardownPathIDs
        deferredTeardownPathIDs.removeAll()
        guard !pathIDs.isEmpty, !state.isTerminal, let currentPathID else {
            return
        }
        var events: [MigrationEvent] = [.pathChanged(currentPathID)]
        for pathID in pathIDs where pathID != currentPathID && hasPath(pathID) {
            events.append(.pathChanged(pathID))
        }
        runMigrationStrategy(events: events, in: &eventContext)
    }
}
// MARK: - Loss, fallback and having no path

@available(Network 0.1.0, *)
extension QUICConnection {
    // Whether nothing is in flight, as the current path last reported to the stack. A path that no data needs yet can
    // wait to be validated until there is some.
    var isIdleForMigration: Bool {
        withCurrentPath { (path: inout QUICPath) in path.reportedIdleEvent } ?? false
    }

    // Holds events for the strategy until the packet being handled is, or the work that borrowed a path is done.
    private func queueMigrationEvents(_ events: [MigrationEvent]) {
        for event in events where !migrationWork.pendingMigrationEvents.contains(event) {
            migrationWork.pendingMigrationEvents.append(event)
        }
    }

    func runQueuedMigrationEvents(in eventContext: inout NetworkContext.EventContext) {
        refreshPendingLossiness()
        guard !migrationWork.isHandlingPacket, !migrationWork.pendingMigrationEvents.isEmpty else { return }
        let events = migrationWork.pendingMigrationEvents
        migrationWork.pendingMigrationEvents.removeAll()
        runMigrationStrategy(events: events, in: &eventContext)
    }

    // MARK: Loss

    // Whether `path` is losing packets: too many probe timeouts in a row, or, for the current path, too many
    // keep-alives that the peer has not answered.
    //
    // Probe timeouts do not count on AWDL, where Wi-Fi scans hold up delivery for a while without the path being lost;
    // unanswered keep-alives say whether it still works.
    private func isLosingPackets(_ path: borrowing QUICPath) -> Bool {
        let countsProbeTimeouts = path.interface?.interfaceSubtype != .wifiAWDL
        if countsProbeTimeouts && path.recoveryState.PTOCount >= migration.ptoThreshold {
            return true
        }
        return path.pathIdentifier == currentPathID && unackedKeepaliveCount >= migration.keepaliveThreshold
    }

    // Recomputes whether `path` is lossy. Only a client that follows priorities treats loss as a reason to move.
    // Returns whether it changed.
    private func refreshLossiness(of path: inout QUICPath) -> Bool {
        let lossy =
            migration.movesOffLossyPaths && !isServer && !migration.activeMigrationDisabled && isLosingPackets(path)
        guard path.isLossy != lossy else {
            return false
        }
        log.info("Path \(path.pathIdentifier) is \(lossy ? "now" : "no longer") lossy")
        path.isLossy = lossy
        return true
    }

    private func lossinessEvents(for pathID: MultiplexingPathIdentifier) -> [MigrationEvent] {
        var events: [MigrationEvent] = [.pathChanged(pathID)]
        if let currentPathID, currentPathID != pathID {
            events.append(.pathChanged(currentPathID))
        }
        return events
    }

    // The strategy runs once the path is back, since it was borrowed for the timeout.
    func noteProbeTimeoutCountChanged(on path: inout QUICPath) {
        guard refreshLossiness(of: &path) else { return }
        queueMigrationEvents(lossinessEvents(for: path.pathIdentifier))
    }

    func noteProbeTimeoutCountReset(on path: inout QUICPath) {
        noteProbeTimeoutCountChanged(on: &path)
    }

    private func refreshCurrentPathLossiness() {
        guard let currentPathID else { return }
        let changed = withCurrentPath { (path: inout QUICPath) in refreshLossiness(of: &path) }
        if changed == nil {
            // The path is being worked on; it is looked at again when the work is done
            migration.lossinessRefreshPending = true
        } else if changed == true {
            queueMigrationEvents(lossinessEvents(for: currentPathID))
        }
    }

    func refreshPendingLossiness() {
        guard migration.lossinessRefreshPending else { return }
        migration.lossinessRefreshPending = false
        refreshCurrentPathLossiness()
    }

    func keepaliveOutstandingChanged(in eventContext: inout NetworkContext.EventContext) {
        refreshCurrentPathLossiness()
        runQueuedMigrationEvents(in: &eventContext)
    }

    func keepaliveAcknowledged() {
        refreshCurrentPathLossiness()
    }

    // MARK: Fallback

    // A path through the advised interface becomes a candidate to move to now if the current path is poor (slow, or
    // with worse link quality) or the advice is preferred. Otherwise the move waits until the round trip time says
    // the current path is slow.
    public func handleFallbackChanged(_ advice: FallbackAdvice, in eventContext: inout NetworkContext.EventContext) {
        guard !isServer, migration.followsFallbackAdvice, !migration.ignoresEvents, !state.isTerminal,
            currentPathID != nil
        else {
            return
        }
        // A server that does not let the client migrate has to have moved it to its preferred address first
        guard !migration.activeMigrationDisabled || migration.preferredAddressesInstalled else {
            log.info("Ignoring fallback advice, active migration is disabled")
            return
        }
        log.info(
            "Fallback advice changed: \(advice.interface?.description ?? "none"), should \(advice.shouldFallback), weak \(advice.isWeak), preferred \(advice.isPreferred)"
        )
        migration.fallbackAdvice = advice
        applyFallbackAdvice(advice, in: &eventContext)
    }

    private func applyFallbackAdvice(_ advice: FallbackAdvice, in eventContext: inout NetworkContext.EventContext) {
        let before = migrationPathStates
        guard advice.interface != nil, advice.shouldFallback else {
            clearFallback()
            runMigrationStrategyForAllPaths(in: &eventContext)
            return
        }
        if advice.isWeak {
            // Weak advice only asks whether the current path is working, which an ack-eliciting packet finds out.
            clearFallback()
            if let currentPathID, !applicationPendingItems.hasAckElicitingPendingItems {
                withPendingItems(for: .applicationData) {
                    $0.ping = true
                }
                sendFrames(on: currentPathID, in: &eventContext)
            }
            runMigrationStrategyForAllPaths(in: &eventContext)
            return
        }
        clearFallback()
        guard let targetID = fallbackPath(for: advice) else {
            // Applied when the path arrives
            runMigrationStrategyForAllPaths(in: &eventContext)
            return
        }
        if shouldEnterFallbackNow(targetID, advice: advice) {
            enterFallback(targetID)
        } else {
            _ = withPath(targetID) { (path: inout QUICPath) in
                path.isFallback = false
                path.pendingFallback = true
            }
            migration.needsFallbackEvaluation = true
            // Put off, not given up on: the path is still a candidate, so it is counted rather than recorded as an
            // attempt that failed. Only a current path that is neither slow nor of minimal link quality waits.
            migration.telemetry.delayedByRTTCount += 1
            migration.telemetry.delayedByLQMCount += 1
        }
        var events = migrationEvents(since: before)
        events.append(.pathChanged(targetID))
        runMigrationStrategy(events: events, in: &eventContext)
    }

    private func clearFallback() {
        migration.needsFallbackEvaluation = false
        forEachPathIdentifier { pathID in
            _ = withPath(pathID) { (path: inout QUICPath) in
                path.isFallback = false
                path.pendingFallback = false
            }
            return true
        }
    }

    private func enterFallback(_ pathID: MultiplexingPathIdentifier) {
        log.info("Falling back to path \(pathID)")
        _ = withPath(pathID) { (path: inout QUICPath) in
            path.pendingFallback = false
            path.isFallback = true
        }
        migration.needsFallbackEvaluation = true
        migration.telemetry.markIntent(pathID, at: now)
    }

    private func fallbackPath(for advice: FallbackAdvice) -> MultiplexingPathIdentifier? {
        guard let interface = advice.interface else { return nil }
        var found: MultiplexingPathIdentifier?
        let currentPathID = self.currentPathID
        forEachPathIdentifier { pathID in
            guard found == nil, pathID != currentPathID else { return true }
            let matches = withPath(pathID) { (path: inout QUICPath) in
                !path.state.isUnusable && path.interface?.index == interface.index
            }
            if matches == true {
                found = pathID
            }
            return true
        }
        return found
    }

    private func shouldEnterFallbackNow(_ targetID: MultiplexingPathIdentifier, advice: FallbackAdvice) -> Bool {
        if advice.isPreferred {
            return true
        }
        guard
            let (smoothedRTT, interface) = withCurrentPath({ (path: inout QUICPath) in
                (path.rtt.smoothedRTT, path.interface)
            })
        else {
            return true
        }
        if smoothedRTT >= migration.fallbackThreshold {
            return true
        }
        // Left out of the decision, link quality never holds a fallback back
        if migration.ignoreLinkQuality {
            return true
        }
        if interface?.details.linkQuality == .minimal {
            let targetInterface = withPath(targetID) { (path: inout QUICPath) in path.interface }
            if targetInterface??.details.linkQuality != .minimal {
                return true
            }
        }
        return false
    }

    private func applyStoredFallbackAdvice(
        toPath pathID: MultiplexingPathIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        guard let advice = migration.fallbackAdvice, advice.shouldFallback, !advice.isWeak,
            let interface = advice.interface
        else {
            return
        }
        let isAdvisedPath = withPath(pathID) { (path: inout QUICPath) in
            (path.state == .routeAvailable || path.state == .routeEstablished)
                && path.interface?.index == interface.index
        }
        guard isAdvisedPath == true else { return }
        applyFallbackAdvice(advice, in: &eventContext)
    }

    func fallbackIsBetter(_ pathID: MultiplexingPathIdentifier) -> Bool {
        if migration.fallbackAdvice?.isPreferred == true {
            return true
        }
        guard
            let (ptoCount, smoothedRTT) = withCurrentPath({ (path: inout QUICPath) in
                (path.recoveryState.PTOCount, path.rtt.smoothedRTT)
            })
        else {
            return true
        }
        if ptoCount > migration.ptoThreshold {
            return true
        }
        let candidateRTT = withPath(pathID) { (path: inout QUICPath) in path.rtt.smoothedRTT }
        return candidateRTT.map { $0 < smoothedRTT } ?? false
    }

    // The current path's round trip time changed, so a fallback that was waiting for it can go ahead.
    func checkFallbackRTT() {
        guard migration.needsFallbackEvaluation, let advice = migration.fallbackAdvice, let currentPathID else {
            return
        }
        var candidates: [MultiplexingPathIdentifier] = []
        forEachPathIdentifier { pathID in
            guard pathID != currentPathID else { return true }
            let isCandidate = withPath(pathID) { (path: inout QUICPath) in path.pendingFallback || path.isFallback }
            if isCandidate == true {
                candidates.append(pathID)
            }
            return true
        }
        guard !candidates.isEmpty else {
            migration.needsFallbackEvaluation = false
            return
        }
        var events: [MigrationEvent] = []
        for pathID in candidates {
            let isPending = withPath(pathID) { (path: inout QUICPath) in path.pendingFallback } == true
            if isPending, shouldEnterFallbackNow(pathID, advice: advice) {
                enterFallback(pathID)
            }
            events.append(.pathChanged(pathID))
        }
        queueMigrationEvents(events)
    }

    // MARK: Having no path

    // Whether the client chose how long the connection may run without a path, rather than leaving it to the system
    // or turning it off.
    var hasExplicitPathRecoveryTimeout: Bool {
        if case .timeout = pathRecoveryTimeout { return true }
        return false
    }

    var isPathRecoveryTimerArmed: Bool {
        migration.pathRecoveryDeadline != nil
    }

    // How long the path recovery timer runs.
    var pathRecoveryDuration: NetworkDuration {
        if case .timeout(let duration) = pathRecoveryTimeout {
            return duration
        }
        return QUICPreferences.shared.pathRecoveryTimeout
    }

    // A connection over a companion link is expected to lose its path and get it back, so it waits for it however
    // short a timeout it asked for. Otherwise one that turned the timer off waits, one that set a timeout does not,
    // and one that left it to the system waits if either side advertised no idle timeout, which is taken as being
    // willing to wait for a path for as long as it takes.
    private var pathRecoveryTimerApplies: Bool {
        if isOverCompanion {
            log.debug("Not arming the path recovery timer over a companion path, expecting its connectivity to resume")
            return false
        }
        switch pathRecoveryTimeout {
        case .disabled:
            return false
        case .timeout:
            return true
        case .systemDefault:
            let localIdleTimeout = localTransportParameters.maxIdleTimeout
            let remoteIdleTimeout = remoteTransportParameters?.maxIdleTimeout ?? .zero
            return min(localIdleTimeout, remoteIdleTimeout) != .zero
        }
    }

    // Starts the time the connection may run without a path. A timer that is already counting is not pushed back,
    // so that one event after another cannot keep putting it off.
    func startPathRecoveryTimer(in eventContext: inout NetworkContext.EventContext) {
        guard pathRecoveryTimerApplies, migration.pathRecoveryDeadline == nil else { return }
        let timeout = pathRecoveryDuration
        migration.pathRecoveryDeadline = now.advanced(by: timeout)
        log.notice("Arming path recovery timer for \(timeout)")
        reschedulePathRecoveryTimer(in: &eventContext)
    }

    // Makes the timer due now, for a client that set a timeout and has nothing left to try. It closes the connection
    // from the timer, not from inside the evaluation of the paths.
    private func firePathRecoveryTimerNow(in eventContext: inout NetworkContext.EventContext) {
        guard pathRecoveryTimerApplies else { return }
        migration.pathRecoveryDeadline = now
        reschedulePathRecoveryTimer(in: &eventContext)
    }

    func stopPathRecoveryTimer(in eventContext: inout NetworkContext.EventContext) {
        guard migration.pathRecoveryDeadline != nil else { return }
        migration.pathRecoveryDeadline = nil
        log.notice("Cancelling path recovery timer")
        reschedulePathRecoveryTimer(in: &eventContext)
    }

    // Probing a path is an attempt to recover, not a recovery. A client that set a timeout bounds the whole search, so
    // its timer keeps counting; otherwise the timer stands down for the attempt.
    private func suspendPathRecoveryTimerForProbe(in eventContext: inout NetworkContext.EventContext) {
        guard !hasExplicitPathRecoveryTimeout, migration.pathRecoveryDeadline != nil else { return }
        log.notice("Suspending path recovery timer while probing")
        stopPathRecoveryTimer(in: &eventContext)
    }

    private func reschedulePathRecoveryTimer(in eventContext: inout NetworkContext.EventContext) {
        guard let timerID = migration.pathRecoveryTimerID else { return }
        let now = self.now
        guard let deadline = migration.pathRecoveryDeadline else {
            // Disabled in place, so that the entry can be armed again
            timer.reschedule(identifier: timerID, fromNow: .zero, timerNow: now, in: &eventContext)
            return
        }
        // A deadline that is already due still needs a time to fire at, since no time disables the timer
        let fromNow = max(now.duration(to: deadline), .microseconds(1))
        timer.reschedule(identifier: timerID, fromNow: fromNow, timerNow: now, in: &eventContext)
    }

    func pathRecoveryTimerFired(at firedAt: NetworkClock.Instant, in eventContext: inout NetworkContext.EventContext) {
        // `Timer` can fire an entry a little before its deadline
        guard let deadline = migration.pathRecoveryDeadline, deadline <= firedAt.advanced(by: Timer.timerThreshold),
            !state.isTerminal
        else {
            return
        }
        migration.pathRecoveryDeadline = nil
        log.error("No usable path within the path recovery timeout, closing connection")
        // A connection closed while it was still searching has to show it tried to move, unless losing its path
        // already said so.
        if !migration.notifiedLostPath {
            recordMigrationAttempt(to: nil, result: .pathValidationFailed)
        }
        errorToReport = .posix(ETIMEDOUT)
        close(with: .noError, "path recovery timeout", in: &eventContext)
    }

    // Arms and disarms the path recovery timer, and tells the stack when a client has lost its path or found one.
    //
    // A client that set a timeout of its own has the timer running whenever the path in use is unreliable, losing
    // packets or gone, through the whole search for another. One that did not starts it only once the search comes
    // up empty, and the first probe after that stands it down for the rest of the time without a path. A client that
    // has nothing left to try and a path that is still usable keeps the path rather than being closed off it.
    func evaluatePathRecovery(in eventContext: inout NetworkContext.EventContext) {
        // A path that is borrowed is in the middle of a send, so it is not being lost right now
        guard !isServer, state == .connected, let currentPathID,
            let context = migrationContext(currentPathID: currentPathID)
        else {
            return
        }
        let current = context.currentPath
        let currentIsUnusable = current.state.isUnusable
        let currentIsUnreliable = currentIsUnusable || current.isLossy
        let explicit = hasExplicitPathRecoveryTimeout
        if explicit {
            if currentIsUnreliable {
                startPathRecoveryTimer(in: &eventContext)
            } else {
                stopPathRecoveryTimer(in: &eventContext)
            }
        }

        // Still searching: a path is being validated or there is one left to try
        var isProbing = false
        applyToAllPaths { (path: borrowing QUICPath) in
            if path.state.isProbing { isProbing = true }
        }
        if isProbing {
            return
        }
        if migration.activeMigrationDisabled {
            if PreferredAddressStep.hasCandidate(context: context) { return }
        } else if migration.strategy.hasCandidate(context: context) {
            return
        }

        if !currentIsUnusable {
            if !explicit {
                stopPathRecoveryTimer(in: &eventContext)
            }
            setLostPath(false, in: &eventContext)
            return
        }
        guard !migration.notifiedLostPath else { return }
        setLostPath(true, in: &eventContext)
        recordMigrationAttempt(to: nil, result: .noViablePath)
        // The search is over. A client that did not set a timeout starts it now. One that did has been counting
        // since its path went, and knows better than the connection whether another would work, so it fails now
        // rather than waiting out the rest; unless a path can still be injected, which it waits for.
        if !explicit {
            startPathRecoveryTimer(in: &eventContext)
        } else if !ignorePathErrors {
            log.notice("Nothing left to try, reporting the failure now rather than waiting")
            firePathRecoveryTimerNow(in: &eventContext)
        }
    }

    // Tells the stack whether the connection has a path it can use.
    private func setLostPath(_ lost: Bool, in eventContext: inout NetworkContext.EventContext) {
        guard lost != migration.notifiedLostPath else { return }
        migration.notifiedLostPath = lost
        log.notice("No viable path: \(lost)")
        deliverNetworkProtocolEvent(
            flow: .allFlows,
            event: .viabilityChanged(isViable: !lost),
            in: &eventContext
        )
    }

    // A path that could not be given a CID, or was not in a state to be validated, is an attempt to move that failed.
    // If the connection has no other path it can use, it has run out of paths.
    func validationCouldNotStart(
        on pathID: MultiplexingPathIdentifier,
        result: MigrationTelemetry.Event.Result,
        in eventContext: inout NetworkContext.EventContext
    ) {
        recordMigrationAttempt(to: pathID, result: result)
        var hasOtherPath = false
        applyToAllPaths { (path: borrowing QUICPath) in
            if path.pathIdentifier != pathID, !path.state.isUnusable {
                hasOtherPath = true
            }
        }
        guard !hasOtherPath, !state.isTerminal else { return }
        log.error("Closing the connection, there are no more viable paths")
        close(with: .noViablePath, "no more viable paths", in: &eventContext)
    }

    // Starts validating a path whose route is established, as the strategy does: gives it a CID, then probes it.
    func beginValidation(of pathID: MultiplexingPathIdentifier, in eventContext: inout NetworkContext.EventContext) {
        let currentPathDCID = reusableCurrentPathDCID
        let state = withPath(pathID) { (path: inout QUICPath) -> QUICPathState in
            if path.state == .routeEstablished {
                _ = assignNewDCID(to: &path, reusing: currentPathDCID, in: &eventContext)
            }
            return path.state
        }
        guard let state else { return }
        switch state {
        case .cidAssigned:
            apply(.probe(pathID), in: &eventContext)
        case .routeEstablished:
            validationCouldNotStart(on: pathID, result: .noConnectionID, in: &eventContext)
        default:
            validationCouldNotStart(on: pathID, result: .invalidPathState, in: &eventContext)
        }
    }

    // The current path's CID, which a new path over a companion link can share when the peer has issued no other
    private var reusableCurrentPathDCID: QUICConnectionID? {
        guard isOverCompanion else { return nil }
        return withCurrentPath { (path: inout QUICPath) in path.dcid } ?? nil
    }

    // MARK: Migrating

    func migrate(to pathID: MultiplexingPathIdentifier, in eventContext: inout NetworkContext.EventContext) {
        guard currentPathID != pathID else {
            return
        }

        let isServer = self.isServer
        let initialSpinValue = self.initialSpinValue
        // What it takes to decide, taken in one borrow. The path is looked at again later, since
        // migrating calls out to the application and to the other paths.
        guard
            let candidate = withPath(
                pathID,
                {
                    (
                        path: inout QUICPath
                    ) -> (
                        isValidated: Bool, isProbing: Bool, local: Endpoint?, remote: Endpoint?,
                        isFallback: Bool, interface: Interface?, isPreferredAddress: Bool
                    ) in
                    (
                        path.isValidated, path.isProbing, path.localEndpoint, path.remoteEndpoint, path.isFallback,
                        path.interface, path.isPreferredAddress
                    )
                }
            )
        else {
            return
        }

        // A server follows the peer onto a path while it validates it (RFC 9000 9.3). A client
        // only moves to a path it has validated.
        guard candidate.isValidated || (isServer && candidate.isProbing) else {
            log.fault("Refusing to migrate to unvalidated path \(pathID)")
            return
        }

        log.notice("Migrating to path \(pathID)")
        recordMigrationAttempt(to: pathID, result: .success)
        stats.increment(.successfulMigrations)
        let oldPathID = currentPathID
        // A path the client moves to gets a fresh start, whatever it lost before
        _ = withPath(pathID) { (path: inout QUICPath) in path.isLossy = false }
        currentPathID = pathID
        if let localEndpoint = candidate.local, let remoteEndpoint = candidate.remote,
            case .address(let localAddress) = localEndpoint.type,
            case .address(let remoteAddress) = remoteEndpoint.type
        {
            let pathInfo = QUICPathInfo(
                isValidated: candidate.isValidated,
                remote: remoteAddress,
                local: localAddress
            )
            deliverNetworkProtocolEvent(
                flow: .allFlows,
                event: .init(quicEvent: .pathCurrent(pathInfo)),
                in: &eventContext
            )
        } else {
            log.error("Path \(pathID) is missing endpoints, not delivering pathCurrent")
        }
        // The application was called out to above, so the path may be borrowed or gone by now.
        let spinReset: Void? = withPath(pathID) { (path: inout QUICPath) in
            path.spinValue = initialSpinValue
        }
        if spinReset == nil {
            log.fault("Path \(pathID) is busy or gone, spin value not reset")
        }
        recovery.resetTimer(now: now, connection: self, in: &eventContext)
        // PMTUD sends probes, so the new current path is borrowed for work while it starts
        let pmtudStarted: Void? = withPathWork(pathID, replayingSendsIn: &eventContext) {
            (path: inout QUICPath, ctx) in
            path.resetPacer()
            path.withPMTUDState { (state: inout PMTUDState, path: inout QUICPath) in
                state.start(on: &path, in: &ctx)
            }
        }
        if pmtudStarted == nil {
            log.fault("Path \(pathID) is busy or gone, pacer not reset and PMTUD not started")
        }
        forEachPathIdentifier { otherPathID in
            if otherPathID != pathID {
                _ = withPath(otherPathID) { (otherPath: inout QUICPath) in
                    otherPath.pmtudState.stop(connection: self)
                }
            }
            return true
        }

        // The connection has somewhere to go, so it no longer runs without a path
        stopPathRecoveryTimer(in: &eventContext)
        setLostPath(false, in: &eventContext)

        if candidate.isPreferredAddress {
            movedToPreferredAddress(from: oldPathID, in: &eventContext)
        }

        if !isServer {
            // Insert a PING frame if we have no ack eliciting frames to send.
            if !applicationPendingItems.hasAckElicitingPendingItems {
                withPendingItems(for: .applicationData) {
                    $0.ping = true
                }
            }
            sendFrames(in: &eventContext)
        }

        // Which of the other paths to keep is up to the migration strategy.
    }

    // MARK: Path errors

    // Whether a path other than `pathID` could still take over. A client that may not migrate has none.
    func hasAlternatePath(to pathID: MultiplexingPathIdentifier) -> Bool {
        guard !migration.activeMigrationDisabled else { return false }
        var found = false
        applyToAllPaths { (path: borrowing QUICPath) in
            if path.pathIdentifier != pathID, !path.state.isInvalid {
                found = true
            }
        }
        return found
    }

    // A path whose lower protocol fails has already been marked unavailable. Whether the connection fails with it
    // depends on whether a new path can still show up: one of these errors is waited out while there is another path,
    // or a path can still be injected, but not by a connection that does not track paths, since nothing can rescue
    // it then and nothing would time it out either.
    public func handleDisconnectedEvent(
        path pathID: MultiplexingPathIdentifier,
        error: NetworkError?,
        in eventContext: inout NetworkContext.EventContext
    ) {
        guard let error, !state.isTerminal else { return }
        guard let (domain, errorCode) = error.domainSpecificError, domain == NetworkPOSIXError.domain else {
            log.error("Path \(pathID) failed with \(error)")
            return
        }
        let code = Int32(clamping: errorCode)
        // Path MTU discovery handles a datagram that is too large
        if code == EMSGSIZE {
            return
        }
        let waitsForAnotherPath = [EADDRNOTAVAIL, ENOTCONN, EHOSTUNREACH, ENETUNREACH, ECONNREFUSED].contains(code)
        if state == .connected, waitsForAnotherPath, !migration.ignoresEvents,
            hasAlternatePath(to: pathID) || ignorePathErrors
        {
            log.notice("Ignoring the error on path \(pathID) while waiting for a new path: \(error)")
            return
        }
        if errorToReport == nil {
            // A socket that was made defunct reads the same as a channel that was
            errorToReport = code == EBADF ? .posix(ENOTCONN) : error
        }
        log.error("Path \(pathID) failed with \(error), closing the connection")
        close(with: .noError, "path error", sendCloseFrame: false, in: &eventContext)
    }

    // MARK: Preferred address

    // Keeps the addresses the server asked the client to move to. The client asks for a path to the one of the same
    // family as the address it is using, once the handshake is confirmed.
    func addPreferredAddress(_ preferredAddress: PreferredAddress) {
        if preferredAddress.ipv4Port != 0 {
            migration.preferredIPv4Address = AddressEndpoint(
                address: IPv4Address(preferredAddress.ipv4Address.bigEndian),
                port: UInt16(clamping: preferredAddress.ipv4Port)
            )
        }
        if preferredAddress.ipv6Port != 0, let address = IPv6Address(preferredAddress.ipv6Address) {
            migration.preferredIPv6Address = AddressEndpoint(
                address: address,
                port: UInt16(clamping: preferredAddress.ipv6Port)
            )
        }
    }

    // Asks the owner of the paths for one to the server's preferred address, over the interface the client is using.
    func requestPreferredAddressPath(in eventContext: inout NetworkContext.EventContext) {
        guard !isServer, migration.preferredIPv4Address != nil || migration.preferredIPv6Address != nil,
            let remote = withCurrentPath({ (path: inout QUICPath) in path.remoteEndpoint }) ?? nil,
            case .address(let currentAddress) = remote.type
        else {
            return
        }
        let preferred: AddressEndpoint?
        switch currentAddress.type {
        case .v4:
            preferred = migration.preferredIPv4Address
        case .v6:
            preferred = migration.preferredIPv6Address
        default:
            preferred = nil
        }
        guard let preferred else { return }
        guard preferred.type != currentAddress.type else {
            log.error("The preferred address is the one in use, not migrating")
            return
        }
        log.info("Asking for a path to the preferred address \(preferred.description)")
        migration.pendingPreferredAddressMigration = true
        deliverNetworkProtocolEvent(
            flow: .allFlows,
            event: .init(quicEvent: .preferredAddressAvailable(preferred)),
            in: &eventContext
        )
    }

    // Once the client is on the server's preferred address, every new path should lead there too, which the owner of
    // the paths takes care of. The path the client came from, if it is the one the handshake ran on, is not used
    // again; it is marked unreachable rather than torn down, since packets may still be waiting on it.
    private func movedToPreferredAddress(
        from oldPathID: MultiplexingPathIdentifier?,
        in eventContext: inout NetworkContext.EventContext
    ) {
        migration.hasMovedToPreferredAddress = true
        if migration.pendingPreferredAddressMigration {
            migration.pendingPreferredAddressMigration = false
            migration.preferredAddressesInstalled = true
            log.info("Installing the preferred addresses")
            deliverNetworkProtocolEvent(
                flow: .allFlows,
                event: .init(
                    quicEvent: .preferredAddressesInstalled(
                        ipv4: migration.preferredIPv4Address,
                        ipv6: migration.preferredIPv6Address
                    )
                ),
                in: &eventContext
            )
        }
        if let oldPathID {
            let markedUnreachable = withPath(oldPathID) { (path: inout QUICPath) -> Bool in
                guard path.isInitial, path.state.isValidated else { return false }
                path.state = .unreachable
                return true
            }
            if markedUnreachable == true {
                // Not a path that failed validation
                migration.telemetry.unreachablePathIDs.append(oldPathID)
            }
        }
    }

    // MARK: Statistics

    // Whether the connection counts as falling back to cellular: it was itself started as a fallback, or it moved to
    // the path the system advised falling back to.
    func isCellularFallback(onPath pathID: MultiplexingPathIdentifier?) -> Bool {
        if isFallbackConnection {
            return true
        }
        guard let pathID else { return false }
        return withPath(pathID) { (path: inout QUICPath) in path.isFallback } ?? false
    }

    // Records an attempt to move from the current path to `pathID`, or a loss of the current path with nowhere to go
    // when `pathID` is nil.
    func recordMigrationAttempt(to pathID: MultiplexingPathIdentifier?, result: MigrationTelemetry.Event.Result) {
        let source = currentPathID.flatMap { currentPathID in
            withPath(currentPathID) { (path: inout QUICPath) in MigrationTelemetry.PathDetails(path) }
        }
        let destination = pathID.flatMap { pathID in
            withPath(pathID) { (path: inout QUICPath) in MigrationTelemetry.PathDetails(path) }
        }
        let now = self.now
        let handshakeEnd = handshakeStartTime.advanced(by: handshakeDuration)
        let lifetime = handshakeDuration > .zero ? handshakeEnd.duration(to: now) : .zero
        migration.telemetry.record(
            result: result,
            source: source,
            destination: destination,
            destinationPathID: pathID,
            connectionLifetime: lifetime,
            now: now
        )
        log.debug("Migration attempt to path \(pathID?.description ?? "none"): \(result)")
    }

    // A path that ran out of probes before it validated is an attempt that failed. It is noticed afterwards, since
    // the path finds out while it is being worked on.
    func recordUnreachablePaths() {
        var unreachable: [MultiplexingPathIdentifier] = []
        let recorded = migration.telemetry.unreachablePathIDs
        applyToAllPaths { (path: borrowing QUICPath) in
            if path.state == .unreachable, !recorded.contains(path.pathIdentifier) {
                unreachable.append(path.pathIdentifier)
            }
        }
        for pathID in unreachable {
            migration.telemetry.unreachablePathIDs.append(pathID)
            recordMigrationAttempt(to: pathID, result: .pathValidationFailed)
        }
    }

    // What the connection reports about its migrations
    var quicStatistics: DataTransferSnapshot.QUICStatistics {
        var statistics = DataTransferSnapshot.QUICStatistics()
        statistics.migrationEvents = migration.telemetry.events
        statistics.migrationDelayedByRTTCount = migration.telemetry.delayedByRTTCount
        statistics.migrationDelayedByLQMCount = migration.telemetry.delayedByLQMCount
        statistics.statelessResetReceived = stats[.statelessResetReceived] > 0
        statistics.statelessResetDuringPathProbe = stats[.statelessResetDuringPathProbe] > 0
        return statistics
    }
}

#endif
