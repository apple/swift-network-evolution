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

/// Events the stack has delivered to a flow but the flow has not yet consumed.
#if !NETWORK_EMBEDDED
/// What a transport tells the flow about a Fast Open attempt: it connected ahead of the connection, to take the data that
/// goes with its first packet, and then it connected.
@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public enum EndpointFlowFastOpenEvent: DomainSpecificNetworkProtocolEvent {
    case waitingForOutboundDataAvailability
    case connectedAfterFastOpen

    public var domain: NetworkEventDomain { .init(domain: "EndpointFlowFastOpen") }

    public var description: String {
        switch self {
        case .waitingForOutboundDataAvailability: "Waiting for outbound data availability"
        case .connectedAfterFastOpen: "Connected after Fast Open"
        }
    }
}
#endif

@available(Network 0.1.0, *)
struct EndpointFlowPendingEvents {
    /// `.some(nil)` when the connect succeeded, `.some(error)` when it failed.
    var connected: NetworkError?? = nil

    /// `true` when inbound data is available, `false` when the peer disconnected.
    var inboundDataAvailable: Bool? = nil

    /// Set when the lower layer has room for more outbound data.
    var outputRoomAvailable = false

    /// Set when the remote peer disconnects.
    var disconnected: NetworkError? = nil

    /// Whether that disconnect named no error, which is the network going down and ends the input cleanly. A disconnect
    /// that names ENETDOWN itself is a failure.
    var disconnectedWithoutError = false

    /// Flows the peer opened on a multiplexing connection, oldest first.
    ///
    /// Only inbound flow handlers record these; see `InboundEndpointFlowProtocol`.
    var inboundFlows: [PendingInboundFlow] = []

    var stackSignals: EndpointFlowStackSignals = []

    var handshakeReports: [ProtocolEstablishmentReport] = []

    var delayStartChildFlow: Bool? = nil

    /// Events the flow only passes on, for the owner of the flow to act on: a protocol's new metadata, and the
    /// events that protocols outside this package define.
    var otherEvents: [NetworkProtocolEvent] = []

    var isEmpty: Bool {
        self.connected == nil && self.inboundDataAvailable == nil && !self.outputRoomAvailable
            && self.disconnected == nil && self.inboundFlows.isEmpty && self.stackSignals.isEmpty
            && self.handshakeReports.isEmpty && self.delayStartChildFlow == nil && self.otherEvents.isEmpty
    }

    mutating func record(stackEvent event: NetworkProtocolEvent) -> Bool {
        switch event.internalEvent {
        case .handshakeComplete(let report): self.handshakeReports.append(report)
        case .doNotReuse: self.stackSignals.insert(.doNotReuse)
        case .delayStartChildFlow(let delay): self.delayStartChildFlow = delay
        case .metadataChanged: self.otherEvents.append(event)
        #if !NETWORK_EMBEDDED
        case .custom(let custom):
            #if NETWORK_PRIVATE && !NETWORK_DRIVERKIT && !NETWORK_RTKIT
            if let socketEvent = custom as? SocketProtocolEvent {
                switch socketEvent {
                case .keepalive: self.stackSignals.insert(.keepalive)
                case .readTimeout: self.stackSignals.insert(.readTimeout)
                case .writeTimeout: self.stackSignals.insert(.writeTimeout)
                default: return false
                }
                return true
            }
            #endif
            self.otherEvents.append(event)
        #endif
        default: return false
        }
        return true
    }
}

@available(Network 0.1.0, *)
struct EndpointFlowStackSignals: OptionSet, Sendable {
    let rawValue: UInt8

    static let doNotReuse = EndpointFlowStackSignals(rawValue: 1 << 0)
    /// The kernel sent a keepalive probe on the flow's socket.
    static let keepalive = EndpointFlowStackSignals(rawValue: 1 << 1)
    /// The flow's socket timed out reading or writing after the probes the client asked for.
    static let readTimeout = EndpointFlowStackSignals(rawValue: 1 << 2)
    static let writeTimeout = EndpointFlowStackSignals(rawValue: 1 << 3)
}

/// A flow the peer opened, waiting for the connection to hand it to the application.
@available(Network 0.1.0, *)
struct PendingInboundFlow {
    /// The lower-layer instance to attach to, rather than creating a new flow.
    let instance: InstanceIdentifier
    let metadata: AbstractProtocolMetadata?
}

@available(Network 0.1.0, *)
class EndpointFlowProtocol<LinkageFamily: DataLinkageFamily>: TopDatapathProtocol {
    typealias LinkageType = LinkageFamily.Upper
    typealias LowerProtocol = LinkageFamily.Lower

    // Events recorded for the owning flow, and the hook that nudges it to consume them.
    var pending = EndpointFlowPendingEvents()

    /// Asks the owning flow to drain `pending`, threading in the event context the delivering
    /// event already holds.
    ///
    /// This is a no-op when a flow call is already in progress; that call drains on its way out.
    var wakeFlow: ((inout NetworkContext.EventContext) -> Void)? = nil

    /// Records an event and asks the flow to consume it.
    private func recordEvent(
        in eventContext: inout NetworkContext.EventContext,
        _ record: (inout EndpointFlowPendingEvents) -> Void
    ) {
        record(&self.pending)
        self.wakeFlow?(&eventContext)
    }

    private func recordStackEvent(_ event: NetworkProtocolEvent, in eventContext: inout NetworkContext.EventContext) {
        guard self.pending.record(stackEvent: event) else { return }
        log.debug("Received stack event: \(event)")
        self.wakeFlow?(&eventContext)
    }

