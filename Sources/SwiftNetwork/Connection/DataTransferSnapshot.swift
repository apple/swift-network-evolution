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
public struct DataTransferSnapshot: Equatable {
    public var interfaceIndex: UInt64?

    public var receivedIPPacketCount: UInt64 = 0
    public var receivedIPEct1PacketCount: UInt64 = 0
    public var receivedIPEct0PacketCount: UInt64 = 0
    public var receivedIPCEPacketCount: UInt64 = 0
    public var sentIPPacketCount: UInt64 = 0

    public var receivedTransportByteCount: UInt64 = 0
    public var receivedTransportDuplicateByteCount: UInt64 = 0
    public var receivedTransportOutOfOrderByteCount: UInt64 = 0
    public var sentTransportByteCount: UInt64 = 0
    public var sentTransportRetransmittedByteCount: UInt64 = 0
    public var sentTransportECNCapablePacketCount: UInt64 = 0
    public var sentTransportECNCapableAckedPacketCount: UInt64 = 0
    public var sentTransportECNCapableMarkedPacketCount: UInt64 = 0
    public var sentTransportECNCapableLostPacketCount: UInt64 = 0

    public var transportSmoothedRTT = NetworkDuration.zero
    public var transportMinimumRTT = NetworkDuration.zero
    public var transportCurrentRTT = NetworkDuration.zero
    public var transportRTTVariance = NetworkDuration.zero

    public var transportCongestionWindow: UInt64 = 0
    public var transportSlowStartThreshold: UInt64 = 0

    public var receivedApplicationByteCount: UInt64 = 0
    public var sentApplicationByteCount: UInt64 = 0

    public var migrationToCellCount: UInt64 = 0
    public var migrationToWifiCount: UInt64 = 0
    public var migrationToWiredCount: UInt64 = 0
    public var migrationToOtherCount: UInt64 = 0
    public var migrationToFallbackCount: UInt64 = 0

    /// What only QUIC counts.
    public struct QUICStatistics: Equatable, Sendable {
        /// One QUIC path migration attempt.
        public struct MigrationEvent: Equatable, Sendable {
            /// The outcome of a migration attempt.
            public enum Result: Sendable {
                /// The connection is now using the new path.
                case success
                /// No unused destination connection ID was available to validate the candidate path.
                case noConnectionID
                /// PATH_CHALLENGE was never answered, so the path is unreachable.
                case pathValidationFailed
                /// The candidate path went away before the connection could migrate to it.
                case pathLost
                /// The candidate path was not in a state that could be validated.
                case invalidPathState
                /// The connection lost its path and had no candidate to migrate to.
                case noViablePath
            }

            /// A measure of how good a link is.
            public enum LinkQuality: Sendable {
                case unknown
                case minimal
                case moderate
                case good
            }

            /// Used when the events overflow the room for them.
            public var eventIndex: UInt32 = 0
            /// When the migration happened, relative to the handshake.
            public var connectionLifetime = NetworkDuration.zero
            /// From the connection being established to it migrating.
            public var migrationTime = NetworkDuration.zero
            /// The round-trip time of the interface the connection migrated from, and to.
            public var sourceRTT = NetworkDuration.zero
            public var destinationRTT = NetworkDuration.zero
            public var sourceInterfaceType = InterfaceType.other
            public var destinationInterfaceType = InterfaceType.other
            public var sourceLinkQuality = LinkQuality.unknown
            public var destinationLinkQuality = LinkQuality.unknown
            public var result = Result.success
            public var fromFallback = false
            public var fromPriority = false
            public var fromPrimary = false
            public var fromLoss = false
            /// Whether this slot has been written.
            public var isValid = false
            /// How many consecutive identical failures this event stands for.
            public var repeatCount: UInt8 = 0

            public init() {}
        }

        /// The room for migration events.
        public static let maxMigrationEvents = 5

        public var migrationEvents: [MigrationEvent] = []
        public var migrationDelayedByRTTCount: UInt32 = 0
        public var migrationDelayedByLQMCount: UInt32 = 0

        public var statelessResetReceived = false
        public var statelessResetDuringPathProbe = false

        public init() {}
    }

    /// What only TCP counts.
    public struct TCPStatistics: Equatable, Sendable {
        /// How many times the SYN was sent again.
        public var synRetransmissionCount: UInt32 = 0
        /// Whether the SYN carried data (TCP Fast Open).
        public var synDataSent = false

        public init() {}
    }

    /// The statistics of the transport that no other transport has.
    public enum ProtocolSpecific: Equatable, Sendable {
        case tcp(TCPStatistics)
        case quic(QUICStatistics)
    }

    public var protocolSpecific: ProtocolSpecific?

    public init() {}
}
