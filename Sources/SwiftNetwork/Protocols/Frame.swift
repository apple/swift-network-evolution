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

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
@safe
public struct Frame: ~Copyable {
    @safe
    public enum Buffer: ~Copyable {
        case empty
        case bytes  // Stored in _bytes, a UniqueArray
        case customOwner(buffer: UnsafeMutableRawBufferPointer, owner: AnyObject)
        case customFinalizer(buffer: UnsafeMutableRawBufferPointer, finalizer: (UnsafeMutableRawBufferPointer) -> Void)
    }

    @usableFromInline
    var _bytes: UniqueArray<UInt8> = .init()
    var protocolMetadatas: NetworkUniqueArray<FrameProtocolMetadata> = .init(minimumCapacity: 0)
    var ipPacketValues: IPPacketValues? = nil
    public var buffer: Buffer
    var appMetadata: AppMetadata? = nil

    private var _startOffset: UInt32 = 0

    var timestamp: FrameTimestamp? = nil
    var flags: Flags = Flags()
    private var _endOffset: UInt32 = 0
    private var _effectiveBufferLength: UInt32 = 0
    private var _aggregateBufferLength: UInt32 = 0

    @usableFromInline var startOffset: Int {
        get { Int(_startOffset) }
        set { _startOffset = UInt32(newValue) }
    }
    @usableFromInline var endOffset: Int {
        get { Int(_endOffset) }
        set { _endOffset = UInt32(newValue) }
    }
    @usableFromInline
    var effectiveBufferLength: Int {
        get { Int(_effectiveBufferLength) }
        set { _effectiveBufferLength = UInt32(newValue) }
    }
    @usableFromInline
    var aggregateBufferLength: Int {
        get { Int(_aggregateBufferLength) }
        set { _aggregateBufferLength = UInt32(newValue) }
    }

    // MARK: - Initializers

    init() {
        self.buffer = .empty
        self.effectiveBufferLength = 0
    }

    public init(customBuffer: UnsafeMutableRawBufferPointer, owner: AnyObject) {
        self.buffer = unsafe .customOwner(buffer: customBuffer, owner: owner)
        self.effectiveBufferLength = self.bufferLength
    }

    public init(
        buffer: UnsafeMutableRawBufferPointer,
        finalizer: @escaping (UnsafeMutableRawBufferPointer) -> Void
    ) {
        self.buffer = unsafe .customFinalizer(buffer: buffer, finalizer: finalizer)
        self.effectiveBufferLength = self.bufferLength
    }

    public init(copyBuffer: [UInt8]) {
        self._bytes = .init(minimumCapacity: copyBuffer.count)
        self._bytes.append(copying: copyBuffer.span)
        self.buffer = .bytes
        self.effectiveBufferLength = self.bufferLength
    }

    public init(copyBuffer: Span<UInt8>) {
        self._bytes = .init(minimumCapacity: copyBuffer.count)
        self._bytes.append(copying: copyBuffer)
        self.buffer = .bytes
        self.effectiveBufferLength = self.bufferLength
    }

    init(copyBuffer: UnsafeRawBufferPointer) {
        self._bytes = .init(minimumCapacity: copyBuffer.count)
        unsafe self._bytes.append(copying: copyBuffer)
        self.buffer = .bytes
        self.effectiveBufferLength = self.bufferLength
    }

    public init(count: Int) {
        var count = count
        if count < 0 {
            // Ensure count is never negative
            count = 0
        }
        self._bytes = .init(repeating: 0, count: count)
        self.buffer = .bytes
        self.effectiveBufferLength = self.bufferLength
    }

    /// Builds a frame that takes ownership of an existing buffer.
    ///
    /// This is the counterpart to `extractBytes()`, so a protocol outside the framework can take
    /// bytes out of one frame and put them into another without copying.
    public init(bytes: consuming UniqueArray<UInt8>) {
        self._bytes = bytes
        self.buffer = .bytes
        self.effectiveBufferLength = self.bufferLength
    }