    var log = NetworkLoggerState()

    fileprivate(set) var context: NetworkContext

    var identifier: InstanceIdentifier
    var lower = LowerProtocol()

    var eventManager = ProtocolEventManager()

    var local: Endpoint?
    var remote: Endpoint
    var parameters: Parameters
    var path: PathProperties

    init(
        identifier: String = "",
        local: Endpoint?,
        remote: Endpoint,
        parameters: Parameters,
        path: PathProperties,
        context: NetworkContext
    ) throws(NetworkError) {
        log.logPrefix = "[EndpointFlowProtocol:\(identifier)]"
        self.context = context
        self.local = local
        self.remote = remote
        self.parameters = parameters
        self.path = path
        self.identifier = .init(context: context, eventManager: &self.eventManager)
    }

    /// The data transfer counters of the protocols beneath this flow, or nil when the stack reports none. This is an
    /// external entry point; see `dataTransferSnapshot(in:)`.
    func dataTransferSnapshot() -> DataTransferSnapshot? {
        fromExternal { eventContext in
            dataTransferSnapshot(in: &eventContext)
        }
    }

    func dataTransferSnapshot(
        in eventContext: inout NetworkContext.EventContext
    ) -> DataTransferSnapshot? {
        guard
            case .dataTransferSnapshot(let snapshot)? = lower.invokeGetMetrics(
                requestedNetworkMetric: .dataTransferSnapshot,
                for: identifier,
                in: &eventContext
            )
        else { return nil }
        return snapshot
    }

    func handleConnectedEvent(in eventContext: inout NetworkContext.EventContext) {
        log.debug("Received connected event")
        recordEvent(in: &eventContext) { $0.connected = .some(nil) }
    }

    func handleDisconnectedEvent(
        error: NetworkError?,
        in eventContext: inout NetworkContext.EventContext
    ) {
        log.debug("Received disconnected event")
        // A disconnect that names no error is the network going down
        let disconnectError = error ?? .posix(ENETDOWN)
        recordEvent(in: &eventContext) {
            // A disconnect before the connect completed is reported as a failed connect, and it
            // also wakes any outstanding read.
            $0.connected = .some(disconnectError)
            $0.inboundDataAvailable = false
            $0.disconnected = disconnectError
            $0.disconnectedWithoutError = (error == nil)
        }
    }

    func handleInboundDataAvailableEvent(in eventContext: inout NetworkContext.EventContext) {
        log.debug("Received inbound data available event")
        recordEvent(in: &eventContext) { $0.inboundDataAvailable = true }
    }

    public func handleOutboundRoomAvailableEvent(
        in eventContext: inout NetworkContext.EventContext
    ) {
        log.debug("Received outbound room available event")
        recordEvent(in: &eventContext) { $0.outputRoomAvailable = true }
    }

    func handleNetworkProtocolEvent(
        _ event: NetworkProtocolEvent,
        in eventContext: inout NetworkContext.EventContext
    ) {
        recordStackEvent(event, in: &eventContext)
    }

    public func start() {
        log.debug("Starting flow")
        invokeConnect()
    }

    public func stop() {
        log.debug("Stopping flow")
        invokeDisconnect(error: nil)
    }

    public func teardown() {
        log.debug("Tearing down flow")
        fromExternal { eventContext in
            teardown(in: &eventContext)
        }
    }

    /// Tears down using an event context the caller already holds.
    ///
    /// Completions run inline while the delivering event holds the state, so they have to use
    /// this rather than `teardown()`.
    public func teardown(in eventContext: inout NetworkContext.EventContext) {
        self.wakeFlow = nil
        do throws(NetworkError) {
            var mutatingSelf = self
            try mutatingSelf.invokeDetach(in: &eventContext)
        } catch {
            log.error("Failed to detach lower protocol: \(error)")
        }
        // Nothing sits above a top protocol, so no lower linkage hands this instance's event
        // state back. Release it here; the retirement is deferred to whichever call still holds
        // the state, so this is safe even when reached from inside this instance's own call.
        unregisterEventManager(in: &eventContext)
    }

    public func abort(error: NetworkError? = nil) {
        log.debug("Aborting flow")
        invokeDisconnect(error: error)
    }

    /// Asks the stack beneath for `requested`.
    func getMetrics(_ requested: RequestedNetworkMetrics) -> NetworkMetrics? {
        fromExternal { eventContext in
            lower.invokeGetMetrics(requestedNetworkMetric: requested, for: identifier, in: &eventContext)
        }
    }
}

