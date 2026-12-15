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

#if IMPORT_SWIFTTLS && canImport(SwiftTLS)
#if EXPORT_SWIFTTLS
@_spi(SwiftTLSOptions) @_spi(SwiftTLSProtocol) import SwiftTLS
#else
@_spi(SwiftTLSOptions) @_spi(SwiftTLSProtocol) @_weakLinked internal import SwiftTLS
#endif
#endif

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public enum QUICConnectionState: CaseIterable, CustomStringConvertible {
    case invalid

    // Server only when parsing
    case idle

    // Server
    case versionSent
    case retrySent
    case initialReceived
    case initialProcessed

    // Client
    case versionReceived
    case initialSent
    case retryReceived

    // Client & Server
    case handshake
    case connected

    // Termination
    case closing
    case draining

    public var description: String {
        switch self {
        case .invalid: return "invalid"
        case .idle: return "idle"
        case .versionSent: return "versionSent"
        case .retrySent: return "retrySent"
        case .initialReceived: return "initialReceived"
        case .initialProcessed: return "initialProcessed"
        case .versionReceived: return "versionReceived"
        case .initialSent: return "initialSent"
        case .retryReceived: return "retryReceived"
        case .handshake: return "handshake"
        case .connected: return "connected"
        case .closing: return "closing"
        case .draining: return "draining"
        }
    }

    func canTransition(to newState: QUICConnectionState) -> Bool {
        switch (self, newState) {
        // Setup.
        case (.invalid, .idle):
            return true

        // Client handshake.
        case (.idle, .initialSent),  // send first Initial
            (.initialSent, .versionReceived),  // rcv Version Negotiation (RFC 9000 §6.2)
            (.versionReceived, .initialSent),  // resend Initial with the negotiated version
            (.initialSent, .retryReceived),  // rcv Retry (RFC 9000 §17.2.5.2)
            (.retryReceived, .initialSent),  // resend Initial with the Retry token
            (.initialSent, .handshake):  // rcv server Initial
            return true

        // Server handshake.
        case (.idle, .versionSent),  // rcv Initial with an unsupported version, snd Version Negotiation
            (.retrySent, .versionSent),  // the same, after a Retry
            (.idle, .retrySent),  // rcv Initial, snd Retry (RFC 9000 §8.1.2)
            (.versionSent, .retrySent),  // rcv Initial with a supported version, snd Retry
            (.idle, .initialReceived),  // rcv client Initial
            (.versionSent, .initialReceived),  // rcv client Initial after Version Negotiation
            (.retrySent, .initialReceived),  // rcv client Initial carrying the Retry token
            (.initialReceived, .initialProcessed),  // connection IDs set, TLS started
            (.initialReceived, .handshake),  // handshake keys installed
            (.initialProcessed, .handshake):  // handshake keys installed
            return true

        // Handshake complete, client and server.
        case (.handshake, .connected):
            return true

        // Termination (RFC 9000 §10.2): snd CONNECTION_CLOSE enters closing, rcv CONNECTION_CLOSE
        // enters draining, and closing ends in draining. A connection that never left idle has
        // nothing to close, and one already closing or draining does not close again.
        case (.closing, .draining):
            return true
        case (_, .closing), (_, .draining):
            return self != .invalid && self != .idle && !isTerminal

        default:
            return false
        }
    }

    @inline(always)
    var isTerminal: Bool {
        switch self {
        case .closing, .draining:
            return true
        default:
            return false
        }
    }

    var isConnected: Bool {
        switch self {
        case .connected, .closing, .draining:
            return true
        default:
            return false
        }
    }

    // On a server, no client Initial has been accepted yet.
    var isAwaitingClientInitial: Bool {
        switch self {
        case .idle, .versionSent, .retrySent:
            return true
        default:
            return false
        }
    }

    // On a server, the client Initial has been accepted and the handshake keys are not installed yet.
    var isProcessingClientInitial: Bool {
        switch self {
        case .initialReceived, .initialProcessed:
            return true
        default:
            return false
        }
    }
}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public final class QUICConnection: ManyToManyApplicationStreamProtocol,
    ManyToManyApplicationDatagramProtocol, ManyToManyOutboundDatagramProtocol,
    StreamListenerHandler, HeterogeneousManyToManyProtocolHandler, TimerSchedulable
{
    public var inboundFlowLinkage = UpperProtocol()
    public var secondaryInboundFlowLinkage = SecondaryUpperProtocol()

    var multiplexedFlows = MultiplexedFlowTable<Flow>()

    public func withMultiplexedFlows<R: ~Copyable, E: Error>(
        _ body: (inout MultiplexedFlowTable<Flow>) throws(E) -> R
    ) throws(E) -> R {
        deferredWork.beginTableBorrow(.streams)
        defer { deferredWork.endTableBorrow(.streams) }
        return try body(&multiplexedFlows)
    }

    public func insertFlow(_ flow: consuming Flow, for flowID: MultiplexedFlowIdentifier) {
        multiplexedFlows.insert(flow, for: flowID)
    }

    var multiplexedSecondaryFlows = MultiplexedFlowTable<SecondaryFlow>()

    public func withMultiplexedSecondaryFlows<R: ~Copyable, E: Error>(
        _ body: (inout MultiplexedFlowTable<SecondaryFlow>) throws(E) -> R
    ) throws(E) -> R {
        deferredWork.beginTableBorrow(.secondary)
        defer { deferredWork.endTableBorrow(.secondary) }
        return try body(&multiplexedSecondaryFlows)
    }

    public func insertSecondaryFlow(_ flow: consuming SecondaryFlow, for flowID: MultiplexedFlowIdentifier) {
        multiplexedSecondaryFlows.insert(flow, for: flowID)
    }

    var multiplexedPaths = MultiplexedPathEntries<Path>()

    // Whether a path is being borrowed from the entries. See `withUnborrowedPaths`.
    var isPathBorrowed = false

    public func withUnborrowedPaths<R: ~Copyable, E: Error>(
        _ body: (inout MultiplexedPathEntries<Path>) throws(E) -> R
    ) throws(E) -> R? {
        guard !isPathBorrowed else { return nil }
        isPathBorrowed = true
        defer { isPathBorrowed = false }
        return try body(&multiplexedPaths)
    }

    public typealias StreamFamily = BaseStreamLinkageFamily
    public typealias DatagramFamily = BaseDatagramLinkageFamily

    public typealias Flow = QUICStreamInstance
    public typealias UpperProtocol = StreamFamily.InboundFlow

    public typealias SecondaryFlow = QUICDatagramFlow
    public typealias SecondaryUpperProtocol = DatagramFamily.InboundFlow

    public typealias Path = QUICPath

    public var identifier: InstanceIdentifier

    public var log = NetworkLoggerState()
    var logPrefixer: LogPrefixer

    public let context: NetworkContext

    public var eventManager = ProtocolEventManager()
    public let timerReference = TimerReference()

    public var state: QUICConnectionState = .invalid {
        didSet {
            log.debug("Connection state transition: \(oldValue) -> \(state)")
            if !oldValue.canTransition(to: state) {
                log.fault("Invalid connection state transition: \(oldValue) -> \(state)")
            }
        }
    }
    var flowControlState = FlowControlState(isStream: false)

    // All the CIDs advertised to the peer
    private(set) var localCIDs = QUICConnectionIDList()
    private var nextLocalCIDSequenceNumber: UInt64 = 1
    private var largestSentLocalCIDSequenceNumber: UInt64 = 1

    // All the CIDs advertised by the peer
    var remoteCIDs = QUICConnectionIDList()

    // The largest "retire prior to" value received
    private var retiredRemoteCIDSequenceNumberThreshold: UInt64 = 0

    // Every sequence number the peer has used for a CID, and every one below the largest Retire
    // Prior To. A sequence number at or above Retire Prior To that is here but no longer in
    // `remoteCIDs` was retired by us, so a repeated NEW_CONNECTION_ID for it is ignored.
    var receivedRemoteCIDSequenceNumbers = ReceivedConnectionIDSequenceNumbers()

    private(set) var remoteTransportParametersForEarlyData = false
    private(set) var remoteTransportParameters: TransportParameters?
    private(set) var localTransportParameters: TransportParameters
    private(set) var connectionMetadata = QUICConnectionProtocol.QUICConnectionMetadata()

    private(set) var packetParser: PacketParser

    private(set) var keyState = PacketKeyState.initial
    var remoteMaxDatagramFrameSize = 0
    var remoteMaximumUDPPayloadSize = 0

    var timer: Timer
    var ack: Ack
    private(set) var ecn: ECN
    var recovery: Recovery
    // Its strategy is chosen in `setup`, once the connection knows its role and, from the options, its multipath service.
    var migration = Migration(isServer: false)

    // The path whose received datagrams are being handled. Handling them uses the path and its
    // receive queue throughout, so tearing it down waits until they all have been.
    var receivingPathID: MultiplexingPathIdentifier?
    var deferredTeardownPathIDs: [MultiplexingPathIdentifier] = []

    // What waits for a packet's frames to have been processed
    var migrationWork = PacketMigrationWork()

    var isHandlingPacket: Bool {
        get { migrationWork.isHandlingPacket }
        set { migrationWork.isHandlingPacket = newValue }
    }
    var pendingMigrationEvents: [MigrationEvent] {
        get { migrationWork.pendingMigrationEvents }
        set { migrationWork.pendingMigrationEvents = newValue }
    }

    var isPathRecoveryTimerArmed = false

    // RETIRE_CONNECTION_ID frames for CIDs that paths gave up, waiting for the next send.
    var queuedRetireConnectionIDSequences: [UInt64] = []
    private(set) var crypto: QUICCrypto

    var protector: Protector

    // Values for recovery that need to be stored on the main connection
    private var largestAckedInitialPacketNumber: PacketNumber = .none
    private var largestAckedHandshakePacketNumber: PacketNumber = .none
    private var largestAckedApplicationPacketNumber: PacketNumber = .none
    func largestAckedPacketNumber(space: PacketNumberSpace) -> PacketNumber {
        switch space {
        case .initial: return largestAckedInitialPacketNumber
        case .handshake: return largestAckedHandshakePacketNumber
        case .applicationData: return largestAckedApplicationPacketNumber
        }
    }
    func setLargestAckedPacketNumber(_ number: PacketNumber, space: PacketNumberSpace) {
        switch space {
        case .initial: largestAckedInitialPacketNumber = number
        case .handshake: largestAckedHandshakePacketNumber = number
        case .applicationData: largestAckedApplicationPacketNumber = number
        }
    }

    private(set) var handshakeStartTime: NetworkClock.Instant = .zero
    private(set) var handshakeDuration: NetworkDuration = .zero
    private(set) var handshakeRTT: NetworkDuration = .zero
    private(set) var idleTimeout: NetworkDuration = .zero

    var keepaliveDuration: NetworkDuration = .zero
    var keepaliveTimerID: Timer.TimerID?
    var maxKeepaliveCount = 0
    var unackedKeepaliveCount = 0

    var maxPTODuration: NetworkDuration = Constants.defaultMaxPTODuration
    var pathRecoveryTimeout: NetworkDuration = Constants.defaultPathRecoveryTimeout

    /// A continuous and an absolute reading of the clock, taken back to back.
    struct ClockSample {
        let continuous: NetworkClock.Instant
        let absolute: NetworkClock.Instant
    }

    /// The readings pinned by `withPinnedClock`, or `nil` outside it.
    ///
    /// `Pacer` converts between the two clock domains by subtracting one reading from the other, so
    /// the pair must be sampled together. Pinning also keeps `getSendTime` from reading either clock.
    var pinnedClock: ClockSample?

    @_optimize(speed)
    @inline(always)
    var now: NetworkClock.Instant {
        pinnedClock?.continuous ?? context.now
    }

    @_optimize(speed)
    @inline(always)
    var nowAbsolute: NetworkClock.Instant {
        pinnedClock?.absolute ?? context.nowAbsolute
    }

    /// Runs `body` with the clock pinned, so everything inside it sees one pair of readings.
    ///
    /// The outermost call takes the pin and releases it on the way out. One nested inside
    /// another keeps the outer call's readings, so `now` holds still for the whole batch.
    /// Code that needs real elapsed time within a batch reads `context.now` directly.
    @inline(always)
    func withPinnedClock(_ body: () -> Void) {
        if pinnedClock != nil {
            body()
            return
        }
        pinnedClock = ClockSample(continuous: context.now, absolute: context.nowAbsolute)
        defer { pinnedClock = nil }
        body()
    }

    var lastPacketReceivedTimestamp: NetworkClock.Instant = .zero
    var lastAckElicitingPacketSentTimestamp: NetworkClock.Instant = .zero
    var lastShorthandTimestamp: NetworkClock.Instant = .zero

    var idleTimerID: Timer.TimerID?
    var logIDNumber: Int = 0
    let signpostID = QUICSignpost.makeSignpostID()
    var signpostConnectInterval: QUICSignpost.IntervalState?

    // Initial version set by client or server
    var initialVersion: QUICVersion? = Constants.defaultVersion
    // The final QUIC version negotiated
    var negotiatedVersion: QUICVersion?
    // Used to return the most up to date version
    public var currentVersion: QUICVersion {
        // If negotiated version is set then this is the final version
        if let negotiatedVersion {
            return negotiatedVersion
        }
        return initialVersion ?? .v1
    }
    public var forceUnsupportedClientVersion: Bool = false

    // MARK: Streams

    var unidirectionalStreams = QUICStreamIDState(.unidirectional)
    var bidirectionalStreams = QUICStreamIDState(.bidirectional)

    private(set) var zombieStreamList = QUICStreamZombieList()

    // List of streams that have app input data in their reassembly queue.
    var pendingReassemblyDequeue = QUICStreamList.pendingReassemblyDequeueList()

    // Streams whose writers were told there is no room for more outbound data. A stream leaves
    // this list when its room returns.
    var streamsAwaitingOutboundRoom = QUICStreamList.awaitingOutboundRoomList()

    // Keeps track of flow table and sendFrame work on the connection
    var deferredWork = QUICDeferredWorkState()

    private(set) var knownFlows = [QUICStreamID: MultiplexedFlowIdentifier]()

    var localCIDLength: Int = 0  // would be private(set)
    private var initialSourceConnectionID: QUICConnectionID?
    private var initialStatelessResetToken: QUICStatelessResetToken?
    private var disableAutomaticNewConnectionIDs = false
    private var resendRejectedEarlyDataAutomatically = false

    /// The message identifier of every inbound stream's metadata on this connection. A stream's metadata
    /// is not a message, so the streams of a connection share one identifier, which saves the locked
    /// counter a fresh insecure identifier takes for each stream. It is not unique per stream, and does
    /// not identify a stream (the stream ID does).
    private let inboundStreamMessageIdentifier = SystemUUID(insecure: true)

    private(set) var allowPMTUD = false
    private(set) var pmtudIgnoreCost = false
    private(set) var pmtudInterval: NetworkDuration? = nil

    private(set) var earlyDataAccepted = false
    private var earlyDataVerdictApplied = false
    private var drainingScheduled = false

    fileprivate var flowsHaveEverMarkedIdle = false

    // MARK: Path

    // The path the connection sends on. A path is only reached by borrowing it from the path entries, so
    // the connection keeps its identifier, not the path.
    var currentPathID: MultiplexingPathIdentifier?

    // Set when a path changed what the migration timer waits for. The timer looks at every path, so
    // it is reset once they are all in the path entries.
    var migrationTimerResetPending: Bool {
        get { migrationWork.migrationTimerResetPending }
        set { migrationWork.migrationTimerResetPending = newValue }
    }
    // The time the path that asked for the reset was working at, which the reset is measured from
    var migrationTimerResetNow: NetworkClock.Instant {
        get { migrationWork.migrationTimerResetNow }
        set { migrationWork.migrationTimerResetNow = newValue }
    }

    // The state as it was when work on the current path began. See `CurrentPathState`.
    var heldCurrentPathState = CurrentPathState()

    /// Used to vend criticial path information out to the connection while the path may be borrowed
    var currentPathState: CurrentPathState {
        withCurrentPath { (path: inout QUICPath) in path.snapshot } ?? heldCurrentPathState
    }

    private(set) var initialMSS = Constants.initialMSS
    private(set) var pathPropertiesMTU = 0

    /// Check to determine if packet pacing is enabled for the cuurent path after the connection goes into connected.
    func isPacing(on path: borrowing QUICPath) -> Bool {
        guard path.pathIdentifier == currentPathID, path.pacer.enabled,
            state == .connected, !trafficManagementBackground
        else {
            return false
        }
        return path.ecnState.state == .capable || path.pacePackets
    }

    // MARK: Logging
    public var qlogConfiguration: QLogConfiguration?
    private(set) var qLog: QLog?

    var stats: Statistics

    var logIDString: String { self.log.logPrefix }
    var initialInterface: Interface? = nil

    // MARK: Flags

    private(set) var isServer = false
    // Whether the peer chose a zero-length CID during the handshake, which it can never replace
    var peerUsesZeroLengthCID = false
    private(set) var isCancelled = false
    var hasSentDataBlocked = false
    private(set) var versionReceived = false
    private(set) var retryReceived = false
    private var retrySCID: QUICConnectionID?
    private(set) var spinBitEnabled = false
    private(set) var autoReceivedBuffer = false
    private(set) var outboundDataPending = false
    private(set) var trafficManagementBackground = false
    private(set) var initialKeysDiscarded = false
    private(set) var receivedHandshakePacket = false
    var discardCryptoFrames = false
    private(set) var initialSpinValue = false
    private(set) var retryEnabled = false
    var earlyDataSignalled = false
    private(set) var inError = false
    var hasAdvertisedMaxData = false
    private(set) var waitingForOutstandingKeepAliveAcks = false
    private(set) var tlsOptions: SwiftTLSProtocol.Options?
    #if !NETWORK_STANDALONE
    private var sessionStateUpdateHandler: (([UInt8], [UInt8]) -> Bool)?
    #endif
    private(set) var testSendingShortPackets = false
    private(set) var migrationSupported = false
    #if !NETWORK_EMBEDDED
    var trafficAnalysis = TrafficAnalysisState()
    #endif

    private var pendOutboundData = false  // Don't immediately process application sends

    // false == IPv6, true == IPv4
    private(set) var initialAddressIsIPv4 = false

    #if NETWORK_EMBEDDED
    let isL4SEnabled = false
    #else
    private(set) var isL4SEnabled = false
    #endif
    private(set) var isHandshakeConfirmed = false

    public var pacingEnabled: Bool = false

    // Whether every DATAGRAM frame carries an RFC 9297 Quarter Stream ID. That is the only DATAGRAM
    // flow ID supported; the allocated flow IDs of earlier drafts are not.
    private(set) var datagramUseQuarterStreamID = false
    var datagramUseContextID = false

    private(set) var maximumConcurrentBidirectionalStreams: Int?
    private(set) var maximumConcurrentUnidirectionalStreams: Int?

    private var originalDCID: QUICConnectionID
    var initialDCID: QUICConnectionID?
    // Server only: the SCID of the client's first Initial. Later Initials must carry the same one.
    private var clientInitialSCID: QUICConnectionID?
    // Server only: the DCID the client picked for its first Initial. The client keeps sending to
    // it until it receives our Initial, so the listener must route it to this connection. Cleared
    // once the handshake is confirmed. It has no sequence number, so it is not in `localCIDs`.
    private(set) var acceptedOriginalDCID: QUICConnectionID?

    // The CIDs a listener should route to this connection: the ones we issued, plus the client's
    // original DCID during the handshake
    var localConnectionIDsForRouting: [QUICConnectionID] {
        var connectionIDs = localCIDs.managedConnectionIDs.map { $0.connectionID }
        if let acceptedOriginalDCID {
            connectionIDs.append(acceptedOriginalDCID)
        }
        return connectionIDs
    }

    var initialToken: [UInt8]?
    var newToken: [UInt8]?

    var closeFrameType: FrameType?

    // The error code and reason sent/received in a CONNECTION_CLOSE frame.
    public var closeError: QUICTransportError?
    // Set when the peer sends a CONNECTION_CLOSE frame of type 0x1c.
    var receivedConnectionClose = false

    // The error code and reason sent/received in an APPLICATION_CLOSE frame.
    public var applicationCloseError: QUICApplicationError?
    // Set when the peer sends a CONNECTION_CLOSE frame of type 0x1d.
    var receivedApplicationClose = false
    // Set when a packet ends with a stateless reset token the peer gave us for a connection ID in use.
    var receivedStatelessReset = false

    /// Whether the peer ended the connection, with a CONNECTION_CLOSE frame or a stateless reset.
    /// `close` then enters the draining state and sends nothing.
    var peerClosedConnection: Bool {
        receivedConnectionClose || receivedApplicationClose || receivedStatelessReset
    }
    #if NETWORK_PRIVATE
    var privateStorage = QUICConnectionPrivateStorage()
    #endif

    // The error to be reported to app when draining or
    // closing the connection.
    var errorToReport: NetworkError?

    /// Lends out the current path, in place, or returns `nil` if there is none or it is already being
    /// borrowed. It does not look the path up in the entries.
    func withCurrentPath<R: ~Copyable>(_ block: (inout QUICPath) -> R) -> R? {
        guard let currentPathID else { return nil }
        return withPath(currentPathID, block)
    }

    public convenience init(context: NetworkContext) {
        self.init(context: context, in: &context.eventContext)
    }

    public init(context: NetworkContext, in eventContext: inout NetworkContext.EventContext) {
        self.context = context
        self.logPrefixer = LogPrefixer("[C?]")
        self.packetParser = PacketParser(logPrefixer: self.logPrefixer)
        ack = Ack(logPrefixer: self.logPrefixer)

        let defaultServerCIDLength = 8

        let dcid = QUICConnectionID(defaultServerCIDLength)
        originalDCID = dcid
        protector = Protector(isClient: true, destinationCID: dcid, logPrefixer: self.logPrefixer)
        crypto = QUICCrypto(context: context, in: &eventContext)

        self.recovery = Recovery(logPrefixer: self.logPrefixer)
        self.localTransportParameters = TransportParameters(logPrefixer: self.logPrefixer)
        self.ecn = ECN()
        self.stats = Statistics()
        self.identifier = InstanceIdentifier(
            eventManager: &self.eventManager,
            in: &eventContext
        )
        self.timer = Timer(
            identifier: self.identifier,
            context: context,
            timerReference: timerReference,
            logPrefixer: logPrefixer
        )
    }

    public func setup(
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?
    ) throws(NetworkError) {
        // `datagramEnableFlowID` without `datagramQuarterStreamID` asks for allocated DATAGRAM flow
        // IDs, which are not supported. Ignoring it would put frames on the wire that a peer using
        // allocated flow IDs misparses, so reject it before setting anything up.
        if let parameters,
            let quicConnectionOptions = quicOptions(from: parameters, for: .allFlows)?
                .perProtocolOptions?.quicConnectionOptions,
            quicConnectionOptions.datagramEnableFlowID, !quicConnectionOptions.datagramQuarterStreamID
        {
            log.error("Allocated DATAGRAM flow IDs are not supported, only Quarter Stream IDs")
            throw NetworkError.posix(EINVAL)
        }

        #if NETWORK_PRIVATE
        self.privateStorage.setupFlowRegistration(path)
        #endif
        self.isServer = parameters?.isServer ?? false
        self.logPrefixer.log.logPrefix = self.log.logPrefix
        self.initialInterface = path?.directInterface ?? nil
        self.logPrefixer.logIDString = ""

        state = .idle

        // Setup metadata callbacks
        self.setMetadataHandlers()

        // `setup` runs on the attach path, which deliberately does not carry the context
        // state, so acquire it here to register the connection's timers.
        fromExternal { eventContext in
            let ackTimerID = timer.insert(
                description: "ACK",
                timerNow: self.now,
                in: &eventContext
            ) { firedAt, timerState in
                self.fireDelayedAckTimer(at: firedAt, in: &timerState)
            }
            self.ack = Ack(connection: self, timerID: ackTimerID, logPrefixer: logPrefixer)

            let recoveryTimerID = timer.insert(
                description: "Recovery",
                timerNow: self.now,
                in: &eventContext
            ) { firedAt, timerState in
                self.fireRecoveryTimer(at: firedAt, in: &timerState)
                // A probe timeout can have made a path lossy, which the strategy hears of now that no path is borrowed
                self.runQueuedMigrationEvents(in: &timerState)
                if self.recovery.ptoLimitReached, !self.state.isTerminal {
                    self.errorToReport = .posix(ETIMEDOUT)
                    self.close(with: .noError, "PTO limit reached", in: &timerState)
                }
            }
            self.recovery = Recovery(
                connection: self,
                timerID: recoveryTimerID,
                logPrefixer: logPrefixer
            )

            migration.timerID = timer.insert(
                description: "Migration",
                timerNow: self.now,
                in: &eventContext
            ) { firedAt, timerState in
                self.migrationTimerFired(at: firedAt, in: &timerState)
            }

            migration.pathRecoveryTimerID = timer.insert(
                description: "Path recovery",
                timerNow: self.now,
                in: &eventContext
            ) { _, timerState in
                self.isPathRecoveryTimerArmed = false
                if !self.state.isTerminal, self.applicationPendingItems.hasUnsentApplicationData {
                    self.log.error("No usable path within the path recovery timeout, closing connection")
                    self.errorToReport = .posix(ETIMEDOUT)
                    self.close(with: .noError, "path recovery timeout", in: &timerState)
                }
            }
        }

        if let remote, case .address(let remoteAddress) = remote.type,
            case .v4 = remoteAddress.type
        {
            initialAddressIsIPv4 = true
        }

        if let path {
            pathPropertiesMTU = path.mtu
            var headerLength = Constants.quicIPv6HeaderSize
            if initialAddressIsIPv4 {
                headerLength = Constants.quicIPv4HeaderSize
            }
            let derivedMTU = path.mtu - headerLength
            if path.mtu > 0 && derivedMTU > Constants.initialMSS {
                initialMSS = derivedMTU
            }
        }

        // What the options say about how to migrate, which is known only once they are read
        var multipathService = Parameters.MultipathServiceType.handover
        if let parameters,
            let quicOptions = quicOptions(from: parameters, for: .allFlows),
            let protocolOptions = quicOptions.perProtocolOptions
        {
            let quicConnectionOptions = protocolOptions.quicConnectionOptions
            self.logIDNumber = quicOptions.logIDNumber ?? 0
            var enableECN = true
            var enableECNEcho = true
            var enableL4s: Bool? = nil  // Default
            enableECN = !quicConnectionOptions.disableECN
            enableECNEcho = !quicConnectionOptions.disableECNEcho
            enableL4s = quicConnectionOptions.enableL4S
            if isServer {
                retryEnabled = quicConnectionOptions.retry
                // Stateless Reset Token
                let statelessResetToken = TransportParameter.statelessResetToken(
                    statelessResetToken: QUICStatelessResetToken()
                )
                localTransportParameters.append(statelessResetToken)
            } else {
                // A client can force version negotiation by setting the initial version to the negotiationPattern (0x?a?a?a?a)
                if quicConnectionOptions.forceVersionNegotiation {
                    self.initialVersion = .negotiationPattern
                    log.info("Setting negotiation pattern")
                }
            }
            if let initialSCID = quicConnectionOptions.initialSourceConnectionID {
                initialSourceConnectionID = initialSCID
            }
            if let statelessResetToken = quicConnectionOptions
                .initialStatelessResetToken
            {
                initialStatelessResetToken = statelessResetToken
            }
            disableAutomaticNewConnectionIDs =
                quicConnectionOptions.disableAutomaticNewConnectionIDs
            resendRejectedEarlyDataAutomatically =
                quicConnectionOptions.resendRejectedEarlyDataAutomatically
            if quicConnectionOptions.keepaliveCount > 0 {
                maxKeepaliveCount = Int(quicConnectionOptions.keepaliveCount)
            }
            maxPTODuration = quicConnectionOptions.maxPTODuration
            pathRecoveryTimeout = quicConnectionOptions.pathRecoveryTimeout

            multipathService = quicConnectionOptions.multipathService ?? .handover
            migration.fallbackThreshold = quicConnectionOptions.fallbackThreshold
            migration.ignoreLinkQuality = quicConnectionOptions.ignoreLinkQuality
            migration.ptoThreshold = quicConnectionOptions.migrationPTOThreshold
            migration.keepaliveThreshold = quicConnectionOptions.migrationKeepaliveThreshold

            allowPMTUD = quicConnectionOptions.pmtud
            pmtudIgnoreCost = quicConnectionOptions.pmtudIgnoreCost
            pmtudInterval = quicConnectionOptions.pmtudUpdateInterval

            // RFC 9000 - 14.1. Initial Datagram Size
            // Datagrams containing Initial packets MAY exceed 1200 bytes if the sender
            // believes that the network path and peer both support the size that it chooses
            let requestedInitialPacketSize = Int(quicConnectionOptions.initialPacketSize)
            if requestedInitialPacketSize > 0 {
                initialMSS = requestedInitialPacketSize
            }

            pacingEnabled = quicConnectionOptions.enablePacing

            testSendingShortPackets =
                quicConnectionOptions.testSendingShortPackets

            #if !NETWORK_EMBEDDED
            trafficAnalysis.configure(quicConnectionOptions.trafficAnalysisDefenses)
            #endif

            forceUnsupportedClientVersion = quicConnectionOptions.forceUnsupportedClientVersion

            qlogConfiguration = quicConnectionOptions.qlogConfiguration

            datagramUseQuarterStreamID =
                quicConnectionOptions.datagramQuarterStreamID
            datagramUseContextID = quicConnectionOptions.datagramContextID

            maximumConcurrentBidirectionalStreams =
                quicConnectionOptions.maximumConcurrentBidirectionalStreams
            maximumConcurrentUnidirectionalStreams =
                quicConnectionOptions.maximumConcurrentUnidirectionalStreams

            if !quicConnectionOptions.disableSpinBit {
                // RFC9000: "Even when the spin bit is not disabled by
                // the administrator, endpoints MUST disable their use
                // of the spin bit for a random selection of at least
                // one in every 16 network paths, or for one in every
                // 16 connection IDs, in order to ensure that QUIC
                // connections that disable the spin bit are commonly
                // observed on the network."
                var randomNumberGenerator = SystemRandomNumberGenerator()
                spinBitEnabled = UInt8.random(in: 0..<16, using: &randomNumberGenerator) > 0
                if !spinBitEnabled {
                    // It's recommended that the spin value is set
                    // to a random value when we are not using the spin bit.
                    initialSpinValue = UInt8.random(in: 0...1) > 0
                }
            } else {
                // The application has asked us to disable the spin bit.
                spinBitEnabled = false
                initialSpinValue = quicConnectionOptions.spinBitValue
            }
            // Setup ECN
            ecn = ECN(
                echoEnabled: enableECNEcho,
                markingEnabled: enableECN,
                l4sEnabled: enableL4s,
                logPrefixer: self.logPrefixer
            )
            setupLocalTransportParameters(quicOptions: quicOptions)

            tlsOptions = quicOptions.tlsOptions
            #if !NETWORK_STANDALONE
            if let tlsState = quicConnectionOptions.tlsState {
                tlsOptions?.sessionState = tlsState
            }
            if let quicState = quicConnectionOptions.quicState {
                tlsOptions?.resumedQUICTransportParameters = quicState
            }
            sessionStateUpdateHandler = { quicState, tlsState in
                quicConnectionOptions.executeSessionStateUpdateBlock(quicState: quicState, tlsState: tlsState)
            }
            #endif
        }

        // A server follows its peer; a client follows the best path its multipath service allows, or does not migrate.
        // The service comes from the options, which are only known here.
        migration.strategy = Migration.strategy(
            isServer: isServer,
            multipathService: multipathService
        )
        #if QlogOutput
        // There are 2 ways to setup a Qlog directory, one through the configuration and one through Preferences
        if qlogConfiguration == nil && QUICPreferences.shared.quiclogDirectory != "" {
            qlogConfiguration = QLogConfiguration(logPath: QUICPreferences.shared.quiclogDirectory)
        }
        // Only setup qlog if the directory is set
        if let qlogConfiguration {
            self.qLog = QLog(configuration: qlogConfiguration, context: context)
            log.info("QLog setup with configuration: \(qlogConfiguration)")
        }
        #endif
        log.info("Setup QUIC connection (spin bit \(spinBitEnabled ? "enabled" : "disabled"))")
    }

    public func setup(
        flow flowID: MultiplexedFlowIdentifier,
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?
    ) throws(NetworkError) {

        guard let parameters,
            let quicOptions = quicOptions(from: parameters, for: flowID),
            let protocolOptions = quicOptions.perProtocolOptions
        else {
            throw NetworkError.posix(EINVAL)
        }

        if protocolOptions.isDatagram {
            let didSetup: Void? = try performOnDatagramFlow(flowID) {
                (datagramFlow: inout SecondaryFlow) throws(NetworkError) in
                try setupNewDatagramFlow(&datagramFlow, with: protocolOptions)
            }
            guard didSetup != nil else {
                throw NetworkError.posix(ENOENT)
            }
        } else {
            guard hasFlow(flowID) else {
                throw NetworkError.posix(ENOENT)
            }
            setupNewOutboundStream(flow: flowID, with: protocolOptions)
        }
    }

    // Path events carry the path's addresses, so keep them from when the path is added.
    public func setup(
        path pathID: MultiplexingPathIdentifier,
        remote: Endpoint?,
        local: Endpoint?,
        parameters: Parameters?,
        path: PathProperties?
    ) throws(NetworkError) {
        let found: Void? = withPath(pathID) { (quicPath: inout QUICPath) in
            quicPath.localEndpoint = local
            quicPath.remoteEndpoint = remote
        }
        guard found != nil else {
            throw NetworkError.posix(ENOENT)
        }
    }

    deinit {
        // Any streams still here were never detached. Give back what they hold.
        multiplexedFlows.forEachFlow { $0.releaseResources() }
        self.qLog = nil
    }

    func setMSS(_ newMSS: Int, on path: inout QUICPath) {
        if _slowPath(newMSS < Constants.initialMSS) {
            path.mss = Constants.initialMSS
        } else if path.maximumMSS > Constants.initialMSS && newMSS > path.maximumMSS {
            path.mss = path.maximumMSS
        } else if newMSS < path.initialMSS {
            path.mss = path.initialMSS
        } else {
            path.mss = newMSS
        }
        path.congestionControlMSSChanged(mss: path.mss)
        holdStateIfCurrent(path)
        if path.pathIdentifier == currentPathID {
            applyToAllSecondaryFlows { (datagramFlow: inout SecondaryFlow) in
                datagramFlow.updateUsableDatagramFrameSize(connection: self, path: path)
            }
        }
    }

    func setInitialMSS(on path: inout QUICPath) {
        setMSS(initialMSS, on: &path)
    }

    // Applies the connection's L4S setting to a path. Must run after `path.set()`, since the
    // path's `setup()` replaces the pacer and congestion control that this configures.
    func setupL4S(on path: inout QUICPath) {
        path.setupL4SState(l4sEnabled: ecn.useECT1)
        if path.l4sEnabled && QUICPreferences.shared.ackCompressionEnabled {
            // Disable ACK compression when L4S is enabled.
            ack.disableAckCompression = true
        }
    }

    func updateMaxBidirectionalStreamsFromApplication(
        _ maximumStreams: Int,
        in eventContext: inout NetworkContext.EventContext
    ) {
        let newMaxStreams = max(maximumStreams, self.bidirectionalStreams.localMaxStreams)
        if newMaxStreams > Constants.maxStreamLimit {
            self.close(with: .streamLimitError, "MAX_STREAMS value over limit", in: &eventContext)
            self.log.error("Received MAX_STREAMS value too large: \(maximumStreams)")
            return
        }
        log.notice("Advertising MAX_STREAMS bidi: \(newMaxStreams)")
        self.withMutableQUICStreams(unidirectional: false) {
            mutableStreamsState in
            mutableStreamsState.updateLocalMaxStreams(
                newMaxStreams: Int(newMaxStreams),
                logIDString: self.logPrefixer.logIDString
            )
        }
        self.sendMaxStreamsBidirectional()

        self.sendFrames(in: &eventContext)
    }

    func updateMaxUnidirectionalStreamsFromApplication(
        _ maximumStreams: Int,
        in eventContext: inout NetworkContext.EventContext
    ) {
        let newMaxStreams = max(maximumStreams, self.unidirectionalStreams.localMaxStreams)
        if newMaxStreams > Constants.maxStreamLimit {
            self.close(with: .streamLimitError, "MAX_STREAMS value over limit", in: &eventContext)
            self.log.error("Received MAX_STREAMS value too large: \(maximumStreams)")
            return
        }
        log.notice("Advertising MAX_STREAMS uni: \(newMaxStreams)")
        self.withMutableQUICStreams(unidirectional: true) {
            mutableStreamsState in
            mutableStreamsState.updateLocalMaxStreams(
                newMaxStreams: Int(newMaxStreams),
                logIDString: self.logPrefixer.logIDString
            )
        }
        self.sendMaxStreamsUnidirectional()

        self.sendFrames(in: &eventContext)
    }

    func setMetadataHandlers() {

        // Set handlers

        #if !NETWORK_EMBEDDED
        // Setup the local_max_streams_bidirectional_handler
        // These metadata handlers are invoked by the application, so they are genuine entry
        // points into the stack and acquire the event context here.
        self.connectionMetadata.setLocalMaxStreamsBidirectional { maxStreams in
            self.fromExternal { eventContext in
                self.updateMaxBidirectionalStreamsFromApplication(Int(maxStreams), in: &eventContext)
            }
        }

        self.connectionMetadata.setLocalMaxStreamsUnidirectional { (maxStreams: UInt64) in
            self.fromExternal { eventContext in
                self.updateMaxUnidirectionalStreamsFromApplication(Int(maxStreams), in: &eventContext)
            }
        }

        self.connectionMetadata.setKeepalive { (keepaliveDuration: NetworkDuration?) in
            self.fromExternal { eventContext in
                self.keepaliveConfigure(
                    duration: keepaliveDuration ?? Constants.defaultKeepaliveDuration,
                    in: &eventContext
                )
            }
        }

        // Get handlers
        self.connectionMetadata.getLocalMaxStreamsBidirectional {
            let localMaxStreams = UInt64(self.bidirectionalStreams.localMaxStreams)
            self.log.debug("Local bidi max_streams=\(localMaxStreams)")
            return localMaxStreams
        }
        self.connectionMetadata.getLocalMaxStreamsUnidirectional {
            let localMaxStreams = UInt64(self.unidirectionalStreams.localMaxStreams)
            self.log.debug("Local uni max_streams=\(localMaxStreams)")
            return localMaxStreams
        }
        self.connectionMetadata.getRemoteMaxStreamsBidirectional {
            let remoteMaxStreams = UInt64(self.bidirectionalStreams.remoteMaxStreams)
            self.log.debug("Remote bidi max_streams=\(remoteMaxStreams)")
            return remoteMaxStreams
        }
        self.connectionMetadata.getRemoteMaxStreamsUnidirectional {
            let remoteMaxStreams = UInt64(self.unidirectionalStreams.remoteMaxStreams)
            self.log.debug("Remote uni max_streams=\(remoteMaxStreams)")
            return remoteMaxStreams
        }
        self.connectionMetadata.getKeepalive {
            self.keepaliveDuration
        }

        self.connectionMetadata.getLocalConnectionIDs {
            self.localConnectionIDsForRouting
        }
        #endif
    }

    func unsetMetadataHandlers(
        on metadata: QUICConnectionProtocol.QUICConnectionMetadata? = nil
    ) {
        #if !NETWORK_EMBEDDED
        let metadata = metadata ?? self.connectionMetadata
        // Explicitly break any strongly captured references to self from setMetadataHandlers
        metadata.setKeepaliveHandler = nil
        metadata.getKeepaliveHandler = nil
        metadata.setLocalMaxStreamsBidirectionalHandler = nil
        metadata.setLocalMaxStreamsUnidirectionalHandler = nil
        metadata.getLocalMaxStreamsBidirectionalHandler = nil
        metadata.getLocalMaxStreamsUnidirectionalHandler = nil
        metadata.getRemoteMaxStreamsBidirectionalHandler = nil
        metadata.getRemoteMaxStreamsUnidirectionalHandler = nil
        metadata.getLocalConnectionIDsHandler = nil
        #endif
    }

    func validateRemoteTransportParametersUpdate(
        fromEarlyData old: TransportParameters,
        updated new: TransportParameters,
        in eventContext: inout NetworkContext.EventContext
    ) {
        guard earlyDataAccepted else { return }

        // If 0-RTT data is accepted by the server, the server MUST NOT reduce any limits
        // or alter any values that might be violated by the client with its 0-RTT data.
        // In particular, a server that accepts 0-RTT data MUST NOT set values for the
        // following parameters that are smaller than the remembered values of the parameters.
        //
        // - active_connection_id_limit
        // - initial_max_data
        // - initial_max_stream_data_bidi_local
        // - initial_max_stream_data_bidi_remote
        // - initial_max_stream_data_uni
        // - initial_max_streams_bidi
        // - initial_max_streams_uni

        let oldCIDLimit = old.intValue(.activeConnectionIDLimit)
        let newCIDLimit = new.intValue(.activeConnectionIDLimit)
        guard newCIDLimit >= oldCIDLimit else {
            log.error(
                "Server reduced active_connection_id_limit from \(oldCIDLimit) to \(newCIDLimit)"
            )
            close(with: .protocolViolation, "Server reduced active_connection_id_limit", in: &eventContext)
            return
        }

        let oldInitialMaxData = old.intValue(.initialMaxData)
        let newInitialMaxData = new.intValue(.initialMaxData)
        guard newInitialMaxData >= oldInitialMaxData else {
            log.error(
                "Server reduced initial_max_data from \(oldInitialMaxData) to \(newInitialMaxData)"
            )
            close(with: .protocolViolation, "Server reduced initial_max_data", in: &eventContext)
            return
        }

        let oldInitialMaxStreamDataBidiLocal = old.intValue(.initialMaxStreamDataBidirectionalLocal)
        let newInitialMaxStreamDataBidiLocal = new.intValue(.initialMaxStreamDataBidirectionalLocal)
        guard newInitialMaxStreamDataBidiLocal >= oldInitialMaxStreamDataBidiLocal else {
            log.error(
                "Server reduced initial_max_stream_data_bidi_local from \(oldInitialMaxStreamDataBidiLocal) to \(newInitialMaxStreamDataBidiLocal)"
            )
            close(with: .protocolViolation, "Server reduced initial_max_stream_data_bidi_local", in: &eventContext)
            return
        }

        let oldInitialMaxStreamDataBidiRemote = old.intValue(
            .initialMaxStreamDataBidirectionalRemote
        )
        let newInitialMaxStreamDataBidiRemote = new.intValue(
            .initialMaxStreamDataBidirectionalRemote
        )
        guard newInitialMaxStreamDataBidiRemote >= oldInitialMaxStreamDataBidiRemote else {
            log.error(
                "Server reduced initial_max_stream_data_bidi_remote from \(oldInitialMaxStreamDataBidiRemote) to \(newInitialMaxStreamDataBidiRemote)"
            )
            close(with: .protocolViolation, "Server reduced initial_max_stream_data_bidi_remote", in: &eventContext)
            return
        }

        let oldInitialMaxStreamDataUni = old.intValue(.initialMaxStreamDataUnidirectional)
        let newInitialMaxStreamDataUni = new.intValue(.initialMaxStreamDataUnidirectional)
        guard newInitialMaxStreamDataUni >= oldInitialMaxStreamDataUni else {
            log.error(
                "Server reduced initial_max_stream_data_uni from \(oldInitialMaxStreamDataUni) to \(newInitialMaxStreamDataUni)"
            )
            close(with: .protocolViolation, "Server reduced initial_max_stream_data_uni", in: &eventContext)
            return
        }

        let oldInitialMaxStreamsBidi = old.intValue(.initialMaxStreamsBidirectional)
        let newInitialMaxStreamsBidi = new.intValue(.initialMaxStreamsBidirectional)
        guard newInitialMaxStreamsBidi >= oldInitialMaxStreamsBidi else {
            log.error(
                "Server reduced initial_max_streams_bidi from \(oldInitialMaxStreamsBidi) to \(newInitialMaxStreamsBidi)"
            )
            close(with: .protocolViolation, "Server reduced initial_max_streams_bidi", in: &eventContext)
            return
        }

        let oldInitialMaxStreamsUni = old.intValue(.initialMaxStreamsUnidirectional)
        let newInitialMaxStreamsUni = new.intValue(.initialMaxStreamsUnidirectional)
        guard newInitialMaxStreamsUni >= oldInitialMaxStreamsUni else {
            log.error(
                "Server reduced initial_max_streams_uni from \(oldInitialMaxStreamsUni) to \(newInitialMaxStreamsUni)"
            )
            close(with: .protocolViolation, "Server reduced initial_max_streams_uni", in: &eventContext)
            return
        }
    }

    #if !NETWORK_STANDALONE
    /// Pairs each ticket with the transport parameters it may resume with.
    func reportSessionTickets(_ tickets: [[UInt8]]) {
        guard let handler = sessionStateUpdateHandler,
            let remoteTransportParameters,
            !remoteTransportParametersForEarlyData,
            let quicState = try? remoteTransportParameters.serialize(forEarlyData: true)
        else {
            return
        }
        for ticket in tickets {
            if !handler(quicState, ticket) {
                return
            }
        }
    }
    #endif

    // Set the remote transport parameter values, received as part of the TLS handshake
    // Validation and application to the connection occurs later, when
    // applyRemoteTransportParameters() is called after the handshake completes
    func setRemoteTransportParameters(
        _ remoteTransportParameters: TransportParameters,
        earlyData: Bool,
        in eventContext: inout NetworkContext.EventContext
    ) {
        if remoteTransportParametersForEarlyData, !earlyData,
            let fromEarlyData = self.remoteTransportParameters
        {
            validateRemoteTransportParametersUpdate(
                fromEarlyData: fromEarlyData,
                updated: remoteTransportParameters,
                in: &eventContext
            )
        }

        self.remoteTransportParametersForEarlyData = earlyData
        self.remoteTransportParameters = remoteTransportParameters
    }

    // Application and validation of the parameters occurs here. This checks that
    // the transport parameter values match the connection values (CIDs, etc),
    // and updates state on the connection
    func applyRemoteTransportParameters(
        _ remoteTransportParameters: TransportParameters,
        in eventContext: inout NetworkContext.EventContext
    ) {
        // An endpoint MUST treat any of the following as a connection
        // error of type PROTOCOL_VIOLATION:
        //
        // - absence of the initial_source_connection_id transport parameter
        // from either endpoint,
        // - absence of the original_destination_connection_id transport
        // parameter from the server,
        // - absence of the retry_source_connection_id transport parameter
        // from the server after receiving a Retry packet,
        // - presence of the retry_source_connection_id transport parameter
        // when no Retry packet was received, or
        // - a mismatch between values received from a peer in these transport
        // parameters and the value sent in the corresponding Destination or
        // Source Connection ID fields of Initial packets.
        guard let initialSCID = remoteTransportParameters[.initialSCID],
            initialSCID.connectionID == self.withCurrentPath({ (path: inout QUICPath) in path.dcid }) ?? nil
        else {
            log.error("Missing/invalid initial SCID")
            close(with: .protocolViolation, "missing/invalid initial SCID TP", in: &eventContext)
            return
        }

        if !isServer {
            guard let originalDCID = remoteTransportParameters[.originalDCID],
                originalDCID.connectionID == self.originalDCID
            else {
                log.error("Missing/invalid original DCID")
                close(with: .protocolViolation, "missing/invalid original DCID TP", in: &eventContext)
                return
            }

            let retrySCID = remoteTransportParameters[.retrySCID]
            if retryReceived {
                guard let retrySCID, retrySCID.connectionID == self.retrySCID else {
                    log.error("Missing/invalid RETRY SCID TP")
                    close(with: .protocolViolation, "missing/invalid RETRY SCID TP", in: &eventContext)
                    return
                }
            } else {
                guard retrySCID == nil else {
                    log.error("RETRY SCID TP without receiving a RETRY")
                    close(with: .protocolViolation, "RETRY SCID TP without receiving a RETRY", in: &eventContext)
                    return
                }
            }
        }

        /*
         * A client MUST NOT include any server-only transport parameter:
         * original_destination_connection_id, preferred_address,
         * retry_source_connection_id, or stateless_reset_token.
         * A server MUST treat receipt of any of these transport
         * parameters as a connection error of type TRANSPORT_PARAMETER_ERROR.
         */
        if self.isServer
            && (remoteTransportParameters[.originalDCID] != nil
                || remoteTransportParameters[.preferredAddress] != nil
                || remoteTransportParameters[.retrySCID] != nil
                || remoteTransportParameters[.statelessResetToken] != nil)
        {
            log.error("Client sent invalid transport parameters")
            close(with: .transportParameterError, "invalid TP: ODCID/ISCID/SRT/PA", in: &eventContext)
            return
        }

        // The peer's max_ack_delay is stored in the RTT struct where it's most
        // often used.
        let remoteMaxAckDelay = remoteTransportParameters[.maxAckDelay]?.duration ?? Ack.defaultMaxDelay
        _ = withCurrentPath { (path: inout QUICPath) in
            path.rtt.remoteMaxAckDelay = remoteMaxAckDelay
        }

        if let ackDelayExponent = remoteTransportParameters[.ackDelayExponent] {
            ack.remoteDelayExponent = ackDelayExponent.value
        } else {
            ack.remoteDelayExponent = TransportParameter.defaultValue(forType: .ackDelayExponent)!
        }

        // The remote transport parameter determines the limit for how many
        // local CIDs we are allowed to send
        if let activeConnectionIDLimit = remoteTransportParameters[.activeConnectionIDLimit] {
            localCIDs.activeConnectionIDLimit = activeConnectionIDLimit.value
            connectionMetadata.activeConnectionIDLimit = activeConnectionIDLimit.value
        } else {
            localCIDs.activeConnectionIDLimit = TransportParameter.defaultValue(
                forType: .activeConnectionIDLimit
            )!
            connectionMetadata.activeConnectionIDLimit = TransportParameter.defaultValue(
                forType: .activeConnectionIDLimit
            )!
        }

        if let maxUDPPayloadSize = remoteTransportParameters[.maxUDPPayloadSize] {
            remoteMaximumUDPPayloadSize = max(
                min(maxUDPPayloadSize.value, TransportParameters.maxUDPPayloadSize),
                TransportParameters.minUDPPayloadSize
            )
        } else {
            remoteMaximumUDPPayloadSize = TransportParameter.defaultValue(
                forType: .maxUDPPayloadSize
            )!
        }

        withCurrentPath { path in
            guard let dcid = path.dcid, dcid.length > 0 else {
                return
            }
            if !isServer,
                let originalStatelessResetToken = remoteTransportParameters[.statelessResetToken]
            {
                // Server sends its stateless reset token in transport parameters.
                // Parse from transport parameters advertised from the remote.
                // Therefore we delay the addition of dcid to the remote array
                // till handshake completion.
                do throws(QUICError) {
                    try remoteCIDs.insert(
                        sequenceNumber: 0,
                        connectionID: dcid,
                        token: originalStatelessResetToken.statelessResetToken,
                        used: true
                    )
                } catch {
                    // Not a fatal error; duplicates are not a problem for the protocol
                    log.error("Error inserting remote CID: \(error)")
                }
            } else {
                // Stateless reset tokens are optional. Add a special managed connection ID without a stateless retry.
                do throws(QUICError) {
                    try remoteCIDs.insertInitialConnectionID(dcid)
                } catch {
                    // Not a fatal error; duplicates are not a problem for the protocol
                    log.error("Error inserting remote CID: \(error)")
                }
            }
        }

        if let preferredAddress = remoteTransportParameters[.preferredAddress] {
            let preferredAddress = preferredAddress.preferredAddress
            if preferredAddress.connectionID.length > 0 {
                do {
                    try remoteCIDs.insert(
                        sequenceNumber: QUICConnectionIDList.preferredAddressSequenceNumber,
                        connectionID: preferredAddress.connectionID,
                        token: preferredAddress.statelessResetToken
                    )
                } catch {
                    // Not a fatal error
                    log.error("Error inserting remote CID for a preferred address: \(error)")
                }
            }
            // The preferred address CID is sequence 1, so the peer's NEW_CONNECTION_ID frames
            // start at 2 (RFC 9000, Section 5.1.1).
            _ = receivedRemoteCIDSequenceNumbers.insert(
                QUICConnectionIDList.preferredAddressSequenceNumber,
                maximumOutOfOrder: 2 * remoteCIDs.activeConnectionIDLimit
            )
            migrationSupported = true
            migration.addPreferredAddress(preferredAddress)
        }
    }

    func setCIDsOnLocalTransportParameters(path: borrowing QUICPath) {
        if let scid = path.scid {
            let initialSCIDParam = TransportParameter.initialSCID(connectionID: scid)
            localTransportParameters.append(initialSCIDParam)
            log.info("Setting initial SCID (length \(scid.length)) on local transport parameters")

            if isServer, let managedCID = localCIDs.find(connectionID: scid) {
                localTransportParameters.append(
                    .statelessResetToken(statelessResetToken: managedCID.token)
                )
                log.info("Setting SCID stateless reset token on local transport parameters")
            }
        }
        if isServer {
            // Use initialDCID on the server if present on the server, otherwise use originalDCID
            if let _initialDCID = initialDCID {
                let originalDCIDParam = TransportParameter.originalDCID(connectionID: _initialDCID)
                localTransportParameters.append(originalDCIDParam)
            } else {
                let originalDCIDParam = TransportParameter.originalDCID(connectionID: originalDCID)
                localTransportParameters.append(originalDCIDParam)
            }
            if let retrySCID = retrySCID {
                let _retrySCID = TransportParameter.retrySCID(connectionID: retrySCID)
                localTransportParameters.append(_retrySCID)
            }

            log.info(
                "Setting original DCID (length \(originalDCID.length)) on local transport parameters"
            )
        }
    }

    func setupLocalTransportParameters(quicOptions: ProtocolOptions<QUICProtocol>) {

        let activeConnectionIDLimit = TransportParameter.activeConnectionIDLimit(
            value: Constants.activeCIDLimit
        )
        localTransportParameters.append(activeConnectionIDLimit)

        // The local transport parameter determines the limit for how many
        // remote CIDs we are willing to track
        remoteCIDs.activeConnectionIDLimit = activeConnectionIDLimit.value

        log.info("Setting up local transport parameters")

        // Initialize the values for the next stream IDs that we expect
        // to see from the peer.  Since we haven't received any stream yet
        // these values represent the first stream IDs that we expect to see.
        // They will be used when we receive streams out of order.
        if isServer {
            bidirectionalStreams.nextInboundStreamID = QUICStreamID(0)
            unidirectionalStreams.nextInboundStreamID = QUICStreamID(2)
        } else {
            bidirectionalStreams.nextInboundStreamID = QUICStreamID(1)
            unidirectionalStreams.nextInboundStreamID = QUICStreamID(3)
        }

        if var maxUDPPayloadSize = quicOptions.perProtocolOptions?.quicConnectionOptions
            .maxUDPPayloadSize
        {
            if maxUDPPayloadSize < TransportParameters.minUDPPayloadSize {
                maxUDPPayloadSize = UInt16(TransportParameters.minUDPPayloadSize)
            } else if maxUDPPayloadSize > TransportParameters.maxUDPPayloadSize {
                maxUDPPayloadSize = UInt16(TransportParameters.maxUDPPayloadSize)
            }
            localTransportParameters.append(.maxUDPPayloadSize(value: UInt64(maxUDPPayloadSize)))
        }

        if var maxDatagramFrameSize = quicOptions.perProtocolOptions?.quicConnectionOptions
            .maxDatagramFrameSize
        {
            if maxDatagramFrameSize > TransportParameters.maxDatagramFrameSize {
                maxDatagramFrameSize = UInt16(TransportParameters.maxDatagramFrameSize)
            }
            localTransportParameters.append(
                .maxDatagramFrameSize(value: UInt64(maxDatagramFrameSize))
            )
        }

        setupInitialMaxDatas(quicOptions: quicOptions)
        setupInitialMaxStreams(quicOptions: quicOptions)

        if let idleTimeout = quicOptions.perProtocolOptions?.quicConnectionOptions.idleTimeout {
            localTransportParameters.append(
                .maxIdleTimeout(duration: idleTimeout)
            )
        }
        logTransportParameters(owner: .local, transportParameters: localTransportParameters)
    }

    private func logTransportParameters(
        owner: QLogOwner?,
        transportParameters: TransportParameters
    ) {
        #if QlogOutput
        if let qLog {
            qLog.parametersSet(
                owner: owner,
                transportParameters: transportParameters,
                timestamp: self.now
            )
        }
        #endif
    }

    // Flow control params are special as they decide whether
    // we should do auto-tuning of receive buffer or not. They
    // get all the QUIC option values and if any one them is
    // not set, then fall back to use protocol default values.
    private func setupInitialMaxDatas(quicOptions: ProtocolOptions<QUICProtocol>) {
        // Setup initialMaxData
        var initialMaxData = quicOptions.connectionOptions.initialMaxData
        if initialMaxData == UInt64.max {
            initialMaxData = UInt64(FlowControlGlobals.shared.initialMaxData)
        }
        localTransportParameters.append(TransportParameter.initialMaxData(value: initialMaxData))

        flowControlState.initializeMaxDataValues(
            remoteMaxData: UInt64(FlowControlGlobals.shared.initialMaxData),
            localMaxData: UInt64(initialMaxData)
        )

        // Setup initialMaxStreamDataBidirectionalLocal
        var initialMaxStreamDataBidirectionalLocal = quicOptions.connectionOptions
            .initialMaxStreamDataBidirectionalLocal
        if initialMaxStreamDataBidirectionalLocal == UInt64.max {
            initialMaxStreamDataBidirectionalLocal = UInt64(
                FlowControlGlobals.shared.initialMaxBidirectionalStreamLocalData
            )
        }
        localTransportParameters.append(
            TransportParameter.initialMaxStreamDataBidirectionalLocal(
                value: initialMaxStreamDataBidirectionalLocal
            )
        )

        // Setup initialMaxStreamDataBidirectionalRemote
        var initialMaxStreamDataBidirectionalRemote = quicOptions.connectionOptions
            .initialMaxStreamDataBidirectionalRemote
        if initialMaxStreamDataBidirectionalRemote == UInt64.max {
            initialMaxStreamDataBidirectionalRemote = UInt64(
                FlowControlGlobals.shared.initialMaxBidirectionalStreamRemoteData
            )
        }
        localTransportParameters.append(
            TransportParameter.initialMaxStreamDataBidirectionalRemote(
                value: initialMaxStreamDataBidirectionalRemote
            )
        )

        // Setup initialMaxStreamDataUnidirectional
        var initialMaxStreamDataUnidirectional = quicOptions.connectionOptions
            .initialMaxStreamDataUnidirectional
        if initialMaxStreamDataUnidirectional == UInt64.max {
            initialMaxStreamDataUnidirectional = UInt64(
                FlowControlGlobals.shared.initialMaxUnidirectionalStreamData
            )
        }
        localTransportParameters.append(
            TransportParameter.initialMaxStreamDataUnidirectional(
                value: initialMaxStreamDataUnidirectional
            )
        )

    }

    private func setupInitialMaxStreams(quicOptions: ProtocolOptions<QUICProtocol>) {
        // Setup initialMaxStreamsBidirectional
        var initialMaxStreamsBidirectional = UInt64(FlowControlGlobals.shared.maxConcurrentStreams)
        if quicOptions.connectionOptions.initialMaxStreamsBidirectional != UInt64.max {
            initialMaxStreamsBidirectional =
                quicOptions.connectionOptions.initialMaxStreamsBidirectional
        }
        let initialMaxStreamsBidirectionalParameter =
            TransportParameter.initialMaxStreamsBidirectional(
                value: UInt64(initialMaxStreamsBidirectional)
            )
        localTransportParameters.append(initialMaxStreamsBidirectionalParameter)

        // Setup initialMaxStreamsUnidirectional
        var initialMaxStreamsUnidirectional = UInt64(FlowControlGlobals.shared.maxConcurrentStreams)
        if quicOptions.connectionOptions.initialMaxStreamsUnidirectional != UInt64.max {
            initialMaxStreamsUnidirectional =
                quicOptions.connectionOptions.initialMaxStreamsUnidirectional
        }
        let initialMaxStreamsUnidirectionalParameter =
            TransportParameter.initialMaxStreamsUnidirectional(
                value: initialMaxStreamsUnidirectional
            )
        localTransportParameters.append(initialMaxStreamsUnidirectionalParameter)

        bidirectionalStreams.updateLocalMaxStreams(
            newMaxStreams: (Int(initialMaxStreamsBidirectional)),
            logIDString: logPrefixer.logIDString
        )
        unidirectionalStreams.updateLocalMaxStreams(
            newMaxStreams: (Int(initialMaxStreamsUnidirectional)),
            logIDString: logPrefixer.logIDString
        )
    }

    public func connect(in eventContext: inout NetworkContext.EventContext) {
        log.debug(
            "Received connection start (isServer: \(self.isServer))"
        )

        // Defer closing until end of processing connection
        deferClosing = true
        defer {
            deferClosing = false
            if closeError != nil {
                close(in: &eventContext)
            }
        }

        // Generate a local CID
        let scid: QUICConnectionID
        if let initialSourceConnectionID {
            if initialSourceConnectionID.isUninitialized {
                // CID was all zeros, just use the length
                scid = QUICConnectionID(initialSourceConnectionID.length)
            } else {
                scid = initialSourceConnectionID
            }
            self.initialSourceConnectionID = nil
        } else {
            let scidLength: Int
            if isServer {
                scidLength = QUICConnectionID.defaultServerSCIDLength
            } else {
                scidLength = QUICConnectionID.defaultClientSCIDLength
            }
            scid = QUICConnectionID(scidLength)
        }
        self.localCIDLength = scid.length

        if isServer, localCIDLength == 0 {
            // Cannot perform active migration with zero-length CIDs
            migration.disableActiveMigration()
            localTransportParameters.append(.disableActiveMigration())
        }

        let statelessResetToken: QUICStatelessResetToken
        if let initialStatelessResetToken {
            statelessResetToken = initialStatelessResetToken
            self.initialStatelessResetToken = nil
        } else {
            statelessResetToken = .init()
        }

        // Set up the initial path
        if currentPathID == nil, let initialPathID = self.somePathIdentifier {
            _ = withPathWork(initialPathID, replayingSendsIn: &eventContext) {
                (initialPath: inout QUICPath, eventContext) in
                initialPath.pacePackets = pacingEnabled
                initialPath.set(interface: self.initialInterface, priority: 0, isInitial: true)
                setupL4S(on: &initialPath)
                log.info("Packet Pacing is \(initialPath.pacePackets ? "enabled" : "disabled")")
                do {
                    try localCIDs.insertInitialConnectionID(scid, token: statelessResetToken)
                } catch {
                    // Not a fatal error; duplicates are not a problem for the protocol
                    log.error("Error inserting initial local CID: \(error)")
                }
                initialPath.setSCID(scid)
                if !isServer {
                    initialPath.assignDCID(originalDCID, in: &eventContext)
                }
                setInitialMSS(on: &initialPath)
                // The path becomes the current one once it is set up. Sends that waited for it are replayed
                // after this, so they find it.
                currentPathID = initialPathID
            }
        }

        if isServer {
            // Servers go from .idle to .initialReceived (in preDecryption) upon receiving
            // an initial packet
        } else {
            if state == .idle {
                // Record handshake start time start
                handshakeStartTime = self.now

                // Start idle timer to terminate unresponded to connection
                guard clientStartIdleTimer(in: &eventContext) else {
                    log.error("Unable to start idle timer")
                    deliverDisconnectedEvent(flow: .allFlows, error: NetworkError.posix(EINVAL), in: &eventContext)
                    return
                }

                signpostConnectInterval = QUICSignpost.connectBegin(id: signpostID)

                _ = withCurrentPath { (path: inout QUICPath) in
                    setCIDsOnLocalTransportParameters(path: path)
                }
                guard let tlsOptions, crypto.start(with: self, tlsOptions: tlsOptions, in: &eventContext) else {
                    log.error("Client failed to start TLS")
                    deliverDisconnectedEvent(flow: .allFlows, error: NetworkError.posix(EINVAL), in: &eventContext)
                    return
                }

                // Clients will go from .idle to .initialSent when the crypto has started and
                // sends the first packet
                state = .initialSent
            }
        }
        // Note: any sendFrames(in: &eventContext) is triggered from crypto, if necessary
    }

    func clientStartIdleTimer(in eventContext: inout NetworkContext.EventContext) -> Bool {
        precondition(
            !isServer,
            "must only be called when acting as a client. Server connections start when clientHello is received."
        )
        return _startIdleTimer(in: &eventContext)
    }

    func serverStartIdleTimer(in eventContext: inout NetworkContext.EventContext) -> Bool {
        precondition(isServer, "must only be called when acting as a server.")
        return _startIdleTimer(in: &eventContext)
    }

    private func _startIdleTimer(in eventContext: inout NetworkContext.EventContext) -> Bool {
        let value = localTransportParameters.maxIdleTimeout
        if value > .zero {
            idleTimeout = value
            log.debug("Parameter configured idle timeout: \(self.idleTimeout)")
        } else {
            idleTimeout = Constants.defaultIdleTimeout
            log.debug("Default idle timeout: \(self.idleTimeout)")
        }

        idleTimerID = timer.insert(
            description: "Idle timeout",
            fromNow: idleTimeout,
            timerNow: self.now,
            in: &eventContext
        ) { firedAt, timerState in
            self.idleTimeoutFired(firedAt: firedAt, in: &timerState)
        }

        guard let idleTimerID else {
            let reason = "Failed to start idle timer"
            log.fault(reason)
            close(with: .internalError, reason, in: &eventContext)
            return false
        }

        log.debug(
            "Starting idle timer \(idleTimerID.description) duration \(self.idleTimeout)"
        )
        return true
    }

    /// The idle timeout both endpoints agreed on, or zero when neither advertised one. RFC 9000,
    /// Section 10.1: "Each endpoint advertises a max_idle_timeout, but the effective value at an
    /// endpoint is computed as the minimum of the two advertised values (or the sole advertised
    /// value, if only one endpoint advertises a non-zero value)."
    var negotiatedIdleTimeout: NetworkDuration {
        let idleTimeoutLocal = localTransportParameters.maxIdleTimeout
        let idleTimeoutRemote = remoteTransportParameters?.maxIdleTimeout ?? .zero
        if idleTimeoutLocal == .zero {
            return idleTimeoutRemote
        } else if idleTimeoutRemote == .zero {
            return idleTimeoutLocal
        }
        return min(idleTimeoutLocal, idleTimeoutRemote)
    }

    // Until the handshake completes, the idle timer runs with our own max_idle_timeout (or the
    // default). Once it completes and the peer's value is known, the timer switches to the value
    // both endpoints agreed on, or is removed if neither advertised one.
    func configureTimeoutPostHandshake(in eventContext: inout NetworkContext.EventContext) {
        guard state == .connected else { return }
        let minIdleTimeout = negotiatedIdleTimeout
        if minIdleTimeout == .zero {
            log.info("Idle timeout is not configured by any endpoint, disabling timer")
            if let idleTimerID {
                timer.remove(idleTimerID)
            }
            return
        }
        guard minIdleTimeout != idleTimeout else { return }
        log.debug("Negotiated idle timeout: \(minIdleTimeout) (was \(self.idleTimeout))")
        idleTimeout = minIdleTimeout
        // The timer was set for the old value. Move it to when the connection will have been idle
        // for the new one, which may be sooner.
        if let idleTimerID {
            let now = self.now
            let idleSoFar =
                now >= lastPacketReceivedTimestamp ? lastPacketReceivedTimestamp.duration(to: now) : .zero
            let remaining = idleSoFar < idleTimeout ? idleTimeout - idleSoFar : .zero
            timer.reschedule(
                identifier: idleTimerID,
                fromNow: max(remaining, Timer.timerThreshold),
                timerNow: now,
                in: &eventContext
            )
        }
    }

    func idleTimeoutFired(firedAt now: NetworkClock.Instant, in eventContext: inout NetworkContext.EventContext) {
        // Assumption: Timer will not be active unless:
        //   - server: initial packet received
        //   - client: initial packet sent

        // Check when the last activity was recorded
        guard now >= lastPacketReceivedTimestamp else {
            log.fault("Now should not be less than lastPacketReceivedTimestamp")
            return
        }
        let delta = lastPacketReceivedTimestamp.duration(to: now)
        if delta < idleTimeout {
            // Calculate how much longer until the new idle timeout
            let sleepDuration = idleTimeout - delta

            // Only reset the timer if it is at least the threshold from now (1ms)
            if sleepDuration >= Timer.timerThreshold {
                log.debug("Idle timer rescheduled for \(sleepDuration)")
                if let idleTimerID {
                    timer.reschedule(
                        identifier: idleTimerID,
                        fromNow: sleepDuration,
                        timerNow: now,
                        in: &eventContext
                    )
                }
                return
            }
        }
        errorToReport = NetworkError.posix(ETIMEDOUT)
        log.info(
            "Idle timeout fired, closing connection due to inactivity \(delta) >= \(idleTimeout)"
        )

        // No packets need to be sent when the idle timeout fires.
        close(sendCloseFrame: false, in: &eventContext)
    }

    func canConnectDuringEarlyData(flow flowID: MultiplexedFlowIdentifier) -> Bool {
        guard !isServer, earlyDataSignalled, !hasSecondaryFlow(flowID) else { return false }
        return withFlow(flowID) { (stream: inout Flow) in stream.streamID != nil } ?? false
    }

    public func connect(flow flowID: MultiplexedFlowIdentifier, in eventContext: inout NetworkContext.EventContext) {
        log.debug(
            "Received connection start on flow \(flowID.debugDescription) (isServer: \(self.isServer))"
        )
        // For streams (not datagram flows), ensure the stream isn't pending
        if !hasSecondaryFlow(flowID) {
            // If this is a QUICStream then make sure its not in a pending state
            guard let pendingStart = withFlow(flowID, { (stream: inout Flow) in stream.pendingStart }),
                !pendingStart
            else {
                log.error(
                    "Flow \(flowID.debugDescription) cannot go connected because it is pending (isServer: \(self.isServer))"
                )
                return
            }
        }
        deliverConnectedEvent(flow: flowID, in: &eventContext)
    }

    public func teardown(in eventContext: inout NetworkContext.EventContext) {
        close(in: &eventContext)
    }

    /// Tears down a connection built outside a protocol stack, for tests only.
    public func destroyFromExternalTest() {
        fromExternal { eventContext in
            teardown(in: &eventContext)
            destroyAllPaths(in: &eventContext)
            unregisterEventManager(in: &eventContext)
        }
    }

    public func disconnect(error: NetworkError?, in eventContext: inout NetworkContext.EventContext) {
        if let error {
            if closeError == nil, let transportError = error.quicTransportError {
                closeError = QUICTransportError(transportError, error.description)
            } else if applicationCloseError == nil,
                let applicationError = error.quicApplicationError
            {
                self.applicationCloseError = QUICApplicationError(
                    applicationError,
                    error.description
                )
            }
        }
        close(in: &eventContext)
    }

    public func teardown(flow: MultiplexedFlowIdentifier, in eventContext: inout NetworkContext.EventContext) {
        disconnect(flow: flow, direction: .both, in: &eventContext)
    }

    public func disconnect(
        flow: MultiplexedFlowIdentifier,
        error: NetworkError?,
        in eventContext: inout NetworkContext.EventContext
    ) {
        disconnect(flow: flow, direction: .both, error: error, in: &eventContext)
    }

    enum FlowStopDirection {
        case inbound
        case outbound
        case both
    }

    func disconnect(
        flow flowID: MultiplexedFlowIdentifier,
        direction: FlowStopDirection,
        error: NetworkError? = nil,
        in eventContext: inout NetworkContext.EventContext
    ) {
        log.debug(
            "Stopping flow \(flowID.debugDescription) (direction: \(direction))"
        )

        let stopped: Void? = performOnStream(flowID, in: &eventContext) {
            (stream: inout Flow, ctx: inout NetworkContext.EventContext) in
            disconnect(stream: &stream, direction: direction, error: error, in: &ctx)
        }
        if stopped == nil {
            if hasSecondaryFlow(flowID) {
                deliverDisconnectedEvent(flow: flowID, error: nil, in: &eventContext)
            } else {
                log.error("No stream for \(flowID), cannot close")
            }

            if state == .connected {
                //  Possibly send CONNECTION_CLOSE, STOP_SENDING and/or RESET_STREAM, STREAM FIN
                sendFrames(in: &eventContext)
            }
        }
    }

    // Stops one or both directions of a stream that is already borrowed from the flow table.
    func disconnect(
        stream: inout Flow,
        direction: FlowStopDirection,
        error: NetworkError? = nil,
        in eventContext: inout NetworkContext.EventContext
    ) {
        if let error, let applicationError = error.quicApplicationError {
            switch direction {
            case .inbound:
                stream.inboundApplicationError = UInt64(applicationError)
            case .outbound:
                stream.outboundApplicationError = UInt64(applicationError)
            case .both:
                stream.inboundApplicationError = UInt64(applicationError)
                stream.outboundApplicationError = UInt64(applicationError)
            }
        }
        switch direction {
        case .both:
            handleStopRead(for: &stream)
            stream.writeClosed = handleStopWrite(for: &stream)
            stream.readClosed = true
        case .inbound:
            handleStopRead(for: &stream)
            stream.readClosed = true
        case .outbound:
            stream.writeClosed = handleStopWrite(for: &stream)
        }
        if stream.readClosed, stream.writeClosed {
            stream.close(errorCode: nil, in: &eventContext)
            stream.log.debug("Closed stream")
        } else {
            stream.log.debug(
                "stream.readClosed \(stream.readClosed), stream.writeClosed \(stream.writeClosed)"
            )

        }
        if state == .connected {
            //  Possibly send CONNECTION_CLOSE, STOP_SENDING and/or RESET_STREAM, STREAM FIN
            sendFrames(in: &eventContext)
        }
    }

    public func serviceReceivedDatagrams(
        path pathID: MultiplexingPathIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        let inboundInterval = QUICSignpost.inboundStarting(id: signpostID)

        // Pin the clock so the whole batch is timed against one value rather than reading the
        // clock again per datagram
        withPinnedClock {
            // Start anew with pendingItems for applicationPendingItems
            // Detect if any received packet contains a QUIC Frame that unblocks
            // all streams, such as a new MAX_DATA. Includes setting
            // triggerAllStreamsUnblocked = false
            applicationPendingItems.triggerAllStreamsUnblocked = false

            // Tell recovery that a batch of packets is starting to be processed; suppress timer updates.
            // Ending recovery is deferred until servicing is done.
            recovery.startBatch()
            defer {
                recovery.endBatch(connection: self, in: &eventContext)
            }

            if !pendingReassemblyDequeue.isEmpty {
                log.fault("Pending Reassembly Dequeue is not empty")
            }

            // The PTO timer is not armed while the server cannot send, and receiving bytes raises the
            // budget; the timer must be set again once they are counted.
            let wasLimitedByAntiAmplification = isAtAntiAmplificationLimit(
                initialPacketsOnly: recovery.hasOnlyInitialAckElicitingPacketsInFlight
            )
            receivingPathID = pathID
            // Handling the datagrams reaches the application, the handshake and the other paths, any
            // of which can look at this path, so the path is not borrowed for the whole of it. Take
            // the datagrams out of the path, and borrow the path for the moments it is needed.
            var datagrams = FrameArray()
            let tookDatagrams: Void? = withPath(pathID) { (path: inout QUICPath) in
                swap(&datagrams, &path.lowerReceiveQueue)
            }
            if tookDatagrams != nil {
                let isServerConnection: Bool = isServer
                let inConnectedState = state == .connected
                var receivedBytes: Int = 0
                var receivedPackets: Int = 0
                datagrams.iterateMutableFrames { frame in
                    if state.isTerminal {
                        log.debug(
                            "Ignoring incoming packets for connection in terminal state"
                        )
                        frame.finalize(success: false)
                        return .removeFrameAndContinue
                    }
                    receivedPackets &+= 1
                    receivedBytes &+= frame.unclaimedLength
                    let frameLength = frame.unclaimedLength
                    // Count the bytes on the path before handling the packet: replies sent while
                    // handling it are limited by what has been received on an unvalidated path.
                    // Only a server limits what it sends by what it has received on a path, so a client counts
                    // the bytes with the rest of the batch below, and does not borrow the path for each packet.
                    let unvalidatedPath: Bool
                    if isServerConnection {
                        unvalidatedPath =
                            withPath(pathID) { (path: inout QUICPath) -> Bool in
                                path.pathStatistics.increment(.rxBytes, by: frameLength)
                                // The migration strategy decides whether to validate a new path once the
                                // packet has been processed. Whatever it decides, any PATH_RESPONSE the
                                // packet calls for is sent then.
                                return !path.isValidated && path.pathIdentifier != currentPathID
                            } ?? false
                    } else {
                        unvalidatedPath = false
                    }
                    handleInbound(
                        frame: &frame,
                        from: pathID,
                        unvalidatedPath: unvalidatedPath,
                        inConnectedState: inConnectedState,
                        isServerConnection: isServerConnection,
                        packetParser: &packetParser,
                        in: &eventContext
                    )
                    return .removeFrameAndContinue
                }
                // Give the path its queue back, which now holds nothing but the room it grew, unless
                // more datagrams arrived while these were handled.
                _ = withPath(pathID) { (path: inout QUICPath) in
                    if path.lowerReceiveQueue.isEmpty {
                        swap(&datagrams, &path.lowerReceiveQueue)
                    }
                    if !isServerConnection {
                        path.pathStatistics.increment(.rxBytes, by: receivedBytes)
                    }
                    recordRxPackets(
                        totalRxBytes: receivedBytes,
                        totalPackets: receivedPackets,
                        pathStatistics: &path.pathStatistics,
                        connectionStatistics: &stats
                    )
                }
            }
            if wasLimitedByAntiAmplification {
                recovery.requestTimerReset()
            }
            finishReceiving(in: &eventContext)

            // Note: inboundStopping() triggers any sendFrames*() as necessary due
            // to this external event
            QUICSignpost.inboundStopping(inboundInterval)
            inboundStopping(path: pathID, in: &eventContext)
            checkConnectionIdle(unackedPacketCount: self.ack.unackedPacketCount, in: &eventContext)
        }
    }

    // After receiving packets from an address that is not yet validated,
    // an endpoint MUST limit the amount of data it sends to the unvalidated
    // address to three times the amount of data received from that address.
    // This limit on the size of responses is known as the anti-amplification limit.
    private func remainingAmplificationBudget(on path: borrowing QUICPath, isServer: Bool) -> Int? {
        guard isServer, !path.isValidated else { return nil }
        let sendLimit = path.pathStatistics[.rxBytes] * Constants.antiAmplificationFactor
        let alreadySent = path.pathStatistics[.txBytes]
        return max(sendLimit - alreadySent, 0)
    }

    // Until a server has received a Handshake packet it has not validated the client's address, and the
    // connection as a whole may send at most three times the bytes it has received. This is the number of
    // bytes it may still send, or nil when no such limit applies.
    var antiAmplificationBudget: Int? {
        // Reading `stats` through `self` costs a dynamic exclusivity check on every call, so only
        // pay it when the limit applies: not for a client or for a server that has validated it.
        if isServer, !receivedHandshakePacket {
            return Self.antiAmplificationBudget(receivedBytes: stats[.rxBytes], sentBytes: stats[.txBytes])
        }
        return nil
    }

    // The bytes a server may still send before it has validated the client's address. It takes the two
    // counts rather than the whole `Statistics`, which would be copied onto the stack at call sites where
    // this is not inlined.
    private static func antiAmplificationBudget(receivedBytes: Int, sentBytes: Int) -> Int {
        max(receivedBytes * Constants.antiAmplificationFactor - sentBytes, 0)
    }

    // Whether a server is unable to send a probe because of the anti-amplification limit. A probe in the
    // Initial space is padded to a full datagram, which the sender refuses unless the budget covers the
    // path's MSS. A probe in any other space is not padded, so it can be sent with any budget left.
    // `initialPacketsOnly` says that every ack-eliciting packet in flight is in the Initial space. It is
    // an autoclosure because working it out walks every recovery state, and only a server that has not
    // validated the client needs it.
    func isAtAntiAmplificationLimit(initialPacketsOnly: @autoclosure () -> Bool) -> Bool {
        guard let budget = antiAmplificationBudget else { return false }
        if initialPacketsOnly() {
            let pathMSS = currentPathState.mss
            return budget < (pathMSS > 0 ? pathMSS : initialMSS)
        }
        return budget == 0
    }

    // A server that follows the peer onto a new path sends everything there, not only path
    // frames, under the same limit until the path is validated (RFC 9000 9.3). Only a path that is
    // being probed is limited: until the handshake is confirmed, the path it runs on is neither
    // probed nor validated, and the handshake enforces its own limit there. `alreadySent` counts
    // what this send has built so far, which the path's statistics do not include yet.
    func currentPathAmplificationBudget(on path: borrowing QUICPath, alreadySent: Int) -> Int? {
        guard isServer, path.isProbing, path.pathIdentifier == currentPathID,
            let remaining = remainingAmplificationBudget(on: path, isServer: true)
        else {
            return nil
        }
        return max(remaining - alreadySent, 0)
    }

    func recordRxPackets(
        totalRxBytes: Int,
        totalPackets: Int,
        pathStatistics: inout Statistics,
        connectionStatistics: inout Statistics
    ) {
        connectionStatistics.increment(.rxBytes, by: totalRxBytes)
        connectionStatistics.increment(.rxPackets, by: totalPackets)
        pathStatistics.increment(.rxPackets, by: totalPackets)
    }

    func handleInbound(
        frame: inout Frame,
        from pathID: MultiplexingPathIdentifier,
        unvalidatedPath: Bool,
        inConnectedState: Bool,
        isServerConnection: Bool,
        packetParser: inout PacketParser,
        in eventContext: inout NetworkContext.EventContext
    ) {
        deferClosing = true
        defer {
            deferClosing = false
            frame.finalize(success: true)
        }

        let dataLength = frame.unclaimedLength
        QUICSignpost.inbound(id: signpostID, length: dataLength)

        guard dataLength <= UInt16.max else {
            log.info("Refusing to parse packet with size \(dataLength)")
            return
        }

        // RFC 9000, Section 14.1: an Initial packet must arrive in a datagram of at least 1200 bytes.
        // The limit is on the datagram, since a client may reach it by coalescing packets, so it is
        // measured here. The first packet is checked before the server replies or derives keys, and
        // each later Initial in the datagram once it has been decrypted.
        let undersizedForInitial = isServerConnection && dataLength < Constants.minimumInitialDatagramSize

        #if DatapathLogging
        // Avoid accessing log as a instance property to avoid per-packet being / end access
        log.datapath("Handling inbound packet (length: \(dataLength))")
        #endif

        // If we haven't derived the INITIAL keys, try to do that now.
        if isServerConnection, !inConnectedState, state.isAwaitingClientInitial {
            if state == .retrySent {
                // If the retry has been sent, preflight if this is an initial packet with a token.
                // If so, allow it to proceed through the normal handshake / parsing process
                guard packetParser.retryTokenPresent(&frame, token: initialToken) else {
                    log.error("Initial packet received in retrySent state without a valid token")
                    return
                }
            }
            guard let parsedHeader = packetParser.parsePrelude(frame: &frame) else {
                log.datapath("Unable to parse a packet from the frame")
                return
            }
            switch parsedHeader {
            case .versionNegotiation:
                log.error("Dropping VN from a client")
                return
            case .retry:
                log.error("Dropping RETRY from a client")
                return
            case .protected(let packet):
                // Drop it before anything is set up for it: no Version Negotiation, RETRY or keys.
                if undersizedForInitial, packet.keyState == .initial {
                    log.error("Dropping Initial packet in a \(dataLength) byte datagram")
                    return
                }
                if !preDecryption(frame: &frame, pathID: pathID, packet: packet, in: &eventContext) {
                    return
                }
                if state == .retrySent {
                    // The token was validated and is no longer needed.
                    self.initialToken = nil
                }
                state = .initialReceived
                keyState = .handshake
                handshakeStartTime = self.now
                #if SignpostOutput
                signpostConnectInterval = QUICSignpost.connectBegin(id: signpostID)
                #endif

                guard serverStartIdleTimer(in: &eventContext) else {
                    let error = "Unable to start server idle timer"
                    log.error(error)
                    close(with: .internalError, error, in: &eventContext)
                    return
                }

                guard frame.unclaim(fromStart: Int(packet.headerLength), fromEnd: 0) else {
                    return
                }
            }
        }

        var coalesced = false
        while frame.unclaimedLength > 0 {
            // Check for the rest of the datagram to be trailing padding
            if frame.firstUnclaimedByteIsZero, packetParser.isTrailingPadding(frame) {
                log.debug("Discarding \(frame.unclaimedLength) bytes of trailing zero padding")
                frame.finalize(success: true)
                return
            }
            let continueProcessing = handleInboundPacket(
                frame: &frame,
                pathID: pathID,
                ecnFlags: frame.ecnFlag,
                unvalidatedPath: unvalidatedPath,
                coalesced: coalesced,
                isServerConnection: isServerConnection,
                undersizedForInitial: undersizedForInitial,
                packetParser: &packetParser,
                in: &eventContext
            )

            // Check the errors first and close the connection in that case.
            if closeError != nil || state.isTerminal {
                // Besides a locally-detected error (closeError), the peer may
                // have gracefully closed the connection (CONNECTION_CLOSE
                // with NO_ERROR, or an APPLICATION_CLOSE frame, neither of
                // which set closeError) while processing this packet's
                // frames. Either way, `close()` has already torn down crypto
                // and other per-connection state (see closeTLSFlow()), so we
                // must not hand any further coalesced packets in this
                // datagram to that torn-down state.
                frame.finalize(success: false)
                close(in: &eventContext)
                return
            }

            if !continueProcessing {
                frame.finalize(success: true)
                return
            }

            // Update the receive timestamp used later in keep-alive timer
            // expiry and idle time. Do it only for valid packets
            lastPacketReceivedTimestamp = self.now
            // If we parsed at least one packet and there are still
            // more, consider all packets of this batch coalesced.
            if frame.unclaimedLength > 0 && !coalesced {
                coalesced = true
            }
        }
    }

    @inline(always)
    func withAckState<Result: ~Copyable>(_ body: (inout Ack) -> Result) -> Result {
        body(&ack)
    }

    @inline(always)
    func withPacketParsingState<Result: ~Copyable>(
        _ body: (inout Ack, inout Statistics, inout Protector) -> Result
    ) -> Result {
        body(&ack, &stats, &protector)
    }

    private func handleInboundPacket(
        frame: inout Frame,
        pathID: MultiplexingPathIdentifier,
        ecnFlags: IPProtocol.ECN,
        unvalidatedPath: Bool,
        coalesced: Bool,
        isServerConnection: Bool,
        undersizedForInitial: Bool,
        packetParser: inout PacketParser,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        var ceMarked = false
        var continueProcessing = false
        // Set when a short header packet was found to match the path, and counted for the bandwidth-delay product
        var shortHeaderMatchesPath = false

        let parsedPacket = withPacketParsingState { (ack, stats, protector) -> PacketParser.ParsedPacket? in
            let parsedPacket = packetParser.parse(
                frame: &frame,
                connection: self,
                ack: &ack,
                protector: &protector,
                stats: &stats,
                in: &eventContext
            )
            guard let parsedPacket else {
                return nil
            }
            switch parsedPacket {
            case .versionNegotiation:
                continueProcessing = false
            case .retry:
                continueProcessing = false
            case .failedDecryption:
                continueProcessing = false
            case .protected(let packet):
                // Process ECN for all packets, this should be done
                // before packet is appended for ACK below.
                //
                // A short header packet, which is nearly every packet, also has its destination CID checked
                // against the path's and its size counted for the bandwidth-delay product in the same borrow,
                // since each borrow of the path costs a checked access.
                let isLongHeader = packet.longHeader
                let destinationConnectionID = packet.destinationConnectionID
                let packetLength = packet.totalLength
                let receivedTime = self.now
                let numberSpace = packet.numberSpace
                // The spin bit is judged against the largest packet number received before this one, which the
                // packet being added to the ACK state does not change until it is processed. A packet that matches
                // the path sets it in this borrow too (`handleInboundShortHeader` does so for one that does not).
                var spinValueToSet: Bool?
                if !isLongHeader, spinBitEnabled,
                    let largestReceivedPacketNumber = ack.getLargestReceivedPacketNumber(
                        packetNumberSpace: .applicationData
                    ),
                    packet.number > largestReceivedPacketNumber
                {
                    // The server reflects the spin value received, while the client "spins" it after one RTT
                    spinValueToSet = isServer ? packet.spinValue : !packet.spinValue
                }
                let handled =
                    withPath(pathID) { (path: inout QUICPath) -> (ceMarked: Bool, scidMatches: Bool) in
                        let ceMarked = ECN.processIPCodpoint(
                            ecn: self.ecn,
                            ecnState: &path.ecnState,
                            stats: &stats,
                            packetNumberSpace: numberSpace,
                            flag: ecnFlags
                        )
                        guard !isLongHeader, destinationConnectionID == path.scid else {
                            return (ceMarked, false)
                        }
                        path.updateBDP(length: packetLength, now: receivedTime)
                        if let spinValueToSet {
                            path.spinValue = spinValueToSet
                        }
                        return (ceMarked, true)
                    }
                ceMarked = handled?.ceMarked ?? false
                shortHeaderMatchesPath = handled?.scidMatches ?? false
                if packet.longHeader {
                    continueProcessing = handleInboundLongHeader(
                        packet,
                        isServerConnection: isServerConnection,
                        undersizedForInitial: undersizedForInitial,
                        ack: &ack,
                        protector: &protector,
                        in: &eventContext
                    )
                } else {
                    continueProcessing = handleInboundShortHeader(
                        packet,
                        pathID: pathID,
                        matchesPath: shortHeaderMatchesPath,
                        ack: &ack,
                        in: &eventContext
                    )
                }
            }
            return parsedPacket
        }
        guard let parsedPacket else {
            if state == .connected {
                log.error("Unable to parse packet")
            } else {
                log.info("Unable to parse packet (decryption keys may not be ready)")
            }
            return false
        }
        defer {
            // Make sure to always clean up any unprocessed frames when exiting
            packetParser.cleanupReceivedFrames()
        }
        log(parsedPacket: parsedPacket, coalesced: coalesced)

        var packet: Packet
        switch consume parsedPacket {
        case .versionNegotiation(let vn):
            handleInboundVersionNegotiation(vn, in: &eventContext)
            return true
        case .retry(let retry):
            handleInboundRetry(retry, in: &eventContext)
            return true
        case .failedDecryption(let statelessResetToken):
            failedDecryption(statelessResetToken, in: &eventContext)
            return false
        case .protected(let protectedPacket):
            packet = protectedPacket
            // Now that we had a chance to log the frames, release the memory.
            packet.shorthandFrames?.removeAll()
        }
        if !continueProcessing {
            return true
        }
        let packetLength = packet.totalLength
        let packetReceivedTime = self.now
        if !shortHeaderMatchesPath {
            _ = withPath(pathID) { (path: inout QUICPath) in
                path.updateBDP(length: packetLength, now: packetReceivedTime)
            }
        }
        var isAckEliciting = false
        var isNonProbing = false

        migrationWork.isHandlingPacket = true
        // The packet is normally ended by `finishHandlingPacket`, which clears this. Only an early return
        // leaves something to clean up, so the normal path does not look at the state again.
        var packetFinished = false
        defer {
            if !packetFinished {
                migrationWork.abandonPacket()
            }
        }
        while !packetParser.framesReceived.isEmpty {
            let quicFrame = packetParser.framesReceived.removeFirst()
            let packetKeystate = packet.keyState
            if packetKeystate == .initial || packetKeystate == .handshake, !quicFrame.isAllowedInHandshake {
                log.error("Invalid frame type during the handshake: \(quicFrame.frameType)")
                closeFrameType = quicFrame.frameType
                close(with: .protocolViolation, "invalid frame type during the handshake", in: &eventContext)
                QUICFrame.discard(quicFrame)
                return false
            } else if packetKeystate == .earlyData, !quicFrame.isAllowedIn0RTT {
                log.error("Invalid frame type in 0-RTT: \(quicFrame.frameType)")
                closeFrameType = quicFrame.frameType
                close(with: .protocolViolation, "invalid frame type in 0-RTT", in: &eventContext)
                QUICFrame.discard(quicFrame)
                return false
            }
            if quicFrame.isAckEliciting {
                isAckEliciting = true
                // Mark it as transmittable here so we have a chance
                // to bundle it with any outgoing frame that might
                // be generated during processFrame().
                ack.shouldTransmit(packetNumberSpace: packet.numberSpace)
            }
            if !quicFrame.isProbing {
                isNonProbing = true
            }
            if !processFrame(quicFrame, packetNumberSpace: packet.numberSpace, pathID: pathID, in: &eventContext) {
                if state.isTerminal { return false }
                break
            }
            if state.isTerminal {
                // Some frame handlers (e.g. CONNECTION_CLOSE, APPLICATION_CLOSE)
                // call close() - which tears down crypto and other per-connection
                // state - but still report success (return true) for the frame
                // itself. Stop processing any further frames from this packet
                // once that happens, rather than continuing to hand already
                // torn-down state to later frames (e.g. a coalesced CRYPTO
                // frame after a CONNECTION_CLOSE). Return rather than break:
                // close() may have cleared currentPath, so the path validation
                // and migration below would start probing on a closed connection.
                return false
            }
        }

        withAckState { ack in
            if isAckEliciting {
                ack.unackedPacketCount += 1
                let reordering = processReordering(packet: packet, ack: &ack)
                let ackAggressively = ceMarked || reordering
                if ackAggressively {
                    // Force ACKs for the next several packets.
                    ack.ackAgressively()
                } else if packet.numberSpace == .initial || packet.numberSpace == .handshake {
                    // Force an ACK for this packet.
                    ack.ackImmediately()
                }
            }

            // Update largest Packet Number

            ack
                .updateLargestPacketNumber(
                    packetNumber: packet.number,
                    packetNumberSpace: packet.numberSpace
                )
            if isAckEliciting {
                ack
                    .updateLargestAckElicitingPacketNumber(
                        packetNumber: packet.number,
                        packetNumberSpace: packet.numberSpace
                    )
            }
        }

        // Packet numbers are only comparable within a space, and the peer can only migrate once
        // the handshake is confirmed, so only 1-RTT packets can move the server.
        if isServerConnection {
            peerSentPacket(
                number: packet.number,
                isNonProbing: isNonProbing && packet.numberSpace == .applicationData,
                on: pathID,
                in: &eventContext
            )
        }
        // The migration strategy runs last.
        packetFinished = true
        finishHandlingPacket(in: &eventContext)

        if unvalidatedPath {
            sendFrames(on: pathID, in: &eventContext)
        }

        return true
    }

    private func handleInboundVersionNegotiation(
        _ packet: borrowing QUICVersionNegotiationPacket,
        in eventContext: inout NetworkContext.EventContext
    ) {
        if isServer {
            // Version negotiation packets can only be sent by the server.
            log.error("Received a VN packet from a client")
            return
        }
        // A client MUST ignore a Version Negotiation packet if it has already
        // received and acted on a Version Negotiation packet.
        if versionReceived {
            log.error("Received a second VN")
            return
        }

        let packetDCID = packet.destinationConnectionID
        let packetSCID = packet.sourceConnectionID
        guard
            let (currentSCID, currentDCID) = withCurrentPath({ (path: inout QUICPath) in (path.scid, path.dcid) })
                .flatMap({
                    scid,
                    dcid -> (QUICConnectionID, QUICConnectionID)? in
                    guard let scid, let dcid else { return nil }
                    return (scid, dcid)
                })
        else {
            log.error("Could not process VN packet, CIDs not available")
            return
        }
        if packetDCID != currentSCID {
            log.error("VN with invalid DCID: \(packetDCID) != \(currentSCID)")
            return
        }
        if packetSCID != currentDCID {
            log.error("VN with invalid SCID: \(packetSCID) != \(currentDCID)")
            return
        }
        let packetVersions = packet.supportedVersions
        var matchedVersion: QUICVersion?
        for packetVersion in packetVersions {
            // A client MUST ignore a Version Negotiation packet
            // that lists the client’s chosen version
            if packetVersion == Constants.defaultVersion {
                matchedVersion = packetVersion
                break
            }
        }

        // At this point, it is safe to say that client has received
        // a valid VN and will act on it
        state = .versionReceived
        versionReceived = true
        guard let version = matchedVersion else {
            close(with: .internalError, "unsupported version", in: &eventContext)
            return
        }
        negotiatedVersion = version
        recovery.resetPNSpace(packetNumberSpace: .initial, connection: self)
        recovery.resetPNSpace(packetNumberSpace: .handshake, connection: self)
        // Resetting congestion control will reset the pacer too
        _ = withCurrentPath { (path: inout QUICPath) in path.resetCongestionControl() }
        log.info("Retransmitting INITIAL with version \(version.rawValue)")
        guard let tlsOptions else {
            log.error("Failed to start TLS: missing TLS options")
            return
        }
        // Resetting crypto here will guarantee the initial is sent again
        crypto.stop(in: &eventContext)
        crypto = QUICCrypto(context: context, in: &eventContext)
        guard crypto.start(with: self, tlsOptions: tlsOptions, in: &eventContext) else {
            log.error("Failed to start TLS")
            return
        }
        state = .initialSent
    }

    private func handleInboundRetry(
        _ retryPacket: borrowing QUICRetryPacket,
        in eventContext: inout NetworkContext.EventContext
    ) {
        guard !isServer else {
            // Retry packets can only be sent by the server.
            log.error("Received a RETRY packet from a client")
            return
        }
        guard retryPacket.token.count > 0,
            retryPacket.token.count <= Constants.retryTokenMaxLength
        else {
            log.error("Discarding RETRY with a bad length token")
            return
        }
        let token = retryPacket.token
        guard state == .initialSent else {
            log.error("Received RETRY in state \(state)")
            return
        }
        // After the client has received and processed an
        // Initial or Retry packet from the server, it MUST discard any
        // subsequent Retry packets that it receives.
        guard !retryReceived else {
            log.error("Received second RETRY")
            return
        }
        guard
            let (pathDCID, pathSCID) = withCurrentPath({ (path: inout QUICPath) in (path.dcid, path.scid) }).flatMap({
                dcid,
                scid -> (QUICConnectionID, QUICConnectionID)? in
                guard let dcid, let scid else { return nil }
                return (dcid, scid)
            })
        else {
            log.error("Received RETRY with path in a bad state")
            return
        }
        let version = retryPacket.version
        guard version == .v1 else {
            log.error("Received RETRY for non v1 version")
            return
        }
        guard retryPacket.open(originalDCID: pathDCID) else {
            log.error("Unable to authenticate retry")
            return
        }
        guard retryPacket.destinationConnectionID == pathSCID else {
            log.error("RETRY with invalid DCID: \(retryPacket.destinationConnectionID) != \(pathSCID)")
            return
        }
        state = .retryReceived
        retryReceived = true
        retrySCID = retryPacket.sourceConnectionID
        _ = withCurrentPath { (path: inout QUICPath) in
            path.assignDCID(retryPacket.sourceConnectionID, in: &eventContext)
        }
        // NOTE: similar to packet builder setting the token to be used with initial / LH packets
        initialToken = token
        recovery.resetPNSpace(packetNumberSpace: .initial, connection: self)
        recovery.resetPNSpace(packetNumberSpace: .handshake, connection: self)
        // Resetting congestion control will reset the pacer too
        _ = withCurrentPath { (path: inout QUICPath) in path.resetCongestionControl() }

        // The protector needs to derive new initial keys using the RETRY's SCID as the new DCID
        protector.deriveInitialSecrets(destinationCID: retryPacket.sourceConnectionID)

        log.info("Retransmitting INITIAL with token len: \(retryPacket.token.count)")
        guard let tlsOptions else {
            log.error("Failed to start TLS: missing TLS options")
            return
        }
        // Resetting crypto here will guarantee the initial is sent again
        crypto.stop(in: &eventContext)
        crypto = QUICCrypto(context: context, in: &eventContext)
        guard crypto.start(with: self, tlsOptions: tlsOptions, in: &eventContext) else {
            log.error("Failed to start TLS")
            return
        }
        state = .initialSent
    }

    private func handleInboundLongHeader(
        _ packet: borrowing Packet,
        isServerConnection: Bool,
        undersizedForInitial: Bool,
        ack: inout Ack,
        protector: inout Protector,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        // RFC 9000, Section 14.1: a server MUST discard an Initial packet carried in a datagram smaller
        // than 1200 bytes. It does not close the connection, which it MAY do: Initial keys are derived from
        // a connection ID sent in the clear, so anyone on the path could then end a handshake in progress.
        // This runs before the state machine, so the packet sets nothing up and its frames are not processed.
        if isServerConnection, undersizedForInitial, packet.keyState == .initial {
            log.error(
                "Dropping Initial packet in a datagram smaller than \(Constants.minimumInitialDatagramSize) bytes"
            )
            return false
        }

        switch state {
        case .initialReceived:
            if !isServerConnection {
                let error = "invalid state for client: initialReceived"
                log.fault(error)
                close(with: .internalError, error, in: &eventContext)
                return false
            }

            // initial packet MUST contain both a source and destination connection id
            guard let peerSourceConnectionID = packet.sourceConnectionID,
                let peerDestinationConnectionID = packet.destinationConnectionID
            else {
                log.error("State: \(state), initial received packet does not have both CIDs set")
                return false
            }

            // Only the first Initial reaches this case, because it moves the state to
            // .initialProcessed. Later Initials are checked by `matchesFirstInitial`.
            // Save the client's original DCID.
            originalDCID = peerDestinationConnectionID
            clientInitialSCID = peerSourceConnectionID
            // Accepting the first Initial commits the server to the client's version
            // (RFC 9000, Section 5.2.2).
            negotiatedVersion = packet.version

            // Don't overwrite the initial set during RETRY.
            if initialDCID == nil {
                initialDCID = peerDestinationConnectionID
            }

            // Without a Retry, the client keeps sending to this DCID until it receives our Initial.
            // After a Retry, the client's DCID is our own SCID, which is already in `localCIDs`.
            if retrySCID == nil {
                acceptedOriginalDCID = peerDestinationConnectionID
            }

            _ = withCurrentPath { (path: inout QUICPath) in
                // Use the client's SCID as our DCID.
                path.assignDCID(peerSourceConnectionID, in: &eventContext)

                // The server SCID should already be set
                setCIDsOnLocalTransportParameters(path: path)
            }

            guard let tlsOptions,
                crypto.start(with: self, tlsOptions: tlsOptions, in: &eventContext)
            else {
                log.error("Server failed to start TLS")
                return false
            }

            state = .initialProcessed
            break

        case .idle, .versionSent:
            // Unreachable. A server in these states gets its first Initial through preDecryption,
            // which moves it to .initialReceived before this runs. A client leaves .idle before it
            // can receive anything.
            let error = "invalid state: \(state)"
            log.fault(error)
            close(with: .internalError, error, in: &eventContext)
            return false

        case .initialSent:
            guard packet.keyState == .initial else {
                close(with: .protocolViolation, "bogus server first packet", in: &eventContext)
                log.error(
                    "Bogus server first packet \(packet.keyState.description)"
                )
                return false
            }
            self.state = .handshake
            self.keyState = .handshake

            // Peer's DCID will be saved to the array once we are
            // connected.
            if let peerSourceConnectionID = packet.sourceConnectionID {
                _ = withCurrentPath { (path: inout QUICPath) in
                    path.assignDCID(peerSourceConnectionID, in: &eventContext)
                }
            }
        // NOTE: clients that receive an Initial packet
        // with a non-zero Token Length field MUST
        // either discard the packet or generate a
        // connection error of type PROTOCOL_VIOLATION.

        // Note: sendFrames(in: &eventContext) are still driven from crypto, as needed

        case .initialProcessed, .handshake, .connected, .retryReceived, .versionReceived,
            .retrySent:
            // More Initials arrive when the ClientHello spans several packets or the client retransmits.
            if isServerConnection, packet.keyState == .initial, !matchesFirstInitial(packet) {
                return false
            }
            // NOTE: compare token
            log.info("State \(state)")
            break

        case .closing, .draining:
            break

        case .invalid:
            let error = "invalid state: \(state)"
            log.fault(error)
            close(with: .internalError, error, in: &eventContext)
            return false
        }

        if !receivedHandshakePacket && packet.keyState == .handshake {
            receivedHandshakePacket = true
            if isServer && !initialKeysDiscarded {
                // A server MUST discard Initial keys when it
                // first successfully processes a Handshake
                // packet.
                // Endpoints MUST NOT send Initial packets after
                // this point.
                discardKeys(keyState: .initial, ack: &ack, protector: &protector)
                initialKeysDiscarded = true
            }
        }

        // Note: the sending of this ACK is still driven by crypto doing
        // sendFrames*() and sent together with any CRYPTO frames
        ack.append(
            packetNumberSpace: packet.numberSpace,
            packetNumber: packet.identifier.number,
            now: self.now
        )

        return true
    }

    // Checks that a later client Initial uses the same CIDs as the first one.
    // RFC 9000 §7.2: "if subsequent Initial packets include a different Source Connection ID,
    // they MUST be discarded." The DCID is the client's original DCID until the client receives
    // our Initial, and one of our CIDs after that.
    private func matchesFirstInitial(_ packet: borrowing Packet) -> Bool {
        guard let clientInitialSCID, let packetSCID = packet.sourceConnectionID,
            let packetDCID = packet.destinationConnectionID
        else {
            log.error("Discarding Initial: connection IDs not available")
            return false
        }
        guard packetSCID == clientInitialSCID else {
            log.error("Discarding Initial with SCID \(packetSCID), expected \(clientInitialSCID)")
            return false
        }
        guard packetDCID == originalDCID || localCIDs.find(connectionID: packetDCID) != nil else {
            log.error("Discarding Initial with unknown DCID \(packetDCID)")
            return false
        }
        return true
    }

    private func validateDCIDFromInboundPacket(
        _ packet: borrowing Packet,
        on pathID: MultiplexingPathIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        let packetDCID = packet.destinationConnectionID
        guard let packetDCID, let localCIDEntry = localCIDs.find(connectionID: packetDCID) else {
            log.error(
                "DCID mismatch: \(packetDCID?.description ?? "<nil>") != \((withCurrentPath { (path: inout QUICPath) in path.scid } ?? nil)?.description ?? "<nil>")"
            )
            return false
        }

        // An endpoint SHOULD ensure that its peer has a sufficient number of
        // available and unused connection IDs. The endpoint SHOULD do this by
        // supplying a new connection ID when a connection ID is retired by its
        // peer or when the endpoint receives a packet with a previously unused
        // connection ID.
        guard !localCIDEntry.used else {
            log.datapath("Not changing CIDs because CID \(packetDCID) has been used before")
            return true
        }
        let activeCount = localCIDs.count
        let cidLimit = localCIDs.activeConnectionIDLimit
        log.debug(
            "CID seq=\(localCIDEntry.sequenceNumber) newly used (\(activeCount) active, limit \(cidLimit))"
        )
        if activeCount < cidLimit {
            announceNewConnectionIDs(count: 1, in: &eventContext)
        } else {
            log.info("Not issuing new CID because peer is already at limit")
        }
        localCIDs.markUsed(localCIDEntry)

        // The DCID matches our issued CID.
        // We therefore need to update SCID to the DCID and, if
        // there was a previous association to a different SCID,
        // we also need to pick a new CID from the peer's list
        // of issued CIDs.
        log.notice("Using new SCID: \(packetDCID)")
        let hadPreviousSCID =
            withPath(pathID) { (path: inout QUICPath) -> Bool in
                let hadPreviousSCID = path.scid != nil
                path.setSCID(packetDCID)
                return hadPreviousSCID
            } ?? false
        guard hadPreviousSCID else {
            return true
        }

        if let pathDCID = withPath(
            pathID,
            { (path: inout QUICPath) -> QUICConnectionID? in
                assignNewDCID(to: &path, in: &eventContext) ? path.dcid : nil
            }
        ) ?? nil {
            log.notice("Using new DCID: \(pathDCID)")
        }

        announceNewConnectionIDs(count: 1, in: &eventContext)

        return true
    }

    // Tells the migration strategy about a packet from the peer when it matters: a non-probing
    // packet that moved the peer to another path, or any packet on a path that is not validated
    // yet. Packets on the current path, which are almost all of them, stop at the first check.
    func peerSentPacket(
        number: PacketNumber,
        isNonProbing: Bool,
        on pathID: MultiplexingPathIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        if isNonProbing {
            if migration.notePeerPacket(number: number, on: pathID) == .peerMovedToPath {
                runMigrationStrategy(events: [.pathChanged(pathID)], in: &eventContext)
                return
            }
        }
        guard pathID != currentPathID else { return }
        let isAwaitingProbe =
            withPath(pathID) { (path: inout QUICPath) -> Bool in
                path.state == .routeEstablished || path.state == .cidAssigned
            } ?? false
        if isAwaitingProbe {
            runMigrationStrategy(events: [.peerProbed(pathID)], in: &eventContext)
        }
    }

    @discardableResult
    func assignNewDCID(to path: inout QUICPath, in eventContext: inout NetworkContext.EventContext) -> Bool {
        // A peer that chose a zero-length CID is reached with it on every path
        if isServer, peerUsesZeroLengthCID, path.pathIdentifier != currentPathID {
            log.notice("Using zero length CIDs during migration")
            path.assignDCID(QUICConnectionID(0), in: &eventContext)
            return true
        }

        var eligibleCID: ManagedConnectionID?

        // Look for the preferred address CID if applicable
        if path.isPreferredAddress {
            for remoteCID in self.remoteCIDs {
                guard !remoteCID.used, remoteCID.preferredAddress else {
                    continue
                }
                eligibleCID = remoteCID
                break
            }
        }

        // Otherwise, look for a normal CID
        if eligibleCID == nil {
            for remoteCID in self.remoteCIDs {
                guard !remoteCID.used, !remoteCID.preferredAddress else {
                    continue
                }
                eligibleCID = remoteCID
                break
            }
        }

        guard let eligibleCID else {
            log.error("No available DCIDs to assign")
            return false
        }
        remoteCIDs.markUsed(eligibleCID)
        path.assignDCID(eligibleCID.connectionID, in: &eventContext)
        return true
    }

    private func handleInboundShortHeader(
        _ packet: borrowing Packet,
        pathID: MultiplexingPathIdentifier,
        matchesPath: Bool,
        ack: inout Ack,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        if packet.keyState != keyState {
            log.notice("Switching to keyState \(packet.keyState)")
            keyState = packet.keyState
        }
        ack.append(
            packetNumberSpace: packet.numberSpace,
            packetNumber: packet.number,
            now: self.now
        )

        guard matchesPath || validateDCIDFromInboundPacket(packet, on: pathID, in: &eventContext) else {
            return false
        }

        // A packet that matched the path has already had its spin value applied, in the borrow that checked it
        if !matchesPath,
            let largestReceivePacketNumber = ack.getLargestReceivedPacketNumber(
                packetNumberSpace: .applicationData
            )
        {
            if spinBitEnabled && packet.number > largestReceivePacketNumber {
                // The server reflects the spin value received, while the client "spins" it after one RTT.
                let spinValue = packet.spinValue
                let isServer = self.isServer
                _ = withPath(pathID) { (path: inout QUICPath) in
                    // The server reflects the spin bit, the client spins it
                    path.spinValue = isServer ? spinValue : !spinValue
                }
            }
        }
        return true
    }

    // All the handleInbound() has been done for now, we can deliver any input
    // data to application in bulk
    func inboundStopping(path: MultiplexingPathIdentifier, in eventContext: inout NetworkContext.EventContext) {

        // Send pending acks
        var sendAckImmediately = false
        if !state.isTerminal {
            sendAckImmediately = ack.processPending(
                receiveWindow: Int(self.flowControlState.maximumUnreadInboundBytesAllowed),
                isAckSet: isAckSet,
                setAckFrame: scheduleAckFrame,
                ecn: ecn,
                in: &eventContext
            )
        }

        // Try to send more data on all streams due to a received MAX_DATA or ACK
        if applicationPendingItems.triggerAllStreamsUnblocked {
            applyToAllFlows { stream in
                applicationPendingItems.prependStreamToService(&stream)
            }
            // The streams are queued to be serviced; under a batch the send waits for the batch's end.
            if !pendOutboundData {
                sendFrames(in: &eventContext)
            }
            // We've already processed all the unblocked streams
            let unblockedMembership = applicationPendingItems.unblockedSendStreams.membership
            for flowID in applicationPendingItems.unblockedSendStreams.removeAllIdentifiers() {
                _ = withFlow(flowID) { (stream: inout Flow) in
                    stream.listMembership.remove(unblockedMembership)
                }
            }
        } else {
            let unblockedMembership = applicationPendingItems.unblockedSendStreams.membership
            while let flowID = applicationPendingItems.unblockedSendStreams.removeFirstIdentifier() {
                // Try to send data on just a single stream due
                // to a new MAX_STREAM_DATA frame.
                let prepended: Void? = withFlow(flowID) { (stream: inout Flow) in
                    stream.listMembership.remove(unblockedMembership)
                    applicationPendingItems.prependStreamToService(&stream)
                }
                guard prepended != nil else { continue }
                if !pendOutboundData {
                    sendFrames(in: &eventContext)
                }

                performOnStream(flowID, in: &eventContext) {
                    (stream: inout Flow, ctx: inout NetworkContext.EventContext) in
                    stream.updateOutboundFlowControlCredit(connection: self)
                }
            }
        }

        // An acknowledgment or flow-control update may have opened room even when there was
        // nothing to send.
        deliverQueuedOutboundRoomAvailableEvents(in: &eventContext)

        // Service streams that are pending application reads
        let reassemblyMembership = pendingReassemblyDequeue.membership
        while let flowID = pendingReassemblyDequeue.removeFirstIdentifier() {
            performOnStream(flowID, in: &eventContext) {
                (stream: inout Flow, ctx: inout NetworkContext.EventContext) in
                stream.listMembership.remove(reassemblyMembership)
                guard let frameArray = stream.dequeueReassembledData(connection: self) else {
                    return
                }
                try? deliverInboundStreamData(
                    flow: &stream,
                    streamData: frameArray,
                    in: &ctx
                )
                // When the stream is already in `resetReceived` state,
                // it should be closed when we receive STOP_SENDING, so we
                // only need to handle the `dataRead` state here. Otherwise,
                // close once both directions are closed and all data is read.
                let receiveIsDataRead = stream.receiveState == .dataRead
                let shouldCloseStream =
                    receiveIsDataRead
                    && (stream.receivedStopSending
                        || (!stream.closed && stream.sendState.isTerminal))
                if shouldCloseStream {
                    stream.close(errorCode: stream.closeError, in: &ctx)
                }
            }
        }
        synchronizeStats()
        // While the application batches its sends, whatever is pending (an ACK for the datagrams just
        // received, say) goes out with the batch, when the application ends it: sending it now would
        // put a datagram of its own on the wire just ahead of the data the application is about to
        // write. If processPending() decided to ACK immediately, the ACK frame is already queued:
        // bypass the ACK-only early return in sendFrames() so it is not held back until the delayed
        // ACK timer fires.
        if !pendOutboundData {
            sendFrames(delayedACK: sendAckImmediately, in: &eventContext)
        }
    }

    // Handle an outbound write to stream, queue the data for sending in the
    // send buffer and kick off sending from it. There is just one call with all
    // the written data.
    public func serviceStreamDataToSend(
        flow flowID: MultiplexedFlowIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        let serviced: Void? = performOnStream(flowID, in: &eventContext) {
            (stream: inout Flow, ctx: inout NetworkContext.EventContext) in
            serviceStreamDataToSend(stream: &stream, in: &ctx)
        }
        if serviced == nil {
            log.error("Unable to access state for flow \(flowID)")
        }
    }

    // The stream is already borrowed from the flow table, so everything here works from the stream
    // itself. Sending frames looks at streams and so is held back until the borrow ends.
    public func serviceStreamDataToSend(
        stream: inout Flow,
        in eventContext: inout NetworkContext.EventContext
    ) {
        guard let streamID = stream.streamID else {
            log.debug("Outbound packet is for an unknown stream ID")
            return
        }

        let outboundInterval = QUICSignpost.outboundStarting(id: signpostID)

        // Pin the clock so the whole batch is timed against one value rather than reading the
        // clock again per packet
        withPinnedClock {
            defer {
                QUICSignpost.outboundStopping(outboundInterval)
            }

            while !stream.upperSendQueue.isEmpty {
                let frame = stream.upperSendQueue.removeFirst()

                // If the connection is complete, it is always a FIN
                let dataLength = frame.unclaimedLength
                let connectionComplete = frame.connectionComplete
                let metadataComplete = frame.metadataComplete
                var isFinal = connectionComplete

                // If the metadata is connection mode (so each metadata is a new stream)
                // and the metadata is complete, this is also a FIN

                if frame.firstMetadataMatches(protocolIdentifier: QUICConnectionProtocol.identifier) {
                    isFinal = isFinal || metadataComplete
                }
                #if DatapathLogging
                log.datapath(
                    "Handle outbound stream data for [\(streamID)] (size \(dataLength) metadataComplete: \(metadataComplete), connectionComplete: \(connectionComplete), isFinal: \(isFinal))"
                )
                #endif

                if dataLength > 0 {
                    processOutbound(frame: frame, stream: &stream, isLast: isFinal)
                } else {
                    discardEmptyOutbound(
                        frame: frame,
                        isFinal: isFinal,
                        stream: &stream,
                        in: &eventContext
                    )
                }
            }

            // appendStreamToService already declines streams whose data has all been sent
            applicationPendingItems.appendStreamToService(&stream, connection: self)
            // Note: trigger sending of any frames based on this external event
            checkConnectionIdle(unackedPacketCount: self.ack.unackedPacketCount, in: &eventContext)

            guard !pendOutboundData else {
                log.datapath("Outbound data pended, ignore send frames")
                return
            }
            sendFrames(in: &eventContext)
            migration.evaluatePathRecoveryTimer(connection: self, in: &eventContext)
        }

    }

    // Zero length outbound frames are rare, so this is kept out of line. Inlining it would pull the
    // disconnect path's dictionary accesses and retains into every call of serviceStreamDataToSend.
    @inline(never)
    private func discardEmptyOutbound(
        frame: consuming Frame,
        isFinal: Bool,
        stream: inout Flow,
        in eventContext: inout NetworkContext.EventContext
    ) {
        if isFinal, let streamID = stream.streamID, let _ = knownFlows[streamID] {
            log.datapath("Treating zero length fin as a stop message")
            disconnect(stream: &stream, direction: .outbound, in: &eventContext)
        } else {
            // For QUIC, empty frames with just metadata are not meaningful if they are not complete
            log.notice("Not processing outbound data of length 0")
        }
        frame.finalize(success: false)
    }

    #if !NETWORK_EMBEDDED
    public func anyMetadata(flow flowID: MultiplexedFlowIdentifier) -> AbstractProtocolMetadata? {
        let metadata: ProtocolMetadata<QUICProtocol>? = getMetadata(flow: flowID)
        return metadata
    }

    public func getMetadata<P: NetworkProtocol>(
        flow flowID: MultiplexedFlowIdentifier
    ) -> ProtocolMetadata<P>? {
        guard P.self == QUICProtocol.self else {
            return nil
        }

        if case .allFlows = flowID {
            let metadata = QUICProtocol.metadata()
            metadata.mutablePerProtocolMetadata { metadata in
                metadata?.replaceConnectionMetadata(self.connectionMetadata)
            }
            return metadata as? ProtocolMetadata<P>
        }

        let datagramInfo = withSecondaryFlow(flowID) { (datagramFlow: inout SecondaryFlow) in
            (flowID: datagramFlow.flowID, usableSize: datagramFlow.usableDatagramSize)
        }
        if let datagramInfo {
            let metadata = QUICProtocol.metadata()
            metadata.mutablePerProtocolMetadata { metadata in
                metadata?.datagramFlowID = datagramInfo.flowID?.value
                metadata?.usableDatagramFrameSize = UInt16(
                    datagramInfo.usableSize
                )
                metadata?.isDatagramFlow = true
                metadata?.replaceConnectionMetadata(self.connectionMetadata)
            }
            return metadata as? ProtocolMetadata<P>
        }

        let streamInfo = withFlow(flowID) {
            (
                stream: inout Flow
            ) -> (metadata: ProtocolMetadata<QUICStreamProtocol>, id: QUICStreamID, type: QUICStreamType?)? in
            guard let streamID = stream.streamID else { return nil }
            return (stream.streamMetadata(), streamID, stream.streamType)
        }
        guard let streamInfo = streamInfo ?? nil else {
            return nil
        }

        let metadata = streamInfo.metadata
        metadata.mutablePerProtocolMetadata { metadata in
            metadata?.replaceConnectionMetadata(self.connectionMetadata)
            metadata?.streamID = streamInfo.id.value
            if let streamType = streamInfo.type {
                metadata?.streamType = streamType
            }
        }
        return metadata as? ProtocolMetadata<P>
    }
    #endif

    public func updateDataTransferSnapshot(flow: MultiplexedFlowIdentifier, _ snapshot: inout DataTransferSnapshot) {
        snapshot.receivedTransportOutOfOrderByteCount = UInt64(clamping: self.stats[.rxOutOfOrderBytes])
        snapshot.sentTransportRetransmittedByteCount = UInt64(clamping: self.stats[.txRetransmittedBytes])
        snapshot.sentTransportECNCapablePacketCount = UInt64(clamping: self.stats[.ecnCapablePacketsSent])
        snapshot.sentTransportECNCapableAckedPacketCount = UInt64(clamping: self.stats[.ecnCapablePacketsAcknowledged])
        snapshot.sentTransportECNCapableMarkedPacketCount = UInt64(clamping: self.stats[.ecnCapablePacketsMarked])
        snapshot.sentTransportECNCapableLostPacketCount = UInt64(clamping: self.stats[.ecnCapablePacketsLost])
        _ = withCurrentPath { (path: inout QUICPath) in
            snapshot.transportMinimumRTT = path.rtt.minRTT
            snapshot.transportSmoothedRTT = path.rtt.smoothedRTT
            snapshot.transportCurrentRTT = path.rtt.adjustedRTT
            snapshot.transportRTTVariance = path.rtt.RTTVariance
            path.congestionControlFilloutDataTransferSnapshot(snapshot: &snapshot)
        }
    }

    public var protocolEstablishmentReport: ProtocolEstablishmentReport? {
        var clientAccurateECNState: ClientAccurateECNState = .ecnFeatureDisabled
        var l4sEnabled = false
        _ = withCurrentPath { (path: inout QUICPath) in
            l4sEnabled = path.l4sEnabled
            switch path.ecnState.state {
            case .probing, .validate:
                clientAccurateECNState = .ecnFeatureEnabled
            case .manglingDetected:
                clientAccurateECNState = .ecnNegotiationSuccessECTManglingDetected
            case .handshakeValidationSuccess, .capable:
                clientAccurateECNState = .ecnNegotiationSuccess
            case .blackholed:
                clientAccurateECNState = .ecnNegotiationBlackholed
            case .unsupported:
                clientAccurateECNState = .ecnNotAvailable
            default:
                break
            }
        }
        var protocolEstablishmentReport = ProtocolEstablishmentReport(
            handshakeDuration: handshakeDuration,
            handshakeRTT: handshakeRTT,
            protocolIdentifier: QUICConnectionProtocol.identifier,
            clientAccurateECNState: clientAccurateECNState
        )
        protocolEstablishmentReport.l4sEnabled = l4sEnabled
        protocolEstablishmentReport.quicMigrationSupported = migrationSupported
        protocolEstablishmentReport.quicStatelessResetReceived = (self.stats[.statelessResetReceived] > 0)
        protocolEstablishmentReport.quicStatelessResetDuringPathProbe = (self.stats[.statelessResetDuringPathProbe] > 0)

        return protocolEstablishmentReport
    }

    func setupNewOutboundStream(
        flow flowID: MultiplexedFlowIdentifier,
        with protocolOptions: QUICStreamProtocol.Options
    ) {
        performOnStream(flowID) { (stream: inout Flow) in
            setupNewOutboundStream(stream: &stream, with: protocolOptions)
        }

        // Check if there is already data to send.
        //
        // `setup(flow:)` runs on the attach path, which deliberately does not carry the context
        // state, so this is a genuine entry point into the stack.
        fromExternal { eventContext in
            serviceStreamDataToSend(flow: flowID, in: &eventContext)
        }
    }

    private func setupNewOutboundStream(
        stream: inout Flow,
        with protocolOptions: QUICStreamProtocol.Options
    ) {
        let isUnidirectional = protocolOptions.isUnidirectional

        let flowID = stream.flowIdentifier
        log.debug(
            "Setting up stream for flow ID \(flowID.debugDescription)"
        )

        // When connected, this new stream can become ready right away and
        // StreamID allocation is based on transport parameters.
        // If 0-RTT data is being used (earlyDataSignalled), we need the stream
        // to become ready as well. In that case the streamID will be allocated
        // based on assumed (very high) limits.
        // If not connected, we keep the stream as pending until connection
        // becomes ready, cf. reportReady().
        var streamID: QUICStreamID?
        var streamBlocked: Bool = false
        if state == .connected || earlyDataSignalled {
            streamID = setupStreamID(
                isUnidirectional: isUnidirectional,
                isServer: isServer
            )
            if streamID == nil {
                streamBlocked = true
                log.notice(
                    "Failed to allocate stream ID for flow \(flowID.debugDescription), will be created as pending"
                )
            }
        } else {
            streamID = nil
        }

        stream.setup(streamID: streamID, logPrefixer: logPrefixer)

        if let remoteTransportParameters {
            if isUnidirectional {
                let remoteMaxData =
                    remoteTransportParameters.intValue(.initialMaxStreamDataUnidirectional)
                let localMaxData =
                    localTransportParameters.intValue(.initialMaxStreamDataUnidirectional)
                stream.flowControlState.initializeMaxDataValues(
                    remoteMaxData: UInt64(remoteMaxData),
                    localMaxData: UInt64(localMaxData)
                )
            } else {
                let remoteMaxData =
                    remoteTransportParameters.intValue(.initialMaxStreamDataBidirectionalRemote)
                let localMaxData =
                    localTransportParameters.intValue(.initialMaxStreamDataBidirectionalLocal)
                stream.flowControlState.initializeMaxDataValues(
                    remoteMaxData: UInt64(remoteMaxData),
                    localMaxData: UInt64(localMaxData)
                )
            }
            if streamID != nil {
                // A stream that already has its ID never goes through `startOutboundStream`, which
                // is where the send limit is otherwise first computed.
                stream.updateOutboundFlowControlCredit(connection: self)
            }
        }

        stream.unidirectional = isUnidirectional
        log.debug(
            "Set stream \(stream.streamID?.description ?? "nil") for flow \(flowID.debugDescription)"
        )

        if let streamID {
            log.debug("Set known flow \(flowID.debugDescription) for key \(streamID)")
            knownFlows[streamID] = flowID
            stream.outboundStreamReady()
        } else {
            log.debug("Add pending stream for flow \(flowID.debugDescription)")
            withMutableQUICStreams(unidirectional: stream.unidirectional) { mutableStreamsState in
                mutableStreamsState.addPending(&stream)
            }
            if self.state == .connected && streamBlocked {
                // Send the STREAMS_*_BLOCKED frame if we are connected.
                log.debug("Marked stream (flow \(flowID.debugDescription)) as pending")
                fromExternal { eventContext in
                    stream.outboundStreamPending(
                        connected: (self.state == .connected),
                        connection: self,
                        in: &eventContext
                    )
                }
            }
        }

        if isUnidirectional {
            stats.increment(.outboundUnidirectionalStreams)
        } else {
            stats.increment(.outboundBidirectionalStreams)
        }
    }

    var deferClosing = false  // Set to defer closing until processing finishes
    func close(
        withCryptoError error: Int64,
        _ reason: String? = nil,
        in eventContext: inout NetworkContext.EventContext
    ) {
        if !deferredWork.isCloseDeferred {
            // A close already waiting for a borrowed flow keeps its error to make sure the correct error is sent
            closeError = QUICTransportError(cryptoError: error, reason)
        }
        if !deferClosing {
            close(sendCloseFrame: true, in: &eventContext)
        }
    }

    func close(
        with error: QUICTransportError.QUICTransportErrorCode,
        _ reason: String? = nil,
        sendCloseFrame: Bool = true,
        in eventContext: inout NetworkContext.EventContext
    ) {
        if !deferredWork.isCloseDeferred {
            // A close already waiting for a borrowed flow keeps its error to make sure the correct error is sent
            closeError = QUICTransportError(error, reason)
        }
        if !deferClosing {
            close(sendCloseFrame: sendCloseFrame, in: &eventContext)
        }
    }

    var hasApplicationCloseError: Bool {
        applicationCloseError != nil
    }

    /// Closes the connection from outside the protocol stack.
    ///
    /// Almost all closes originate inside the stack and should thread their own state into
    /// `close(sendCloseFrame:in:)`. This entry point is for callers that are genuinely
    /// external to the stack and therefore have to acquire the state themselves.
    public func closeFromExternal() {
        fromExternal { eventContext in
            close(sendCloseFrame: true, in: &eventContext)
        }
    }

    // Closing all flows, i.e. streams, and the connection itself
    func close(sendCloseFrame: Bool = true, in eventContext: inout NetworkContext.EventContext) {
        // Closing tears down every stream, so it cannot happen while one is borrowed
        guard !deferredWork.isFlowBorrowed else {
            deferredWork.deferClose(sendCloseFrame: sendCloseFrame)
            return
        }
        if state.isTerminal || drainingScheduled {
            log.debug("Already in closing or draining state")
            return
        }

        QUICSignpost.disconnect(id: signpostID)

        flushPendingItems(in: &eventContext)

        // A connection the peer ended goes straight to the draining state and sends nothing.
        // RFC 9000, Section 10.2.2: "While otherwise identical to the closing state, an endpoint in
        // the draining state MUST NOT send any packets." Section 10.3.1, for a stateless reset:
        // "the endpoint MUST enter the draining period and not send any further packets on this
        // connection." Section 10.2.2 also lets an endpoint that receives a CONNECTION_CLOSE send
        // one CONNECTION_CLOSE first; Swift QUIC does not.
        let peerClosed = peerClosedConnection

        var space: PacketNumberSpace = .fromKeyState(keyState: keyState)
        if isServer {
            if !isHandshakeConfirmed, keyState.isHandshakeConfirmed {
                space = .handshake
            } else if keyState == .initial || keyState == .handshake, !peerClosed {
                sendConnectionClose(packetNumberSpace: .initial)
            }
        } else if state == .handshake {
            // A client that has not yet received the server's Handshake packets has no Handshake keys,
            // for example when the server's first Initial has a frame that is not allowed there. A
            // CONNECTION_CLOSE queued in the Handshake space could never be sent, so it goes in an
            // Initial packet. RFC 9000, Section 10.2.3: "An endpoint can send a CONNECTION_CLOSE frame
            // in an Initial packet."
            space = protector.sealKeyReady(for: .handshake) ? .handshake : .initial
        }
        log.debug(
            "Closing connection in state \(self.state) (PN space \(space))"
        )

        if sendCloseFrame, !peerClosed {
            if hasApplicationCloseError {
                sendApplicationClose()
            } else {
                // Note: this may add a second CONNECTION_CLOSE, in a PN space other than .initial
                sendConnectionClose(packetNumberSpace: space)
            }
        }
        if errorToReport == nil {
            if peerClosed {
                // The peer's error code when it gave one, otherwise ENOTCONN, so the application
                // always learns that the peer closed the connection. A stateless reset has
                // already set ECONNRESET.
                if receivedApplicationClose, let applicationCloseError {
                    errorToReport = NetworkError(quicApplicationError: applicationCloseError)
                } else if receivedConnectionClose, let closeError {
                    errorToReport = NetworkError(quicTransportError: closeError)
                } else {
                    errorToReport = .posix(ENOTCONN)
                }
            } else if state != .connected {
                // A local error before the handshake completed.
                if let applicationCloseError {
                    errorToReport = NetworkError(quicApplicationError: applicationCloseError)
                } else if let closeError {
                    errorToReport = NetworkError(quicTransportError: closeError)
                }
            }
        }
        // We have received a bogus first packet and we didn't switch to a valid state, or the
        // connection was torn down before it was ever set up. Don't send a CONNECTION_CLOSE frame
        // in that case, and don't move the state machine, which has no transition out of either.
        if state != .idle, state != .invalid {
            if peerClosed {
                QUICSignpost.draining(id: signpostID)
                state = .draining
            } else {
                // When sending frames, we may receive an error immediately
                // from the lower stack (due to defunct, for example)
                // so switch to closing state before sending packets.
                // Note: sendFrames(in: &eventContext) before closing TLS based on this external event
                state = .closing
                sendFrames(in: &eventContext)
            }
        }
        closeTLSFlow(in: &eventContext)

        knownFlows.removeAll()
        // A stream still queued for a room-available notification is not going to get one, and the
        // queue holds the stream, which names this connection as its parent.
        forgetStreamsWaitingForOutboundRoom()
        localTransportParameters.removeAll()
        remoteTransportParameters?.removeAll()

        let retiredMetadata = connectionMetadata
        connectionMetadata = .init()

        deliverDisconnectedEvent(flow: .allFlows, error: errorToReport, in: &eventContext)

        // The connection stays in the draining state for three PTOs before its state is released,
        // so delayed packets from the peer are discarded rather than treated as a new connection.
        // RFC 9000, Section 10.2: "These states SHOULD persist for at least three times the current
        // PTO interval as defined in [QUIC-RECOVERY]." A local close releases its state at once.
        let idleTimeout = self.idleTimeout
        if state == .draining,
            let drainTime = withCurrentPath({ (path: inout QUICPath) in
                path.recoveryState.getMaxPTODrainTime(idleTimeout: idleTimeout)
            })
        {
            drainingScheduled = true
            _ = timer.insert(
                description: "draining",
                fromNow: drainTime,
                timerNow: self.now,
                in: &eventContext
            ) { _, timerState in
                self.finishDraining(in: &timerState)
            }
        } else {
            cleanupAndLogFinalData(in: &eventContext)
        }

        // Break all of the strong references to the metadata
        self.unsetMetadataHandlers()
        self.unsetMetadataHandlers(on: retiredMetadata)
    }

    /// Releases the connection's remaining state when the draining period ends.
    func finishDraining(in eventContext: inout NetworkContext.EventContext) {
        if state == .idle {
            log.debug("Connection is idle, not draining")
            return
        }
        if state != .draining {
            QUICSignpost.draining(id: signpostID)
            state = .draining
        }
        cleanupAndLogFinalData(in: &eventContext)
    }

    func cleanupAndLogFinalData(in eventContext: inout NetworkContext.EventContext) {
        timer.stop(in: &eventContext)
        ack.reset(in: &eventContext)
        recovery.resetAll(in: &eventContext)
        currentPathID = nil
        logSummary()

        writeQLog(in: &eventContext)
        synchronizeStats()
    }

    func keepaliveSendPingFrame(
        timeSinceLastReceived: NetworkDuration,
        now: NetworkClock.Instant,
        in eventContext: inout NetworkContext.EventContext
    ) {
        // N.B.: allow 1ms of leeway.
        if timeSinceLastReceived + .milliseconds(1) >= keepaliveDuration {
            if maxKeepaliveCount > 0 && unackedKeepaliveCount >= maxKeepaliveCount {
                log.error(
                    "Keep-alive timer fired, exceeding \(maxKeepaliveCount) outstanding keep-alives"
                )
                errorToReport = .posix(ETIMEDOUT)
                close(with: .noError, "keepalive limit reached", in: &eventContext)
                return
            }
            log.info("Sending keep-alive frame, already have \(unackedKeepaliveCount) outstanding")
            unackedKeepaliveCount += 1

            withPendingItems(for: .applicationData) {
                $0.ping = true
                $0.isKeepalive = true
            }

            // The PING is queued but this send is timer-driven, not driven by an
            // application write, so nothing else will report the connection
            // active before the packet is transmitted.
            checkConnectionIdle(unackedPacketCount: self.ack.unackedPacketCount, in: &eventContext)

            // Re-arm the timer
            if let keepaliveTimerID = keepaliveTimerID {
                timer.reschedule(
                    identifier: keepaliveTimerID,
                    fromNow: keepaliveDuration,
                    timerNow: now,
                    in: &eventContext
                )
            }
            // Keepalive packets ignore the congestion window.
            sendFrames(ignoreCongestionWindow: true, in: &eventContext)
            keepaliveOutstandingChanged(in: &eventContext)
        } else if let keepaliveTimerID = keepaliveTimerID {
            // A packet arrived within the interval, e.g. the delayed ACK of the previous PING, so
            // the next keep-alive still due.
            timer.reschedule(
                identifier: keepaliveTimerID,
                fromNow: keepaliveDuration - timeSinceLastReceived,
                timerNow: now,
                in: &eventContext
            )
        }
    }

    func keepaliveHandler(firedAt now: NetworkClock.Instant, in eventContext: inout NetworkContext.EventContext) {
        // We try to delay the keep-alive by some delta amount
        // depending on when we last received a valid packet
        // from the remote side.
        if _slowPath(now < lastPacketReceivedTimestamp) {
            log.fault("Bogus lastPacketReceivedTimestamp")
            return
        }
        stats.increment(.keepAliveFramesSent)
        let timeSinceLastReceived = lastPacketReceivedTimestamp.duration(to: now)
        log.debug(
            "Keepalive: now: \(now), last packet: \(self.lastPacketReceivedTimestamp) timeSinceLastReceived: \(timeSinceLastReceived), interval: \(self.keepaliveDuration)"
        )

        keepaliveSendPingFrame(timeSinceLastReceived: timeSinceLastReceived, now: now, in: &eventContext)
    }

    func keepaliveConfigure(
        duration: NetworkDuration,
        in eventContext: inout NetworkContext.EventContext
    ) {
        if keepaliveDuration == .zero && duration == .zero {
            // Nothing to enable/disable.
            return
        }
        keepaliveDuration = duration
        if self.state != .connected {
            // We're not yet connected, so just save the value and return.
            // We'll setup the timer once we are connected.
            return
        }
        let minIdleTime = negotiatedIdleTimeout
        if keepaliveTimerID == nil {
            keepaliveTimerID = timer.insert(
                description: "keepalive",
                timerNow: self.now,
                in: &eventContext
            ) { firedAt, timerState in
                self.keepaliveHandler(firedAt: firedAt, in: &timerState)
            }
        }
        // If connection has a non-zero timeout, keep-alive has to be less
        // than that, else there's no point of performing keep-alives.
        //
        // However if the idle timeout is 0, it just means connection will never
        // timeout however long it remains idle for. In that case we always
        // have to do keep-alives.
        if let timerID = keepaliveTimerID {
            if keepaliveDuration == .zero {
                timer.reschedule(
                    identifier: timerID,
                    fromNow: .zero,
                    timerNow: self.now,
                    in: &eventContext
                )
                log.notice("Stopped keep-alive timer")
            } else if minIdleTime == .zero || keepaliveDuration < minIdleTime {
                timer.reschedule(
                    identifier: timerID,
                    fromNow: keepaliveDuration,
                    timerNow: self.now,
                    in: &eventContext
                )
                log.notice("Started keep-alive timer (\(keepaliveDuration)")
            }
        }
    }

    // MARK: Send outbound frames
    // Use PendingItems to keep track of what to send, which includes any newly
    // serviceable stream.

    var initialPendingItems = PendingItems(packetNumberSpace: .initial)
    var handshakePendingItems = PendingItems(packetNumberSpace: .handshake)
    var applicationPendingItems = PendingItems(packetNumberSpace: .applicationData)
    @discardableResult
    @inline(always)
    func withPendingItems<T>(
        for packetNumberSpace: PacketNumberSpace,
        block: (inout PendingItems) -> T
    ) -> T {
        switch packetNumberSpace {
        case .initial:
            return block(&initialPendingItems)
        case .handshake:
            return block(&handshakePendingItems)
        case .applicationData:
            return block(&applicationPendingItems)
        }
    }
    @discardableResult
    func withPendingItems<T>(
        for packetNumberSpace: PacketNumberSpace,
        frame: consuming QUICFrame,
        block: (inout PendingItems, consuming QUICFrame) -> T
    ) -> T {
        switch packetNumberSpace {
        case .initial:
            return block(&initialPendingItems, frame)
        case .handshake:
            return block(&handshakePendingItems, frame)
        case .applicationData:
            return block(&applicationPendingItems, frame)
        }
    }
    @discardableResult
    @inline(always)
    func withPendingItemsForKeyState<T>(block: (inout PendingItems) -> T) -> T {
        let packetNumberSpace = PacketNumberSpace.fromKeyState(keyState: self.keyState)
        return withPendingItems(for: packetNumberSpace) { block(&$0) }
    }
    func isAckSet(packetNumberSpace: PacketNumberSpace) -> Bool {
        withPendingItems(for: packetNumberSpace) { $0.isAckSet }
    }
    func scheduleAckFrame(
        packetNumberSpace: PacketNumberSpace,
        ackFrame: consuming QUICFrame,
        sendPing: Bool
    ) {
        withPendingItems(for: packetNumberSpace, frame: ackFrame) { pendingItems, ackFrame in
            pendingItems.setAckFrame(ackFrame, ping: sendPing)
        }
    }

    func flushPendingItems(in eventContext: inout NetworkContext.EventContext) {
        initialPendingItems.flush()
        handshakePendingItems.flush()
        for flowID in applicationPendingItems.flushClearingQueuedStreams() {
            clearStreamSendable(flowID)
        }
    }

    // Indicates whether the asynchronous send continuation is running or not
    private var asyncSendRunning = false

    // Storage for the packets recorded by a single sendFrames() call.
    private var sentPackets = NetworkUniqueDeque<SentPacketRecord>(minimumCapacity: 10)
    // Storage for `DeferredSealBatch.packets`, kept between bursts so each burst reuses it instead of allocating.
    private var deferredSealPackets = NetworkUniqueDeque<Packet>(minimumCapacity: 10)

    private func capacityForPacketNumberSpace(applicationPendingItems: inout PendingItems) -> Int {
        let packetNumberSpace = PacketNumberSpace.fromKeyState(keyState: self.keyState)
        if packetNumberSpace == .applicationData {
            if !applicationPendingItems.stream {
                return 1
            } else {
                return 10
            }
        } else {
            return 1
        }
    }

    private func shrinkSentPacketsIfNecessary(sentPackets: inout NetworkUniqueDeque<SentPacketRecord>) {
        assert(sentPackets.isEmpty)
        // 'sentPackets' is held onto for the lifetime of the connection. If a send burst grows it
        // beyond a certain limit then drop the capacity. This avoids bursty traffic bloating memory
        // indefinitely.
        if sentPackets.capacity > QUICPreferences.shared.maxSentPacketsCapacity {
            sentPackets = NetworkUniqueDeque()
        }
    }

    // MARK: - Send Frames logic

    // Performs the sends that had to wait for the send path while a send or a borrowed flow was active.
    // Only call this once the deferred-work state reports sends ready: replaying claims the send path.
    func replayDeferredSends(
        recoveryIsFree: Bool = true,
        in eventContext: inout NetworkContext.EventContext
    ) {
        guard recoveryIsFree else {
            // Run when sendFramesFromRecovery holds access to recovery
            while let pathSends = takePathSends() {
                for pathSend in pathSends {
                    replayDeferredPathSend(pathSend, recoveryIsFree: false, in: &eventContext)
                }
            }
            return
        }
        repeat {
            if let plain = deferredWork.takePlainSend() {
                // Anything this send defers is replayed when it finishes
                sendFrames(
                    ignoreCongestionWindow: plain.ignoreCongestionWindow,
                    delayedACK: plain.delayedACK,
                    in: &eventContext
                )
            }
            guard let pathSends = takePathSends() else { return }
            for pathSend in pathSends {
                replayDeferredPathSend(pathSend, recoveryIsFree: true, in: &eventContext)
            }
            // Replaying a path send does not record its packets with Recovery, so do that now. It
            // can also have deferred more sends, which the next time round handles.
            flushPendingRecoverySentPackets(in: &eventContext)
        } while deferredWork.hasDeferredSends
    }

    // Runs a deferred sendFrames on path
    private func replayDeferredPathSend(
        _ pathSend: QUICDeferredWorkState.PathSend,
        recoveryIsFree: Bool,
        in eventContext: inout NetworkContext.EventContext
    ) {
        // The path can have gone since the send was deferred
        let pathID = pathSend.path
        guard hasPath(pathID) else { return }
        deferredWork.claimSendPath()
        self.sentPackets.reserveCapacity(
            capacityForPacketNumberSpace(applicationPendingItems: &applicationPendingItems)
        )
        var discardInitialRecoveryState = false
        var sealFailed = false
        _ = withPath(pathID) { (path: inout QUICPath) in
            _ = sendFramesInternal(
                path: &path,
                ignoreCongestionWindow: pathSend.ignoreCongestionWindow,
                retransmission: pathSend.retransmission,
                sentPackets: &self.sentPackets,
                initialPendingItems: &initialPendingItems,
                handshakePendingItems: &handshakePendingItems,
                applicationPendingItems: &applicationPendingItems,
                discardInitialRecoveryState: &discardInitialRecoveryState,
                batchSeals: recoveryIsFree,
                sealFailed: &sealFailed,
                in: &eventContext
            )
            forwardMigrationTimerResetRequest(from: &path)
        }
        if discardInitialRecoveryState {
            // Discarding the packets credits the paths they were sent on, which is why the path is free
            recovery.resetPNSpace(packetNumberSpace: .initial, connection: self)
            _ = withPath(pathID) { (path: inout QUICPath) in
                recovery.resetPTOCount(path: &path)
            }
        }
        deliverQueuedOutboundRoomAvailableEvents(in: &eventContext)
        deferredWork.releaseSendPath(wasActive: false)
        // Only a replay that batched its seals can set this, and it only batches when `recovery` is free
        if sealFailed {
            closeAfterSealFailure(in: &eventContext)
        }
    }

    // Makes sure that Recovery always records the sentPackets records for PTO bookkeeping
    private func flushPendingRecoverySentPackets(in eventContext: inout NetworkContext.EventContext) {
        guard !sentPackets.isEmpty else { return }
        recovery.recordSentPackets(&sentPackets, connection: self, in: &eventContext)
        shrinkSentPacketsIfNecessary(sentPackets: &sentPackets)
    }

    // Claims the send path so sends nested inside Ack.timerFired are deferred and run afterwards
    func fireDelayedAckTimer(
        at firedAt: NetworkClock.Instant,
        in eventContext: inout NetworkContext.EventContext
    ) {
        let wasActive = deferredWork.claimSendPath()
        // Ack timer has a sendFrames nested inside of it.
        ack.timerFired(at: firedAt, in: &eventContext)
        guard deferredWork.releaseSendPath(wasActive: wasActive) else { return }

        if let plain = deferredWork.takePlainSend() {
            sendFrames(ignoreCongestionWindow: plain.ignoreCongestionWindow, delayedACK: true, in: &eventContext)

            // `timerFired`'s own idle check ran before this deferred flush, while the ACK
            // frame was still scheduled but not yet sent, so it couldn't observe idleness.
            // Check again now that the flush has actually cleared the pending ACK.
            checkConnectionIdle(unackedPacketCount: ack.unackedPacketCount, in: &eventContext)
        } else {
            replayDeferredSends(in: &eventContext)
        }
    }

    // Claims the send path so sends nested inside Recovery.timerFired are deferred and run afterwards
    func fireRecoveryTimer(
        at firedAt: NetworkClock.Instant,
        in eventContext: inout NetworkContext.EventContext
    ) {
        let wasActive = deferredWork.claimSendPath()
        flushPendingRecoverySentPackets(in: &eventContext)
        recovery.timerFired(at: firedAt, in: &eventContext)
        if deferredWork.releaseSendPath(wasActive: wasActive) {
            replayDeferredSends(in: &eventContext)
        }
        // A probe can have added a PATH_CHALLENGE, which the migration timer has to be told about
        resetMigrationTimerIfPending(in: &eventContext)
    }

    // Adds recovery and applicationPendingItems to avoid extra begin/end acccess checking overhead
    @discardableResult
    /// Sends pending frames using an event context the caller already holds.
    func sendFrames(
        ignoreCongestionWindow: Bool = false,
        delayedACK: Bool = false,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        // Any send waits while an existing send active, and while a flow is borrowed, since sending
        // looks at the flow tables. The deferred-work state keeps track of this and reports ready once released.
        // If any future work is deferred, that will be replayed at the bottom of this function.
        guard deferredWork.claimSendPathIfFree() else {
            deferredWork.deferSend(ignoreCongestionWindow: ignoreCongestionWindow, delayedACK: delayedACK)
            return false
        }
        var sealFailed = false
        let result = sendFrames(
            ignoreCongestionWindow: ignoreCongestionWindow,
            delayedACK: delayedACK,
            sentPackets: &sentPackets,
            recovery: &recovery,
            initialPendingItems: &initialPendingItems,
            handshakePendingItems: &handshakePendingItems,
            applicationPendingItems: &applicationPendingItems,
            sealFailed: &sealFailed,
            in: &eventContext
        )
        let canReplay = deferredWork.releaseSendPath(wasActive: false)
        if sealFailed {
            // Everything the send held is released, so the connection can close here
            closeAfterSealFailure(in: &eventContext)
        } else if canReplay {
            replayDeferredSends(in: &eventContext)
        }
        return result
    }

    @discardableResult
    func sendFrames(
        ignoreCongestionWindow: Bool = false,
        delayedACK: Bool = false,
        sentPackets: inout NetworkUniqueDeque<SentPacketRecord>,
        recovery: inout Recovery,
        initialPendingItems: inout PendingItems,
        handshakePendingItems: inout PendingItems,
        applicationPendingItems: inout PendingItems,
        sealFailed: inout Bool,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        addQueuedRetireConnectionIDs(to: &applicationPendingItems)
        // Make sure there are packets to send
        guard
            initialPendingItems.hasPendingItems
                || handshakePendingItems.hasPendingItems
                || applicationPendingItems.hasPendingItems
        else {
            return false
        }
        // For ACK bundling purposes make sure to rely on the ACK-delay timer as much as possible,
        // unless an immediate ACK needs to be processed.
        // While the application batches, an ACK waits for the batch's end, whatever called to send it.
        guard !applicationPendingItems.isAckOnly || delayedACK || (ack.immediateAcks > 0 && !pendOutboundData) else {
            // Make sure the ack-delay timer is armed if returning early
            ack.scheduleDelayedAck(in: &eventContext)
            return false
        }
        // Building the packets is work on the path alone, so the path is borrowed in place for the build and
        // passed along. Nothing that is called from here looks the path up again.
        guard let currentPathID else {
            return false
        }
        sentPackets.reserveCapacity(capacityForPacketNumberSpace(applicationPendingItems: &applicationPendingItems))
        var discardInitialRecoveryState = false
        var migrationTimerResetRequested = false
        let built = withPath(currentPathID) { (path: inout QUICPath) -> Bool in
            let success: Bool
            if initialKeysDiscarded && isHandshakeConfirmed && applicationPendingItems.hasPendingItems {
                // Once the handshake is complete only
                // send application data from then on out.
                success = sendApplicationFrames(
                    path: &path,
                    ignoreCongestionWindow: ignoreCongestionWindow,
                    retransmission: false,
                    sentPackets: &sentPackets,
                    applicationPendingItems: &applicationPendingItems,
                    batchSeals: true,
                    sealFailed: &sealFailed,
                    in: &eventContext
                )
            } else {
                success = sendFramesInternal(
                    path: &path,
                    ignoreCongestionWindow: ignoreCongestionWindow,
                    retransmission: false,
                    sentPackets: &sentPackets,
                    initialPendingItems: &initialPendingItems,
                    handshakePendingItems: &handshakePendingItems,
                    applicationPendingItems: &applicationPendingItems,
                    discardInitialRecoveryState: &discardInitialRecoveryState,
                    batchSeals: true,
                    sealFailed: &sealFailed,
                    in: &eventContext
                )
            }

            // Trigger PMTUD if necessary. Most sends are not asked: only a search in progress has a probe to send.
            if path.pmtudIsSearching {
                path.withPMTUDState { (state: inout PMTUDState, path: inout QUICPath) in
                    state.sendProbe(
                        on: &path,
                        sentPackets: &sentPackets,
                        initialPendingItems: &initialPendingItems,
                        handshakePendingItems: &handshakePendingItems,
                        applicationPendingItems: &applicationPendingItems,
                        in: &eventContext
                    )
                }
            }
            // A send that sent a path challenge changes when the migration timer is due
            migrationTimerResetRequested = forwardMigrationTimerResetRequest(from: &path)
            return success
        }
        guard let success = built else {
            // Sends wait while the current path is being worked on, so this is not expected
            assertionFailure("A send found the current path borrowed")
            return false
        }
        // Recovery looks at the path when it records the packets, so it does that once the path is free
        recovery.recordSentPackets(&sentPackets, connection: self, in: &eventContext)
        self.shrinkSentPacketsIfNecessary(sentPackets: &sentPackets)
        if discardInitialRecoveryState {
            recovery.resetPNSpace(packetNumberSpace: .initial, connection: self)
            _ = withPath(currentPathID) { (path: inout QUICPath) in
                recovery.resetPTOCount(path: &path)
            }
        }
        deliverQueuedOutboundRoomAvailableEvents(in: &eventContext)
        if migrationTimerResetRequested {
            resetMigrationTimerIfPending(in: &eventContext)
        }
        return success
    }

    /// Sends pending frames on a path using an event context the caller already holds.
    @discardableResult
    func sendFrames(
        on pathID: MultiplexingPathIdentifier,
        ignoreCongestionWindow: Bool = false,
        retransmission: Bool = false,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        // Waits for the send path and for any borrowed flow, like sendFrames
        guard deferredWork.claimSendPathIfFree() else {
            deferPathSend(
                pathID,
                ignoreCongestionWindow: ignoreCongestionWindow,
                retransmission: retransmission
            )
            return false
        }
        guard hasPath(pathID) else {
            // The path is gone
            if deferredWork.releaseSendPath(wasActive: false) {
                replayDeferredSends(in: &eventContext)
            }
            return false
        }
        self.sentPackets.reserveCapacity(
            capacityForPacketNumberSpace(applicationPendingItems: &applicationPendingItems)
        )
        if pathID == currentPathID {
            addQueuedRetireConnectionIDs(to: &applicationPendingItems)
        }
        var discardInitialRecoveryState = false
        var sealFailed = false
        var migrationTimerResetRequested = false
        let sent = withPath(pathID) { (path: inout QUICPath) -> Bool in
            let success = sendFramesInternal(
                path: &path,
                ignoreCongestionWindow: ignoreCongestionWindow,
                retransmission: retransmission,
                sentPackets: &self.sentPackets,
                initialPendingItems: &initialPendingItems,
                handshakePendingItems: &handshakePendingItems,
                applicationPendingItems: &applicationPendingItems,
                discardInitialRecoveryState: &discardInitialRecoveryState,
                batchSeals: true,
                sealFailed: &sealFailed,
                in: &eventContext
            )
            migrationTimerResetRequested = forwardMigrationTimerResetRequest(from: &path)
            return success
        }
        if sent == nil {
            // Sends wait while a path is being worked on, so a path that is borrowed here is not expected
            assertionFailure("A send found path \(pathID) borrowed")
        }
        let success = sent ?? false
        // Recovery looks at the path when it records the packets, so it does that once the path is free
        recovery.recordSentPackets(&self.sentPackets, connection: self, in: &eventContext)
        self.shrinkSentPacketsIfNecessary(sentPackets: &sentPackets)
        if discardInitialRecoveryState {
            recovery.resetPNSpace(packetNumberSpace: .initial, connection: self)
            _ = withPath(pathID) { (path: inout QUICPath) in
                recovery.resetPTOCount(path: &path)
            }
        }
        deliverQueuedOutboundRoomAvailableEvents(in: &eventContext)
        let canReplay = deferredWork.releaseSendPath(wasActive: false)
        if sealFailed {
            closeAfterSealFailure(in: &eventContext)
        } else if canReplay {
            replayDeferredSends(in: &eventContext)
        }
        if migrationTimerResetRequested {
            resetMigrationTimerIfPending(in: &eventContext)
        }
        return success
    }

    @discardableResult
    func sendFramesFromRecovery(
        on path: inout QUICPath,
        ignoreCongestionWindow: Bool = false,
        retransmission: Bool = false,
        discardInitialRecoveryState: inout Bool,
        in eventContext: inout NetworkContext.EventContext
    ) -> NetworkUniqueDeque<SentPacketRecord> {
        // sendFramesFromRecovery should always claim the send path so anything that
        // comes in for sendFrames while this is active should drain afterwards
        let wasActive = deferredWork.claimSendPath()
        let result = sendFramesFromRecovery(
            on: &path,
            ignoreCongestionWindow: ignoreCongestionWindow,
            retransmission: retransmission,
            initialPendingItems: &initialPendingItems,
            handshakePendingItems: &handshakePendingItems,
            applicationPendingItems: &applicationPendingItems,
            discardInitialRecoveryState: &discardInitialRecoveryState,
            in: &eventContext
        )
        deliverQueuedOutboundRoomAvailableEvents(in: &eventContext)
        if deferredWork.releaseSendPath(wasActive: wasActive) {
            replayDeferredSends(recoveryIsFree: false, in: &eventContext)
        }
        return result
    }

    // Sends with pending items attached
    @discardableResult
    func sendFramesFromRecovery(
        on path: inout QUICPath,
        ignoreCongestionWindow: Bool = false,
        retransmission: Bool = false,
        initialPendingItems: inout PendingItems,
        handshakePendingItems: inout PendingItems,
        applicationPendingItems: inout PendingItems,
        discardInitialRecoveryState: inout Bool,
        in eventContext: inout NetworkContext.EventContext
    ) -> NetworkUniqueDeque<SentPacketRecord> {
        var sentPackets = NetworkUniqueDeque<SentPacketRecord>(
            minimumCapacity: capacityForPacketNumberSpace(applicationPendingItems: &applicationPendingItems)
        )
        var sealFailed = false
        _ = sendFramesInternal(
            path: &path,
            ignoreCongestionWindow: ignoreCongestionWindow,
            retransmission: retransmission,
            sentPackets: &sentPackets,
            initialPendingItems: &initialPendingItems,
            handshakePendingItems: &handshakePendingItems,
            applicationPendingItems: &applicationPendingItems,
            discardInitialRecoveryState: &discardInitialRecoveryState,
            batchSeals: false,
            sealFailed: &sealFailed,
            in: &eventContext
        )
        return sentPackets
    }

    // Sends with pending items attached, appending into a caller-provided buffer to avoid
    // allocating a fresh deque per call.
    @discardableResult
    func sendFramesFromRecovery(
        on path: inout QUICPath,
        ignoreCongestionWindow: Bool = false,
        retransmission: Bool = false,
        sentPackets: inout NetworkUniqueDeque<SentPacketRecord>,
        initialPendingItems: inout PendingItems,
        handshakePendingItems: inout PendingItems,
        applicationPendingItems: inout PendingItems,
        discardInitialRecoveryState: inout Bool,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        var sealFailed = false
        let success = sendFramesInternal(
            path: &path,
            ignoreCongestionWindow: ignoreCongestionWindow,
            retransmission: retransmission,
            sentPackets: &sentPackets,
            initialPendingItems: &initialPendingItems,
            handshakePendingItems: &handshakePendingItems,
            applicationPendingItems: &applicationPendingItems,
            discardInitialRecoveryState: &discardInitialRecoveryState,
            batchSeals: false,
            sealFailed: &sealFailed,
            in: &eventContext
        )
        deliverQueuedOutboundRoomAvailableEvents(in: &eventContext)
        return success
    }

    func recordSentPackets(
        in eventContext: inout NetworkContext.EventContext,
        _ block: (inout NetworkUniqueDeque<SentPacketRecord>, inout NetworkContext.EventContext) -> Void
    ) {
        block(&self.sentPackets, &eventContext)
        recovery.recordSentPackets(&self.sentPackets, connection: self, in: &eventContext)
        self.shrinkSentPacketsIfNecessary(sentPackets: &self.sentPackets)
    }

    /// Streams whose outbound flow-control permit reopened while a packet was being built.
    ///
    /// The room-available event has to reach the upper protocol with the event context in hand,
    /// and the packet-building path does not carry one, so the notification waits here until the
    /// send completes.
    private var streamsWithReopenedOutboundRoom = [MultiplexedFlowIdentifier]()

    func queueOutboundRoomAvailableEvent(for stream: inout QUICStreamInstance) {
        if stream.listMembership.contains(.reopenedOutboundRoom) {
            return
        }
        stream.listMembership.insert(.reopenedOutboundRoom)
        self.streamsWithReopenedOutboundRoom.append(stream.flowIdentifier)
    }

    /// Remembers a stream whose writer was told there is no room, so the writer is woken when
    /// room returns. A stream that can never send again has no room to wait for.
    func awaitOutboundRoom(of stream: inout QUICStreamInstance) {
        if stream.receivedStopSending || stream.closed || stream.writeClosed {
            return
        }
        self.streamsAwaitingOutboundRoom.append(&stream)
    }

    /// Drops every stream from the awaiting and reopened lists and clears their memberships, so no
    /// writer is woken for room after the connection has closed and no stream keeps a membership for
    /// a list that no longer holds it.
    private func forgetStreamsWaitingForOutboundRoom() {
        let awaitingMembership = self.streamsAwaitingOutboundRoom.membership
        while let flowID = self.streamsAwaitingOutboundRoom.removeFirstIdentifier() {
            withFlow(flowID) { (stream: inout Flow) in
                stream.listMembership.subtract(awaitingMembership)
            }
        }
        for flowID in self.streamsWithReopenedOutboundRoom {
            withFlow(flowID) { (stream: inout Flow) in
                stream.listMembership.subtract(.reopenedOutboundRoom)
            }
        }
        self.streamsWithReopenedOutboundRoom.removeAll()
    }

    /// Moves each stream that has room again from the awaiting list to the reopened list.
    ///
    /// The room of a stream depends on the pending bytes of the whole connection, the congestion
    /// window, and the peer's limits, so any send or acknowledgment can reopen a stream that did
    /// not send anything itself.
    private func reopenStreamsAwaitingOutboundRoom() {
        let awaitingMembership = self.streamsAwaitingOutboundRoom.membership
        var remainingStreamCount = self.streamsAwaitingOutboundRoom.count
        while remainingStreamCount > 0 {
            remainingStreamCount &-= 1
            guard let flowID = self.streamsAwaitingOutboundRoom.removeFirstIdentifier() else {
                continue
            }
            withFlow(flowID) { (stream: inout Flow) in
                stream.listMembership.remove(awaitingMembership)
                stream.updateOutboundFlowControlCredit(connection: self)
                if stream.maximumStreamDataSize > 0 {
                    self.queueOutboundRoomAvailableEvent(for: &stream)
                } else {
                    self.awaitOutboundRoom(of: &stream)
                }
            }
        }
    }

    func deliverQueuedOutboundRoomAvailableEvents(
        in eventContext: inout NetworkContext.EventContext
    ) {
        if !streamsAwaitingOutboundRoom.isEmpty {
            reopenStreamsAwaitingOutboundRoom()
        }
        guard !streamsWithReopenedOutboundRoom.isEmpty else { return }
        let streams = streamsWithReopenedOutboundRoom
        streamsWithReopenedOutboundRoom.removeAll(keepingCapacity: true)
        for flowID in streams {
            withFlow(flowID) { (stream: inout QUICStreamInstance) in
                stream.listMembership.remove(.reopenedOutboundRoom)
                stream.upper.deliverOutboundRoomAvailableEvent(from: stream.identifier, in: &eventContext)
            }
        }
    }

    public func handleOutboundRoomAvailableEvent(
        path pathID: MultiplexingPathIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        sendFrames(on: pathID, in: &eventContext)
    }

    private func buildOutboundFrameBatch(
        path: inout QUICPath,
        availableCongestionWindow: UInt64,
        applicationPendingItems: inout PendingItems,
        in eventContext: inout NetworkContext.EventContext
    ) -> FrameArray {
        var outboundBatch = FrameArray()
        // If ACK is only set or the connection is blocked just send empty batch
        if applicationPendingItems.isAckOnly || self.hasSentDataBlocked {
            return outboundBatch
        }
        let sendDataLength = self.flowControlState.pendingOutboundBytesToSend
        if sendDataLength > 0 {
            var requestedFrameLength: Int = 0
            if let probeMSS = applicationPendingItems.pmtudProbeMSS {
                requestedFrameLength = probeMSS
            } else {
                requestedFrameLength = path.mss
            }
            // For small writes, the standard path works fine, for larger writes create a batched frame array
            if sendDataLength >= requestedFrameLength {
                let minSendLength = Int(truncatingIfNeeded: min(availableCongestionWindow, sendDataLength))
                var batchLength =
                    minSendLength / requestedFrameLength
                    + (minSendLength % requestedFrameLength > 0 ? 1 : 0)
                // If the batch length is too large because the congestion window is large, throttle it down to packetBurstCount per stream.
                // If we need more frames they will be requested when the burst limit is reached
                batchLength = min(batchLength, Constants.packetBurstCount)
                // Only request if we have a batchLength greater than 1
                if batchLength > 1,
                    let outFrames = try? path.lower.invokeGetDatagramsToSend(
                        maximumDatagramCount: batchLength,
                        minimumDatagramSize: requestedFrameLength,
                        for: path.identifier,
                        in: &eventContext
                    )
                {
                    outboundBatch = outFrames
                }
            }
        }
        return outboundBatch
    }

    private func sendOutboundFrames(
        on path: inout QUICPath,
        in eventContext: inout NetworkContext.EventContext
    ) {
        var noSpareBatch = FrameArray()
        sendOutboundFrames(on: &path, adoptingStorageOf: &noSpareBatch, in: &eventContext)
    }

    // `spareBatch` should be empty; one that holds frames is not adopted. Its storage is spent once its frames
    // have all become packets, and becomes the send queue's storage in place of storage allocated for the next
    // batch.
    private func sendOutboundFrames(
        on path: inout QUICPath,
        adoptingStorageOf spareBatch: inout FrameArray,
        in eventContext: inout NetworkContext.EventContext
    ) {
        path.serviceLowerSendQueue(adoptingStorageOf: &spareBatch, in: &eventContext)
    }

    // Shared by sendApplicationFrames and sendFramesInternal to build the datagram batch.
    private func prepareApplicationDatagramBatch(
        path: inout QUICPath,
        availableCongestionWindow: UInt64,
        totalSendBytes: UInt64,
        startSendingTimestamp: NetworkClock.Instant,
        applicationPendingItems: inout PendingItems,
        in eventContext: inout NetworkContext.EventContext
    ) -> FrameArray {
        let datagramBatch: FrameArray
        if self.flowControlState.pendingOutboundBytesToSend > 0 && availableCongestionWindow > 0 {
            datagramBatch = buildOutboundFrameBatch(
                path: &path,
                availableCongestionWindow: (availableCongestionWindow - totalSendBytes),
                applicationPendingItems: &applicationPendingItems,
                in: &eventContext
            )
        } else {
            datagramBatch = FrameArray()
        }

        // Sending on the current path.
        // Add the path frames to the items for application data
        path.addPendingItems(&applicationPendingItems, now: startSendingTimestamp, in: &eventContext)
        return datagramBatch
    }

    // Seals the packets built for a burst. Their frames are already in the path's send queue, which nothing
    // sends from until the burst is over, so they are sealed where they lie.
    //
    // A packet that cannot be sealed means the connection's crypto state is broken, so the connection is
    // closed with an internal error rather than carrying on with packets that never reached the wire.
    // Packets sealed before the failure are still sent.
    private func flushDeferredSeals(
        _ sealBatch: inout DeferredSealBatch,
        protector: inout Protector,
        path: inout QUICPath
    ) -> Bool {
        guard !sealBatch.packets.isEmpty else {
            return true
        }
        let dropped = protector.sealBatch(packets: &sealBatch.packets, frames: &path.lowerSendQueue)
        if dropped > 0 {
            log.error("Failed to seal packet, dropped \(dropped) packets")
        }
        return dropped == 0
    }

    // A packet that cannot be sealed means the connection's crypto state is broken, so the connection is closed
    // with an internal error. The send functions report that through a `sealFailed` flag, and whichever one
    // is the outermost owner of the send path closes once everything it held has been released. Sends that run
    // while `recovery` is borrowed do not batch their seals, so they never set the flag.
    private func closeAfterSealFailure(in eventContext: inout NetworkContext.EventContext) {
        close(with: .internalError, "Failed to seal packet", in: &eventContext)
    }

    // Shared by sendApplicationFrames and sendFramesInternal.
    //
    // `probeBurstLimit` is how many datagrams a send that ignores the congestion window may still send;
    // the Initial and Handshake spaces spend from the same budget before this runs.
    private func runApplicationBurstLoop(
        keyState: PacketKeyState,
        path: inout QUICPath,
        ignoreCongestionWindow: Bool,
        probeBurstLimit: Int,
        retransmission: Bool,
        startSendingTimestamp: NetworkClock.Instant,
        availableCongestionWindow: inout UInt64,
        totalSendBytes: inout UInt64,
        datagramBatch: inout FrameArray,
        sentPackets: inout NetworkUniqueDeque<SentPacketRecord>,
        protector: inout Protector,
        stats: inout Statistics,
        ecn: inout ECN,
        applicationPendingItems: inout PendingItems,
        totalTxBytes: inout Int,
        totalTxPackets: inout Int,
        batchSeals: Bool,
        sealFailed: inout Bool,
        in eventContext: inout NetworkContext.EventContext
    ) {
        var packetBurst = 0
        var packetBurstTotal = 0
        // A send that ignores the congestion window is a probe and goes out when the window is already
        // full; a burst beyond `probeBurstLimit` only adds in-flight bytes that nothing will acknowledge.
        let burstLimit = ignoreCongestionWindow ? probeBurstLimit : Constants.maxPacketBurstCount
        if burstLimit == 0 {
            // The Initial and Handshake packets used the whole probe budget; send the rest as usual.
            if applicationPendingItems.hasPendingItems {
                burstLimitReached(in: &eventContext)
            }
            return
        }
        // Seal the whole burst together once it is built, rather than packet by packet. Callers that run
        // while `recovery` is borrowed seal inline instead, because a failure there could not close the connection.
        var sealBatch = DeferredSealBatch(isEnabled: batchSeals)
        swap(&sealBatch.packets, &deferredSealPackets)
        while applicationPendingItems.hasPendingItems {
            guard
                buildSinglePacketForKeyState(
                    keyState,
                    pendingItems: &applicationPendingItems,
                    sentPackets: &sentPackets,
                    on: &path,
                    ignoreCongestionWindow: ignoreCongestionWindow,
                    availableCongestionWindow: &availableCongestionWindow,
                    totalSendBytes: &totalSendBytes,
                    retransmission: retransmission,
                    datagramBatch: &datagramBatch,
                    protector: &protector,
                    stats: &stats,
                    ecn: &ecn,
                    totalTxBytes: &totalTxBytes,
                    totalTxPackets: &totalTxPackets,
                    sealBatch: &sealBatch,
                    in: &eventContext
                )
            else {
                break
            }

            if !ignoreCongestionWindow && totalSendBytes >= availableCongestionWindow {
                break
            }

            var shouldEndBurst = false
            packetBurst += 1
            packetBurstTotal += 1

            if packetBurstTotal >= burstLimit {
                // The maximum total packet count has been reached
                shouldEndBurst = true
            } else if packetBurst >= Constants.packetBurstCount {
                // The packet burst count has been reached, check the time
                //
                // Deliberately the context's clock rather than `self.now`: under a batch `self.now` is
                // pinned, and `startSendingTimestamp` came from it, so comparing the two would
                // always give zero and the cap could never be reached.
                if startSendingTimestamp.duration(to: context.now)
                    >= Constants.maxPacketBurstDuration
                {
                    // The maximum burst time has been reached
                    shouldEndBurst = true
                } else {
                    // Reset the local burst count and continue
                    packetBurst = 0
                    if datagramBatch.isEmpty {
                        // If sending packet bursts and the original batch of prefetched datagrams is empty, fetch a new batch
                        datagramBatch = buildOutboundFrameBatch(
                            path: &path,
                            availableCongestionWindow: (availableCongestionWindow - totalSendBytes),
                            applicationPendingItems: &applicationPendingItems,
                            in: &eventContext
                        )
                    }
                }
            }
            // If we've exceeded the send burst limit, trigger an async before servicing more data
            if shouldEndBurst {
                log.datapath("Burst limit application data")
                applicationPendingItems.rotateFirstStreamToService()
                burstLimitReached(in: &eventContext)
                break
            }
        }
        if !flushDeferredSeals(&sealBatch, protector: &protector, path: &path) {
            sealFailed = true
        }
        swap(&sealBatch.packets, &deferredSealPackets)
    }

    // Used to send only application data
    private func sendApplicationFrames(
        path: inout QUICPath,
        ignoreCongestionWindow: Bool = false,
        retransmission: Bool = false,
        sentPackets: inout NetworkUniqueDeque<SentPacketRecord>,
        applicationPendingItems: inout PendingItems,
        batchSeals: Bool,
        sealFailed: inout Bool,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        // Handle the case of having additional paths at the very beginning of the connection.
        if path.mss == 0 {
            setInitialMSS(on: &path)
        }

        defer {
            synchronizeStats()
        }

        var drop = false
        guard canSendFrames(on: &path, drop: &drop) else {
            return drop
        }

        var totalSendBytes: UInt64 = 0
        // Ignoring is equivalent to an infinite window
        var availableCongestionWindow = UInt64.max
        if !ignoreCongestionWindow {
            availableCongestionWindow = path.congestionControlAvailableCongestionWindow
        }

        let startSendingTimestamp = self.now
        var totalTxBytes: Int = 0
        var totalTxPackets: Int = 0

        var datagramBatch = prepareApplicationDatagramBatch(
            path: &path,
            availableCongestionWindow: availableCongestionWindow,
            totalSendBytes: totalSendBytes,
            startSendingTimestamp: startSendingTimestamp,
            applicationPendingItems: &applicationPendingItems,
            in: &eventContext
        )

        defer {
            if !datagramBatch.isEmpty {
                datagramBatch.finalizeAllFramesAsFailed()
            }
        }

        // keyState can only be .phase0 or .phase1 here: initial keys are discarded and the
        // handshake is confirmed, so .earlyData is no longer possible.
        let packetKeyState: PacketKeyState = self.keyState == .phase1 ? .phase1 : .phase0

        runApplicationBurstLoop(
            keyState: packetKeyState,
            path: &path,
            ignoreCongestionWindow: ignoreCongestionWindow,
            probeBurstLimit: Constants.maxProbeBurstCount,
            retransmission: retransmission,
            startSendingTimestamp: startSendingTimestamp,
            availableCongestionWindow: &availableCongestionWindow,
            totalSendBytes: &totalSendBytes,
            datagramBatch: &datagramBatch,
            sentPackets: &sentPackets,
            protector: &protector,
            stats: &stats,
            ecn: &ecn,
            applicationPendingItems: &applicationPendingItems,
            totalTxBytes: &totalTxBytes,
            totalTxPackets: &totalTxPackets,
            batchSeals: batchSeals,
            sealFailed: &sealFailed,
            in: &eventContext
        )
        recordTxPackets(
            totalTxBytes: totalTxBytes,
            totalPackets: totalTxPackets,
            pathStatistics: &path.pathStatistics,
            connectionStatistics: &stats
        )
        sendOutboundFrames(on: &path, adoptingStorageOf: &datagramBatch, in: &eventContext)
        return true
    }

    // Don't use directly, use above sendFrames*()
    private func sendFramesInternal(
        path: inout QUICPath,
        ignoreCongestionWindow: Bool = false,
        retransmission: Bool = false,
        sentPackets: inout NetworkUniqueDeque<SentPacketRecord>,
        initialPendingItems: inout PendingItems,
        handshakePendingItems: inout PendingItems,
        applicationPendingItems: inout PendingItems,
        discardInitialRecoveryState: inout Bool,
        batchSeals: Bool,
        sealFailed: inout Bool,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        // Handle the case of having additional paths at the very beginning of the connection.
        if path.mss == 0 {
            setInitialMSS(on: &path)
        }

        var drop = false
        guard canSendFrames(on: &path, drop: &drop) else {
            return drop
        }

        // Initial, Handshake and single-path packets are sealed as they are built.
        var sealBatch = DeferredSealBatch(isEnabled: false)
        var totalSendBytes: UInt64 = 0
        var totalTxBytes: Int = 0
        var totalTxPackets: Int = 0
        // Ignoring is equivalent to an infinite window
        var availableCongestionWindow = UInt64.max
        if !ignoreCongestionWindow {
            availableCongestionWindow = path.congestionControlAvailableCongestionWindow
        }

        let startSendingTimestamp = self.now
        if path.pathIdentifier != currentPathID {
            // If the isn't current, send only items for the path
            guard path.hasPendingItems(now: startSendingTimestamp) else {
                return false
            }
            // RFC 9000 - Address Validation: the anti-amplification limit for an unvalidated
            // path is enforced when the packet is sized in buildSinglePacketForKeyState. Check
            // it here too, before pending items are built, so a PATH_CHALLENGE or PATH_RESPONSE
            // that cannot be sent yet stays pending instead of being consumed and lost.
            let amplificationBudget = remainingAmplificationBudget(on: path, isServer: isServer)
            if let budget = amplificationBudget {
                let smallPacketSize = Packet.shortPacketSize(
                    destinationConnectionIDLength: path.dcid?.length ?? 0,
                    tagSize: Int(protector.getTagSize(for: self.keyState)),
                    payloadLength: FramePathChallenge.encodedLength
                )
                if budget < smallPacketSize {
                    log.error("Path is limited by anti-amplification, insufficient budget for minimum packet")
                    return false
                }
            }
            var pendingItems = PendingItems(
                packetNumberSpace: PacketNumberSpace.fromKeyState(keyState: keyState)
            )
            path.addPendingItems(&pendingItems, now: startSendingTimestamp, in: &eventContext)
            var datagramBatch = FrameArray()
            let success = buildSinglePacketForKeyState(
                self.keyState,
                pendingItems: &pendingItems,
                sentPackets: &sentPackets,
                on: &path,
                ignoreCongestionWindow: ignoreCongestionWindow,
                availableCongestionWindow: &availableCongestionWindow,
                totalSendBytes: &totalSendBytes,
                retransmission: retransmission,
                datagramBatch: &datagramBatch,
                protector: &protector,
                stats: &stats,
                ecn: &ecn,
                totalTxBytes: &totalTxBytes,
                totalTxPackets: &totalTxPackets,
                amplificationBudget: amplificationBudget,
                sealBatch: &sealBatch,
                in: &eventContext
            )
            recordTxPackets(
                totalTxBytes: totalTxBytes,
                totalPackets: totalTxPackets,
                pathStatistics: &path.pathStatistics,
                connectionStatistics: &stats
            )
            sendOutboundFrames(on: &path, in: &eventContext)
            return success
        }

        // Make sure there is something to send, do not allocate empty frame arrays if we do not have to.
        guard
            initialPendingItems.hasPendingItems || handshakePendingItems.hasPendingItems
                || applicationPendingItems.hasPendingItems
        else {
            return false
        }

        var datagramBatch = prepareApplicationDatagramBatch(
            path: &path,
            availableCongestionWindow: availableCongestionWindow,
            totalSendBytes: totalSendBytes,
            startSendingTimestamp: startSendingTimestamp,
            applicationPendingItems: &applicationPendingItems,
            in: &eventContext
        )

        defer {
            if !datagramBatch.isEmpty {
                datagramBatch.finalizeAllFramesAsFailed()
            }
        }

        // A probe sends `maxProbeBurstCount` datagrams in total, however many packet number spaces have
        // something to send; the application burst loop gets what the Initial and Handshake spaces leave.
        var probeDatagramsRemaining = Constants.maxProbeBurstCount

        if !initialKeysDiscarded {
            while initialPendingItems.hasPendingItems {
                if initialKeysDiscarded {
                    initialPendingItems.flush()
                    break
                }

                guard
                    buildSinglePacketForKeyState(
                        .initial,
                        pendingItems: &initialPendingItems,
                        sentPackets: &sentPackets,
                        on: &path,
                        ignoreCongestionWindow: ignoreCongestionWindow,
                        availableCongestionWindow: &availableCongestionWindow,
                        totalSendBytes: &totalSendBytes,
                        retransmission: retransmission,
                        datagramBatch: &datagramBatch,
                        protector: &protector,
                        stats: &stats,
                        ecn: &ecn,
                        totalTxBytes: &totalTxBytes,
                        totalTxPackets: &totalTxPackets,
                        sealBatch: &sealBatch,
                        in: &eventContext
                    )
                else {
                    break
                }
                if !ignoreCongestionWindow && totalSendBytes >= availableCongestionWindow {
                    break
                }
                if ignoreCongestionWindow {
                    probeDatagramsRemaining -= 1
                    if probeDatagramsRemaining == 0 {
                        break
                    }
                }
            }
        }

        while handshakePendingItems.hasPendingItems {
            if isHandshakeConfirmed {
                handshakePendingItems.flush()
                break
            }

            // A client discards its Initial keys only when it sends a Handshake packet, so a spent probe
            // budget must stop here, before the discard flushes Initial items that were never sent.
            if ignoreCongestionWindow && probeDatagramsRemaining == 0 {
                break
            }

            // Discard keys first to make sure we have room in congestion control
            if !isServer && !initialKeysDiscarded {
                discardInitialRecoveryState = true
                discardKeys(keyState: .initial, pendingItems: &initialPendingItems, discardRecoveryState: false)
                initialKeysDiscarded = true
            }

            guard
                buildSinglePacketForKeyState(
                    .handshake,
                    pendingItems: &handshakePendingItems,
                    sentPackets: &sentPackets,
                    on: &path,
                    ignoreCongestionWindow: ignoreCongestionWindow,
                    availableCongestionWindow: &availableCongestionWindow,
                    totalSendBytes: &totalSendBytes,
                    retransmission: retransmission,
                    datagramBatch: &datagramBatch,
                    protector: &protector,
                    stats: &stats,
                    ecn: &ecn,
                    totalTxBytes: &totalTxBytes,
                    totalTxPackets: &totalTxPackets,
                    sealBatch: &sealBatch,
                    in: &eventContext
                )
            else {
                break
            }
            if !ignoreCongestionWindow && totalSendBytes >= availableCongestionWindow {
                break
            }
            if ignoreCongestionWindow {
                probeDatagramsRemaining -= 1
            }
        }

        let applicationKeyState: PacketKeyState
        if self.keyState == .initial {
            applicationKeyState = .earlyData
        } else if self.keyState == .phase1 {
            applicationKeyState = .phase1
        } else {
            applicationKeyState = .phase0
        }

        runApplicationBurstLoop(
            keyState: applicationKeyState,
            path: &path,
            ignoreCongestionWindow: ignoreCongestionWindow,
            probeBurstLimit: probeDatagramsRemaining,
            retransmission: retransmission,
            startSendingTimestamp: startSendingTimestamp,
            availableCongestionWindow: &availableCongestionWindow,
            totalSendBytes: &totalSendBytes,
            datagramBatch: &datagramBatch,
            sentPackets: &sentPackets,
            protector: &protector,
            stats: &stats,
            ecn: &ecn,
            applicationPendingItems: &applicationPendingItems,
            totalTxBytes: &totalTxBytes,
            totalTxPackets: &totalTxPackets,
            batchSeals: batchSeals,
            sealFailed: &sealFailed,
            in: &eventContext
        )
        recordTxPackets(
            totalTxBytes: totalTxBytes,
            totalPackets: totalTxPackets,
            pathStatistics: &path.pathStatistics,
            connectionStatistics: &stats
        )
        sendOutboundFrames(on: &path, adoptingStorageOf: &datagramBatch, in: &eventContext)
        return true
    }

    private func buildSinglePacketForKeyState(
        _ keyState: PacketKeyState,
        pendingItems: inout PendingItems,
        sentPackets: inout NetworkUniqueDeque<SentPacketRecord>,
        on path: inout QUICPath,
        ignoreCongestionWindow: Bool,
        availableCongestionWindow: inout UInt64,
        totalSendBytes: inout UInt64,
        retransmission: Bool,
        datagramBatch: inout FrameArray,
        protector: inout Protector,
        stats: inout Statistics,
        ecn: inout ECN,
        totalTxBytes: inout Int,
        totalTxPackets: inout Int,
        amplificationBudget: Int? = nil,
        sealBatch: inout DeferredSealBatch,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {

        let packetNumberSpace = pendingItems.packetNumberSpace
        let pacingActive = isPacing(on: path)
        let isServer = isServer
        let testSendingShortPackets = testSendingShortPackets
        // Coalescing several packets into one frame needs each sealed before the next is built.
        let deferSeal = sealBatch.isEnabled && !testSendingShortPackets

        // Server must not send more than 3x the number of bytes received, until
        // the client's address has been validated by receiving a handshake
        // packet. To enforce this constraint limit the congestion window to not send more 3x received.
        if isServer, !receivedHandshakePacket {
            let budget = Self.antiAmplificationBudget(receivedBytes: stats[.rxBytes], sentBytes: stats[.txBytes])
            availableCongestionWindow = UInt64(budget)
            log.debug(
                "Setting available congestion window: \(availableCongestionWindow) until the client is validated"
            )
        }
        guard availableCongestionWindow > 0 || pendingItems.hasNonInFlightEligiblePendingItems
        else {
            log.datapath("Path is congestion controlled")
            return false
        }

        if keyState == .initial, pendingItems.padsInitialPacket(isServer: isServer) {
            // Padded Initial packets fill the datagram, only allow if the congestion window has room
            guard availableCongestionWindow >= path.mss else {
                log.datapath("Path is congestion controlled, cannot fit a full initial packet")
                return false
            }
        }

        guard protector.sealKeyReady(for: keyState) else {
            return false
        }

        var largestAcked = largestAckedPacketNumber(space: packetNumberSpace)
        largestAcked = largestAcked.value == Int.max ? PacketNumber.none : largestAcked

        let space = PacketNumberSpace.fromKeyState(keyState: keyState)
        let tagSize = protector.getTagSize(for: keyState)

        if pacingActive {
            let now = self.now
            let lastAckElicitingPacketSentTimestamp = lastAckElicitingPacketSentTimestamp
            // lastAckElicitingPacketSentTimestamp can be in the future for kernel packet pacing.
            if lastAckElicitingPacketSentTimestamp != .zero && now > lastAckElicitingPacketSentTimestamp {
                let idleTime = lastAckElicitingPacketSentTimestamp.duration(to: now)
                if state == .connected && idleTime > Constants.congestionWindowNonvalidatedPeriod {
                    // We have been idle for 3 minutes
                    path.idleTimeoutCongestionControl()
                    // The pacer restarts from its startup rate along with the window
                    if path.pacer.enabled {
                        path.resetPacer()
                    }
                }
            }
        }

        // Rebuild a queued ACK frame if ack-eliciting packets arrived since it
        // was built, so that it covers them and carries an up to date ACK delay.
        if ack.ackRequiresAssembly(packetNumberSpace: packetNumberSpace) {
            func scheduleAckFrame(
                packetNumberSpace: PacketNumberSpace,
                ackFrame: consuming QUICFrame,
                sendPing: Bool
            ) {
                if packetNumberSpace == pendingItems.packetNumberSpace {
                    pendingItems.setAckFrame(ackFrame, ping: sendPing)
                }
            }
            let receivedIPECNCounter = ecn.counters[packetNumberSpace].rxECNPackets
            let _ = ack.assemble(
                for: packetNumberSpace,
                isAckSet: false,  // replace any queued ACK frame
                setAckFrame: scheduleAckFrame,
                ecnCounter: receivedIPECNCounter,
                now: self.now
            )
        }
        #if !NETWORK_EMBEDDED
        let packetPadding: TrafficAnalysisDefenses.Padding?
        if trafficAnalysis.isPaddingEnabled {
            packetPadding = trafficAnalysis.padding(
                for: packetNumberSpace,
                isPMTUDProbe: pendingItems.pmtudProbeMSS != nil,
                isUnvalidatedServer: isServer && !receivedHandshakePacket
            )
        } else {
            packetPadding = nil
        }
        pendingItems.trafficAnalysisPadding = packetPadding
        // Cleared on return so that later packets do not inherit it.
        defer { pendingItems.trafficAnalysisPadding = nil }
        // Read once, not for each packet below.
        let isChaffEnabled = trafficAnalysis.isChaffEnabled
        #endif

        // Request a full size frame, up to the available congestion window,
        // to be able to greedy fill without pre-calculating size
        let requestedFrameLength: Int
        var requestedLength: Int
        if let probeMSS = pendingItems.pmtudProbeMSS {
            requestedLength = probeMSS
        } else if pendingItems.isAckOnly,
            !Packet.requiresLongHeader(keyState: keyState),
            let dcid = path.dcid
        {
            // For common case of ACK-only packets, calculate the small size required
            // Add buffer for packet number length
            requestedLength =
                (Packet.shortHeaderBaseSize + Int(tagSize) + dcid.length + pendingItems.ackFrameLength + 4)
        } else {
            requestedLength = path.mss
        }

        // NOTE: This should only run in cases where the path is not validated
        if let amplificationBudget = amplificationBudget
            ?? currentPathAmplificationBudget(on: path, alreadySent: totalTxBytes)
        {
            guard amplificationBudget > 0 else {
                log.error("Path is limited by anti-amplification, nothing left to send")
                return false
            }
            requestedLength = min(requestedLength, amplificationBudget)
        }
        requestedFrameLength = requestedLength

        var outFrame: Frame
        if let batchFrame = datagramBatch.popFirst() {
            // If there are frames in the pool, prefer those first
            outFrame = batchFrame
        } else {
            guard
                var outFrames = try? path.lower.invokeGetDatagramsToSend(
                    maximumDatagramCount: 1,
                    minimumDatagramSize: requestedFrameLength,
                    for: path.identifier,
                    in: &eventContext
                ),
                let newFrame = outFrames.popFirst()
            else {
                // Note: handleOutboundRoomAvailableEvent will restart sending
                log.debug("QUIC path failed to get a frame")
                return false
            }
            outFrame = newFrame
        }

        let frameLength = outFrame.unclaimedLength
        if frameLength > requestedFrameLength {
            _ = outFrame.collapse(to: requestedFrameLength)
        }

        var totalBytesWrittenInFrame = 0
        repeat {
            let newPacketNumber = protector.getPacketNumber(for: space)

            var packet: Packet
            var sentPacketRecord = SentPacketRecord()

            do throws(QUICError) {
                packet = try Packet.build(
                    into: &outFrame,
                    number: newPacketNumber,
                    lastAcked: largestAcked,
                    keyState: keyState,
                    path: path,
                    tagSize: tagSize,
                    pendingItems: &pendingItems,
                    sentPacketRecord: &sentPacketRecord,
                    connection: self,
                    availableCongestionWindow: availableCongestionWindow,
                    token: initialToken,
                    stats: &stats,
                    version: currentVersion,
                    isServer: isServer,
                    testSendingShortPackets: testSendingShortPackets
                )
            } catch {
                if totalBytesWrittenInFrame > 0 {
                    log.debug("Not writing second packet into frame")
                    break
                }
                self.log.error(
                    "Failed to build packet: \(error.info.description), code \(error.info.code)"
                )
                outFrame.finalize(success: false)
                return false
            }

            let isInFlightEligible = sentPacketRecord.isInFlightEligible
            outFrame.ecnFlag = ECN.outgoingIPCodepoint(
                ecn: ecn,
                ecnState: &path.ecnState,
                stats: &stats,
                packet: &sentPacketRecord
            )
            if sentPacketRecord.ectMarked {
                stats.increment(.ecnCapablePacketsSent)
            }

            // Record the largest connection ID sent.
            // This is checked in processRetireConnectionIDFrame.
            if sentPacketRecord.transmittedItems.newConnectionID,
                let newConnectionIDs = sentPacketRecord.transmittedItems.newConnectionIDs
            {
                for newConnectionID in newConnectionIDs {
                    let sequence = newConnectionID.sequence
                    if sequence > largestSentLocalCIDSequenceNumber {
                        largestSentLocalCIDSequenceNumber = sequence
                    }
                }
            }

            // Claim off any extra bytes at the end to make sure the protector
            // has only a complete packet to work with
            let totalPacketLength = packet.totalLength
            let totalUnclaimed = outFrame.unclaimedLength
            let unclaimedAfterPacket =
                (totalUnclaimed > totalPacketLength) ? (totalUnclaimed - totalPacketLength) : 0
            if deferSeal {
                // The frame is sealed later, so trim it to the packet now.
                if unclaimedAfterPacket > 0 {
                    guard outFrame.collapse(to: totalPacketLength) else {
                        self.log.error("Failed to collapse frame to \(totalPacketLength) bytes")
                        outFrame.finalize(success: false)
                        return false
                    }
                }
            } else if unclaimedAfterPacket > 0 {
                guard outFrame.claim(fromStart: 0, fromEnd: unclaimedAfterPacket) else {
                    self.log.error(
                        "Failed to claim \(unclaimedAfterPacket) bytes from end of frame"
                    )
                    outFrame.finalize(success: false)
                    return false
                }
            }

            if pacingActive {
                var sendTimeContinuous: NetworkClock.Instant = .zero
                var sendTimeAbsolute: NetworkClock.Instant = .zero
                path.pacedSendTime(
                    packetLength: UInt16(truncatingIfNeeded: totalPacketLength),
                    sendTimeAbsolute: &sendTimeAbsolute,
                    sendTimeContinuous: &sendTimeContinuous
                )
                if sendTimeAbsolute >= .zero {
                    outFrame.departureTime = sendTimeAbsolute
                    stats.increment(.txDepartureTimestamp)
                    sentPacketRecord.pacedSendTime = sendTimeContinuous
                }
                if sentPacketRecord.isAckEliciting {
                    lastAckElicitingPacketSentTimestamp = sendTimeContinuous
                }
            }
            totalTxBytes += Int(totalPacketLength)
            totalTxPackets += 1

            if deferSeal {
                // Sealed with the rest of the burst; take the packet number now so the next packet gets its own.
                protector.reservePacketNumber(after: packet)
                totalBytesWrittenInFrame += totalPacketLength
            } else {
                // Seal packet, incidentally this also effectively takes the packet number!
                do throws(QUICError) {
                    try protector.seal(&packet, frame: &outFrame)
                } catch {
                    self.log.error(
                        "Failed to seal packet: \(error.info.description), code \(error.info.code)"
                    )
                    outFrame.finalize(success: false)
                    return false
                }

                if unclaimedAfterPacket > 0 {
                    guard outFrame.unclaim(fromStart: 0, fromEnd: unclaimedAfterPacket) else {
                        self.log.error(
                            "Failed to unclaim \(unclaimedAfterPacket) bytes from end of frame"
                        )
                        outFrame.finalize(success: false)
                        return false
                    }
                }

                // Claim the total packet length, and update the total written bytes
                totalBytesWrittenInFrame += totalPacketLength
                guard outFrame.claim(fromStart: totalPacketLength) else {
                    self.log.error("Failed to claim \(totalPacketLength) bytes from start of frame")
                    outFrame.finalize(success: false)
                    return false
                }

            }

            let longHeader = packet.longHeader
            sentPacketRecord.sentPath = path.pathIdentifier
            log(packet: packet)
            if deferSeal {
                sealBatch.packets.append(packet)
            }

            // Tell the path about the packet now, while it is in hand. Recovery records the packet later and
            // does not look the path up again.
            let sentLength = sentPacketRecord.totalLength
            if sentLength > path.minimumMSS, sentLength <= path.mss {
                sentPacketRecord.largerPacket = true
            }
            if isInFlightEligible {
                path.congestionControlPacketsSent(bytesSent: sentLength, qlog: qLog)
            }

            // Read before the record is consumed.
            let carriesAck = sentPacketRecord.transmittedItems.ackFrame != nil
            #if !NETWORK_EMBEDDED
            let carriesChaff = isChaffEnabled && sentPacketRecord.transmittedItems.isChaff
            #endif
            sentPackets.append(sentPacketRecord)
            // Account for the ACK here, where it is known to be sent, rather
            // than when it is built: an ACK can be built and then held back,
            // or built here and bundled with other frames.
            if carriesAck {
                ack.sent(self.now)
            }

            #if !NETWORK_EMBEDDED
            if isChaffEnabled, packetNumberSpace == .applicationData,
                let delay = trafficAnalysis.notePacketSent(
                    isActivity: pendingItems.wroteNonPingAckElicitingFrame,
                    carriesChaff: carriesChaff,
                    now: self.now
                ),
                let chaffTimerID = trafficAnalysis.chaffTimerID
            {
                timer.reschedule(identifier: chaffTimerID, fromNow: delay, timerNow: self.now, in: &eventContext)
            }
            #endif

            if isInFlightEligible {
                totalSendBytes += UInt64(totalPacketLength)
            }
            if !ignoreCongestionWindow && totalSendBytes >= availableCongestionWindow {
                self.log.datapath(
                    "Total bytes sent has met the congestion window limit, total bytes \(totalSendBytes) >= congestion window \(availableCongestionWindow)"
                )
                break
            }

            if !testSendingShortPackets {
                break
            }

            // Any short header packet must be the last packet in the frame
            if !longHeader {
                break
            }

            // No room left for another packet!
            let remainingBytes = outFrame.unclaimedLength
            if remainingBytes == 0 {
                break
            }

            // Stop once nothing is left to send. Padding goes in the packet that needs it, never in a
            // packet of its own.
            if !pendingItems.hasPendingItems {
                break
            }
        } while testSendingShortPackets

        if deferSeal {
            // Queued now, sealed in place when the burst ends
            QUICSignpost.outbound(id: signpostID, length: totalBytesWrittenInFrame)
            path.enqueueOutboundDatagram(outFrame)
            return true
        }

        // We may not have used the entire frame with packets. If not, collapse
        // the frame down and unclaim all written bytes
        outFrame.collapse()
        guard outFrame.unclaim(fromStart: totalBytesWrittenInFrame) else {
            self.log.error("Failed to unclaim frame")
            outFrame.finalize(success: false)
            return false
        }

        QUICSignpost.outbound(id: signpostID, length: totalBytesWrittenInFrame)
        path.enqueueOutboundDatagram(outFrame)
        return true
    }

    func recordTxPackets(
        totalTxBytes: Int,
        totalPackets: Int,
        pathStatistics: inout Statistics,
        connectionStatistics: inout Statistics
    ) {
        connectionStatistics.increment(.txBytes, by: totalTxBytes)
        connectionStatistics.increment(.txPackets, by: totalPackets)
        pathStatistics.increment(.txPackets, by: totalPackets)
        pathStatistics.increment(.txBytes, by: totalTxBytes)
    }

    func retransmitPacket(
        _ packet: borrowing SentPacketRecord,
        discardInitialRecoveryState: inout Bool,
        in eventContext: inout NetworkContext.EventContext
    ) -> NetworkUniqueDeque<SentPacketRecord> {
        if let pmtudProbeMSS = packet.transmittedItems.pmtudProbeMSS {
            _ = withPathWorkFromRecovery(packet.sentPath) { (path: inout QUICPath) in
                guard path.pmtudIsEnabled else { return }
                path.withPMTUDState { (state: inout PMTUDState, path: inout QUICPath) in
                    state.probeLost(
                        on: &path,
                        packetLen: pmtudProbeMSS,
                        packetNumber: packet.number,
                        in: &eventContext
                    )
                }
            }
        }

        if !packet.transmittedItems.hasRetransmissibleItems {
            log.datapath("Not retransmitting \(packet.number), ignoring")
            return .init()
        }

        log.datapath("Packet \(packet.number) lost, adding to pending items")
        // Merge the retransmitted data with existing pendingItems
        withPendingItems(for: packet.numberSpace) {
            $0.copyForRetransmission(from: packet.transmittedItems, connection: self)
        }

        // Trigger sending packets.
        guard let currentPathID else {
            return .init()
        }
        return withPathWorkFromRecovery(currentPathID) {
            (path: inout QUICPath) -> NetworkUniqueDeque<SentPacketRecord> in
            sendFramesFromRecovery(
                on: &path,
                discardInitialRecoveryState: &discardInitialRecoveryState,
                in: &eventContext
            )
        } ?? .init()
    }

    func retransmitOnePacketForced(
        packet: borrowing SentPacketRecord,
        path: inout QUICPath,
        discardInitialRecoveryState: inout Bool,
        in eventContext: inout NetworkContext.EventContext
    ) -> NetworkUniqueDeque<SentPacketRecord> {
        if !packet.transmittedItems.hasRetransmissibleItems {
            log.datapath("Not retransmitting \(packet.number), moving to next")
            return .init()
        }
        // Merge the retransmitted data with existing pendingItems
        withPendingItems(for: packet.numberSpace) {
            $0.copyForRetransmission(from: packet.transmittedItems, connection: self)
        }

        log.datapath("Packet \(packet.number) lost, sending new packet")
        return sendFramesFromRecovery(
            on: &path,
            ignoreCongestionWindow: true,
            retransmission: true,
            discardInitialRecoveryState: &discardInitialRecoveryState,
            in: &eventContext
        )
    }

    private func log(packet: borrowing Packet, coalesced: Bool = false) {
        #if !NETWORK_EMBEDDED
        if Logger.swiftNetworkDatapathLoggingEnabled {
            let now = self.now
            var delta: NetworkDuration = .milliseconds(0)
            if lastShorthandTimestamp != .zero {
                delta = lastShorthandTimestamp.duration(to: now)
            }
            let arrow = "→ "
            let entry = ShorthandPacket(packet: packet, delta: delta)
            log.datapath(entry.description)
            if let shorthandFrames = packet.shorthandFrames {
                for shorthandFrame in shorthandFrames {
                    log.datapath(arrow + shorthandFrame.description)
                }
            }
            lastShorthandTimestamp = now
        }
        // Support for qlog
        #if QlogOutput
        if let qLog {
            qLog.packetSent(packet, ackDelayExponent: ack.localDelayExponent, timestamp: self.now)
        }
        #endif
        #endif
        // packet.shorthandFrames is not set for outbound packets.
    }

    private func log(parsedPacket: borrowing PacketParser.ParsedPacket, coalesced: Bool = false) {
        #if !NETWORK_EMBEDDED
        if Logger.swiftNetworkDatapathLoggingEnabled {
            let now = self.now
            var delta: NetworkDuration = .milliseconds(0)
            if lastShorthandTimestamp != .zero {
                delta = lastShorthandTimestamp.duration(to: now)
            }
            let arrow = "← "
            let entry = ShorthandPacket(parsedPacket: parsedPacket, delta: delta)
            log.datapath(entry.description)
            switch parsedPacket {
            case .protected(let packet):
                if let shorthandFrames = packet.shorthandFrames {
                    for shorthandFrame in shorthandFrames {
                        log.datapath(arrow + shorthandFrame.description)
                    }
                }
            default:
                break
            }
            lastShorthandTimestamp = now
        }
        // Support for qlog
        #if QlogOutput
        if let qLog {
            qLog.packetReceived(
                parsedPacket,
                coalesced: coalesced,
                ackDelayExponent: ack.remoteDelayExponent,
                timestamp: self.now
            )
        }
        #endif
        #endif
    }

    private func processOutbound(
        frame: consuming Frame,
        stream: inout Flow,
        isLast: Bool
    ) {
        if !isServer, state == .idle {
            markInitialSent()
        }

        if frame.unclaimedLength > Constants.streamDataMaxSize {
            rejectOversizedOutbound(frame: frame)
            return
        }

        stream.addStreamData(frame: frame, isLast: isLast, connection: self)
    }

    // Only the first write on a client connection takes this, so it is kept out of line to
    // keep the state transition logging out of processOutbound.
    @inline(never)
    private func markInitialSent() {
        state = .initialSent
    }

    @inline(never)
    private func rejectOversizedOutbound(frame: consuming Frame) {
        log.error("Stream data length is too large")
        frame.finalize(success: false)
    }

    internal func handleStopRead(for stream: inout Flow) {
        if stream.readClosed {
            // Already handled
            return
        }
        stream.log.debug("Read closed")
        if stream.pendingStart {
            if stream.unidirectional {
                self.unidirectionalStreams.removePending(&stream)
            } else {
                self.bidirectionalStreams.removePending(&stream)
            }
        }

        if stream.receiveState == .receive && !state.isTerminal {
            sendStopSending(stream: &stream)
            stream.stopSendRequested = true

            // Create a zombie stream so that we can release
            // resources while we wait for the RESET_STREAM.
            let lastOffset = stream.receive.reassemblyQueue.lastOffset
            let lastSize = lastOffset == 0 ? 0 : lastOffset + 1
            // Using streamID! is safe because a stream cannot not be in receive
            // state without a streamID
            zombieStreamList.append(
                logIDString: stream.log.logPrefix,
                streamID: stream.streamID!,
                lastSize: UInt64(lastSize),
                localMaxStreamData: stream.flowControlState.inboundMaxData
            )

            // The application has given up on reading, so any bytes still
            // buffered are discarded here. Return the receive-window credit they
            // consumed; the zombie's final-size handling covers only the bytes
            // still in flight beyond what we have already received.
            stream.discardUnreadInboundBytes(connection: self)

            // Do we delete this 'stream' somehow, now that it's a zombie?
            // Once it's got no more references it will automatically taken care of
            // with ARC. It may have references in pendingStartStreams (removed above)
            // or one of the QUICStreamLists or the knownFlows[] or clientState, all
            // of which are (must be) taken care of elsewhere.
        }
    }

    internal func handleStopWrite(
        for stream: inout Flow
    ) -> Bool {
        var closeWrite = true

        stream.log.debug("Write closed for stream")
        if stream.pendingStart {
            if stream.unidirectional {
                unidirectionalStreams.removePending(&stream)
            } else {
                bidirectionalStreams.removePending(&stream)
            }
        }

        if !state.isTerminal {
            // A clean close (no application error) is a FIN, regardless of whether
            // any data was sent. A send side still in `.ready` (nothing ever sent)
            // advances to `.send` so the servicing path emits a zero-length STREAM
            // frame with the FIN bit set (RFC 9000 §3.1 / §19.8). Only send
            // RESET_STREAM when an application error is set (e.g. a received
            // STOP_SENDING) or a partially buffered stream is aborted.
            if stream.outboundApplicationError == nil
                && (stream.sendState == .send || stream.sendState == .ready)
            {
                if stream.sendState == .ready {
                    stream.sendState = .send
                    // Keep the write side open until the zero-length FIN has been
                    // serviced (and ACKed); closing now would drop the queued FIN.
                    closeWrite = false
                }
                markStreamFinished(stream: &stream)
            } else if stream.sendState == .ready
                || (stream.sendState == .send && !stream.send.buffer.hasLast
                    && stream.outboundApplicationError != nil)
            {
                // Drop all the pending data.
                stream.emptyPendingData(connection: self)
                sendResetStream(stream: &stream)
                // Wait until RESET_STREAM is ACKed before closing this
                // stream.
                closeWrite = false
            }

            if stream.hasMoreSendDataToService {
                stream.log.debug(
                    "Send stream data queue is not empty, deferring close"
                )
                closeWrite = false
            }
        }

        return closeWrite
    }

    // return value indicates if processing should continue. False = stop processing and drop frame
    private func preDecryption(
        frame: inout Frame,
        pathID: MultiplexingPathIdentifier,
        packet: borrowing Packet,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        // N.B.: versionSent is an acceptable state because
        //       there might be a delay in receiving the INITIAL packet
        //       and the client might retransmit.
        //
        // Only proceed if we are a server, the packet has a long header of type=keyState == .initial,
        // and connection state is idle, retrySent or versionSent
        guard isServer, packet.longHeader, packet.keyState == .initial, state.isAwaitingClientInitial else {
            return false
        }

        // Server does not recognize the incoming packet version
        if packet.version != self.initialVersion {
            self.negotiatedVersion = self.initialVersion
            sendVersionNegotiation(packet: packet, pathID: pathID, in: &eventContext)
            if state != .versionSent {
                state = .versionSent
            }
            return false
        }

        if retryEnabled && state != .retrySent {
            // The server includes a connection ID of its choice in the Source Connection ID field.
            // This value MUST NOT be equal to the Destination Connection ID field of the packet sent by the client.
            let scid: QUICConnectionID
            if let determinedSCID = withPath(pathID, { (path: inout QUICPath) in path.scid }) ?? nil {
                scid = determinedSCID
            } else {
                // If a new SCID is created for the connection then it needs to be stored
                // in the QUICConnectionIDList so that a future inbound packet is recognized.
                scid = QUICConnectionID(8)
                _ = withPath(pathID) { (path: inout QUICPath) in path.setSCID(scid) }
                do {
                    // Remove the old initial CID, and replace
                    _ = localCIDs.retire(sequenceNumber: 0)
                    try localCIDs.insertInitialConnectionID(scid)
                } catch {
                    // Not a fatal error; duplicates are not a problem for the protocol
                    log.error("Error inserting initial local CID: \(error)")
                }
            }
            retrySCID = scid
            var rng = SystemRandomNumberGenerator()
            let token = (0..<Int(Constants.retryTokenMaxLength)).map { _ in
                UInt8.random(in: .min ... .max, using: &rng)
            }
            initialToken = token
            guard let dcid = packet.destinationConnectionID else {
                log.error("Packet does not contain dcid")
                return false
            }
            // Moving to retrySent without having sent a RETRY would drop every later
            // Initial for lacking the token, leaving the client to stall until the idle timeout.
            guard sendRetry(pathID: pathID, inboundPacket: packet, in: &eventContext) else {
                let error = "Failed to send RETRY"
                log.error(error)
                close(with: .internalError, error, sendCloseFrame: false, in: &eventContext)
                return false
            }
            log.notice("New SCID: \(scid)")
            initialDCID = dcid
            log.info("Server setting initial to \(dcid)")
            state = .retrySent
            return false
        }

        // Create the protector with the INITIAL DCID.
        protector = Protector(
            isClient: false,
            destinationCID: packet.destinationConnectionID!,
            logPrefixer: logPrefixer
        )

        return true
    }

    private func failedDecryption(
        _ statelessResetToken: QUICStatelessResetToken?,
        in eventContext: inout NetworkContext.EventContext
    ) {
        guard let statelessResetToken else {
            return
        }
        // RFC 9000 §10.3.1: "An endpoint MUST NOT check for any stateless reset tokens associated
        // with connection IDs it has not used or for connection IDs that have been retired."
        // Retired connection IDs are removed from remoteCIDs, so only unused ones need skipping.
        if remoteCIDs.find(statelessResetToken: statelessResetToken)?.used == true {
            if migration.probingPathCount(self) > 0 {
                self.stats.increment(.statelessResetDuringPathProbe)
            }
            log.info("Received valid stateless reset token")
            self.stats.increment(.statelessResetReceived)
            errorToReport = NetworkError.posix(ECONNRESET)
            // `close` sees this and enters the draining state without sending a CONNECTION_CLOSE.
            receivedStatelessReset = true
            close(in: &eventContext)
        }
    }

    // Returns true if reordering was detected, and hence an ACK should be sent immediately
    private func processReordering(packet: borrowing Packet, ack: inout Ack) -> Bool {
        let largetACKElicitingPN = ack.getLargestAckElicitingPacketNumber(
            packetNumberSpace: packet.numberSpace
        )
        guard largetACKElicitingPN != .none else { return false }
        //
        // In order to assist loss detection at the sender, an endpoint SHOULD
        //   generate and send an ACK frame without delay when it receives an
        // ack- eliciting packet either:
        //   *  when the received packet has a packet number less than another
        //      ack-eliciting packet that has been received, or
        //   *  when the packet has a packet number larger than the highest-
        //      numbered ack-eliciting packet that has been received and there
        // are missing packets between that packet and this packet.
        //
        //   Ignore those rules if the peer asked us to ignore re-ordering.
        //
        if largetACKElicitingPN > packet.number
            || (largetACKElicitingPN < packet.number
                && ack.packetsMissingBetween(
                    packetNumberSpace: packet.numberSpace,
                    packetNumberLow: largetACKElicitingPN,
                    packetNumberHigh: packet.number
                ))
        {
            log.datapath(
                "Reordering/loss detected (received: \(packet.number), largest ack-eliciting: \(largetACKElicitingPN), sending ACK"
            )
            stats.increment(.rxReorderedPackets)
            stats.increment(.rxReorderedBytes, by: Int(packet.totalLength))
            withCurrentPath { path in
                path.pathStatistics.increment(.rxReorderedBytes, by: Int(packet.totalLength))
            }
            return true
        }
        return false
    }

    private func canSendFrames(on path: inout QUICPath, drop: inout Bool) -> Bool {
        guard state != .draining else {
            log.debug("Not sending more frames, in draining state")
            drop = true
            return false
        }
        guard !path.isFlowControlled else {
            log.debug("Path is flow controlled, can't send")
            drop = false
            return false
        }

        // If we are connected, but the path is not in a sendable state, keep
        // waiting.
        if case .connected = state, path.state.isUnusable {
            log.debug("Path is in an unusable state, can't send")
            drop = false
            return false
        }

        return true
    }

    private func closeTLSFlow(in eventContext: inout NetworkContext.EventContext) {
        crypto.stop(in: &eventContext)
    }

    private func logSummary() {
        // TODO: log summary integration
    }

    private func writeQLog(in eventContext: inout NetworkContext.EventContext) {
        #if QlogOutput
        if let qLog {
            guard let configuration = qLog.configuration
            else {
                return
            }
            eventContext.async {
                var flowType: QLogFlowType = .client
                var applicationType = "client"
                if self.isServer {
                    flowType = .server
                    applicationType = "server"
                }
                let title = configuration.logTitle ?? ""
                let connectionID = "C\(self.logIDNumber)"
                var filename = "qlog_\(applicationType)_\(connectionID).qlog"
                if title != "" {
                    filename = "qlog_\(applicationType)_\(title)_\(connectionID).qlog"
                }
                var finalPath: String
                if configuration.logPath.hasSuffix("/") {
                    finalPath = configuration.logPath + filename
                } else {
                    finalPath = configuration.logPath + "/\(filename)"
                }
                qLog.dumpJSONToFile(atPath: finalPath, forFlowType: flowType)
                self.log.info("Wrote qlog file to: \(finalPath)")
            }
        }
        #endif
    }

    func confirmHandshake(in eventContext: inout NetworkContext.EventContext) {
        if isHandshakeConfirmed {
            return
        }

        if !state.isConnected {
            log.fault("Still running the handshake, unable to discard handshake keys")
            return
        }

        discardKeys(keyState: .handshake, ack: &ack, protector: &protector)

        if isServer {
            withPendingItemsForKeyState { $0.handshakeDone = true }
            // If server, send NEW_TOKEN frame to the client after handshake for later connections
            // Note that the frame does not actually send because the newToken variable is nil
            withPendingItemsForKeyState { $0.newToken = true }
        }

        isHandshakeConfirmed = true
        // The client has received our Initial, so it no longer sends to its original DCID
        acceptedOriginalDCID = nil
        log.debug("Handshake keys discarded")
        // Migration is not allowed during the handshake, so it ran on the current path.
        _ = withCurrentPath { (path: inout QUICPath) in path.handshakeValidated() }
        runMigrationStrategyForAllPaths(in: &eventContext)
    }

    func updateSecretForHandshakeLevel() {
        if !isServer && state != .handshake {
            state = .handshake
        }
        if isServer && state.isProcessingClientInitial {
            state = .handshake
        }
    }

    func updateEarlyDataAccepted(_ accepted: Bool, in eventContext: inout NetworkContext.EventContext) {
        // TLS repeats the verdict; discarding the keys again would lose the 1-RTT ACK state
        guard !earlyDataVerdictApplied else { return }
        earlyDataVerdictApplied = true
        discardKeys(keyState: .earlyData, ack: &ack, protector: &protector)
        if accepted {
            earlyDataAccepted = true
        } else {
            if !resendRejectedEarlyDataAutomatically {
                applicationPendingItems.retransmitStreams.removeAll()
                flowControlState.resetSentBytes()
                applyToAllFlows { stream in
                    stream.resetSendStreamData()
                }
                deliverNetworkProtocolEvent(
                    flow: .allFlows,
                    event: .init(quicEvent: .earlyDataRejected),
                    in: &eventContext
                )
            }
        }
    }

    // The TLS handshake has reported that it is complete
    func reportReady(in eventContext: inout NetworkContext.EventContext) {
        // Crypto should already have set this up using setRemoteTransportParameters()
        guard let remoteTransportParameters, !remoteTransportParametersForEarlyData else {
            let error = "Missing peer transport parameters"
            log.error(error)
            close(with: .transportParameterError, error, in: &eventContext)
            return
        }

        applyRemoteTransportParameters(remoteTransportParameters, in: &eventContext)
        // Exit early if we're already closed due to an error
        guard closeError == nil else { return }

        setupFlowControl(remoteTransportParameters: remoteTransportParameters, in: &eventContext)
        // Exit early if we're already closed due to an error
        guard closeError == nil else { return }

        peerUsesZeroLengthCID = (withCurrentPath({ (path: inout QUICPath) -> Int? in path.dcid?.length }) ?? nil) == 0
        if remoteTransportParameters[.disableActiveMigration] != nil {
            log.info("Peer asked us to disable active migration")
            migration.disableActiveMigration()
        } else if !isServer, peerUsesZeroLengthCID {
            log.info("Disabling migration due to zero-length peer CID")
            migration.disableActiveMigration()
        } else {
            migrationSupported = true
        }

        state = .connected
        if let signpostConnectInterval {
            QUICSignpost.connectEnd(signpostConnectInterval)
        }

        handshakeDuration = handshakeStartTime.duration(to: self.now)
        var currentRTT: NetworkDuration = .milliseconds(0)
        if let smoothedRTT = withCurrentPath({ (path: inout QUICPath) in path.rtt.smoothedRTT }) {
            currentRTT = smoothedRTT
            handshakeRTT = currentRTT
        }
        log.notice("QUIC connection established in \(handshakeDuration), RTT \(currentRTT)")

        self.keyState = .phase0

        if isServer {
            confirmHandshake(in: &eventContext)
        }

        logTransportParameters(owner: .remote, transportParameters: remoteTransportParameters)

        // This function should only be called when conn state changed to connected
        // Setup all streams and tell all flows that they are ready
        readyAllOutboundStreams(announcingHandshake: true, in: &eventContext)

        log.notice("Delivering connected")
        deliverConnectedEvent(flow: .allFlows, in: &eventContext)
        stats.increment(.connectionAttempts)

        // Advertise new CIDs to the peer, up to the amount specified by
        // active_connection_id_limit
        announceNewConnectionIDs(in: &eventContext)

        if keepaliveDuration != .zero {
            // Configure a keep alive timer that was set up before we were connected.
            keepaliveConfigure(duration: keepaliveDuration, in: &eventContext)
        }
        #if !NETWORK_EMBEDDED
        chaffStart(in: &eventContext)
        #endif

        // Starting PMTUD sends a probe, so the path is borrowed for work while it starts
        if let currentPathID {
            _ = withPathWork(currentPathID, replayingSendsIn: &eventContext) { (path: inout QUICPath, ctx) in
                path.withPMTUDState { (state: inout PMTUDState, path: inout QUICPath) in
                    state.start(on: &path, in: &ctx)
                }
            }
        }
        configureTimeoutPostHandshake(in: &eventContext)
    }

    // Prepares flow control variables in 0-RTT and after the handshake
    func setupFlowControl(
        remoteTransportParameters: TransportParameters,
        in eventContext: inout NetworkContext.EventContext
    ) {
        let initialRemoteMaxStreamsBidirectional = remoteTransportParameters.intValue(
            .initialMaxStreamsBidirectional
        )
        let initialRemoteMaxStreamsUnidirectional = remoteTransportParameters.intValue(
            .initialMaxStreamsUnidirectional
        )

        if initialRemoteMaxStreamsBidirectional > Constants.maxStreamLimit
            || initialRemoteMaxStreamsUnidirectional > Constants.maxStreamLimit
        {
            log.error(
                "Received too large max streams value, bidi: \(initialRemoteMaxStreamsBidirectional) uni: \(initialRemoteMaxStreamsUnidirectional)"
            )
            close(with: .transportParameterError, "initial FC over limit", in: &eventContext)
            return
        }

        let remoteMaxData = remoteTransportParameters.intValue(.initialMaxData)
        let localMaxData = localTransportParameters.intValue(.initialMaxData)

        flowControlState.initializeMaxDataValues(
            remoteMaxData: UInt64(remoteMaxData),
            localMaxData: UInt64(localMaxData)
        )

        bidirectionalStreams.updateRemoteMaxStreams(
            server: isServer,
            newMaxStreams: initialRemoteMaxStreamsBidirectional,
            logIDString: logPrefixer.logIDString
        )
        unidirectionalStreams.updateRemoteMaxStreams(
            server: isServer,
            newMaxStreams: initialRemoteMaxStreamsUnidirectional,
            logIDString: logPrefixer.logIDString
        )

        let remoteTPMaxDatagramFrameSize = remoteTransportParameters.intValue(.maxDatagramFrameSize)
        setRemoteMaxDatagramFrameSize(remoteTPMaxDatagramFrameSize)
    }

    func setRemoteMaxDatagramFrameSize(_ remoteTPMaxDatagramFrameSize: Int?) {
        defer {
            let remoteMaxDatagramFrameSize = remoteMaxDatagramFrameSize
            log.debug(
                "Remote max datagram size \(remoteMaxDatagramFrameSize)"
            )
            // A flow opened before the peer's transport parameters sized itself
            // against a limit of 0, so recompute now that the limit is known.
            _ = withCurrentPath { (path: inout QUICPath) in
                applyToAllSecondaryFlows { (datagramFlow: inout SecondaryFlow) in
                    datagramFlow.updateUsableDatagramFrameSize(connection: self, path: path)
                }
            }
        }
        guard let remoteTPMaxDatagramFrameSize else {
            self.remoteMaxDatagramFrameSize = 0
            self.connectionMetadata.remoteMaxDatagramFrameSize = 0
            return
        }
        if remoteTPMaxDatagramFrameSize > TransportParameters.maxDatagramFrameSize {
            self.remoteMaxDatagramFrameSize = Int(TransportParameters.maxDatagramFrameSize)
        } else {
            self.remoteMaxDatagramFrameSize = remoteTPMaxDatagramFrameSize
        }
        self.connectionMetadata.remoteMaxDatagramFrameSize = UInt16(truncatingIfNeeded: remoteMaxDatagramFrameSize)
    }

    private func discardKeysInternal(
        keyState: PacketKeyState,
        space: PacketNumberSpace,
        discardRecoveryState: Bool = true,
        ack: inout Ack,
        protector: inout Protector
    ) {
        protector.drop(keyState: keyState)

        if discardRecoveryState {
            recovery.resetPNSpace(packetNumberSpace: space, connection: self)
            _ = withCurrentPath { (path: inout QUICPath) in
                recovery.resetPTOCount(path: &path)
            }
        }

        #if QlogOutput
        if let qLog {
            qLog.recoveryUpdated(
                ptoCount: 0,
                inRecovery: nil,
                timestamp: self.now
            )
        }
        #endif
        ack.flush(for: space)
    }

    // Removes sendable flag when the application state is flushed
    private func clearStreamSendable(_ flowID: MultiplexedFlowIdentifier) {
        _ = withFlow(flowID) { (stream: inout Flow) in
            stream.listMembership.remove(.sendable)
        }
    }

    private func discardKeys(
        keyState: PacketKeyState,
        pendingItems: inout PendingItems,
        discardRecoveryState: Bool = true
    ) {
        let space = PacketNumberSpace.fromKeyState(keyState: keyState)
        // Flush first so that we won't send out frames other than ACKs with older key
        pendingItems.flush()
        discardKeysInternal(
            keyState: keyState,
            space: space,
            discardRecoveryState: discardRecoveryState,
            ack: &ack,
            protector: &protector
        )
    }

    private func discardKeys(
        keyState: PacketKeyState,
        discardRecoveryState: Bool = true,
        ack: inout Ack,
        protector: inout Protector
    ) {
        let space = PacketNumberSpace.fromKeyState(keyState: keyState)
        // Flush first so that we won't send out frames other than ACKs with older key
        if space == .applicationData {
            for flowID in applicationPendingItems.flushClearingQueuedStreams() {
                clearStreamSendable(flowID)
            }
        } else {
            withPendingItems(for: space) { $0.flush() }
        }
        discardKeysInternal(
            keyState: keyState,
            space: space,
            discardRecoveryState: discardRecoveryState,
            ack: &ack,
            protector: &protector
        )
    }

    public func wakeup(in eventContext: inout NetworkContext.EventContext) {
        // Outside a batch neither timestamp cache is set, so `self.now` falls through to a clock
        // read.
        self.timer.timerFired(at: self.now, in: &eventContext)
    }

    func setupStreamID(isUnidirectional: Bool, isServer: Bool) -> QUICStreamID? {
        var streamID: QUICStreamID?
        withMutableQUICStreams(unidirectional: isUnidirectional) { mutableStreamsState in
            streamID = mutableStreamsState.allocateNewOutboundStreamID(
                isServer: isServer,
                logIDString: logPrefixer.logIDString,
                isUnidirectional: isUnidirectional
            )
        }
        return streamID
    }

    func deliverInboundAbortedEvent(
        stream: inout Flow,
        error: NetworkError?,
        in eventContext: inout NetworkContext.EventContext
    ) {
        guard let streamID = stream.streamID,
            let _ = knownFlows[streamID]
        else {
            log.error(
                "Cannot deliver inbound aborted event: no flow for stream \(stream.streamID?.description ?? "(unassigned)")"
            )
            return
        }
        stream.deliverInboundAbortedEvent(error: error, in: &eventContext)
    }

    func handleStreamClose(
        stream: inout Flow,
        error: NetworkError?,
        in eventContext: inout NetworkContext.EventContext
    ) {
        guard let streamID = stream.streamID,
            knownFlows[streamID] != nil
        else {
            return
        }
        if let frameArray = stream.dequeueReassembledData(connection: self) {
            do {
                try deliverInboundStreamData(
                    flow: &stream,
                    streamData: frameArray,
                    in: &eventContext
                )
                sendFrames(in: &eventContext)
            } catch {
                log.error("Error sending frames on stream close: \(error)")
            }
        }

        // Anything the application did not read above is now unreachable: the
        // flow is about to be torn down. Those bytes consumed connection receive
        // window when they arrived, so hand that credit back before the buffers
        // are dropped, otherwise the window shrinks for the rest of the
        // connection's life.
        stream.discardUnreadInboundBytes(connection: self)

        stream.closed = true
        stream.deliverDisconnectedEvent(error: error, in: &eventContext)
        knownFlows.removeValue(forKey: streamID)
        log.datapath("Closed stream \(streamID)")

        if let streamID = stream.streamID {
            if streamID.isReceiveOnly(server: self.isServer) {
                if let maximumConcurrentUnidirectionalStreams {
                    unidirectionalStreams.decrementActiveInboundStreams()
                    let activeUnidirectionalStreams = unidirectionalStreams.activeInboundStreamsRemaining()

                    log.info("New active inbound unidirectional streams: \(activeUnidirectionalStreams)")

                    if let newMaxStreams = unidirectionalStreams.localMaxStreamsToAdvertise(
                        maximumConcurrentStreams: maximumConcurrentUnidirectionalStreams
                    ) {
                        log.info("New max unidirectional streams: \(newMaxStreams)")
                        unidirectionalStreams.updateLocalMaxStreams(
                            newMaxStreams: newMaxStreams,
                            logIDString: self.logPrefixer.logIDString
                        )
                        sendMaxStreamsUnidirectional()
                    }
                }
            } else if streamID.isRemoteBidirectional(server: self.isServer) {
                if let maximumConcurrentBidirectionalStreams {
                    bidirectionalStreams.decrementActiveInboundStreams()
                    let activeBidirectionalStreams = bidirectionalStreams.activeInboundStreamsRemaining()

                    log.info("New active inbound bidirectional streams: \(activeBidirectionalStreams)")

                    log.info(
                        "Max concurrent bidirectional streams: \(maximumConcurrentBidirectionalStreams)"
                    )

                    log.info(
                        "Local max bidirectional streams: \(bidirectionalStreams.localMaxStreams)"
                    )

                    let nextInboundStreamID = bidirectionalStreams.nextInboundStreamID?.value ?? 0
                    log.info("Next inbound bidirectional stream ID: \(nextInboundStreamID)")

                    if let newMaxStreams = bidirectionalStreams.localMaxStreamsToAdvertise(
                        maximumConcurrentStreams: maximumConcurrentBidirectionalStreams
                    ) {
                        log.info("New max bidirectional streams: \(newMaxStreams)")
                        bidirectionalStreams.updateLocalMaxStreams(
                            newMaxStreams: newMaxStreams,
                            logIDString: self.logPrefixer.logIDString
                        )
                        sendMaxStreamsBidirectional()
                    }
                }
            }
        }
    }

    func streamClosedAlready(streamID: QUICStreamID) -> Bool {
        guard
            let largestOutboundStreamID = self.largestOutboundStreamID(
                isBidirectional: streamID.isBidirectional
            )
        else {
            // We never created this type of stream.
            return false
        }
        guard
            let nextInboundStreamID = self.nextInboundStreamID(
                isBidirectional: streamID.isBidirectional
            )
        else {
            log.fault("Next inbound stream id is invalid")
            self.closeError = QUICTransportError(
                .internalError,
                "inconsistent next inbound stream ID"
            )
            return false
        }
        if !QUICStreamInstance.isValid(isServer: isServer, streamID: streamID) {
            // We were unable to look up the stream ID and it's not
            // a stream ID that should have been opened by the peer.
            // Check if it's a stream that we already closed.
            if streamID < largestOutboundStreamID {
                log.info("[\(streamID)] already closed - last : \(largestOutboundStreamID)")
                return true
            } else {
                let peer = isServer ? "server" : "client"
                let streamIntention = isServer ? "client" : "server"
                log.error(
                    "Peer (\(peer) trying to open \(streamIntention) stream - last : \(largestOutboundStreamID)"
                )
                self.closeError = QUICTransportError(.streamStateError, "invalid stream ID")
                return false
            }
        }
        if self.streamIDBlocked(streamID: streamID) {
            log.error("Stream ID \(streamID) exceeded the maximum allowed")
            self.closeError = QUICTransportError(.streamLimitError, "exceeded maximum stream ID")
            return false
        }
        // Check if the stream is already closed.  If we got here, it was
        // because the lookup failed.  Don't re-create streams that are
        // already closed.
        if streamID < nextInboundStreamID {
            log.info("Not recreating closed stream \(streamID)")
            return true
        } else {
            return false
        }
    }

    func zombieStreamListFinalSizeReceived(
        streamID: QUICStreamID,
        finalSize: UInt64,
        in eventContext: inout NetworkContext.EventContext
    ) {
        self.zombieStreamList.finalSizeReceived(
            logIDString: logPrefixer.logIDString,
            streamID: streamID,
            finalSize: finalSize,
            connection: self,
            in: &eventContext
        )
    }
}

// MARK: Flow Control - Inbound Frame Processing

@available(Network 0.1.0, *)
extension QUICConnection {

    // Process an incoming NEW_TOKEN frame
    @inline(never)
    func processNewTokenFrame(
        _ frame: consuming FrameNewToken,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        Logger.proto.info("Received NEW_TOKEN frame")

        // Clients MUST NOT send NEW_TOKEN frames. A server MUST treat receipt of a
        // NEW_TOKEN frame as a connection error of type PROTOCOL_VIOLATION.
        guard !isServer else {
            close(with: .protocolViolation, "Client sent NEW_TOKEN frame", in: &eventContext)
            return false
        }
        // A client MUST treat receipt of a NEW_TOKEN frame with an empty Token
        // field as a connection error of type FRAME_ENCODING_ERROR.
        guard frame.token.count > 0 else {
            log.error("NEW_TOKEN frame received with invalid token size \(frame.token.count)")
            close(with: .frameEncodingError, "NEW_TOKEN frame with an empty token", in: &eventContext)
            return false
        }
        // In the future we need to deliver NEW_TOKEN to client application layer for usage in later connections
        // For now set just set the field locally
        self.newToken = frame.token
        return true
    }

    // Process an incoming STREAM frame
    func processStreamFrame(
        _ frame: consuming FrameStreamReceived,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        log.datapath(
            "Received STREAM frame with id: \(frame.id), offset: \(frame.offset) data length: \(frame.length)"
        )
        let streamID = frame.id

        /*
         * An endpoint that receives a STREAM frame for a send-only stream MUST
         * terminate the connection with error STREAM_STATE_ERROR.
         */
        if streamID.isSendOnly(server: isServer) {
            log.error(
                "STREAM frame received for send-only stream \(streamID)"
            )
            close(with: .streamStateError, "STREAM frame on send-only stream", in: &eventContext)
            frame.frame.finalize(success: true)
            return false
        }

        let knownFlowID = knownFlows[streamID]
        if knownFlowID == nil {
            let inboundStreamResult = createInboundStreams(streamID: streamID, in: &eventContext)
            if frame.isFinal && inboundStreamResult.checkZombie {
                zombieStreamList.finalSizeReceived(
                    logIDString: logPrefixer.logIDString,
                    streamID: streamID,
                    finalSize: frame.offset + UInt64(frame.length),
                    connection: self,
                    in: &eventContext
                )
                frame.frame.finalize(success: true)
                return true
            }
            if !inboundStreamResult.created {
                // The stream was not opened: it was already closed, so this frame is a stale
                // retransmission; or there is no inbound flow handler and the stream was refused;
                // or createInboundStreams closed the connection. Unless the connection is closing,
                // the frame is dropped and the rest of the packet is still processed.
                frame.frame.finalize(success: true)
                return closeError == nil
            }
        }
        guard let flowID = knownFlowID ?? knownFlows[streamID] else {
            frame.frame.finalize(success: true)
            return true
        }
        var pendingFrame: FrameStreamReceived? = frame
        let processed = performOnStream(flowID, in: &eventContext) {
            (stream: inout Flow, ctx: inout NetworkContext.EventContext) -> Bool in
            var frame = pendingFrame.take()!
            if frame.length > 0 || frame.isFinal {
                return stream.processIncomingStream(connection: self, frame: frame, in: &ctx)
            } else {
                stream.log.datapath(
                    "Unable to handle frame len \(frame.length) offset \(frame.offset) fin \(frame.isFinal) on stream"
                )
                frame.frame.finalize(success: true)
                return true
            }
        }
        guard let processed else {
            log.error("Cannot look up stream for flowID \(flowID.debugDescription)")
            if var leftover = pendingFrame.take() {
                leftover.frame.finalize(success: true)
            }
            return true
        }
        return processed
    }

    // Process incoming CRYPTO frame
    @inline(never)
    func processCryptoFrame(
        _ frame: consuming FrameCrypto,
        packetNumberSpace: PacketNumberSpace,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        // RFC 9000, Section 7.5: "Once the handshake completes, if an endpoint is unable to
        // buffer all data in a CRYPTO frame, it MAY discard that CRYPTO frame and all CRYPTO
        // frames received in the future, or it MAY close the connection with a
        // CRYPTO_BUFFER_EXCEEDED error code. Packets containing discarded CRYPTO frames MUST be
        // acknowledged because the packet has been received and processed by the transport even
        // though the CRYPTO frame was discarded."
        //
        // A discarded CRYPTO frame therefore returns true, so the rest of the packet is still
        // processed before the packet is acknowledged.
        if discardCryptoFrames {
            log.info(
                "Discarded one crypto frame in the crypto PN space \(packetNumberSpace)"
            )
            frame.frame.finalize(success: false)
            return true
        }
        guard
            crypto.appendInput(frame, for: packetNumberSpace, in: &eventContext)
        else {
            if packetNumberSpace == .handshake {
                close(with: .cryptoBufferExceeded, "exceeded crypto buffer", in: &eventContext)
                return false
            } else {
                discardCryptoFrames = true
                return true
            }
        }
        return true
    }

    // Handle incoming maxData frame and update the remoteMaxData if needed
    func processMaxDataFrame(
        _ frame: consuming FrameMaxData,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        let newRemoteMaxData = frame.max
        let oldRemoteMaxData = flowControlState.outboundMaxData
        // A MAX_DATA that does not raise the limit is stale or reordered, which is not an error.
        // It is ignored, and the rest of the packet is still processed.
        guard updateOutboundMaxData(to: frame.max) else {
            return true
        }

        log.datapath("MAX_DATA was \(oldRemoteMaxData), is now \(newRemoteMaxData)")

        if flowControlState.outboundMaxData < self.sendOffset {
            close(with: .internalError, "connection remoteMaxData < inOrderOffset", in: &eventContext)
            return false
        }

        log.datapath("Connection has received more credit")
        if hasSentDataBlocked {
            log.datapath("Unblocked")
            applicationPendingItems.triggerAllStreamsUnblocked = true
            hasSentDataBlocked = false
        }
        return true
    }

    // Handle incoming maxStreamData frame and update the remoteMaxStreamData if needed
    func processMaxStreamDataFrame(
        _ frame: consuming FrameMaxStreamData,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        log.datapath("Process MAX_STREAM_DATA")

        let streamID = frame.id

        // An endpoint that receives a MAX_STREAM_DATA frame for a receive-only
        // stream MUST terminate the connection with error STREAM_STATE_ERROR
        if streamID.isReceiveOnly(server: self.isServer) {
            log.error(
                "Received MAX_STREAM_DATA for receive-only stream [S\(streamID)]"
            )
            close(with: .streamStateError, "MAX_STREAM_DATA for receive-only stream", in: &eventContext)
            return false
        }

        if knownFlows[streamID] == nil {
            // RFC 9000, Section 3.2: "An endpoint opens a bidirectional stream when a
            // MAX_STREAM_DATA or STOP_SENDING frame is received from the peer for that stream."
            //
            // For a stream we initiated, createInboundStreams ignores one we already closed, so a
            // stale MAX_STREAM_DATA is dropped. It closes the connection with STREAM_STATE_ERROR
            // for one we have not created yet. RFC 9000, Section 19.10: "Receiving a
            // MAX_STREAM_DATA frame for a locally initiated stream that has not yet been created
            // MUST be treated as a connection error of type STREAM_STATE_ERROR."
            let inboundStreamResult = createInboundStreams(streamID: streamID, in: &eventContext)
            if !inboundStreamResult.created {
                // Unless createInboundStreams closed the connection, the frame is dropped and the
                // rest of the packet is still processed.
                return closeError == nil
            }
        }
        // Looked up again because createInboundStreams may have just added the stream.
        guard let flowID = knownFlows[streamID] else {
            log.error("MAX_STREAM_DATA for [S\(streamID)], which has no flow")
            return true
        }
        let remoteMaxStreamData = frame.max
        let processed: Void? = performOnStream(flowID, in: &eventContext) {
            (stream: inout Flow, ctx: inout NetworkContext.EventContext) in
            stream.processIncomingMaxStreamData(remoteMaxStreamData: remoteMaxStreamData, in: &ctx)
            if !stream.listMembership.contains(.unblockedSend), !stream.pendingStart {
                applicationPendingItems.unblockedSendStreams.append(&stream)
            }
        }
        if processed == nil {
            log.error(
                "MAX_STREAM_DATA for client state on flow \(flowID.debugDescription) and [S\(streamID)] is not a QUICStreamInstance"
            )
        }
        return true
    }

    // Handle incoming data blocked frame and notify application protocol if needed
    @inline(never)
    func processDataBlocked(frame: consuming FrameDataBlocked) -> Bool {
        log.info(
            "Received DATA_BLOCKED (max=\(frame.limit)), previous max data:  \(flowControlState.inboundMaxData)"
        )
        sendInboundFlowControlCredit()
        return true
    }

    // Handle incoming stream data blocked frame and notify application protocol if needed
    @inline(never)
    func processStreamDataBlocked(
        frame: consuming FrameStreamDataBlocked,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        let streamID = frame.id
        // RFC 9000, Section 19.13: "An endpoint that receives a STREAM_DATA_BLOCKED frame for a
        // send-only stream MUST terminate the connection with error STREAM_STATE_ERROR."
        if streamID.isSendOnly(server: isServer) {
            log.error("[S\(streamID)] received STREAM_DATA_BLOCKED on a send-only stream")
            close(with: .streamStateError, "STREAM_DATA_BLOCKED for send-only stream", in: &eventContext)
            return false
        }
        if knownFlows[streamID] == nil {
            // RFC 9000, Section 3.2: "The receiving part of a stream initiated by a peer (types 1
            // and 3 for a client, or 0 and 2 for a server) is created when the first STREAM,
            // STREAM_DATA_BLOCKED, or RESET_STREAM frame is received for that stream."
            let inboundStreamResult = createInboundStreams(streamID: streamID, in: &eventContext)
            if !inboundStreamResult.created {
                // Unless createInboundStreams closed the connection, the frame is dropped and the
                // rest of the packet is still processed.
                return closeError == nil
            }
        }
        guard let flowID = flowIdentifier(forStreamID: streamID) else {
            log.datapath("STREAM_DATA_BLOCKED for [S\(streamID)], which has no flow")
            return true
        }
        let frameLimit = frame.limit
        _ = performOnStream(flowID) { (stream: inout Flow) in
            stream.log.info(
                "Received STREAM_DATA_BLOCKED (max=\(frameLimit)), previous max stream data:  \(stream.flowControlState.inboundMaxData)"
            )

            stream.sendInboundFlowControlCreditForStreamDataBlocked(connection: self)
        }
        return true
    }

    func processMaxStreams(
        maxStreams: UInt64,
        unidirectional: Bool,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        if maxStreams > Constants.maxStreamLimit {
            close(with: .streamLimitError, "MAX_STREAMS value over limit", in: &eventContext)
            log.error("Received MAX_STREAMS value too large: \(maxStreams)")
            return false
        }
        if unidirectional {
            if self.unidirectionalStreams.remoteMaxStreams >= maxStreams {
                log.notice(
                    "New MAX_STREAMS_UNI \(maxStreams) doesn't advance current limit \(self.unidirectionalStreams.remoteMaxStreams)"
                )
                return true
            }
            log.notice("Unidirectional max streams now \(maxStreams)")
            self.unidirectionalStreams.remoteMaxStreams = Int(maxStreams)
            self.unidirectionalStreams.updateRemoteMaxStreams(
                server: self.isServer,
                newMaxStreams: Int(maxStreams),
                logIDString: self.logPrefixer.logIDString
            )
        } else {
            if self.bidirectionalStreams.remoteMaxStreams >= maxStreams {
                log.notice(
                    "New MAX_STREAMS_BIDI \(maxStreams) doesn't advance current limit \(self.bidirectionalStreams.remoteMaxStreams)"
                )
                return true
            }
            log.notice("Bidirectional max streams now \(maxStreams)")
            self.bidirectionalStreams.remoteMaxStreams = Int(maxStreams)
            self.bidirectionalStreams.updateRemoteMaxStreams(
                server: self.isServer,
                newMaxStreams: Int(maxStreams),
                logIDString: self.logPrefixer.logIDString
            )
        }
        // NOTE: readyPendingStream will remove them from the pending streams list
        var pendingStreams: [MultiplexedFlowIdentifier] = []
        withMutableQUICStreams(unidirectional: unidirectional) { mutableStreamsState in
            for flowID in mutableStreamsState.pendingStartStreams {
                pendingStreams.append(flowID)
            }
        }
        for flowID in pendingStreams {
            let streamType: QUICStreamType = unidirectional ? .unidirectional : .bidirectional
            let readied = performOnStream(flowID, in: &eventContext) {
                (stream: inout Flow, ctx: inout NetworkContext.EventContext) -> Bool in
                guard self.readyPendingStream(&stream, flowID: flowID, in: &ctx) else {
                    return false
                }
                // To inform QUICStreamMetadata
                stream.updateStreamMetadataID()
                return true
            }
            guard readied == true else {
                continue
            }
            var event = QUICEvent.maxStreamsLimitBidirectionalUpdated(
                maximumStreams: Int(maxStreams)
            )
            if streamType == .unidirectional {
                event = .maxStreamsLimitUnidirectionalUpdated(maximumStreams: Int(maxStreams))
            }
            deliverNetworkProtocolEvent(flow: .allFlows, event: .init(quicEvent: event), in: &eventContext)
        }
        return true
    }

    // Handle the incoming maxStreamsBidirectional and update remoteMaxStreams if needed
    @inline(never)
    func processMaxStreamsBidirectionalFrame(
        _ frame: consuming FrameMaxStreamsBidirectional,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        processMaxStreams(
            maxStreams: frame.max,
            unidirectional: false,
            in: &eventContext
        )
    }

    // Handle the incoming maxStreamsUnidirectional and update remoteMaxStreams if needed
    @inline(never)
    func processMaxStreamsUnidirectionalFrame(
        _ frame: consuming FrameMaxStreamsUnidirectional,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        processMaxStreams(
            maxStreams: frame.max,
            unidirectional: true,
            in: &eventContext
        )
    }

    @inline(never)
    func processStreamsBlockedBidirectionalFrame(
        _ frame: consuming FrameStreamsBlockedBidirectional,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        if frame.limit > Constants.maxStreamLimit {
            // Receipt of a frame that encodes a larger stream ID MUST be treated
            // as a connection error of type STREAM_LIMIT_ERROR or FRAME_ENCODING_ERROR.
            close(with: .streamLimitError, "STREAMS_BLOCKED_BIDI exceeds 2**60", in: &eventContext)
            return false
        }
        log.notice("Streams blocked bidi: \(frame.limit)")
        deliverNetworkProtocolEvent(
            flow: .allFlows,
            event: .init(
                quicEvent: .remoteBidirectionalStreamsBlocked(
                    maximumStreams: Int(exactly: frame.limit) ?? 0
                )
            ),
            in: &eventContext
        )
        return true
    }

    @inline(never)
    func processStreamsBlockedUnidirectionalFrame(
        _ frame: consuming FrameStreamsBlockedUnidirectional,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        if frame.limit > Constants.maxStreamLimit {
            // Receipt of a frame that encodes a larger stream ID MUST be treated
            // as a connection error of type STREAM_LIMIT_ERROR or FRAME_ENCODING_ERROR.
            close(with: .streamLimitError, "STREAMS_BLOCKED_UNI exceeds 2**60", in: &eventContext)
            return false
        }
        log.notice("Streams blocked uni: \(frame.limit)")
        deliverNetworkProtocolEvent(
            flow: .allFlows,
            event: .init(
                quicEvent: .remoteUnidirectionalStreamsBlocked(
                    maximumStreams: Int(exactly: frame.limit) ?? 0
                )
            ),
            in: &eventContext
        )
        return true
    }

    @inline(never)
    func processAckFrame(
        _ frame: consuming FrameAck,
        packetNumberSpace: PacketNumberSpace,
        pathID: MultiplexingPathIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        // The loss recovery module only keeps track of ACK-eliciting packets,
        // so we can't query it for the largest packet number sent.
        //
        // We query the packet protector module for the next packet number
        // that we expect to use and compare that with the ACK largest value
        // that we just received.
        // If the largest_sent is zero, it means we never sent anything on this
        // PN space.  If it isn't, it must be at least one more than what we
        // received ack_largest.
        //
        // In theory, we could have gaps of packet numbers, but the current
        // implementation doesn't do that, so in practice that isn't a concern.
        // Even if this check fails, we'll simply try to find a packet number
        // that doesn't exist, but we won't close the connection.
        let largestSent = self.protector.getPacketNumber(for: packetNumberSpace)
        if largestSent == 0 || frame.largest > largestSent - 1 {
            close(with: .protocolViolation, "ACK for a packet that was not sent", in: &eventContext)
            return false
        }

        // Acknowledging a packet can close a stream, and closing a stream wants
        // to flush frames. Suppress those nested flushes for the duration of the
        // `recovery` borrow below, then perform one flush afterwards if any were
        // requested.
        let wasActive = deferredWork.claimSendPath()
        recovery.receivedAck(
            ack: frame,
            ackedPath: pathID,
            connection: self,
            in: &eventContext
        )

        // Check if we need to send probes. PMTUD probes are sent from the path, so it is borrowed for work.
        var sentPackets = NetworkUniqueDeque<SentPacketRecord>()
        // Only a probe that is waiting needs the path for work, which is not the case for nearly every ACK
        let probeWaiting =
            withPath(pathID) { (path: inout QUICPath) in path.pmtudHasPendingTransmission } ?? false
        if probeWaiting {
            _ = withPathWorkFromRecovery(pathID) { (path: inout QUICPath) in
                path.withPMTUDState { (state: inout PMTUDState, path: inout QUICPath) in
                    state.tryToSend(on: &path, sentPackets: &sentPackets, in: &eventContext)
                }
            }
        }
        recovery.recordSentPackets(&sentPackets, connection: self, in: &eventContext)

        // The borrow of `recovery` has ended, so it is safe to flush again.
        if deferredWork.releaseSendPath(wasActive: wasActive) {
            replayDeferredSends(in: &eventContext)
        }
        return true
    }

    @inline(never)
    func processApplicationCloseFrame(
        _ frame: consuming FrameApplicationClose,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        if frame.errorCode != 0 {
            self.applicationCloseError = QUICApplicationError(frame.errorCode, frame.reason)
        }
        receivedApplicationClose = true
        // The application reads the peer's error code and reason from the connection metadata.
        // `close` hands this metadata object to the application and starts a new one.
        connectionMetadata.applicationError = frame.errorCode
        connectionMetadata.applicationErrorReason = frame.reason
        log.info("Received APPLICATION_CLOSE code: \(frame.errorCode), reason: '\(frame.reason)'")
        close(in: &eventContext)
        return true
    }

    @inline(never)
    func processConnectionCloseFrame(
        _ frame: consuming FrameConnectionClose,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        if frame.errorCode != 0 {
            self.closeError = QUICTransportError(frame.errorCode, frame.reason)
        }
        receivedConnectionClose = true
        log.info("Received CONNECTION_CLOSE code: \(frame.errorCode), reason: '\(frame.reason)'")
        close(in: &eventContext)
        return true
    }
}

// MARK: Flow Control - Outbound Frame Processing

@available(Network 0.1.0, *)
extension QUICConnection {

    // Prepare and send maxStreamsBidirectional
    func sendMaxStreamsBidirectional() {
        withPendingItems(for: .applicationData) { $0.maxStreamsBidirectional = true }
    }

    // Prepare and send maxStreamsUnidirectional
    func sendMaxStreamsUnidirectional() {
        withPendingItems(for: .applicationData) { $0.maxStreamsUnidirectional = true }
    }

    // Prepare and send streamsBlockedBidirectional
    func sendStreamsBlockedBidirectional() {
        withPendingItems(for: .applicationData) { $0.streamsBlockedBidirectional = true }
    }

    // Prepare and send streamsBlockedUnidirectional
    func sendStreamsBlockedUnidirectional() {
        withPendingItems(for: .applicationData) { $0.streamsBlockedUnidirectional = true }
    }

    private func sendStopSending(stream: inout Flow) {
        guard let streamID = stream.streamID else {
            log.notice("Cannot send STOP_SENDING without stream ID")
            return
        }
        // Note: Error can be 0 for stop sending; still send the frame
        var errorCode: UInt64 = 0
        if let applicationErrorCode = stream.inboundApplicationError {
            errorCode = applicationErrorCode
        }
        stream.log.notice("Sending STOP_SENDING, error: \(errorCode)")
        applicationPendingItems.addStreamStopSending(streamID: streamID, code: errorCode)
    }

    // Mark stream FIN and trigger servicing
    private func markStreamFinished(stream: inout Flow) {
        stream.send.buffer.markStreamFinished()
        applicationPendingItems.appendStreamToService(&stream)
    }

    private func sendResetStream(stream: inout Flow) {
        guard let streamID = stream.streamID else {
            log.notice("Cannot send RESET_STREAM without stream ID")
            return
        }

        var errorCode: UInt64 = 0
        if let applicationErrorCode = stream.outboundApplicationError {
            errorCode = applicationErrorCode
        }

        // sendOffset represents the offset of the next
        // byte that we would write, so we use that for
        // RESET_STREAM's Final Size.
        applicationPendingItems.addStreamReset(
            streamID: streamID,
            code: errorCode,
            finalSize: stream.sendOffset
        )
        stream.log.notice("Sending RESET_STREAM, error: \(errorCode)")
        stream.resetSent = true
        stream.sendState = .resetSent
    }

    private func sendConnectionClose(packetNumberSpace: PacketNumberSpace) {
        withPendingItems(for: packetNumberSpace) { $0.connectionClose = true }
    }

    var connectionCloseErrorToSend: (QUICTransportError, FrameType?) {
        if connectionMetadata.applicationError != UInt64.max,
            let error = QUICTransportError(
                connectionMetadata.applicationError,
                connectionMetadata.applicationErrorReason
            )
        {
            return (
                error,
                closeFrameType
            )
        }
        guard let closeError else {
            // An endpoint sends a CONNECTION_CLOSE frame (type=0x1c or 0x1d) to notify its peer that the connection is being closed.
            // The CONNECTION_CLOSE frame with a type of 0x1c is used to signal errors at only the QUIC layer, or the absence of errors (with the NO_ERROR code).
            return (QUICTransportError(.noError), closeFrameType)
        }
        return (closeError, closeFrameType)
    }

    private func sendApplicationClose() {
        if self.receivedApplicationClose {
            return
        }
        withPendingItemsForKeyState { $0.applicationClose = true }
    }

    var applicationCloseErrorToSend: QUICApplicationError? {
        if connectionMetadata.applicationError != UInt64.max,
            let errorCode = Int64(exactly: connectionMetadata.applicationError)
        {
            return QUICApplicationError(
                errorCode,
                connectionMetadata.applicationErrorReason
            )
        }
        guard let applicationCloseError else {
            return nil
        }
        return applicationCloseError
    }

    func sendVersionNegotiation(
        packet: borrowing Packet,
        pathID: MultiplexingPathIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        guard let initialVersion = self.initialVersion else {
            log.error("Failed to send version negotiation due to a missing initial version")
            return
        }
        guard let scid = packet.sourceConnectionID,
            let dcid = packet.destinationConnectionID
        else {
            log.error("Failed to parse dcid / scid values from packet")
            return
        }
        let supportedVersions: [QUICVersion] = [initialVersion, .negotiationPattern]

        // Version Negotiation packets are special, they are not a specific frame type and they
        // are not sealed so they can be sent as a one-off.
        // N.B.: The packet scid/dcid are swapped when constructing QUICVersionNegotiationPacket
        let versionNegotiation = QUICVersionNegotiationPacket(
            destinationConnectionID: scid,
            sourceConnectionID: dcid,
            supportedVersions: supportedVersions
        )

        let requestedFrameLength = versionNegotiation.length
        guard
            var outFrames = try? getDatagramsToSend(
                path: pathID,
                maximumDatagramCount: 1,
                minimumDatagramSize: requestedFrameLength,
                in: &eventContext
            ),
            var outFrame = outFrames.popFirst()
        else {
            log.debug("QUIC path failed to get a frame")
            return
        }

        let frameLength = outFrame.unclaimedLength
        guard frameLength >= requestedFrameLength else {
            log.error("Invalid frame length")
            outFrame.finalize(success: false)
            return
        }
        if frameLength > requestedFrameLength {
            _ = outFrame.collapse(to: requestedFrameLength)
        }

        guard let _ = try? versionNegotiation.write(outputFrame: &outFrame, claim: false) else {
            log.error("Failed to write version negotiation frame")
            outFrame.finalize(success: false)
            return
        }

        var pendingFrame: Frame? = outFrame
        let enqueued: Void? = withPath(pathID) { (path: inout QUICPath) in
            path.enqueueOutboundDatagram(pendingFrame.take()!)
        }
        guard enqueued != nil else {
            if var leftover = pendingFrame.take() {
                leftover.finalize(success: false)
            }
            log.error("Failed to enqueue version negotiation packet, path unavailable")
            return
        }
        serviceLowerSendQueue(path: pathID, in: &eventContext)
        log.info("Sent version negotiation packet")
    }

    func sendRetry(
        pathID: MultiplexingPathIdentifier,
        inboundPacket: borrowing Packet,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        guard let packetSCID = inboundPacket.sourceConnectionID,
            let packetDCID = inboundPacket.destinationConnectionID
        else {
            log.error("Failed to parse CIDs from packet")
            return false
        }
        guard inboundPacket.version == .v1 else {
            log.error("Unsupported version")
            return false
        }
        guard let scid = withPath(pathID, { (path: inout QUICPath) in path.scid }) ?? nil else {
            log.error("Failed to path dcid value from path")
            return false
        }
        guard let token = initialToken else {
            log.error("Failed to obtain token for retry")
            return false
        }
        guard
            let retryPacket = try? QUICRetryPacket(
                destinationConnectionID: packetSCID,
                sourceConnectionID: scid,
                originalDCID: packetDCID,
                token: token
            )
        else {
            log.error("Failed to create QUICRetryPacket")
            return false
        }
        let requestedFrameLength = retryPacket.length
        guard
            var outFrames = try? getDatagramsToSend(
                path: pathID,
                maximumDatagramCount: 1,
                minimumDatagramSize: requestedFrameLength,
                in: &eventContext
            ),
            var outFrame = outFrames.popFirst()
        else {
            log.debug("QUIC path failed to get a frame")
            return false
        }
        let frameLength = outFrame.unclaimedLength
        guard frameLength >= requestedFrameLength else {
            log.error("Invalid frame length")
            outFrame.finalize(success: false)
            return false
        }
        if frameLength > requestedFrameLength {
            _ = outFrame.collapse(to: requestedFrameLength)
        }
        guard let _ = try? retryPacket.write(outputFrame: &outFrame, claim: false) else {
            log.error("Failed to write retry frame")
            outFrame.finalize(success: false)
            return false
        }
        var pendingFrame: Frame? = outFrame
        let enqueued: Void? = withPath(pathID) { (path: inout QUICPath) in
            path.enqueueOutboundDatagram(pendingFrame.take()!)
        }
        guard enqueued != nil else {
            if var leftover = pendingFrame.take() {
                leftover.finalize(success: false)
            }
            log.error("Failed to enqueue version negotiation packet, path unavailable")
            return false
        }
        serviceLowerSendQueue(path: pathID, in: &eventContext)
        log.info("Sent retry packet")
        return true
    }
}

// MARK: Flow Control - Stream

@available(Network 0.1.0, *)
extension QUICConnection {
    func withMutableQUICStreams(unidirectional: Bool, closure: (inout QUICStreamIDState) -> Void) {
        if unidirectional {
            closure(&unidirectionalStreams)
        } else {
            closure(&bidirectionalStreams)
        }
    }

    func readyPendingStream(
        _ stream: inout Flow,
        flowID: MultiplexedFlowIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {

        let streamID = setupStreamID(
            isUnidirectional: stream.unidirectional,
            isServer: isServer
        )
        guard let streamID else {
            log.error("Out of streamIDs")
            return false
        }
        stream.resetStreamID(streamID: streamID)

        log.debug("Updating flow \(flowID.debugDescription) for key \(streamID)")

        knownFlows[streamID] = flowID
        if !stream.unidirectional {
            stream.receiveState = .receive
        }
        stream.sendState = .ready
        startOutboundStream(stream: &stream, for: flowID, in: &eventContext)
        // Deliver the connected event for the newly start flow
        stream.deliverConnectedEvent(in: &eventContext)
        return true
    }

    // This function should only be called when the connection is ready,
    // or we are sending early data
    func readyAllOutboundStreams(
        announcingHandshake: Bool,
        in eventContext: inout NetworkContext.EventContext
    ) {
        applyToAllStreams(in: &eventContext) { (stream: inout Flow, eventContext: inout NetworkContext.EventContext) in
            let flowID = stream.flowIdentifier
            if announcingHandshake {
                stream.deliverHandshakeComplete(in: &eventContext)
            }
            if stream.sendState == .invalid && stream.receiveState == .invalid {
                if !readyPendingStream(&stream, flowID: flowID, in: &eventContext) {
                    log.error("Could not ready pending stream")
                }
            } else {
                guard stream.streamID != nil else {
                    stream.log.error(
                        "Stream for flow \(flowID) has no streamID"
                    )
                    return
                }
                startOutboundStream(stream: &stream, for: flowID, in: &eventContext)
            }
        }
    }

    func startOutboundStream(
        stream: inout Flow,
        for flowID: MultiplexedFlowIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        precondition(stream.streamID != nil)
        stream.setupMaxStreamData(
            isServer: isServer,
            remoteTransportParameters: remoteTransportParameters,
            localTransportParameters: localTransportParameters
        )

        if stream.sendState == .ready {
            if stream.unidirectional {
                self.unidirectionalStreams.removePending(&stream)
            } else {
                self.bidirectionalStreams.removePending(&stream)
            }
        }

        // Add any data necessary to the send queue
        serviceStreamDataToSend(stream: &stream, in: &eventContext)

        // Kick off send for data in send queue
        applicationPendingItems.appendStreamToService(&stream)
    }

    // When the burst limit has been reached for application data, we schedule
    // async work on the stack thread/queue to continue sending on another stream
    // after other operations have had a chance to run (such as receive incoming
    // data, handleInbound() path).
    fileprivate func burstLimitReached(in eventContext: inout NetworkContext.EventContext) {
        guard !asyncSendRunning else {
            return
        }
        asyncSendRunning = true
        log.datapath("Async: scheduling restart after packet burst")
        self.async(in: &eventContext) { asyncContext in
            self.resumeSendingAfterBurstLimit(in: &asyncContext)
        }
    }

    fileprivate func resumeSendingAfterBurstLimit(in eventContext: inout NetworkContext.EventContext) {
        log.datapath("Async: resuming sending packets")
        asyncSendRunning = false
        sendFrames(in: &eventContext)
    }
}

// MARK: Inbound stream creation

@available(Network 0.1.0, *)
extension QUICConnection {

    // Support QUICStreamIDState being ~Copyable
    func checkInboundStreamID(
        _ streamID: QUICStreamID,
        server: Bool,
        in eventContext: inout NetworkContext.EventContext
    )
        -> (valid: Bool, checkZombie: Bool)
    {
        if streamID.isBidirectional {
            return bidirectionalStreams.checkInboundStreamID(
                streamID,
                server: server,
                connection: self,
                in: &eventContext
            )
        } else {
            return unidirectionalStreams.checkInboundStreamID(
                streamID,
                server: server,
                connection: self,
                in: &eventContext
            )
        }
    }

    // Support QUICStreamIDState being ~Copyable
    func nextInboundStreamID(isBidirectional: Bool) -> QUICStreamID? {
        isBidirectional
            ? bidirectionalStreams.nextInboundStreamID
            : unidirectionalStreams.nextInboundStreamID
    }

    // Support QUICStreamIDState being ~Copyable
    func largestOutboundStreamID(isBidirectional: Bool) -> QUICStreamID? {
        isBidirectional
            ? bidirectionalStreams.largestOutboundStreamID
            : unidirectionalStreams.largestOutboundStreamID
    }

    func streamIDBlocked(streamID: QUICStreamID) -> Bool {
        streamID.isBidirectional
            ? bidirectionalStreams.newStreamIDsAreBlocked(streamID)
            : unidirectionalStreams.newStreamIDsAreBlocked(streamID)
    }

    // Creates a stream based on receipt of
    // STREAM/MAX_STREAM_DATA/STOP_SENDING/RESET_STREAM/STREAM_DATA_BLOCKED.
    func createInboundStreams(
        streamID: QUICStreamID,
        in eventContext: inout NetworkContext.EventContext
    ) -> (created: Bool, checkZombie: Bool) {
        let streamIDCheck = self.checkInboundStreamID(
            streamID,
            server: isServer,
            in: &eventContext
        )

        if self.closeError != nil {
            return (created: false, checkZombie: false)
        }

        guard streamIDCheck.valid else {
            // Nothing to do, except maybe check the zombies
            return (created: false, checkZombie: streamIDCheck.checkZombie)
        }
        // If the next stream ID does not exist we likely
        // encountered packet loss or reordering and we need to
        // create all the missing streams.
        guard
            let nextInboundStreamID = self.nextInboundStreamID(
                isBidirectional: streamID.isBidirectional
            )
        else {
            Logger.proto.error("Next inbound stream id is not valid")
            return (created: false, checkZombie: streamIDCheck.checkZombie)
        }

        guard !inboundFlowLinkage.isDetached else {
            log.error(
                "No inbound flow handler, cannot accept stream ID \(streamID)"
            )
            // Send STOP_SENDING (and RESET_STREAM for bidirectional streams)
            // so the peer knows we are refusing this stream.
            applicationPendingItems.addStreamStopSending(
                streamID: streamID,
                code: 0
            )
            if streamID.isBidirectional {
                applicationPendingItems.addStreamReset(
                    streamID: streamID,
                    code: 0,
                    finalSize: 0
                )
            }
            return (created: false, checkZombie: false)
        }

        // Next inbound stream is NOT yet created, but we expect all previous to be found before
        // getting here
        if streamID < nextInboundStreamID {
            // This streamID should've already been created and found previously.
            // This must be stale / lost data from an already closed stream
            return (created: false, checkZombie: false)
        }

        log.datapath("Creating missing streams from \(streamID) to \(nextInboundStreamID)")

        if self.streamIDBlocked(streamID: streamID) {
            log.error(
                "Stream ID \(streamID) exceeded the maximum allowed"
            )
            close(with: .streamLimitError, "exceeded maximum stream ID", in: &eventContext)
            return (created: false, checkZombie: false)
        }

        // Note that this loop is bounded by valid streamIDs because both from: and through: are valid stream IDs
        for newStreamID in stride(
            from: nextInboundStreamID,
            through: streamID,
            by: QUICStreamID.strideLengthToNextOfSameTypeAndInitiator
        ) {
            // create all the missing streams and flows. All will be left invalid until payload or application
            // triggers a transition to active
            var newStream = QUICStreamInstance(
                parent: self,
                inbound: true,
                in: &eventContext
            )

            let newFlowIdentifier = newStream.flowIdentifier
            knownFlows[newStreamID] = newFlowIdentifier
            newStream.setup(
                streamID: newStreamID,
                logPrefixer: logPrefixer
            )
            newStream.unidirectional = newStreamID.isUnidirectional

            newStream.setupMaxStreamData(
                isServer: isServer,
                remoteTransportParameters: remoteTransportParameters,
                localTransportParameters: localTransportParameters
            )

            newStream.inboundStreamReady()

            // The stream is fully set up before it joins the flow table, where it can only be
            // borrowed from then on.
            let newStreamInstance = newStream.identifier

            // An inline application (see `UpperProtocolLinkage.deliversInline`) gets its side of the
            // stream now, so the stream has its upper before it can raise an event.
            var inlineUpperLinkage: BaseInboundStreamLinkage?
            // A new inline stream is reported, then connected as the application's connect would,
            // while it is still ours to borrow: the stream is not pending, nothing is queued for its
            // upper, and the events only reach the application's queue, so none of the lookups
            // `connectStream` makes to find the stream again are needed. Before the connection is
            // established the connect waits with the connection, as `connectStream` does. The
            // application is told the stream ID, so no metadata object is made for it.
            var connectedInline = false
            if inboundFlowLinkage.deliversInline,
                let inlineUpper = inboundFlowLinkage.makeInlineFlow(
                    flowInstance: newStreamInstance,
                    flowTag: newStreamID.value,
                    lower: newStream.asLowerLinkage(),
                    in: &eventContext
                )
            {
                newStream.upper = inlineUpper
                inlineUpperLinkage = inlineUpper
                if isConnected(in: &eventContext) {
                    if newStreamInstance.canCallConnect(requested: true, in: &eventContext) {
                        newStream.deliverConnectedEvent(in: &eventContext)
                    }
                    connectedInline = true
                }
            }
            // Without an inline application, the new-flow event carries the stream's metadata.
            let newStreamMetadata: AbstractProtocolMetadata? =
                inlineUpperLinkage == nil
                ? newStream.streamMetadata(messageIdentifier: inboundStreamMessageIdentifier) : nil
            insertFlow(newStream, for: newFlowIdentifier)

            if let inlineUpperLinkage {
                if !connectedInline {
                    connectStream(flow: newFlowIdentifier, for: inlineUpperLinkage.identifier, in: &eventContext)
                }
            } else {
                // The message identifier names a message; a stream's metadata is not one, so inbound
                // streams share one, which saves the locked counter a fresh insecure identifier takes.
                deliverNewInboundFlowEvent(
                    newStreamInstance,
                    flowMetadata: newStreamMetadata,
                    in: &eventContext
                )
            }

            log.debug(
                "Set stream \(newStreamID.description) for flow \(newFlowIdentifier.debugDescription)"
            )

            // Every stream opened here, including the lower-numbered ones opened implicitly, is
            // decremented when it closes, so each must be counted against the concurrency limit.
            if streamID.isBidirectional {
                stats.increment(.inboundBidirectionalStreams)
                self.bidirectionalStreams.incrementActiveInboundStreams()
            } else {
                stats.increment(.inboundUnidirectionalStreams)
                self.unidirectionalStreams.incrementActiveInboundStreams()
            }
            if newStreamID == streamID {
                log.info("Creating inbound stream \(streamID)")
            } else {
                log.info("Creating inbound stream \(newStreamID) (out of order)")
            }
        }  // for newStreamID in stride

        // For now, at least protect from the overflow and add log to be able to diagnose this situation.
        guard let theNextStreamID = streamID.nextOfSameTypeAndInitiator() else {
            log.error("Inbound streams created, but out of future stream credits")
            // We've succeeded in creating the streams above, so return success.
            return (created: true, checkZombie: false)
        }
        if streamID.isBidirectional {
            self.bidirectionalStreams.nextInboundStreamID = theNextStreamID
        } else {
            self.unidirectionalStreams.nextInboundStreamID = theNextStreamID
        }
        return (created: true, checkZombie: false)
    }
}

// MARK: Datagram flow handling

@available(Network 0.1.0, *)
extension QUICConnection {
    // Handle new outbound datagrams being available.
    public func serviceDatagramsToSend(
        flow flowID: MultiplexedFlowIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        guard hasSecondaryFlow(flowID) else {
            log.error("Unable to find datagram flow \(flowID)")
            return
        }
        serviceDatagramsToSendUnchecked(flow: flowID, in: &eventContext)
    }

    // The datagram flow is already borrowed from the secondary flow table, so it is known to
    // exist and cannot be looked up again. Sending frames waits until the borrow ends. The datagrams
    // stay in the flow's own queue: the packet builder takes them from there when it sends, so the
    // queue is not needed here.
    public func serviceDatagramsToSend(
        borrowedFlow flowID: MultiplexedFlowIdentifier,
        sendQueue: inout FrameArray,
        in eventContext: inout NetworkContext.EventContext
    ) {
        serviceDatagramsToSendUnchecked(flow: flowID, in: &eventContext)
    }

    private func serviceDatagramsToSendUnchecked(
        flow flowID: MultiplexedFlowIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        withPendingItems(for: .applicationData) {
            $0.prependDatagramFlowToService(flowID)
        }

        // Note: trigger sendFrames() based on this external event
        checkConnectionIdle(unackedPacketCount: self.ack.unackedPacketCount, in: &eventContext)

        guard !pendOutboundData else {
            log.datapath("Outbound data pended, ignore send frames")
            return
        }
        if !sendFrames(in: &eventContext) {
            log.datapath("Failed to send DATAGRAM frames")
        }
        migration.evaluatePathRecoveryTimer(connection: self, in: &eventContext)
    }

    func setupNewDatagramFlow(
        _ flow: inout QUICDatagramFlow,
        with streamOptions: QUICStreamProtocol.Options
    ) throws(NetworkError) {
        var datagramFlowID: QUICDatagramFlowID? = nil
        if datagramUseQuarterStreamID {
            // Every DATAGRAM frame on this connection carries a flow ID, so a flow without one
            // would send frames the peer misparses.
            guard let associatedStreamID = streamOptions.associatedStreamID.flatMap({ QUICStreamID($0) }),
                let quarterStreamID = QUICDatagramFlowID(associatedStreamID: associatedStreamID)
            else {
                log.error(
                    "Cannot create datagram flow without a Quarter Stream ID (associated stream ID \(streamOptions.associatedStreamID.map { "\($0)" } ?? "none"))"
                )
                throw NetworkError.posix(EINVAL)
            }
            datagramFlowID = quarterStreamID
        }

        flow.setup(
            datagramFlowID: datagramFlowID,
            contextID: datagramUseContextID ? streamOptions.datagramContextID : nil,
            logPrefixer: logPrefixer
        )

        flow.log.debug(
            "Created outbound datagram flow for \(flow.flowIdentifier.debugDescription)"
        )

        withCurrentPath { path in
            flow.updateUsableDatagramFrameSize(connection: self, path: path)
        }
    }

    func processDatagramFrame(
        _ frame: consuming FrameDatagram,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        if let datagramFlowID = frame.flowID, let contextID = frame.contextID {
            log.datapath(
                "Received DATAGRAM frame with length: \(frame.length), flow: \(datagramFlowID), context: \(contextID)"
            )
        } else if let datagramFlowID = frame.flowID {
            log.datapath(
                "Received DATAGRAM frame with length: \(frame.length), flow: \(datagramFlowID)"
            )
        } else if let contextID = frame.contextID {
            log.datapath(
                "Received DATAGRAM frame with length: \(frame.length), context: \(contextID)"
            )
        } else {
            log.datapath("Received DATAGRAM frame with length: \(frame.length)")
        }

        var matchingFlowIdentifier = findSecondaryFlow(where: { (candidateFlow: inout SecondaryFlow) in
            guard candidateFlow.contextID == frame.contextID,
                candidateFlow.flowID == frame.flowID
            else {
                return false
            }

            return true
        })

        if matchingFlowIdentifier == nil {
            guard !secondaryInboundFlowLinkage.isDetached else {
                log.error(
                    "No secondary inbound flow handler, cannot accept datagram flow"
                )
                frame.frame.finalize(success: false)
                return true
            }

            var newFlow = QUICDatagramFlow(
                parent: self,
                inbound: true,
                in: &eventContext
            )
            let newFlowIdentifier = newFlow.flowIdentifier
            let newFlowInstance = newFlow.identifier
            newFlow.setup(
                datagramFlowID: frame.flowID,
                contextID: frame.contextID,
                logPrefixer: logPrefixer
            )

            withCurrentPath { path in
                newFlow.updateUsableDatagramFrameSize(connection: self, path: path)
            }
            let datagramMetadata = QUICProtocol.metadata()
            datagramMetadata.mutablePerProtocolMetadata { metadata in
                metadata?.datagramFlowID = newFlow.flowID?.value
                metadata?.isDatagramFlow = true
                metadata?.usableDatagramFrameSize = UInt16(newFlow.usableDatagramSize)
                metadata?.replaceConnectionMetadata(self.connectionMetadata)
            }
            newFlow.log.debug("Created inbound datagram flow for \(newFlowIdentifier)")
            insertSecondaryFlow(newFlow, for: newFlowIdentifier)
            secondaryInboundFlowLinkage.deliverNewInboundFlowEvent(
                flowInstance: newFlowInstance,
                flowMetadata: datagramMetadata,
                from: identifier,
                in: &eventContext
            )

            matchingFlowIdentifier = newFlowIdentifier
        }

        guard let matchingFlowIdentifier else {
            log.error("Failed to get matching datagram flow identifier")
            frame.frame.finalize(success: false)
            return false
        }

        var frame = frame.frame
        frame.metadataComplete = true
        try? deliverInboundDatagrams(
            flow: matchingFlowIdentifier,
            datagrams: .init(frame: frame),
            in: &eventContext
        )
        return true
    }
}

// MARK: Frame Processing helpers

@available(Network 0.1.0, *)
extension QUICConnection {
    // Every frame handler except those on the bulk data path (STREAM, DATAGRAM, MAX_DATA,
    // MAX_STREAM_DATA, PADDING, PING) must be `@inline(never)`. Production code calls each handler
    // only from here, so the optimizer would otherwise inline them all, and this function's stack
    // frame would reserve every handler's locals at once. That frame stays live while CRYPTO input
    // runs the whole TLS handshake, which has to fit in a 64 KB stack on embedded targets.
    func processFrame(
        _ frame: consuming QUICFrame,
        packetNumberSpace: PacketNumberSpace,
        pathID: MultiplexingPathIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        switch consume frame {
        case .padding(let frame):
            return frame.process()
        case .ping(let frame):
            return frame.process()
        case .ack(let frame):
            return processAckFrame(frame, packetNumberSpace: packetNumberSpace, pathID: pathID, in: &eventContext)
        case .resetStream(let frame):
            return frame.process(connection: self, in: &eventContext)
        case .stopSending(let frame):
            return frame.process(connection: self, in: &eventContext)
        case .crypto(let frame):
            return processCryptoFrame(frame, packetNumberSpace: packetNumberSpace, in: &eventContext)
        case .newToken(let frame):
            return processNewTokenFrame(frame, in: &eventContext)
        case .stream(let frame):
            return processStreamFrame(frame, in: &eventContext)
        case .streamSend:
            return false
        case .maxData(let frame):
            return processMaxDataFrame(frame, in: &eventContext)
        case .maxStreamData(let frame):
            return processMaxStreamDataFrame(frame, in: &eventContext)
        case .maxStreamsBidirectional(let frame):
            return processMaxStreamsBidirectionalFrame(frame, in: &eventContext)
        case .maxStreamsUnidirectional(let frame):
            return processMaxStreamsUnidirectionalFrame(frame, in: &eventContext)
        case .dataBlocked(let frame):
            return processDataBlocked(frame: frame)
        case .streamDataBlocked(let frame):
            return processStreamDataBlocked(frame: frame, in: &eventContext)
        case .streamsBlockedBidirectional(let frame):
            return processStreamsBlockedBidirectionalFrame(frame, in: &eventContext)
        case .streamsBlockedUnidirectional(let frame):
            return processStreamsBlockedUnidirectionalFrame(frame, in: &eventContext)
        case .newConnectionID(let frame):
            return processNewConnectionIDFrame(frame, in: &eventContext)
        case .retireConnectionID(let frame):
            return processRetireConnectionIDFrame(frame, in: &eventContext)
        case .pathChallenge(let frame):
            return handlePathChallengeFrame(frame, pathID: pathID, in: &eventContext)
        case .pathResponse(let frame):
            return handlePathChallengeResponseFrame(frame, pathID: pathID, in: &eventContext)
        case .connectionClose(let frame):
            return processConnectionCloseFrame(frame, in: &eventContext)
        case .applicationClose(let frame):
            return processApplicationCloseFrame(frame, in: &eventContext)
        case .handshakeDone(let frame):
            return frame.process(connection: self, in: &eventContext)
        case .datagram(let frame):
            return processDatagramFrame(frame, in: &eventContext)
        }
    }
}

// MARK: Frame Acknowledgement helpers
@available(Network 0.1.0, *)
extension QUICConnection {
    func acknowledged(
        _ packet: borrowing SentPacketRecord,
        packetNumber: PacketNumber,
        packetNumberSpace: PacketNumberSpace,
        sentPath: MultiplexingPathIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        packet.transmittedItems.allAcknowledged(
            connection: self,
            packetNumber: packetNumber,
            packetNumberSpace: packetNumberSpace,
            sentPath: sentPath,
            in: &eventContext
        )
    }

    func acknowledgedAck(
        frame: borrowing TransmittedItems.TransmittedAckFrame,
        packetNumber: PacketNumber,
        packetNumberSpace: PacketNumberSpace,
        sentPath: MultiplexingPathIdentifier
    ) {
        Ack.withBlocks(frame: frame) { block in
            ack.acknowledged(
                packetNumberSpace: packetNumberSpace,
                between: block.start,
                and: block.end
            )
        }
    }

    func acknowledgedPMTUDProbe(
        on pathID: MultiplexingPathIdentifier,
        packetNumber: PacketNumber,
        mss: Int,
        in eventContext: inout NetworkContext.EventContext
    ) {
        guard mss > 0 else { return }
        // Acknowledging the probe can set the path's MSS and start another probe, which sends
        // packets, so the path is borrowed for work.
        _ = withPathWorkFromRecovery(pathID) { (path: inout QUICPath) in
            guard path.pmtudIsEnabled else { return }
            path.withPMTUDState { (state: inout PMTUDState, path: inout QUICPath) in
                state.probeAcked(
                    on: &path,
                    packetLen: mss,
                    packetNumber: packetNumber,
                    in: &eventContext
                )
            }
        }
    }

    // Handles an ICMPv4 Fragmentation Needed or ICMPv6 Packet Too Big message about a packet this
    // connection sent on `pathID`. `nextMTU` is the MTU the message reports, IP and UDP headers included.
    func packetTooBigReceived(
        nextMTU: Int,
        on pathID: MultiplexingPathIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        guard !state.isTerminal, isHandshakeConfirmed else {
            log.debug("Ignoring packet too big MTU \(nextMTU): handshake not confirmed or connection closing")
            return
        }
        let handled: Void? = withPathWork(pathID, replayingSendsIn: &eventContext) {
            (path: inout QUICPath, ctx) in
            guard path.pmtudIsEnabled else { return }
            path.withPMTUDState { (state: inout PMTUDState, path: inout QUICPath) in
                state.packetTooBigReceived(on: &path, nextMTU: nextMTU, in: &ctx)
            }
        }
        if handled == nil {
            log.debug("Ignoring packet too big MTU \(nextMTU): path \(pathID) is gone or borrowed")
        }
    }

    func acknowledgedKeepalive() {
        if unackedKeepaliveCount > 0 {
            unackedKeepaliveCount -= 1
        }
        log.info("Keep-alive packet acknowledged with \(unackedKeepaliveCount) outstanding")
        keepaliveAcknowledged()
    }

    func acknowledgedResetStream(streamID: QUICStreamID, in eventContext: inout NetworkContext.EventContext) {
        guard let flowID = flowIdentifier(forStreamID: streamID) else {
            log.error("RESET_STREAM acknowledged for unknown stream \(streamID)")
            return
        }

        performOnStream(flowID, in: &eventContext) { (stream: inout Flow, ctx: inout NetworkContext.EventContext) in
            guard stream.sendState != .resetReceived else {
                stream.log.debug("[S\(streamID)] duplicate RESET_STREAM ACK ignored")
                return
            }
            if stream.sendState == .send {
                stream.log.error(
                    "[S\(streamID)] in state send (resetSent? \(stream.resetSent))"
                )
            }
            stream.sendState = .resetReceived

            // Only close the stream when the receive side is also in a terminal state.
            if stream.receiveState.dataHasAlreadyBeenReceived {
                let error = NetworkError.posix(ECONNRESET)
                stream.close(errorCode: error, in: &ctx)
            }
        }
    }

    /// The flow for a stream ID, if the connection knows the stream and still holds it.
    func flowIdentifier(forStreamID streamID: QUICStreamID) -> MultiplexedFlowIdentifier? {
        guard let flowID = knownFlows[streamID], hasFlow(flowID) else {
            return nil
        }
        return flowID
    }

    func acknowledgedStream(
        flowID: MultiplexedFlowIdentifier,
        offset: UInt64,
        length: UInt64,
        isFinal: Bool,
        in eventContext: inout NetworkContext.EventContext
    ) {
        // We've previously sent this STREAM frame, so we're confident it's got
        // valid offset and length. However, it may be old or there may be gaps
        // that have not yet been ACKed.
        let acknowledged: Void? = performOnStream(flowID, in: &eventContext) {
            (stream: inout Flow, ctx: inout NetworkContext.EventContext) in
            let streamFinished = stream.send.buffer.acknowledgedSendData(
                offset: offset,
                length: length,
                log: stream.base.log
            )
            if isFinal {
                stream.peerAcknowledgedFIN = true
            }
            if streamFinished, stream.peerAcknowledgedFIN, stream.sendState != .dataReceived {
                stream.sendState = .dataReceived
                if !stream.closed, stream.receiveState.isTerminal {
                    // If both directions are closed, and all data is read, close the stream
                    stream.close(errorCode: stream.closeError, in: &ctx)
                }
            }
        }
        if acknowledged == nil {
            // We sent on this stream, but no longer "know" about it, somehow we got rid of it
            log.datapath("Acknowledgement for unknown flow \(flowID)")
        }
    }
}

// MARK: Connection Idle / Reuse

@available(Network 0.1.0, *)
extension QUICConnection {

    fileprivate func handleConnectionIdleForFlow(
        _ flowID: MultiplexedFlowIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        if withFlow(flowID, { (stream: inout Flow) in stream.applicationMarkedIdle = true }) != nil {
            flowsHaveEverMarkedIdle = true
        } else if withSecondaryFlow(
            flowID,
            { (datagramFlow: inout SecondaryFlow) in datagramFlow.applicationMarkedIdle = true }
        )
            != nil
        {
            flowsHaveEverMarkedIdle = true
        }
        checkConnectionIdle(unackedPacketCount: self.ack.unackedPacketCount, in: &eventContext)
    }

    fileprivate func handleConnectionReusedForFlow(
        _ flowID: MultiplexedFlowIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) {
        if withFlow(flowID, { (stream: inout Flow) in stream.applicationMarkedIdle = false }) != nil {
        } else {
            _ = withSecondaryFlow(flowID) { (datagramFlow: inout SecondaryFlow) in
                datagramFlow.applicationMarkedIdle = false
            }
        }
        checkConnectionIdle(unackedPacketCount: self.ack.unackedPacketCount, in: &eventContext)
    }

    fileprivate func connectionIsIdleForAllStreams(unackedPacketCount: Int) -> Bool {
        // Fast exit if no flow has marked idle
        guard flowsHaveEverMarkedIdle else {
            return false
        }

        // If there are pending send items, not idle
        if initialPendingItems.hasPendingItems || handshakePendingItems.hasPendingItems
            || applicationPendingItems.hasPendingItems
        {
            return false
        }

        // Check if any streams are non idle
        var someFlowIsNonIdle = false
        applyToAllFlows { stream in
            if !stream.applicationMarkedIdle {
                someFlowIsNonIdle = true
            }
        }
        if someFlowIsNonIdle {
            return false
        }
        applyToAllSecondaryFlows { (datagramFlow: inout SecondaryFlow) in
            if !datagramFlow.applicationMarkedIdle {
                someFlowIsNonIdle = true
            }
        }
        if someFlowIsNonIdle {
            return false
        }

        // Recovery has outstanding packets, not idle
        if recovery.hasOutstandingPackets {
            return false
        }

        // We owe the peer an ACK, either already queued or still waiting on the
        // delayed-ACK timer. A transmission is pending either way, so not idle.
        if unackedPacketCount > 0 {
            return false
        }

        // Everything is idle, return true
        return true
    }

    func checkConnectionIdle(unackedPacketCount: Int, in eventContext: inout NetworkContext.EventContext) {
        // If no flow has ever been marked idle, `connectionIsIdleForAllStreams`
        // can only return false, and since `path.reportedIdleEvent` is only
        // ever set inside this function, no path can have it set either.
        // The traversal below would be a guaranteed no-op, so skip it entirely.
        guard flowsHaveEverMarkedIdle else {
            return
        }
        // Looking at every stream cannot happen while one is borrowed
        guard !deferredWork.isFlowBorrowed else {
            deferredWork.deferIdleCheck()
            return
        }
        let isIdle = connectionIsIdleForAllStreams(unackedPacketCount: unackedPacketCount)
        // The events are delivered once the paths are no longer borrowed, since they reach other protocols
        var notifications:
            [(lower: BaseOutboundDatagramLinkage, identifier: InstanceIdentifier, event: ApplicationEvent)] = []
        applyToAllMutablePaths { (path: inout QUICPath) in
            let pathIsIdle = isIdle && !path.isProbing && !path.shouldSendPathResponses
            if pathIsIdle && !path.reportedIdleEvent {
                // Need to report idle
                path.reportedIdleEvent = true
                notifications.append((path.lower, path.identifier, .connectionIdle))
            } else if !pathIsIdle && path.reportedIdleEvent {
                // Need to report non-idle
                path.reportedIdleEvent = false
                notifications.append((path.lower, path.identifier, .connectionReused))
            }
        }
        for notification in notifications {
            notification.lower.invokeApplicationEvent(
                event: notification.event,
                for: notification.identifier,
                in: &eventContext
            )
        }
    }
}

// MARK: Connection ID Lifecycle

@available(Network 0.1.0, *)
extension QUICConnection {

    public func handleApplicationEvent(
        flow flowID: MultiplexedFlowIdentifier,
        event: ApplicationEvent,
        in eventContext: inout NetworkContext.EventContext
    ) -> HandleNetworkEventResult {
        if event == .connectionIdle {
            handleConnectionIdleForFlow(flowID, in: &eventContext)
            return .consumed
        }
        if event == .connectionReused {
            handleConnectionReusedForFlow(flowID, in: &eventContext)
            return .consumed
        }
        return handleApplicationEvent(event, in: &eventContext)
    }

    public func handleApplicationEvent(
        _ event: ApplicationEvent,
        in eventContext: inout NetworkContext.EventContext
    ) -> HandleNetworkEventResult {
        if event == .outboundDataBatchStart {
            // Start pending processing
            pendOutboundData = true
            return .consumed
        }

        if event == .outboundDataBatchEnd {
            // Stop pending processing, resume sending
            pendOutboundData = false
            sendFrames(in: &eventContext)
            migration.evaluatePathRecoveryTimer(connection: self, in: &eventContext)
            // The batch may have sent an ACK that was held for it, the last thing the connection owed
            checkConnectionIdle(unackedPacketCount: self.ack.unackedPacketCount, in: &eventContext)
            return .consumed
        }

        guard let quicEvent = event.quicEvent else {
            return .unconsumed
        }

        switch quicEvent {
        case .announceNewInboundConnectionID(let connectionID, let statelessResetToken):
            log.info("Announcing new CID \(connectionID) to the peer")
            announceNewConnectionID(connectionID, statelessResetToken: statelessResetToken, in: &eventContext)
            // The NEW_CONNECTION_ID frame is queued, not sent: send it now rather than waiting for
            // unrelated traffic or an ACK timer to flush it.
            sendFrames(in: &eventContext)
        case .retireOutboundConnectionID(let connectionID):
            log.info("Retire outbound CID \(connectionID) to the peer")
            sendRetireConnectionIDFrame(connectionID, in: &eventContext)
        case .updateMaximumBidirectionalStreams(let maximumStreams):
            log.info("Updating maximum bidirectional streams: \(maximumStreams)")
            updateMaxBidirectionalStreamsFromApplication(maximumStreams, in: &eventContext)
        case .updateMaximumUnidirectionalStreams(let maximumStreams):
            log.info("Updating maximum unidirectional streams: \(maximumStreams)")
            updateMaxUnidirectionalStreamsFromApplication(maximumStreams, in: &eventContext)
        }

        return .consumed
    }

    func announceNewConnectionID(
        _ connectionID: QUICConnectionID,
        statelessResetToken: QUICStatelessResetToken,
        in eventContext: inout NetworkContext.EventContext
    ) {
        guard localCIDs.activeConnectionIDLimit > localCIDs.count else {
            // Not allowed to send more
            return
        }

        do {
            let newCIDSequenceNumber = nextLocalCIDSequenceNumber
            // Add the new CID to the list of local CIDs
            try localCIDs.insert(
                sequenceNumber: newCIDSequenceNumber,
                connectionID: connectionID,
                token: statelessResetToken,
                used: false
            )

            nextLocalCIDSequenceNumber += 1

            // Send a NEW_CONNECTION_ID frame. For now, don't retire any
            // previous sequence numbers.
            withPendingItemsForKeyState {
                $0.addNewConnectionID(
                    FrameNewConnectionID(
                        sequence: newCIDSequenceNumber,
                        retirePriorToSequence: 0,
                        connectionID: connectionID,
                        statelessResetToken: statelessResetToken
                    )
                )
            }

            deliverNetworkProtocolEvent(
                flow: .allFlows,
                event: .init(quicEvent: .newInboundConnectionID(connectionID)),
                in: &eventContext
            )
        } catch {
            log.error("Error adding a new local CID: \(error)")
        }
    }

    // Create and announce new CIDs, if allowed
    func announceNewConnectionIDs(
        count: Int = Constants.defaultMaxConnectionIDs,
        in eventContext: inout NetworkContext.EventContext
    ) {
        // Asked to not automatically announce
        guard !disableAutomaticNewConnectionIDs else {
            return
        }

        // Only send new CIDs if using non-zero lengths
        guard localCIDLength > 0 else { return }

        guard localCIDs.activeConnectionIDLimit > localCIDs.count else {
            // Not allowed to send more
            return
        }

        let remainingLimit = localCIDs.activeConnectionIDLimit - localCIDs.count
        let cidCountToAnnounce = min(remainingLimit, count)

        log.info("Sending \(cidCountToAnnounce) new CIDs to the peer")
        for _ in 0..<cidCountToAnnounce {
            // Generate CID, matching original length
            let newCID = QUICConnectionID(localCIDLength)
            let token = QUICStatelessResetToken()
            announceNewConnectionID(newCID, statelessResetToken: token, in: &eventContext)
        }
    }

    @inline(never)
    func processNewConnectionIDFrame(
        _ frame: FrameNewConnectionID,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        // A current path whose route went away has given up its CID, but only a CID that is
        // not zero-length is ever given up.
        guard
            let hasZeroLengthDCID = withCurrentPath({ (path: inout QUICPath) -> Bool in
                path.dcid?.length == 0
            })
        else { return false }
        guard !hasZeroLengthDCID else {
            // Closing tears the paths down, so it runs once the path is no longer borrowed
            log.error(
                "Received NEW_CONNECTION_ID frame for connection with zero-length DCID"
            )
            close(
                with: .protocolViolation,
                "NEW_CONNECTION_ID on a zero-length CID connection",
                in: &eventContext
            )
            return false
        }
        if let currentCID = self.remoteCIDs.find(connectionID: frame.connectionID) {
            // If an endpoint receives a NEW_CONNECTION_ID frame that
            // repeats a previously issued connection ID with a different
            // Stateless Reset Token or a different sequence number, the
            // endpoint MAY treat that receipt as a connection error of type
            // PROTOCOL_VIOLATION.
            if currentCID.sequenceNumber != frame.sequence
                || currentCID.token != frame.statelessResetToken
            {
                let error =
                    "Received NEW_CONNECTION_ID frame with reused CID but different token or sequence"
                log.error(error)
                close(with: .protocolViolation, error, in: &eventContext)
                return false
            }
            // Otherwise, the peer resent the same info. Ignore it
            return true
        }

        // The frame parser has already rejected a Retire Prior To greater than the Sequence Number,
        // with FRAME_ENCODING_ERROR.

        // Stop tracking sequence numbers below Retire Prior To. The peer may never resend a lost
        // frame for one of them, and a gap left there would fill `receivedRemoteCIDSequenceNumbers`
        // with every later number until the connection closes below.
        receivedRemoteCIDSequenceNumbers.advance(to: frame.retirePriorToSequence)

        // A frame below the largest Retire Prior To skips this check. Its sequence number may never
        // have been received, so RFC 9000 §19.15 requires retiring it, which happens further down.
        if frame.sequence >= retiredRemoteCIDSequenceNumberThreshold {
            // A sequence number seen before whose CID is no longer active was retired by us, so this
            // frame is a retransmission. Ignore it: RFC 9000 §19.15 forbids treating it as an error,
            // and it must not count against the limit below.
            if receivedRemoteCIDSequenceNumbers.contains(frame.sequence) {
                guard remoteCIDs.find(sequenceNumber: frame.sequence) != nil else {
                    log.debug("Ignoring NEW_CONNECTION_ID for retired sequence \(frame.sequence)")
                    return true
                }
            } else if !receivedRemoteCIDSequenceNumbers.insert(
                frame.sequence,
                maximumOutOfOrder: 2 * remoteCIDs.activeConnectionIDLimit
            ) {
                // The peer must number its CIDs consecutively. This many arriving ahead of a missing
                // one can't be explained by loss or reordering.
                let error = "NEW_CONNECTION_ID: too many sequence numbers received above a missing one"
                log.error(error)
                close(with: .connectionIDLimitError, error, in: &eventContext)
                return false
            }
        }

        // RFC 9000 §5.1.2:
        //
        // An endpoint SHOULD allow for sending and tracking a number of
        // RETIRE_CONNECTION_ID frames of at least twice the value of the
        // active_connection_id_limit transport parameter. An endpoint MUST
        // NOT forget a connection ID without retiring it, though it MAY choose
        // to treat having connection IDs in need of retirement that exceed this
        // limit as a connection error of type CONNECTION_ID_LIMIT_ERROR.
        //
        // RETIRE_CONNECTION_ID frames only leave the queue once they are sent.
        // Count what this frame would queue below before queueing any of it:
        // one for each connection ID under its Retire Prior To, and one for
        // its own connection ID if an earlier frame already retired that
        // sequence number. A frame that queues nothing is always accepted.
        let queuedRetireCount =
            withPendingItemsForKeyState { $0.retireConnectionIDs.count } + queuedRetireConnectionIDSequences.count
        var newRetireCount = remoteCIDs.managedConnectionIDs.count(where: {
            $0.sequenceNumber < frame.retirePriorToSequence
        })
        if frame.sequence < retiredRemoteCIDSequenceNumberThreshold {
            newRetireCount += 1
        }
        if newRetireCount > 0 && queuedRetireCount + newRetireCount > 2 * remoteCIDs.activeConnectionIDLimit {
            log.error(
                "Received NEW_CONNECTION_ID frame retiring \(newRetireCount) connection IDs with \(queuedRetireCount) RETIRE_CONNECTION_ID frames queued"
            )
            close(
                with: .connectionIDLimitError,
                "NEW_CONNECTION_ID: too many connection IDs to retire",
                in: &eventContext
            )
            return false
        }

        // RFC9000:
        // "Upon receipt of an increased Retire Prior To field, the peer MUST
        // stop using the corresponding connection IDs and retire them with
        //  RETIRE_CONNECTION_ID frames before adding the newly provided
        // connection ID to the set of active connection IDs. This ordering
        // allows an endpoint to replace all active connection IDs without the
        // possibility of a peer having no available connection IDs and without
        // exceeding the limit the peer sets in the active_connection_id_limit
        // transport parameter"
        let retiredCIDs = remoteCIDs.retire(priorTo: frame.retirePriorToSequence)
        for retiredCID in retiredCIDs {
            // Send a protocol notification up the stack
            deliverNetworkProtocolEvent(
                flow: .allFlows,
                event: .init(
                    quicEvent: .retiredOutboundConnectionID(
                        retiredCID.connectionID,
                        statelessResetToken: retiredCID.token
                    )
                ),
                in: &eventContext
            )

            // Send a frame to retire the connection ID
            withPendingItemsForKeyState {
                $0.addRetireConnectionID(
                    FrameRetireConnectionID(sequence: retiredCID.sequenceNumber)
                )
            }
        }

        // An endpoint that receives a NEW_CONNECTION_ID frame with a sequence
        // number smaller than the Retire Prior To field of a previously
        // received NEW_CONNECTION_ID frame MUST send a corresponding
        // RETIRE_CONNECTION_ID frame that retires the newly received
        // connection ID, unless it has already done so for that sequence number.
        if frame.retirePriorToSequence > retiredRemoteCIDSequenceNumberThreshold {
            retiredRemoteCIDSequenceNumberThreshold = frame.retirePriorToSequence
        }
        if frame.sequence < retiredRemoteCIDSequenceNumberThreshold {
            // Send a frame to retire the connection ID
            log.info("Immediately retiring connection ID with sequence \(frame.sequence)")
            withPendingItemsForKeyState {
                $0.addRetireConnectionID(
                    FrameRetireConnectionID(sequence: frame.sequence)
                )
            }
            return true
        }

        // RFC 9000 §5.1.1: "After processing a NEW_CONNECTION_ID frame and adding and retiring
        // active connection IDs, if the number of active connection IDs exceeds the value
        // advertised in its active_connection_id_limit transport parameter, an endpoint MUST close
        // the connection with an error of type CONNECTION_ID_LIMIT_ERROR."
        // Retire Prior To has already been applied above. A frame whose sequence number is already
        // active adds no CID, so it is not counted here; the insert below rejects it.
        let cidLimit = remoteCIDs.activeConnectionIDLimit
        if remoteCIDs.count >= cidLimit, remoteCIDs.find(sequenceNumber: frame.sequence) == nil {
            let error = "NEW_CONNECTION_ID: exceeds active_connection_id_limit (\(cidLimit))"
            log.error(error)
            close(with: .connectionIDLimitError, error, in: &eventContext)
            return false
        }
        var insertedCID = false
        do {
            try remoteCIDs.insert(
                sequenceNumber: frame.sequence,
                connectionID: frame.connectionID,
                token: frame.statelessResetToken,
                used: false
            )
            insertedCID = true
            deliverNetworkProtocolEvent(
                flow: .allFlows,
                event: .init(
                    quicEvent: .newOutboundConnectionID(
                        frame.connectionID,
                        statelessResetToken: frame.statelessResetToken
                    )
                ),
                in: &eventContext
            )
        } catch {
            // RFC 9000: 19.15:
            // Transmission errors, timeouts, and retransmissions might cause the same NEW_CONNECTION_ID frame
            // to be received multiple times. Receipt of the same frame multiple times MUST NOT be treated as
            // a connection error. A receiver can use the sequence number supplied in the NEW_CONNECTION_ID
            // frame to handle receiving the same NEW_CONNECTION_ID frame multiple times.
            log.debug(
                "Unable to insert received NEW_CONNECTION_ID, may be a duplicate: \(error)"
            )
        }

        // Re-point the path only after the insert above: the CID this frame supplies may be
        // the only replacement left for a DCID it retired.
        let repointedCurrentPath = withCurrentPath { (path: inout QUICPath) -> Bool in
            if retiredCIDs.contains(where: { $0.connectionID == path.dcid }) {
                guard assignNewDCID(to: &path, in: &eventContext) else {
                    log.error("Asked to retire current DCID but could not allocate a new DCID")
                    close(
                        with: .internalError,
                        "NEW_CONNECTION_ID: unable to allocate a new DCID",
                        in: &eventContext
                    )
                    return false
                }
            }
            return true
        }
        guard repointedCurrentPath ?? false else {
            return false
        }
        replaceRetiredDCIDs(retiredCIDs, in: &eventContext)
        if insertedCID {
            runMigrationStrategyForPathsAwaitingCID(in: &eventContext)
        }
        return true
    }

    // Gives the other paths that were using a CID the peer just retired a new one, so that they
    // keep their state. A path that cannot get one gives up the retired CID and waits for another.
    private func replaceRetiredDCIDs(
        _ retiredCIDs: [ManagedConnectionID],
        in eventContext: inout NetworkContext.EventContext
    ) {
        guard !retiredCIDs.isEmpty else {
            return
        }
        var pathIDs: [MultiplexingPathIdentifier] = []
        let currentPathID = self.currentPathID
        applyToAllPaths { (path: borrowing QUICPath) in
            if path.pathIdentifier != currentPathID, path.state.holdsCID, !path.hasPreAssignedCIDs,
                retiredCIDs.contains(where: { $0.connectionID == path.dcid })
            {
                pathIDs.append(path.pathIdentifier)
            }
        }
        for pathID in pathIDs {
            _ = withPath(pathID) { (path: inout QUICPath) in
                if !assignNewDCID(to: &path, in: &eventContext) {
                    log.info("No CID to replace the one retired on path \(path.pathIdentifier)")
                    path.state = .routeEstablished
                }
            }
        }
    }

    // A path that could not get a CID waits in `routeEstablished`. Each new CID is a chance for it
    // to get one.
    private func runMigrationStrategyForPathsAwaitingCID(in eventContext: inout NetworkContext.EventContext) {
        var events: [MigrationEvent] = []
        applyToAllPaths { (path: borrowing QUICPath) in
            if path.state == .routeEstablished {
                events.append(.pathChanged(path.pathIdentifier))
            }
        }
        guard !events.isEmpty else {
            return
        }
        runMigrationStrategy(events: events, in: &eventContext)
    }

    // For inbound (local) CIDs
    func retireConnectionID(sequenceNumber: UInt64, in eventContext: inout NetworkContext.EventContext) {
        if let retiredCID = localCIDs.retire(sequenceNumber: sequenceNumber) {
            deliverNetworkProtocolEvent(
                flow: .allFlows,
                event: .init(quicEvent: .retiredInboundConnectionID(retiredCID)),
                in: &eventContext
            )

            if localCIDs.count < localCIDs.activeConnectionIDLimit {
                announceNewConnectionIDs(count: 1, in: &eventContext)
            }
        }
    }

    // For inbound (local) CIDs
    func retireConnectionID(
        _ cid: QUICConnectionID,
        in eventContext: inout NetworkContext.EventContext
    ) -> UInt64? {
        guard let managedCID = localCIDs.find(connectionID: cid) else {
            return nil
        }
        let sequenceNumber = managedCID.sequenceNumber
        retireConnectionID(sequenceNumber: sequenceNumber, in: &eventContext)
        return sequenceNumber
    }

    // For outbound (remote) CIDs
    func sendRetireConnectionIDFrame(_ cid: QUICConnectionID, in eventContext: inout NetworkContext.EventContext) {
        guard let retiredCID = remoteCIDs.retire(connectionID: cid) else {
            return
        }

        // Send a protocol notification up the stack
        deliverNetworkProtocolEvent(
            flow: .allFlows,
            event: .init(
                quicEvent: .retiredOutboundConnectionID(retiredCID.connectionID, statelessResetToken: retiredCID.token)
            ),
            in: &eventContext
        )

        withPendingItemsForKeyState {
            $0.addRetireConnectionID(
                FrameRetireConnectionID(sequence: retiredCID.sequenceNumber)
            )
        }
        sendFrames(in: &eventContext)
    }

    @inline(never)
    func processRetireConnectionIDFrame(
        _ frame: FrameRetireConnectionID,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        // An endpoint cannot send this frame if it was provided with a zero-
        // length connection ID by its peer. An endpoint that provides a zero-
        // length connection ID MUST treat receipt of a RETIRE_CONNECTION_ID
        // frame as a connection error of type PROTOCOL_VIOLATION.
        guard localCIDLength > 0 else {
            log.error(
                "Received RETIRE_CONNECTION_ID frame for connection with zero-length SCID"
            )
            close(
                with:
                    .protocolViolation,
                "RETIRE_CONNECTION_ID on a zero-length CID connection",
                in: &eventContext
            )
            return false
        }

        // RFC 9000 §19.16:
        //
        // Receipt of a RETIRE_CONNECTION_ID frame containing a sequence number
        // greater than any previously sent to the peer MUST be treated as a
        // connection error of type PROTOCOL_VIOLATION.
        if frame.sequence > largestSentLocalCIDSequenceNumber {
            log.error(
                "Received RETIRE_CONNECTION_ID with sequence number greater than what we have ever sent in a NEW_CONNECTION_ID"
            )
            close(with: .protocolViolation, "RETIRE_CONNECTION_ID: invalid sequence number", in: &eventContext)
            return false
        }

        retireConnectionID(sequenceNumber: frame.sequence, in: &eventContext)

        return true
    }
}

/// The packets of a burst that have been built and queued for sending but not yet sealed, in the order they
/// were built. Their frames are the last frames of the path's send queue.
///
/// A burst builds its packets into the batch and `QUICConnection` seals them together. When the batch is
/// not enabled, each packet is sealed as soon as it is built.
@available(Network 0.1.0, *)
struct DeferredSealBatch: ~Copyable {
    let isEnabled: Bool
    var packets = NetworkUniqueDeque<Packet>()

    init(isEnabled: Bool) {
        self.isEnabled = isEnabled
    }
}

// MARK: Stats Proccesing

@available(Network 0.1.0, *)
extension QUICConnection {
    func synchronizeStats() {}
}

// MARK: Path Challenge processing

@available(Network 0.1.0, *)
extension QUICConnection {
    @discardableResult
    @inline(never)
    func handlePathChallengeFrame(
        _ frame: FramePathChallenge,
        pathID: MultiplexingPathIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        let challenge = frame.data
        _ = withPath(pathID) { (path: inout QUICPath) in
            path.handlePathChallenge(challenge, in: &eventContext)
        }
        return true
    }

    /// Handles the answer to a PATH_CHALLENGE on a path. Only this path changes, from probing to validated;
    /// the migration strategy looks at every path, so it runs once the path is no longer borrowed. While a
    /// packet is being handled it is held back until the packet is done.
    func handlePathChallengeResponse(
        path pathID: MultiplexingPathIdentifier,
        data: UInt64,
        in eventContext: inout NetworkContext.EventContext
    ) {
        let validated =
            withPath(pathID) { (path: inout QUICPath) -> Bool in
                let validated = path.handlePathChallengeResponse(data, in: &eventContext)
                forwardMigrationTimerResetRequest(from: &path)
                return validated
            } ?? false
        if validated {
            runMigrationStrategy(events: [.pathChanged(pathID)], in: &eventContext)
        }
    }

    @discardableResult
    @inline(never)
    func handlePathChallengeResponseFrame(
        _ frame: FramePathResponse,
        pathID: MultiplexingPathIdentifier,
        in eventContext: inout NetworkContext.EventContext
    ) -> Bool {
        handlePathChallengeResponse(path: pathID, data: frame.data, in: &eventContext)
        return true
    }
}

// MARK: Test support

@available(Network 0.1.0, *)
extension QUICConnection {
    /// Disables active migration on a connection built outside a protocol stack, for tests only.
    func disableActiveMigrationFromExternalTest() {
        migration.disableActiveMigration()
    }
}

#else
@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public final class QUICConnection: ProtocolInstance {
    public private(set) var context: NetworkContext
    public init(context: NetworkContext) {
        self.context = context
        self.identifier = InstanceIdentifier(context: context, eventManager: &self.eventManager)
    }
    public var identifier: InstanceIdentifier
    public var eventManager = ProtocolEventManager()

    /// Tears down a connection built outside a protocol stack, for tests only.
    ///
    /// The stub registers an event state like the real connection does, so it has to offer the same
    /// way of handing it back: a caller that drops one while it is still registered trips a
    /// precondition in the event manager, whether or not Swift QUIC is built.
    public func destroyFromExternalTest() {
        fromExternal { eventContext in
            unregisterEventManager(in: &eventContext)
        }
    }
}
#endif
