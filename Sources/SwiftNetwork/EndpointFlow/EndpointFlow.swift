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

#if canImport(BasicContainers)
import BasicContainers
internal import DequeModule
#endif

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

#if canImport(Synchronization)
internal import Synchronization
#endif

/// The owner of an `EndpointFlow`.
///
/// A flow is a non-copyable struct, so the stack cannot capture it in the escaping callbacks it
/// used to store. Instead the stack records events as facts and reaches the flow back through its
/// owner, which is a class and can be captured freely.
@available(Network 0.1.0, *)
protocol EndpointFlowParent: AnyObject {
    /// Runs `body` with exclusive access to the owned flow.
    ///
    /// Returns `nil` without running `body` when a flow call is already in progress. That is not
    /// a failure: the events the caller wanted the flow to see are recorded on the flow protocol,
    /// and the call already running drains them on its way out.
    func withFlow<R>(_ body: (inout EndpointFlow) -> R) -> R?

    /// Arranges for the owner to call `flushWrites()` on the flow once the flow call now running
    /// returns.
    ///
    /// Used when a flush task finds the flow in use. The task cannot retry: a scheduler that runs
    /// deferred work inline runs the task inside the call that holds the flow, so a retry would
    /// recurse without end.
    func deferWriteFlush()

    /// Asks the owned flow to consume the events the stack has recorded for it.
    func drainFlowEvents(in eventContext: inout NetworkContext.EventContext)

    /// Hands the owner a flow the peer opened on a multiplexing connection.
    ///
    /// Called from the drain, so the flow is still held: an implementation that needs to build
    /// another channel has to defer, because doing so borrows this owner's flow.
    func receiveInboundFlow(_ inboundFlow: PendingInboundFlow)

    func receiveStackSignals(
        _ signals: EndpointFlowStackSignals,
        handshakeReports: [ProtocolEstablishmentReport],
        delayStartChildFlow: Bool?,
        otherEvents: [NetworkProtocolEvent]
    )
}

@available(Network 0.1.0, *)
extension EndpointFlowParent {
    /// Only a multiplexing connection receives inbound flows; everything else ignores them.
    func receiveInboundFlow(_ inboundFlow: PendingInboundFlow) {}

    func receiveStackSignals(
        _ signals: EndpointFlowStackSignals,
        handshakeReports: [ProtocolEstablishmentReport],
        delayStartChildFlow: Bool?,
        otherEvents: [NetworkProtocolEvent]
    ) {}
}

@available(Network 0.1.0, *)
struct EndpointFlow: ~Copyable {

    /// The flow's on/off state, kept together in one byte.
    struct Flags: OptionSet {
        let rawValue: UInt8
        /// A task is already queued to hand the queued requests to the stack.
        static let writeFlushScheduled = Flags(rawValue: 1 << 0)
        /// The stack's connected event is held while a Fast Open attempt is in flight.
        static let holdsConnect = Flags(rawValue: 1 << 1)
        /// The stack connected while the flow held its connect, so the flow completes once the hold ends.
        static let connectIsHeld = Flags(rawValue: 1 << 2)
        /// A disconnect while the connect is held is held too, for another attempt to take over.
        static let holdsDisconnect = Flags(rawValue: 1 << 3)
        static let cancelRequested = Flags(rawValue: 1 << 4)
        static let teardownComplete = Flags(rawValue: 1 << 5)
        /// The flow is made for a joining flow, which uses the connection's hooks.
        static let reuse = Flags(rawValue: 1 << 6)

        /// Everything a Fast Open hold keeps, which is cleared in one step.
        static let fastOpenHold: Flags = [.holdsConnect, .connectIsHeld, .holdsDisconnect]

        mutating func set(_ member: Flags, to isOn: Bool) {
            if isOn { insert(member) } else { remove(member) }
        }
    }
    var flags: Flags = []

    /// State used to emit logs on the data path.
    public var log = NetworkLoggerState()

    enum State: Equatable, Sendable {
        /// The initial state prior to start.
        case setup
        /// Waiting connections haven't yet been started, or don't have a viable network.
        case waiting(NetworkError)
        /// Preparing connections are actively establishing the connection.
        case preparing
        /// Ready connections can send and receive data.
        case ready
        /// Failed connections are disconnected and can no longer send or receive data.
        case failed(NetworkError)
        /// Cancelled connections have been invalidated by the client and send no more events.
        case cancelled

        public static func == (lhs: State, rhs: State) -> Bool {
            switch (lhs, rhs) {
            case (.setup, .setup):
                return true
            case (.waiting, .waiting):
                return true
            case (.preparing, .preparing):
                return true
            case (.ready, .ready):
                return true
            case (.failed, .failed):
                return true
            case (.cancelled, .cancelled):
                return true
            default:
                return false
            }
        }
    }
    static internal let globalInstanceCounter = NetworkMutex<UInt64>(1)
    static var nextInstanceCounter: UInt64 {
        var identifier: UInt64 = 0
        globalInstanceCounter.withLock {
            identifier = $0
            $0 += 1
        }
        return identifier
    }

    let localEndpoint: Endpoint
    let remoteEndpoint: Endpoint
    let parameters: Parameters
    let context: NetworkContext
    let identifier: UInt64
    var writeRequests = NetworkUniqueDeque<WriteRequest>()
    /// Whether a task is already queued to hand the queued requests to the stack.
    var isWriteFlushScheduled: Bool {
        get { flags.contains(.writeFlushScheduled) }
        set { flags.set(.writeFlushScheduled, to: newValue) }
    }
    var readRequests = NetworkUniqueDeque<ReadRequest>()
    var stateUpdateHandler: ((State) -> Void)? = nil
    /// Whether the stack's connected event is held while a Fast Open attempt is in flight: the stack is connected
    /// enough to take the data that goes with the first packet, but the connection is not ready until the attempt is.
    var holdsConnect: Bool {
        get { flags.contains(.holdsConnect) }
        set { flags.set(.holdsConnect, to: newValue) }
    }
    /// Whether the stack connected while the flow held its connect, so it completes once the hold ends.
    var connectIsHeld: Bool {
        get { flags.contains(.connectIsHeld) }
        set { flags.set(.connectIsHeld, to: newValue) }
    }
    /// Whether a disconnect while the connect is held is only the end of the attempt the flow was attached to, which the
    /// flow goes on from with another, rather than a failure of the flow.
    var holdsDisconnect: Bool {
        get { flags.contains(.holdsDisconnect) }
        set { flags.set(.holdsDisconnect, to: newValue) }
    }
    /// A disconnect that came while the connect was held, which ended that attempt.
    var heldDisconnect: NetworkError? = nil
    var cancelRequested: Bool {
        get { flags.contains(.cancelRequested) }
        set { flags.set(.cancelRequested, to: newValue) }
    }
    var teardownComplete: Bool {
        get { flags.contains(.teardownComplete) }
        set { flags.set(.teardownComplete, to: newValue) }
    }
    var handshakeReports: [ProtocolEstablishmentReport] = []
    var reuse: Bool { flags.contains(.reuse) }
    var _state: State
    var state: State {
        get {
            _state
        }
        set {
            _state = newValue
            privateStorage.handleStateChange(_state)
            if let stateUpdateHandler {
                self.parameters.context.async {
                    stateUpdateHandler(newValue)
                }
            }
        }
    }