    deinit {
        guard case .empty = buffer else {
            preconditionFailure("Frame was released without being finalized")
        }
    }

    // MARK: - Byte access

    @inlinable
    @inline(always)
    public var unclaimedLength: Int {
        if effectiveBufferLength == 0 { return 0 }
        return effectiveBufferLength - (startOffset + endOffset)
    }

    @inlinable
    @inline(always)
    public var span: Span<UInt8>? {
        @_lifetime(borrow self)
        get {
            guard isValid else { return nil }
            switch buffer {
            case .bytes:
                return _bytes.span.extracting(startOffset..<(effectiveBufferLength - endOffset))
            default:
                guard let unsafeUnclaimedBuffer = unsafe unsafeUnclaimedBuffer else {
                    return nil
                }
                let unsafeUnclaimedBytes = unsafe unsafeUnclaimedBuffer.bindMemory(to: UInt8.self)
                return unsafe _overrideLifetime(unsafeUnclaimedBytes.span, borrowing: self)
            }
        }
    }

    @inlinable
    @inline(always)
    public var bytes: RawSpan? {
        @_lifetime(borrow self)
        get {
            guard isValid else { return nil }
            switch buffer {
            case .bytes:
                return _bytes.span.extracting(startOffset..<(effectiveBufferLength - endOffset)).bytes
            default:
                guard let unsafeUnclaimedBuffer = unsafe unsafeUnclaimedBuffer else {
                    return nil
                }
                return unsafe _overrideLifetime(unsafeUnclaimedBuffer.bytes, borrowing: self)
            }
        }
    }

    @inlinable
    @inline(always)
    public var mutableSpan: MutableSpan<UInt8>? {
        @_lifetime(&self)
        mutating get {
            guard isValid else { return nil }
            switch buffer {
            case .bytes:
                let start = startOffset
                let end = effectiveBufferLength - endOffset
                return _bytes.mutableSpan._consumingExtracting(start..<end)
            default:
                break
            }
            guard let unsafeUnclaimedBuffer = unsafe unsafeUnclaimedBuffer else {
                return nil
            }
            let unsafeUnclaimedBytes = unsafe unsafeUnclaimedBuffer.bindMemory(to: UInt8.self)
            return unsafe _overrideLifetime(unsafeUnclaimedBytes.mutableSpan, mutating: &self)
        }
    }

    @inlinable
    @inline(always)
    var allBytes: RawSpan? {
        guard isValid else { return nil }
        switch buffer {
        case .bytes:
            return _bytes.span.bytes
        default:
            guard let unsafeBuffer = unsafe unsafeBuffer else {
                return nil
            }
            return unsafe _overrideLifetime(unsafeBuffer.bytes, borrowing: self)
        }
    }

    public var bufferLength: Int {
        switch buffer {
        case .bytes:
            return _bytes.count
        default:
            guard let unsafeBuffer = unsafe unsafeBuffer else {
                return 0
            }
            return unsafeBuffer.count
        }
    }

    // Only unclaimed bytes in frame, for unsafe types
    @usableFromInline
    var unsafeUnclaimedBuffer: UnsafeMutableRawBufferPointer? {
        switch buffer {
        case .empty:
            return nil
        case .bytes:
            return nil
        case .customOwner(let buffer, _):
            return unsafe UnsafeMutableRawBufferPointer(
                start: buffer.baseAddress!.advanced(by: startOffset),
                count: unclaimedLength
            )
        case .customFinalizer(let buffer, _):
            return unsafe UnsafeMutableRawBufferPointer(
                start: buffer.baseAddress!.advanced(by: startOffset),
                count: unclaimedLength
            )
        }
    }

    // All bytes in frame, including claimed bytes, for unsafe types
    @usableFromInline
    var unsafeBuffer: UnsafeMutableRawBufferPointer? {
        switch buffer {
        case .empty:
            return nil
        case .bytes:
            return nil
        case .customOwner(let buffer, _):
            return unsafe buffer
        case .customFinalizer(let buffer, _):
            return unsafe buffer
        }
    }

