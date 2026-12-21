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

#if canImport(Glibc)
import Glibc
internal import Logging
#elseif canImport(Android)
import Android
internal import Logging
#elseif canImport(Musl)
import Musl
internal import Logging
#elseif canImport(os)
internal import os
#endif

// MARK: - Many-to-Many Protocol Adoption

/// A protocol that handles multiple flows over multiple paths.
///
/// Many-to-many protocols have associated types for flows that connect to upper protocols
/// and paths that connect to lower protocols.
@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public protocol ManyToManyProtocolHandler: ListenerHandler, LoggableProtocol where Flow: MultiplexedFlow {
    associatedtype Path: ~Copyable, MultiplexingPath

    var inboundFlowLinkage: UpperProtocol { get set }

    /// Lends out the table that holds this protocol's flows.
    ///
    /// Conformers implement this by passing their stored table to `body`. The table is exclusively
    /// accessed while `body` runs.
    func withMultiplexedFlows<R: ~Copyable, E: Error>(
        _ body: (inout MultiplexedFlowTable<Flow>) throws(E) -> R
    ) throws(E) -> R

    /// Adds a flow to the table. Conformers implement this by inserting into their stored table.
    func insertFlow(_ flow: consuming Flow, for flowID: MultiplexedFlowIdentifier)

    /// Lends out the path entries, or returns `nil` if a path is being borrowed from them.
    ///
    /// Conformers implement this by passing their stored entries to `body`. A borrowed path holds the entries
    /// exclusively, so reaching the entries from inside the borrow would conflict with it. Everything that
    /// reaches the entries goes through here, so a conformer keeps a flag for the time `body` runs, and a
    /// lookup that finds it set gets no entries, which callers treat as no path.
    ///
    /// The flag is the conformer's own, rather than a requirement of this protocol: a stored property that
    /// is not visible outside the module has its accesses checked at compile time, not at run time.
    func withUnborrowedPaths<R: ~Copyable, E: Error>(
        _ body: (inout MultiplexedPathEntries<Path>) throws(E) -> R
    ) throws(E) -> R?

    // MARK: Connection-wide calls to implement
    func setup(
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?
    ) throws(NetworkError)

    /// Requests that this protocol initiate its handshake, if any.
    ///
    /// Thread `eventContext` into any calls made to other protocols so that the state is never
    /// re-derived from the context.
    func connect(in eventContext: inout NetworkContext.EventContext)
    func disconnect(error: NetworkError?, in eventContext: inout NetworkContext.EventContext)
    func teardown(in eventContext: inout NetworkContext.EventContext)
    mutating func teardownIfPossible(in eventContext: inout NetworkContext.EventContext)
    /// Whether every upper linkage has detached, so the instance's storage can be released.
    ///
    /// A single instance can be shared by more than one upper linkage, such as a QUIC connection
    /// serving both a stream listener and a datagram listener. Each of those detaches separately,
    /// so storage may only be released once the last one has gone.
    var isFullyDetached: Bool { get }
    func handleApplicationEvent(
        _ event: ApplicationEvent,
        in eventContext: inout NetworkContext.EventContext
    ) -> HandleNetworkEventResult

    // MARK: Per-flow calls to implement
    func setup(
        flow: MultiplexedFlowIdentifier,
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?
    ) throws(NetworkError)
    func connect(flow: MultiplexedFlowIdentifier, in eventContext: inout NetworkContext.EventContext)
    func disconnect(
        flow: MultiplexedFlowIdentifier,
        error: NetworkError?,
        in eventContext: inout NetworkContext.EventContext
    )
    func teardown(flow: MultiplexedFlowIdentifier, in eventContext: inout NetworkContext.EventContext)
    func handleApplicationEvent(
        flow: MultiplexedFlowIdentifier,
        event: ApplicationEvent,
        in eventContext: inout NetworkContext.EventContext
    ) -> HandleNetworkEventResult
    func getMetadata<P>(flow: MultiplexedFlowIdentifier) -> ProtocolMetadata<P>? where P: NetworkProtocol
    /// The metadata of `flow`, without its type, for a client that does not know which protocol it is asking.
    func anyMetadata(flow: MultiplexedFlowIdentifier) -> AbstractProtocolMetadata?
    func updateDataTransferSnapshot(flow: MultiplexedFlowIdentifier, _ snapshot: inout DataTransferSnapshot)
    var protocolEstablishmentReport: ProtocolEstablishmentReport? { get }

    // MARK: Per-path calls to implement
    func setup(
        path pathID: MultiplexingPathIdentifier,
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?
    ) throws(NetworkError)

    // MARK: Per-path events to implement
    func handleConnectedEvent(path: MultiplexingPathIdentifier, in eventContext: inout NetworkContext.EventContext)
    func handleDisconnectedEvent(
        path: MultiplexingPathIdentifier,
        error: NetworkError?,
        in eventContext: inout NetworkContext.EventContext
    )
    func handlePathChanged(
        path pathID: MultiplexingPathIdentifier,
        event: MultiplexingPathEvent,
        pathProperties: MultiplexingPathProperties,
        in eventContext: inout NetworkContext.EventContext
    )
    func handleNetworkProtocolEvent(
        path: MultiplexingPathIdentifier,
        event: NetworkProtocolEvent,
        in eventContext: inout NetworkContext.EventContext
    ) -> HandleNetworkEventResult

    mutating func attachLowerProtocolForNewPath(
        _ lowerProtocol: Path.LowerProtocol,
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) -> Path.LowerProtocol.PairedUpperLinkage

    // MARK: Helper functions implemented by inheriting either HomogeneousManyToManyProtocolHandler or HeterogeneousManyToManyProtocolHandler
    mutating func performInitialSetupIfNeeded(
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?
    ) throws(NetworkError)
    func validate(
        inbound inboundProtocol: InstanceIdentifier,
        _ label: String
    ) throws(ProtocolInstanceError)
}

/// Declares that a many-to-many protocol supports only a single type of flow.
@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public protocol HomogeneousManyToManyProtocolHandler: ManyToManyProtocolHandler {
}

/// Allows a many-to-many protocol to support a secondary type of flow, for example, both stream flows and datagram flows.
@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public protocol HeterogeneousManyToManyProtocolHandler: HeterogeneousListenerHandler, ManyToManyProtocolHandler
where SecondaryFlow: MultiplexedFlow {
    /// Lends out the table that holds this protocol's secondary flows.
    ///
    /// Conformers implement this by passing their stored table to `body`. The table is exclusively
    /// accessed while `body` runs.
    func withMultiplexedSecondaryFlows<R: ~Copyable, E: Error>(
        _ body: (inout MultiplexedFlowTable<SecondaryFlow>) throws(E) -> R
    ) throws(E) -> R

    /// Adds a secondary flow to the table. Conformers implement this by inserting into their stored table.
    func insertSecondaryFlow(_ flow: consuming SecondaryFlow, for flowID: MultiplexedFlowIdentifier)
    var secondaryInboundFlowLinkage: SecondaryUpperProtocol { get set }
}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public protocol ManyToManyDatapathProtocol: ManyToManyProtocolHandler
where Flow.UpperProtocol: InboundDataLinkage, Path.LowerProtocol: OutboundDataLinkage {
    func handleInboundDataAvailableEvent(
        path: MultiplexingPathIdentifier,
        in eventContext: inout NetworkContext.EventContext
    )
    func handleOutboundRoomAvailableEvent(
        path: MultiplexingPathIdentifier,
        in eventContext: inout NetworkContext.EventContext
    )
}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public protocol ManyToManyApplicationStreamProtocol: ManyToManyDatapathProtocol {
    /// Services the data a flow has queued to send, for a caller that only has its identifier.
    func serviceStreamDataToSend(flow: MultiplexedFlowIdentifier, in eventContext: inout NetworkContext.EventContext)

    /// Services the data a flow has queued to send, for a flow that is already borrowed from the
    /// protocol's flow table.
    func serviceStreamDataToSend(stream: inout Flow, in eventContext: inout NetworkContext.EventContext)
}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public protocol ManyToManyApplicationDatagramProtocol: ManyToManyDatapathProtocol {
    /// Services the datagrams a flow has queued to send, for a caller that only has its identifier.
    func serviceDatagramsToSend(flow: MultiplexedFlowIdentifier, in eventContext: inout NetworkContext.EventContext)

    /// Services the datagrams a flow has queued to send, for a flow that is already borrowed from the
    /// protocol's flow table.
    func serviceDatagramsToSend(
        borrowedFlow flow: MultiplexedFlowIdentifier,
        sendQueue: inout FrameArray,
        in eventContext: inout NetworkContext.EventContext
    )
}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public protocol ManyToManyOutboundDatagramProtocol: ManyToManyDatapathProtocol
where Path.LowerProtocol: OutboundDatagramLinkage {
    func serviceReceivedDatagrams(path: MultiplexingPathIdentifier, in eventContext: inout NetworkContext.EventContext)

    /// Reads what the lower protocol of a path has for it, and has the protocol service it.
    ///
    /// A path is reached by borrowing it from the protocol's path entries, so these run on the protocol,
    /// which borrows the path only as long as it needs it, instead of on the path.
    func handleInboundDataAvailableEvent(
        path: MultiplexingPathIdentifier,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    )
    func handleOutboundRoomAvailableEvent(
        path: MultiplexingPathIdentifier,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    )
}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public struct MultiplexedFlowIdentifier: Hashable, Sendable, CustomDebugStringConvertible {

    fileprivate var identifier: UInt64

    /// The raw value, which carries the flow's event state slot in its low 32 bits.
    var rawValue: UInt64 { identifier }

    public static let allFlows = MultiplexedFlowIdentifier(0)

    private init(_ identifier: UInt64) {
        self.identifier = identifier
    }

    public init(testValue identifier: UInt64) {
        self.identifier = identifier
    }

    public init(flowInstance: InstanceIdentifier) {
        self.init(flowInstance)
    }

    // Identify the flow by its own event state, not its parent's: every flow on a connection
    // shares that parent, so allowing the parent index here would collapse them all onto one
    // identifier.
    fileprivate init(_ identifier: InstanceIdentifier) {
        let index = identifier.protocolEventStateIndex(allowParent: false)
        guard !index.isNone else {
            self = .allFlows
            return
        }
        // The whole state index, slot and generation together, so a reused slot never collides
        // with the flow that previously held it. `.none` is all-zeros, which is why `.allFlows`
        // can use zero as its own value.
        self.identifier = index.rawValue
    }

    // Inbound and outbound flows are identified the same way; the spelling is kept so call sites
    // still say which side they are on.
    fileprivate init(inboundInstance: InstanceIdentifier) {
        self.init(inboundInstance)
    }

    public func _rawHashValue(seed: Int) -> Int {
        self.identifier._rawHashValue(seed: seed)
    }

    public var debugDescription: String {
        guard identifier != 0 else { return "All Flows" }
        #if !NETWORK_EMBEDDED
        return "\(identifier)"
        #else
        return "Some Flow"
        #endif
    }
}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public protocol MultiplexedFlow: ~Copyable, LowerProtocolHandler, LoggableProtocol {
    associatedtype ParentProtocol: ManyToManyProtocolHandler
    var upper: UpperProtocol { get set }
    var parentProtocol: ParentProtocol { get set }
    var flowIdentifier: MultiplexedFlowIdentifier { get }
    init(parent: ParentProtocol, inbound: Bool)
    /// Hands over events that were buffered before this flow had an upper protocol.
    ///
    /// A requirement rather than just an extension member so that refinements which can deliver
    /// more event kinds — unidirectional aborts, say — are dispatched to.
    func drainQueuedEventsForUpperProtocol(in eventContext: inout NetworkContext.EventContext)
    /// Releases whatever this flow holds, as its upper protocol detaches.
    ///
    /// Empty by default.
    mutating func teardown(in eventContext: inout NetworkContext.EventContext)
    /// Creates a flow using an event context the caller already holds.
    ///
    /// Prefer this over `init(parent:inbound:)` anywhere the state is already in scope, so
    /// registering the flow's identifier doesn't re-derive it from the context.
    init(parent: ParentProtocol, inbound: Bool, in eventContext: inout NetworkContext.EventContext)
    var upperReceiveQueue: FrameArray { get set }
    var upperSendQueue: FrameArray { get set }
    func asLowerLinkage() -> UpperProtocol.PairedLowerLinkage
    var parentAnnouncesHandshake: Bool { get }
}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public protocol MultiplexedDatapathFlow<UpperProtocol>: ~Copyable, MultiplexedFlow
where UpperProtocol: InboundDataLinkage, ParentProtocol: ManyToManyDatapathProtocol {}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public typealias MultiplexingPathIdentifier = Int
@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
extension MultiplexingPathIdentifier {
    @usableFromInline static var none: Self {
        0
    }
}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public struct MultiplexingPathProperties: Equatable, Sendable {
    public let isPrimary: Bool
    public let isInjected: Bool
    // Higher is preferred; 0 means the path has no priority.
    public let priority: Int
    public let interface: Interface?
    // The path leads to the address the server prefers.
    public let isPreferredAddress: Bool

    public init(
        isPrimary: Bool,
        isInjected: Bool,
        priority: Int = 0,
        interface: Interface? = nil,
        isPreferredAddress: Bool = false
    ) {
        self.isPrimary = isPrimary
        self.isInjected = isInjected
        self.priority = priority
        self.interface = interface
        self.isPreferredAddress = isPreferredAddress
    }
}