    let connectionID: SystemUUID
    #if !NETWORK_NO_SWIFT_QUIC
    var quicConnectionInstance = InstanceIdentifier()
    var quicStreamListenerLinkage: BaseStreamListenerLinkage? = nil

    /// The connection-level flow for QUIC datagrams, when the stack negotiated them.
    ///
    /// `flowProtocol` already holds the stream side, and a QUIC connection can carry both, so the
    /// datagram side is held here rather than displacing it.
    var quicDatagramConnectionFlow: InboundDatagramEndpointFlowProtocol? = nil
    #endif

    var privateStorage = EndpointFlowPrivateStorage()

    /// The hooks that build an application protocol for one stream of a QUIC connection, for a
    /// stack that names a protocol the framework cannot build itself.
    ///
    /// Held in a box because the connection and every flow that joins it share one: setting a hook
    /// is a queue hop, and a stream can be opened before that hop runs, so a stream built in the
    /// meantime still has to see it.
    ///
    /// The two directions are not symmetric. A stream the peer opened already exists, so whoever
    /// owns the protocol attaches it: only the owner holds the instance whose lower linkage has to
    /// be set, and setting it directly is what keeps the stream from being paired a second time. A
    /// stream opened locally does not exist yet, so the owner only builds the instance and the
    /// framework opens the stream and wires both ends.
    final class StreamApplicationProtocols {
        /// Builds the protocol for a stream the peer opened, binds it onto that stream, and
        /// returns the linkage the stream's flow attaches to.
        typealias InboundProvider = (
            _ streamListener: BaseStreamListenerLinkage,
            _ flowInstance: InstanceIdentifier,
            _ context: NetworkContext
        ) throws(NetworkError) -> BaseOutboundStreamLinkage

        /// Builds the protocol for a stream being opened on the connection.
        typealias Factory = (
            _ context: NetworkContext
        ) throws(NetworkError) -> (upper: BaseInboundStreamLinkage, lower: BaseOutboundStreamLinkage)

        var inboundProvider: InboundProvider?
        var factory: Factory?
    }

    /// The application-protocol hooks shared by this connection and its streams.
    let streamApplicationProtocols: StreamApplicationProtocols

    // Owns the protocol instances backing this flow's stack, and hands back the linkages used to
    // wire them together. This is the context's shared storage, so instances can outlive an
    // individual flow.
    //
    // A reused flow takes the same storage as the flow it reuses, since it opens another stream on
    // that flow's existing connection rather than building a new stack.
    var storage: BaseNetworkProtocolStorage

    enum FlowProtocol {
        case stream(StreamEndpointFlowProtocol)
        case datagram(DatagramEndpointFlowProtocol)
        case inboundStream(InboundStreamEndpointFlowProtocol)
        case inboundDatagram(InboundDatagramEndpointFlowProtocol)
        case passthroughStream(PassthroughStreamEndpointFlowProtocol)
        case passthroughDatagram(PassthroughDatagramEndpointFlowProtocol)

        var identifier: InstanceIdentifier {
            switch self {
            case .stream(let flowProtocol): return flowProtocol.identifier
            case .datagram(let flowProtocol): return flowProtocol.identifier
            case .inboundStream(let flowProtocol): return flowProtocol.identifier
            case .inboundDatagram(let flowProtocol): return flowProtocol.identifier
            case .passthroughStream(let flowProtocol): return flowProtocol.identifier
            case .passthroughDatagram(let flowProtocol): return flowProtocol.identifier
            }
        }
    }

    /// The metadata published by a protocol in this flow's stack, or `nil` if that protocol is not
    /// present or has published nothing yet.
    func getMetadata<P: NetworkProtocol>() -> ProtocolMetadata<P>? {
        switch self.flowProtocol {
        case .stream(let flow):
            return flow.invokeGetMetadata()
        case .datagram(let flow):
            return flow.invokeGetMetadata()
        case .inboundStream(let flow):
            return flow.invokeGetMetadata()
        case .passthroughStream(let flow):
            return flow.invokeGetMetadata()
        case .inboundDatagram(let flow):
            return flow.invokeGetMetadata()
        case .passthroughDatagram(let flow):
            return flow.invokeGetMetadata()
        case .none:
            return nil
        }
    }

    /// Whether the flow has no data path of its own: a multiplexing connection's flows are opened from
    /// it, and a passthrough flow's data belongs to the parent above it.
    var hasNoDataPath: Bool {
        switch self.flowProtocol {
        case .inboundStream, .inboundDatagram, .passthroughStream, .passthroughDatagram: return true
        case .stream, .datagram, .none: return false
        }
    }

    var isInboundFlowHandler: Bool {
        switch self.flowProtocol {
        case .inboundStream, .inboundDatagram: return true
        case .stream, .datagram, .passthroughStream, .passthroughDatagram, .none: return false
        }
    }
    var flowProtocol: FlowProtocol? = nil

    /// The lower-layer flow instance this flow adopts instead of opening a new one.
    ///
    /// Set when joining a flow the peer opened: the stack already has an instance for it, so the
    /// flow protocol attaches to that rather than asking the connection for a fresh one.
    let adoptedInboundFlowInstance: InstanceIdentifier?

    init(
        existing flow: borrowing EndpointFlow,
        uuid: SystemUUID,
        adopting adoptedInboundFlowInstance: InstanceIdentifier? = nil
    ) {
        self.adoptedInboundFlowInstance = adoptedInboundFlowInstance
        self.localEndpoint = flow.localEndpoint
        self.remoteEndpoint = flow.remoteEndpoint
        self.parameters = flow.parameters
        self.context = flow.parameters.context
        self._state = .setup
        self.connectionID = uuid
        self.flags = [.reuse]
        self.identifier = EndpointFlow.nextInstanceCounter
        self.storage = flow.storage
        self.context.acquireProtocolStorage()
        #if !NETWORK_NO_SWIFT_QUIC
        self.quicConnectionInstance = flow.quicConnectionInstance
        self.quicStreamListenerLinkage = flow.quicStreamListenerLinkage
        // The connection, not the joining flow, owns the datagram side.
        self.quicDatagramConnectionFlow = nil
        #endif
        // A joining flow builds a stream on this connection, so it uses the connection's hooks.
        self.streamApplicationProtocols = flow.streamApplicationProtocols
        self.privateStorage.initForReuse(flow)
    }