@available(Network 0.1.0, *)
final class DatagramEndpointFlowProtocol: EndpointFlowProtocol<BaseDatagramLinkageFamily>,
    TopDatagramProtocol
{
    func write(_ datagram: consuming Frame) -> Bool {
        fromExternal(datagram) { eventContext, datagram in
            write(datagram, in: &eventContext)
        }
    }

    /// What became of a datagram the flow was asked to send.
    enum SendResult {
        /// The protocol beneath took it.
        case sent
        /// The protocol beneath has no room for it now, and tells the flow when it has room again.
        case noRoom
        case failed
    }

    /// Writes using an event context the caller already holds.
    ///
    /// Completions run inline while the delivering event holds the state, so they have to use
    /// this rather than `write(_:)`.
    func write(_ datagram: consuming Frame, in eventContext: inout NetworkContext.EventContext) -> Bool {
        send(datagram, in: &eventContext) == .sent
    }

    /// Sends a datagram using an event context the caller already holds, saying whether the protocol beneath had room
    /// for it. The datagram is finalized whatever becomes of it.
    func send(_ datagram: consuming Frame, in eventContext: inout NetworkContext.EventContext) -> SendResult {
        let frames: FrameArray?
        do throws(NetworkError) {
            frames = try framesToSend(length: datagram.unclaimedLength, in: &eventContext)
        } catch {
            datagram.finalize(success: false)
            return .failed
        }
        guard let frames else {
            datagram.finalize(success: false)
            return .noRoom
        }
        return send(datagram, in: frames, in: &eventContext) ? .sent : .failed
    }

    /// The frames the protocol beneath vends to send a datagram of `length` bytes in, or nil when it has no room for
    /// one now, in which case it tells the flow when it has room again.
    func framesToSend(
        length: Int,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) -> FrameArray? {
        guard
            let frames = try lower.invokeGetDatagramsToSend(
                maximumDatagramCount: 1,
                minimumDatagramSize: length,
                for: identifier,
                in: &eventContext
            )
        else {
            log.datapath("No room to send a datagram of \(length) bytes")
            return nil
        }
        return frames
    }

    /// Sends a datagram in the frames `framesToSend(length:in:)` vended for it. The datagram is finalized whatever
    /// becomes of it.
    func send(
        _ datagram: consuming Frame,
        in frames: consuming FrameArray,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        let length = datagram.unclaimedLength
        frames.iterateMutableFrames { frame in
            let copiedLength = datagram.copyInto(&frame, length: length)
            if copiedLength < length {
                log.error("Failed to copy \(length) bytes, only copied \(copiedLength)")
            }
            let frameLength = frame.unclaimedLength
            if frameLength > copiedLength {
                _ = frame.collapse(to: copiedLength)
            }
            // The frame the stack vended is the one that goes out, so what the datagram carries besides its bytes,
            // such as its ECN, service class and where it ends a message, has to be put on it
            if copiedLength == length {
                frame.copyValues(from: datagram)
                #if !NETWORK_EMBEDDED
                frame.inheritMetadata(from: datagram, inheritComplete: true)
                #endif
            }
            datagram.finalize(success: true)
            return false
        }
        do throws(NetworkError) {
            try lower.invokeSendDatagrams(frames, from: identifier, in: &eventContext)
            return true
        } catch {
            datagram.finalize(success: false)
            return false
        }
    }

    func readFrames(maximumFrames: Int) -> FrameArray? {
        fromExternal { eventContext in
            readFrames(maximumFrames: maximumFrames, in: &eventContext)
        }
    }

    /// Reads frames using an event context the caller already holds.
    func readFrames(maximumFrames: Int, in eventContext: inout NetworkContext.EventContext) -> FrameArray? {
        do throws(NetworkError) {
            return try lower.invokeReceiveDatagrams(
                maximumDatagramCount: maximumFrames,
                for: identifier,
                in: &eventContext
            )
        } catch {
            return nil
        }
    }

    func read() -> [UInt8]? {
        fromExternal { eventContext in
            read(in: &eventContext)
        }
    }

    /// Reads using an event context the caller already holds.
    func read(in eventContext: inout NetworkContext.EventContext) -> [UInt8]? {
        do throws(NetworkError) {
            let frames = try lower.invokeReceiveDatagrams(
                maximumDatagramCount: 1,
                for: identifier,
                in: &eventContext
            )
            guard var frames = frames else {
                log.debug("Failed to receive datagrams")
                return nil
            }
            var returnBuffer: [UInt8]? = nil
            frames.iterateMutableFrames { frame in
                var buffer = [UInt8]()
                let length = frame.unclaimedLength
                if length > 0 {
                    _ = Deserializer.deserialize(&frame, claim: false) { read throws(DeserializationError) in
                        try read.buffer(&buffer, length: length)
                    }
                }
                returnBuffer = buffer
                frame.finalize(success: true)
                return true
            }
            return returnBuffer
        } catch {
            return nil
        }
    }
}

