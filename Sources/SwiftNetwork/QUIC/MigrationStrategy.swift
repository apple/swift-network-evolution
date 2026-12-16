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
// What a migration strategy can see of the connection.
//
// A strategy only runs once the handshake is confirmed, since neither
// side may migrate before then.
@available(Network 0.1.0, *)
struct MigrationContext: Equatable, Sendable {
    struct PathSnapshot: Equatable {
        // Strategies get value snapshots rather than `QUICPath`, so they cannot change a path.
        let identifier: MultiplexingPathIdentifier
        let state: QUICPathState
        let isPrimary: Bool
        // Higher is preferred; 0 means the path has no priority.
        let priority: Int
        let isLossy: Bool
        let isFallback: Bool
        // Leads to the address the server asked the client to move to (RFC 9000 9.6).
        let isPreferredAddress: Bool

        init(
            identifier: MultiplexingPathIdentifier,
            state: QUICPathState,
            isPrimary: Bool = false,
            priority: Int = 0,
            isLossy: Bool = false,
            isFallback: Bool = false,
            isPreferredAddress: Bool = false
        ) {
            self.identifier = identifier
            self.state = state
            self.isPrimary = isPrimary
            self.priority = priority
            self.isLossy = isLossy
            self.isFallback = isFallback
            self.isPreferredAddress = isPreferredAddress
        }
    }

    let currentPath: PathSnapshot
    let otherPaths: [PathSnapshot]

    // Whether the connection has nothing in flight, so a path that is not needed yet can wait for
    // data before it is validated.
    var connectionIsIdle = false

    // The path the peer sent its highest-numbered non-probing packet on, if a server has
    // received one.
    var peerPathID: MultiplexingPathIdentifier? = nil

    // The client already moved to the server's preferred address. New paths lead there too, so it is not looked for
    // again.
    var hasMovedToPreferredAddress = false
}

// Something that happened to one of the connection's paths. Strategies decide from the context;
// the event only says which path to look at.
@available(Network 0.1.0, *)
enum MigrationEvent: Equatable {
    // Something about the path changed: its state, its route being announced again (which is how
    // a change of primary path arrives), it becoming or no longer being the current path, or the
    // peer moving onto it. Once the handshake is confirmed, every path gets one.
    case pathChanged(MultiplexingPathIdentifier)
    // The peer sent a probing packet, or an older non-probing one, on a path that is not
    // validated yet. Unlike the rest, this is not recorded in the context.
    case peerProbed(MultiplexingPathIdentifier)

    var pathIdentifier: MultiplexingPathIdentifier {
        switch self {
        case .pathChanged(let identifier), .peerProbed(let identifier):
            return identifier
        }
    }
}

// Something a strategy wants done to a path.
//
// Decisions name a path by identifier rather than holding it: an earlier decision can change or
// remove the path, so the connection looks it up again and skips a decision that no longer
// applies.
@available(Network 0.1.0, *)
enum MigrationDecision: Equatable {
    case bringUp(MultiplexingPathIdentifier)
    case assignCID(MultiplexingPathIdentifier)
    case probe(MultiplexingPathIdentifier)
    case migrateTo(MultiplexingPathIdentifier)
    case tearDown(MultiplexingPathIdentifier)
}

// Decides what to do with the connection's paths when one of them changes.
//
// A strategy has no side effects. The connection applies its decisions and reports the changes
// they cause back to it as new events, so a strategy only ever takes one step at a time.
@available(Network 0.1.0, *)
protocol MigrationStrategyProtocol: Equatable {
    func pathEvent(
        _ event: MigrationEvent,
        now: NetworkClock.Instant,
        context: MigrationContext
    ) -> [MigrationDecision]

    // Whether the strategy still has a path it would move to or bring up. A client whose path is gone and that has
    // nothing left to try has lost its path.
    func hasCandidate(context: MigrationContext) -> Bool
}

// The strategy a connection uses.
@available(Network 0.1.0, *)
enum MigrationStrategy: Equatable {
    case disabled(DisabledStrategy)
    case followPrimary(FollowPrimaryStrategy)
    case followPeer(FollowPeerStrategy)
    case followPriority(FollowPriorityStrategy)