    init(endpoint: Endpoint, parameters: Parameters, uuid: SystemUUID) {
        self.streamApplicationProtocols = StreamApplicationProtocols()
        self.localEndpoint = parameters.localAddress ?? Endpoint(address: IPv4Address.any, port: 0)
        self.remoteEndpoint = endpoint
        self.parameters = parameters
        self.context = parameters.context
        self._state = .setup
        self.connectionID = uuid
        self.identifier = EndpointFlow.nextInstanceCounter
        self.adoptedInboundFlowInstance = nil
        self.storage = self.context.acquireProtocolStorage()
    }

    init(remoteEndpoint: Endpoint, localEndpoint: Endpoint, parameters: Parameters, uuid: SystemUUID) {
        self.streamApplicationProtocols = StreamApplicationProtocols()
        self.localEndpoint = localEndpoint
        self.remoteEndpoint = remoteEndpoint
        self.parameters = parameters
        self.context = parameters.context
        self._state = .setup
        self.connectionID = uuid
        self.identifier = EndpointFlow.nextInstanceCounter
        self.adoptedInboundFlowInstance = nil
        self.storage = self.context.acquireProtocolStorage()
    }

    deinit {
        context.releaseProtocolStorage()
    }

    public var debugDescription: String {
        "C\(self.identifier) [\(self.state)]"
    }

    mutating func start<P: EndpointFlowParent>(_ parent: P) {
        parameters.context.assert()
        if self.state == .setup {
            do throws(NetworkError) {
                try self.startOnQueue(parent)
            } catch {
                self.state = .failed(error)
            }
            // Bringing up the stack can complete the connect synchronously: `invokeConnect` drains
            // the event queue before returning, so the connected event is usually already recorded
            // by the time we get here.
            self.drainPendingEvents(parent)
        }
    }

    // MARK: Pending event draining

    /// Consumes the events the stack has recorded on the active flow protocol.
    ///
    /// This is an external entry point, used when nothing else is holding the event context; see
    /// `drainPendingEvents(in:_:)`.
    mutating func drainPendingEvents<P: EndpointFlowParent>(_ parent: P) {
        guard self.hasPendingEvents else { return }
        fromExternalOnFlow { eventContext, flow in
            flow.drainPendingEvents(in: &eventContext, parent)
        }
    }

    /// Consumes the recorded events using an event context the caller already holds.
    ///
    /// Consuming an event calls back into the stack, which can record further events before
    /// returning, so this loops until the flow protocol has nothing left to report.
    mutating func drainPendingEvents<P: EndpointFlowParent>(
        in eventContext: inout NetworkContext.EventContext,
        _ parent: P
    ) {
        while let events = self.takePendingEvents() {
            // Ordering matches the order the stack used to invoke the equivalent completions in:
            // connect result first, then a wakeup for any outstanding read, then outbound room,
            // then the disconnect itself. `disconnected` is last because it is what moves the flow
            // out of `.ready`, and the earlier steps need to run while it still is.
            self.handshakeReports.append(contentsOf: events.handshakeReports)
            if !events.stackSignals.isEmpty || !events.handshakeReports.isEmpty || events.delayStartChildFlow != nil
                || !events.otherEvents.isEmpty
            {
                parent.receiveStackSignals(
                    events.stackSignals,
                    handshakeReports: events.handshakeReports,
                    delayStartChildFlow: events.delayStartChildFlow,
                    otherEvents: events.otherEvents
                )
            }
            #if !NETWORK_EMBEDDED
            // The connected event of a transport that connects ahead of the connection comes with the event that says so
            for event in events.otherEvents {
                if let fastOpen = event.customEvent as? EndpointFlowFastOpenEvent {
                    switch fastOpen {
                    case .waitingForOutboundDataAvailability: self.holdsConnect = true
                    case .connectedAfterFastOpen:
                        // A protocol connects once, so the start the held connect was for completes now
                        let wasHeld = self.connectIsHeld
                        let held = self.heldDisconnect
                        self.endFastOpenHold()
                        if wasHeld, self.state == .preparing {
                            self.startCompleted(nil, in: &eventContext)
                        }
                        // A disconnect that was held for a replacement attempt has no one to take it over now
                        if let held, !self.cancelRequested {
                            self.handleDisconnected(held, withoutError: false, in: &eventContext)
                        }
                    }
                }
            }
            #endif
            // A disconnect of the attempt the held connect is for is held too, for another attempt to take over. It
            // also reports a failed connect, which must not fail the flow ahead of it.
            let disconnectIsHeld =
                events.disconnected != nil && self.holdsDisconnect && self.connectIsHeld && !self.cancelRequested
            if let connectedError = events.connected, self.state == .preparing, !disconnectIsHeld {
                if connectedError == nil, self.holdsConnect {
                    self.connectIsHeld = true
                } else {
                    self.startCompleted(connectedError, in: &eventContext)
                }
            }
            if let additionalDataAvailable = events.inboundDataAvailable, self.state == .ready,
                !self.hasNoDataPath
            {
                self.inputAvailable(additionalDataAvailable, in: &eventContext)
            }
            if events.outputRoomAvailable, self.state == .ready, !self.hasNoDataPath {
                self.outputAvailable(in: &eventContext)
            }
            for inboundFlow in events.inboundFlows {
                parent.receiveInboundFlow(inboundFlow)
            }
            if let disconnectError = events.disconnected, disconnectIsHeld {
                self.heldDisconnect = disconnectError
            } else if let disconnectError = events.disconnected {
                self.handleDisconnected(
                    disconnectError,
                    withoutError: events.disconnectedWithoutError,
                    in: &eventContext
                )
            }
        }
    }

    private var hasPendingEvents: Bool {
        switch self.flowProtocol {
        case .stream(let flow): return !flow.pending.isEmpty
        case .datagram(let flow): return !flow.pending.isEmpty
        case .inboundStream(let flow): return !flow.pending.isEmpty
        case .passthroughStream(let flow): return !flow.pending.isEmpty
        case .inboundDatagram(let flow): return !flow.pending.isEmpty
        case .passthroughDatagram(let flow): return !flow.pending.isEmpty
        case .none: return false
        }
    }