    public var isValid: Bool {
        switch buffer {
        default: return true
        }
    }

    var bufferTypeDescription: String {
        switch buffer {
        case .empty: return "empty"
        case .bytes: return "bytes"
        case .customOwner: return "customOwner"
        case .customFinalizer: return "customFinalizer"
        }
    }

    @_optimize(speed)
    public mutating func claim(fromStart: Int, fromEnd: Int = 0, adjustSingleIPAggregate: Bool = true) -> Bool {
        if adjustSingleIPAggregate && isSingleIPAggregate {
            guard fromEnd == 0 else {
                outlinedProtoLogError("Trying to claim bytes at the end of a single-IP aggregate", fromEnd)
                return false
            }
            aggregateBufferLength -= fromStart
        }

        let newStart = startOffset + fromStart
        let newEnd = endOffset + fromEnd
        guard newStart <= effectiveBufferLength - newEnd else {
            let effectiveLength = effectiveBufferLength
            outlinedProtoLogError(
                "Claiming bytes failed, start is beyond end; start, effective length, end",
                newStart,
                effectiveLength,
                newEnd
            )
            return false
        }

        startOffset = newStart
        endOffset = newEnd
        return true
    }

    mutating func resetClaims() {
        startOffset = 0
        endOffset = 0
    }

    public mutating func unclaim(fromStart: Int, fromEnd: Int = 0, adjustSingleIPAggregate: Bool = true) -> Bool {
        if adjustSingleIPAggregate && isSingleIPAggregate {
            guard fromEnd == 0 else {
                outlinedProtoLogError("Trying to unclaim bytes at the end of a single-IP aggregate", fromEnd)
                return false
            }
            aggregateBufferLength += fromStart
        }

        guard fromStart <= startOffset else {
            let startOffset = startOffset
            outlinedProtoLogError("Frame cannot unclaim start bytes; requested, remaining", fromStart, startOffset)
            return false
        }

        guard fromEnd <= endOffset else {
            let endOffset = endOffset
            outlinedProtoLogError("Frame cannot unclaim end bytes; requested, remaining", fromEnd, endOffset)
            return false
        }

        startOffset -= fromStart
        endOffset -= fromEnd
        return true
    }

    public mutating func collapse() {
        let unclaimedLength = self.unclaimedLength
        let startOffset = startOffset
        guard unclaimedLength > 0 else {
            // Ignore if there are no unclaimed bytes
            return
        }

        let endOffset = endOffset
        if endOffset > 0 {
            var unsafeBuffer: UnsafeMutableRawBufferPointer?
            var accessBytes = false
            switch buffer {
            case .bytes:
                accessBytes = true
            default:
                unsafe unsafeBuffer = self.unsafeBuffer
            }

            if accessBytes {
                var mutableSpan = _bytes.mutableSpan
                unsafe unsafeBuffer = mutableSpan.withUnsafeMutableBytes {
                    unsafe $0
                }
            }

            guard let unsafeBuffer = unsafe unsafeBuffer else {
                return
            }

            // Move end bytes by unclaimedLength to meet the start bytes
            let startBuffer = unsafe UnsafeRawPointer(unsafeBuffer.baseAddress!).advanced(
                by: startOffset + unclaimedLength
            )
            unsafe unsafeBuffer.baseAddress?.advanced(by: startOffset).copyMemory(
                from: startBuffer,
                byteCount: endOffset
            )
        }

        // Reset effective length
        effectiveBufferLength -= unclaimedLength

        if self.isSingleIPAggregate {
            if aggregateBufferLength >= unclaimedLength {
                aggregateBufferLength -= unclaimedLength
            } else {
                aggregateBufferLength = 0
            }
        }
    }

    public mutating func collapse(to unclaimedLength: Int) -> Bool {
        guard claim(fromStart: unclaimedLength) else {
            return false
        }
        collapse()
        return unclaim(fromStart: unclaimedLength)
    }

