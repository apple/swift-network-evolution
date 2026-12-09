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

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public struct NetworkEventDomain: Sendable, Hashable, CustomStringConvertible {
    let domain: String
    public var description: String { domain }
}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public struct LinkCongestionInfo: Sendable, Equatable {
    public var congestionCount: Int
    public var congestionExperiencedCount: Int
    public var packetCount: Int

    public init(congestionCount: Int, congestionExperiencedCount: Int, packetCount: Int) {
        self.congestionCount = congestionCount
        self.congestionExperiencedCount = congestionExperiencedCount
        self.packetCount = packetCount
    }
}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
/// An extensible event that a lower protocol reports to upper protocols.
public struct NetworkProtocolEvent: Sendable, Equatable, CustomStringConvertible {
    enum InternalEvent: Equatable {
        case viabilityChanged(viable: Bool)
        case pathPrimaryChanged(primary: Bool)
        case flowControlChanged(controlled: Bool)
        case linkCongestion(info: LinkCongestionInfo)
        case handshakeComplete(report: ProtocolEstablishmentReport)
        case doNotReuse
        case delayStartChildFlow(delay: Bool)
        case metadataChanged(identifier: ProtocolIdentifier)
        case quic(event: QUICEvent)
        #if !NETWORK_EMBEDDED
        case custom(event: any DomainSpecificNetworkProtocolEvent)
        #endif

        static func == (lhs: NetworkProtocolEvent.InternalEvent, rhs: NetworkProtocolEvent.InternalEvent) -> Bool {
            switch (lhs, rhs) {
            case (.flowControlChanged(let lEvent), .flowControlChanged(let rEvent)):
                return lEvent == rEvent
            case (.linkCongestion(let lInfo), .linkCongestion(let rInfo)):
                return lInfo == rInfo
            case (.viabilityChanged(let lEvent), .viabilityChanged(let rEvent)):
                return lEvent == rEvent
            case (.quic(let lEvent), .quic(let rEvent)):
                return lEvent == rEvent
            case (.pathPrimaryChanged(let lEvent), .pathPrimaryChanged(let rEvent)):
                return lEvent == rEvent
            case (.doNotReuse, .doNotReuse):
                return true
            case (.handshakeComplete(let lReport), .handshakeComplete(let rReport)):
                return lReport == rReport
            case (.delayStartChildFlow(let lDelay), .delayStartChildFlow(let rDelay)):
                return lDelay == rDelay
            case (.metadataChanged(let lIdentifier), .metadataChanged(let rIdentifier)):
                return lIdentifier == rIdentifier
            default:
                return false
            }
        }
    }
    let internalEvent: InternalEvent

    var domain: NetworkEventDomain? {
        switch internalEvent {
        case .quic(let event): return event.domain
        #if !NETWORK_EMBEDDED
        case .custom(let event): return event.domain
        #endif
        default: return nil
        }
    }

    internal init(internalEvent: InternalEvent) {
        self.internalEvent = internalEvent
    }

    public init(quicEvent: QUICEvent) {
        self.internalEvent = .quic(event: quicEvent)
    }

    static public func viabilityChanged(isViable: Bool) -> NetworkProtocolEvent {
        .init(internalEvent: .viabilityChanged(viable: isViable))
    }

    static public var pathIsPrimary: NetworkProtocolEvent {
        .init(internalEvent: .pathPrimaryChanged(primary: true))
    }

    static public var pathIsNotPrimary: NetworkProtocolEvent {
        .init(internalEvent: .pathPrimaryChanged(primary: false))
    }

    static public var flowControlled: NetworkProtocolEvent {
        .init(internalEvent: .flowControlChanged(controlled: true))
    }

    static public var flowAllowed: NetworkProtocolEvent {
        .init(internalEvent: .flowControlChanged(controlled: false))
    }

    static public func linkCongestion(_ info: LinkCongestionInfo) -> NetworkProtocolEvent {
        .init(internalEvent: .linkCongestion(info: info))
    }

    /// A protocol finished its handshake, and describes it.
    ///
    /// Protocols send this by delivering their connected event; the report says which protocol it came from, so the
    /// flow at the top of the stack can tell the transport's from a proxy's.
    static func handshakeComplete(_ report: ProtocolEstablishmentReport) -> NetworkProtocolEvent {
        .init(internalEvent: .handshakeComplete(report: report))
    }

    /// The report of the handshake this event announces, if it announces one.
    public var handshakeReport: ProtocolEstablishmentReport? {
        if case .handshakeComplete(let report) = internalEvent { return report }
        return nil
    }