@available(Network 0.1.0, *)
final class StreamEndpointFlowProtocol: EndpointFlowProtocol<BaseStreamLinkageFamily>,
    TopStreamProtocol
{

    override public func abort(error: NetworkError? = nil) {
        log.debug("Aborting flow")
        fromExternal { eventContext in
            abort(error: error, in: &eventContext)
        }
    }

    /// Aborts using an event context the caller already holds.
    func abort(error: NetworkError? = nil, in eventContext: inout NetworkContext.EventContext) {
        do throws(NetworkError) {
            try lower.invokeAbortOutbound(error: error, for: identifier, in: &eventContext)
            try lower.invokeAbortInbound(error: error, for: identifier, in: &eventContext)
        } catch {
            log.error("Failed to abort stream: \(error)")
        }
        lower.invokeDisconnect(error: error, for: identifier, in: &eventContext)
    }

    /// Tells the stack beneath that nothing more will be read from the stream, with `error` as the reason
    /// the peer is given.
    func stopReading(error: NetworkError?, in eventContext: inout NetworkContext.EventContext) {
        do throws(NetworkError) {
            try lower.invokeAbortInbound(error: error, for: identifier, in: &eventContext)
        } catch {
            log.error("Failed to abort reads: \(error)")
        }
    }

    /// Tells the stack beneath that nothing more will be written to the stream, with `error` as the reason
    /// the peer is given.
    func stopWriting(error: NetworkError?, in eventContext: inout NetworkContext.EventContext) {
        do throws(NetworkError) {
            try lower.invokeAbortOutbound(error: error, for: identifier, in: &eventContext)
        } catch {
            log.error("Failed to abort writes: \(error)")
        }
    }

    func getOutboundStreamDataRoomAvailable() throws(NetworkError) -> Int {
        try fromExternal { eventContext throws(NetworkError) in
            try getOutboundStreamDataRoomAvailable(in: &eventContext)
        }
    }

    /// Queries outbound room using an event context the caller already holds.
    func getOutboundStreamDataRoomAvailable(
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) -> Int {
        try lower.invokeGetOutboundStreamDataRoomAvailable(for: self.identifier, in: &eventContext)
    }

    func write(_ frame: consuming Frame) -> Bool {
        fromExternal(frame) { eventContext, frame in
            write(frame, in: &eventContext)
        }
    }

    /// Writes using an event context the caller already holds.
    ///
    /// Completions run inline while the delivering event holds the state, so they have to use
    /// this rather than `write(_:)`.
    func write(_ frame: consuming Frame, in eventContext: inout NetworkContext.EventContext) -> Bool {
        write(FrameArray(frame: frame), in: &eventContext)
    }

    /// Hands several frames to the stack in one call, so it does its per-call work once for all
    /// of them. The frames succeed or fail together.
    func write(_ frames: consuming FrameArray, in eventContext: inout NetworkContext.EventContext) -> Bool {
        do throws(NetworkError) {
            try lower.invokeSendStreamData(frames, from: self.identifier, in: &eventContext)
            return true
        } catch {
            return false
        }
    }

    func readFrames(minimumBytes: Int, maximumBytes: Int) -> FrameArray? {
        fromExternal { eventContext in
            readFrames(minimumBytes: minimumBytes, maximumBytes: maximumBytes, in: &eventContext)
        }
    }

    /// Reads frames using an event context the caller already holds.
    func readFrames(
        minimumBytes: Int,
        maximumBytes: Int,
        in eventContext: inout NetworkContext.EventContext
    ) -> FrameArray? {
        do throws(NetworkError) {
            return try lower.invokeReceiveStreamData(
                minimumBytes: minimumBytes,
                maximumBytes: maximumBytes,
                for: identifier,
                in: &eventContext
            )
        } catch {
            return nil
        }
    }

    func read(minimumBytes: Int, maximumBytes: Int) -> [UInt8]? {
        fromExternal { eventContext in
            read(minimumBytes: minimumBytes, maximumBytes: maximumBytes, in: &eventContext)
        }
    }

    /// Reads using an event context the caller already holds.
    func read(
        minimumBytes: Int,
        maximumBytes: Int,
        in eventContext: inout NetworkContext.EventContext
    ) -> [UInt8]? {
        do throws(NetworkError) {
            guard
                var frames = try lower.invokeReceiveStreamData(
                    minimumBytes: minimumBytes,
                    maximumBytes: maximumBytes,
                    for: identifier,
                    in: &eventContext
                )
            else {
                log.debug("No more stream data available")
                return nil
            }
            var returnBuffer: [UInt8]? = nil
            frames.iterateMutableFrames { frame in
                var buffer = [UInt8]()
                let length = frame.unclaimedLength
                if length > 0 {
                    _ = Deserializer.deserialize(&frame, claim: false) { read throws(DeserializationError) in
                        try read.buffer(&buffer, length: length)
                    }
                }
                if returnBuffer == nil {
                    returnBuffer = buffer
                } else {
                    returnBuffer?.append(contentsOf: buffer)
                }
                frame.finalize(success: true)
                return true
            }
            return returnBuffer
        } catch {
            return nil
        }
    }
}

// MARK: - Passthrough flows

// A flow with a parent above it. Where the top flows above serve the application's requests, these are
// the end of a stack that something else will sit on: a leaf, or a flow between a parent and a leaf. The
// flow's owner drives the stack while nothing is above it -- connecting it, and waiting for it to be
// ready -- and when the parent's connection is made by this one, the parent's stack attaches above and
// the flow passes data and events through. Passthrough flows hold no read or write requests of their own.

@available(Network 0.1.0, *)
final class PassthroughStreamEndpointFlowProtocol: OneToOneStreamProtocol {
    typealias UpperProtocol = BaseInboundStreamLinkage
    typealias LowerProtocol = BaseOutboundStreamLinkage

    var upper = UpperProtocol()
    var lower = LowerProtocol()

    /// Events recorded for the owning flow, and the hook that nudges it to consume them.
    var pending = EndpointFlowPendingEvents()
    var wakeFlow: ((inout NetworkContext.EventContext) -> Void)? = nil

    var log = NetworkLoggerState()
    private(set) var context: NetworkContext
    var identifier: InstanceIdentifier
    var eventManager = ProtocolEventManager()
    var passthroughEvents = false

    #if !NETWORK_EMBEDDED
    var metadata: AbstractProtocolMetadata? { nil }
    #endif

    /// Whether the stack below connected while nothing was above to tell.
    private var lowerConnected = false

    init(identifier: String = "", context: NetworkContext) {
        log.logPrefix = "[PassthroughStreamFlow:\(identifier)]"
        self.context = context
        self.identifier = .init(context: context, eventManager: &self.eventManager)
    }

    private func recordEvent(
        in eventContext: inout NetworkContext.EventContext,
        _ record: (inout EndpointFlowPendingEvents) -> Void
    ) {
        record(&self.pending)
        self.wakeFlow?(&eventContext)
    }

    private func recordStackEvent(_ event: NetworkProtocolEvent, in eventContext: inout NetworkContext.EventContext) {
        guard self.pending.record(stackEvent: event) else { return }
        log.debug("Received stack event: \(event)")
        self.wakeFlow?(&eventContext)
    }

    // MARK: Driven by the owning flow