    /// Removes and returns the recorded events, or `nil` when there are none.
    private func takePendingEvents() -> EndpointFlowPendingEvents? {
        func take(_ pending: inout EndpointFlowPendingEvents) -> EndpointFlowPendingEvents? {
            guard !pending.isEmpty else { return nil }
            defer { pending = EndpointFlowPendingEvents() }
            return pending
        }
        switch self.flowProtocol {
        case .stream(let flow): return take(&flow.pending)
        case .datagram(let flow): return take(&flow.pending)
        case .inboundStream(let flow): return take(&flow.pending)
        case .passthroughStream(let flow): return take(&flow.pending)
        case .inboundDatagram(let flow): return take(&flow.pending)
        case .passthroughDatagram(let flow): return take(&flow.pending)
        case .none: return nil
        }
    }

    /// Handles the peer disconnecting.
    ///
    /// A graceful `cancel()` defers teardown until the lower layer confirms the disconnect, so
    /// after cancel this finishes that teardown; before cancel it fails the flow.
    private mutating func handleDisconnected(
        _ error: NetworkError,
        withoutError: Bool,
        in eventContext: inout NetworkContext.EventContext
    ) {
        if self.cancelRequested {
            let description = self.debugDescription
            Logger.connection.debug(
                "EndpointFlow: \(description) disconnected event received, tearing down"
            )
            self.completeTeardown(in: &eventContext)
        } else {
            // What the peer sent before it went can still be read. A disconnect that named no error ends the input
            self.drainInputForFailure(endsInput: withoutError, in: &eventContext)
            self.state = .failed(error)
        }
    }

    // The connect result and the inbound/outbound wakeups all arrive through
    // `drainPendingEvents(in:_:)` while the delivering event holds the event context, so each of
    // these takes the context and threads it back into the stack. The context-free `read()` and
    // `write()` wrappers below are for external entry points.
    //
    // Only `startOnQueue` needs the owner, to install the hook the stack calls back through;
    // everything below simply threads the event context.
    internal mutating func startCompleted(
        _ connectedError: NetworkError?,
        in eventContext: inout NetworkContext.EventContext
    ) {
        if let connectedError {
            self.state = .failed(connectedError)
            return
        }
        self.state = .ready
        // A multiplexing connection has no data path of its own; coming up means its flows can
        // now be opened, not that there is anything to send or receive here.
        guard !self.hasNoDataPath else { return }
        self.write(in: &eventContext)
        self.read(in: &eventContext)
    }

    /// Clears everything a Fast Open hold keeps: that the connect and the disconnect are held, that the connect
    /// came while held, and the disconnect that was held. Whoever ends the hold decides what those meant.
    mutating func endFastOpenHold() {
        flags.subtract(.fastOpenHold)
        heldDisconnect = nil
    }

    /// Ends the hold on the connect: the stack's connected event completes the flow's start if it already came.
    mutating func releaseHeldConnect() {
        let wasHeld = connectIsHeld
        endFastOpenHold()
        guard wasHeld else { return }
        guard state == .preparing else { return }
        fromExternalOnFlow { eventContext, flow in
            flow.startCompleted(nil, in: &eventContext)
        }
    }

    private mutating func inputAvailable(
        _ additionalDataAvailable: Bool,
        in eventContext: inout NetworkContext.EventContext
    ) {
        self.read(in: &eventContext)
    }

    private mutating func outputAvailable(in eventContext: inout NetworkContext.EventContext) {
        self.write(in: &eventContext)
    }

    /// Drains pending write requests. This is an external entry point; see `write(in:)`.
    private mutating func write() {
        precondition(self.state == .ready || self.connectIsHeld)
        parameters.context.assert()
        fromExternalOnFlow { eventContext, flow in
            flow.write(in: &eventContext)
        }
    }

    private mutating func write(in eventContext: inout NetworkContext.EventContext) {
        precondition(self.state == .ready || self.connectIsHeld)
        if writeRequests.isEmpty {
            return
        }
        do {
            switch self.flowProtocol {
            case .stream(let flow):
                let room = try flow.getOutboundStreamDataRoomAvailable(in: &eventContext)
                guard room > 0 else {
                    // The lower layer will record `outputRoomAvailable` when there is room
                    // again, which brings us back through the drain loop.
                    return
                }

                try writeQueuedRequests(to: flow, room: room, in: &eventContext)

            case .datagram(let flow):
                writeQueuedDatagrams(to: flow, in: &eventContext)

            case .inboundStream, .inboundDatagram:
                // A multiplexing connection has no data path of its own; the application sends
                // and receives on its individual flows. Requests never reach here because
                // `addWriteRequestOnContext` fails them up front.
                fatalError("Connection-level flow has no data path")

            case .passthroughStream, .passthroughDatagram:
                // A passthrough flow has no data path of its own. Requests never reach here because
                // `addWriteRequestOnContext` fails them up front.
                fatalError("Connection-level flow has no data path")

            case .none:
                fatalError("No current flow")
            }

        } catch {
            Logger.connection.error("Failed to drain write requests: \(error)")
        }
    }

    private func writeSingleFrame(
        _ writeRequest: consuming WriteRequest,
        to flow: some SingleFrameWriting,
        in eventContext: inout NetworkContext.EventContext
    ) {
        let completion = writeRequest.completion
        let success = flow.write(writeRequest.frame, in: &eventContext)
        deliverToApplication(in: &eventContext) {
            WriteRequest.runCompletion(completion, error: success ? nil : .posix(ENOBUFS))
        }
    }

    /// Hands the stack the queued datagrams it has room for. A datagram it has no room for stays queued until the
    /// stack reports room again.
    private mutating func writeQueuedDatagrams(
        to flow: DatagramEndpointFlowProtocol,
        in eventContext: inout NetworkContext.EventContext
    ) {
        while !writeRequests.isEmpty {
            let frames: FrameArray?
            do throws(NetworkError) {
                frames = try flow.framesToSend(length: writeRequests[0].frame.unclaimedLength, in: &eventContext)
            } catch {
                var writeRequest = writeRequests.removeFirst()
                let completion = writeRequest.completion
                writeRequest.frame.finalize(success: false)
                deliverToApplication(in: &eventContext) {
                    WriteRequest.runCompletion(completion, error: .posix(ENOBUFS))
                }
                continue
            }
            guard let frames else {
                // The lower layer will record `outputRoomAvailable` when there is room again, which
                // brings us back through the drain loop.
                return
            }
            writeDatagram(writeRequests.removeFirst(), in: frames, to: flow, in: &eventContext)
        }
    }