    /// The connection should not be used for anything new, such as another request, though what it carries can
    /// finish.
    static public var doNotReuse: NetworkProtocolEvent {
        .init(internalEvent: .doNotReuse)
    }

    /// The protocol `identifier` has new metadata, which the flow at the top of the stack can read again.
    static func metadataChanged(_ identifier: ProtocolIdentifier) -> NetworkProtocolEvent {
        .init(internalEvent: .metadataChanged(identifier: identifier))
    }

    /// Whether the endpoint's child, which the stack is waiting on, should wait before it starts.
    static public func delayStartChildFlow(_ delay: Bool) -> NetworkProtocolEvent {
        .init(internalEvent: .delayStartChildFlow(delay: delay))
    }

    /// The protocol whose metadata changed, if this is such an event.
    public var metadataChangedIdentifier: ProtocolIdentifier? {
        if case .metadataChanged(let identifier) = internalEvent { return identifier }
        return nil
    }

    #if !NETWORK_EMBEDDED
    /// The event of a protocol outside this package, if this is one.
    public var customEvent: (any DomainSpecificNetworkProtocolEvent)? {
        if case .custom(let event) = internalEvent { return event }
        return nil
    }
    #endif

    /// Whether this is a flow control event, and if so whether the flow is controlled.
    public var flowControlState: Bool? {
        if case .flowControlChanged(let controlled) = internalEvent { return controlled }
        return nil
    }

    #if !NETWORK_EMBEDDED
    public init(custom: (any DomainSpecificNetworkProtocolEvent)) {
        self.internalEvent = .custom(event: custom)
    }
    #endif

    public var description: String {
        switch internalEvent {
        case .quic(let event): return event.description
        case .flowControlChanged(let controlled):
            return controlled ? "Flow Controlled" : "Flow Allowed"
        case .linkCongestion(let info):
            return
                "Link Congestion (congestion: \(info.congestionCount), CE: \(info.congestionExperiencedCount), packets: \(info.packetCount))"
        case .handshakeComplete(let report): return "Handshake Complete (\(report.protocolIdentifier.name))"
        case .doNotReuse: return "Do Not Reuse"
        case .delayStartChildFlow(let delay): return delay ? "Delay Start Child Flow" : "Start Child Flow"
        case .metadataChanged(let identifier): return "Metadata Changed (\(identifier.name))"
        case .viabilityChanged(let viable):
            if viable {
                return "Viable"
            } else {
                return "Not Viable"
            }
        case .pathPrimaryChanged(let primary):
            if primary {
                return "Primary Path"
            } else {
                return "Not Primary Path"
            }
        #if !NETWORK_EMBEDDED
        case .custom(let event): return event.description
        #endif
        }
    }
}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
/// An extensible event from the app, sent from upper protocols to lower protocols.
public struct ApplicationEvent: Sendable, Equatable, CustomStringConvertible {
    enum InternalEvent: Equatable {
        case dataStall
        case connectionIdle(idle: Bool)
        case outboundDataPending(pending: Bool)
        case quic(event: QUICApplicationEvent)
        #if !NETWORK_EMBEDDED
        case pathUpdated(path: SendablePath)
        case custom(event: any DomainSpecificApplicationEvent)
        #endif

        static func == (lhs: ApplicationEvent.InternalEvent, rhs: ApplicationEvent.InternalEvent) -> Bool {
            switch (lhs, rhs) {
            case (.dataStall, .dataStall): return true
            case (.connectionIdle(let lState), .connectionIdle(let rState)): return lState == rState
            case (.outboundDataPending(let lState), .outboundDataPending(let rState)): return lState == rState
            #if !NETWORK_EMBEDDED
            // PathProperties is not Equatable, so only the kind of event is compared, not the path it carries
            case (.pathUpdated, .pathUpdated): return true
            #endif
            default:
                return false
            }
        }
    }
    let internalEvent: InternalEvent

    var domain: NetworkEventDomain? {
        switch internalEvent {
        case .dataStall: return nil
        case .connectionIdle: return nil
        case .outboundDataPending: return nil
        case .quic(let event): return event.domain
        #if !NETWORK_EMBEDDED
        case .pathUpdated: return nil
        case .custom(let event): return event.domain
        #endif
        }
    }

    internal init(internalEvent: InternalEvent) {
        self.internalEvent = internalEvent
    }

    static public var dataStall: ApplicationEvent {
        .init(internalEvent: .dataStall)
    }