// What the owner of a path knows about it when it adds the path, which the protocol cannot learn from the
// lower protocol it attaches.
@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public struct MultiplexingPathAttributes: Equatable, Sendable {
    public var interface: Interface?
    // Higher is preferred; 0 means the path has no priority.
    public var priority: Int
    public var isPrimary: Bool
    public var isInjected: Bool
    // The path was added for the address the server prefers.
    public var isPreferredAddress: Bool

    public init(
        interface: Interface? = nil,
        priority: Int = 0,
        isPrimary: Bool = false,
        isInjected: Bool = false,
        isPreferredAddress: Bool = false
    ) {
        self.interface = interface
        self.priority = priority
        self.isPrimary = isPrimary
        self.isInjected = isInjected
        self.isPreferredAddress = isPreferredAddress
    }
}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
@frozen public enum MultiplexingPathEvent: CustomStringConvertible {
    // During bringup of the path it is possible that the endpoints may have changed
    case available(local: Endpoint?, remote: Endpoint?, path: PathProperties?, parameters: Parameters?)
    case unavailable
    case established

    public var description: String {
        switch self {
        case .available: return "available"
        case .unavailable: return "unavailable"
        case .established: return "established"
        }
    }
}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public protocol MultiplexingPath: ~Copyable, UpperProtocolHandler {
    associatedtype ParentProtocol: ManyToManyProtocolHandler
    var lower: LowerProtocol { get set }
    var parentProtocol: ParentProtocol { get }
    /// The identifier the path is found by. It has none until the path is inserted, which gives it one.
    var pathIdentifier: MultiplexingPathIdentifier { get set }
    init(parent: ParentProtocol, in eventContext: inout NetworkContext.EventContext)
    var pathIsPrimary: Bool { get set }
    var pathIsInjected: Bool { get set }
    var pathHasMigrationInfo: Bool { get set }
    func asUpperLinkage() -> LowerProtocol.PairedUpperLinkage
}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public protocol MultiplexingDatapathPath<LowerProtocol>: ~Copyable, MultiplexingPath
where LowerProtocol: OutboundDataLinkage, ParentProtocol: ManyToManyDatapathProtocol {}

// MARK: Implementations

@available(Network 0.1.0, *)
extension ManyToManyProtocolHandler {
    // Default implementations, to be overridden as necessary
    public func setup(
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?
    ) throws(NetworkError) {}

    public func teardown(in eventContext: inout NetworkContext.EventContext) {}

    public func connect(in eventContext: inout NetworkContext.EventContext) {}

    public func disconnect(error: NetworkError?, in eventContext: inout NetworkContext.EventContext) {}

    public func handleApplicationEvent(
        _ event: ApplicationEvent,
        in eventContext: inout NetworkContext.EventContext
    ) -> HandleNetworkEventResult { .unconsumed }

    public func setup(
        flow: MultiplexedFlowIdentifier,
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?
    ) throws(NetworkError) {}

    public func setup(
        path pathID: MultiplexingPathIdentifier,
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?
    ) throws(NetworkError) {}

    public func connect(flow: MultiplexedFlowIdentifier, in eventContext: inout NetworkContext.EventContext) {
        deliverConnectedEvent(flow: flow, in: &eventContext)
    }

    public func disconnect(
        flow: MultiplexedFlowIdentifier,
        error: NetworkError?,
        in eventContext: inout NetworkContext.EventContext
    ) {}
    public func teardown(flow: MultiplexedFlowIdentifier, in eventContext: inout NetworkContext.EventContext) {}
    public func handleApplicationEvent(
        flow: MultiplexedFlowIdentifier,
        event: ApplicationEvent,
        in eventContext: inout NetworkContext.EventContext
    ) -> HandleNetworkEventResult { .unconsumed }

    public func getMetadata<P>(flow: MultiplexedFlowIdentifier) -> ProtocolMetadata<P>? where P: NetworkProtocol {
        nil
    }

    public func anyMetadata(flow: MultiplexedFlowIdentifier) -> AbstractProtocolMetadata? { nil }

    public func getMetadata<P>(
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) -> ProtocolMetadata<P>? where P: NetworkProtocol {
        getMetadata(flow: .allFlows)
    }

    public func updateDataTransferSnapshot(flow: MultiplexedFlowIdentifier, _ snapshot: inout DataTransferSnapshot) {}
    public var protocolEstablishmentReport: ProtocolEstablishmentReport? { nil }

    public func getMetrics(
        flow: MultiplexedFlowIdentifier,
        requestedNetworkMetric: RequestedNetworkMetrics
    ) -> NetworkMetrics? {
        switch requestedNetworkMetric {
        case .protocolEstablishmentReports:
            guard let report = protocolEstablishmentReport else { return nil }
            return .protocolEstablishmentReports([report])
        case .dataTransferSnapshot:
            var snapshot = DataTransferSnapshot()
            updateDataTransferSnapshot(flow: flow, &snapshot)
            return .dataTransferSnapshot(snapshot)
        #if !NETWORK_EMBEDDED
        case .protocolMetadata:
            return .protocolMetadata(anyMetadata(flow: flow).map { [$0] } ?? [])
        #endif
        }
    }

    public func getMetrics(
        requestedNetworkMetric: RequestedNetworkMetrics,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) -> NetworkMetrics? {
        getMetrics(flow: .allFlows, requestedNetworkMetric: requestedNetworkMetric)
    }

