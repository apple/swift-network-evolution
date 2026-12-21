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

#if canImport(Synchronization)
internal import Synchronization
#endif

enum MultipathVersion: UInt8 {
    case version_0 = 0
    case version_1 = 1
}

@_spi(Essentials)
@available(Network 0.1.0, *)
public struct TCPProtocol: NetworkProtocol {
    public typealias Options = TCPOptions
    public typealias Metadata = TCPMetadata

    static public var headerLength: Int {
        MemoryLayout<UInt8>.size * 20
        // TCP Header
        // Source Port: UInt16
        // Destination Port: UInt16
        // Sequence Number: UInt32
        // ACK Number: UInt32
        // Offset and Flags: UInt15
        // Window: UInt16
        // Checksum: UInt16
        // Urgent Pointer: UInt16
    }

    // Byte offset of checksum within the TCP header.
    static public var checksumFieldOffset: Int {
        16
    }

    public struct TCPOptions: PerProtocolOptions, Sendable {

        internal var _maximumSegmentSize: UInt32 = 0
        public var maximumSegmentSize: UInt32 {
            get { self._maximumSegmentSize }
            set { self._maximumSegmentSize = newValue }
        }

        // Kept next to _maximumSegmentSize so the two UInt32s share a slot ahead of the
        // 8-byte durations instead of each being padded out.
        internal var _keepaliveCount: UInt32 = 0
        public var keepaliveCount: UInt32 {
            get { self._keepaliveCount }
            set { self._keepaliveCount = newValue }
        }

        internal var _connectionTimeout: NetworkDuration = .zero
        public var connectionTimeout: NetworkDuration {
            get { self._connectionTimeout }
            set { self._connectionTimeout = newValue }
        }

        internal var _persistTimeout: NetworkDuration = .zero
        public var persistTimeout: NetworkDuration {
            get { self._persistTimeout }
            set { self._persistTimeout = newValue }
        }

        internal var _retransmitConnectionDropTime: NetworkDuration = .zero
        public var retransmitConnectionDropTime: NetworkDuration {
            get { self._retransmitConnectionDropTime }
            set { self._retransmitConnectionDropTime = newValue }
        }

        internal var _keepaliveIdleTime: NetworkDuration = .zero
        public var keepaliveIdleTime: NetworkDuration {
            get { self._keepaliveIdleTime }
            set { self._keepaliveIdleTime = newValue }
        }

        internal var _keepaliveInterval: NetworkDuration = .zero
        public var keepaliveInterval: NetworkDuration {
            get { self._keepaliveInterval }
            set { self._keepaliveInterval = newValue }
        }

        internal var _maxPacingRate: UInt64 = 0
        public var maxPacingRate: UInt64 {
            get { self._maxPacingRate }
            set { self._maxPacingRate = newValue }
        }

        internal var multipathVersion: MultipathVersion = .version_1
        // nil = default
        // true = enabled
        // false = disabled
        public var enableL4S: Bool?

        // Flag setters / getters