    static public var connectionIdle: ApplicationEvent {
        .init(internalEvent: .connectionIdle(idle: true))
    }

    static public var connectionReused: ApplicationEvent {
        .init(internalEvent: .connectionIdle(idle: false))
    }

    static public var outboundDataBatchStart: ApplicationEvent {
        .init(internalEvent: .outboundDataPending(pending: true))
    }

    static public var outboundDataBatchEnd: ApplicationEvent {
        .init(internalEvent: .outboundDataPending(pending: false))
    }

    public init(quicEvent: QUICApplicationEvent) {
        self.internalEvent = .quic(event: quicEvent)
    }

    #if !NETWORK_EMBEDDED
    /// A path carried by an event. `PathProperties` is not `Sendable`, but an event is handed from one protocol to
    /// the next on the context that owns both, and only read there.
    struct SendablePath: @unchecked Sendable {
        let path: PathProperties
    }

    /// The flow was given a new path, which the protocols that follow the path, such as the sockets and IP, apply.
    static public func pathUpdated(_ path: PathProperties) -> ApplicationEvent {
        .init(internalEvent: .pathUpdated(path: SendablePath(path: path)))
    }

    /// The path the flow was given, if this is that event.
    public var updatedPath: PathProperties? {
        if case .pathUpdated(let path) = internalEvent { return path.path }
        return nil
    }
    #endif

    #if !NETWORK_EMBEDDED
    public init(custom: (any DomainSpecificApplicationEvent)) {
        self.internalEvent = .custom(event: custom)
    }
    #endif

    public var description: String {
        switch internalEvent {
        case .dataStall: return "Data Stall"
        case .connectionIdle(let idle):
            if idle {
                return "Connection Idle"
            } else {
                return "Connection Reused"
            }
        case .outboundDataPending(let pending):
            if pending {
                return "Outbound Data Pending"
            } else {
                return "Outbound Data No Longer Pending"
            }
        case .quic(let event): return event.description
        #if !NETWORK_EMBEDDED
        case .pathUpdated: return "Path Updated"
        case .custom(let event): return event.description
        #endif
        }
    }
}

#if !NETWORK_EMBEDDED
@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public protocol DomainSpecificNetworkProtocolEvent: Sendable, Equatable, CustomStringConvertible {
    var domain: NetworkEventDomain { get }
}
#else
@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public protocol DomainSpecificNetworkProtocolEvent: Sendable, Equatable {
    var domain: NetworkEventDomain { get }
}
#endif

#if !NETWORK_EMBEDDED
@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public protocol DomainSpecificApplicationEvent: Sendable, Equatable, CustomStringConvertible {
    var domain: NetworkEventDomain { get }
}
#else
@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public protocol DomainSpecificApplicationEvent: Sendable, Equatable {
    var domain: NetworkEventDomain { get }
}
#endif

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
extension NetworkProtocolEvent {
    public var quicEvent: QUICEvent? {
        guard case .quic(let quicEvent) = internalEvent else {
            return nil
        }
        return quicEvent
    }
}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public enum QUICApplicationEvent: DomainSpecificApplicationEvent {
    public var domain: NetworkEventDomain { .init(domain: "QUICApplication") }

    #if !NETWORK_NO_SWIFT_QUIC
    case announceNewInboundConnectionID(_ connectionID: QUICConnectionID, statelessResetToken: QUICStatelessResetToken)
    case retireOutboundConnectionID(_ connectionID: QUICConnectionID)
    #endif
    case updateMaximumBidirectionalStreams(_ maximumStreams: Int)
    case updateMaximumUnidirectionalStreams(_ maximumStreams: Int)

    public var description: String {
        switch self {
        #if !NETWORK_NO_SWIFT_QUIC
        case .announceNewInboundConnectionID(let connectionID, _):
            return "QUIC: Announce new inbound connection ID: \(connectionID)"
        case .retireOutboundConnectionID(let connectionID):
            return "QUIC: Retire outbound connection ID: \(connectionID)"
        #endif
        case .updateMaximumBidirectionalStreams(let maximumStreams):
            return "QUIC: Update maximum bidirectional streams: \(maximumStreams)"
        case .updateMaximumUnidirectionalStreams(let maximumStreams):
            return "QUIC: Update maximum unidirectional streams: \(maximumStreams)"
        }
    }
}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
extension ApplicationEvent {
    public var quicEvent: QUICApplicationEvent? {
        guard case .quic(let quicEvent) = internalEvent else {
            return nil
        }
        return quicEvent
    }
}
