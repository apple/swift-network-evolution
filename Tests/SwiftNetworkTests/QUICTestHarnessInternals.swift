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

// Helpers that reach internal state of the QUIC stack, so they need `@testable` access to it. They
// live apart from `QUICTestHarness.swift`, which is built without that access in some configurations.

import XCTest

#if !targetEnvironment(simulator) && (os(iOS) || os(macOS) || os(Linux) || os(Android))

#if canImport(SwiftNetwork)
@_spi(Essentials) @_spi(ProtocolProvider) @testable import SwiftNetwork
#elseif canImport(Network)
@_spi(Essentials) @_spi(ProtocolProvider) @testable import Network
#endif

#if canImport(SwiftNetworkTestHarness)
@_spi(TestHarness) @_spi(Essentials) @_spi(ProtocolProvider) import SwiftNetworkTestHarness
#endif

#if IMPORT_SWIFTTLS
#if canImport(SwiftTLS)

@available(Network 0.1.0, *)
extension QUICTestHarness {
    /// Makes the client's link drop the datagrams the client sends that `drops` selects, or stop
    /// dropping when it is nil. The count of a new `DatagramDrops` starts at the next datagram. Must run
    /// on the context, so a caller can set it in the same turn as a write.
    func setClientDatagramDrops(_ drops: DatagramDrops?, file: StaticString = #filePath, line: UInt = #line) {
        var found = false
        storage.bridgeDatagramInstances.forEachElement { bridge in
            if bridge.localEndpoint?.port == self.clientPort {
                bridge.datagramDrops = drops
                found = true
            }
        }
        XCTAssertTrue(found, "The client's bridge is missing", file: file, line: line)
    }

    /// Opens a client stream once nothing the client sent is waiting for an acknowledgment.
    func quietClientStream(
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> (QUICConnection, StreamUpperHarness<TestStreamLinkageFamily>)? {
        guard let client = state?.clientInstance, let stream = createNewStream(identifier: "C2") else {
            XCTFail("Failed to create a client stream", file: file, line: line)
            return nil
        }
        wait(
            until: { client.recovery.totalAckElicitingPacketsInFlight == 0 },
            timeout: 5,
            "the client to have nothing in flight",
            file: file,
            line: line
        )
        return (client, stream)
    }
}

@available(Network 0.1.0, *)
extension QUICConnection {
    /// The number of packets this connection has sent.
    var txPacketCount: Int { stats.connectionStatistics[.txPackets] ?? 0 }
    /// The number of packets this connection has received.
    var rxPacketCount: Int { stats.connectionStatistics[.rxPackets] ?? 0 }

    /// Seals `payload` as a 1-RTT packet from this connection, with its next packet number, so that it
    /// authenticates at the peer and reaches frame parsing, which nothing the stack sends itself can.
    /// The packet uses `keyState`, or the connection's current key phase when that is nil. Must run on
    /// the context.
    func sealTestOneRTTPacket(payload: [UInt8], keyState: PacketKeyState? = nil) -> Frame? {
        guard let destinationConnectionID = withCurrentPath({ (path: inout QUICPath) in path.dcid }) ?? nil else {
            XCTFail("The connection has no DCID")
            return nil
        }
        let keyState = keyState ?? self.keyState
        let lastAcked = largestAckedPacketNumber(space: .applicationData)
        let tagLength = protector.getTagSize(for: keyState)
        var packet = Packet(
            number: protector.getPacketNumber(for: .applicationData),
            lastAcked: lastAcked,
            keyState: keyState,
            destinationConnectionID: destinationConnectionID
        )
        packet.tagLength = tagLength

        // Leading PADDING guarantees the bytes header protection samples, however short `payload` is.
        let body = [UInt8](repeating: 0x00, count: 4) + payload
        var frame = Frame(count: body.count + 64)
        let lengthBeforeHeader = frame.unclaimedLength
        do throws(QUICError) {
            var payloadLengthOffset: Int?
            var truncatedPacketNumberLength = 0
            try packet.writeHeader(
                into: &frame,
                lastAcked: lastAcked,
                payloadLengthOffset: &payloadLengthOffset,
                truncatedPacketNumberLength: &truncatedPacketNumberLength
            )
            let result = Serializer.serialize(&frame, claim: true) { write throws(SerializationError) in
                try write.buffer(body)
            }
            guard case .success = result else {
                XCTFail("Failed to write the payload")
                frame.finalize(success: false)
                return nil
            }
            let writtenLength = lengthBeforeHeader - frame.unclaimedLength
            XCTAssertTrue(frame.unclaim(fromStart: writtenLength))
            packet.payloadLength = UInt16(writtenLength + Int(tagLength) - Int(packet.headerLength))
            XCTAssertTrue(frame.claim(fromStart: 0, fromEnd: frame.unclaimedLength - packet.totalLength))
            try protector.seal(&packet, frame: &frame)
        } catch {
            XCTFail("Failed to seal the packet: \(error.info.description)")
            frame.finalize(success: false)
            return nil
        }
        return frame
    }
}

/// Seals an Initial packet carrying `payload`, padded with PADDING frames to fill `datagramSize`, with
/// the Initial keys both sides derive from `keyDCID`, the client's original DCID.
@available(Network 0.1.0, *)
func sealTestInitialPacket(
    isClient: Bool,
    keyDCID: QUICConnectionID,
    destinationConnectionID: QUICConnectionID,
    sourceConnectionID: QUICConnectionID,
    packetNumber: Int64 = 0,
    version: QUICVersion = .v1,
    payload: [UInt8],
    datagramSize: Int
) -> Frame? {
    var protector = Protector(isClient: isClient, destinationCID: keyDCID, logPrefixer: LogPrefixer("[Test]"))
    let tagLength = protector.getTagSize(for: .initial)
    var packet = Packet(
        number: PacketNumber(packetNumber),
        lastAcked: .none,
        keyState: .initial,
        destinationConnectionID: destinationConnectionID,
        sourceConnectionID: sourceConnectionID,
        version: version
    )
    packet.tagLength = tagLength

    var frame = Frame(count: datagramSize)
    do throws(QUICError) {
        XCTAssertTrue(frame.claim(fromStart: 0, fromEnd: Int(tagLength)))
        let lengthBeforeHeader = frame.unclaimedLength
        var payloadLengthOffset: Int?
        var truncatedPacketNumberLength = 0
        try packet.writeHeader(
            into: &frame,
            lastAcked: .none,
            token: [],
            payloadLengthOffset: &payloadLengthOffset,
            truncatedPacketNumberLength: &truncatedPacketNumberLength
        )
        let body = payload + [UInt8](repeating: 0x00, count: frame.unclaimedLength - payload.count)
        let result = Serializer.serialize(&frame, claim: true) { write throws(SerializationError) in
            try write.buffer(body)
        }
        guard case .success = result, let payloadLengthOffset else {
            XCTFail("Failed to write the Initial")
            frame.finalize(success: false)
            return nil
        }
        XCTAssertTrue(frame.unclaim(fromStart: lengthBeforeHeader, fromEnd: Int(tagLength)))
        packet.payloadLength = UInt16(datagramSize - Int(packet.headerLength))
        try packet.updateLongHeaderPayloadLength(frame: &frame, payloadLengthOffset: payloadLengthOffset)
        XCTAssertEqual(packet.totalLength, datagramSize)
        try protector.seal(&packet, frame: &frame)
    } catch {
        XCTFail("Failed to seal the Initial: \(error.info.description)")
        frame.finalize(success: false)
        return nil
    }
    return frame
}
#endif
#endif
#endif