        public var reduceBuffering: Bool {
            get { flags.contains(.reduceBuffering) }
            set { if newValue { flags.insert(.reduceBuffering) } else { flags.remove(.reduceBuffering) } }
        }
        public var noDelay: Bool {
            get { flags.contains(.noDelay) }
            set { if newValue { flags.insert(.noDelay) } else { flags.remove(.noDelay) } }
        }
        public var noTimewait: Bool {
            get { flags.contains(.noTimewait) }
            set { if newValue { flags.insert(.noTimewait) } else { flags.remove(.noTimewait) } }
        }
        public var noPush: Bool {
            get { flags.contains(.noPush) }
            set { if newValue { flags.insert(.noPush) } else { flags.remove(.noPush) } }
        }
        public var noOptions: Bool {
            get { flags.contains(.noOptions) }
            set { if newValue { flags.insert(.noOptions) } else { flags.remove(.noOptions) } }
        }
        public var enableKeepalive: Bool {
            get { flags.contains(.enableKeepalive) }
            set { if newValue { flags.insert(.enableKeepalive) } else { flags.remove(.enableKeepalive) } }
        }
        public var enableKeepaliveOffload: Bool {
            get { flags.contains(.enableKeepaliveOffload) }
            set { if newValue { flags.insert(.enableKeepaliveOffload) } else { flags.remove(.enableKeepaliveOffload) } }
        }
        public var disableAckStretching: Bool {
            get { flags.contains(.disableAckStretching) }
            set { if newValue { flags.insert(.disableAckStretching) } else { flags.remove(.disableAckStretching) } }
        }
        public var disableBlackholeDetection: Bool {
            get { flags.contains(.noOptions) }
            set {
                if newValue {
                    flags.insert(.disableBlackholeDetection)
                } else {
                    flags.remove(.disableBlackholeDetection)
                }
            }
        }
        public var enableBackgroundTrafficManagement: Bool {
            get { flags.contains(.enableBackgroundTrafficManagement) }
            set {
                if newValue {
                    flags.insert(.enableBackgroundTrafficManagement)
                } else {
                    flags.remove(.enableBackgroundTrafficManagement)
                }
            }
        }
        public var retransmitFinDrop: Bool {
            get { flags.contains(.retransmitFinDrop) }
            set { if newValue { flags.insert(.retransmitFinDrop) } else { flags.remove(.retransmitFinDrop) } }
        }
        public var enableFastOpen: Bool {
            get { flags.contains(.enableFastOpen) }
            set { if newValue { flags.insert(.enableFastOpen) } else { flags.remove(.enableFastOpen) } }
        }
        public var noFastOpenCookie: Bool {
            get { flags.contains(.noFastOpenCookie) }
            set { if newValue { flags.insert(.noFastOpenCookie) } else { flags.remove(.noFastOpenCookie) } }
        }
        public var fastOpenForceEnable: Bool {
            get { flags.contains(.fastOpenForceEnable) }
            set { if newValue { flags.insert(.fastOpenForceEnable) } else { flags.remove(.fastOpenForceEnable) } }
        }
        public var disableECN: Bool {
            get { flags.contains(.disableECN) }
            set { if newValue { flags.insert(.disableECN) } else { flags.remove(.disableECN) } }
        }
        public var resetLocalPort: Bool {
            get { flags.contains(.resetLocalPort) }
            set { if newValue { flags.insert(.resetLocalPort) } else { flags.remove(.resetLocalPort) } }
        }

        struct Flags: OptionSet {
            public init(rawValue: Self.RawValue) {
                self.rawValue = rawValue
            }
            public var rawValue: UInt32
            static public let reduceBuffering = TCPOptions.Flags(rawValue: 1 << 0)
            static public let noDelay = TCPOptions.Flags(rawValue: 1 << 1)
            static public let noTimewait = TCPOptions.Flags(rawValue: 1 << 2)
            static public let noPush = TCPOptions.Flags(rawValue: 1 << 3)
            static public let noOptions = TCPOptions.Flags(rawValue: 1 << 4)
            static public let enableKeepalive = TCPOptions.Flags(rawValue: 1 << 5)
            static public let enableKeepaliveOffload = TCPOptions.Flags(rawValue: 1 << 6)
            static public let disableAckStretching = TCPOptions.Flags(rawValue: 1 << 7)
            static public let disableBlackholeDetection = TCPOptions.Flags(rawValue: 1 << 8)
            static public let enableBackgroundTrafficManagement = TCPOptions.Flags(rawValue: 1 << 9)
            static public let retransmitFinDrop = TCPOptions.Flags(rawValue: 1 << 10)
            static public let enableFastOpen = TCPOptions.Flags(rawValue: 1 << 11)
            static public let useTFOHasBeenSet = TCPOptions.Flags(rawValue: 1 << 12)
            static public let noFastOpenCookie = TCPOptions.Flags(rawValue: 1 << 13)
            static public let fastOpenForceEnable = TCPOptions.Flags(rawValue: 1 << 14)
            static public let disableECN = TCPOptions.Flags(rawValue: 1 << 15)
            static public let resetLocalPort = TCPOptions.Flags(rawValue: 1 << 16)

        }
        var flags: Flags = Flags()

        public init() {
            // Create with reduceBuffering enabled
            flags.insert(.reduceBuffering)
        }