    // A client moves to the address its server prefers whatever its strategy is, so that comes first. A validated
    // preferred address is moved to before anything else is looked at.
    func pathEvent(
        _ event: MigrationEvent,
        now: NetworkClock.Instant,
        context: MigrationContext
    ) -> [MigrationDecision] {
        var decisions: [MigrationDecision] = []
        if !isServer {
            decisions = PreferredAddressStep.pathEvent(event, context: context)
            if decisions.contains(where: { if case .migrateTo = $0 { true } else { false } }) {
                return decisions
            }
        }
        switch self {
        case .disabled(let strategy):
            decisions += strategy.pathEvent(event, now: now, context: context)
        case .followPrimary(let strategy):
            decisions += strategy.pathEvent(event, now: now, context: context)
        case .followPeer(let strategy):
            decisions += strategy.pathEvent(event, now: now, context: context)
        case .followPriority(let strategy):
            decisions += strategy.pathEvent(event, now: now, context: context)
        }
        return decisions
    }

    func hasCandidate(context: MigrationContext) -> Bool {
        if !isServer, PreferredAddressStep.hasCandidate(context: context) {
            return true
        }
        switch self {
        case .disabled(let strategy):
            return strategy.hasCandidate(context: context)
        case .followPrimary(let strategy):
            return strategy.hasCandidate(context: context)
        case .followPeer(let strategy):
            return strategy.hasCandidate(context: context)
        case .followPriority(let strategy):
            return strategy.hasCandidate(context: context)
        }
    }

    var isServer: Bool {
        if case .followPeer = self { return true }
        return false
    }
}

// Moves a client to the address the server asked it to use (RFC 9000 9.6). The server can ask for this even when it
// does not let the client migrate on its own, so the path to that address is followed whatever the client's strategy.
@available(Network 0.1.0, *)
enum PreferredAddressStep {
    private static func target(_ context: MigrationContext) -> MigrationContext.PathSnapshot? {
        guard !context.hasMovedToPreferredAddress, !context.currentPath.isPreferredAddress else { return nil }
        return context.otherPaths.first { $0.isPreferredAddress && !$0.state.isUnusable }
    }

    static func pathEvent(_ event: MigrationEvent, context: MigrationContext) -> [MigrationDecision] {
        guard let path = target(context) else { return [] }
        switch path.state {
        case .routeAvailable:
            return event.pathIdentifier == path.identifier ? [.bringUp(path.identifier)] : []
        case .routeEstablished:
            return [.assignCID(path.identifier)]
        case .cidAssigned:
            return [.probe(path.identifier)]
        case .validated:
            return [.migrateTo(path.identifier)]
        case .probing, .invalid, .unreachable, .closing, .routeUnavailable:
            return []
        }
    }

    static func hasCandidate(context: MigrationContext) -> Bool {
        target(context) != nil
    }
}

// Keeps a client on the path it has. A client whose multipath service is disabled, or that does not track paths at
// all, never brings up another path or moves to one.
@available(Network 0.1.0, *)
struct DisabledStrategy: MigrationStrategyProtocol {
    func pathEvent(
        _ event: MigrationEvent,
        now: NetworkClock.Instant,
        context: MigrationContext
    ) -> [MigrationDecision] {
        []
    }

    func hasCandidate(context: MigrationContext) -> Bool {
        false
    }
}

// Keeps a client on the primary path, and on the path the system advises falling back to while it does.
//
// The client brings up only the primary path, then assigns it a CID, probes it, and migrates to
// it once it is validated. A validated path that is not primary stays up, so the client can go
// back to it without probing again.
//
// A path the system advises falling back to is always a candidate, ahead of the primary path, and the client stays on
// it until the advice is withdrawn. A path nothing needs yet waits until the connection has data to send, or the
// current path stops being usable.
//
// A client whose current path is gone moves to a validated path straight away, the primary one if it is validated,
// rather than waiting for a path to become primary.
@available(Network 0.1.0, *)
struct FollowPrimaryStrategy: MigrationStrategyProtocol {
    func pathEvent(
        _ event: MigrationEvent,
        now: NetworkClock.Instant,
        context: MigrationContext
    ) -> [MigrationDecision] {
        let currentPath = context.currentPath
        let usablePaths = context.otherPaths.filter { !$0.state.isUnusable }
        if let fallback = usablePaths.first(where: { $0.isFallback }) {
            return step(fallback, event: event, context: context)
        }
        if currentPath.isFallback, !currentPath.state.isUnusable {
            return []
        }
        if currentPath.isPrimary, !currentPath.state.isUnusable {
            return []
        }
        if currentPath.state.isUnusable, let validated = Self.failover(from: usablePaths) {
            return [.migrateTo(validated.identifier)]
        }
        guard let primary = usablePaths.first(where: { $0.isPrimary }) else {
            return []
        }
        return step(primary, event: event, context: context)
    }