    private mutating func ensureStorageAsBytes() {
        switch buffer {
        case .bytes:
            // Already stored as bytes!
            return
        default:
            break
        }

        if let unsafeUnclaimedBuffer = unsafe unsafeUnclaimedBuffer {
            _bytes = .init(minimumCapacity: unsafeUnclaimedBuffer.count)
            unsafe _bytes.append(copying: unsafeUnclaimedBuffer)
        }
        finalizeBufferOnly(success: true)
        buffer = .bytes
        startOffset = 0
        endOffset = 0
        effectiveBufferLength = _bytes.count
    }

    // Copies if necessary into local storage. Custom owner bytes is allowed.
    // This may lose any claimed bytes.
    mutating func takeOwnershipOfBytes() {
        switch buffer {
        case .bytes:
            // Already owned bytes!
            return
        case .customOwner:
            // Already owned bytes!
            return
        case .customFinalizer:
            // Already owned bytes!
            return
        default:
            // Other types will copy
            break
        }
        ensureStorageAsBytes()
    }

    private mutating func _extractBytes() -> NetworkUniqueArray<UInt8> {
        // First, copy into _bytes if needed
        ensureStorageAsBytes()

        let effectiveBufferLength = self.effectiveBufferLength
        var extractedBytes = NetworkUniqueArray<UInt8>()
        swap(&_bytes, &extractedBytes)
        buffer = .empty

        if extractedBytes.count > effectiveBufferLength {
            extractedBytes.removeLast(extractedBytes.count - effectiveBufferLength)
        }
        return extractedBytes
    }

    public mutating func extractBytes() -> UniqueArray<UInt8> {
        _extractBytes()
    }

    private mutating func finalizeBufferOnly(success: Bool) {
        switch buffer {
        case .empty:
            // Already empty!
            break
        case .bytes:
            break
        case .customOwner:
            break
        case .customFinalizer(let buffer, let finalizer):
            unsafe finalizer(buffer)
        }
        self.buffer = .empty
    }

    public mutating func finalize(success: Bool) {
        finalizeBufferOnly(success: success)
        self = .init()
    }

    // MARK: - Flags and IP packet values

    struct Flags: OptionSet {
        init(rawValue: Self.RawValue) {
            self.rawValue = rawValue
        }
        var rawValue: UInt16
        static let isSingleIPAggregate = Frame.Flags(rawValue: 1 << 0)
        static let isPacketChainMember = Frame.Flags(rawValue: 1 << 1)
        static let isWakePacket = Frame.Flags(rawValue: 1 << 2)
        static let isKeepalive = Frame.Flags(rawValue: 1 << 3)
        static let isRetransmit = Frame.Flags(rawValue: 1 << 4)
        static let isBackground = Frame.Flags(rawValue: 1 << 5)
        static let isRealtime = Frame.Flags(rawValue: 1 << 6)
        static let metadataComplete = Frame.Flags(rawValue: 1 << 7)
        static let connectionComplete = Frame.Flags(rawValue: 1 << 8)
    }

    struct IPPacketValues {
        struct Flags: OptionSet {
            init(rawValue: Self.RawValue) {
                self.rawValue = rawValue
            }
            var rawValue: UInt8
            static let isLastPacket = Flags(rawValue: 1 << 0)
            static let isChecksumIPChecked = Flags(rawValue: 1 << 1)
            static let isChecksumIPValid = Flags(rawValue: 1 << 2)
            static let fragmentationOverride = Flags(rawValue: 1 << 3)
            // RX: the hardware validated the transport (TCP/UDP) checksum.
            static let isChecksumDataValid = Flags(rawValue: 1 << 4)
            // RX: the validated checksum value already folds in the pseudo-header.
            static let isChecksumPseudoHeader = Flags(rawValue: 1 << 5)
            // TX: the TSO segment size below describes an IPv6 super-packet.
            static let isTSOIPv6 = Flags(rawValue: 1 << 6)
        }
        var flags: Flags = Flags()
        var serviceClass = Parameters.ServiceClass.bestEffort
        var ecnFlag: IPProtocol.ECN = .nonECT
        var dscpValue: UInt8?
        var hopLimit: UInt8 = 0
        var checksumOffloadFlags: UInt8 = 0