        public func serialize() -> [UInt8]? {
            nil
        }
        public var serializeInParameters: Bool {
            false
        }
        public func deepCopy() -> TCPOptions {
            self
        }
        public func isEqual(to other: TCPOptions, for: ProtocolCompareMode) -> Bool {
            self == other
        }
    }

    public class TCPMetadata: PerProtocolMetadata {
        /// The socket operations that the upper layer reaches through the standard TCP option callbacks.
        ///
        /// The C callbacks and the opaque handle they operate on are bound together once, in the unsafe initializer,
        /// so that everything stored and called afterwards is an ordinary Swift closure.
        struct TCPOptionCallbacks: Equatable {
            let getReceiveBufferSize: (() -> UInt32)?
            let getSendBufferSize: (() -> UInt32)?
            let resetKeepalives: ((_ enable: Bool, _ count: UInt32, _ idleTime: UInt32, _ interval: UInt32) -> Int32)?
            let setNoDelay: ((_ noDelay: Bool) -> Int32)?
            let setNoPush: ((_ noPush: Bool) -> Int32)?
            let setNoWakeFromSleep: ((_ noWakeFromSleep: Bool) -> Int32)?
            let setMaxPacingRate: ((_ maxPacingRate: UInt64) -> Int32)?

            /// Binds each callback to `handle`. The callbacks must be safe to call with `handle` until the
            /// callbacks are discarded.
            @unsafe
            init(
                handle: UnsafeMutableRawPointer,
                get_receive_buffer_size: (@convention(c) (UnsafeMutableRawPointer?) -> UInt32)?,
                get_send_buffer_size: (@convention(c) (UnsafeMutableRawPointer?) -> UInt32)?,
                reset_keepalives: (@convention(c) (UnsafeMutableRawPointer?, Bool, UInt32, UInt32, UInt32) -> Int32)?,
                set_no_delay: (@convention(c) (UnsafeMutableRawPointer?, Bool) -> Int32)?,
                set_no_push: (@convention(c) (UnsafeMutableRawPointer?, Bool) -> Int32)?,
                set_no_wake_from_sleep: (@convention(c) (UnsafeMutableRawPointer?, Bool) -> Int32)?,
                set_max_pacing_rate: (@convention(c) (UnsafeMutableRawPointer?, UInt64) -> Int32)?
            ) {
                self.getReceiveBufferSize = unsafe get_receive_buffer_size.map { callback in
                    { unsafe callback(handle) }
                }
                self.getSendBufferSize = unsafe get_send_buffer_size.map { callback in { unsafe callback(handle) } }
                self.resetKeepalives = unsafe reset_keepalives.map { callback in
                    { enable, count, idleTime, interval in unsafe callback(handle, enable, count, idleTime, interval) }
                }
                self.setNoDelay = unsafe set_no_delay.map { callback in
                    { noDelay in unsafe callback(handle, noDelay) }
                }
                self.setNoPush = unsafe set_no_push.map { callback in { noPush in unsafe callback(handle, noPush) } }
                self.setNoWakeFromSleep = unsafe set_no_wake_from_sleep.map { callback in
                    { noWakeFromSleep in unsafe callback(handle, noWakeFromSleep) }
                }
                self.setMaxPacingRate = unsafe set_max_pacing_rate.map { callback in
                    { maxPacingRate in unsafe callback(handle, maxPacingRate) }
                }
            }

            static func == (
                lhs: TCPProtocol.TCPMetadata.TCPOptionCallbacks,
                rhs: TCPProtocol.TCPMetadata.TCPOptionCallbacks
            ) -> Bool {
                // Equatable for structs with C-callbacks will not work.
                // TCPMetadata needs to conform to Equatable though because PerProtocolMetadata does.
                false
            }
        }

        let mutex = NetworkMutex(())
        var callbacks: TCPOptionCallbacks?

        public init() {}

        public func isEqual(to other: TCPMetadata, for: ProtocolCompareMode) -> Bool { true }

        public static func == (lhs: borrowing TCPProtocol.TCPMetadata, rhs: borrowing TCPProtocol.TCPMetadata) -> Bool {
            lhs.isEqual(to: rhs, for: .equal)
        }

        public func getReceiveBufferSize() -> UInt32 {
            guard let getReceiveBufferSize = self.callbacks?.getReceiveBufferSize else {
                Logger.proto.error("TCPMetadata callbacks not setup for getReceiveBufferSize")
                return 0
            }
            return mutex.withLock { _ in getReceiveBufferSize() }
        }