    func hasCandidate(context: MigrationContext) -> Bool {
        let currentPath = context.currentPath
        let usablePaths = context.otherPaths.filter { !$0.state.isUnusable }
        if usablePaths.contains(where: { $0.isFallback || $0.isPrimary }) {
            return true
        }
        return currentPath.state.isUnusable && Self.failover(from: usablePaths) != nil
    }

    // The validated path to move to when the current one is gone: the primary one, then the one with the highest
    // priority, and among equals the lowest identifier.
    private static func failover(from paths: [MigrationContext.PathSnapshot]) -> MigrationContext.PathSnapshot? {
        var best: MigrationContext.PathSnapshot?
        for path in paths where path.state.isValidated {
            if let current = best {
                if current.isPrimary != path.isPrimary {
                    if current.isPrimary { continue }
                } else if !FollowPriorityStrategy.ranks(path, above: current) {
                    continue
                }
            }
            best = path
        }
        return best
    }

    // The next step toward moving to `path`, if there is one to take now.
    private func step(
        _ path: MigrationContext.PathSnapshot,
        event: MigrationEvent,
        context: MigrationContext
    ) -> [MigrationDecision] {
        switch path.state {
        case .routeAvailable:
            // Connect once per announcement; repeating it for unrelated events cannot help a
            // route that is still coming up.
            return event.pathIdentifier == path.identifier ? [.bringUp(path.identifier)] : []
        case .routeEstablished:
            let waits = context.connectionIsIdle && !context.currentPath.state.isUnusable
            return waits ? [] : [.assignCID(path.identifier)]
        case .cidAssigned:
            return [.probe(path.identifier)]
        case .validated:
            return [.migrateTo(path.identifier)]
        case .probing, .invalid, .unreachable, .closing, .routeUnavailable:
            return []
        }
    }
}

// Keeps a client on the highest-priority path it can use, ignoring which path is primary and any advice to fall back.
//
// - A path is a candidate if its priority is higher than the current path's and it is not lossy, if the current path
//   is lossy and it is not, or if the current path is unusable. The comparison is numeric, so a negative priority
//   never takes over from a path without one, which makes it a fallback for when the current path goes away, while a
//   path without one does take over from a negative one.
// - Among candidates, one that is not lossy ranks above one that is, then a path with a priority ranks above one
//   without; otherwise the higher priority wins, and among equals the lowest identifier.
// - The client moves to the best validated candidate, even when a better one is still coming up:
//   it can move again once that one validates.
// - Losing packets on its own path with no candidate that is not, the client moves to a validated path that is losing
//   packets too if it ranks above its own.
// - Every candidate whose route is established gets a CID and is probed.
// - While no candidate is coming up, the client brings up the best available candidate. When it probes paths of
//   the same priority together, it brings up every available candidate of the best priority and moves to whichever
//   validates first; one of that priority being announced while others of it are coming up is brought up too. Any
//   other waits.
// - A validated path the client leaves stays up, so it can go back to it without probing again.
@available(Network 0.1.0, *)
struct FollowPriorityStrategy: MigrationStrategyProtocol {
    // Brings up every available candidate of the best priority together, rather than one at a time.
    var probeSimultaneously = false

    init(probeSimultaneously: Bool = false) {
        self.probeSimultaneously = probeSimultaneously
    }

    static func ranks(
        _ path: MigrationContext.PathSnapshot,
        above other: MigrationContext.PathSnapshot
    ) -> Bool {
        if path.isLossy != other.isLossy {
            return !path.isLossy
        }
        if (path.priority == 0) != (other.priority == 0) {
            return other.priority == 0
        }
        return path.priority > other.priority
    }

    // The first of the highest-ranked paths, so equals go to the lowest identifier.
    private static func best(_ paths: [MigrationContext.PathSnapshot]) -> MigrationContext.PathSnapshot? {
        var best: MigrationContext.PathSnapshot?
        for path in paths {
            if let current = best, !ranks(path, above: current) {
                continue
            }
            best = path
        }
        return best
    }

    private static func candidates(_ context: MigrationContext) -> [MigrationContext.PathSnapshot] {
        let currentPath = context.currentPath
        return context.otherPaths.filter {
            guard !$0.state.isUnusable else { return false }
            if currentPath.state.isUnusable {
                return true
            }
            if $0.isLossy {
                // Losing packets on both, the client still moves to a validated path that ranks above its own
                return currentPath.isLossy && $0.state.isValidated && ranks($0, above: currentPath)
            }
            return currentPath.isLossy || $0.priority > currentPath.priority
        }
    }

    func hasCandidate(context: MigrationContext) -> Bool {
        !Self.candidates(context).isEmpty
    }