        // TX partial-checksum offload: byte offset (from the packet start / IP header)
        // where the NIC begins the 1's-complement sum, and where it stores the result.
        // Zero for the IP-header-only case, which the NIC locates itself.
        var checksumStartOffset: UInt16 = 0
        var checksumStoreOffset: UInt16 = 0

        // TX segmentation offload (TSO): the per-segment TCP payload size the
        // hardware should cut this frame into, or 0 for an ordinary single-segment
        // frame. A non-zero value means the frame's payload deliberately exceeds
        // the path MTU.
        var tsoSegmentSize: UInt16 = 0

        // RX: the final/partial transport checksum value the hardware reported.
        var hardwareChecksumValue: UInt16 = 0

        var departureTime: UInt64 = 0  // departure time at which kernel should send the packet, used for kernel pacing
        var isLastPacket: Bool {
            get { flags.contains(.isLastPacket) }
            set { if newValue { flags.insert(.isLastPacket) } else { flags.remove(.isLastPacket) } }
        }
        var isChecksumIPChecked: Bool {
            get { flags.contains(.isChecksumIPChecked) }
            set { if newValue { flags.insert(.isChecksumIPChecked) } else { flags.remove(.isChecksumIPChecked) } }
        }
        var isChecksumIPValid: Bool {
            get { flags.contains(.isChecksumIPValid) }
            set { if newValue { flags.insert(.isChecksumIPValid) } else { flags.remove(.isChecksumIPValid) } }
        }
        var isChecksumDataValid: Bool {
            get { flags.contains(.isChecksumDataValid) }
            set { if newValue { flags.insert(.isChecksumDataValid) } else { flags.remove(.isChecksumDataValid) } }
        }
        var isChecksumPseudoHeader: Bool {
            get { flags.contains(.isChecksumPseudoHeader) }
            set { if newValue { flags.insert(.isChecksumPseudoHeader) } else { flags.remove(.isChecksumPseudoHeader) } }
        }
        var fragmentationOverride: Bool? {
            get { flags.contains(.fragmentationOverride) ? true : nil }
            set {
                if let newValue = newValue, newValue {
                    flags.insert(.fragmentationOverride)
                } else {
                    flags.remove(.fragmentationOverride)
                }
            }
        }
    }

    struct AppMetadata: ~Copyable {
        let appType: UInt8
        let appMetadata: UInt8
    }

    var isSingleIPAggregate: Bool {
        get { flags.contains(.isSingleIPAggregate) }
        set { if newValue { flags.insert(.isSingleIPAggregate) } else { flags.remove(.isSingleIPAggregate) } }
    }

    var isPacketChainMember: Bool {
        get { flags.contains(.isPacketChainMember) }
        set { if newValue { flags.insert(.isPacketChainMember) } else { flags.remove(.isPacketChainMember) } }
    }

    var isWakePacket: Bool {
        get { flags.contains(.isWakePacket) }
        set { if newValue { flags.insert(.isWakePacket) } else { flags.remove(.isWakePacket) } }
    }

    var isKeepalive: Bool {
        get { flags.contains(.isKeepalive) }
        set { if newValue { flags.insert(.isKeepalive) } else { flags.remove(.isKeepalive) } }
    }

    var isRetransmit: Bool {
        get { flags.contains(.isRetransmit) }
        set { if newValue { flags.insert(.isRetransmit) } else { flags.remove(.isRetransmit) } }
    }

    var isBackground: Bool {
        get { flags.contains(.isBackground) }
        set { if newValue { flags.insert(.isBackground) } else { flags.remove(.isBackground) } }
    }