        public func getSendBufferSize() -> UInt32 {
            guard let getSendBufferSize = self.callbacks?.getSendBufferSize else {
                Logger.proto.error("TCPMetadata callbacks not setup for getSendBufferSize")
                return 0
            }
            return mutex.withLock { _ in getSendBufferSize() }
        }

        public func resetKeepalives(
            enableKeepalives: Bool,
            count: UInt32,
            idleTime: NetworkDuration,
            interval: NetworkDuration
        ) -> Int32 {
            guard let resetKeepalives = self.callbacks?.resetKeepalives else {
                Logger.proto.error("TCPMetadata callbacks not setup for resetKeepalives")
                return 0
            }
            return mutex.withLock { _ in
                resetKeepalives(
                    enableKeepalives,
                    count,
                    UInt32(clamping: idleTime.seconds),
                    UInt32(clamping: interval.seconds)
                )
            }
        }

        public func setNoDelay(noDelay: Bool) -> Int32 {
            guard let setNoDelay = self.callbacks?.setNoDelay else {
                Logger.proto.error("TCPMetadata callbacks not setup for setNoDelay")
                return 0
            }
            return mutex.withLock { _ in setNoDelay(noDelay) }
        }

        public func setNoPush(noPush: Bool) -> Int32 {
            guard let setNoPush = self.callbacks?.setNoPush else {
                Logger.proto.error("TCPMetadata callbacks not setup for setNoPush")
                return 0
            }
            return mutex.withLock { _ in setNoPush(noPush) }
        }

        public func setNoWakeFromSleep(noWakeFromSleep: Bool) -> Int32 {
            guard let setNoWakeFromSleep = self.callbacks?.setNoWakeFromSleep else {
                Logger.proto.error("TCPMetadata callbacks not setup for setNoWakeFromSleep")
                return 0
            }
            return mutex.withLock { _ in setNoWakeFromSleep(noWakeFromSleep) }
        }

        public func setMaxPacingRate(maxPacingRate: UInt64) -> Int32 {
            guard let setMaxPacingRate = self.callbacks?.setMaxPacingRate else {
                Logger.proto.error("TCPMetadata callbacks not setup for setMaxPacingRate")
                return 0
            }
            return mutex.withLock { _ in setMaxPacingRate(maxPacingRate) }
        }
    }

    final class TCPInstance: OneToOneStreamToDatagramProtocol, TimerSchedulable {

        typealias UpperProtocol = BaseInboundStreamLinkage
        typealias LowerProtocol = BaseOutboundDatagramLinkage

        var upper = UpperProtocol()
        var lower = LowerProtocol()

        private(set) var context: NetworkContext
        init(context: NetworkContext) {
            self.context = context
            self.identifier = InstanceIdentifier(context: context, eventManager: &self.eventManager)
        }
        var identifier: InstanceIdentifier
        var passthroughEvents = false
        var log = NetworkLoggerState()
        var eventManager = ProtocolEventManager()
        let timerReference = TimerReference()
        func setup(
            remote: Endpoint?,
            local: Endpoint?,
            parameters: Parameters?,
            path: PathProperties?
        ) throws(NetworkError) {
            throw NetworkError.posix(ENOTSUP)
        }
        func wakeup(in eventContext: inout NetworkContext.EventContext) {}
        func receiveStreamData(
            minimumBytes: Int,
            maximumBytes: Int,
            in eventContext: inout NetworkContext.EventContext
        ) throws(NetworkError) -> FrameArray? { nil }
        func getOutboundStreamDataRoomAvailable(
            in eventContext: inout NetworkContext.EventContext
        ) throws(NetworkError) -> Int { 0 }
        func sendStreamData(
            _ streamData: consuming FrameArray,
            in eventContext: inout NetworkContext.EventContext
        ) throws(NetworkError) {}
        #if !NETWORK_EMBEDDED
        var metadata: AbstractProtocolMetadata? { nil }
        #endif
    }