    func start() {
        log.debug("Starting passthrough flow")
        fromExternal { eventContext in
            connectRequested(in: &eventContext)
            invokeConnect(in: &eventContext)
        }
    }

    /// Asks the stack beneath for `requested`.
    func getMetrics(_ requested: RequestedNetworkMetrics) -> NetworkMetrics? {
        fromExternal { eventContext in
            guard !lower.isDetached else { return nil }
            return lower.invokeGetMetrics(requestedNetworkMetric: requested, for: identifier, in: &eventContext)
        }
    }

    func stop() {
        log.debug("Stopping passthrough flow")
        fromExternal { eventContext in
            guard !lower.isDetached else { return }
            invokeDisconnect(error: nil, in: &eventContext)
        }
    }

    func abort(error: NetworkError? = nil) {
        log.debug("Aborting passthrough flow")
        fromExternal { eventContext in
            guard !lower.isDetached else { return }
            do throws(NetworkError) {
                try lower.invokeAbortOutbound(error: error, for: identifier, in: &eventContext)
                try lower.invokeAbortInbound(error: error, for: identifier, in: &eventContext)
            } catch {
                log.error("Failed to abort stream: \(error)")
            }
            invokeDisconnect(error: error, in: &eventContext)
        }
    }

    func invokeApplicationEvent(_ event: ApplicationEvent, in eventContext: inout NetworkContext.EventContext) {
        lower.invokeApplicationEvent(event: event, for: identifier, in: &eventContext)
    }

    func invokeGetMetadata<P: NetworkProtocol>() -> ProtocolMetadata<P>? {
        fromExternal { eventContext in
            lower.invokeGetMetadata(for: identifier, in: &eventContext)
        }
    }

    /// The data transfer counters of the protocols beneath this flow, or nil when the stack reports none. This is an
    /// external entry point; see `dataTransferSnapshot(in:)`.
    func dataTransferSnapshot() -> DataTransferSnapshot? {
        fromExternal { eventContext in
            dataTransferSnapshot(in: &eventContext)
        }
    }

    func dataTransferSnapshot(
        in eventContext: inout NetworkContext.EventContext
    ) -> DataTransferSnapshot? {
        guard
            case .dataTransferSnapshot(let snapshot)? = lower.invokeGetMetrics(
                requestedNetworkMetric: .dataTransferSnapshot,
                for: identifier,
                in: &eventContext
            )
        else { return nil }
        return snapshot
    }

    /// Detaches from the stack below, and hands this instance's event state back.
    func teardown(in eventContext: inout NetworkContext.EventContext) {
        guard !identifier.isNone else { return }
        wakeFlow = nil
        upper = .init()
        if !lower.isDetached {
            do throws(NetworkError) {
                try lower.invokeDetach(for: identifier, in: &eventContext)
            } catch {
                log.error("Failed to detach lower protocol: \(error)")
            }
            lower = .init()
        }
        unregisterEventManager(in: &eventContext)
    }

    // MARK: Events from below

    func connect(in eventContext: inout NetworkContext.EventContext) {
        lowerConnected = true
        if upper.isDetached {
            log.debug("Received connected event")
            recordEvent(in: &eventContext) { $0.connected = .some(nil) }
        } else {
            deliverConnectedEvent(in: &eventContext)
        }
    }

    /// The parent's stack asks to connect once it is attached. This stack may have connected already.
    func connect(for instance: InstanceIdentifier, in eventContext: inout NetworkContext.EventContext) {
        if lowerConnected {
            deliverConnectedEvent(in: &eventContext)
        } else if lower.protocolIsConnected(in: &eventContext) {
            if canCallConnect(requested: true, in: &eventContext) {
                connect(in: &eventContext)
            }
        } else {
            connectRequested(in: &eventContext)
            invokeConnect(in: &eventContext)
        }
    }

    func handleDisconnectedEvent(error: NetworkError?, in eventContext: inout NetworkContext.EventContext) {
        log.debug("Received disconnected event")
        // A disconnect that names no error is the network going down
        let disconnectError = error ?? .posix(ENETDOWN)
        recordEvent(in: &eventContext) {
            // A disconnect before the connect completed is reported as a failed connect, and it
            // also wakes any outstanding read.
            $0.connected = .some(disconnectError)
            $0.inboundDataAvailable = false
            $0.disconnected = disconnectError
            $0.disconnectedWithoutError = (error == nil)
        }
        if !upper.isDetached {
            deliverDisconnectedEvent(error: error, in: &eventContext)
        }
    }

    func handleInboundDataAvailableEvent(in eventContext: inout NetworkContext.EventContext) {
        recordEvent(in: &eventContext) { $0.inboundDataAvailable = true }
        if !upper.isDetached {
            deliverInboundDataAvailableEvent(in: &eventContext)
        }
    }

    func handleOutboundRoomAvailableEvent(in eventContext: inout NetworkContext.EventContext) {
        recordEvent(in: &eventContext) { $0.outputRoomAvailable = true }
        if !upper.isDetached {
            deliverOutboundRoomAvailableEvent(in: &eventContext)
        }
    }

    func handleInboundAbortedEvent(error: NetworkError?, in eventContext: inout NetworkContext.EventContext) {
        if !upper.isDetached {
            upper.deliverInboundAbortedEvent(error: error, from: identifier, in: &eventContext)
        }
    }

    func handleOutboundAbortedEvent(error: NetworkError?, in eventContext: inout NetworkContext.EventContext) {
        if !upper.isDetached {
            upper.deliverOutboundAbortedEvent(error: error, from: identifier, in: &eventContext)
        }
    }