    /// Sends a queued datagram in the frames the stack vended for it.
    private func writeDatagram(
        _ writeRequest: consuming WriteRequest,
        in frames: consuming FrameArray,
        to flow: DatagramEndpointFlowProtocol,
        in eventContext: inout NetworkContext.EventContext
    ) {
        let completion = writeRequest.completion
        let success = flow.send(writeRequest.frame, in: frames, in: &eventContext)
        deliverToApplication(in: &eventContext) {
            WriteRequest.runCompletion(completion, error: success ? nil : .posix(ENOBUFS))
        }
    }

    /// Hands the stack the queued requests it has room for, in as few calls as it can.
    private mutating func writeQueuedRequests(
        to flow: StreamEndpointFlowProtocol,
        room startingRoom: Int,
        in eventContext: inout NetworkContext.EventContext
    ) throws(NetworkError) {
        var room = startingRoom
        while room > 0 {
            // Batching only pays when there are several requests and the first leaves room for more.
            if writeRequests.count == 1 || writeRequests[0].frame.unclaimedLength >= room {
                let writeRequest = writeRequests.removeFirst()
                writeSingleFrame(writeRequest, to: flow, in: &eventContext)
            } else {
                writeFrameBatch(to: flow, room: room, in: &eventContext)
            }

            if writeRequests.isEmpty {
                break
            }

            room = try flow.getOutboundStreamDataRoomAvailable(in: &eventContext)
        }
    }

    /// Hands the stack the leading queued requests in one call, so it does its per-call work once.
    /// Takes whole requests until their total length reaches `room`.
    private mutating func writeFrameBatch(
        to flow: StreamEndpointFlowProtocol,
        room: Int,
        in eventContext: inout NetworkContext.EventContext
    ) {
        let requestCount = writeRequests.leadingRequestCount(fillingRoom: room)
        var frames = FrameArray(capacity: requestCount)
        var completions = BatchedWriteCompletions()

        for _ in 0..<requestCount {
            let writeRequest = writeRequests.removeFirst()
            if let completion = writeRequest.completion {
                completions.append(BatchedWriteCompletion(run: completion))
            }
            frames.add(frame: writeRequest.frame)
        }

        let success = flow.write(frames, in: &eventContext)

        if completions.isEmpty {
            return
        }
        let batchCompletions = completions
        deliverToApplication(in: &eventContext) {
            batchCompletions.run(error: success ? nil : .posix(ENOBUFS))
        }
    }

    /// Drains pending read requests. This is an external entry point; see `read(in:)`.
    private mutating func read() {
        precondition(self.state == .ready || self.connectIsHeld)
        parameters.context.assert()
        fromExternalOnFlow { eventContext, flow in
            flow.read(in: &eventContext)
        }
    }

    private mutating func read(in eventContext: inout NetworkContext.EventContext) {
        precondition(self.state == .ready || self.connectIsHeld)

        switch self.flowProtocol {
        case .stream(let flow):
            while !self.readRequests.isEmpty {
                if self.readRequests[0].expectsSpan {
                    guard
                        var frames = flow.readFrames(
                            minimumBytes: self.readRequests[0].minimumBytes,
                            maximumBytes: self.readRequests[0].maximumBytes,
                            in: &eventContext
                        ),
                        !frames.isEmpty
                    else {
                        // The lower layer will record `inboundDataAvailable` when more data
                        // arrives, which brings us back through the drain loop.
                        break
                    }
                    let readRequest = self.readRequests.removeFirst()
                    var offset = 0
                    while var frame = frames.popFirst() {
                        let isLastFrame = frames.isEmpty
                        if let bytes = frame.bytes {
                            readRequest.complete(
                                bytes: bytes,
                                offset: offset,
                                isComplete: frame.metadataComplete,
                                isFinal: true,
                                lastChunkOfBatch: isLastFrame
                            )
                            offset += bytes.byteCount
                        }
                        frame.finalize(success: true)
                    }
                } else {
                    guard
                        let content = flow.read(
                            minimumBytes: self.readRequests[0].minimumBytes,
                            maximumBytes: self.readRequests[0].maximumBytes,
                            in: &eventContext
                        )
                    else {
                        // The lower layer will record `inboundDataAvailable` when more data
                        // arrives, which brings us back through the drain loop.
                        break
                    }
                    let readRequest = self.readRequests.removeFirst()
                    // TODO: Get the actual metadata
                    deliverToApplication(in: &eventContext) {
                        readRequest.complete(content: content, isComplete: false, isFinal: true)
                    }
                }
            }
        case .datagram(let flow):
            while !self.readRequests.isEmpty {
                if self.readRequests[0].expectsSpan {
                    guard
                        var frames = flow.readFrames(
                            maximumFrames: self.readRequests[0].maximumFrames,
                            in: &eventContext
                        )
                    else {
                        // The lower layer will record `inboundDataAvailable` when more data
                        // arrives, which brings us back through the drain loop.
                        break
                    }

                    let readRequest = self.readRequests.removeFirst()
                    var offset = 0
                    while var frame = frames.popFirst() {
                        let isLastFrame = frames.isEmpty
                        if let bytes = frame.bytes {
                            readRequest.complete(
                                bytes: bytes,
                                offset: offset,
                                isComplete: frame.metadataComplete,
                                isFinal: false,
                                lastChunkOfBatch: isLastFrame
                            )
                            offset += bytes.byteCount
                        }
                        frame.finalize(success: true)
                    }
                } else {
                    guard let content = flow.read(in: &eventContext) else {
                        // The lower layer will record `inboundDataAvailable` when more data
                        // arrives, which brings us back through the drain loop.
                        break
                    }

                    let readRequest = self.readRequests.removeFirst()
                    deliverToApplication(in: &eventContext) {
                        readRequest.complete(content: content, isComplete: true, isFinal: false)
                    }
                }
            }
        case .inboundStream, .inboundDatagram:
            // See the note in `write(in:)`: a connection-level flow has no data path.
            fatalError("Connection-level flow has no data path")
        case .passthroughStream, .passthroughDatagram:
            // See the note in `write(in:)`: a passthrough flow has no data path.
            fatalError("Connection-level flow has no data path")
        case .none:
            fatalError("No current flow")
        }
    }

    // Runs an application completion after the event context has been released.
    //
    // Application callbacks are the boundary into user code and may call straight back into any
    // public API, which acquires the state itself. Invoking them while a delivering event still
    // holds the state would trip exclusivity, so they are scheduled onto the context queue
    // instead. `EventContext.async` is used rather than `NetworkContext.async` because the latter
    // reads the context's state to reach the scheduler.
    private func deliverToApplication(
        in eventContext: inout NetworkContext.EventContext,
        _ completion: @escaping () -> Void
    ) {
        eventContext.async(completion)
    }