    func pathEvent(
        _ event: MigrationEvent,
        now: NetworkClock.Instant,
        context: MigrationContext
    ) -> [MigrationDecision] {
        let candidates = Self.candidates(context)
        guard !candidates.isEmpty else {
            return []
        }

        if let validated = Self.best(candidates.filter { $0.state.isValidated }) {
            return [.migrateTo(validated.identifier)]
        }

        var decisions: [MigrationDecision] = []
        var comingUp: [MigrationContext.PathSnapshot] = []
        for path in candidates {
            switch path.state {
            case .routeEstablished:
                decisions.append(.assignCID(path.identifier))
                comingUp.append(path)
            case .cidAssigned:
                decisions.append(.probe(path.identifier))
                comingUp.append(path)
            case .probing:
                comingUp.append(path)
            default:
                break
            }
        }

        let available = candidates.filter { $0.state == .routeAvailable }
        guard let target = Self.best(available) else {
            return decisions
        }
        if let leading = Self.best(comingUp), !probeSimultaneously || leading.priority != target.priority {
            return decisions
        }
        let targets = probeSimultaneously ? available.filter { $0.priority == target.priority } : [target]

        // A route of another priority being announced again cannot change which path to bring up, and asking
        // again cannot help a route that is still coming up.
        let identifier = event.pathIdentifier
        if context.otherPaths.contains(where: {
            $0.identifier == identifier && $0.state == .routeAvailable && $0.priority != target.priority
        }) {
            return decisions
        }
        return decisions + targets.map { .bringUp($0.identifier) }
    }
}

// Keeps a server on the path the peer last sent a non-probing packet on.
//
// - A path whose route becomes available is brought up. A server is only given paths for the addresses its peer
//   sends from.
// - A path the peer sends a probing packet on is given a CID, and validated once it has one.
// - The path the peer sends its highest-numbered non-probing packet on is given a CID and
//   validated, and the server moves to it as soon as validation starts. A server that permits the
//   peer to migrate MUST send to its new address, which it does under the anti-amplification
//   limit until the address is validated (RFC 9000 9.3).
// - Until the path it moved to is validated, the server keeps the validated path it left. If that
//   validation fails, or the path goes away, the server goes back (RFC 9000 9.3.2). If the peer
//   goes back first, the server follows it there.
// - Once the server is on a validated path the peer is using, it has no use for any other path,
//   including one the peer is still probing.
@available(Network 0.1.0, *)
struct FollowPeerStrategy: MigrationStrategyProtocol {
    func pathEvent(
        _ event: MigrationEvent,
        now: NetworkClock.Instant,
        context: MigrationContext
    ) -> [MigrationDecision] {
        var decisions: [MigrationDecision] = []

        // Bring up the route the event is about. If the peer used it, give it a CID, and probe it
        // once it has one; the peer's own path is handled below.
        let identifier = event.pathIdentifier
        if let path = context.otherPaths.first(where: { $0.identifier == identifier }) {
            switch path.state {
            case .routeAvailable:
                decisions.append(.bringUp(identifier))
            case .routeEstablished where event == .peerProbed(identifier) && identifier != context.peerPathID:
                decisions.append(.assignCID(identifier))
            case .cidAssigned where identifier != context.peerPathID:
                decisions.append(.probe(identifier))
            default:
                break
            }
        }

        var followsPeer = false
        if let peerPathID = context.peerPathID,
            let peerPath = context.otherPaths.first(where: { $0.identifier == peerPathID })
        {
            switch peerPath.state {
            case .routeEstablished:
                decisions.append(.assignCID(peerPathID))
            case .cidAssigned:
                decisions.append(.probe(peerPathID))
            case .probing, .validated:
                decisions.append(.migrateTo(peerPathID))
                followsPeer = true
            default:
                break
            }
        }
        guard !followsPeer else {
            return decisions
        }

        let currentPath = context.currentPath
        if currentPath.state.isUnusable {
            if let fallback = context.otherPaths.first(where: { $0.state.isValidated }) {
                decisions.append(.migrateTo(fallback.identifier))
            }
        } else if event == .pathChanged(currentPath.identifier), currentPath.state.isValidated,
            context.peerPathID == currentPath.identifier
        {
            // Only for an event about the current path, such as it validating or the server moving
            // to it. An event about another path can be the peer starting to probe it, and that
            // path has to stay up.
            decisions += context.otherPaths.map { .tearDown($0.identifier) }
        }
        return decisions
    }

    // A server goes where its peer goes, and does not search for a path of its own.
    func hasCandidate(context: MigrationContext) -> Bool {
        false
    }
}
#endif