    var isRealtime: Bool {
        get { flags.contains(.isRealtime) }
        set { if newValue { flags.insert(.isRealtime) } else { flags.remove(.isRealtime) } }
    }

    /// Whether the metadata attached to this frame is complete.
    ///
    /// Protocols outside the framework set this to signal that a frame carries the last of its
    /// data, so it is part of the public surface a protocol author writes against.
    public var metadataComplete: Bool {
        get {
            if protocolMetadatas.count > 0 {
                return protocolMetadatas[0].metadataComplete
            }
            return flags.contains(.metadataComplete)
        }
        set {
            if protocolMetadatas.count > 0 {
                protocolMetadatas[0].metadataComplete = newValue
            } else {
                if newValue { flags.insert(.metadataComplete) } else { flags.remove(.metadataComplete) }
            }
        }
    }

    public var connectionComplete: Bool {
        get { flags.contains(.connectionComplete) }
        set { if newValue { flags.insert(.connectionComplete) } else { flags.remove(.connectionComplete) } }
    }

    var packetChainTotalLength: Int {
        get {
            guard isSingleIPAggregate else {
                outlinedProtoLogFault("Attempt to get aggregate buffer length on a non-single IP aggregate")
                return 0
            }
            return aggregateBufferLength
        }
        set {
            guard isSingleIPAggregate else {
                outlinedProtoLogFault("Attempt to set aggregate buffer length on a non-single IP aggregate")
                return
            }
            aggregateBufferLength = newValue
        }
    }

    var dscpValue: UInt8? {
        get { ipPacketValues?.dscpValue }
        set {
            guard let newValue else {
                if ipPacketValues != nil {
                    ipPacketValues!.dscpValue = nil
                }
                return
            }
            guard newValue < 64 else {
                outlinedProtoLogError("Cannot set DSCP value", newValue)
                return
            }
            if ipPacketValues == nil {
                ipPacketValues = IPPacketValues()
            }
            ipPacketValues!.dscpValue = newValue
        }
    }

    var hopLimit: UInt8 {
        get { ipPacketValues?.hopLimit ?? 0 }
        set {
            if ipPacketValues == nil {
                ipPacketValues = IPPacketValues()
            }
            ipPacketValues!.hopLimit = newValue
        }
    }

    var ecnFlag: IPProtocol.ECN {
        get { ipPacketValues?.ecnFlag ?? .nonECT }
        set {
            if ipPacketValues == nil {
                ipPacketValues = IPPacketValues()
            }
            ipPacketValues!.ecnFlag = newValue
        }
    }

    var isLastPacket: Bool {
        get { ipPacketValues?.isLastPacket ?? false }
        set {
            if ipPacketValues == nil {
                ipPacketValues = IPPacketValues()
            }
            ipPacketValues!.isLastPacket = newValue
        }
    }

    var fragmentationOverride: Bool? {
        get { ipPacketValues?.fragmentationOverride }
        set {
            if ipPacketValues == nil {
                ipPacketValues = IPPacketValues()
            }
            ipPacketValues!.fragmentationOverride = newValue
        }
    }

    var departureTime: UInt64 {
        get { ipPacketValues?.departureTime ?? 0 }
        set {
            if ipPacketValues == nil {
                ipPacketValues = IPPacketValues()
            }
            ipPacketValues!.departureTime = newValue
        }
    }

    var checksumOffloadFlags: UInt8 {
        get { ipPacketValues?.checksumOffloadFlags ?? 0 }
        set {
            if ipPacketValues == nil {
                ipPacketValues = IPPacketValues()
            }
            ipPacketValues!.checksumOffloadFlags = newValue
        }
    }
    var isChecksumIPChecked: Bool {
        get { ipPacketValues?.isChecksumIPChecked ?? false }
        set {
            if ipPacketValues == nil {
                ipPacketValues = IPPacketValues()
            }
            ipPacketValues!.isChecksumIPChecked = newValue
        }
    }