    // Acquires the event context through whichever flow protocol is active, so the state-free
    // entry points above can reach the state-taking implementations.
    private mutating func fromExternalOnFlow(_ body: (inout NetworkContext.EventContext, inout EndpointFlow) -> Void) {
        switch self.flowProtocol {
        case .stream(let flow): flow.fromExternal { eventContext in body(&eventContext, &self) }
        case .datagram(let flow): flow.fromExternal { eventContext in body(&eventContext, &self) }
        case .inboundStream(let flow): flow.fromExternal { eventContext in body(&eventContext, &self) }
        case .passthroughStream(let flow): flow.fromExternal { eventContext in body(&eventContext, &self) }
        case .inboundDatagram(let flow): flow.fromExternal { eventContext in body(&eventContext, &self) }
        case .passthroughDatagram(let flow): flow.fromExternal { eventContext in body(&eventContext, &self) }
        case .none: fatalError("No current flow")
        }
    }

    func async(_ block: @escaping () -> Void) {
        self.parameters.context.async(block)
    }

    mutating func addWriteRequestOnContext<P: EndpointFlowParent>(_ writeRequest: consuming WriteRequest, _ parent: P) {
        var writeRequest: WriteRequest? = writeRequest
        start(parent)
        guard !self.hasNoDataPath else {
            // The application sends on a multiplexing connection's individual flows, not on the
            // connection itself. Fail rather than enqueue, so the frame is finalized.
            Logger.connection.error("Cannot send on a multiplexing connection; open a flow first")
            if var takenRequest = writeRequest.take() {
                let completion = takenRequest.completion
                takenRequest.frame.finalize(success: false)
                WriteRequest.runCompletion(completion, error: .posix(ENOBUFS))
            }
            return
        }
        if let takenRequest = writeRequest.take() {
            writeRequests.append(takenRequest)
        }
        if self.cancelRequested {
            self.failPendingRequests()
        } else if state == .ready {
            scheduleWriteFlush(parent)
        }
        self.drainPendingEvents(parent)
    }

    /// Queues one task to hand the queued requests to the stack. Submissions already waiting on
    /// the context queue run before it, so their requests reach the stack together instead of one
    /// at a time.
    private mutating func scheduleWriteFlush<P: EndpointFlowParent>(_ parent: P) {
        guard !isWriteFlushScheduled else { return }
        isWriteFlushScheduled = true
        let context = parameters.context
        context.async {
            // An inline scheduler runs this inside the call holding the flow, so `withFlow`
            // returns `nil` and a retry would recurse; the call flushes as it returns instead.
            if parent.withFlow({ $0.flushWrites() }) == nil {
                parent.deferWriteFlush()
            }
        }
    }

    mutating func flushWrites() {
        isWriteFlushScheduled = false
        if state == .ready && !writeRequests.isEmpty {
            write()
        }
    }

    mutating func addReadRequestOnContext<P: EndpointFlowParent>(_ readRequest: consuming ReadRequest, _ parent: P) {
        var readRequest: ReadRequest? = readRequest
        start(parent)
        guard !self.hasNoDataPath else {
            // See `addWriteRequestOnContext`: a multiplexing connection has no data path.
            Logger.connection.error("Cannot receive on a multiplexing connection; open a flow first")
            if let takenRequest = readRequest.take() {
                if takenRequest.expectsSpan {
                    takenRequest.complete(
                        bytes: nil,
                        offset: 0,
                        isComplete: false,
                        isFinal: true,
                        lastChunkOfBatch: true,
                        error: .posix(ENOTSUP)
                    )
                } else {
                    takenRequest.complete(content: nil, isComplete: false, isFinal: true, error: .posix(ENOTSUP))
                }
            }
            return
        }
        if let takenRequest = readRequest.take() {
            readRequests.append(takenRequest)
        }
        if self.cancelRequested {
            self.failPendingRequests()
        } else if state == .ready && readRequests.count == 1 {
            // If state is ready and this is the first read request, then try to start reading.
            // Otherwise, wait for an `inboundDataAvailable` event to bring us back through the drain.
            read()
        }
        self.drainPendingEvents(parent)
    }

    mutating func invokeApplicationEvent<P: EndpointFlowParent>(_ event: ApplicationEvent, _ parent: P) {
        parameters.context.assert()
        switch self.flowProtocol {
        case .stream(let flow):
            flow.invokeApplicationEvent(event)
        case .datagram(let flow):
            flow.invokeApplicationEvent(event)
        case .inboundStream(let flow):
            flow.fromExternal { eventContext in
                flow.invokeApplicationEvent(event, in: &eventContext)
            }
        case .passthroughStream(let flow):
            flow.fromExternal { eventContext in
                flow.invokeApplicationEvent(event, in: &eventContext)
            }
        case .inboundDatagram(let flow):
            flow.fromExternal { eventContext in
                flow.invokeApplicationEvent(event, in: &eventContext)
            }
        case .passthroughDatagram(let flow):
            flow.fromExternal { eventContext in
                flow.invokeApplicationEvent(event, in: &eventContext)
            }
        case .none:
            break
        }
        self.drainPendingEvents(parent)
    }

    /// Cancel the flow.
    mutating func cancel<P: EndpointFlowParent>(force: Bool = false, error: NetworkError? = nil, _ parent: P) {
        guard !self.cancelRequested || force else {
            return
        }
        self.cancelRequested = true
        let description = self.debugDescription
        Logger.connection.debug("EndpointFlow: \(description) cancel called (force=\(force))")

        // Fail anything still queued; it can no longer complete
        self.failPendingRequests()

        // Stop the current flow. Graceful close of a flow defers teardown until
        // the `disconnected` event arrives.
        let teardownDeferred = self.stopFlow(force: force, error: error)

        // Detach and mark cancelled (now, or from the recorded disconnect event
        // for the deferred graceful path).
        if !teardownDeferred {
            self.completeTeardown()
        }
        self.drainPendingEvents(parent)
    }