    func handleNetworkProtocolEvent(
        _ event: NetworkProtocolEvent,
        in eventContext: inout NetworkContext.EventContext
    ) -> HandleNetworkEventResult {
        recordStackEvent(event, in: &eventContext)
        if case .delayStartChildFlow = event.internalEvent { return .consumed }
        return upper.isDetached ? .consumed : .unconsumed
    }

    // MARK: Data from above, passed down

    func receiveStreamData(
        minimumBytes: Int,
        maximumBytes: Int,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) -> FrameArray? {
        try lower.invokeReceiveStreamData(
            minimumBytes: minimumBytes,
            maximumBytes: maximumBytes,
            for: identifier,
            in: &eventContext
        )
    }

    func getOutboundStreamDataRoomAvailable(
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) -> Int {
        try lower.invokeGetOutboundStreamDataRoomAvailable(for: identifier, in: &eventContext)
    }

    func sendStreamData(
        _ streamData: consuming FrameArray,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) {
        try lower.invokeSendStreamData(streamData, from: identifier, in: &eventContext)
    }
}

@available(Network 0.1.0, *)
extension PassthroughStreamEndpointFlowProtocol {
    /// The linkage the protocol below holds in order to reach this one.
    var asUpper: BaseInboundStreamLinkage {
        .init(identifier: identifier, storage: nil, protocolType: .endpointFlowPassthrough(.init(self)))
    }

    /// The linkage the protocol above holds in order to reach this one.
    var asLower: BaseOutboundStreamLinkage {
        .init(identifier: identifier, storage: nil, protocolType: .endpointFlowPassthrough(.init(self)))
    }

    /// Attaches the stack below, in both directions.
    func attachLower(
        _ lowerProtocol: BaseOutboundStreamLinkage,
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?
    ) throws(NetworkError) {
        var mutableSelf = self
        let overrideUpperLinkage = try mutableSelf.attachLowerProtocol(lowerProtocol)
        try lowerProtocol.invokeAttachUpperProtocol(
            overrideUpperLinkage ?? asUpper,
            remote: remote,
            local: local,
            parameters: parameters,
            path: path
        )
    }
}

@available(Network 0.1.0, *)
final class PassthroughDatagramEndpointFlowProtocol: OneToOneDatagramProtocol {
    typealias UpperProtocol = BaseInboundDatagramLinkage
    typealias LowerProtocol = BaseOutboundDatagramLinkage

    var upper = UpperProtocol()
    var lower = LowerProtocol()

    /// Events recorded for the owning flow, and the hook that nudges it to consume them.
    var pending = EndpointFlowPendingEvents()
    var wakeFlow: ((inout NetworkContext.EventContext) -> Void)? = nil

    var log = NetworkLoggerState()
    private(set) var context: NetworkContext
    var identifier: InstanceIdentifier
    var eventManager = ProtocolEventManager()
    var passthroughEvents = false

    #if !NETWORK_EMBEDDED
    var metadata: AbstractProtocolMetadata? { nil }
    #endif

    /// Whether the stack below connected while nothing was above to tell.
    private var lowerConnected = false

    init(identifier: String = "", context: NetworkContext) {
        log.logPrefix = "[PassthroughDatagramFlow:\(identifier)]"
        self.context = context
        self.identifier = .init(context: context, eventManager: &self.eventManager)
    }

    private func recordEvent(
        in eventContext: inout NetworkContext.EventContext,
        _ record: (inout EndpointFlowPendingEvents) -> Void
    ) {
        record(&self.pending)
        self.wakeFlow?(&eventContext)
    }

    private func recordStackEvent(_ event: NetworkProtocolEvent, in eventContext: inout NetworkContext.EventContext) {
        guard self.pending.record(stackEvent: event) else { return }
        log.debug("Received stack event: \(event)")
        self.wakeFlow?(&eventContext)
    }

    // MARK: Driven by the owning flow

    func start() {
        log.debug("Starting passthrough flow")
        fromExternal { eventContext in
            connectRequested(in: &eventContext)
            invokeConnect(in: &eventContext)
        }
    }

    /// Asks the stack beneath for `requested`.
    func getMetrics(_ requested: RequestedNetworkMetrics) -> NetworkMetrics? {
        fromExternal { eventContext in
            guard !lower.isDetached else { return nil }
            return lower.invokeGetMetrics(requestedNetworkMetric: requested, for: identifier, in: &eventContext)
        }
    }

    func stop() {
        log.debug("Stopping passthrough flow")
        fromExternal { eventContext in
            guard !lower.isDetached else { return }
            invokeDisconnect(error: nil, in: &eventContext)
        }
    }

    func abort(error: NetworkError? = nil) {
        log.debug("Aborting passthrough flow")
        fromExternal { eventContext in
            invokeDisconnect(error: error, in: &eventContext)
        }
    }

    func invokeApplicationEvent(_ event: ApplicationEvent, in eventContext: inout NetworkContext.EventContext) {
        lower.invokeApplicationEvent(event: event, for: identifier, in: &eventContext)
    }

    func invokeGetMetadata<P: NetworkProtocol>() -> ProtocolMetadata<P>? {
        fromExternal { eventContext in
            lower.invokeGetMetadata(for: identifier, in: &eventContext)
        }
    }

    /// The data transfer counters of the protocols beneath this flow, or nil when the stack reports none. This is an
    /// external entry point; see `dataTransferSnapshot(in:)`.
    func dataTransferSnapshot() -> DataTransferSnapshot? {
        fromExternal { eventContext in
            dataTransferSnapshot(in: &eventContext)
        }
    }