    public func handleInboundDataAvailableEvent(
        path: MultiplexingPathIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {}
    public func handleOutboundRoomAvailableEvent(
        path: MultiplexingPathIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {}

    public func handleConnectedEvent(
        path: MultiplexingPathIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {}
    public func handleDisconnectedEvent(
        path: MultiplexingPathIdentifier,
        error: NetworkError?,
        in eventContext: inout NetworkContext.EventContext
    ) {}
    public func handlePathChanged(
        path pathID: MultiplexingPathIdentifier,
        event: MultiplexingPathEvent,
        pathProperties: MultiplexingPathProperties,
        in eventContext: inout NetworkContext.EventContext
    ) {}
    public func handleNetworkProtocolEvent(
        path: MultiplexingPathIdentifier,
        event: NetworkProtocolEvent,
        in eventContext: inout NetworkContext.EventContext
    ) -> HandleNetworkEventResult { .unconsumed }
}

@available(Network 0.1.0, *)
extension ManyToManyProtocolHandler {
    public mutating func attachLowerProtocolForNewPath(
        _ lowerProtocol: Path.LowerProtocol,
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) -> Path.LowerProtocol.PairedUpperLinkage
    where Path.ParentProtocol == Self {
        try attachLowerProtocolForNewPath(
            lowerProtocol,
            remote: remote,
            local: local,
            parameters: parameters,
            path: path,
            attributes: MultiplexingPathAttributes(),
            completingUpperLinkage: { $0 },
            in: &eventContext
        )
    }

    public mutating func attachLowerProtocolForNewPath(
        _ lowerProtocol: Path.LowerProtocol,
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?,
        completingUpperLinkage: (Path.LowerProtocol.PairedUpperLinkage) -> Path.LowerProtocol.PairedUpperLinkage,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) -> Path.LowerProtocol.PairedUpperLinkage
    where Path.ParentProtocol == Self {
        try attachLowerProtocolForNewPath(
            lowerProtocol,
            remote: remote,
            local: local,
            parameters: parameters,
            path: path,
            attributes: MultiplexingPathAttributes(),
            completingUpperLinkage: completingUpperLinkage,
            in: &eventContext
        )
    }

    /// Attaches a lower protocol as a new path.
    ///
    /// The path's linkage is given to the lower protocol before this returns, because the path is announced
    /// first thing after. `completingUpperLinkage` lets the caller finish the linkage, by filling in what only the
    /// caller knows, before then. `attributes` is what the caller knows of the path: its interface, its priority, and
    /// whether it is primary or was asked for.
    public mutating func attachLowerProtocolForNewPath(
        _ lowerProtocol: Path.LowerProtocol,
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?,
        attributes: MultiplexingPathAttributes,
        completingUpperLinkage: (Path.LowerProtocol.PairedUpperLinkage) -> Path.LowerProtocol.PairedUpperLinkage,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) -> Path.LowerProtocol.PairedUpperLinkage
    where Path.ParentProtocol == Self {
        var newPath = Path(parent: self, in: &eventContext)
        _ = try newPath.attachLowerProtocol(lowerProtocol)
        let isFirstPath = !hasPaths
        // Only a path that is in becomes the primary one for the others, which happens once it is, so a failure
        // below leaves the old primary as it was
        let isPrimary = isFirstPath || attributes.isPrimary
        if isPrimary { newPath.pathIsPrimary = true }
        if attributes.isInjected { newPath.pathIsInjected = true }
        if path?.hasMigrationInfo == true { newPath.pathHasMigrationInfo = true }
        let newPathProperties = MultiplexingPathProperties(
            isPrimary: newPath.pathIsPrimary,
            isInjected: newPath.pathIsInjected,
            priority: attributes.priority,
            interface: attributes.interface,
            isPreferredAddress: attributes.isPreferredAddress
        )
        // The path gets its identifier when it is inserted, so its linkage, which names it, is made after.
        let newPathID = try insertPath(newPath)
        guard let newUpperLinkage = withPath(newPathID, { (path: inout Path) in path.asUpperLinkage() }) else {
            throw NetworkError.posix(ENOENT)
        }
        let upperLinkage = completingUpperLinkage(newUpperLinkage)
        do throws(NetworkError) {
            try setup(path: newPathID, remote: remote, local: local, parameters: parameters, path: path)
        } catch {
            if var removed = removePath(newPathID) { removed.destroy(in: &eventContext) }
            throw error
        }
        // Bind the lower protocol's upper side before announcing the path. Announcing it can take
        // the protocol straight into `invokeEstablish`, and a lower protocol that connects
        // synchronously delivers its connected event back up the moment it is asked to connect. If
        // the binding happened afterwards, that event would arrive at a detached upper linkage and
        // be dropped, leaving the path stuck in `routeAvailable`.
        do throws(NetworkError) {
            try lowerProtocol.invokeAttachUpperProtocol(
                upperLinkage,
                remote: remote,
                local: local,
                parameters: parameters,
                path: path
            )
        } catch {
            if var removed = removePath(newPathID) { removed.destroy(in: &eventContext) }
            throw error
        }
        if isPrimary && !isFirstPath {
            resetPrimaryPath(newPrimary: newPathID)
        }
        if !isFirstPath {
            handlePathChanged(
                path: newPathID,
                event: .available(local: local, remote: remote, path: path, parameters: parameters),
                pathProperties: newPathProperties,
                in: &eventContext
            )
        }
        return upperLinkage
    }

    func connectInternal(in eventContext: inout NetworkContext.EventContext) {
        if somePathIsConnected(in: &eventContext) {
            if canCallConnect(requested: true, in: &eventContext) {
                connect(in: &eventContext)
            }
        } else {
            connectRequested(in: &eventContext)
            allPathIdentifiers { pathID in
                invokeConnect(path: pathID, in: &eventContext)
            }
        }
    }

    public func connect(for instance: InstanceIdentifier, in eventContext: inout NetworkContext.EventContext) {
        do { try validate(inbound: instance, #function) } catch { return }
        connectInternal(in: &eventContext)
    }

    public func disconnect(
        error: NetworkError?,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        do { try validate(inbound: instance, #function) } catch { return }
        if canCallDisconnect(in: &eventContext) {
            disconnect(error: error, in: &eventContext)
        }
    }

    /// Lends out the flow with the given identifier, or returns `nil` if there is none.
    ///
    /// The flow table is exclusively accessed while `body` runs, so `body` must not reach the
    /// table again.
    public func withFlow<R: ~Copyable, E: Error>(
        _ flowID: MultiplexedFlowIdentifier,
        _ body: (inout Flow) throws(E) -> R
    ) throws(E) -> R? {
        try withMultiplexedFlows { (table: inout MultiplexedFlowTable<Flow>) throws(E) -> R? in
            try table.withFlow(flowID, body)
        }
    }

    /// The event identifier of the flow with the given identifier, if there is one.
    public func instanceIdentifier(ofFlow flowID: MultiplexedFlowIdentifier) -> InstanceIdentifier? {
        withFlow(flowID) { $0.identifier }
    }

    public func hasFlow(_ flowID: MultiplexedFlowIdentifier) -> Bool {
        withMultiplexedFlows { $0.contains(flowID) }
    }

    public var hasNoFlows: Bool {
        withMultiplexedFlows { $0.isEmpty }
    }

    public var flowCount: Int {
        withMultiplexedFlows { $0.count }
    }

    /// Removes the flow from the table and hands it to the caller.
    public func removeFlow(_ flowID: MultiplexedFlowIdentifier) -> Flow? {
        withMultiplexedFlows { $0.remove(flowID) }
    }

    public var someFlowIdentifier: MultiplexedFlowIdentifier? {
        withMultiplexedFlows { $0.firstFlowIdentifier }
    }

    public var someFlowInstanceIdentifier: InstanceIdentifier? {
        guard let flowID = someFlowIdentifier else { return nil }
        return instanceIdentifier(ofFlow: flowID)
    }

    /// Calls `closure` with the identifier of each flow in turn. The table is borrowed only to find the
    /// next identifier, not while `closure` runs, so `closure` can look flows up or remove them. A flow
    /// removed before it is reached is skipped.
    public func allFlowIdentifiers(_ closure: (MultiplexedFlowIdentifier) -> Void) {
        var position = 0
        while let flowID = withMultiplexedFlows({ $0.nextFlowIdentifier(from: &position) }) {
            closure(flowID)
        }
    }

    /// Lends out each flow in turn. The flow table is exclusively accessed for the whole walk, so
    /// `closure` must not reach the table again.
    public func applyToAllFlows(_ closure: (inout Flow) -> Void) {
        withMultiplexedFlows { $0.forEachFlow(closure) }
    }

    /// Lends out the path with the given identifier, in place, or returns `nil` if there is none or a path is
    /// already being borrowed.
    ///
    /// The entries are exclusively accessed while `body` runs, so a lookup of any path from inside `body` gets
    /// `nil`; `body` has to work with the path it is given.
    @inline(always)
    public func withPath<R: ~Copyable, E: Error>(
        _ pathID: MultiplexingPathIdentifier,
        _ body: (inout Path) throws(E) -> R
    ) throws(E) -> R? {
        let result: R?? = try withUnborrowedPaths { (entries: inout MultiplexedPathEntries<Path>) throws(E) -> R? in
            try entries.withPath(pathID, body)
        }
        return result ?? nil
    }

    public func hasPath(_ pathID: MultiplexingPathIdentifier) -> Bool {
        withUnborrowedPaths { $0.contains(pathID) } ?? false
    }

    public var hasPaths: Bool {
        withUnborrowedPaths { !$0.isEmpty } ?? true
    }

    public var pathCount: Int {
        withUnborrowedPaths { $0.count } ?? 0
    }

    /// Removes the path from the entries and hands it to the caller. A path cannot be removed while a path
    /// is being borrowed.
    public func removePath(_ pathID: MultiplexingPathIdentifier) -> Path? {
        guard
            let removed = withUnborrowedPaths({ (entries: inout MultiplexedPathEntries<Path>) in entries.remove(pathID)
            })
        else {
            assertionFailure("Path \(pathID) was removed while a path was borrowed")
            return nil
        }
        return removed
    }

    /// Adds a path, which gets its identifier from this.
    ///
    /// - Parameter path: The path to add.
    /// - Returns: The identifier the path is found by from now on.
    /// - Throws: `NetworkError` if a path is being borrowed, since the entries cannot be reached.
    public func insertPath(_ path: consuming Path) throws(NetworkError) -> MultiplexingPathIdentifier {
        var pending: Path? = path
        let identifier = withUnborrowedPaths { (entries: inout MultiplexedPathEntries<Path>) in
            entries.insert(pending.take()!) { (path: inout Path, identifier: MultiplexingPathIdentifier) in
                path.pathIdentifier = identifier
            }
        }
        guard let identifier else { throw NetworkError.posix(EBUSY) }
        return identifier
    }

    public var somePathIdentifier: MultiplexingPathIdentifier? {
        withUnborrowedPaths { $0.firstPathIdentifier } ?? nil
    }

    /// Calls `body` with the identifier of each path in turn, until it returns `false`. There is nothing to visit
    /// while a path is being borrowed.
    ///
    /// The entries are not held while `body` runs, so it can look paths up, remove them or add them: the entries
    /// are reached again for each step, which finds the next path without making a list of them first. A path that
    /// is removed before the iteration reaches it is not visited, and a path added during the iteration is only
    /// visited if it takes the place of a removed one.
    @inline(always)
    func forEachPathIdentifier(_ body: (MultiplexingPathIdentifier) -> Bool) {
        guard let end = withUnborrowedPaths({ (entries: inout MultiplexedPathEntries<Path>) in entries.entryCount })
        else { return }
        var position = 0
        while position < end {
            let next: MultiplexingPathIdentifier?? = withUnborrowedPaths {
                (entries: inout MultiplexedPathEntries<Path>) in
                entries.nextPathIdentifier(from: &position, before: end)
            }
            guard let pathID = next ?? nil else { return }
            if !body(pathID) { return }
        }
    }

    /// Calls `closure` with the identifier of each path in turn. `closure` can look paths up or remove them.
    public func allPathIdentifiers(_ closure: (MultiplexingPathIdentifier) -> Void) {
        forEachPathIdentifier { pathID in
            closure(pathID)
            return true
        }
    }

    /// Lends out each path in turn to read, skipping one that is already being borrowed. The entries are not
    /// held while `closure` runs. Use `applyToAllMutablePaths` to change the paths.
    public func applyToAllPaths(_ closure: (borrowing Path) -> Void) {
        forEachPathIdentifier { pathID in
            _ = withPath(pathID) { (path: inout Path) in closure(path) }
            return true
        }
    }

    /// Lends out each path in turn to change, skipping one that is already being borrowed. The entries are not
    /// held while `closure` runs.
    public func applyToAllMutablePaths(_ closure: (inout Path) -> Void) {
        forEachPathIdentifier { pathID in
            _ = withPath(pathID, closure)
            return true
        }
    }

    public func somePathIsConnected(in eventContext: inout NetworkContext.EventContext) -> Bool {
        var isConnected = false
        forEachPathIdentifier { pathID in
            isConnected =
                withPath(pathID, { (path: inout Path) in path.lower.protocolIsConnected(in: &eventContext) }) == true
            return !isConnected
        }
        return isConnected
    }

    fileprivate func resetPrimaryPath(newPrimary: MultiplexingPathIdentifier) {
        applyToAllMutablePaths { (path: inout Path) in
            path.pathIsPrimary = path.pathIdentifier == newPrimary
        }
    }

    public func handleApplicationEvent(
        event: ApplicationEvent,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        // Don't validate upper, can pass through
        if self.handleApplicationEvent(event, in: &eventContext) == .consumed { return }
        forEachPathIdentifier { pathID in
            if let lower = withPath(pathID, { (path: inout Path) in path.lower }) {
                lower.invokeApplicationEvent(event: event, for: instance, in: &eventContext)
            }
            return true
        }
    }
}

@available(Network 0.1.0, *)
extension ManyToManyProtocolHandler where Flow: Copyable {
    /// A copy of the flow with the given identifier. Only available for flows that can be copied,
    /// which are references to the real flow.
    public func flow(for flowID: MultiplexedFlowIdentifier) -> Flow? {
        withFlow(flowID) { $0 }
    }
}

// MARK: Operations a flow linkage calls on a protocol that stores its flows by value

// A flow stored in the table can only be reached by borrowing it, and the table is exclusively
// accessed for the whole borrow. The operations below each borrow the flow just long enough to
// check the caller or touch the flow's own state, and do anything that looks at the table again
// (connecting, disconnecting, removing the flow) before or after the borrow.
@available(Network 0.1.0, *)
extension ManyToManyProtocolHandler {
    public func attachUpperProtocolToFlow(
        _ flowID: MultiplexedFlowIdentifier,
        _ upperProtocol: Flow.UpperProtocol,
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?
    ) throws(NetworkError) {
        // `attachUpperProtocolToNewFlow` already bound this upper when it created the flow, so
        // seeing the same one again is the expected second leg of the attach, not a conflict.
        // A *different* upper is still rejected.
        let bound = withFlow(flowID) { (flow: inout Flow) -> Bool in
            guard flow.upper.isDetached || flow.upper == upperProtocol else { return false }
            flow.upper = upperProtocol
            return true
        }
        guard let bound else { throw NetworkError.posix(ENOENT) }
        guard bound else { throw NetworkError.posix(EALREADY) }

        do {
            try setup(flow: flowID, remote: remote, local: local, parameters: parameters, path: path)
        } catch let error {
            withFlow(flowID) { (flow: inout Flow) in
                flow.upper = .init()
            }
            throw error
        }
    }

    /// Whether `instance` is the upper protocol attached to the flow.
    fileprivate func flowAcceptsCall(
        _ flowID: MultiplexedFlowIdentifier,
        from instance: InstanceIdentifier,
        _ label: String
    ) -> Bool {
        withFlow(flowID) { (flow: inout Flow) -> Bool in
            do throws(ProtocolInstanceError) {
                try flow.validate(upper: instance, label)
                return true
            } catch {
                return false
            }
        } ?? false
    }

    public func connectFlow(
        _ flowID: MultiplexedFlowIdentifier,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        guard flowAcceptsCall(flowID, from: instance, "connect") else { return }
        guard let flowInstance = instanceIdentifier(ofFlow: flowID) else { return }
        if isConnected(in: &eventContext) {
            if flowInstance.canCallConnect(requested: true, in: &eventContext) {
                connect(flow: flowID, in: &eventContext)
            }
        } else {
            flowInstance.connectRequested(in: &eventContext)
            connectInternal(in: &eventContext)
        }
        // Hand over anything buffered while this flow had no upper protocol. This runs after
        // connecting so the connected event is delivered first, matching the ordering the
        // non-detached path in `deliverConnectedEvent` produces.
        withFlow(flowID) { (flow: inout Flow) in
            flow.drainQueuedEventsForUpperProtocol(in: &eventContext)
        }
    }

    public func disconnectFlow(
        _ flowID: MultiplexedFlowIdentifier,
        error: NetworkError?,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        guard flowAcceptsCall(flowID, from: instance, "disconnect") else { return }
        guard let flowInstance = instanceIdentifier(ofFlow: flowID) else { return }
        if flowInstance.canCallDisconnect(in: &eventContext) {
            disconnect(flow: flowID, error: error, in: &eventContext)
        }
    }

    public func handleApplicationEventForFlow(
        _ flowID: MultiplexedFlowIdentifier,
        event: ApplicationEvent,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        // Don't validate upper, can pass through
        if handleApplicationEvent(flow: flowID, event: event, in: &eventContext) == .consumed { return }
        forEachPathIdentifier { pathID in
            if let lower = withPath(pathID, { (path: inout Path) in path.lower }) {
                lower.invokeApplicationEvent(event: event, for: instance, in: &eventContext)
            }
            return true
        }
    }

    /// Detaches the upper protocol from a flow and releases the flow.
    public func detachFlow(
        _ flowID: MultiplexedFlowIdentifier,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) {
        // First the flow itself: it checks the caller and releases whatever it holds.
        let tornDown = withFlow(flowID) { (flow: inout Flow) -> Bool in
            do throws(ProtocolInstanceError) {
                try flow.validate(upper: instance, "detach")
            } catch {
                return false
            }
            flow.teardown(in: &eventContext)
            return true
        }
        guard tornDown == true else { throw NetworkError.posix(EINVAL) }

        // Then the protocol's view of the flow, which looks at the flow and so cannot happen
        // while it is borrowed.
        teardown(flow: flowID, in: &eventContext)

        // Finally release the flow. Once it is out of the table nothing else can reach it.
        if var flow = removeFlow(flowID) {
            flow.upper = .init()
            flow.identifier.discardPendingEventsForUpperProtocol(in: &eventContext)
            flow.upperReceiveQueue.finalizeAllFramesAsFailed()
            flow.upperSendQueue.finalizeAllFramesAsFailed()
            flow.unregisterEventManager(in: &eventContext)
        }
        var parent = self
        parent.teardownIfPossible(in: &eventContext)
    }
}

@available(Network 0.1.0, *)
extension ManyToManyApplicationDatagramProtocol where Flow: AutomaticUpperDatagramProcessing {
    public func receiveDatagrams(
        flow flowID: MultiplexedFlowIdentifier,
        maximumDatagramCount: Int,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) -> FrameArray? {
        let result = try withFlow(flowID) { (flow: inout Flow) throws(NetworkError) -> FrameArray? in
            try flow.receiveDatagrams(maximumDatagramCount: maximumDatagramCount, for: instance, in: &eventContext)
        }
        switch consume result {
        case .some(let datagrams): return datagrams
        case .none: return nil
        }
    }

    public func getDatagramsToSend(
        flow flowID: MultiplexedFlowIdentifier,
        maximumDatagramCount: Int,
        minimumDatagramSize: Int,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) -> FrameArray? {
        let result = try withFlow(flowID) { (flow: inout Flow) throws(NetworkError) -> FrameArray? in
            try flow.getDatagramsToSend(
                maximumDatagramCount: maximumDatagramCount,
                minimumDatagramSize: minimumDatagramSize,
                for: instance,
                in: &eventContext
            )
        }
        switch consume result {
        case .some(let datagrams): return datagrams
        case .none: return nil
        }
    }

    /// Queues datagrams from the upper protocol on a flow, then asks the protocol to service them.
    ///
    /// Servicing waits until the flow is no longer borrowed, because the protocol looks the flow up
    /// again to take the datagrams.
    public func sendDatagrams(
        flow flowID: MultiplexedFlowIdentifier,
        _ datagrams: consuming FrameArray,
        from instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) {
        var pendingData: FrameArray? = datagrams
        do throws(NetworkError) {
            let queued: Void? = try withFlow(flowID) { (flow: inout Flow) throws(NetworkError) in
                do { try flow.validate(upper: instance, #function) } catch { throw NetworkError.posix(EINVAL) }
                guard flow.isConnected(in: &eventContext) else { throw NetworkError.posix(ENOTCONN) }
                flow.upperSendQueue.add(frames: pendingData.take()!)
            }
            guard queued != nil else { throw NetworkError.posix(ENOTCONN) }
        } catch {
            pendingData?.finalizeAllFramesAsFailed()
            throw error
        }
        serviceDatagramsToSend(flow: flowID, in: &eventContext)
    }
}

@available(Network 0.1.0, *)
extension HomogeneousManyToManyProtocolHandler {

    public mutating func performInitialSetupIfNeeded(
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?
    ) throws(NetworkError) {
        guard hasNoUpperLinkages else {
            // Already set up
            return
        }

        #if !NETWORK_EMBEDDED
        if let parameters, let options = getOptions(from: parameters, for: .allFlows) {
            self.log.logPrefix = options.logIDString ?? ""
        }
        #endif

        try self.setup(remote: remote, local: local, parameters: parameters, path: path)
    }

    public mutating func attachUpperProtocol(
        _ upperProtocol: UpperProtocol,
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?
    ) throws(NetworkError) {
        guard inboundFlowLinkage.isDetached else {
            throw NetworkError.posix(EALREADY)
        }

        try performInitialSetupIfNeeded(remote: remote, local: local, parameters: parameters, path: path)

        self.inboundFlowLinkage = upperProtocol
    }

    public mutating func attachUpperProtocolToNewFlow(
        _ upperProtocol: Flow.UpperProtocol,
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?
    ) throws(NetworkError) -> Flow.UpperProtocol.PairedLowerLinkage where Flow.ParentProtocol == Self {
        try performInitialSetupIfNeeded(remote: remote, local: local, parameters: parameters, path: path)

        var newFlow = Flow(parent: self, inbound: false)
        newFlow.log.logPrefix = self.log.logPrefix
        newFlow.upper = upperProtocol
        let lowerLinkage = newFlow.asLowerLinkage()
        insertFlow(newFlow, for: newFlow.flowIdentifier)

        return lowerLinkage
    }

    public mutating func attachUpperProtocolToExistingFlow(
        _ upperProtocol: Flow.UpperProtocol,
        existingFlowInstance: InstanceIdentifier
    ) throws(NetworkError) -> Flow.UpperProtocol.PairedLowerLinkage {
        let flowID = MultiplexedFlowIdentifier(inboundInstance: existingFlowInstance)
        guard
            let lowerLinkage = withFlow(
                flowID,
                { (existingFlow: inout Flow) in
                    existingFlow.upper = upperProtocol
                    return existingFlow.asLowerLinkage()
                }
            )
        else {
            throw NetworkError.posix(ENOENT)
        }
        return lowerLinkage
    }

    public func validate(
        inbound inboundProtocol: InstanceIdentifier,
        _ label: String
    ) throws(ProtocolInstanceError) {
        #if DEBUG
        guard inboundProtocol == inboundFlowLinkage.identifier else {
            Logger.proto.fault("Received \'\(label)\' from incorrect inbound flow protocol")
            throw ProtocolInstanceError.invalidNewFlowLinkage
        }
        #endif
    }

    fileprivate var hasNoUpperLinkages: Bool {
        hasNoFlows && inboundFlowLinkage.isDetached
    }

    public var isFullyDetached: Bool { hasNoUpperLinkages }

    public mutating func teardownIfPossible(in eventContext: inout NetworkContext.EventContext) {
        guard hasNoUpperLinkages else {
            // Still has some flow
            return
        }
        teardown(in: &eventContext)
        destroyAllPaths(in: &eventContext)
        unregisterEventManager(in: &eventContext)
    }

    public mutating func detach(
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) {
        do { try validate(inbound: instance, #function) } catch { throw NetworkError.posix(EINVAL) }
        inboundFlowLinkage = .init()
        teardownIfPossible(in: &eventContext)
    }

    #if !NETWORK_EMBEDDED
    public func getOptions<T>(from parameters: Parameters, for flowID: MultiplexedFlowIdentifier) -> ProtocolOptions<T>?
    {
        if case .allFlows = flowID {
            if let options: ProtocolOptions<T> = parameters.protocolOptions(for: identifier) {
                return options
            }
            if let someFlow = someFlowInstanceIdentifier {
                return parameters.protocolOptions(for: someFlow)
            }
            return nil
        }
        if let flowInstance = instanceIdentifier(ofFlow: flowID) {
            if let options: ProtocolOptions<T> = parameters.protocolOptions(for: flowInstance) {
                return options
            }
        }
        return parameters.protocolOptions(for: identifier)
    }
    public func getOptions(
        from parameters: Parameters,
        for flowID: MultiplexedFlowIdentifier
    ) -> AbstractProtocolOptions? {
        if case .allFlows = flowID {
            if let options = parameters.protocolOptions(for: identifier) {
                return options
            }
            if let someFlow = someFlowInstanceIdentifier {
                return parameters.protocolOptions(for: someFlow)
            }
            return nil
        }
        if let flowInstance = instanceIdentifier(ofFlow: flowID) {
            if let options = parameters.protocolOptions(for: flowInstance) {
                return options
            }
        }
        return parameters.protocolOptions(for: identifier)
    }
    #endif
}

@available(Network 0.1.0, *)
extension HeterogeneousManyToManyProtocolHandler {
    fileprivate var hasNoUpperLinkages: Bool {
        hasNoFlows && hasNoSecondaryFlows && inboundFlowLinkage.isDetached
            && secondaryInboundFlowLinkage.isDetached
    }

    public var isFullyDetached: Bool { hasNoUpperLinkages }

    public mutating func teardownIfPossible(in eventContext: inout NetworkContext.EventContext) {
        guard hasNoUpperLinkages else {
            // Still has some flow
            return
        }
        teardown(in: &eventContext)
        destroyAllPaths(in: &eventContext)
        unregisterEventManager(in: &eventContext)
    }

    public mutating func detach(
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) {
        do { try validate(inbound: instance, #function) } catch { throw NetworkError.posix(EINVAL) }
        if instance == secondaryInboundFlowLinkage.identifier {
            secondaryInboundFlowLinkage = .init()
        } else {
            inboundFlowLinkage = .init()
        }
        teardownIfPossible(in: &eventContext)
    }

    public func validate(
        inbound inboundProtocol: InstanceIdentifier,
        _ label: String
    ) throws(ProtocolInstanceError) {
        #if DEBUG
        guard
            inboundProtocol == inboundFlowLinkage.identifier
                || inboundProtocol == secondaryInboundFlowLinkage.identifier
        else {
            Logger.proto.fault("Received \'\(label)\' from incorrect inbound flow protocol")
            throw ProtocolInstanceError.invalidNewFlowLinkage
        }
        #endif
    }
}

@available(Network 0.1.0, *)
extension HeterogeneousManyToManyProtocolHandler {
    public mutating func performInitialSetupIfNeeded(
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?
    ) throws(NetworkError) {
        guard hasNoUpperLinkages else {
            // Already set up
            return
        }

        #if !NETWORK_EMBEDDED
        if let parameters, let options = getOptions(from: parameters, for: .allFlows) {
            self.log.logPrefix = options.logIDString ?? ""
        }
        #endif

        try self.setup(remote: remote, local: local, parameters: parameters, path: path)
    }

    public mutating func attachUpperProtocol(
        _ upperProtocol: UpperProtocol,
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?
    ) throws(NetworkError) {
        guard inboundFlowLinkage.isDetached else {
            throw NetworkError.posix(EALREADY)
        }

        try performInitialSetupIfNeeded(remote: remote, local: local, parameters: parameters, path: path)

        self.inboundFlowLinkage = upperProtocol
    }

    public mutating func attachUpperProtocol(
        _ upperProtocol: SecondaryUpperProtocol,
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?
    ) throws(NetworkError) {
        guard secondaryInboundFlowLinkage.isDetached else {
            throw NetworkError.posix(EALREADY)
        }

        try performInitialSetupIfNeeded(remote: remote, local: local, parameters: parameters, path: path)

        self.secondaryInboundFlowLinkage = upperProtocol
    }

    public mutating func attachUpperProtocolToNewFlow(
        _ upperProtocol: Flow.UpperProtocol,
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?
    ) throws(NetworkError) -> Flow.UpperProtocol.PairedLowerLinkage where Flow.ParentProtocol == Self {
        try performInitialSetupIfNeeded(remote: remote, local: local, parameters: parameters, path: path)

        var newFlow = Flow(parent: self, inbound: false)
        newFlow.log.logPrefix = self.log.logPrefix
        newFlow.upper = upperProtocol
        let lowerLinkage = newFlow.asLowerLinkage()
        insertFlow(newFlow, for: newFlow.flowIdentifier)

        return lowerLinkage
    }

    public mutating func attachUpperProtocolToNewFlow(
        _ upperProtocol: SecondaryFlow.UpperProtocol,
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?
    ) throws(NetworkError) -> SecondaryFlow.UpperProtocol.PairedLowerLinkage
    where SecondaryFlow.ParentProtocol == Self {
        try performInitialSetupIfNeeded(remote: remote, local: local, parameters: parameters, path: path)

        var newFlow = SecondaryFlow(parent: self, inbound: false)
        newFlow.log.logPrefix = self.log.logPrefix
        newFlow.upper = upperProtocol
        let lowerLinkage = newFlow.asLowerLinkage()
        insertSecondaryFlow(newFlow, for: newFlow.flowIdentifier)

        return lowerLinkage
    }

    public mutating func attachUpperProtocolToExistingFlow(
        _ upperProtocol: Flow.UpperProtocol,
        existingFlowInstance: InstanceIdentifier
    ) throws(NetworkError) -> Flow.UpperProtocol.PairedLowerLinkage {
        let flowID = MultiplexedFlowIdentifier(inboundInstance: existingFlowInstance)
        guard
            let lowerLinkage = withFlow(
                flowID,
                { (existingFlow: inout Flow) in
                    existingFlow.upper = upperProtocol
                    return existingFlow.asLowerLinkage()
                }
            )
        else {
            throw NetworkError.posix(ENOENT)
        }
        return lowerLinkage
    }

    public mutating func attachUpperProtocolToExistingFlow(
        _ upperProtocol: SecondaryFlow.UpperProtocol,
        existingFlowInstance: InstanceIdentifier
    ) throws(NetworkError) -> SecondaryFlow.UpperProtocol.PairedLowerLinkage {
        let flowID = MultiplexedFlowIdentifier(inboundInstance: existingFlowInstance)
        guard
            let lowerLinkage = withSecondaryFlow(
                flowID,
                { (existingFlow: inout SecondaryFlow) in
                    existingFlow.upper = upperProtocol
                    return existingFlow.asLowerLinkage()
                }
            )
        else {
            throw NetworkError.posix(ENOENT)
        }
        return lowerLinkage
    }

    public mutating func addInboundSecondaryFlow(
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) -> MultiplexedFlowIdentifier
    where
        SecondaryFlow.ParentProtocol == Self,
        SecondaryUpperProtocol.DataLinkage.PairedUpperLinkage == SecondaryFlow.UpperProtocol,
        SecondaryUpperProtocol.DataLinkage == SecondaryFlow.UpperProtocol.PairedLowerLinkage
    {

        let newFlow = SecondaryFlow(parent: self, inbound: true, in: &eventContext)
        let newFlowIdentifier = newFlow.flowIdentifier
        let newFlowInstance = newFlow.identifier
        insertSecondaryFlow(newFlow, for: newFlowIdentifier)
        deliverNewInboundFlowEvent(newFlowInstance, flowMetadata: nil, in: &eventContext)

        return newFlowIdentifier
    }

    public func deliverNewInboundSecondaryFlowEvent(
        _ flowInstance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        secondaryInboundFlowLinkage.deliverNewInboundFlowEvent(
            flowInstance: flowInstance,
            flowMetadata: nil,
            from: identifier,
            in: &eventContext
        )
    }

    /// Lends out the secondary flow with the given identifier, or returns `nil` if there is none.
    ///
    /// The secondary flow table is exclusively accessed while `body` runs, so `body` must not reach
    /// the table again.
    public func withSecondaryFlow<R: ~Copyable, E: Error>(
        _ flowID: MultiplexedFlowIdentifier,
        _ body: (inout SecondaryFlow) throws(E) -> R
    ) throws(E) -> R? {
        try withMultiplexedSecondaryFlows { (table: inout MultiplexedFlowTable<SecondaryFlow>) throws(E) -> R? in
            try table.withFlow(flowID, body)
        }
    }

    public func hasSecondaryFlow(_ flowID: MultiplexedFlowIdentifier) -> Bool {
        withMultiplexedSecondaryFlows { $0.contains(flowID) }
    }

    public var hasNoSecondaryFlows: Bool {
        withMultiplexedSecondaryFlows { $0.isEmpty }
    }

    /// Removes the secondary flow from the table and hands it to the caller.
    public func removeSecondaryFlow(_ flowID: MultiplexedFlowIdentifier) -> SecondaryFlow? {
        withMultiplexedSecondaryFlows { $0.remove(flowID) }
    }

    /// The event identifier of the secondary flow with the given identifier, if there is one.
    public func secondaryInstanceIdentifier(ofFlow flowID: MultiplexedFlowIdentifier) -> InstanceIdentifier? {
        withSecondaryFlow(flowID) { $0.identifier }
    }

    public var someSecondaryFlowIdentifier: MultiplexedFlowIdentifier? {
        withMultiplexedSecondaryFlows { $0.firstFlowIdentifier }
    }

    public var someSecondaryFlowInstanceIdentifier: InstanceIdentifier? {
        guard let flowID = someSecondaryFlowIdentifier else { return nil }
        return secondaryInstanceIdentifier(ofFlow: flowID)
    }

    /// The identifier of the first secondary flow `closure` accepts. The secondary flow table is
    /// exclusively accessed for the whole search, so `closure` must not reach it again.
    public func findSecondaryFlow(where closure: (_ flow: inout SecondaryFlow) -> Bool) -> MultiplexedFlowIdentifier? {
        withMultiplexedSecondaryFlows { $0.firstFlowIdentifier(where: closure) }
    }

    /// The same for the secondary flows.
    public func allSecondaryFlowIdentifiers(_ closure: (MultiplexedFlowIdentifier) -> Void) {
        var position = 0
        while let flowID = withMultiplexedSecondaryFlows({ $0.nextFlowIdentifier(from: &position) }) {
            closure(flowID)
        }
    }

    /// Lends out each secondary flow in turn. The secondary flow table is exclusively accessed for
    /// the whole walk, so `closure` must not reach it again.
    public func applyToAllSecondaryFlows(_ closure: (inout SecondaryFlow) -> Void) {
        withMultiplexedSecondaryFlows { $0.forEachFlow(closure) }
    }

    #if !NETWORK_NO_SWIFT_QUIC
    public func quicOptions(
        from parameters: Parameters,
        for flowID: MultiplexedFlowIdentifier
    ) -> ProtocolOptions<QUICProtocol>? {
        if case .allFlows = flowID {
            if let options = parameters.quicOptions(for: identifier) {
                return options
            }
            if let someFlow = someFlowInstanceIdentifier {
                return parameters.quicOptions(for: someFlow)
            }
            if let someFlow = someSecondaryFlowInstanceIdentifier {
                return parameters.quicOptions(for: someFlow)
            }
            return nil
        }
        if let flowInstance = instanceIdentifier(ofFlow: flowID) {
            if let options = parameters.quicOptions(for: flowInstance) {
                return options
            }
        }
        if let flowInstance = secondaryInstanceIdentifier(ofFlow: flowID) {
            if let options = parameters.quicOptions(for: flowInstance) {
                return options
            }
        }
        return parameters.quicOptions(for: identifier)
    }

    /// Whether the QUIC options this protocol takes sit above the transport, as they do for QUIC carried inside
    /// another protocol.
    public func quicIsApplicationProtocol(in parameters: Parameters) -> Bool {
        var instances = [identifier]
        if let someFlow = someFlowInstanceIdentifier {
            instances.append(someFlow)
        }
        if let someFlow = someSecondaryFlowInstanceIdentifier {
            instances.append(someFlow)
        }
        for instance in instances {
            if let applicationProtocol = parameters.applicationOptions(for: instance),
                case .quic = applicationProtocol
            {
                return true
            }
            if parameters.quicOptions(for: instance) != nil {
                return false
            }
        }
        return false
    }
    #endif

    #if !NETWORK_EMBEDDED
    public func getOptions<T>(from parameters: Parameters, for flowID: MultiplexedFlowIdentifier) -> ProtocolOptions<T>?
    {
        if case .allFlows = flowID {
            if let options: ProtocolOptions<T> = parameters.protocolOptions(for: identifier) {
                return options
            }
            if let someFlow = someFlowInstanceIdentifier {
                return parameters.protocolOptions(for: someFlow)
            }
            if let someFlow = someSecondaryFlowInstanceIdentifier {
                return parameters.protocolOptions(for: someFlow)
            }
            return nil
        }
        if let flowInstance = instanceIdentifier(ofFlow: flowID) {
            if let options: ProtocolOptions<T> = parameters.protocolOptions(for: flowInstance) {
                return options
            }
        }
        if let flowInstance = secondaryInstanceIdentifier(ofFlow: flowID) {
            if let options: ProtocolOptions<T> = parameters.protocolOptions(for: flowInstance) {
                return options
            }
        }
        return parameters.protocolOptions(for: identifier)
    }
    public func getOptions(
        from parameters: Parameters,
        for flowID: MultiplexedFlowIdentifier
    ) -> AbstractProtocolOptions? {
        if case .allFlows = flowID {
            if let options = parameters.protocolOptions(for: identifier) {
                return options
            }
            if let someFlow = someFlowInstanceIdentifier {
                return parameters.protocolOptions(for: someFlow)
            }
            if let someFlow = someSecondaryFlowInstanceIdentifier {
                return parameters.protocolOptions(for: someFlow)
            }
            return nil
        }
        if let flowInstance = instanceIdentifier(ofFlow: flowID) {
            if let options = parameters.protocolOptions(for: flowInstance) {
                return options
            }
        }
        if let flowInstance = secondaryInstanceIdentifier(ofFlow: flowID) {
            if let options = parameters.protocolOptions(for: flowInstance) {
                return options
            }
        }
        return parameters.protocolOptions(for: identifier)
    }
    #endif
}

@available(Network 0.1.0, *)
extension MultiplexedFlow where Self: ~Copyable {
    public var parentAnnouncesHandshake: Bool { false }

    internal func validate(
        upper upperProtocol: InstanceIdentifier,
        _ label: String
    ) throws(ProtocolInstanceError) {
        #if DEBUG
        guard upperProtocol == upper.identifier else {
            if !upper.isDetached {
                Logger.proto.fault("Received \'\(label)\' from incorrect upper protocol")
            }
            throw ProtocolInstanceError.invalidUpperProtocol
        }
        #endif
    }

    public var context: NetworkContext { parentProtocol.context }

    /// Empty by default; a flow with per-flow cleanup overrides this.
    public mutating func teardown(in eventContext: inout NetworkContext.EventContext) {}

    public mutating func attachUpperProtocol(
        _ upperProtocol: UpperProtocol,
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?
    ) throws(NetworkError) {
        // `attachUpperProtocolToNewFlow` already bound this upper when it created the flow, so
        // seeing the same one again is the expected second leg of the attach, not a conflict.
        // A *different* upper is still rejected.
        guard upper.isDetached || upper == upperProtocol else {
            throw NetworkError.posix(EALREADY)
        }
        upper = upperProtocol

        do {
            try parentProtocol.setup(
                flow: flowIdentifier,
                remote: remote,
                local: local,
                parameters: parameters,
                path: path
            )
        } catch let error {
            upper = .init()
            throw error
        }
    }

    public mutating func detach(
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) {
        // Only here to satisfy `LowerProtocolHandler`. A flow lives inside its protocol's flow table and is
        // only reachable by borrowing it from there, so it cannot remove itself from that table. Detaching
        // goes through the protocol, which holds the table: see `detachFlow(_:for:in:)`.
        assertionFailure("Flows are detached through their protocol, not directly")
        throw NetworkError.posix(EINVAL)
    }

    public func connect(for instance: InstanceIdentifier, in eventContext: inout NetworkContext.EventContext) {
        do { try validate(upper: instance, #function) } catch { return }
        if parentProtocol.isConnected(in: &eventContext) {
            if canCallConnect(requested: true, in: &eventContext) {
                parentProtocol.connect(flow: flowIdentifier, in: &eventContext)
            }
        } else {
            connectRequested(in: &eventContext)
            parentProtocol.connectInternal(in: &eventContext)
        }
        // Hand over anything buffered while this flow had no upper protocol. This runs after
        // connecting so the connected event is delivered first, matching the ordering the
        // non-detached path in `deliverConnectedEvent` produces.
        drainQueuedEventsForUpperProtocol(in: &eventContext)
    }

    public func disconnect(
        error: NetworkError?,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        do { try validate(upper: instance, #function) } catch { return }
        if canCallDisconnect(in: &eventContext) {
            parentProtocol.disconnect(flow: flowIdentifier, error: error, in: &eventContext)
        }
    }

    public func handleApplicationEvent(
        event: ApplicationEvent,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        // Don't validate upper, can pass through
        if parentProtocol.handleApplicationEvent(flow: flowIdentifier, event: event, in: &eventContext) == .consumed {
            return
        }
        parentProtocol.forEachPathIdentifier { pathID in
            if let lower = parentProtocol.withPath(pathID, { (path: inout ParentProtocol.Path) in path.lower }) {
                lower.invokeApplicationEvent(event: event, for: instance, in: &eventContext)
            }
            return true
        }
    }

    public func getMetadata<P>(
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) -> ProtocolMetadata<P>? where P: NetworkProtocol {
        do { try validate(upper: instance, #function) } catch { return nil }
        return parentProtocol.getMetadata(flow: flowIdentifier)
    }

    public func getMetrics(
        requestedNetworkMetric: RequestedNetworkMetrics,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) -> NetworkMetrics? {
        do { try validate(upper: instance, #function) } catch { return nil }
        return parentProtocol.getMetrics(flow: flowIdentifier, requestedNetworkMetric: requestedNetworkMetric)
    }

    fileprivate func deliverConnectedEvent() {
        fromExternal { eventContext in
            deliverConnectedEvent(in: &eventContext)
        }
    }

    /// Hands over events that were buffered before this flow had an upper protocol.
    ///
    /// A buffered event carries its payload but no delivery block, because the upper was unknown
    /// when it was queued. Supply blocks that route to the now-attached upper linkage.
    ///
    /// Flows whose upper linkage can deliver more event kinds (unidirectional aborts, say)
    /// override this to route those too.
    public func drainQueuedEventsForUpperProtocol(in eventContext: inout NetworkContext.EventContext) {
        let selfIdentifier = self.identifier
        guard selfIdentifier.hasQueuedEventsForUpperProtocol(in: &eventContext) else { return }
        let upperProtocol = upper
        selfIdentifier.reassignQueuedPendingEventsForUpperProtocol(
            to: upperProtocol.identifier,
            in: &eventContext,
            block: { eventContext, from in
                upperProtocol.handleConnectedEvent(for: from, in: &eventContext)
            },
            errorBlock: { eventContext, from, error in
                upperProtocol.handleDisconnectedEvent(error: error, for: from, in: &eventContext)
            },
            newInboundFlowBlock: { _, _, _, _ in },
            networkProtocolEventBlock: { eventContext, from, event in
                upperProtocol.handleNetworkProtocolEvent(event: event, for: from, in: &eventContext)
            },
            // A plain data linkage has no unidirectional aborts to deliver.
            inboundAbortedBlock: { _, _, _ in },
            outboundAbortedBlock: { _, _, _ in }
        )
    }

    func deliverHandshakeComplete(in eventContext: inout NetworkContext.EventContext) {
        guard let report = parentProtocol.protocolEstablishmentReport else { return }
        let handshakeEvent = NetworkProtocolEvent.handshakeComplete(report.tagged(.instance(parentProtocol.identifier)))
        if upper.isDetached {
            let selfInstance = self.identifier
            selfInstance.enqueuePendingEventForUpperProtocol(
                event: .networkProtocolEvent(selfInstance, upper.identifier, event: handshakeEvent, { _, _, _ in }),
                in: &eventContext
            )
        } else {
            upper.deliverNetworkProtocolEvent(
                originalInstance: self.identifier,
                selfInstance: self.identifier,
                event: handshakeEvent,
                in: &eventContext
            )
        }
    }

    func deliverConnectedEvent(in eventContext: inout NetworkContext.EventContext) {
        if upper.isDetached {
            // Enqueue pending event instead of delivering immediately.
            // Inbound multiplexed flows may get attached after creation.
            let selfInstance = self.identifier
            selfInstance.enqueuePendingEventForUpperProtocol(
                event: .connected(
                    selfInstance,
                    upper.identifier,
                    { _, _ in

                    }
                ),
                in: &eventContext
            )
        } else {
            // Deliver connected event *followed by* any events which were buffered while detached
            upper.deliverConnectedEvent(from: self.identifier, in: &eventContext)
            drainQueuedEventsForUpperProtocol(in: &eventContext)
        }
    }

    fileprivate func deliverDisconnectedEvent(error: NetworkError?) {
        fromExternal { eventContext in
            deliverDisconnectedEvent(error: error, in: &eventContext)
        }
    }

    func deliverDisconnectedEvent(error: NetworkError?, in eventContext: inout NetworkContext.EventContext) {
        if upper.isDetached {
            // Enqueue pending event instead of delivering immediately.
            // Inbound multiplexed flows may get attached after creation.
            let selfInstance = self.identifier
            selfInstance.enqueuePendingEventForUpperProtocol(
                event: .disconnected(
                    selfInstance,
                    upper.identifier,
                    error: error,
                    { _, _, _ in

                    }
                ),
                in: &eventContext
            )
        } else {
            upper.deliverDisconnectedEvent(error: error, from: self.identifier, in: &eventContext)
        }
    }

    #if !NETWORK_EMBEDDED
    public func getOptions<T>(from parameters: Parameters) -> ProtocolOptions<T>? {
        parameters.protocolOptions(for: identifier)
    }
    public func getOptions(from parameters: Parameters) -> AbstractProtocolOptions? {
        parameters.protocolOptions(for: identifier)
    }
    #endif
}

@available(Network 0.1.0, *)
extension MultiplexedFlow where ParentProtocol: HeterogeneousManyToManyProtocolHandler, Self: ~Copyable {
    public mutating func detach(
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) {
        // A flow lives inside its protocol's flow table and is only reachable by borrowing it from there.
        // Detaching goes through the protocol, which holds the table: see `detachFlow(_:for:in:)`.
        assertionFailure("Flows are detached through their protocol, not directly")
        throw NetworkError.posix(EINVAL)
    }
}

@available(Network 0.1.0, *)
extension MultiplexedDatapathFlow where Self: AutomaticUpperStreamProcessing, Self: ~Copyable {
    public mutating func receiveStreamData(
        minimumBytes: Int,
        maximumBytes: Int,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) -> FrameArray? {
        do { try validate(upper: instance, #function) } catch { throw NetworkError.posix(EINVAL) }
        return try receiveStreamData(minimumBytes: minimumBytes, maximumBytes: maximumBytes, in: &eventContext)
    }

    public func getOutboundStreamDataRoomAvailable(
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) -> Int {
        do { try validate(upper: instance, #function) } catch { throw NetworkError.posix(EINVAL) }
        guard isConnected(in: &eventContext) else { throw NetworkError.posix(ENOTCONN) }
        return try getOutboundStreamDataRoomAvailable(in: &eventContext)
    }

    public mutating func sendStreamData(
        _ streamData: consuming FrameArray,
        from instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) {
        do { try validate(upper: instance, #function) } catch {
            streamData.finalizeAllFramesAsFailed()
            throw NetworkError.posix(EINVAL)
        }
        guard isConnected(in: &eventContext) else {
            streamData.finalizeAllFramesAsFailed()
            throw NetworkError.posix(ENOTCONN)
        }
        try sendStreamData(streamData, in: &eventContext)
    }
}

@available(Network 0.1.0, *)
extension MultiplexedDatapathFlow
where Self: AutomaticUpperStreamProcessing, Self: OutboundStreamEarlyDataHandler, Self: ~Copyable {
    public mutating func sendEarlyStreamData(
        _ streamData: consuming FrameArray,
        from instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) {
        do { try validate(upper: instance, #function) } catch {
            streamData.finalizeAllFramesAsFailed()
            throw NetworkError.posix(EINVAL)
        }
        try sendEarlyStreamData(streamData, in: &eventContext)
    }
}

@available(Network 0.1.0, *)
extension ManyToManyApplicationStreamProtocol where Flow: AutomaticUpperStreamProcessing, Flow: Copyable {
    // Access the upperSendQueue directly from a flow that is a reference
    public func accessStreamDataToSend(stream: Flow, _ body: (inout FrameArray) -> Void) {
        var flow = stream
        body(&flow.upperSendQueue)
    }
}

@available(Network 0.1.0, *)
extension ManyToManyApplicationStreamProtocol where Flow: AutomaticUpperStreamProcessing {
    public func accessStreamDataToSend(flow flowID: MultiplexedFlowIdentifier, _ body: (inout FrameArray) -> Void) {
        withFlow(flowID) { (flow: inout Flow) in
            body(&flow.upperSendQueue)
        }
    }

    // Access the upperSendQueue directly from the flow
    public func accessStreamDataToSend(stream: inout Flow, _ body: (inout FrameArray) -> Void) {
        body(&stream.upperSendQueue)
    }

    public func blockSending(flow flowID: MultiplexedFlowIdentifier) {
        withFlow(flowID) { (flow: inout Flow) in
            flow.blockUpperSendQueue = true
        }
    }

    public func unblockSending(
        flow flowID: MultiplexedFlowIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        withFlow(flowID) { (flow: inout Flow) in
            flow.blockUpperSendQueue = false
            flow.upper.deliverOutboundRoomAvailableEvent(from: flow.identifier, in: &eventContext)
        }
    }

    public func enqueueInboundStreamData(
        flow flowID: MultiplexedFlowIdentifier,
        streamData: consuming FrameArray
    ) throws(NetworkError) {
        guard hasFlow(flowID) else {
            streamData.finalizeAllFramesAsFailed()
            throw NetworkError.posix(EINVAL)
        }
        var pendingData: FrameArray? = streamData
        try withFlow(flowID) { (flow: inout Flow) throws(NetworkError) in
            try flow.addToUpperReceiveQueue(pendingData.take()!)
        }
    }

    public func deliverEnqueuedInboundStreamData(
        flow flowID: MultiplexedFlowIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) {
        guard
            withFlow(
                flowID,
                { (flow: inout Flow) in
                    flow.serviceUpperReceiveQueue(in: &eventContext)
                }
            ) != nil
        else { throw NetworkError.posix(EINVAL) }
    }
    // Enqueue and delivery the stream data all in one shot
    public func deliverInboundStreamData(
        flow flowID: MultiplexedFlowIdentifier,
        streamData: consuming FrameArray,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) {
        guard hasFlow(flowID) else {
            streamData.finalizeAllFramesAsFailed()
            throw NetworkError.posix(EINVAL)
        }
        var pendingData: FrameArray? = streamData
        try withFlow(flowID) { (flow: inout Flow) throws(NetworkError) in
            try deliverInboundStreamData(flow: &flow, streamData: pendingData.take()!, in: &eventContext)
        }
    }

    // Enqueue and deliver the stream data directly to the flow
    public func deliverInboundStreamData(
        flow existingFlow: inout Flow,
        streamData: consuming FrameArray,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) {
        try existingFlow.addToUpperReceiveQueue(streamData)
        existingFlow.serviceUpperReceiveQueue(in: &eventContext)
    }
}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public struct MultiplexedStreamFlow<
    ParentProtocol: ManyToManyApplicationStreamProtocol,
    LinkageType: InboundStreamLinkage
>: ~Copyable, MultiplexedDatapathFlow {
    public typealias ParentProtocol = ParentProtocol
    public typealias UpperProtocol = LinkageType

    public var parentProtocol: ParentProtocol
    public var upper = UpperProtocol()
    public var eventManager = ProtocolEventManager()

    public var upperSendQueue = FrameArray()
    public var upperReceiveQueue = FrameArray()
    public var maximumStreamDataSize: Int = Int.max

    public var log = NetworkLoggerState()

    public let flowIdentifier: MultiplexedFlowIdentifier

    public var identifier: InstanceIdentifier

    public var blockUpperSendQueue: Bool = false

    public init(parent: ParentProtocol, inbound: Bool) {
        self.parentProtocol = parent
        identifier = .init(context: parent.context, eventManager: &self.eventManager)
        identifier.setParentInstance(parent.identifier)

        if inbound {
            flowIdentifier = .init(inboundInstance: identifier)
        } else {
            flowIdentifier = .init(identifier)
        }
    }

    public init(parent: ParentProtocol, inbound: Bool, in eventContext: inout NetworkContext.EventContext) {
        self.parentProtocol = parent
        identifier = .init(eventManager: &self.eventManager, in: &eventContext)
        identifier.setParentInstance(parent.identifier)

        if inbound {
            flowIdentifier = .init(inboundInstance: identifier)
        } else {
            flowIdentifier = .init(identifier)
        }
    }

    public mutating func upperReceiveQueueDrainedBytes(_ bytes: Int, in eventContext: inout NetworkContext.EventContext)
    {
        // No-op by default
    }

    /// Also routes the unidirectional abort events, which only a stream linkage can handle.
    public func drainQueuedEventsForUpperProtocol(in eventContext: inout NetworkContext.EventContext) {
        // Building the delivery blocks allocates, so skip them when nothing is waiting
        guard self.identifier.hasQueuedEventsForUpperProtocol(in: &eventContext) else { return }
        let upperProtocol = upper
        self.identifier.reassignQueuedPendingEventsForUpperProtocol(
            to: upperProtocol.identifier,
            in: &eventContext,
            block: { eventContext, from in
                upperProtocol.handleConnectedEvent(for: from, in: &eventContext)
            },
            errorBlock: { eventContext, from, error in
                upperProtocol.handleDisconnectedEvent(error: error, for: from, in: &eventContext)
            },
            newInboundFlowBlock: { _, _, _, _ in },
            networkProtocolEventBlock: { eventContext, from, event in
                upperProtocol.handleNetworkProtocolEvent(event: event, for: from, in: &eventContext)
            },
            inboundAbortedBlock: { eventContext, from, error in
                upperProtocol.handleInboundAbortedEvent(error: error, for: from, in: &eventContext)
            },
            outboundAbortedBlock: { eventContext, from, error in
                upperProtocol.handleOutboundAbortedEvent(error: error, for: from, in: &eventContext)
            }
        )
    }

    /// Builds the linkage that reaches this flow from its upper protocol.
    ///
    /// Empty here; a protocol that wraps this flow supplies its own.
    public func asLowerLinkage() -> UpperProtocol.PairedLowerLinkage {
        .init()
    }
}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public protocol UnidirectionalAbortingStreamFlow: ~Copyable, MultiplexedDatapathFlow,
    OutboundStreamUnidirectionalAbortHandler
{
    mutating func abortInbound(error: NetworkError?, in eventContext: inout NetworkContext.EventContext)
    mutating func abortOutbound(error: NetworkError?, in eventContext: inout NetworkContext.EventContext)
}

@available(Network 0.1.0, *)
extension UnidirectionalAbortingStreamFlow where Self: ~Copyable {
    public func deliverInboundAbortedEvent(error: NetworkError?, in eventContext: inout NetworkContext.EventContext) {
        if upper.isDetached {
            // Enqueue pending event instead of delivering immediately.
            // Inbound multiplexed flows may get attached after creation.
            let selfInstance = self.identifier
            selfInstance.enqueuePendingEventForUpperProtocol(
                event: .inboundAborted(
                    selfInstance,
                    upper.identifier,
                    error: error,
                    { _, _, _ in

                    }
                ),
                in: &eventContext
            )
        } else {
            upper.deliverInboundAbortedEvent(error: error, from: self.identifier, in: &eventContext)
        }
    }

    public func deliverOutboundAbortedEvent(error: NetworkError?, in eventContext: inout NetworkContext.EventContext) {
        if upper.isDetached {
            // Enqueue pending event instead of delivering immediately.
            // Inbound multiplexed flows may get attached after creation.
            let selfInstance = self.identifier
            selfInstance.enqueuePendingEventForUpperProtocol(
                event: .outboundAborted(
                    selfInstance,
                    upper.identifier,
                    error: error,
                    { _, _, _ in

                    }
                ),
                in: &eventContext
            )
        } else {
            upper.deliverOutboundAbortedEvent(error: error, from: self.identifier, in: &eventContext)
        }
    }

    public mutating func abortInbound(
        error: NetworkError?,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        do { try validate(upper: instance, #function) } catch { return }
        guard isConnected(in: &eventContext) else { return }
        abortInbound(error: error, in: &eventContext)
    }

    public mutating func abortOutbound(
        error: NetworkError?,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        do { try validate(upper: instance, #function) } catch { return }
        guard isConnected(in: &eventContext) else { return }
        abortOutbound(error: error, in: &eventContext)
    }
}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public protocol EarlyDataStreamFlow: ~Copyable, MultiplexedDatapathFlow, OutboundStreamEarlyDataHandler {}

@available(Network 0.1.0, *)
extension MultiplexedDatapathFlow where Self: AutomaticUpperDatagramProcessing, Self: ~Copyable {
    public mutating func receiveDatagrams(
        maximumDatagramCount: Int,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) -> FrameArray? {
        do { try validate(upper: instance, #function) } catch { throw NetworkError.posix(EINVAL) }
        guard isConnected(in: &eventContext) else { throw NetworkError.posix(ENOTCONN) }
        return try receiveDatagrams(maximumDatagramCount: maximumDatagramCount, in: &eventContext)
    }

    public func getDatagramsToSend(
        maximumDatagramCount: Int,
        minimumDatagramSize: Int,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) -> FrameArray? {
        do { try validate(upper: instance, #function) } catch { throw NetworkError.posix(EINVAL) }
        guard isConnected(in: &eventContext) else { throw NetworkError.posix(ENOTCONN) }
        return try getDatagramsToSend(
            maximumDatagramCount: maximumDatagramCount,
            minimumDatagramSize: minimumDatagramSize,
            in: &eventContext
        )
    }

    public mutating func sendDatagrams(
        _ datagrams: consuming FrameArray,
        from instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) {
        do { try validate(upper: instance, #function) } catch {
            datagrams.finalizeAllFramesAsFailed()
            throw NetworkError.posix(EINVAL)
        }
        guard isConnected(in: &eventContext) else {
            datagrams.finalizeAllFramesAsFailed()
            throw NetworkError.posix(ENOTCONN)
        }
        try sendDatagrams(datagrams, in: &eventContext)
    }
}

@available(Network 0.1.0, *)
extension ManyToManyApplicationDatagramProtocol where Flow: AutomaticUpperDatagramProcessing {
    public func accessDatagramsToSend(flow flowID: MultiplexedFlowIdentifier, _ body: (inout FrameArray) -> Void) {
        withFlow(flowID) { (flow: inout Flow) in
            body(&flow.upperSendQueue)
        }
    }

    // Access the upperSendQueue directly from the flow
    public func accessDatagramsToSend(flow: inout Flow, _ body: (inout FrameArray) -> Void) {
        body(&flow.upperSendQueue)
    }

    public func blockSending(flow flowID: MultiplexedFlowIdentifier) {
        withFlow(flowID) { (flow: inout Flow) in
            flow.blockUpperSendQueue = true
        }
    }

    public func unblockSending(
        flow flowID: MultiplexedFlowIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        withFlow(flowID) { (flow: inout Flow) in
            flow.blockUpperSendQueue = false
            flow.upper.deliverOutboundRoomAvailableEvent(from: flow.identifier, in: &eventContext)
        }
    }

    public func enqueueInboundDatagrams(
        flow flowID: MultiplexedFlowIdentifier,
        datagrams: consuming FrameArray
    ) throws(NetworkError) {
        guard hasFlow(flowID) else {
            datagrams.finalizeAllFramesAsFailed()
            throw NetworkError.posix(EINVAL)
        }
        var pendingData: FrameArray? = datagrams
        try withFlow(flowID) { (flow: inout Flow) throws(NetworkError) in
            try flow.addToUpperReceiveQueue(pendingData.take()!)
        }
    }

    public func deliverEnqueuedInboundDatagrams(
        flow flowID: MultiplexedFlowIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) {
        guard
            withFlow(
                flowID,
                { (flow: inout Flow) in
                    flow.serviceUpperReceiveQueue(in: &eventContext)
                }
            ) != nil
        else { throw NetworkError.posix(EINVAL) }
    }

    // Enqueue and delivery the datagrams all in one shot
    public func deliverInboundDatagrams(
        flow flowID: MultiplexedFlowIdentifier,
        datagrams: consuming FrameArray,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) {
        guard hasFlow(flowID) else {
            datagrams.finalizeAllFramesAsFailed()
            throw NetworkError.posix(EINVAL)
        }
        var pendingData: FrameArray? = datagrams
        try withFlow(flowID) { (flow: inout Flow) throws(NetworkError) in
            try flow.addToUpperReceiveQueue(pendingData.take()!)
            flow.serviceUpperReceiveQueue(in: &eventContext)
        }
    }
}

@available(Network 0.1.0, *)
extension HeterogeneousManyToManyProtocolHandler where SecondaryFlow: AutomaticUpperDatagramProcessing {
    public func accessDatagramsToSend(flow flowID: MultiplexedFlowIdentifier, _ body: (inout FrameArray) -> Void) {
        withSecondaryFlow(flowID) { (flow: inout SecondaryFlow) in
            body(&flow.upperSendQueue)
        }
    }

    // Access the upperSendQueue directly from the flow
    public func accessDatagramsToSend(flow: inout SecondaryFlow, _ body: (inout FrameArray) -> Void) {
        body(&flow.upperSendQueue)
    }

    public func blockSending(flow flowID: MultiplexedFlowIdentifier) {
        withSecondaryFlow(flowID) { (flow: inout SecondaryFlow) in
            flow.blockUpperSendQueue = true
        }
    }

    public func unblockSending(
        flow flowID: MultiplexedFlowIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        withSecondaryFlow(flowID) { (flow: inout SecondaryFlow) in
            flow.blockUpperSendQueue = false
            flow.upper.deliverOutboundRoomAvailableEvent(from: flow.identifier, in: &eventContext)
        }
    }

    public func enqueueInboundDatagrams(
        flow flowID: MultiplexedFlowIdentifier,
        datagrams: consuming FrameArray
    ) throws(NetworkError) {
        guard hasSecondaryFlow(flowID) else {
            datagrams.finalizeAllFramesAsFailed()
            throw NetworkError.posix(EINVAL)
        }
        var pendingData: FrameArray? = datagrams
        try withSecondaryFlow(flowID) { (flow: inout SecondaryFlow) throws(NetworkError) in
            try flow.addToUpperReceiveQueue(pendingData.take()!)
        }
    }

    public func deliverEnqueuedInboundDatagrams(
        flow flowID: MultiplexedFlowIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) {
        guard
            withSecondaryFlow(
                flowID,
                { (flow: inout SecondaryFlow) in
                    flow.serviceUpperReceiveQueue(in: &eventContext)
                }
            ) != nil
        else { throw NetworkError.posix(EINVAL) }
    }

    // Enqueue and delivery the datagrams all in one shot
    public func deliverInboundDatagrams(
        flow flowID: MultiplexedFlowIdentifier,
        datagrams: consuming FrameArray,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) {
        guard hasSecondaryFlow(flowID) else {
            datagrams.finalizeAllFramesAsFailed()
            throw NetworkError.posix(EINVAL)
        }
        var pendingData: FrameArray? = datagrams
        try withSecondaryFlow(flowID) { (flow: inout SecondaryFlow) throws(NetworkError) in
            try deliverInboundDatagrams(flow: &flow, datagrams: pendingData.take()!, in: &eventContext)
        }
    }

    // Enqueue and deliver the datagrams directly to the flow
    public func deliverInboundDatagrams(
        flow existingFlow: inout SecondaryFlow,
        datagrams: consuming FrameArray,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) {
        try existingFlow.addToUpperReceiveQueue(datagrams)
        existingFlow.serviceUpperReceiveQueue(in: &eventContext)
    }
}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public struct MultiplexedDatagramFlow<
    ParentProtocol: ManyToManyApplicationDatagramProtocol,
    LinkageType: InboundDatagramLinkage
>: ~Copyable, MultiplexedDatapathFlow {
    public typealias ParentProtocol = ParentProtocol
    public typealias UpperProtocol = LinkageType

    public var parentProtocol: ParentProtocol
    public var upper = UpperProtocol()
    public var eventManager = ProtocolEventManager()

    public var upperSendQueue = FrameArray()
    public var upperReceiveQueue = FrameArray()
    public var maximumUpperDatagramSize: Int = 0
    public var blockUpperSendQueue: Bool = false

    public var log = NetworkLoggerState()

    public let flowIdentifier: MultiplexedFlowIdentifier

    public var identifier: InstanceIdentifier

    public init(parent: ParentProtocol, inbound: Bool) {
        self.parentProtocol = parent
        identifier = .init(context: parent.context, eventManager: &self.eventManager)
        identifier.setParentInstance(parent.identifier)
        if inbound {
            flowIdentifier = .init(inboundInstance: identifier)
        } else {
            flowIdentifier = .init(identifier)
        }
    }

    public init(parent: ParentProtocol, inbound: Bool, in eventContext: inout NetworkContext.EventContext) {
        self.parentProtocol = parent
        identifier = .init(eventManager: &self.eventManager, in: &eventContext)
        identifier.setParentInstance(parent.identifier)
        if inbound {
            flowIdentifier = .init(inboundInstance: identifier)
        } else {
            flowIdentifier = .init(identifier)
        }
    }

    /// Builds the linkage that reaches this flow from its upper protocol.
    ///
    /// Empty here; a protocol that wraps this flow supplies its own.
    public func asLowerLinkage() -> UpperProtocol.PairedLowerLinkage {
        .init()
    }
}

@available(Network 0.1.0, *)
extension MultiplexingPath where Self: ~Copyable {
    public var context: NetworkContext { parentProtocol.context }

    public var pathProperties: MultiplexingPathProperties {
        MultiplexingPathProperties(isPrimary: pathIsPrimary, isInjected: pathIsInjected)
    }

    public mutating func attachLowerProtocol(
        _ lowerProtocol: LowerProtocol,
    ) throws(NetworkError) -> LowerProtocol.PairedUpperLinkage? {
        guard lower.isDetached else {
            throw NetworkError.posix(EALREADY)
        }
        lower = lowerProtocol
        return nil
    }

    fileprivate func invokeDetach(in eventContext: inout NetworkContext.EventContext) {
        try? lower.invokeDetach(for: self.identifier, in: &eventContext)
    }

    // The events a lower protocol delivers to a path are routed through the protocol, which finds the
    // path in its entries. These forward there so that a path that is held on its own still handles
    // them; they must not be called while the path is borrowed from the entries.

    public mutating func handleConnectedEvent(
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        parentProtocol.handleConnectedEvent(path: pathIdentifier, for: instance, in: &eventContext)
    }

    public mutating func handleDisconnectedEvent(
        error: NetworkError?,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        parentProtocol.handleDisconnectedEvent(path: pathIdentifier, error: error, for: instance, in: &eventContext)
    }

    public mutating func handleNetworkProtocolEvent(
        event: NetworkProtocolEvent,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        parentProtocol.handleNetworkProtocolEvent(
            path: pathIdentifier,
            event: event,
            for: instance,
            in: &eventContext
        )
    }

    /// Detaches the lower protocol and releases this path's own event state.
    public mutating func destroy(in eventContext: inout NetworkContext.EventContext) {
        invokeDetach(in: &eventContext)
        lower = .init()
        unregisterEventManager(in: &eventContext)
    }
}

// MARK: Events from a path's lower protocol
//
// A path lives in its protocol's path entries, and the entries are exclusively accessed while the path is
// borrowed. The events below do their work on the protocol, which looks at the entries again, so they
// run on the protocol and borrow the path only for as long as they need it, never while calling out.
@available(Network 0.1.0, *)
extension ManyToManyProtocolHandler {
    internal func validate(
        lowerOfPath lowerProtocol: InstanceIdentifier,
        _ label: String
    ) throws(ProtocolInstanceError) {
        #if DEBUG
        guard !lowerProtocol.isNone else {
            Logger.proto.fault("Received \'\(label)\' from incorrect lower protocol")
            throw ProtocolInstanceError.invalidLowerProtocol
        }
        #endif
    }

    /// Releases every path: detaches its lower protocol and releases its event state. A path that is being
    /// borrowed is left for whoever is borrowing it.
    public func destroyAllPaths(in eventContext: inout NetworkContext.EventContext) {
        allPathIdentifiers { pathID in
            _ = withPath(pathID) { (path: inout Path) in
                path.destroy(in: &eventContext)
            }
        }
        _ = withUnborrowedPaths { $0.removeAll() }
        // A path that is being borrowed is left to whoever is borrowing it, which is not expected here: nothing
        // that borrows a path calls back into the stack to tear it down.
        assert(!hasPaths, "A path was still being borrowed when the protocol released its paths")
    }

    public func handleConnectedEvent(
        path pathID: MultiplexingPathIdentifier,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        do { try validate(lowerOfPath: instance, #function) } catch { return }
        let pathProperties: MultiplexingPathProperties
        if let properties = withPath(pathID, { (path: inout Path) in path.pathProperties }) {
            pathProperties = properties
        } else if withUnborrowedPaths({ (entries: inout MultiplexedPathEntries<Path>) in entries.contains(pathID) })
            == false
        {
            // The path is gone, so there is nothing to connect.
            return
        } else {
            // The path is borrowed, for example by a lower protocol that connects synchronously inside the
            // borrow. The connection still has to learn it is connected, so do not drop the event.
            Logger.proto.error("Path \(pathID) is borrowed during connected event, using default path properties")
            pathProperties = MultiplexingPathProperties(isPrimary: false, isInjected: false)
        }
        if canCallConnect(requested: false, in: &eventContext) {
            connect(in: &eventContext)
        }
        handleConnectedEvent(path: pathID, in: &eventContext)
        handlePathChanged(
            path: pathID,
            event: .established,
            pathProperties: pathProperties,
            in: &eventContext
        )
    }

    public func handleDisconnectedEvent(
        path pathID: MultiplexingPathIdentifier,
        error: NetworkError?,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        do { try validate(lowerOfPath: instance, #function) } catch { return }
        let isInjected = withPath(pathID, { (path: inout Path) in path.pathIsInjected }) ?? false
        handlePathChanged(
            path: pathID,
            event: .unavailable,
            pathProperties: MultiplexingPathProperties(isPrimary: false, isInjected: isInjected),
            in: &eventContext
        )
        handleDisconnectedEvent(path: pathID, error: error, in: &eventContext)
    }

    public func handleNetworkProtocolEvent(
        path pathID: MultiplexingPathIdentifier,
        event: NetworkProtocolEvent,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        // Don't validate lower, can pass through
        if case .pathPrimaryChanged(let primary) = event.internalEvent {
            guard let wasPrimary = withPath(pathID, { (path: inout Path) in path.pathIsPrimary }) else { return }
            if primary && !wasPrimary {
                resetPrimaryPath(newPrimary: pathID)
            } else if !primary {
                _ = withPath(pathID) { (path: inout Path) in path.pathIsPrimary = false }
            }
            let pathEvent: MultiplexingPathEvent =
                withPath(pathID, { (path: inout Path) in path.isConnected(in: &eventContext) }) == true
                ? .established : .available(local: nil, remote: nil, path: nil, parameters: nil)
            let pathProperties =
                withPath(pathID, { (path: inout Path) in path.pathProperties })
                ?? MultiplexingPathProperties(isPrimary: false, isInjected: false)
            handlePathChanged(
                path: pathID,
                event: pathEvent,
                pathProperties: pathProperties,
                in: &eventContext
            )
            return
        }

        if handleNetworkProtocolEvent(path: pathID, event: event, in: &eventContext) == .consumed {
            return
        }
        applyToAllFlows { flow in
            flow.upper.deliverNetworkProtocolEvent(
                originalInstance: instance,
                selfInstance: flow.identifier,
                event: event,
                in: &eventContext
            )
        }
    }
}

@available(Network 0.1.0, *)
extension ManyToManyProtocolHandler {
    public func deliverNewInboundFlowEvent(
        _ flowInstance: InstanceIdentifier,
        flowMetadata: AbstractProtocolMetadata?,
        in eventContext: inout NetworkContext.EventContext
    ) {
        inboundFlowLinkage.deliverNewInboundFlowEvent(
            flowInstance: flowInstance,
            flowMetadata: flowMetadata,
            from: identifier,
            in: &eventContext
        )
    }

    public func invokeConnect(
        path pathID: MultiplexingPathIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        // The lower protocol is called once the path is no longer borrowed, since it can call back.
        guard let (lower, identifier) = withPath(pathID, { (path: inout Path) in (path.lower, path.identifier) })
        else { return }
        lower.invokeConnect(for: identifier, in: &eventContext)
    }

    public func invokeDisconnect(path pathID: MultiplexingPathIdentifier, error: NetworkError? = nil) {
        guard let (lower, identifier) = withPath(pathID, { (path: inout Path) in (path.lower, path.identifier) })
        else { return }
        lower.invokeDisconnect(error: error, for: identifier, in: &context.eventContext)
    }

    public func invokeEstablish(
        path pathID: MultiplexingPathIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        invokeConnect(path: pathID, in: &eventContext)
    }

    public func deliverConnectedEvent(
        flow flowID: MultiplexedFlowIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        switch flowID {
        case .allFlows:
            inboundFlowLinkage.deliverConnectedEvent(from: identifier, in: &eventContext)
            // `connect(flow:)` looks at the flow again, so it cannot run while the flows are being
            // walked; `allFlowIdentifiers` borrows the table only to find each next identifier.
            allFlowIdentifiers { flowID in
                let canConnect = withFlow(flowID) { (flow: inout Flow) in
                    flow.canCallConnect(requested: false, in: &eventContext)
                }
                if canConnect == true {
                    withFlow(flowID) { (flow: inout Flow) in
                        if !flow.parentAnnouncesHandshake {
                            flow.deliverHandshakeComplete(in: &eventContext)
                        }
                    }
                    connect(flow: flowID, in: &eventContext)
                }
            }
        default:
            withFlow(flowID) { (flow: inout Flow) in
                flow.deliverConnectedEvent(in: &eventContext)
            }
        }
    }

    public func deliverDisconnectedEvent(
        flow flowID: MultiplexedFlowIdentifier,
        error: NetworkError?,
        in eventContext: inout NetworkContext.EventContext
    ) {
        switch flowID {
        case .allFlows:
            inboundFlowLinkage.deliverDisconnectedEvent(error: error, from: identifier, in: &eventContext)
            applyToAllFlows { flow in
                flow.deliverDisconnectedEvent(error: error, in: &eventContext)
            }
        default:
            withFlow(flowID) { (flow: inout Flow) in
                flow.deliverDisconnectedEvent(error: error, in: &eventContext)
            }
        }
    }

    public func deliverNetworkProtocolEvent(
        flow flowID: MultiplexedFlowIdentifier,
        event: NetworkProtocolEvent,
        in eventContext: inout NetworkContext.EventContext
    ) {
        switch flowID {
        case .allFlows:
            let selfInstance = self.identifier
            inboundFlowLinkage.deliverNetworkProtocolEvent(
                originalInstance: selfInstance,
                selfInstance: selfInstance,
                event: event,
                in: &eventContext
            )
            applyToAllFlows { flow in
                flow.upper.deliverNetworkProtocolEvent(
                    originalInstance: selfInstance,
                    selfInstance: flow.identifier,
                    event: event,
                    in: &eventContext
                )
            }
        default:
            withFlow(flowID) { (flow: inout Flow) in
                let flowInstance = flow.identifier
                flow.upper.deliverNetworkProtocolEvent(
                    originalInstance: flowInstance,
                    selfInstance: flowInstance,
                    event: event,
                    in: &eventContext
                )
            }
        }
    }
}

@available(Network 0.1.0, *)
extension HeterogeneousManyToManyProtocolHandler {
    public func deliverConnectedEvent(
        flow flowID: MultiplexedFlowIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        switch flowID {
        case .allFlows:
            inboundFlowLinkage.deliverConnectedEvent(from: identifier, in: &eventContext)
            // `connect(flow:)` looks at the flow again, so it cannot run while the flows are being
            // walked; `allFlowIdentifiers` borrows the table only to find each next identifier.
            allFlowIdentifiers { flowID in
                let canConnect = withFlow(flowID) { (flow: inout Flow) in
                    flow.canCallConnect(requested: false, in: &eventContext)
                }
                if canConnect == true {
                    withFlow(flowID) { (flow: inout Flow) in
                        if !flow.parentAnnouncesHandshake {
                            flow.deliverHandshakeComplete(in: &eventContext)
                        }
                    }
                    connect(flow: flowID, in: &eventContext)
                }
            }
            allSecondaryFlowIdentifiers { flowID in
                let canConnect = withSecondaryFlow(flowID) { (flow: inout SecondaryFlow) in
                    flow.canCallConnect(requested: false, in: &eventContext)
                }
                if canConnect == true {
                    withSecondaryFlow(flowID) { (flow: inout SecondaryFlow) in
                        if !flow.parentAnnouncesHandshake {
                            flow.deliverHandshakeComplete(in: &eventContext)
                        }
                    }
                    connect(flow: flowID, in: &eventContext)
                }
            }
        default:
            withFlow(flowID) { (flow: inout Flow) in
                flow.deliverConnectedEvent(in: &eventContext)
            }
            withSecondaryFlow(flowID) { (flow: inout SecondaryFlow) in
                flow.deliverConnectedEvent(in: &eventContext)
            }
        }
    }

    public func deliverDisconnectedEvent(flow flowID: MultiplexedFlowIdentifier, error: NetworkError?) {
        switch flowID {
        case .allFlows:
            inboundFlowLinkage.deliverDisconnectedEvent(error: error, from: identifier, in: &context.eventContext)
            applyToAllFlows { flow in
                flow.deliverDisconnectedEvent(error: error)
            }
            applyToAllSecondaryFlows { flow in
                flow.deliverDisconnectedEvent(error: error)
            }
        default:
            withFlow(flowID) { (flow: inout Flow) in
                flow.deliverDisconnectedEvent(error: error)
            }
            withSecondaryFlow(flowID) { (flow: inout SecondaryFlow) in
                flow.deliverDisconnectedEvent(error: error)
            }
        }
    }

    public func deliverDisconnectedEvent(
        flow flowID: MultiplexedFlowIdentifier,
        error: NetworkError?,
        in eventContext: inout NetworkContext.EventContext
    ) {
        switch flowID {
        case .allFlows:
            inboundFlowLinkage.deliverDisconnectedEvent(error: error, from: identifier, in: &eventContext)
            applyToAllFlows { flow in
                flow.deliverDisconnectedEvent(error: error, in: &eventContext)
            }
            applyToAllSecondaryFlows { flow in
                flow.deliverDisconnectedEvent(error: error, in: &eventContext)
            }
        default:
            withFlow(flowID) { (flow: inout Flow) in
                flow.deliverDisconnectedEvent(error: error, in: &eventContext)
            }
            withSecondaryFlow(flowID) { (flow: inout SecondaryFlow) in
                flow.deliverDisconnectedEvent(error: error, in: &eventContext)
            }
        }
    }

    /// Delivers a protocol event using an event context the caller already holds.
    public func deliverNetworkProtocolEvent(
        flow flowID: MultiplexedFlowIdentifier,
        event: NetworkProtocolEvent,
        in eventContext: inout NetworkContext.EventContext
    ) {
        switch flowID {
        case .allFlows:
            let selfInstance = self.identifier
            inboundFlowLinkage.deliverNetworkProtocolEvent(
                originalInstance: selfInstance,
                selfInstance: selfInstance,
                event: event,
                in: &eventContext
            )
            applyToAllFlows { flow in
                flow.upper.deliverNetworkProtocolEvent(
                    originalInstance: selfInstance,
                    selfInstance: flow.identifier,
                    event: event,
                    in: &eventContext
                )
            }
            applyToAllSecondaryFlows { flow in
                flow.upper.deliverNetworkProtocolEvent(
                    originalInstance: selfInstance,
                    selfInstance: flow.identifier,
                    event: event,
                    in: &eventContext
                )
            }
        default:
            withFlow(flowID) { (flow: inout Flow) in
                let flowInstance = flow.identifier
                flow.upper.deliverNetworkProtocolEvent(
                    originalInstance: flowInstance,
                    selfInstance: flowInstance,
                    event: event,
                    in: &eventContext
                )
            }
            withSecondaryFlow(flowID) { (flow: inout SecondaryFlow) in
                let flowInstance = flow.identifier
                flow.upper.deliverNetworkProtocolEvent(
                    originalInstance: flowInstance,
                    selfInstance: flowInstance,
                    event: event,
                    in: &eventContext
                )
            }
        }
    }
}

/// A path's queued datagrams, taken from it so they can be handed to its lower protocol once the path is
/// no longer borrowed.
@available(Network 0.1.0, *)
private struct QueuedLowerDatagrams<Lower: LowerProtocolLinkage>: ~Copyable {
    let lower: Lower
    let identifier: InstanceIdentifier
    var datagrams: FrameArray
}

@available(Network 0.1.0, *)
extension ManyToManyOutboundDatagramProtocol where Path: AutomaticLowerDatagramProcessing {
    /// Hands the datagrams a path has queued to send to its lower protocol.
    ///
    /// The queue is taken while the path is borrowed and sent once it is not, since the lower protocol
    /// can call back.
    public func serviceLowerSendQueue(
        path pathID: MultiplexingPathIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) where Path.LowerProtocol: OutboundDatagramLinkage {
        let queued = withPath(pathID) { (path: inout Path) -> QueuedLowerDatagrams<Path.LowerProtocol>? in
            guard !path.lowerSendQueue.isEmpty else { return nil }
            return QueuedLowerDatagrams(
                lower: path.lower,
                identifier: path.identifier,
                datagrams: path.lowerSendQueue.drainArrayKeepingCapacity()
            )
        }
        guard let queued = consume queued, let queued = consume queued else { return }
        try? queued.lower.invokeSendDatagrams(queued.datagrams, from: queued.identifier, in: &eventContext)
    }

    /// Reads the datagrams the lower protocol has for a path and has the protocol service them,
    /// until the lower protocol has no more.
    ///
    /// Each step borrows the path only for as long as it needs it. Servicing the datagrams, and
    /// sending whatever that queued, reach the protocol and the path entries again, so they run with
    /// nothing borrowed.
    public func resumeReadingInboundDatagrams(
        path pathID: MultiplexingPathIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        // The lower protocol is called with nothing borrowed, since it can call back. Which lower protocol and
        // identifier the path has does not change while it is read, so they are copied out once. If the path goes
        // away mid-loop, the borrow that takes the datagrams finds it gone and the loop ends.
        guard let (lower, identifier) = withPath(pathID, { (path: inout Path) in (path.lower, path.identifier) })
        else { return }
        var readCount = 0
        repeat {
            var received: FrameArray?
            do throws(NetworkError) {
                received = try lower.invokeReceiveDatagrams(
                    maximumDatagramCount: Int.max,
                    for: identifier,
                    in: &eventContext
                )
            } catch {
                return
            }
            // What the read left: how many datagrams it brought, and whether the receive queue holds any, which
            // can include some from before. `nil` means the path went away while the lower protocol read.
            let read = withPath(pathID) { (path: inout Path) -> (count: Int, hasQueued: Bool) in
                var count = 0
                if let datagrams = received.take() {
                    count = datagrams.count
                    path.lowerReceiveQueue.add(frames: datagrams)
                }
                return (count, !path.lowerReceiveQueue.isEmpty)
            }
            // A frame that is dropped while it holds a buffer traps, so fail what a vanished path cannot take.
            if var unclaimed = received.take() {
                unclaimed.finalizeAllFramesAsFailed()
            }
            guard let (count, hasQueued) = read else { return }
            readCount = count
            // Servicing is not asked for when there is nothing to service: it is a whole pass over the
            // received datagrams, ACKs and all.
            if hasQueued {
                serviceReceivedDatagrams(path: pathID, in: &eventContext)
            }
            serviceLowerSendQueue(path: pathID, in: &eventContext)
        } while readCount != 0
    }

    public func resumeReadingInboundDatagrams(path pathID: MultiplexingPathIdentifier) {
        resumeReadingInboundDatagrams(path: pathID, in: &context.eventContext)
    }

    public func getDatagramsToSend(
        path pathID: MultiplexingPathIdentifier,
        maximumDatagramCount: Int,
        minimumDatagramSize: Int
    ) throws(NetworkError) -> FrameArray? {
        try fromExternal { eventContext throws(NetworkError) in
            try getDatagramsToSend(
                path: pathID,
                maximumDatagramCount: maximumDatagramCount,
                minimumDatagramSize: minimumDatagramSize,
                in: &eventContext
            )
        }
    }

    /// Fetches datagrams to send using an event context the caller already holds.
    public func getDatagramsToSend(
        path pathID: MultiplexingPathIdentifier,
        maximumDatagramCount: Int,
        minimumDatagramSize: Int,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) -> FrameArray? {
        // Ask the lower protocol with the path no longer borrowed, since it can call back.
        guard let (lower, identifier) = withPath(pathID, { (path: inout Path) in (path.lower, path.identifier) })
        else { throw NetworkError.posix(EINVAL) }
        return try lower.invokeGetDatagramsToSend(
            maximumDatagramCount: maximumDatagramCount,
            minimumDatagramSize: minimumDatagramSize,
            for: identifier,
            in: &eventContext
        )
    }

    public func enqueueOutboundDatagrams(
        path pathID: MultiplexingPathIdentifier,
        datagrams: consuming FrameArray
    ) throws(NetworkError) {
        guard hasPath(pathID) else {
            datagrams.finalizeAllFramesAsFailed()
            throw NetworkError.posix(EINVAL)
        }
        var pendingDatagrams: FrameArray? = datagrams
        try withPath(pathID) { (path: inout Path) throws(NetworkError) in
            try path.addToLowerSendQueue(pendingDatagrams.take()!)
        }
    }

    public func sendEnqueuedOutboundDatagrams(path pathID: MultiplexingPathIdentifier) throws(NetworkError) {
        try sendEnqueuedOutboundDatagrams(path: pathID, in: &context.eventContext)
    }

    /// Services a path's send queue using an event context the caller already holds.
    public func sendEnqueuedOutboundDatagrams(
        path pathID: MultiplexingPathIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) {
        guard hasPath(pathID) else { throw NetworkError.posix(EINVAL) }
        serviceLowerSendQueue(path: pathID, in: &eventContext)
    }

    /// Lends out the datagrams received on a path. The path is borrowed for the whole of `body`, so
    /// `body` must not reach the path entries again.
    public func accessReceivedDatagrams(path pathID: MultiplexingPathIdentifier, _ body: (inout FrameArray) -> Void) {
        let found: Void? = withPath(pathID) { (path: inout Path) in
            body(&path.lowerReceiveQueue)
        }
        if found == nil {
            log.error("Unknown path for id: \(pathID)")
        }
    }

    public func sendAllEnqueuedOutboundDatagrams(in eventContext: inout NetworkContext.EventContext) {
        allPathIdentifiers { pathID in
            try? sendEnqueuedOutboundDatagrams(path: pathID, in: &eventContext)
        }
    }

    public func handleInboundDataAvailableEvent(
        path pathID: MultiplexingPathIdentifier,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        do { try validate(lowerOfPath: instance, #function) } catch { return }
        resumeReadingInboundDatagrams(path: pathID, in: &eventContext)
    }

    public func handleOutboundRoomAvailableEvent(
        path pathID: MultiplexingPathIdentifier,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        do { try validate(lowerOfPath: instance, #function) } catch { return }
        serviceLowerSendQueue(path: pathID, in: &eventContext)
        handleOutboundRoomAvailableEvent(path: pathID, in: &eventContext)
    }
}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public struct MultiplexingDatagramPath<
    ParentProtocol: ManyToManyOutboundDatagramProtocol,
    LinkageType: OutboundDatagramLinkage
>: ~Copyable, MultiplexingDatapathPath,
    AutomaticLowerDatagramProcessing
{
    public typealias ParentProtocol = ParentProtocol
    public typealias LowerProtocol = LinkageType

    public var parentProtocol: ParentProtocol
    public var lower = LowerProtocol()
    public var eventManager = ProtocolEventManager()

    public var pathIdentifier = MultiplexingPathIdentifier.none

    public var lowerSendQueue = FrameArray(capacity: 10)
    public var lowerReceiveQueue = FrameArray()

    public var pathIsPrimary = false
    public var pathIsInjected = false
    public var pathHasMigrationInfo = false

    public var identifier: InstanceIdentifier

    /// The protocol services a path's received datagrams from `resumeReadingInboundDatagrams`, with
    /// the path not borrowed, so there is nothing to do here.
    public mutating func serviceLowerReceiveQueue(in eventContext: inout NetworkContext.EventContext) {}

    /// The protocol is told about outbound room from `handleOutboundRoomAvailableEvent`, with the
    /// path not borrowed, so there is nothing to do here.
    public mutating func handleOutboundRoomAvailable(in eventContext: inout NetworkContext.EventContext) {}

    // The events a lower protocol delivers to a path for data and room are handled on the protocol, which
    // finds the path in its entries. These forward there so that a path that is held on its own still handles
    // them; they must not be called while the path is borrowed from the entries.

    public mutating func handleInboundDataAvailableEvent(
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        parentProtocol.handleInboundDataAvailableEvent(path: pathIdentifier, for: instance, in: &eventContext)
    }

    public mutating func handleOutboundRoomAvailableEvent(
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        parentProtocol.handleOutboundRoomAvailableEvent(path: pathIdentifier, for: instance, in: &eventContext)
    }

    public init(parent: ParentProtocol, in eventContext: inout NetworkContext.EventContext) {
        self.parentProtocol = parent
        identifier = .init(eventManager: &self.eventManager, in: &eventContext)
        identifier.setParentInstance(parent.identifier)
    }

    /// Builds the linkage that reaches this path from its lower protocol.
    ///
    /// Empty here; a protocol that wraps this path supplies its own.
    public func asUpperLinkage() -> LowerProtocol.PairedUpperLinkage {
        .init()
    }
}