    /// Stop the current flow. Returns `true` if teardown has been
    /// deferred to the recorded `disconnected` event (graceful close of a live QUIC
    /// connection), `false` if the caller should tear down immediately.
    /// `error` is only used on the force path.
    private mutating func stopFlow(force: Bool, error: NetworkError?) -> Bool {
        let description = self.debugDescription
        switch self.flowProtocol {
        case .stream(let flow):
            if force {
                flow.abort(error: error)
                return false
            }
            Logger.connection.debug("EndpointFlow: \(description) stopping stream flow protocol")
            if self.shouldDeferTeardown {
                // Wait for the lower layer to confirm `disconnected` before detaching so buffered
                // data drains cleanly. `handleDisconnected` finishes the teardown once the event
                // is recorded; it recognises this path by `cancelRequested`.
                flow.stop()
                return true
            }
            flow.stop()
            return false
        case .datagram(let flow):
            Logger.connection.debug("EndpointFlow: \(description) stopping datagram flow protocol")
            if force {
                flow.abort(error: error)
            } else {
                flow.stop()
            }
            return false
        case .inboundStream(let flow):
            Logger.connection.debug("EndpointFlow: \(description) stopping connection flow protocol")
            if force {
                flow.abort(error: error)
                return false
            }
            if self.shouldDeferTeardown {
                flow.stop()
                return true
            }
            flow.stop()
            return false
        case .passthroughStream(let flow):
            Logger.connection.debug("EndpointFlow: \(description) stopping connection flow protocol")
            if force {
                flow.abort(error: error)
                return false
            }
            if self.shouldDeferTeardown {
                flow.stop()
                return true
            }
            flow.stop()
            return false
        case .inboundDatagram(let flow):
            Logger.connection.debug("EndpointFlow: \(description) stopping connection datagram flow protocol")
            if force {
                flow.abort(error: error)
            } else {
                flow.stop()
            }
            return false
        case .passthroughDatagram(let flow):
            Logger.connection.debug("EndpointFlow: \(description) stopping connection datagram flow protocol")
            if force {
                flow.abort(error: error)
            } else {
                flow.stop()
            }
            return false
        case .none:
            Logger.connection.debug("EndpointFlow: \(description) no flow protocol to stop")
            return false
        }
    }

    /// Whether graceful teardown should wait for the QUIC `disconnected` event.
    /// Only true when there is still a live QUIC connection to drain and the
    /// lower layer has not already delivered `disconnected`.
    private var shouldDeferTeardown: Bool {
        #if !NETWORK_NO_SWIFT_QUIC
        guard !self.quicConnectionInstance.isNone else { return false }
        if case .failed = self.state { return false }
        return true
        #else
        return false
        #endif
    }

    /// Detaches the flow protocol so its teardown can be completed elsewhere, and fails anything
    /// still queued.
    mutating func detachFlowProtocolForTeardown() -> DetachedFlowProtocols? {
        guard !self.teardownComplete else { return nil }
        self.teardownComplete = true
        self.cancelRequested = true
        self.failPendingRequests()
        var detached = DetachedFlowProtocols(flowProtocol: self.flowProtocol)
        self.flowProtocol = nil
        #if !NETWORK_NO_SWIFT_QUIC
        self.quicConnectionInstance = .init()
        self.quicStreamListenerLinkage = nil
        detached.datagramConnectionFlow = self.quicDatagramConnectionFlow
        self.quicDatagramConnectionFlow = nil
        #endif
        detached.clearWakeFlow()
        self.stateUpdateHandler = nil
        return detached
    }

    /// The protocol instances a flow hands over so its owner can finish tearing them down.
    struct DetachedFlowProtocols {
        var flowProtocol: FlowProtocol?
        #if !NETWORK_NO_SWIFT_QUIC
        var datagramConnectionFlow: InboundDatagramEndpointFlowProtocol?
        #endif

        /// Drops the hook each instance uses to reach the flow's owner.
        func clearWakeFlow() {
            switch flowProtocol {
            case .stream(let flowProtocol): flowProtocol.wakeFlow = nil
            case .datagram(let flowProtocol): flowProtocol.wakeFlow = nil
            case .inboundStream(let flowProtocol): flowProtocol.wakeFlow = nil
            case .passthroughStream(let flowProtocol): flowProtocol.wakeFlow = nil
            case .inboundDatagram(let flowProtocol): flowProtocol.wakeFlow = nil
            case .passthroughDatagram(let flowProtocol): flowProtocol.wakeFlow = nil
            case .none: break
            }
            #if !NETWORK_NO_SWIFT_QUIC
            datagramConnectionFlow?.wakeFlow = nil
            #endif
        }

        /// Tears each instance down, using an event context the caller already holds.
        func teardown(in eventContext: inout NetworkContext.EventContext) {
            switch flowProtocol {
            case .stream(let flowProtocol): flowProtocol.teardown(in: &eventContext)
            case .datagram(let flowProtocol): flowProtocol.teardown(in: &eventContext)
            case .inboundStream(let flowProtocol): flowProtocol.teardown(in: &eventContext)
            case .passthroughStream(let flowProtocol): flowProtocol.teardown(in: &eventContext)
            case .inboundDatagram(let flowProtocol): flowProtocol.teardown(in: &eventContext)
            case .passthroughDatagram(let flowProtocol): flowProtocol.teardown(in: &eventContext)
            case .none: break
            }
            #if !NETWORK_NO_SWIFT_QUIC
            datagramConnectionFlow?.teardown(in: &eventContext)
            #endif
        }

        /// Tears each instance down. This is an external entry point; see `teardown(in:)`.
        func teardown() {
            // An instance may have handed its event state back already, such as one torn down by the
            // protocol that failed to attach above it. Any one that is still registered can acquire the
            // event context; they share one.
            if let flowProtocol, !flowProtocol.identifier.isNone {
                switch flowProtocol {
                case .stream(let flowProtocol):
                    flowProtocol.fromExternal { eventContext in self.teardown(in: &eventContext) }
                case .datagram(let flowProtocol):
                    flowProtocol.fromExternal { eventContext in self.teardown(in: &eventContext) }
                case .inboundStream(let flowProtocol):
                    flowProtocol.fromExternal { eventContext in self.teardown(in: &eventContext) }
                case .passthroughStream(let flowProtocol):
                    flowProtocol.fromExternal { eventContext in self.teardown(in: &eventContext) }
                case .inboundDatagram(let flowProtocol):
                    flowProtocol.fromExternal { eventContext in self.teardown(in: &eventContext) }
                case .passthroughDatagram(let flowProtocol):
                    flowProtocol.fromExternal { eventContext in self.teardown(in: &eventContext) }
                }
                return
            }
            #if !NETWORK_NO_SWIFT_QUIC
            if let datagramConnectionFlow, !datagramConnectionFlow.identifier.isNone {
                datagramConnectionFlow.fromExternal { eventContext in self.teardown(in: &eventContext) }
            }
            #endif
        }
    }