    func dataTransferSnapshot(
        in eventContext: inout NetworkContext.EventContext
    ) -> DataTransferSnapshot? {
        guard
            case .dataTransferSnapshot(let snapshot)? = lower.invokeGetMetrics(
                requestedNetworkMetric: .dataTransferSnapshot,
                for: identifier,
                in: &eventContext
            )
        else { return nil }
        return snapshot
    }

    /// Detaches from the stack below, and hands this instance's event state back.
    func teardown(in eventContext: inout NetworkContext.EventContext) {
        guard !identifier.isNone else { return }
        wakeFlow = nil
        upper = .init()
        if !lower.isDetached {
            do throws(NetworkError) {
                try lower.invokeDetach(for: identifier, in: &eventContext)
            } catch {
                log.error("Failed to detach lower protocol: \(error)")
            }
            lower = .init()
        }
        unregisterEventManager(in: &eventContext)
    }

    // MARK: Events from below

    func connect(in eventContext: inout NetworkContext.EventContext) {
        lowerConnected = true
        if upper.isDetached {
            log.debug("Received connected event")
            recordEvent(in: &eventContext) { $0.connected = .some(nil) }
        } else {
            deliverConnectedEvent(in: &eventContext)
        }
    }

    /// The parent's stack asks to connect once it is attached. This stack may have connected already.
    func connect(for instance: InstanceIdentifier, in eventContext: inout NetworkContext.EventContext) {
        if lowerConnected {
            deliverConnectedEvent(in: &eventContext)
        } else if lower.protocolIsConnected(in: &eventContext) {
            if canCallConnect(requested: true, in: &eventContext) {
                connect(in: &eventContext)
            }
        } else {
            connectRequested(in: &eventContext)
            invokeConnect(in: &eventContext)
        }
    }

    func handleDisconnectedEvent(error: NetworkError?, in eventContext: inout NetworkContext.EventContext) {
        log.debug("Received disconnected event")
        // A disconnect that names no error is the network going down
        let disconnectError = error ?? .posix(ENETDOWN)
        recordEvent(in: &eventContext) {
            // A disconnect before the connect completed is reported as a failed connect, and it
            // also wakes any outstanding read.
            $0.connected = .some(disconnectError)
            $0.inboundDataAvailable = false
            $0.disconnected = disconnectError
            $0.disconnectedWithoutError = (error == nil)
        }
        if !upper.isDetached {
            deliverDisconnectedEvent(error: error, in: &eventContext)
        }
    }

    func handleInboundDataAvailableEvent(in eventContext: inout NetworkContext.EventContext) {
        recordEvent(in: &eventContext) { $0.inboundDataAvailable = true }
        if !upper.isDetached {
            deliverInboundDataAvailableEvent(in: &eventContext)
        }
    }

    func handleOutboundRoomAvailableEvent(in eventContext: inout NetworkContext.EventContext) {
        recordEvent(in: &eventContext) { $0.outputRoomAvailable = true }
        if !upper.isDetached {
            deliverOutboundRoomAvailableEvent(in: &eventContext)
        }
    }

    func handleNetworkProtocolEvent(
        _ event: NetworkProtocolEvent,
        in eventContext: inout NetworkContext.EventContext
    ) -> HandleNetworkEventResult {
        recordStackEvent(event, in: &eventContext)
        if case .delayStartChildFlow = event.internalEvent { return .consumed }
        return upper.isDetached ? .consumed : .unconsumed
    }

    // MARK: Data from above, passed down

    func receiveDatagrams(
        maximumDatagramCount: Int,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) -> FrameArray? {
        try invokeReceiveDatagrams(maximumDatagramCount: maximumDatagramCount, in: &eventContext)
    }

    func getDatagramsToSend(
        maximumDatagramCount: Int,
        minimumDatagramSize: Int,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) -> FrameArray? {
        try invokeGetDatagramsToSend(
            maximumDatagramCount: maximumDatagramCount,
            minimumDatagramSize: minimumDatagramSize,
            in: &eventContext
        )
    }

    func sendDatagrams(
        _ datagrams: consuming FrameArray,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) {
        try invokeSendDatagrams(datagrams, in: &eventContext)
    }
}

@available(Network 0.1.0, *)
extension PassthroughDatagramEndpointFlowProtocol {
    /// The linkage the protocol below holds in order to reach this one.
    var asUpper: BaseInboundDatagramLinkage {
        .init(identifier: identifier, storage: nil, protocolType: .endpointFlowPassthrough(.init(self)))
    }

    /// The linkage the protocol above holds in order to reach this one.
    var asLower: BaseOutboundDatagramLinkage {
        .init(identifier: identifier, storage: nil, protocolType: .endpointFlowPassthrough(.init(self)))
    }

    /// Attaches the stack below, in both directions.
    func attachLower(
        _ lowerProtocol: BaseOutboundDatagramLinkage,
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?
    ) throws(NetworkError) {
        var mutableSelf = self
        let overrideUpperLinkage = try mutableSelf.attachLowerProtocol(lowerProtocol)
        try lowerProtocol.invokeAttachUpperProtocol(
            overrideUpperLinkage ?? asUpper,
            remote: remote,
            local: local,
            parameters: parameters,
            path: path
        )
    }
}

// MARK: - Inbound flow handlers