    var isChecksumIPValid: Bool {
        get { ipPacketValues?.isChecksumIPValid ?? false }
        set {
            if ipPacketValues == nil {
                ipPacketValues = IPPacketValues()
            }
            ipPacketValues!.isChecksumIPValid = newValue
        }
    }

    var isChecksumDataValid: Bool {
        get { ipPacketValues?.isChecksumDataValid ?? false }
        set {
            if ipPacketValues == nil {
                ipPacketValues = IPPacketValues()
            }
            ipPacketValues!.isChecksumDataValid = newValue
        }
    }

    var isChecksumPseudoHeader: Bool {
        get { ipPacketValues?.isChecksumPseudoHeader ?? false }
        set {
            if ipPacketValues == nil {
                ipPacketValues = IPPacketValues()
            }
            ipPacketValues!.isChecksumPseudoHeader = newValue
        }
    }

    var checksumStartOffset: UInt16 {
        get { ipPacketValues?.checksumStartOffset ?? 0 }
        set {
            if ipPacketValues == nil {
                ipPacketValues = IPPacketValues()
            }
            ipPacketValues!.checksumStartOffset = newValue
        }
    }

    var checksumStoreOffset: UInt16 {
        get { ipPacketValues?.checksumStoreOffset ?? 0 }
        set {
            if ipPacketValues == nil {
                ipPacketValues = IPPacketValues()
            }
            ipPacketValues!.checksumStoreOffset = newValue
        }
    }

    var hardwareChecksumValue: UInt16 {
        get { ipPacketValues?.hardwareChecksumValue ?? 0 }
        set {
            if ipPacketValues == nil {
                ipPacketValues = IPPacketValues()
            }
            ipPacketValues!.hardwareChecksumValue = newValue
        }
    }

    // Per-segment TCP payload size for a TSO super-packet, 0 when this frame is an
    // ordinary single-segment frame.
    var tsoSegmentSize: UInt16 {
        get { ipPacketValues?.tsoSegmentSize ?? 0 }
        set {
            if ipPacketValues == nil {
                ipPacketValues = IPPacketValues()
            }
            ipPacketValues!.tsoSegmentSize = newValue
        }
    }

    var isTSOIPv6: Bool {
        get { ipPacketValues?.flags.contains(.isTSOIPv6) ?? false }
        set {
            if ipPacketValues == nil {
                ipPacketValues = IPPacketValues()
            }
            if newValue {
                ipPacketValues!.flags.insert(.isTSOIPv6)
            } else {
                ipPacketValues!.flags.remove(.isTSOIPv6)
            }
        }
    }

    struct FrameProtocolMetadata: ~Copyable {
        var uuid: SystemUUID
        var metadata: AbstractProtocolMetadata
        var metadataComplete: Bool = false
    }

    /// Whether the first metadata belongs to a specific protocol
    @inline(always)
    func firstMetadataMatches(protocolIdentifier: ProtocolIdentifier) -> Bool {
        protocolMetadatas.count > 0
            && protocolMetadatas[0].metadata.protocolIdentifier == protocolIdentifier
    }

    public var firstMetadata: AbstractProtocolMetadata? {
        guard protocolMetadatas.count > 0 else {
            return nil
        }
        return protocolMetadatas[0].metadata
    }

    enum FrameTimestamp {
        case receiveTime(_ timestamp: NetworkClock.Instant)
        case expireTime(_ timestamp: NetworkClock.Instant)
    }

    mutating func reduceAggregateBufferLength(by length: Int) {
        if isSingleIPAggregate {
            guard length >= 0 else { return }
            guard length <= aggregateBufferLength else {
                let existingLength = aggregateBufferLength
                outlinedProtoLogFault(
                    "Aggregate buffer length cannot remove requested bytes; existing, requested",
                    existingLength,
                    length
                )
                aggregateBufferLength = 0
                return
            }
            aggregateBufferLength -= length
        }
    }