    /// The data transfer counters of the protocols this flow's stack is made of, or nil when it has no stack.
    mutating func dataTransferSnapshot() -> DataTransferSnapshot? {
        switch self.flowProtocol {
        case .stream(let flow): return flow.dataTransferSnapshot()
        case .datagram(let flow): return flow.dataTransferSnapshot()
        case .passthroughStream(let flow): return flow.dataTransferSnapshot()
        case .passthroughDatagram(let flow): return flow.dataTransferSnapshot()
        case .inboundStream, .inboundDatagram, .none: return nil
        }
    }

    /// Fail and finalize any pending write and read requests.
    private mutating func failPendingRequests() {
        while var writeRequest = self.writeRequests.popFirst() {
            let completion = writeRequest.completion
            writeRequest.frame.finalize(success: false)
            WriteRequest.runCompletion(completion, error: .posix(ECANCELED))
        }
        while !self.readRequests.isEmpty {
            let readRequest = self.readRequests.removeFirst()
            if readRequest.expectsSpan {
                readRequest.complete(
                    bytes: nil,
                    offset: 0,
                    isComplete: false,
                    isFinal: true,
                    lastChunkOfBatch: true,
                    error: .posix(ECANCELED)
                )
            } else {
                readRequest.complete(content: nil, isComplete: false, isFinal: true, error: .posix(ECANCELED))
            }
        }
    }

    /// Detach the flow, release references, transition to `.cancelled`, and drop the state-update handler.
    /// Completes teardown. This is an external entry point; see `completeTeardown(in:)`.
    private mutating func completeTeardown() {
        guard !self.teardownComplete else { return }
        switch self.flowProtocol {
        case .stream(let flow): flow.fromExternal { eventContext in completeTeardown(in: &eventContext) }
        case .datagram(let flow): flow.fromExternal { eventContext in completeTeardown(in: &eventContext) }
        case .inboundStream(let flow): flow.fromExternal { eventContext in completeTeardown(in: &eventContext) }
        case .passthroughStream(let flow): flow.fromExternal { eventContext in completeTeardown(in: &eventContext) }
        case .inboundDatagram(let flow): flow.fromExternal { eventContext in completeTeardown(in: &eventContext) }
        case .passthroughDatagram(let flow): flow.fromExternal { eventContext in completeTeardown(in: &eventContext) }
        case .none: finishTeardownBookkeeping()
        }
    }

    private mutating func completeTeardown(in eventContext: inout NetworkContext.EventContext) {
        guard !self.teardownComplete else { return }
        self.teardownComplete = true
        switch self.flowProtocol {
        case .stream(let flow):
            flow.teardown(in: &eventContext)
        case .datagram(let flow):
            flow.teardown(in: &eventContext)
        case .inboundStream(let flow):
            flow.teardown(in: &eventContext)
        case .passthroughStream(let flow):
            flow.teardown(in: &eventContext)
        case .inboundDatagram(let flow):
            flow.teardown(in: &eventContext)
        case .passthroughDatagram(let flow):
            flow.teardown(in: &eventContext)
        case .none:
            break
        }
        #if !NETWORK_NO_SWIFT_QUIC
        self.quicDatagramConnectionFlow?.teardown(in: &eventContext)
        self.quicDatagramConnectionFlow = nil
        #endif
        finishTeardownBookkeeping()
    }

    // Releases the flow's references and moves to `cancelled`. Shared by both `completeTeardown`
    // entry points, and used directly when there is no flow protocol left to tear down.
    private mutating func finishTeardownBookkeeping() {
        self.teardownComplete = true
        self.flowProtocol = nil
        #if !NETWORK_NO_SWIFT_QUIC
        self.quicConnectionInstance = .init()
        self.quicStreamListenerLinkage = nil
        self.quicDatagramConnectionFlow = nil
        #endif
        self.state = .cancelled
        let description = self.debugDescription
        Logger.connection.debug("EndpointFlow: \(description) state set to cancelled")
        var stateUpdateHandler = self.stateUpdateHandler
        self.stateUpdateHandler = nil
        if stateUpdateHandler != nil {
            stateUpdateHandler = nil
        }
    }
}

/// A write request's completion, wrapped so an array of them keeps each closure in its natural
/// representation. A closure stored directly in an `Array` is converted to the most general
/// representation, which allocates a thunk for every element.
@available(Network 0.1.0, *)
private struct BatchedWriteCompletion {
    let run: @Sendable (Result<Void, NetworkError>) -> Void
}

/// The completions of one batch of write requests. The first few are stored inline, so a batch with few
/// completions does not need to allocate.  Needs to be copyable though so it can be passed through a closure and delivered to the application.
@available(Network 0.1.0, *)
private struct BatchedWriteCompletions {
    private static let inlineCapacity = 4

    private var inlineCompletions = InlineArray<4, BatchedWriteCompletion?>(repeating: nil)
    private var inlineCount = 0
    private var overflowCompletions: [BatchedWriteCompletion] = []

    var isEmpty: Bool { inlineCount == 0 }

    mutating func append(_ completion: BatchedWriteCompletion) {
        if inlineCount < Self.inlineCapacity {
            inlineCompletions[inlineCount] = completion
            inlineCount += 1
        } else {
            overflowCompletions.append(completion)
        }
    }

    /// Runs every completion in the order it was appended.
    func run(error: NetworkError?) {
        for index in 0..<inlineCount {
            if let completion = inlineCompletions[index] {
                WriteRequest.runCompletion(completion.run, error: error)
            }
        }
        for completion in overflowCompletions {
            WriteRequest.runCompletion(completion.run, error: error)
        }
    }
}

/// A flow protocol that takes the frames of write requests one at a time.
@available(Network 0.1.0, *)
private protocol SingleFrameWriting {
    func write(_ frame: consuming Frame, in eventContext: inout NetworkContext.EventContext) -> Bool
}

@available(Network 0.1.0, *)
extension StreamEndpointFlowProtocol: SingleFrameWriting {}

@available(Network 0.1.0, *)
extension NetworkUniqueDeque where Element == WriteRequest {
    /// The number of leading requests needed to reach `room` bytes, counting the request that
    /// crosses it.
    fileprivate func leadingRequestCount(fillingRoom room: Int) -> Int {
        var requestCount = 0
        var length = 0
        while length < room, requestCount < count {
            length += self[requestCount].frame.unclaimedLength
            requestCount += 1
        }
        return requestCount
    }
}

#if !NETWORK_PRIVATE
@available(Network 0.1.0, *)
extension EndpointFlow {
    /// A flow whose requests this package services has nothing held back to read when the stack disconnects.
    mutating func drainInputForFailure(endsInput: Bool, in eventContext: inout NetworkContext.EventContext) {}
}
#endif