/// The top of a multiplexing connection's own stack, as opposed to one of its flows.
@available(Network 0.1.0, *)
class InboundEndpointFlowProtocol<LinkageFamily: DataLinkageFamily>: InboundFlowHandler, LoggableProtocol
where LinkageFamily.Listener.PairedUpperLinkage == LinkageFamily.InboundFlow {
    typealias LowerProtocol = LinkageFamily.Listener

    // Recorded for the owning flow and consumed by its drain; see `EndpointFlowPendingEvents`.
    var pending = EndpointFlowPendingEvents()
    var wakeFlow: ((inout NetworkContext.EventContext) -> Void)? = nil

    var log = NetworkLoggerState()
    private(set) var context: NetworkContext
    var identifier: InstanceIdentifier
    var eventManager = ProtocolEventManager()
    var lower = LowerProtocol()

    init(identifier: String = "", context: NetworkContext) {
        log.logPrefix = "[InboundEndpointFlowProtocol:\(identifier)]"
        self.context = context
        self.identifier = .init(context: context, eventManager: &self.eventManager)
    }

    /// Records an event and asks the flow to consume it.
    private func recordEvent(
        in eventContext: inout NetworkContext.EventContext,
        _ record: (inout EndpointFlowPendingEvents) -> Void
    ) {
        record(&self.pending)
        self.wakeFlow?(&eventContext)
    }

    private func recordStackEvent(_ event: NetworkProtocolEvent, in eventContext: inout NetworkContext.EventContext) {
        guard self.pending.record(stackEvent: event) else { return }
        log.debug("Received stack event: \(event)")
        self.wakeFlow?(&eventContext)
    }

    func attachLowerProtocol(
        _ lowerProtocol: LowerProtocol
    ) throws(NetworkError) -> LowerProtocol.PairedUpperLinkage? {
        guard lower.isDetached else {
            throw NetworkError.posix(EALREADY)
        }
        lower = lowerProtocol
        return nil
    }

    func handleConnectedEvent(
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        log.debug("Received connected event")
        recordEvent(in: &eventContext) { $0.connected = .some(nil) }
    }

    func handleDisconnectedEvent(
        error: NetworkError?,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        log.debug("Received disconnected event")
        // A disconnect that names no error is the network going down
        let disconnectError = error ?? .posix(ENETDOWN)
        recordEvent(in: &eventContext) {
            // A disconnect before the handshake completed is reported as a failed connect.
            $0.connected = .some(disconnectError)
            $0.disconnected = disconnectError
            $0.disconnectedWithoutError = (error == nil)
        }
    }

    func handleNetworkProtocolEvent(
        event: NetworkProtocolEvent,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        log.debug("Received network protocol event: \(event)")
        recordStackEvent(event, in: &eventContext)
    }

    func handleNewInboundFlowEvent(
        flowInstance: InstanceIdentifier,
        flowMetadata: AbstractProtocolMetadata?,
        for instance: InstanceIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        log.debug("Received new inbound flow event for instance \(flowInstance)")
        // The flow is only recorded here. Building something for the application to use means
        // creating another channel, which borrows this one's flow, so it has to happen once the
        // drain has let go of it.
        recordEvent(in: &eventContext) {
            $0.inboundFlows.append(PendingInboundFlow(instance: flowInstance, metadata: flowMetadata))
        }
    }

    /// Brings the connection up.
    public func start() {
        log.debug("Starting connection flow")
        fromExternal { eventContext in
            lower.invokeConnect(for: identifier, in: &eventContext)
        }
    }

    /// Closes the connection gracefully.
    public func stop() {
        log.debug("Stopping connection flow")
        fromExternal { eventContext in
            lower.invokeDisconnect(error: nil, for: identifier, in: &eventContext)
        }
    }

    /// Closes the connection without waiting for it to drain.
    public func abort(error: NetworkError? = nil) {
        log.debug("Aborting connection flow")
        fromExternal { eventContext in
            lower.invokeDisconnect(error: error, for: identifier, in: &eventContext)
        }
    }

    public func invokeApplicationEvent(_ event: ApplicationEvent, in eventContext: inout NetworkContext.EventContext) {
        lower.invokeApplicationEvent(event: event, for: identifier, in: &eventContext)
    }

    /// Detaches from the connection and hands this instance's event state back.
    ///
    /// Nothing sits above this, so no lower linkage releases the state on its behalf; see
    /// `TopProtocolHandler.teardown(in:)`, which this mirrors for a listener-backed instance.
    public func teardown(in eventContext: inout NetworkContext.EventContext) {
        guard !identifier.isNone else { return }
        self.wakeFlow = nil
        do throws(NetworkError) {
            try lower.invokeDetach(for: identifier, in: &eventContext)
            lower = .init()
        } catch {
            log.error("Failed to detach lower protocol: \(error)")
        }
        unregisterEventManager(in: &eventContext)
    }
}

@available(Network 0.1.0, *)
extension InboundEndpointFlowProtocol {
    /// The metadata published by a protocol below this flow, or `nil` if that protocol is not
    /// present or has published nothing yet.
    ///
    /// Mirrors `TopProtocol.invokeGetMetadata()`. This type is not a `TopProtocol`, having no data
    /// path of its own, but it does have a lower linkage to walk -- and for a QUIC connection that
    /// linkage is where the connection's metadata lives.
    func invokeGetMetadata<P: NetworkProtocol>() -> ProtocolMetadata<P>? {
        identifier.fromExternal(in: &context.eventContext) { eventContext in
            lower.invokeGetMetadata(for: self.identifier, in: &eventContext)
        }
    }
}

@available(Network 0.1.0, *)
final class InboundStreamEndpointFlowProtocol: InboundEndpointFlowProtocol<BaseStreamLinkageFamily> {}

@available(Network 0.1.0, *)
final class InboundDatagramEndpointFlowProtocol: InboundEndpointFlowProtocol<BaseDatagramLinkageFamily> {}