    #if !NETWORK_EMBEDDED
    public mutating func setMetadata(metadata: AbstractProtocolMetadata?, isInput: Bool, isComplete: Bool) {
        if let metadata = metadata as? ProtocolMetadata<IPProtocol>, let ipMetadata = metadata.perProtocolMetadata {
            ecnFlag = ipMetadata.ecnFlag
            dscpValue = ipMetadata.dscpValue
            serviceClass = ipMetadata.serviceClass
            fragmentationOverride = ipMetadata.fragmentationEnabled
        }

        if protocolMetadatas.isEmpty {
            // If there have not been any protocol metadatas set so far, use the complete marking for the frame overall
            metadataComplete = isComplete
        }

        if let metadata = metadata {
            let metadataUUID: SystemUUID = metadata.messageIdentifier
            var foundMatching = false
            for i in protocolMetadatas.indices {
                if protocolMetadatas[i].uuid == metadataUUID,
                    protocolMetadatas[i].metadata.matches(protocolIdentifier: metadata.protocolIdentifier)
                {
                    protocolMetadatas[i].metadata = metadata
                    protocolMetadatas[i].metadataComplete = isComplete
                    foundMatching = true
                    break
                }
            }
            if !foundMatching {
                let newProtocolMetadata = FrameProtocolMetadata(
                    uuid: metadataUUID,
                    metadata: metadata,
                    metadataComplete: isComplete
                )
                if isInput {
                    protocolMetadatas.insert(newProtocolMetadata, at: 0)
                } else {
                    protocolMetadatas.append(newProtocolMetadata)
                }
            }
        }
    }

    mutating func inheritMetadata(from: borrowing Frame, inheritComplete: Bool) {
        var index = 0
        while index < from.protocolMetadatas.count {
            // Set input to false to preserve the existing order of metadata
            self.setMetadata(
                metadata: from.protocolMetadatas[index].metadata,
                isInput: false,
                isComplete: inheritComplete ? from.protocolMetadatas[index].metadataComplete : false
            )
            index += 1
        }

        if inheritComplete {
            self.metadataComplete = from.metadataComplete
            self.connectionComplete = from.connectionComplete
        }
    }
    #endif
}

@available(Network 0.1.0, *)
extension Frame {
    var serviceClass: Parameters.ServiceClass {
        get { ipPacketValues?.serviceClass ?? .bestEffort }
        set {
            if ipPacketValues == nil {
                ipPacketValues = IPPacketValues()
            }
            ipPacketValues!.serviceClass = newValue
        }
    }
}

@available(Network 0.1.0, *)
extension Frame {
    // Copy length bytes from offset in this Frame into destination Frame.
    // checking the source offset, length and destination fit.
    // Return the length that it was able to copy into destination.
    func copyInto(
        _ destination: inout Frame,
        atOffset destinationOffset: Int = 0,
        fromOffset requestedOffset: Int = 0,
        length maxRequestedLength: Int
    ) -> Int {
        // Ensure the request offsets are positive
        guard requestedOffset >= 0, maxRequestedLength > 0, destinationOffset >= 0 else {
            return 0
        }

        guard let sourceBytes = self.span else {
            return 0
        }

        // Ensure the requestedOffset is within this frame
        let thisFrameLength = sourceBytes.count
        guard thisFrameLength > requestedOffset else {
            return 0
        }
        let remainingLengthInThisFrame = thisFrameLength - requestedOffset
        guard var destinationBytes = destination.mutableSpan else {
            return 0
        }

        let destinationLength = destinationBytes.count
        let requestLength = min(maxRequestedLength, remainingLengthInThisFrame, destinationLength)
        guard requestLength > 0 else { return 0 }

        destinationBytes.withUnsafeMutableBytes { destinationBaseAddress in
            sourceBytes.withUnsafeBytes { sourceBaseAddress in
                unsafe destinationBaseAddress.baseAddress!.advanced(by: destinationOffset).copyMemory(
                    from: sourceBaseAddress.baseAddress!.advanced(by: requestedOffset),
                    byteCount: requestLength
                )
            }
        }

        return requestLength
    }
}