    public init() {}
    public func newPerProtocolOptions() -> TCPOptions? { TCPOptions() }
    public func newPerProtocolOptions(from existing: TCPOptions) -> TCPOptions { existing }
    public func newPerProtocolOptions(from serializedBytes: [UInt8]) -> TCPOptions? { nil }
    public func newPerProtocolMetadata() -> TCPMetadata? { TCPMetadata() }

    static let identifier = ProtocolIdentifier(name: "tcp", level: .transport, mapping: .oneToOne)

    #if !NETWORK_PRIVATE
    static public let definition = ProtocolDefinition<TCPProtocol>(identifier: identifier)
    #endif

    static public func options() -> ProtocolOptions<TCPProtocol> { TCPProtocol.definition.protocolOptions() }
}

@_spi(Essentials)
@available(Network 0.1.0, *)
extension ProtocolOptions<TCPProtocol> {
    public var reduceBuffering: Bool {
        get { perProtocolOptions!.reduceBuffering }
        set { modifyPerProtocolOptions { $0.reduceBuffering = newValue } }
    }
    public var noDelay: Bool {
        get { perProtocolOptions!.noDelay }
        set { modifyPerProtocolOptions { $0.noDelay = newValue } }
    }
    public var noTimewait: Bool {
        get { perProtocolOptions!.noTimewait }
        set { modifyPerProtocolOptions { $0.noTimewait = newValue } }
    }
    public var noPush: Bool {
        get { perProtocolOptions!.noPush }
        set { modifyPerProtocolOptions { $0.noPush = newValue } }
    }
    public var noOptions: Bool {
        get { perProtocolOptions!.noOptions }
        set { modifyPerProtocolOptions { $0.noOptions = newValue } }
    }
    public var enableKeepalive: Bool {
        get { perProtocolOptions!.enableKeepalive }
        set { modifyPerProtocolOptions { $0.enableKeepalive = newValue } }
    }
    public var enableKeepaliveOffload: Bool {
        get { perProtocolOptions!.enableKeepaliveOffload }
        set { modifyPerProtocolOptions { $0.enableKeepaliveOffload = newValue } }
    }
    public var disableAckStretching: Bool {
        get { perProtocolOptions!.disableAckStretching }
        set { modifyPerProtocolOptions { $0.disableAckStretching = newValue } }
    }
    public var disableBlackholeDetection: Bool {
        get { perProtocolOptions!.disableBlackholeDetection }
        set { modifyPerProtocolOptions { $0.disableBlackholeDetection = newValue } }
    }
    public var enableBackgroundTrafficManagement: Bool {
        get { perProtocolOptions!.enableBackgroundTrafficManagement }
        set { modifyPerProtocolOptions { $0.enableBackgroundTrafficManagement = newValue } }
    }
    public var retransmitFinDrop: Bool {
        get { perProtocolOptions!.retransmitFinDrop }
        set { modifyPerProtocolOptions { $0.retransmitFinDrop = newValue } }
    }
    public var enableFastOpen: Bool {
        get { perProtocolOptions!.enableFastOpen }
        set { modifyPerProtocolOptions { $0.enableFastOpen = newValue } }
    }
    public var noFastOpenCookie: Bool {
        get { perProtocolOptions!.noFastOpenCookie }
        set { modifyPerProtocolOptions { $0.noFastOpenCookie = newValue } }
    }
    public var fastOpenForceEnable: Bool {
        get { perProtocolOptions!.fastOpenForceEnable }
        set { modifyPerProtocolOptions { $0.fastOpenForceEnable = newValue } }
    }
    public var disableECN: Bool {
        get { perProtocolOptions!.disableECN }
        set { modifyPerProtocolOptions { $0.disableECN = newValue } }
    }
    public var resetLocalPort: Bool {
        get { perProtocolOptions!.resetLocalPort }
        set { modifyPerProtocolOptions { $0.resetLocalPort = newValue } }
    }
    public var keepaliveIdleTime: NetworkDuration {
        get { perProtocolOptions!.keepaliveIdleTime }
        set { modifyPerProtocolOptions { $0.keepaliveIdleTime = newValue } }
    }
    public var keepaliveInterval: NetworkDuration {
        get { perProtocolOptions!.keepaliveInterval }
        set { modifyPerProtocolOptions { $0.keepaliveInterval = newValue } }
    }
}
