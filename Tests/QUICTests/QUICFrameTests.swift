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

import XCTest

#if canImport(SwiftNetwork)
@_spi(Essentials) @_spi(ProtocolProvider) @testable import SwiftNetwork
#elseif canImport(Network)
@_spi(Essentials) @_spi(ProtocolProvider) @testable import Network
#endif

#if canImport(SwiftNetworkTestHarness)
@_spi(TestHarness) @_spi(Essentials) @_spi(ProtocolProvider) import SwiftNetworkTestHarness
#endif

@available(Network 0.1.0, *)
extension Frame {
    var allBytesCopy: [UInt8]? {
        guard let allBytes = self.allBytes else { return nil }
        return allBytes.withUnsafeBytes { buffer in
            unsafe [UInt8](buffer)
        }
    }
}

@available(Network 0.1.0, *)
extension FrameCrypto {
    fileprivate var data: [UInt8] {
        guard let span = frame.span else { return [] }
        return .init(copying: span, maxCount: span.count)
    }
}

@available(Network 0.1.0, *)
extension FrameStreamReceived {
    fileprivate var data: [UInt8] {
        guard let span = frame.span else { return [] }
        return .init(copying: span, maxCount: span.count)
    }
}

@available(Network 0.1.0, *)
extension FrameDatagram {
    fileprivate var data: [UInt8] {
        guard let span = frame.span else { return [] }
        return .init(copying: span, maxCount: span.count)
    }
}

@available(Network 0.1.0, *)
extension QUICConnection {
    /// Advertises DATAGRAM support, which a connection built outside a protocol stack doesn't.
    fileprivate func setLocalMaxDatagramFrameSizeFromExternalTest(_ size: UInt16) {
        let options = QUICProtocol.options()
        options.modifyPerProtocolOptions { streamOptions in
            streamOptions.modifyQUICConnectionOptions { $0.maxDatagramFrameSize = size }
        }
        setupLocalTransportParameters(quicOptions: options)
    }
}

@available(Network 0.1.0, *)
class QUICFrameTests: XCTestCase {

    var stats: Statistics!
    var connection: QUICConnection!

    override func setUp() {
        connection = NetworkContext.implicitContext.onQueue {
            let connection = QUICConnection(context: NetworkContext.implicitContext)
            connection.setLocalMaxDatagramFrameSizeFromExternalTest(65535)
            return connection
        }
        stats = Statistics()
    }

    override func tearDown() {
        // The connection was built directly rather than attached to a stack, so nothing else
        // hands its event state back.
        connection.context.onQueue { self.connection.destroyFromExternalTest() }
        connection = nil
    }

    // MARK: Padding (0x00)

    func testPaddingInit() throws {
        // sentinel value of 0xff to make sure padding works correctly
        let bytes: [UInt8] = [
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0xff,
        ]
        var frame = Frame(copyBuffer: bytes)
        let paddingFrame = try FramePadding(frame: &frame, packetNumberSpace: .applicationData)
        XCTAssertEqual(paddingFrame.extraPadding, 39)
        frame.finalize(success: true)
    }

    func testPaddingInitOneByte() throws {
        // sentinel value of 0xff to make sure padding works correctly
        let bytes: [UInt8] = [0x00, 0xff]
        var frame = Frame(copyBuffer: bytes)
        let paddingFrame = try FramePadding(frame: &frame, packetNumberSpace: .applicationData)
        XCTAssertEqual(paddingFrame.extraPadding, 0)
        frame.finalize(success: true)
    }

    func testPaddingInitStopsAtFirstNonZeroByte() throws {
        // Offset 0 is the frame type byte, so start at 1
        for sentinelOffset in 1..<87 {
            var bytes = [UInt8](repeating: 0x00, count: 87)
            bytes[sentinelOffset] = 0xff

            var frame = Frame(copyBuffer: bytes)
            let paddingFrame = try FramePadding(frame: &frame, packetNumberSpace: .applicationData)
            XCTAssertEqual(paddingFrame.extraPadding, sentinelOffset - 1)
            frame.finalize(success: true)
        }
    }

    func testPaddingInitAllZeroes() throws {
        let bytes = [UInt8](repeating: 0x00, count: 87)
        var frame = Frame(copyBuffer: bytes)
        let paddingFrame = try FramePadding(frame: &frame, packetNumberSpace: .applicationData)
        XCTAssertEqual(paddingFrame.extraPadding, 86)
        frame.finalize(success: true)
    }

    func testPaddingWritingOneByte() throws {
        let expectedBytes: [UInt8] = [0x00]
        var frame = Frame(count: expectedBytes.count)
        try FramePadding.write(frame: &frame, length: expectedBytes.count)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testPaddingWritingFixed() throws {
        let expectedBytes: [UInt8] = [
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        ]
        var frame = Frame(count: expectedBytes.count)
        try FramePadding.write(frame: &frame, length: expectedBytes.count)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testPaddingShortBuffer() throws {
        var frame = Frame(count: 39)
        XCTAssertThrowsError(try FramePadding.write(frame: &frame, length: 40))
        frame.finalize(success: true)
    }

    // MARK: Ping (0x01)

    func testPingInit() throws {
        let bytes: [UInt8] = [0x01]
        var frame = Frame(copyBuffer: bytes)
        let pingFrame = try FramePing(frame: &frame, packetNumberSpace: .applicationData)
        XCTAssertEqual(pingFrame.packetNumberSpace, .applicationData)
        frame.finalize(success: true)
    }

    func testPingWriting() throws {
        let expectedBytes: [UInt8] = [0x01]
        var frame = Frame(count: expectedBytes.count)
        try FramePing.write(frame: &frame)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    // MARK: Ack (0x02)

    func testAckInitSingleRange() throws {
        let bytes: [UInt8] = [0x02, 0x2c, 0x21, 0x00, 0x21]
        var frame = Frame(copyBuffer: bytes)
        let ackFrame = try FrameAck(frame: &frame, packetNumberSpace: .applicationData)
        XCTAssertEqual(ackFrame.packetNumberSpace, .applicationData)
        XCTAssertEqual(ackFrame.largest, 44)
        XCTAssertEqual(ackFrame.delay, 33)
        XCTAssertEqual(ackFrame.ranges.count, 1)
        XCTAssertEqual(ackFrame.ranges[0].gap, 0)
        XCTAssertEqual(ackFrame.ranges[0].range, 33)
        frame.finalize(success: true)
    }

    func testAckInitMissingRanges() throws {
        // Header declares a range count but no ACK range bytes follow
        let bytes: [UInt8] = [0x02, 0x2c, 0x21, 0x00]
        var frame = Frame(copyBuffer: bytes)
        do {
            _ = try FrameAck(frame: &frame, packetNumberSpace: .applicationData)
            XCTFail("Expected FrameAck parsing to fail")
        } catch {
            // Expected: the frame is missing its ACK ranges
        }
        frame.finalize(success: false)
    }

    func testAckInitMultiRange() throws {
        let bytes: [UInt8] = [0x02, 0x2c, 0x21, 0x02, 0x21, 0x0a, 0x0a, 0x03, 0x05]
        var frame = Frame(copyBuffer: bytes)
        let ackFrame = try FrameAck(frame: &frame, packetNumberSpace: .applicationData)
        XCTAssertEqual(ackFrame.packetNumberSpace, .applicationData)
        XCTAssertEqual(ackFrame.largest, 44)
        XCTAssertEqual(ackFrame.delay, 33)
        XCTAssertEqual(ackFrame.ranges.count, 3)
        XCTAssertEqual(ackFrame.ranges[0].gap, 0)
        XCTAssertEqual(ackFrame.ranges[0].range, 33)
        XCTAssertEqual(ackFrame.ranges[1].gap, 10)
        XCTAssertEqual(ackFrame.ranges[1].range, 10)
        XCTAssertEqual(ackFrame.ranges[2].gap, 3)
        XCTAssertEqual(ackFrame.ranges[2].range, 5)

        frame.finalize(success: true)
    }

    func testAckWritingSingleRange() throws {
        let expectedBytes: [UInt8] = [0x02, 0x21, 0x2c, 0x00, 0x21]
        var ackFrame = FrameAck(
            packetNumberSpace: PacketNumberSpace.applicationData,
            largest: 33,
            delay: 44
        )
        ackFrame.addRange(range: 33)
        var frame = Frame(count: expectedBytes.count)
        try ackFrame.write(frame: &frame)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testAckWritingMultiRange() throws {
        let expectedBytes: [UInt8] = [0x02, 0x20, 0x0b, 0x01, 0x0a, 0x0a, 0x03]
        var ackFrame = FrameAck(
            packetNumberSpace: PacketNumberSpace.applicationData,
            largest: 32,
            delay: 11
        )
        ackFrame.addRange(gap: 10, range: 10)
        ackFrame.addRange(gap: 5, range: 3)

        var frame = Frame(count: expectedBytes.count)
        try ackFrame.write(frame: &frame)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testAckWritingSingleRangeEmptyECN() throws {
        let expectedBytes: [UInt8] = [0x02, 0x21, 0x2c, 0x00, 0x21]
        var ackFrame = FrameAck(
            packetNumberSpace: PacketNumberSpace.applicationData,
            largest: 33,
            delay: 44
        )
        ackFrame.addRange(range: 33)
        ackFrame.ecnCounter = ECNCounter(ect0: 0, ect1: 0, ce: 0)

        var frame = Frame(count: expectedBytes.count)
        try ackFrame.write(frame: &frame)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testAckLargeDelay() throws {
        let bytes: [UInt8] = [0x02, 0x2c, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x21]
        var frame = Frame(copyBuffer: bytes)
        let ackFrame = try FrameAck(frame: &frame, packetNumberSpace: .applicationData)
        XCTAssertEqual(ackFrame.packetNumberSpace, .applicationData)
        XCTAssertEqual(ackFrame.largest, 44)

        // The giant delay value is capped at UInt32.max
        XCTAssertEqual(ackFrame.delay, UInt64(UInt32.max))

        // Ensure that converting to duration works
        let delayDuration = NetworkDuration.microseconds(ackFrame.delay)
        XCTAssertEqual(ackFrame.delay, UInt64(delayDuration.microseconds))

        XCTAssertEqual(ackFrame.ranges.count, 1)
        XCTAssertEqual(ackFrame.ranges[0].gap, 0)
        XCTAssertEqual(ackFrame.ranges[0].range, 33)
        frame.finalize(success: true)
    }

    // MARK: Ack ECN (0x03)

    func testAckECNInitSingleRange() throws {
        let bytes: [UInt8] = [0x03, 0x2c, 0x21, 0x00, 0x21, 0x03, 0x02, 0x06]
        var frame = Frame(copyBuffer: bytes)
        let ackFrame = try FrameAck(frame: &frame, packetNumberSpace: .applicationData)

        XCTAssertEqual(ackFrame.packetNumberSpace, .applicationData)
        XCTAssertEqual(ackFrame.largest, 44)
        XCTAssertEqual(ackFrame.delay, 33)
        XCTAssertEqual(ackFrame.ranges.count, 1)
        XCTAssertEqual(ackFrame.ranges[0].gap, 0)
        XCTAssertEqual(ackFrame.ranges[0].range, 33)
        XCTAssertEqual(ackFrame.ecnCounter?.ect0, 3)
        XCTAssertEqual(ackFrame.ecnCounter?.ect1, 2)
        XCTAssertEqual(ackFrame.ecnCounter?.ce, 6)
        frame.finalize(success: true)
    }

    func testAckECNInitMultiRange() throws {
        let bytes: [UInt8] = [
            0x03, 0x2c, 0x21, 0x02, 0x21, 0x0a, 0x0a, 0x03, 0x05, 0x03, 0x02, 0x06,
        ]
        var frame = Frame(copyBuffer: bytes)
        let ackFrame = try FrameAck(frame: &frame, packetNumberSpace: .applicationData)
        XCTAssertEqual(ackFrame.packetNumberSpace, .applicationData)
        XCTAssertEqual(ackFrame.largest, 44)
        XCTAssertEqual(ackFrame.delay, 33)
        XCTAssertEqual(ackFrame.ranges.count, 3)
        XCTAssertEqual(ackFrame.ranges[0].gap, 0)
        XCTAssertEqual(ackFrame.ranges[0].range, 33)
        XCTAssertEqual(ackFrame.ranges[1].gap, 10)
        XCTAssertEqual(ackFrame.ranges[1].range, 10)
        XCTAssertEqual(ackFrame.ranges[2].gap, 3)
        XCTAssertEqual(ackFrame.ranges[2].range, 5)
        XCTAssertEqual(ackFrame.ecnCounter?.ect0, 3)
        XCTAssertEqual(ackFrame.ecnCounter?.ect1, 2)
        XCTAssertEqual(ackFrame.ecnCounter?.ce, 6)
        frame.finalize(success: true)
    }

    func testAckECNWritingSingleRange() throws {
        let expectedBytes: [UInt8] = [0x03, 0x21, 0x2c, 0x00, 0x21, 0x03, 0x02, 0x06]
        var ackFrame = FrameAck(
            packetNumberSpace: PacketNumberSpace.applicationData,
            largest: 33,
            delay: 44
        )
        ackFrame.addRange(range: 33)
        ackFrame.ecnCounter = ECNCounter(ect0: 3, ect1: 2, ce: 6)

        var frame = Frame(count: expectedBytes.count)
        try ackFrame.write(frame: &frame)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testAckECNWritingMultiRange() throws {

        // ACK ECN Frame
        let expectedBytesECN: [UInt8] = [
            0x03, 0x20, 0x0b, 0x02, 0x21, 0x0, 0x0a, 0x0a, 0x05, 0x06, 0x03, 0x09,
        ]
        var ackFrameECN = FrameAck(
            packetNumberSpace: PacketNumberSpace.applicationData,
            largest: 32,
            delay: 11
        )
        ackFrameECN.addRange(range: 33)
        ackFrameECN.addRange(gap: 10, range: 10)
        ackFrameECN.addRange(gap: 3, range: 5)
        ackFrameECN.ecnCounter = ECNCounter(ect0: 6, ect1: 3, ce: 9)

        var frameECN = Frame(count: expectedBytesECN.count)
        try ackFrameECN.write(frame: &frameECN)
        XCTAssertTrue(frameECN.allBytesCopy!.elementsEqual(expectedBytesECN))
        frameECN.finalize(success: true)

        // ACK Frame now
        let expectedBytesACK: [UInt8] = [
            0x02, 0x20, 0x0b, 0x02, 0x21, 0x0, 0x0a, 0x0a, 0x05,
        ]
        var ackFrame = FrameAck(
            packetNumberSpace: PacketNumberSpace.applicationData,
            largest: 32,
            delay: 11
        )
        ackFrame.addRange(range: 33)
        ackFrame.addRange(gap: 10, range: 10)
        ackFrame.addRange(gap: 3, range: 5)

        var frameACK = Frame(count: expectedBytesACK.count)
        try ackFrame.write(frame: &frameACK)
        XCTAssertTrue(frameACK.allBytesCopy!.elementsEqual(expectedBytesACK))
        frameACK.finalize(success: true)
    }

    // MARK: Reset Stream (0x04)

    func testResetStreamInit() throws {
        let bytes: [UInt8] = [
            0x04,
            0x37,
            0x29,
            0x80, 0x00, 0x82, 0x40,
        ]
        var frame = Frame(copyBuffer: bytes)
        let quicFrame = try FrameResetStream(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.id, QUICStreamID(55))
        XCTAssertEqual(quicFrame.code, 41)
        XCTAssertEqual(quicFrame.finalSize, 33344)
        frame.finalize(success: true)
    }

    func testResetStreamTruncated() throws {
        let bytes: [UInt8] = [
            0x04,
            0x37,
            0x29,
            0x80, 0x00,
        ]
        var frame = Frame(copyBuffer: bytes)
        do {
            _ = try FrameResetStream(frame: &frame, stats: &stats)
            XCTFail("Should have thrown error for frame creation")
        } catch {
            // Expect error
        }
        frame.finalize(success: true)
    }

    func testResetStreamWriting() throws {
        let expectedBytes: [UInt8] = [
            0x04,
            0x37,
            0x29,
            0x80, 0x00, 0x82, 0x40,
        ]
        var frame = Frame(count: 7)
        try FrameResetStream.write(frame: &frame, id: QUICStreamID(55), code: 41, finalSize: 33344, stats: &stats)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testResetStreamShortBuffer() throws {
        var frame = Frame(count: 6)
        XCTAssertThrowsError(
            try FrameResetStream.write(
                frame: &frame,
                id: QUICStreamID(55),
                code: 41,
                finalSize: 33344,
                stats: &stats
            )
        )
        frame.finalize(success: true)
    }

    // MARK: Stop Sending (0x05)

    func testStopSendingInit() throws {
        let bytes: [UInt8] = [
            0x05,
            0x40,
            0x5c, 0x6b, 0x67,
        ]
        var frame = Frame(copyBuffer: bytes)
        let quicFrame = try FrameStopSending(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.id, QUICStreamID(92))
        XCTAssertEqual(quicFrame.code, 11111)
        frame.finalize(success: true)
    }

    func testStopSendingTruncated() throws {
        let bytes: [UInt8] = [
            0x05,
            0x40,
            0x5c, 0x6b,
        ]
        var frame = Frame(copyBuffer: bytes)
        do {
            _ = try FrameStopSending(frame: &frame, stats: &stats)
            XCTFail("Should have thrown error for frame creation")
        } catch {
            // Expect error
        }
        frame.finalize(success: true)
    }

    func testStopSendingWriting() throws {
        let expectedBytes: [UInt8] = [
            0x05,
            0x40,
            0x5c, 0x6b, 0x67,
        ]
        var frame = Frame(count: expectedBytes.count)
        try FrameStopSending.write(frame: &frame, id: QUICStreamID(92), code: 11111, stats: &stats)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testStopSendingShortBuffer() throws {
        var frame = Frame(count: 4)
        XCTAssertThrowsError(
            try FrameStopSending.write(frame: &frame, id: QUICStreamID(92), code: 11111, stats: &stats)
        )
        frame.finalize(success: true)
    }

    // MARK: Crypto (0x06)

    func testCryptoInit() throws {
        let bytes: [UInt8] = [
            0x06,
            0x03,
            0x03,
            0xab, 0xba, 0x11,
        ]
        var frame = Frame(copyBuffer: bytes)
        var quicFrame = try FrameCrypto(
            frame: &frame,
            packetNumberSpace: .applicationData,
            stats: &stats
        )
        XCTAssertEqual(quicFrame.offset, 3)
        XCTAssertEqual(quicFrame.length, 3)
        XCTAssertEqual(quicFrame.data, [0xab, 0xba, 0x11])
        quicFrame.frame.finalize(success: true)
        frame.finalize(success: true)
    }

    func testCryptoTruncated() throws {
        let bytes: [UInt8] = [
            0x06,
            0x03,
            0x03,
            0xab, 0xba,
        ]
        var frame = Frame(copyBuffer: bytes)
        do {
            _ = try FrameCrypto(frame: &frame, packetNumberSpace: .applicationData, stats: &stats)
            XCTFail("Should have thrown error for frame creation")
        } catch {
            // Expect error
        }
        frame.finalize(success: true)
    }

    func testCryptoWriting() throws {
        let expectedBytes: [UInt8] = [
            0x06,
            0x03,
            0x03,
            0xab, 0xba, 0x11,
        ]
        var frame = Frame(count: expectedBytes.count)
        try FrameCrypto.write(
            frame: &frame,
            stats: &stats,
            packetNumberSpace: .applicationData,
            offset: 3,
            data: [0xab, 0xba, 0x11]
        )
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testCryptoShortBuffer() throws {
        var frame = Frame(count: 5)
        XCTAssertThrowsError(
            try FrameCrypto.write(
                frame: &frame,
                stats: &stats,
                packetNumberSpace: .applicationData,
                offset: 3,
                data: [0xab, 0xba, 0x11]
            )
        )
        frame.finalize(success: true)
    }

    // MARK: New Token (0x07)

    func testNewTokenInit() throws {
        let bytes: [UInt8] = [
            0x07,
            0x04,
            0xaa, 0xbb, 0xcc, 0x44,
        ]
        var frame = Frame(copyBuffer: bytes)
        let quicFrame = try FrameNewToken(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.token.count, 4)
        XCTAssertEqual(quicFrame.token, [0xaa, 0xbb, 0xcc, 0x44])
        frame.finalize(success: true)
    }

    func testNewTokenTruncated() throws {
        let bytes: [UInt8] = [
            0x07,
            0x04,
            0xaa, 0xbb,
        ]
        var frame = Frame(copyBuffer: bytes)
        do {
            _ = try FrameNewToken(frame: &frame, stats: &stats)
            XCTFail("Should have thrown error for frame creation")
        } catch {
            // Expect error
        }
        frame.finalize(success: true)
    }

    func testNewTokenWriting() throws {
        let token: [UInt8] = [0xaa, 0xbb, 0xcc, 0x44]
        let expectedBytes: [UInt8] = [
            0x07,
            0x04,
            0xaa, 0xbb, 0xcc, 0x44,
        ]
        let _ = FrameNewToken(token: token)
        var frame = Frame(count: expectedBytes.count)
        try FrameNewToken.write(frame: &frame, token: token, stats: &stats)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testNewTokenShortBuffer() throws {
        let token: [UInt8] = [0xaa, 0xbb, 0xcc, 0x44]
        let _ = FrameNewToken(token: [0xaa, 0xbb, 0xcc, 0x44])
        var frame = Frame(count: 5)
        XCTAssertThrowsError(try FrameNewToken.write(frame: &frame, token: token, stats: &stats))
        frame.finalize(success: true)
    }

    // MARK: Stream (0x08)

    func testStreamInit() throws {
        let bytes: [UInt8] = [
            0x08,
            0x06,
            0xaa, 0xbb, 0xcc, 0x44,
        ]
        var frame = Frame(copyBuffer: bytes)
        var quicFrame = try FrameStreamReceived(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.id, QUICStreamID(6))
        XCTAssertEqual(quicFrame.offset, 0)
        XCTAssertEqual(quicFrame.length, 4)
        XCTAssertEqual(quicFrame.data, [0xaa, 0xbb, 0xcc, 0x44])
        XCTAssertEqual(quicFrame.isFinal, false)
        quicFrame.frame.finalize(success: true)
        frame.finalize(success: true)
    }

    func testStreamEmptyInit() throws {
        let bytes: [UInt8] = [
            0x08,
            0x04,
        ]
        var frame = Frame(copyBuffer: bytes)
        var quicFrame = try FrameStreamReceived(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.id, QUICStreamID(4))
        XCTAssertEqual(quicFrame.offset, 0)
        XCTAssertEqual(quicFrame.length, 0)
        XCTAssertEqual(quicFrame.isFinal, false)
        quicFrame.frame.finalize(success: true)
        frame.finalize(success: true)
    }

    func testStreamTruncated() throws {
        let bytes: [UInt8] = [
            0x08
        ]
        var frame = Frame(copyBuffer: bytes)
        do {
            _ = try FrameStreamReceived(frame: &frame, stats: &stats)
            XCTFail("Should have thrown error for frame creation")
        } catch {
            // Expect error
        }
        frame.finalize(success: true)
    }

    // We always encode the length so don't write stream frames with type 0x08

    // MARK: Stream, Final (0x09)

    func testStreamFinalInit() throws {
        let bytes: [UInt8] = [
            0x09,
            0x06,
            0xaa, 0xbb, 0xcc, 0x44,
        ]
        var frame = Frame(copyBuffer: bytes)
        var quicFrame = try FrameStreamReceived(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.id, QUICStreamID(6))
        XCTAssertEqual(quicFrame.offset, 0)
        XCTAssertEqual(quicFrame.length, 4)
        XCTAssertEqual(quicFrame.data, [0xaa, 0xbb, 0xcc, 0x44])
        XCTAssertEqual(quicFrame.isFinal, true)
        quicFrame.frame.finalize(success: true)
        frame.finalize(success: true)
    }

    func testStreamFinalEmptyInit() throws {
        let bytes: [UInt8] = [
            0x09,
            0x04,
        ]
        var frame = Frame(copyBuffer: bytes)
        var quicFrame = try FrameStreamReceived(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.id, QUICStreamID(4))
        XCTAssertEqual(quicFrame.offset, 0)
        XCTAssertEqual(quicFrame.length, 0)
        XCTAssertEqual(quicFrame.isFinal, true)
        quicFrame.frame.finalize(success: true)
        frame.finalize(success: true)
    }

    func testStreamFinalTruncated() throws {
        let bytes: [UInt8] = [
            0x09
        ]
        var frame = Frame(copyBuffer: bytes)
        do {
            _ = try FrameStreamReceived(frame: &frame, stats: &stats)
            XCTFail("Should have thrown error for frame creation")
        } catch {
            // Expect error
        }
        frame.finalize(success: true)
    }

    // We always encode the length so don't write stream frames with type 0x09

    // MARK: Stream, Length (0x0a)

    func testStreamLengthInit() throws {
        let bytes: [UInt8] = [
            0x0a,
            0x06,
            0x04,
            0xaa, 0xbb, 0xcc, 0x44,
        ]
        var frame = Frame(copyBuffer: bytes)
        var quicFrame = try FrameStreamReceived(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.id, QUICStreamID(6))
        XCTAssertEqual(quicFrame.offset, 0)
        XCTAssertEqual(quicFrame.length, 4)
        XCTAssertEqual(quicFrame.data, [0xaa, 0xbb, 0xcc, 0x44])
        XCTAssertEqual(quicFrame.isFinal, false)
        quicFrame.frame.finalize(success: true)
        frame.finalize(success: true)
    }

    func testStreamLengthEmptyInit() throws {
        let bytes: [UInt8] = [
            0x0a,
            0x04,
            0x00,
        ]
        var frame = Frame(copyBuffer: bytes)
        var quicFrame = try FrameStreamReceived(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.id, QUICStreamID(4))
        XCTAssertEqual(quicFrame.offset, 0)
        XCTAssertEqual(quicFrame.length, 0)
        XCTAssertEqual(quicFrame.isFinal, false)
        quicFrame.frame.finalize(success: true)
        frame.finalize(success: true)
    }

    func testStreamLengthTruncated() throws {
        let bytes: [UInt8] = [
            0x0a,
            0x04,
        ]
        var frame = Frame(copyBuffer: bytes)
        do {
            _ = try FrameStreamReceived(frame: &frame, stats: &stats)
            XCTFail("Should have thrown error for frame creation")
        } catch {
            // Expect error
        }
        frame.finalize(success: true)
    }

    func testStreamLengthWriting() throws {
        try self.connection.context.onQueue {
            let expectedBytes: [UInt8] = [
                0x0a,
                0x06,
                0x04,
                0xaa, 0xbb, 0xcc, 0x44,
            ]
            var frame = Frame(count: expectedBytes.count)
            defer {
                frame.finalize(success: true)
            }

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(6), logPrefixer: .init("Test"))
            let sendData = Frame(copyBuffer: [0xaa, 0xbb, 0xcc, 0x44])
            defer {
                stream.send.buffer.empty()
            }
            let lengthToWrite = UInt64(sendData.unclaimedLength)
            stream.send.buffer.addSendData(sendData, isLast: false)
            _ = try FrameStreamSendMetadata.write(
                into: &frame,
                stats: &stats,
                stream: &stream,
                offset: 0,
                length: lengthToWrite,
                isFinal: false
            )
            XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        }
    }

    func testStreamLengthEmptyWriting() throws {
        try self.connection.context.onQueue {
            let expectedBytes: [UInt8] = [
                0x0a,
                0x04,
                0x00,
            ]
            var frame = Frame(count: expectedBytes.count)
            defer {
                frame.finalize(success: true)
            }

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(4), logPrefixer: .init("Test"))
            _ = try FrameStreamSendMetadata.write(
                into: &frame,
                stats: &stats,
                stream: &stream,
                offset: 0,
                length: 0,
                isFinal: false
            )
            XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        }
    }

    func testStreamLengthWritingFailure() throws {
        try self.connection.context.onQueue {
            let expectedBytes: [UInt8] = [
                0x0a,
                0x06,
                0x04,
                0xaa, 0xbb, 0xcc, 0x44,
            ]
            var frame = Frame(count: expectedBytes.count)
            defer {
                frame.finalize(success: true)
            }

            XCTAssertEqual(frame.unclaimedLength, 7)

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(6), logPrefixer: .init("Test"))
            defer {
                stream.send.buffer.empty()
            }
            let lengthToWrite = UInt64(4)

            XCTAssertThrowsError(
                try FrameStreamSendMetadata.write(
                    into: &frame,
                    stats: &stats,
                    stream: &stream,
                    offset: 0,
                    length: lengthToWrite,
                    isFinal: false
                )
            )

            // Ensure no bytes were claimed
            XCTAssertEqual(frame.unclaimedLength, 7)
        }
    }

    func testStreamLengthShortBuffer() throws {
        try self.connection.context.onQueue {
            var frame = Frame(count: 2)
            // TODO: it should fit Type+StreamID, no offset/length/data is needed!
            defer {
                frame.finalize(success: true)
            }

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(6), logPrefixer: .init("Test"))
            let lengthToWrite = UInt64(0)
            XCTAssertThrowsError(
                try FrameStreamSendMetadata.write(
                    into: &frame,
                    stats: &stats,
                    stream: &stream,
                    offset: 0,
                    length: lengthToWrite,
                    isFinal: false
                )
            )
        }
    }

    // MARK: Stream, Length+Final (0x0b)

    func testStreamLengthFinalInit() throws {
        let bytes: [UInt8] = [
            0x0b,
            0x06,
            0x04,
            0xaa, 0xbb, 0xcc, 0x44,
        ]
        var frame = Frame(copyBuffer: bytes)
        var quicFrame = try FrameStreamReceived(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.id, QUICStreamID(6))
        XCTAssertEqual(quicFrame.offset, 0)
        XCTAssertEqual(quicFrame.length, 4)
        XCTAssertEqual(quicFrame.data, [0xaa, 0xbb, 0xcc, 0x44])
        XCTAssertEqual(quicFrame.isFinal, true)
        quicFrame.frame.finalize(success: true)
        frame.finalize(success: true)
    }

    func testStreamLengthFinalEmptyInit() throws {
        let bytes: [UInt8] = [
            0x0b,
            0x04,
            0x00,
        ]
        var frame = Frame(copyBuffer: bytes)
        var quicFrame = try FrameStreamReceived(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.id, QUICStreamID(4))
        XCTAssertEqual(quicFrame.offset, 0)
        XCTAssertEqual(quicFrame.length, 0)
        XCTAssertEqual(quicFrame.isFinal, true)
        quicFrame.frame.finalize(success: true)
        frame.finalize(success: true)
    }

    func testStreamLengthFinalTruncated() throws {
        let bytes: [UInt8] = [
            0x0b,
            0x04,
        ]
        var frame = Frame(copyBuffer: bytes)
        do {
            _ = try FrameStreamReceived(frame: &frame, stats: &stats)
            XCTFail("Should have thrown error for frame creation")
        } catch {
            // Expect error
        }
        frame.finalize(success: true)
    }

    func testStreamLengthFinalWriting() throws {
        try self.connection.context.onQueue {

            let expectedBytes: [UInt8] = [
                0x0b,
                0x06,
                0x04,
                0xaa, 0xbb, 0xcc, 0x44,
            ]
            var frame = Frame(count: expectedBytes.count)
            defer {
                frame.finalize(success: true)
            }

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(6), logPrefixer: .init("Test"))
            let sendData = Frame(copyBuffer: [0xaa, 0xbb, 0xcc, 0x44])
            defer {
                stream.send.buffer.empty()
            }
            let lengthToWrite = UInt64(sendData.unclaimedLength)
            stream.send.buffer.addSendData(sendData, isLast: true)
            _ = try FrameStreamSendMetadata.write(
                into: &frame,
                stats: &stats,
                stream: &stream,
                offset: 0,
                length: lengthToWrite,
                isFinal: true
            )
            XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        }
    }

    func testStreamLengthFinalEmptyWriting() throws {
        try self.connection.context.onQueue {
            let expectedBytes: [UInt8] = [
                0x0b,
                0x04,
                0x00,
            ]
            var frame = Frame(count: expectedBytes.count)
            defer {
                frame.finalize(success: true)
            }

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(4), logPrefixer: .init("Test"))
            _ = try FrameStreamSendMetadata.write(
                into: &frame,
                stats: &stats,
                stream: &stream,
                offset: 0,
                length: 0,
                isFinal: true
            )
            XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        }
    }

    func testStreamLengthFinalEmptyWritingExtraSpace() throws {
        try self.connection.context.onQueue {
            let expectedBytes: [UInt8] = [
                0x0b,
                0x04,
                0x00,
            ]
            var frame = Frame(count: expectedBytes.count + 1)  // Add extra byte space
            defer {
                frame.finalize(success: true)
            }

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(4), logPrefixer: .init("Test"))
            let length = try FrameStreamSendMetadata.write(
                into: &frame,
                stats: &stats,
                stream: &stream,
                offset: 0,
                length: 0,
                isFinal: true
            )
            XCTAssertEqual(length, 0)
            var frameBytes: [UInt8] = frame.allBytesCopy!
            frameBytes.removeLast()  // Remove extra byte space
            XCTAssertEqual(expectedBytes, frameBytes)
        }
    }

    func testStreamFinalShortBuffer() throws {
        try self.connection.context.onQueue {
            // frame must have room for Type and Stream ID, but offset and length
            // won't be written unless necessary. So with only 1byte it throws.
            var frame = Frame(count: 1)
            defer {
                frame.finalize(success: true)
            }

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(6), logPrefixer: .init("Test"))
            XCTAssertThrowsError(
                try FrameStreamSendMetadata.write(
                    into: &frame,
                    stats: &stats,
                    stream: &stream,
                    offset: 0,
                    length: 0,
                    isFinal: true
                )
            )
        }
    }

    func testStreamFinalEmptyWriting() throws {
        try self.connection.context.onQueue {
            let expectedBytes: [UInt8] = [
                0x09,
                0x04,
            ]
            var frame = Frame(count: expectedBytes.count)
            defer {
                frame.finalize(success: true)
            }
            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(4), logPrefixer: .init("Test"))
            let length = try FrameStreamSendMetadata.write(
                into: &frame,
                stats: &stats,
                stream: &stream,
                offset: 0,
                length: 0,
                isFinal: true
            )
            XCTAssertEqual(length, 0)
            let frameBytes: [UInt8] = frame.allBytesCopy!
            XCTAssertEqual(expectedBytes, frameBytes)
        }
    }

    // MARK: Stream, Offset (0x0c)

    func testStreamOffsetInit() throws {
        let bytes: [UInt8] = [
            0x0c,
            0x06,
            0x0a,
            0xaa, 0xbb, 0xcc, 0x44,
        ]
        var frame = Frame(copyBuffer: bytes)
        var quicFrame = try FrameStreamReceived(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.id, QUICStreamID(6))
        XCTAssertEqual(quicFrame.offset, 10)
        XCTAssertEqual(quicFrame.length, 4)
        XCTAssertEqual(quicFrame.data, [0xaa, 0xbb, 0xcc, 0x44])
        XCTAssertEqual(quicFrame.isFinal, false)
        quicFrame.frame.finalize(success: true)
        frame.finalize(success: true)
    }

    func testStreamOffsetEmptyInit() throws {
        let bytes: [UInt8] = [
            0x0c,
            0x04,
            0x0a,
        ]
        var frame = Frame(copyBuffer: bytes)
        var quicFrame = try FrameStreamReceived(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.id, QUICStreamID(4))
        XCTAssertEqual(quicFrame.offset, 10)
        XCTAssertEqual(quicFrame.length, 0)
        XCTAssertEqual(quicFrame.isFinal, false)
        quicFrame.frame.finalize(success: true)
        frame.finalize(success: true)
    }

    func testStreamOffsetTruncated() throws {
        let bytes: [UInt8] = [
            0x0c,
            0x06,
        ]
        var frame = Frame(copyBuffer: bytes)
        do {
            _ = try FrameStreamReceived(frame: &frame, stats: &stats)
            XCTFail("Should have thrown error for frame creation")
        } catch {
            // Expect error
        }
        frame.finalize(success: true)
    }

    // We always encode the length so don't write stream frames with type 0x0c

    // MARK: Stream, Offset+Final (0x0d)

    func testStreamOffsetFinalInit() throws {
        let bytes: [UInt8] = [
            0x0d,
            0x06,
            0x0a,
            0xaa, 0xbb, 0xcc, 0x44,
        ]
        var frame = Frame(copyBuffer: bytes)
        var quicFrame = try FrameStreamReceived(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.id, QUICStreamID(6))
        XCTAssertEqual(quicFrame.offset, 10)
        XCTAssertEqual(quicFrame.length, 4)
        XCTAssertEqual(quicFrame.data, [0xaa, 0xbb, 0xcc, 0x44])
        XCTAssertEqual(quicFrame.isFinal, true)
        quicFrame.frame.finalize(success: true)
        frame.finalize(success: true)
    }

    func testStreamOffsetFinalEmptyInit() throws {
        let bytes: [UInt8] = [
            0x0d,
            0x04,
            0x0a,
        ]
        var frame = Frame(copyBuffer: bytes)
        var quicFrame = try FrameStreamReceived(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.id, QUICStreamID(4))
        XCTAssertEqual(quicFrame.offset, 10)
        XCTAssertEqual(quicFrame.length, 0)
        XCTAssertEqual(quicFrame.isFinal, true)
        quicFrame.frame.finalize(success: true)
        frame.finalize(success: true)
    }

    func testStreamOffsetFinalTruncated() throws {
        let bytes: [UInt8] = [
            0x0d,
            0x06,
        ]
        var frame = Frame(copyBuffer: bytes)
        do {
            _ = try FrameStreamReceived(frame: &frame, stats: &stats)
            XCTFail("Should have thrown error for frame creation")
        } catch {
            // Expect error
        }
        frame.finalize(success: true)
    }

    // We always encode the length so don't write stream frames with type 0x0d

    // MARK: Stream, Offset+Length (0x0e)

    func testStreamOffsetLengthInit() throws {
        let bytes: [UInt8] = [
            0x0e,
            0x06,
            0x0a,
            0x04,
            0xaa, 0xbb, 0xcc, 0x44,
        ]
        var frame = Frame(copyBuffer: bytes)
        var quicFrame = try FrameStreamReceived(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.id, QUICStreamID(6))
        XCTAssertEqual(quicFrame.offset, 10)
        XCTAssertEqual(quicFrame.length, 4)
        XCTAssertEqual(quicFrame.data, [0xaa, 0xbb, 0xcc, 0x44])
        quicFrame.frame.finalize(success: true)
        frame.finalize(success: true)
    }

    func testStreamOffsetLengthEmptyInit() throws {
        let bytes: [UInt8] = [
            0x0e,
            0x04,
            0x01,
            0x00,
        ]
        var frame = Frame(copyBuffer: bytes)
        var quicFrame = try FrameStreamReceived(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.id, QUICStreamID(4))
        XCTAssertEqual(quicFrame.offset, 1)
        XCTAssertEqual(quicFrame.length, 0)
        quicFrame.frame.finalize(success: true)
        frame.finalize(success: true)
    }

    func testStreamOffsetLengthTruncated() throws {
        let bytes: [UInt8] = [
            0x0e,
            0x06,
            0x0a,
            0x04,
            0xaa, 0xbb,
        ]
        var frame = Frame(copyBuffer: bytes)
        do {
            _ = try FrameStreamReceived(frame: &frame, stats: &stats)
            XCTFail("Should have thrown error for frame creation")
        } catch {
            // Expect error
        }
        frame.finalize(success: true)
    }

    func testStreamOffsetLengthWriting() throws {
        try self.connection.context.onQueue {
            let expectedBytes: [UInt8] = [
                0x0e,
                0x06,
                0x0a,
                0x04,
                0xaa, 0xbb, 0xcc, 0x44,
            ]
            var frame = Frame(count: expectedBytes.count)
            defer {
                frame.finalize(success: true)
            }

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(6), logPrefixer: .init("Test"))
            let sendDataBeforeOffset10 = Frame(copyBuffer: Array(repeating: UInt8(0), count: 10))
            let sendData = Frame(copyBuffer: [0xaa, 0xbb, 0xcc, 0x44])
            defer {
                stream.send.buffer.empty()
            }
            let lengthToWrite = UInt64(sendData.unclaimedLength)
            stream.send.buffer.addSendData(sendDataBeforeOffset10, isLast: false)
            stream.send.buffer.addSendData(sendData, isLast: false)
            _ = try FrameStreamSendMetadata.write(
                into: &frame,
                stats: &stats,
                stream: &stream,
                offset: 10,
                length: lengthToWrite,
                isFinal: false
            )
            XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        }
    }

    func testStreamNotEnoughSendBuffer() throws {
        try self.connection.context.onQueue {
            var frame = Frame(count: 8)
            defer {
                frame.finalize(success: true)
            }

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(6), logPrefixer: .init("Test"))
            let sendData = Frame(copyBuffer: [0xaa, 0xbb, 0xcc, 0x44])
            defer {
                stream.send.buffer.empty()
            }
            let lengthToWrite = UInt64(sendData.unclaimedLength)
            stream.send.buffer.addSendData(sendData, isLast: false)
            // We just have 4 bytes sendBuffer at offset 0, nothing at offset 10
            XCTAssertThrowsError(
                try FrameStreamSendMetadata.write(
                    into: &frame,
                    stats: &stats,
                    stream: &stream,
                    offset: 10,
                    length: lengthToWrite,
                    isFinal: false
                )
            )
        }
    }

    func testStreamOffsetLengthEmptyWriting() throws {
        try self.connection.context.onQueue {
            let expectedBytes: [UInt8] = [
                0x0e,
                0x04,
                0x01,
                0x00,
            ]
            var frame = Frame(count: expectedBytes.count)
            defer {
                frame.finalize(success: true)
            }

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(4), logPrefixer: .init("Test"))

            // Add data to sendBuffer, it won't be sent because write is for 0 length
            let sendData = Frame(copyBuffer: [0xaa, 0xbb, 0xcc, 0x44])
            defer {
                stream.send.buffer.empty()
            }
            stream.send.buffer.addSendData(sendData, isLast: false)

            _ = try FrameStreamSendMetadata.write(
                into: &frame,
                stats: &stats,
                stream: &stream,
                offset: 1,
                length: 0,
                isFinal: false
            )
            XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        }
    }

    func testStreamOffsetNoLengthShortBuffer() throws {
        try self.connection.context.onQueue {
            var frame = Frame(count: 3)
            defer {
                frame.finalize(success: true)
            }

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(6), logPrefixer: .init("Test"))
            let sendData = Frame(copyBuffer: [0xaa, 0xbb, 0xcc, 0x44])
            let sendDataBeforeOffset10 = Frame(copyBuffer: Array(repeating: UInt8(0), count: 10))
            defer {
                stream.send.buffer.empty()
            }
            let lengthToWrite = UInt64(sendData.unclaimedLength)

            stream.send.buffer.addSendData(sendDataBeforeOffset10, isLast: false)
            stream.send.buffer.addSendData(sendData, isLast: false)

            XCTAssertThrowsError(
                try FrameStreamSendMetadata.write(
                    into: &frame,
                    stats: &stats,
                    stream: &stream,
                    offset: 10,
                    length: lengthToWrite,
                    isFinal: false
                )
            )
        }
    }

    func testStreamOffsetNoLengthMinimalBuffer() throws {
        try self.connection.context.onQueue {
            // If we don't need to write length, it can actually fit one byte
            let expectedBytes: [UInt8] = [
                0x0c,
                0x04,
                0x0a,
                0xaa,
            ]
            var frame = Frame(count: expectedBytes.count)
            defer {
                frame.finalize(success: true)
            }

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(4), logPrefixer: .init("Test"))
            let sendData = Frame(copyBuffer: [0xaa, 0xbb, 0xcc, 0x44])
            let sendDataBeforeOffset10 = Frame(copyBuffer: Array(repeating: UInt8(0), count: 10))
            defer {
                stream.send.buffer.empty()
            }
            let lengthToWrite = UInt64(sendData.unclaimedLength)

            stream.send.buffer.addSendData(sendDataBeforeOffset10, isLast: false)
            stream.send.buffer.addSendData(sendData, isLast: false)

            let length = try FrameStreamSendMetadata.write(
                into: &frame,
                stats: &stats,
                stream: &stream,
                offset: 10,
                length: lengthToWrite,
                isFinal: false
            )
            XCTAssertEqual(length, 1)
            let frameBytes: [UInt8] = frame.allBytesCopy!
            XCTAssertEqual(expectedBytes, frameBytes)
        }
    }

    func testStreamNoLengthLargeData() throws {
        try self.connection.context.onQueue {
            let expectedBytes: [UInt8] =
                [
                    0x0c,
                    0x06,
                    0x0a,
                    0xaa,
                ] + Array(repeating: 0xbb, count: 65_536) + [0x44]
            var frame = Frame(count: expectedBytes.count)
            defer {
                frame.finalize(success: true)
            }

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(6), logPrefixer: .init("Test"))
            let sendData = Frame(
                copyBuffer: [0xaa] + Array(repeating: 0xbb, count: 65_536) + [0x44]
            )
            let sendDataBeforeOffset10 = Frame(
                copyBuffer: Array(repeating: UInt8(0), count: 10)
            )
            defer {
                stream.send.buffer.empty()
            }
            let lengthToWrite = UInt64(sendData.unclaimedLength)
            stream.send.buffer.addSendData(sendDataBeforeOffset10, isLast: false)
            stream.send.buffer.addSendData(sendData, isLast: false)
            let length = try FrameStreamSendMetadata.write(
                into: &frame,
                stats: &stats,
                stream: &stream,
                offset: 10,
                length: lengthToWrite,
                isFinal: false
            )
            XCTAssertEqual(length, Int(lengthToWrite))
            let frameBytes: [UInt8] = frame.allBytesCopy!
            XCTAssertEqual(expectedBytes, frameBytes)
        }
    }

    func testStreamLengthLargeDataCannotFit() throws {
        try self.connection.context.onQueue {
            // A very large stream data, yielding a large VLE encoded Length field
            let streamData: [UInt8] = [0xaa] + Array(repeating: 0xbb, count: 65_536) + [0x44]
            let expectedBytes: [UInt8] =
                [
                    0x0e,
                    0x06,
                    0x0a,
                    0x80, 0x01, 0x00, 0x01,  // 65537 in VLE!
                ] + streamData
            // Not enough space, but enough that Length field will be needed
            var frame = Frame(count: expectedBytes.count - 1)
            defer {
                frame.finalize(success: true)
            }

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(6), logPrefixer: .init("Test"))
            let sendData = Frame(copyBuffer: streamData)
            let sendDataBeforeOffset10 = Frame(
                copyBuffer: Array(repeating: UInt8(0), count: 10)
            )
            defer {
                stream.send.buffer.empty()
            }
            let lengthToWrite = UInt64(sendData.unclaimedLength)
            stream.send.buffer.addSendData(sendDataBeforeOffset10, isLast: false)
            stream.send.buffer.addSendData(sendData, isLast: false)
            let length = try FrameStreamSendMetadata.write(
                into: &frame,
                stats: &stats,
                stream: &stream,
                offset: 10,
                length: lengthToWrite,
                isFinal: false
            )
            XCTAssertEqual(length, Int(lengthToWrite) - 1)  // Subtract the byte that cannot fit
            var expectedBytesActuallyWritten = expectedBytes
            expectedBytesActuallyWritten.removeLast()  // Remove the byte that cannot fit
            let frameBytes: [UInt8] = frame.allBytesCopy!
            XCTAssertEqual(expectedBytesActuallyWritten, frameBytes)
        }
    }

    func testStreamLengthLargeData() throws {
        try self.connection.context.onQueue {
            // A very large stream data, yielding a large VLE encoded Length field
            let streamData: [UInt8] = [0xaa] + Array(repeating: 0xbb, count: 65_536) + [0x44]
            let expectedBytes: [UInt8] =
                [
                    0x0e,
                    0x06,
                    0x0a,
                    0x80, 0x01, 0x00, 0x02,  // 65538 in VLE!
                ] + streamData
            // Data fits exactly with Length field
            var frame = Frame(count: expectedBytes.count)
            defer {
                frame.finalize(success: true)
            }

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(6), logPrefixer: .init("Test"))
            let sendData = Frame(copyBuffer: streamData)
            let sendDataBeforeOffset10 = Frame(
                copyBuffer: Array(repeating: UInt8(0), count: 10)
            )
            defer {
                stream.send.buffer.empty()
            }
            let lengthToWrite = UInt64(sendData.unclaimedLength)
            stream.send.buffer.addSendData(sendDataBeforeOffset10, isLast: false)
            stream.send.buffer.addSendData(sendData, isLast: false)
            let length = try FrameStreamSendMetadata.write(
                into: &frame,
                stats: &stats,
                stream: &stream,
                offset: 10,
                length: lengthToWrite,
                isFinal: false
            )
            XCTAssertEqual(length, Int(lengthToWrite))
            let frameBytes: [UInt8] = frame.allBytesCopy!
            XCTAssertEqual(expectedBytes, frameBytes)
        }
    }

    func testStreamLengthLargeDataExtraSpace() throws {
        try self.connection.context.onQueue {
            // A very large stream data, yielding a large VLE encoded Length field
            let streamData: [UInt8] = [0xaa] + Array(repeating: 0xbb, count: 65_536) + [0x44]
            let expectedBytes: [UInt8] =
                [
                    0x0e,
                    0x06,
                    0x0a,
                    0x80, 0x01, 0x00, 0x02,  // 65538 in VLE!
                ] + streamData
            // Bit of extra space, but not so much that Length field isn't necessary
            var frame = Frame(count: expectedBytes.count + 1)
            defer {
                frame.finalize(success: true)
            }

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(6), logPrefixer: .init("Test"))
            let sendData = Frame(copyBuffer: streamData)
            let sendDataBeforeOffset10 = Frame(
                copyBuffer: Array(repeating: UInt8(0), count: 10)
            )
            defer {
                stream.send.buffer.empty()
            }
            let lengthToWrite = UInt64(sendData.unclaimedLength)
            stream.send.buffer.addSendData(sendDataBeforeOffset10, isLast: false)
            stream.send.buffer.addSendData(sendData, isLast: false)
            let length = try FrameStreamSendMetadata.write(
                into: &frame,
                stats: &stats,
                stream: &stream,
                offset: 10,
                length: lengthToWrite,
                isFinal: false
            )
            XCTAssertEqual(length, Int(lengthToWrite))
            var frameBytes: [UInt8] = frame.allBytesCopy!
            frameBytes.removeLast(1)  // Remove the extra space
            XCTAssertEqual(expectedBytes, frameBytes)
        }
    }

    func testStreamLengthVLEBreakingPoint() throws {
        try self.connection.context.onQueue {
            // Case of 1 byte VLE vs 2 byte VLE requested
            // 64 byte stream data, but only 63 will fit!
            let streamData: [UInt8] = [0xaa] + Array(repeating: 0xbb, count: 62) + [0x44]
            var expectedBytes: [UInt8] =
                [
                    0x0e,
                    0x06,
                    0x0a,
                    0x3f,  // 63 in VLE encoding (1 byte)
                ] + streamData
            var frame = Frame(count: expectedBytes.count)
            defer {
                frame.finalize(success: true)
            }

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(6), logPrefixer: .init("Test"))
            let sendData = Frame(copyBuffer: streamData)
            let sendDataBeforeOffset10 = Frame(
                copyBuffer: Array(repeating: UInt8(0), count: 10)
            )
            defer {
                stream.send.buffer.empty()
            }
            let requestedLengthToWrite = UInt64(sendData.unclaimedLength)
            stream.send.buffer.addSendData(sendDataBeforeOffset10, isLast: false)
            stream.send.buffer.addSendData(sendData, isLast: false)
            let length = try FrameStreamSendMetadata.write(
                into: &frame,
                stats: &stats,
                stream: &stream,
                offset: 10,
                length: requestedLengthToWrite,
                isFinal: false
            )
            XCTAssertEqual(length, Int(requestedLengthToWrite) - 1)  // Subtract byte that won't fit
            var frameBytes: [UInt8] = frame.allBytesCopy!
            frameBytes.removeLast(1)  // Remove the extra unused byte
            expectedBytes.removeLast(1)  // Remove the byte that won't fit
            XCTAssertEqual(expectedBytes, frameBytes)
        }
    }

    // MARK: Stream, Offset+Length+Final (0x0f)

    func testStreamOffsetLengthFinalInit() throws {
        let bytes: [UInt8] = [
            0x0f,
            0x06,
            0x0a,
            0x04,
            0xaa, 0xbb, 0xcc, 0x44,
        ]
        var frame = Frame(copyBuffer: bytes)
        var quicFrame = try FrameStreamReceived(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.id, QUICStreamID(6))
        XCTAssertEqual(quicFrame.offset, 10)
        XCTAssertEqual(quicFrame.length, 4)
        XCTAssertEqual(quicFrame.data, [0xaa, 0xbb, 0xcc, 0x44])
        quicFrame.frame.finalize(success: true)
        frame.finalize(success: true)
    }

    func testStreamOffsetLengthFinalEmptyInit() throws {
        let bytes: [UInt8] = [
            0x0f,
            0x04,
            0x01,
            0x00,
        ]
        var frame = Frame(copyBuffer: bytes)
        var quicFrame = try FrameStreamReceived(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.id, QUICStreamID(4))
        XCTAssertEqual(quicFrame.offset, 1)
        XCTAssertEqual(quicFrame.length, 0)
        quicFrame.frame.finalize(success: true)
        frame.finalize(success: true)
    }

    func testStreamOffsetLengthFinalTruncated() throws {
        let bytes: [UInt8] = [
            0x0f,
            0x06,
            0x0a,
            0x04,
            0xaa, 0xbb,
        ]
        var frame = Frame(copyBuffer: bytes)
        do {
            _ = try FrameStreamReceived(frame: &frame, stats: &stats)
            XCTFail("Should have thrown error for frame creation")
        } catch {
            // Expect error
        }
        frame.finalize(success: true)
    }

    func testStreamOffsetLengthFinalWriting() throws {
        try self.connection.context.onQueue {
            let expectedBytes: [UInt8] = [
                0x0f,
                0x06,
                0x0a,
                0x04,
                0xaa, 0xbb, 0xcc, 0x44,
            ]
            var frame = Frame(count: expectedBytes.count)
            defer {
                frame.finalize(success: true)
            }

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(6), logPrefixer: .init("Test"))
            let sendData = Frame(copyBuffer: [0xaa, 0xbb, 0xcc, 0x44])
            let sendDataBeforeOffset10 = Frame(copyBuffer: Array(repeating: UInt8(0), count: 10))
            defer {
                stream.send.buffer.empty()
            }
            let lengthToWrite = UInt64(sendData.unclaimedLength)
            stream.send.buffer.addSendData(sendDataBeforeOffset10, isLast: false)
            stream.send.buffer.addSendData(sendData, isLast: true)
            _ = try FrameStreamSendMetadata.write(
                into: &frame,
                stats: &stats,
                stream: &stream,
                offset: 10,
                length: lengthToWrite,
                isFinal: true
            )
            XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        }
    }

    func testStreamOffsetLengthFinalEmptyWriting() throws {
        try self.connection.context.onQueue {
            let expectedBytes: [UInt8] = [
                0x0f,
                0x04,
                0x01,
                0x00,
            ]
            var frame = Frame(count: expectedBytes.count)
            defer {
                frame.finalize(success: true)
            }

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(4), logPrefixer: .init("Test"))
            _ = try FrameStreamSendMetadata.write(
                into: &frame,
                stats: &stats,
                stream: &stream,
                offset: 1,
                length: 0,
                isFinal: true
            )
            XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        }
    }

    func testStreamOffsetFinalWriting() throws {
        try self.connection.context.onQueue {
            let expectedBytes: [UInt8] = [
                0x0d,
                0x06,
                0x0a,
                0xaa, 0xbb, 0xcc, 0x44,
            ]
            var frame = Frame(count: expectedBytes.count)
            defer {
                frame.finalize(success: true)
            }

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(6), logPrefixer: .init("Test"))
            let sendData = Frame(copyBuffer: [0xaa, 0xbb, 0xcc, 0x44])
            let sendDataBeforeOffset10 = Frame(copyBuffer: Array(repeating: UInt8(0), count: 10))
            defer {
                stream.send.buffer.empty()
            }
            let lengthToWrite = UInt64(sendData.unclaimedLength)
            stream.send.buffer.addSendData(sendDataBeforeOffset10, isLast: false)
            stream.send.buffer.addSendData(sendData, isLast: true)
            let length = try FrameStreamSendMetadata.write(
                into: &frame,
                stats: &stats,
                stream: &stream,
                offset: 10,
                length: lengthToWrite,
                isFinal: true
            )
            XCTAssertEqual(length, Int(lengthToWrite))
            let frameBytes: [UInt8] = frame.allBytesCopy!
            XCTAssertEqual(expectedBytes, frameBytes)
        }
    }

    func testStreamOffsetFinalWriteShort() throws {
        try self.connection.context.onQueue {
            let expectedBytes: [UInt8] = [
                0x0c,
                0x06,
                0x0a,
                0xaa,
            ]
            var frame = Frame(count: expectedBytes.count)
            defer {
                frame.finalize(success: true)
            }

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(6), logPrefixer: .init("Test"))
            let sendData = Frame(copyBuffer: [0xaa, 0xbb, 0xcc, 0x44])
            let sendDataBeforeOffset10 = Frame(copyBuffer: Array(repeating: UInt8(0), count: 10))
            defer {
                stream.send.buffer.empty()
            }
            let lengthToWrite = UInt64(sendData.unclaimedLength)
            stream.send.buffer.addSendData(sendDataBeforeOffset10, isLast: false)
            stream.send.buffer.addSendData(sendData, isLast: true)
            let length = try FrameStreamSendMetadata.write(
                into: &frame,
                stats: &stats,
                stream: &stream,
                offset: 10,
                length: lengthToWrite,
                isFinal: true
            )
            XCTAssertEqual(length, 1)
            let frameBytes: [UInt8] = frame.allBytesCopy!
            XCTAssertEqual(expectedBytes, frameBytes)
        }
    }

    func testStreamOffsetFinalEmptyWriting() throws {
        try self.connection.context.onQueue {
            let expectedBytes: [UInt8] = [
                0x0d,
                0x06,
                0x0a,
            ]
            var frame = Frame(count: expectedBytes.count)
            defer {
                frame.finalize(success: true)
            }

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(6), logPrefixer: .init("Test"))
            // Putting data in stream's send buffer, even though it should not be used,
            // just to check if that affects the test outcome
            let sendData = Frame(copyBuffer: [0xaa, 0xbb, 0xcc, 0x44])
            let sendDataBeforeOffset10 = Frame(copyBuffer: Array(repeating: UInt8(0), count: 10))
            defer {
                stream.send.buffer.empty()
            }
            stream.send.buffer.addSendData(sendDataBeforeOffset10, isLast: false)
            stream.send.buffer.addSendData(sendData, isLast: true)
            let length = try FrameStreamSendMetadata.write(
                into: &frame,
                stats: &stats,
                stream: &stream,
                offset: 10,
                length: 0,
                isFinal: true
            )
            XCTAssertEqual(length, 0)
            let frameBytes: [UInt8] = frame.allBytesCopy!
            XCTAssertEqual(expectedBytes, frameBytes)
        }
    }

    func testStreamOffsetFinalShortBuffer() throws {
        try self.connection.context.onQueue {
            var frame = Frame(count: 3)
            defer {
                frame.finalize(success: true)
            }

            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(6), logPrefixer: .init("Test"))
            let sendData = Frame(copyBuffer: [0xaa, 0xbb, 0xcc, 0x44])
            let sendDataBeforeOffset10 = Frame(copyBuffer: Array(repeating: UInt8(0), count: 10))
            defer {
                stream.send.buffer.empty()
            }
            let lengthToWrite = UInt64(sendData.unclaimedLength)
            stream.send.buffer.addSendData(sendDataBeforeOffset10, isLast: false)
            stream.send.buffer.addSendData(sendData, isLast: true)
            XCTAssertThrowsError(
                try FrameStreamSendMetadata.write(
                    into: &frame,
                    stats: &stats,
                    stream: &stream,
                    offset: 10,
                    length: lengthToWrite,
                    isFinal: true
                )
            )
        }
    }

    #if NETWORK_PERF_TESTS
    func testStreamHeaderSizePerformance() {
        try self.connection.context.onQueue {
            var stream = QUICStreamInstance(parent: connection, inbound: false)
            defer { stream.destroyFromExternalTest() }
            stream.setup(streamID: QUICStreamID(1), logPrefixer: .init("Test"))
            let sendData = Frame(copyBuffer: [UInt8](repeating: 0xab, count: 1400))
            stream.send.buffer.addSendData(sendData, isLast: false)

            measure {
                for _ in 0..<100_000_000 {
                    _ = FrameStreamSendMetadata.headerSizeForAvailableSize(
                        streamID: QUICStreamID(1),
                        offset: 10,
                        availableSize: 1200
                    )
                }
            }
            let headerSize = FrameStreamSendMetadata.headerSizeForAvailableSize(
                streamID: QUICStreamID(1),
                offset: 10,
                availableSize: 1200
            )
            XCTAssertEqual(headerSize, 5)
        }
    }

    func testStreamHeaderWritePerformance() {
        try self.connection.context.onQueue {
            var frame = Frame(count: 1400)
            defer {
                frame.finalize(success: false)
            }
            var streams: [QUICStreamInstance] = []
            for idx in 0..<1_000 {
                var stream = QUICStreamInstance(parent: connection, inbound: false)
                defer { stream.destroyFromExternalTest() }
                stream.setup(
                    streamID: QUICStreamID(UInt64(idx))!,
                    logPrefixer: .init("Test")
                )
                streams.append(stream)
            }

            measure {
                for idx in 0..<10_000 {
                    for stream in streams {
                        _ = try! FrameStreamSendMetadata.write(
                            into: &frame,
                            stats: &stats,
                            stream: &stream,
                            offset: UInt64(idx),
                            length: 0,
                            isFinal: false
                        )
                        frame.startOffset = 0
                    }
                }
            }
        }
    }
    #endif

    // MARK: Max Data (0x10)

    func testMaxDataInit() throws {
        let bytes: [UInt8] = [0x10, 0x80, 0x45, 0xb2, 0x66]
        var frame = Frame(copyBuffer: bytes)
        let quicFrame = try FrameMaxData(frame: &frame)
        XCTAssertEqual(quicFrame.max, 4_567_654)
        frame.finalize(success: true)
    }

    func testMaxDataTruncated() throws {
        let bytes: [UInt8] = [0x10, 0x80, 0x45, 0xb2]
        var frame = Frame(copyBuffer: bytes)
        do {
            _ = try FrameMaxData(frame: &frame)
            XCTFail("Should have thrown error for frame creation")
        } catch {
            // Expect error
        }
        frame.finalize(success: true)
    }

    func testMaxDataWriting() throws {
        let expectedBytes: [UInt8] = [0x10, 0x80, 0x45, 0xb2, 0x66]
        var frame = Frame(count: expectedBytes.count)
        try FrameMaxData.write(frame: &frame, max: 4_567_654)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testMaxDataShortBuffer() throws {
        var frame = Frame(count: 4)
        XCTAssertThrowsError(try FrameMaxData.write(frame: &frame, max: 4_567_654))
        frame.finalize(success: true)
    }

    // MARK: Max Stream Data (0x11)

    func testMaxStreamDataInit() throws {
        let bytes: [UInt8] = [
            0x11,
            0x41, 0x4d,
            0x80, 0x1e, 0x53, 0xf5,
        ]
        var frame = Frame(copyBuffer: bytes)
        let quicFrame = try FrameMaxStreamData(frame: &frame)
        XCTAssertEqual(quicFrame.id, QUICStreamID(333))
        XCTAssertEqual(quicFrame.max, 1_987_573)
        frame.finalize(success: true)
    }

    func testMaxStreamDataTruncated() throws {
        let bytes: [UInt8] = [
            0x11,
            0x41, 0x4d,
            0x80, 0x1e,
        ]
        var frame = Frame(copyBuffer: bytes)
        do {
            _ = try FrameMaxStreamData(frame: &frame)
            XCTFail("Should have thrown error for frame creation")
        } catch {
            // Expect error
        }
        frame.finalize(success: true)
    }

    func testMaxStreamDataWriting() throws {
        let expectedBytes: [UInt8] = [
            0x11,
            0x41, 0x4d,
            0x80, 0x1e, 0x53, 0xf5,
        ]
        var frame = Frame(count: expectedBytes.count)
        try FrameMaxStreamData.write(frame: &frame, id: QUICStreamID(333), max: 1_987_573)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testMaxStreamDataShortBuffer() throws {
        var frame = Frame(count: 6)
        XCTAssertThrowsError(try FrameMaxStreamData.write(frame: &frame, id: QUICStreamID(333), max: 1_987_573))
        frame.finalize(success: true)
    }

    // MARK: Max Stream Bidirectional (0x12)

    func testMaxStreamBidirectionalInit() throws {
        let bytes: [UInt8] = [0x12, 0x67, 0x0f]
        var frame = Frame(copyBuffer: bytes)
        let quicFrame = try FrameMaxStreamsBidirectional(frame: &frame)
        XCTAssertEqual(quicFrame.max, 9999)
        frame.finalize(success: true)
    }

    func testMaxStreamBidirectionalTruncated() throws {
        let bytes: [UInt8] = [0x12, 0x67]
        var frame = Frame(copyBuffer: bytes)
        do {
            _ = try FrameMaxStreamsBidirectional(frame: &frame)
            XCTFail("Should have thrown error for frame creation")
        } catch {
            // Expect error
        }
        frame.finalize(success: true)
    }

    func testMaxStreamBidirectionalWriting() throws {
        let expectedBytes: [UInt8] = [0x12, 0x67, 0x0f]
        var frame = Frame(count: expectedBytes.count)
        try FrameMaxStreamsBidirectional.write(frame: &frame, max: 9999)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testMaxStreamBidirectionalShortBuffer() throws {
        var frame = Frame(count: 2)
        XCTAssertThrowsError(try FrameMaxStreamsBidirectional.write(frame: &frame, max: 9999))
        frame.finalize(success: true)
    }

    // MARK: Max Stream Unidirectional (0x13)

    func testMaxStreamUnidirectionalInit() throws {
        let bytes: [UInt8] = [0x13, 0x40, 0xe8]
        var frame = Frame(copyBuffer: bytes)
        let quicFrame = try FrameMaxStreamsUnidirectional(frame: &frame)
        XCTAssertEqual(quicFrame.max, 232)
        frame.finalize(success: true)
    }

    func testMaxStreamUnidirectionalTruncated() throws {
        let bytes: [UInt8] = [0x13, 0x40]
        var frame = Frame(copyBuffer: bytes)
        do {
            _ = try FrameMaxStreamsUnidirectional(frame: &frame)
            XCTFail("Should have thrown error for frame creation")
        } catch {
            // Expect error
        }
        frame.finalize(success: true)
    }

    func testMaxStreamUnidirectionalWriting() throws {
        let expectedBytes: [UInt8] = [0x13, 0x40, 0xe8]
        var frame = Frame(count: expectedBytes.count)
        try FrameMaxStreamsUnidirectional.write(frame: &frame, max: 232)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testMaxStreamUnidirectionalShortBuffer() throws {
        var frame = Frame(count: 2)
        XCTAssertThrowsError(try FrameMaxStreamsUnidirectional.write(frame: &frame, max: 232))
        frame.finalize(success: true)
    }

    // MARK: Data Blocked (0x14)

    func testDataBlockedInit() throws {
        let bytes: [UInt8] = [0x14, 0x89, 0xd0, 0xb9, 0x60]
        var frame = Frame(copyBuffer: bytes)
        let quicFrame = try FrameDataBlocked(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.limit, 164_673_888)
        frame.finalize(success: true)
    }

    func testDataBlockedTruncated() throws {
        let bytes: [UInt8] = [0x14, 0x89, 0xd0]
        var frame = Frame(copyBuffer: bytes)
        do {
            _ = try FrameDataBlocked(frame: &frame, stats: &stats)
            XCTFail("Should have thrown error for frame creation")
        } catch {
            // Expect error
        }
        frame.finalize(success: true)
    }

    func testDataBlockedWriting() throws {
        let expectedBytes: [UInt8] = [0x14, 0x89, 0xd0, 0xb9, 0x60]
        var frame = Frame(count: expectedBytes.count)
        try FrameDataBlocked.write(frame: &frame, limit: 164_673_888, stats: &stats)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testDataBlockedShortBuffer() throws {
        var frame = Frame(count: 4)
        XCTAssertThrowsError(
            try FrameDataBlocked.write(frame: &frame, limit: 164_673_888, stats: &stats)
        )
        frame.finalize(success: true)
    }

    // MARK: Stream Data Blocked (0x15)

    func testStreamDataBlockedInit() throws {
        let bytes: [UInt8] = [
            0x15,
            0x40, 0x5c,
            0x80, 0x87, 0x8e, 0xab,
        ]
        var frame = Frame(copyBuffer: bytes)
        let quicFrame = try FrameStreamDataBlocked(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.id, QUICStreamID(92))
        XCTAssertEqual(quicFrame.limit, 8_883_883)
        frame.finalize(success: true)
    }

    func testStreamDataBlockedTruncated() throws {
        let bytes: [UInt8] = [
            0x15,
            0x40, 0x5c,
            0x80, 0x87,
        ]
        var frame = Frame(copyBuffer: bytes)
        do {
            _ = try FrameStreamDataBlocked(frame: &frame, stats: &stats)
            XCTFail("Should have thrown error for frame creation")
        } catch {
            // Expect error
        }
        frame.finalize(success: true)
    }

    func testStreamDataBlockedWriting() throws {
        let expectedBytes: [UInt8] = [
            0x15,
            0x40, 0x5c,
            0x80, 0x87, 0x8e, 0xab,
        ]
        var frame = Frame(count: expectedBytes.count)
        try FrameStreamDataBlocked.write(frame: &frame, id: QUICStreamID(92), limit: 8_883_883, stats: &stats)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testStreamDataBlockedShortBuffer() throws {
        var frame = Frame(count: 6)
        XCTAssertThrowsError(
            try FrameStreamDataBlocked.write(frame: &frame, id: QUICStreamID(92), limit: 8_883_883, stats: &stats)
        )
        frame.finalize(success: true)
    }

    // MARK: Streams Blocked Bidirectional (0x16)

    func testStreamsBlockedBidirectionalInit() throws {
        let bytes: [UInt8] = [0x16, 0x43, 0xa5]
        var frame = Frame(copyBuffer: bytes)
        let quicFrame = try FrameStreamsBlockedBidirectional(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.limit, 933)
        frame.finalize(success: true)
    }

    func testStreamsBlockedBidirectionalTruncated() throws {
        let bytes: [UInt8] = [0x16, 0x43]
        var frame = Frame(copyBuffer: bytes)
        do {
            _ = try FrameStreamsBlockedBidirectional(frame: &frame, stats: &stats)
            XCTFail("Should have thrown error for frame creation")
        } catch {
            // Expect error
        }
        frame.finalize(success: true)
    }

    func testStreamsBlockedBidirectionalWriting() throws {
        let expectedBytes: [UInt8] = [0x16, 0x43, 0xa5]
        var frame = Frame(count: expectedBytes.count)
        try FrameStreamsBlockedBidirectional.write(frame: &frame, limit: 933, stats: &stats)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testStreamsBlockedBidirectionalShortBuffer() throws {
        var frame = Frame(count: 2)
        XCTAssertThrowsError(
            try FrameStreamsBlockedUnidirectional.write(frame: &frame, limit: 933, stats: &stats)
        )
        frame.finalize(success: true)
    }

    // MARK: Streams Blocked Unidirectional (0x17)

    func testStreamsBlockedUnidirectionalInit() throws {
        let bytes: [UInt8] = [0x17, 0x09]
        var frame = Frame(copyBuffer: bytes)
        let quicFrame = try FrameStreamsBlockedUnidirectional(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.limit, 9)
        frame.finalize(success: true)
    }

    func testStreamsBlockedUnidirectionalTruncated() throws {
        let bytes: [UInt8] = [0x17]
        var frame = Frame(copyBuffer: bytes)
        do {
            _ = try FrameStreamsBlockedUnidirectional(frame: &frame, stats: &stats)
            XCTFail("Should have thrown error for frame creation")
        } catch {
            // Expect error
        }
        frame.finalize(success: true)
    }

    func testStreamsBlockedUnidirectionalWriting() throws {
        let expectedBytes: [UInt8] = [0x17, 0x09]
        var frame = Frame(count: expectedBytes.count)
        try FrameStreamsBlockedUnidirectional.write(frame: &frame, limit: 9, stats: &stats)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testStreamsBlockedUnidirectionalShortBuffer() throws {
        var frame = Frame(count: 1)
        XCTAssertThrowsError(
            try FrameStreamsBlockedBidirectional.write(frame: &frame, limit: 9, stats: &stats)
        )
        frame.finalize(success: true)
    }

    // STREAMS_BLOCKED frames of both directions are counted in the stream-blocked statistics,
    // and STREAM_DATA_BLOCKED frames in the stream-data-blocked statistics. Each STREAMS_BLOCKED
    // type is written once and parsed once, so the stream-blocked counters must be 2 and the
    // stream-data-blocked counters 1.
    func testStreamsBlockedFramesAreCountedSeparatelyFromStreamDataBlocked() throws {
        var outbound = Frame(count: 3)
        try FrameStreamsBlockedBidirectional.write(frame: &outbound, limit: 933, stats: &stats)
        outbound.finalize(success: true)
        outbound = Frame(count: 2)
        try FrameStreamsBlockedUnidirectional.write(frame: &outbound, limit: 9, stats: &stats)
        outbound.finalize(success: true)
        outbound = Frame(count: 7)
        try FrameStreamDataBlocked.write(frame: &outbound, id: QUICStreamID(92), limit: 8_883_883, stats: &stats)
        outbound.finalize(success: true)

        var inbound = Frame(copyBuffer: [0x16, 0x43, 0xa5])
        _ = try FrameStreamsBlockedBidirectional(frame: &inbound, stats: &stats)
        inbound.finalize(success: true)
        inbound = Frame(copyBuffer: [0x17, 0x09])
        _ = try FrameStreamsBlockedUnidirectional(frame: &inbound, stats: &stats)
        inbound.finalize(success: true)
        inbound = Frame(copyBuffer: [0x15, 0x40, 0x5c, 0x80, 0x87, 0x8e, 0xab])
        _ = try FrameStreamDataBlocked(frame: &inbound, stats: &stats)
        inbound.finalize(success: true)

        XCTAssertEqual(stats[.txStreamBlockedFrames], 2)
        XCTAssertEqual(stats[.rxStreamBlockedFrames], 2)
        XCTAssertEqual(stats[.txStreamDataBlockedFrames], 1)
        XCTAssertEqual(stats[.rxStreamDataBlockedFrames], 1)
    }

    // MARK: New Connection ID (0x18)

    func testNewConnectionIDParsing() throws {
        let bytes: [UInt8] = [
            0x18,
            0x0a,
            0x07,
            0x08, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06,
            0x07, 0x08, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x10, 0x20, 0xaa, 0xbb,
            0xcc, 0xdd, 0xee, 0xff, 0x10, 0x20,
        ]
        var frame = Frame(copyBuffer: bytes)
        let quicFrame = try FrameNewConnectionID(frame: &frame)
        XCTAssertEqual(quicFrame.sequence, 10)
        XCTAssertEqual(quicFrame.retirePriorToSequence, 7)
        XCTAssertEqual(
            quicFrame.connectionID,
            QUICConnectionID([1, 2, 3, 4, 5, 6, 7, 8])
        )
        XCTAssertEqual(
            quicFrame.statelessResetToken,
            QUICStatelessResetToken([
                0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x10, 0x20, 0xaa, 0xbb,
                0xcc, 0xdd, 0xee, 0xff, 0x10, 0x20,
            ])
        )
        frame.finalize(success: true)
    }

    func testNewConnectionIDTruncated() {
        let bytes: [UInt8] = [
            0x18,
            0x07,
            0x0a,
            0x08, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06,
            0x07, 0x08, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x10, 0x20, 0xaa, 0xbb,
        ]
        var frame = Frame(copyBuffer: bytes)
        XCTAssertThrowsError(try FrameNewConnectionID(frame: &frame))
        frame.finalize(success: true)
    }

    // RFC 9000, Section 19.15: Retire Prior To may equal the Sequence Number, but not exceed it.
    func testNewConnectionIDRetirePriorToAboveSequenceIsRejected() throws {
        func bytes(sequence: UInt8, retirePriorTo: UInt8) -> [UInt8] {
            [0x18, sequence, retirePriorTo, 0x04, 0xfa, 0x16, 0x33, 0x31]
                + [UInt8](repeating: 0xBB, count: QUICStatelessResetToken.size)
        }
        var equal = Frame(copyBuffer: bytes(sequence: 7, retirePriorTo: 7))
        XCTAssertEqual(try FrameNewConnectionID(frame: &equal).retirePriorToSequence, 7)
        equal.finalize(success: true)

        var above = Frame(copyBuffer: bytes(sequence: 7, retirePriorTo: 8))
        XCTAssertThrowsError(try FrameNewConnectionID(frame: &above))
        above.finalize(success: true)
    }

    func testNewConnectionIDWriting() throws {
        let expectedBytes: [UInt8] = [
            0x18,
            0x03,
            0x0b,
            0x04,
            0xfa, 0x16, 0x33, 0x31,
            1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
        ]
        let quicFrame = FrameNewConnectionID(
            sequence: 3,
            retirePriorToSequence: 11,
            connectionID: QUICConnectionID([0xfa, 0x16, 0x33, 0x31])!,
            statelessResetToken: QUICStatelessResetToken([
                1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
            ])!
        )
        var frame = Frame(count: expectedBytes.count)
        try quicFrame.write(frame: &frame)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testNewConnectionIDShortBuffer() throws {
        let quicFrame = FrameNewConnectionID(
            sequence: 3,
            retirePriorToSequence: 11,
            connectionID: QUICConnectionID([0xfa, 0x16, 0x33, 0x31])!,
            statelessResetToken: QUICStatelessResetToken([
                1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
            ])!
        )
        var frame = Frame(count: 23)
        XCTAssertThrowsError(try quicFrame.write(frame: &frame))
        frame.finalize(success: true)
    }

    // MARK: Retire Connection ID (0x19)

    func testRetireIDInit() throws {
        let bytes: [UInt8] = [0x19, 0x21]
        var frame = Frame(copyBuffer: bytes)
        let quicFrame = try FrameRetireConnectionID(frame: &frame)
        XCTAssertEqual(quicFrame.sequence, 33)
        frame.finalize(success: true)
    }

    func testRetireConnectionIDTruncated() {
        let bytes: [UInt8] = [0x19]
        var frame = Frame(copyBuffer: bytes)
        XCTAssertThrowsError(try FrameRetireConnectionID(frame: &frame))
        frame.finalize(success: true)
    }

    func testRetireConnectionIDWriting() throws {
        let expectedBytes: [UInt8] = [0x19, 0x21]
        let quicFrame = FrameRetireConnectionID(sequence: 33)
        var frame = Frame(count: expectedBytes.count)
        try quicFrame.write(frame: &frame)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testRetireConnectionIDShortBuffer() throws {
        let quicFrame = FrameRetireConnectionID(sequence: 33)
        var frame = Frame(count: 1)
        XCTAssertThrowsError(try quicFrame.write(frame: &frame))
        frame.finalize(success: true)
    }

    // MARK: Path Challenge (0x1a)

    func testPathChallengeInit() throws {
        let bytes: [UInt8] = [
            0x1a,
            0x93, 0x4a, 0x11, 0xff, 0xfa, 0x37, 0xa9, 0xf6,
        ]
        var frame = Frame(copyBuffer: bytes)
        let quicFrame = try FramePathChallenge(
            frame: &frame,
            destinationConnectionID: QUICConnectionID(0)
        )
        XCTAssertEqual(quicFrame.data, 0xf6a9_37fa_ff11_4a93)
        frame.finalize(success: true)
    }

    func testPathChallengeTruncated() {
        let bytes: [UInt8] = [
            0x1a,
            0x93, 0x4a, 0x11, 0xff, 0xfa, 0x37, 0xa9,
        ]
        var frame = Frame(copyBuffer: bytes)
        XCTAssertThrowsError(
            try FramePathChallenge(frame: &frame, destinationConnectionID: QUICConnectionID(0))
        )
        frame.finalize(success: true)
    }

    func testPathChallengeWriting() throws {
        let expectedBytes: [UInt8] = [
            0x1a,
            0x93, 0x4a, 0x11, 0xff, 0xfa, 0x37, 0xa9, 0xf6,
        ]
        let challenge: UInt64 = 0xf6a9_37fa_ff11_4a93
        let quicFrame = FramePathChallenge(data: challenge)
        var frame = Frame(count: expectedBytes.count)
        try quicFrame.write(frame: &frame)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testPathChallengeShortBuffer() throws {
        let challenge: UInt64 = 0xf6a9_37fa_ff11_4a93
        let quicFrame = FramePathChallenge(data: challenge)
        var frame = Frame(count: 8)
        XCTAssertThrowsError(try quicFrame.write(frame: &frame))
        frame.finalize(success: true)
    }

    // MARK: Path Response (0x1b)

    func testPathResponseInit() throws {
        let bytes: [UInt8] = [
            0x1b,
            0x93, 0x4a, 0x11, 0xff, 0xfa, 0x37, 0xa9, 0xf6,
        ]
        var frame = Frame(copyBuffer: bytes)
        let quicFrame = try FramePathResponse(
            frame: &frame,
            destinationConnectionID: QUICConnectionID(0)
        )
        XCTAssertEqual(quicFrame.data, 0xf6a9_37fa_ff11_4a93)
        frame.finalize(success: true)
    }

    func testPathResponseTruncated() {
        let bytes: [UInt8] = [
            0x1b,
            0x93, 0x4a, 0x11, 0xff, 0xfa, 0x37, 0xa9,
        ]
        var frame = Frame(copyBuffer: bytes)
        XCTAssertThrowsError(
            try FramePathResponse(frame: &frame, destinationConnectionID: QUICConnectionID(0))
        )
        frame.finalize(success: true)
    }

    func testPathResponseWriting() throws {
        let expectedBytes: [UInt8] = [
            0x1b,
            0x93, 0x4a, 0x11, 0xff, 0xfa, 0x37, 0xa9, 0xf6,
        ]
        let challenge: UInt64 = 0xf6a9_37fa_ff11_4a93
        let quicFrame = FramePathResponse(data: challenge)
        var frame = Frame(count: expectedBytes.count)
        try quicFrame.write(frame: &frame)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testPathResponseShortBuffer() throws {
        let challenge: UInt64 = 0xf6a9_37fa_ff11_4a93
        let quicFrame = FramePathResponse(data: challenge)
        var frame = Frame(count: 8)
        XCTAssertThrowsError(try quicFrame.write(frame: &frame))
        frame.finalize(success: true)
    }

    // MARK: Connection Close (0x1c)

    func testConnectionCloseInit() throws {
        let bytes: [UInt8] = [
            0x1c,
            0x01,
            0x04,
            0x07,
            0x72, 0x65, 0x61, 0x73, 0x6f, 0x6e, 0x73,
        ]
        var frame = Frame(copyBuffer: bytes)
        let quicFrame = try FrameConnectionClose(frame: &frame, stats: &stats)
        XCTAssertEqual(
            quicFrame.errorCode,
            UInt64(QUICTransportError.QUICTransportErrorCode.internalError.rawValue)
        )
        XCTAssertEqual(quicFrame.frameType, .resetStream)
        XCTAssertEqual(quicFrame.reason.count, 7)
        XCTAssertEqual(quicFrame.reason, "reasons")
        frame.finalize(success: true)
    }

    func testConnectionCloseNoReasonInit() throws {
        let bytes: [UInt8] = [
            0x1c,
            0x01,
            0x04,
            0x00,
        ]
        var frame = Frame(copyBuffer: bytes)
        let quicFrame = try FrameConnectionClose(frame: &frame, stats: &stats)
        XCTAssertEqual(
            quicFrame.errorCode,
            UInt64(QUICTransportError.QUICTransportErrorCode.internalError.rawValue)
        )
        XCTAssertEqual(quicFrame.frameType, .resetStream)
        XCTAssertEqual(quicFrame.reason.count, 0)
        XCTAssertEqual(quicFrame.reason, "")
        frame.finalize(success: true)
    }

    func testConnectionCloseTruncated() {
        let bytes: [UInt8] = [
            0x1c,
            0x01,
            0x04,
            0x07,
            0x72, 0x65, 0x61, 0x73, 0x6f, 0x6e,
        ]
        var frame = Frame(copyBuffer: bytes)
        do {
            _ = try FrameConnectionClose(frame: &frame, stats: &stats)
            XCTFail("Should have thrown error for frame creation")
        } catch {
            // Expect error
        }
        frame.finalize(success: true)
    }

    func testConnectionCloseWriting() throws {
        let expectedBytes: [UInt8] = [
            0x1c,
            0x01,
            0x04,
            0x07,
            0x72, 0x65, 0x61, 0x73, 0x6f, 0x6e, 0x73,
        ]
        var frame = Frame(count: expectedBytes.count)
        try FrameConnectionClose.write(
            frame: &frame,
            stats: &stats,
            errorCode: UInt64(QUICTransportError.QUICTransportErrorCode.internalError.rawValue),
            frameType: .resetStream,
            reason: "reasons"
        )
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testConnectionCloseNoReasonWriting() throws {
        let expectedBytes: [UInt8] = [
            0x1c,
            0x10,
            0x0b,
            0x00,
        ]
        var frame = Frame(count: expectedBytes.count)
        try FrameConnectionClose.write(
            frame: &frame,
            stats: &stats,
            errorCode: UInt64(QUICTransportError.QUICTransportErrorCode.noViablePath.rawValue),
            frameType: .stream(flag: 0x03),
            reason: ""
        )
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testConnectionCloseShortBuffer() throws {
        var frame = Frame(count: 10)
        XCTAssertThrowsError(
            try FrameConnectionClose.write(
                frame: &frame,
                stats: &stats,
                errorCode: UInt64(QUICTransportError.QUICTransportErrorCode.internalError.rawValue),
                frameType: .resetStream,
                reason: "reasons"
            )
        )
        frame.finalize(success: true)
    }

    // MARK: Application Close (0x1d)

    func testApplicationCloseInit() throws {
        let bytes: [UInt8] = [
            0x1d,
            0x40, 0x81,
            0x0c,
            0x6d, 0x6f, 0x72, 0x65, 0x20, 0x72, 0x65, 0x61, 0x73, 0x6f, 0x6e, 0x73,
        ]
        var frame = Frame(copyBuffer: bytes)
        let quicFrame = try FrameApplicationClose(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.errorCode, 129)
        XCTAssertEqual(quicFrame.reason.count, 12)
        XCTAssertEqual(quicFrame.reason, "more reasons")
        frame.finalize(success: true)
    }

    func testApplicationCloseNoReasonInit() throws {
        let bytes: [UInt8] = [
            0x1d,
            0x01,
            0x00,
        ]
        var frame = Frame(copyBuffer: bytes)
        let quicFrame = try FrameApplicationClose(frame: &frame, stats: &stats)
        XCTAssertEqual(quicFrame.errorCode, 1)
        XCTAssertEqual(quicFrame.reason.count, 0)
        XCTAssertEqual(quicFrame.reason, "")
        frame.finalize(success: true)
    }

    func testApplicationCloseTruncated() {
        let bytes: [UInt8] = [
            0x1d,
            0x41, 0xc6,
            0x0c,
            0x6d, 0x6f, 0x72, 0x65, 0x20, 0x72, 0x65, 0x61,
        ]
        var frame = Frame(copyBuffer: bytes)
        do {
            _ = try FrameApplicationClose(frame: &frame, stats: &stats)
            XCTFail("Should have thrown error for frame creation")
        } catch {
            // Expect error
        }
        frame.finalize(success: true)
    }

    func testApplicationCloseWriting() throws {
        let expectedBytes: [UInt8] = [
            0x1d,
            0x40, 0x68,
            0x0c,
            0x6d, 0x6f, 0x72, 0x65, 0x20, 0x72, 0x65, 0x61, 0x73, 0x6f, 0x6e, 0x73,
        ]
        let quicFrame = FrameApplicationClose(
            errorCode: 104,
            reason: "more reasons"
        )
        var frame = Frame(count: expectedBytes.count)
        try quicFrame.write(frame: &frame, stats: &stats)
        // write always claims!
        _ = frame.unclaim(fromStart: frame.bufferLength)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    func testApplicationCloseShortBuffer() throws {
        let quicFrame = FrameApplicationClose(
            errorCode: 454,
            reason: "more reasons"
        )
        var frame = Frame(count: 15)
        XCTAssertThrowsError(try quicFrame.write(frame: &frame, stats: &stats))
        frame.finalize(success: true)
    }

    // MARK: Handshake Done (0x1e)

    func testHandshakeDoneInit() throws {
        let bytes: [UInt8] = [0x1e]
        var frame = Frame(copyBuffer: bytes)
        _ = try FrameHandshakeDone(frame: &frame)
        frame.finalize(success: true)
    }

    func testHandshakeDoneWriting() throws {
        let expectedBytes: [UInt8] = [0x1e]
        var frame = Frame(count: expectedBytes.count)
        try FrameHandshakeDone.write(frame: &frame)
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
    }

    // MARK: Datagram (0x30)

    func testDatagramInit() throws {
        try connection.context.onQueue {
            let bytes: [UInt8] = [
                0x30,
                0xaa, 0xbb, 0xcc, 0x44,
            ]
            var frame = Frame(copyBuffer: bytes)
            var quicFrame = try FrameDatagram(
                frame: &frame,
                useQuarterStreamID: false,
                useContextID: false,
                connection: connection,
                stats: &connection.stats,
                in: &connection.context.eventContext
            )
            XCTAssertEqual(quicFrame.flowID, nil)
            XCTAssertEqual(quicFrame.contextID, nil)
            XCTAssertEqual(quicFrame.length, 4)
            XCTAssertEqual(quicFrame.data, [0xaa, 0xbb, 0xcc, 0x44])
            quicFrame.frame.finalize(success: true)
            frame.finalize(success: true)
        }
    }

    func testDatagramInitEmpty() throws {
        try connection.context.onQueue {
            let bytes: [UInt8] = [
                0x30
            ]
            var frame = Frame(copyBuffer: bytes)
            var quicFrame = try FrameDatagram(
                frame: &frame,
                useQuarterStreamID: false,
                useContextID: false,
                connection: connection,
                stats: &connection.stats,
                in: &connection.context.eventContext
            )
            XCTAssertEqual(quicFrame.flowID, nil)
            XCTAssertEqual(quicFrame.contextID, nil)
            XCTAssertEqual(quicFrame.length, 0)
            XCTAssertEqual(quicFrame.data, [])
            quicFrame.frame.finalize(success: true)
            frame.finalize(success: true)
        }
    }

    func testDatagramFlowIDInit() throws {
        try connection.context.onQueue {
            let bytes: [UInt8] = [
                0x30,
                0x40, 0x4d,
                0xaa, 0xbb, 0xcc, 0x44,
            ]
            var frame = Frame(copyBuffer: bytes)
            var quicFrame = try FrameDatagram(
                frame: &frame,
                useQuarterStreamID: true,
                useContextID: false,
                connection: connection,
                stats: &connection.stats,
                in: &connection.context.eventContext
            )
            XCTAssertEqual(quicFrame.contextID, nil)
            XCTAssertEqual(quicFrame.flowID?.value, 77)
            XCTAssertEqual(quicFrame.length, 4)
            XCTAssertEqual(quicFrame.data, [0xaa, 0xbb, 0xcc, 0x44])
            quicFrame.frame.finalize(success: true)
            frame.finalize(success: true)
        }
    }

    func testDatagramFlowIDInitEmpty() throws {
        try connection.context.onQueue {
            let bytes: [UInt8] = [
                0x30,
                0x40, 0x4d,
            ]
            var frame = Frame(copyBuffer: bytes)
            var quicFrame = try FrameDatagram(
                frame: &frame,
                useQuarterStreamID: true,
                useContextID: false,
                connection: connection,
                stats: &connection.stats,
                in: &connection.context.eventContext
            )
            XCTAssertEqual(quicFrame.contextID, nil)
            XCTAssertEqual(quicFrame.flowID?.value, 77)
            XCTAssertEqual(quicFrame.length, 0)
            XCTAssertEqual(quicFrame.data, [])
            quicFrame.frame.finalize(success: true)
            frame.finalize(success: true)
        }
    }

    func testDatagramContextIDInit() throws {
        try connection.context.onQueue {
            let bytes: [UInt8] = [
                0x30,
                0x0d,
                0xaa, 0xbb, 0xcc, 0x44,
            ]
            var frame = Frame(copyBuffer: bytes)
            var quicFrame = try FrameDatagram(
                frame: &frame,
                useQuarterStreamID: false,
                useContextID: true,
                connection: connection,
                stats: &connection.stats,
                in: &connection.context.eventContext
            )
            XCTAssertEqual(quicFrame.contextID, 13)
            XCTAssertEqual(quicFrame.flowID, nil)
            XCTAssertEqual(quicFrame.length, 4)
            XCTAssertEqual(quicFrame.data, [0xaa, 0xbb, 0xcc, 0x44])
            quicFrame.frame.finalize(success: true)
            frame.finalize(success: true)
        }
    }

    func testDatagramContextIDInitEmpty() throws {
        try connection.context.onQueue {
            let bytes: [UInt8] = [
                0x30,
                0x0d,
            ]
            var frame = Frame(copyBuffer: bytes)
            var quicFrame = try FrameDatagram(
                frame: &frame,
                useQuarterStreamID: false,
                useContextID: true,
                connection: connection,
                stats: &connection.stats,
                in: &connection.context.eventContext
            )
            XCTAssertEqual(quicFrame.contextID, 13)
            XCTAssertEqual(quicFrame.flowID, nil)
            XCTAssertEqual(quicFrame.length, 0)
            XCTAssertEqual(quicFrame.data, [])
            quicFrame.frame.finalize(success: true)
            frame.finalize(success: true)
        }
    }

    func testDatagramFlowIDContextIDInit() throws {
        try connection.context.onQueue {
            let bytes: [UInt8] = [
                0x30,
                0x40, 0x4d,
                0x0d,
                0xaa, 0xbb, 0xcc, 0x44,
            ]
            var frame = Frame(copyBuffer: bytes)
            var quicFrame = try FrameDatagram(
                frame: &frame,
                useQuarterStreamID: true,
                useContextID: true,
                connection: connection,
                stats: &connection.stats,
                in: &connection.context.eventContext
            )
            XCTAssertEqual(quicFrame.contextID, 13)
            XCTAssertEqual(quicFrame.flowID?.value, 77)
            XCTAssertEqual(quicFrame.length, 4)
            XCTAssertEqual(quicFrame.data, [0xaa, 0xbb, 0xcc, 0x44])
            quicFrame.frame.finalize(success: true)
            frame.finalize(success: true)
        }
    }

    func testDatagramFlowIDContextIDInitEmpty() throws {
        try connection.context.onQueue {
            let bytes: [UInt8] = [
                0x30,
                0x40, 0x4d,
                0x0d,
            ]
            var frame = Frame(copyBuffer: bytes)
            var quicFrame = try FrameDatagram(
                frame: &frame,
                useQuarterStreamID: true,
                useContextID: true,
                connection: connection,
                stats: &connection.stats,
                in: &connection.context.eventContext
            )
            XCTAssertEqual(quicFrame.contextID, 13)
            XCTAssertEqual(quicFrame.flowID?.value, 77)
            XCTAssertEqual(quicFrame.length, 0)
            XCTAssertEqual(quicFrame.data, [])
            quicFrame.frame.finalize(success: true)
            frame.finalize(success: true)
        }
    }

    func testDatagramFlowIDContextIDInitTruncated() throws {
        do {
            try connection.context.onQueue {
                let bytes: [UInt8] = [
                    0x30,
                    0x40, 0x4d,
                ]
                var frame = Frame(copyBuffer: bytes)
                defer {
                    frame.finalize(success: true)
                }
                _ = try FrameDatagram(
                    frame: &frame,
                    useQuarterStreamID: true,
                    useContextID: true,
                    connection: connection,
                    stats: &connection.stats,
                    in: &connection.context.eventContext
                )
                XCTFail("Should have thrown error for frame creation")
            }
        } catch {
            // Expect error
        }
    }

    // `FrameDatagram` is noncopyable, so it cannot go through `XCTAssertThrowsError`.
    private func assertDatagramFlowIDParseFails(
        _ bytes: [UInt8],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        connection.context.onQueue {
            var frame = Frame(copyBuffer: bytes)
            defer { frame.finalize(success: true) }
            do {
                var quicFrame = try FrameDatagram(
                    frame: &frame,
                    useQuarterStreamID: true,
                    useContextID: false,
                    connection: connection,
                    stats: &connection.stats,
                    in: &connection.context.eventContext
                )
                quicFrame.frame.finalize(success: true)
                XCTFail("Parsed \(bytes) instead of throwing", file: file, line: line)
            } catch {
                // Expect error
            }
        }
    }

    // The Length of a DATAGRAM frame covers the flow ID, so a Length shorter than the flow ID is
    // malformed rather than a negative-length datagram.
    func testDatagramFlowIDLongerThanLength() {
        assertDatagramFlowIDParseFails([0x31, 0x00, 0x40, 0x4d, 0xaa])
        assertDatagramFlowIDParseFails([0x31, 0x01, 0x40, 0x4d, 0xaa])
    }

    func testDatagramFlowIDWithLength() throws {
        try connection.context.onQueue {
            let bytes: [UInt8] = [
                0x31, 0x03,
                0x40, 0x4d,
                0xaa,
                0x01,
            ]
            var frame = Frame(copyBuffer: bytes)
            var quicFrame = try FrameDatagram(
                frame: &frame,
                useQuarterStreamID: true,
                useContextID: false,
                connection: connection,
                stats: &connection.stats,
                in: &connection.context.eventContext
            )
            XCTAssertEqual(quicFrame.flowID?.value, 77)
            XCTAssertEqual(quicFrame.length, 1)
            XCTAssertEqual(quicFrame.data, [0xaa])
            XCTAssertEqual(frame.unclaimedLength, 1)
            quicFrame.frame.finalize(success: true)
            frame.finalize(success: true)
        }
    }

    // RFC 9297, Section 2.1: the largest legal Quarter Stream ID is 2^60-1.
    func testDatagramQuarterStreamIDLimit() throws {
        try connection.context.onQueue {
            let largest: [UInt8] = [0x30, 0xcf, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xaa]
            var frame = Frame(copyBuffer: largest)
            var quicFrame = try FrameDatagram(
                frame: &frame,
                useQuarterStreamID: true,
                useContextID: false,
                connection: connection,
                stats: &connection.stats,
                in: &connection.context.eventContext
            )
            XCTAssertEqual(quicFrame.flowID?.value, (1 << 60) - 1)
            XCTAssertEqual(quicFrame.data, [0xaa])
            quicFrame.frame.finalize(success: true)
            frame.finalize(success: true)
        }

        assertDatagramFlowIDParseFails([0x30, 0xd0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xaa])
    }

    // RFC 9297, Section 2.1: a Quarter Stream ID is at most 2^60-1.
    func testDatagramFlowIDRange() {
        XCTAssertEqual(QUICDatagramFlowID.maxValid, (1 << 60) - 1)
        XCTAssertEqual(QUICDatagramFlowID(0)?.value, 0)
        XCTAssertEqual(QUICDatagramFlowID(QUICDatagramFlowID.maxValid)?.value, QUICDatagramFlowID.maxValid)
        XCTAssertNil(QUICDatagramFlowID(QUICDatagramFlowID.maxValid + 1))
    }

    // Only client-initiated bidirectional streams have a Quarter Stream ID.
    func testDatagramFlowIDFromAssociatedStreamID() throws {
        let expected: [(streamID: UInt64, flowID: UInt64?)] = [
            (0, 0),
            (8, 2),
            (QUICStreamID.maxValid - 3, QUICDatagramFlowID.maxValid),
            (1, nil),
            (2, nil),
            (3, nil),
            (6, nil),
        ]
        for (rawStreamID, flowID) in expected {
            let streamID = try XCTUnwrap(QUICStreamID(rawStreamID))
            XCTAssertEqual(QUICDatagramFlowID(associatedStreamID: streamID)?.value, flowID, "\(rawStreamID)")
        }
    }

    func testDatagramWriting() throws {
        let expectedBytes: [UInt8] = [
            0x30,
            0xaa, 0xbb, 0xcc, 0x44,
        ]
        var frame = Frame(count: expectedBytes.count)
        defer {
            frame.finalize(success: true)
        }
        var sendData = Frame(copyBuffer: [0xaa, 0xbb, 0xcc, 0x44])
        defer {
            sendData.finalize(success: true)
        }
        try FrameDatagram.write(
            frame: &frame,
            hasLength: false,
            flowID: nil,
            contextID: nil,
            data: sendData,
            stats: &stats
        )
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
    }

    func testDatagramWritingEmpty() throws {
        let expectedBytes: [UInt8] = [
            0x30
        ]
        var frame = Frame(count: expectedBytes.count)
        defer {
            frame.finalize(success: true)
        }
        var sendData = Frame(count: 0)
        defer {
            sendData.finalize(success: true)
        }
        try FrameDatagram.write(
            frame: &frame,
            hasLength: false,
            flowID: nil,
            contextID: nil,
            data: sendData,
            stats: &stats
        )
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
    }

    func testDatagramFlowIDWriting() throws {
        let expectedBytes: [UInt8] = [
            0x30,
            0x40, 0x4d,
            0xaa, 0xbb, 0xcc, 0x44,
        ]
        var frame = Frame(count: expectedBytes.count)
        defer {
            frame.finalize(success: true)
        }
        var sendData = Frame(copyBuffer: [0xaa, 0xbb, 0xcc, 0x44])
        defer {
            sendData.finalize(success: true)
        }
        try FrameDatagram.write(
            frame: &frame,
            hasLength: false,
            flowID: QUICDatagramFlowID(77),
            contextID: nil,
            data: sendData,
            stats: &stats
        )
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
    }

    func testDatagramFlowIDWritingEmpty() throws {
        let expectedBytes: [UInt8] = [
            0x30,
            0x40, 0x4d,
        ]
        var frame = Frame(count: expectedBytes.count)
        defer {
            frame.finalize(success: true)
        }
        var sendData = Frame(count: 0)
        defer {
            sendData.finalize(success: true)
        }
        try FrameDatagram.write(
            frame: &frame,
            hasLength: false,
            flowID: QUICDatagramFlowID(77),
            contextID: nil,
            data: sendData,
            stats: &stats
        )
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
    }

    func testDatagramContextIDWriting() throws {
        let expectedBytes: [UInt8] = [
            0x30,
            0x0d,
            0xaa, 0xbb, 0xcc, 0x44,
        ]
        var frame = Frame(count: expectedBytes.count)
        defer {
            frame.finalize(success: true)
        }
        var sendData = Frame(copyBuffer: [0xaa, 0xbb, 0xcc, 0x44])
        defer {
            sendData.finalize(success: true)
        }
        try FrameDatagram.write(
            frame: &frame,
            hasLength: false,
            flowID: nil,
            contextID: 13,
            data: sendData,
            stats: &stats
        )
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
        frame.finalize(success: true)
        sendData.finalize(success: true)
    }

    func testDatagramContextIDWritingEmpty() throws {
        let expectedBytes: [UInt8] = [
            0x30,
            0x0d,
        ]
        var frame = Frame(count: expectedBytes.count)
        defer {
            frame.finalize(success: true)
        }
        var sendData = Frame(count: 0)
        defer {
            sendData.finalize(success: true)
        }
        try FrameDatagram.write(
            frame: &frame,
            hasLength: false,
            flowID: nil,
            contextID: 13,
            data: sendData,
            stats: &stats
        )
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
    }

    func testDatagramFlowIDContextIDWriting() throws {
        let expectedBytes: [UInt8] = [
            0x30,
            0x40, 0x4d,
            0x0d,
            0xaa, 0xbb, 0xcc, 0x44,
        ]
        var frame = Frame(count: expectedBytes.count)
        defer {
            frame.finalize(success: true)
        }
        var sendData = Frame(copyBuffer: [0xaa, 0xbb, 0xcc, 0x44])
        defer {
            sendData.finalize(success: true)
        }
        try FrameDatagram.write(
            frame: &frame,
            hasLength: false,
            flowID: QUICDatagramFlowID(77),
            contextID: 13,
            data: sendData,
            stats: &stats
        )
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
    }

    func testDatagramFlowIDContextIDWritingEmpty() throws {
        let expectedBytes: [UInt8] = [
            0x30,
            0x40, 0x4d,
            0x0d,
        ]
        var frame = Frame(count: expectedBytes.count)
        defer {
            frame.finalize(success: true)
        }
        var sendData = Frame(count: 0)
        defer {
            sendData.finalize(success: true)
        }
        try FrameDatagram.write(
            frame: &frame,
            hasLength: false,
            flowID: QUICDatagramFlowID(77),
            contextID: 13,
            data: sendData,
            stats: &stats
        )
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
    }

    func testDatagramShortBuffer() throws {
        var frame = Frame(count: 4)
        defer {
            frame.finalize(success: true)
        }
        var sendData = Frame(copyBuffer: [0xaa, 0xbb, 0xcc, 0x44])
        defer {
            sendData.finalize(success: true)
        }
        XCTAssertThrowsError(
            try FrameDatagram.write(
                frame: &frame,
                hasLength: false,
                flowID: nil,
                contextID: nil,
                data: sendData,
                stats: &stats
            )
        )
    }

    // MARK: DatagramWithLength (0x30)

    func testDatagramLengthInit() throws {
        try connection.context.onQueue {
            let bytes: [UInt8] = [
                0x31,
                0x04,
                0xaa, 0xbb, 0xcc, 0x44,
            ]
            var frame = Frame(copyBuffer: bytes)
            var quicFrame = try FrameDatagram(
                frame: &frame,
                useQuarterStreamID: false,
                useContextID: false,
                connection: connection,
                stats: &connection.stats,
                in: &connection.context.eventContext
            )
            XCTAssertEqual(quicFrame.flowID, nil)
            XCTAssertEqual(quicFrame.contextID, nil)
            XCTAssertEqual(quicFrame.length, 4)
            XCTAssertEqual(quicFrame.data, [0xaa, 0xbb, 0xcc, 0x44])
            quicFrame.frame.finalize(success: true)
            frame.finalize(success: true)
        }
    }

    func testDatagramLengthInitEmpty() throws {
        try connection.context.onQueue {
            let bytes: [UInt8] = [
                0x31,
                0x00,
            ]
            var frame = Frame(copyBuffer: bytes)
            var quicFrame = try FrameDatagram(
                frame: &frame,
                useQuarterStreamID: false,
                useContextID: false,
                connection: connection,
                stats: &connection.stats,
                in: &connection.context.eventContext
            )
            XCTAssertEqual(quicFrame.flowID, nil)
            XCTAssertEqual(quicFrame.contextID, nil)
            XCTAssertEqual(quicFrame.length, 0)
            XCTAssertEqual(quicFrame.data, [])
            quicFrame.frame.finalize(success: true)
            frame.finalize(success: true)
        }
    }

    func testDatagramLengthFlowIDInit() throws {
        try connection.context.onQueue {
            let bytes: [UInt8] = [
                0x31,
                0x06,
                0x40, 0x4d,
                0xaa, 0xbb, 0xcc, 0x44,
            ]
            var frame = Frame(copyBuffer: bytes)
            var quicFrame = try FrameDatagram(
                frame: &frame,
                useQuarterStreamID: true,
                useContextID: false,
                connection: connection,
                stats: &connection.stats,
                in: &connection.context.eventContext
            )
            XCTAssertEqual(quicFrame.contextID, nil)
            XCTAssertEqual(quicFrame.flowID?.value, 77)
            XCTAssertEqual(quicFrame.length, 4)
            XCTAssertEqual(quicFrame.data, [0xaa, 0xbb, 0xcc, 0x44])
            quicFrame.frame.finalize(success: true)
            frame.finalize(success: true)
        }
    }

    func testDatagramLengthFlowIDInitEmpty() throws {
        try connection.context.onQueue {
            let bytes: [UInt8] = [
                0x31,
                0x02,
                0x40, 0x4d,
            ]
            var frame = Frame(copyBuffer: bytes)
            var quicFrame = try FrameDatagram(
                frame: &frame,
                useQuarterStreamID: true,
                useContextID: false,
                connection: connection,
                stats: &connection.stats,
                in: &connection.context.eventContext
            )
            XCTAssertEqual(quicFrame.contextID, nil)
            XCTAssertEqual(quicFrame.flowID?.value, 77)
            XCTAssertEqual(quicFrame.length, 0)
            XCTAssertEqual(quicFrame.data, [])
            quicFrame.frame.finalize(success: true)
            frame.finalize(success: true)
        }
    }

    func testDatagramLengthContextIDInit() throws {
        try connection.context.onQueue {
            let bytes: [UInt8] = [
                0x31,
                0x05,
                0x0d,
                0xaa, 0xbb, 0xcc, 0x44,
            ]
            var frame = Frame(copyBuffer: bytes)
            var quicFrame = try FrameDatagram(
                frame: &frame,
                useQuarterStreamID: false,
                useContextID: true,
                connection: connection,
                stats: &connection.stats,
                in: &connection.context.eventContext
            )
            XCTAssertEqual(quicFrame.contextID, 13)
            XCTAssertEqual(quicFrame.flowID, nil)
            XCTAssertEqual(quicFrame.length, 4)
            XCTAssertEqual(quicFrame.data, [0xaa, 0xbb, 0xcc, 0x44])
            quicFrame.frame.finalize(success: true)
            frame.finalize(success: true)
        }
    }

    func testDatagramLengthContextIDInitEmpty() throws {
        try connection.context.onQueue {
            let bytes: [UInt8] = [
                0x31,
                0x01,
                0x0d,
            ]
            var frame = Frame(copyBuffer: bytes)
            var quicFrame = try FrameDatagram(
                frame: &frame,
                useQuarterStreamID: false,
                useContextID: true,
                connection: connection,
                stats: &connection.stats,
                in: &connection.context.eventContext
            )
            XCTAssertEqual(quicFrame.contextID, 13)
            XCTAssertEqual(quicFrame.flowID, nil)
            XCTAssertEqual(quicFrame.length, 0)
            XCTAssertEqual(quicFrame.data, [])
            quicFrame.frame.finalize(success: true)
            frame.finalize(success: true)
        }
    }

    func testDatagramLengthFlowIDContextIDInit() throws {
        try connection.context.onQueue {
            let bytes: [UInt8] = [
                0x31,
                0x07,
                0x40, 0x4d,
                0x0d,
                0xaa, 0xbb, 0xcc, 0x44,
            ]
            var frame = Frame(copyBuffer: bytes)
            var quicFrame = try FrameDatagram(
                frame: &frame,
                useQuarterStreamID: true,
                useContextID: true,
                connection: connection,
                stats: &connection.stats,
                in: &connection.context.eventContext
            )
            XCTAssertEqual(quicFrame.contextID, 13)
            XCTAssertEqual(quicFrame.flowID?.value, 77)
            XCTAssertEqual(quicFrame.length, 4)
            XCTAssertEqual(quicFrame.data, [0xaa, 0xbb, 0xcc, 0x44])
            quicFrame.frame.finalize(success: true)
            frame.finalize(success: true)
        }
    }

    func testDatagramLengthFlowIDContextIDInitEmpty() throws {
        try connection.context.onQueue {
            let bytes: [UInt8] = [
                0x31,
                0x03,
                0x40, 0x4d,
                0x0d,
            ]
            var frame = Frame(copyBuffer: bytes)
            var quicFrame = try FrameDatagram(
                frame: &frame,
                useQuarterStreamID: true,
                useContextID: true,
                connection: connection,
                stats: &connection.stats,
                in: &connection.context.eventContext
            )
            XCTAssertEqual(quicFrame.contextID, 13)
            XCTAssertEqual(quicFrame.flowID?.value, 77)
            XCTAssertEqual(quicFrame.length, 0)
            XCTAssertEqual(quicFrame.data, [])
            quicFrame.frame.finalize(success: true)
            frame.finalize(success: true)
        }
    }

    func testDatagramLengthFlowIDContextIDInitTruncated() throws {
        do {
            try connection.context.onQueue {
                let bytes: [UInt8] = [
                    0x31,
                    0x03,
                    0x40, 0x4d,
                ]
                var frame = Frame(copyBuffer: bytes)
                defer {
                    frame.finalize(success: true)
                }
                _ = try FrameDatagram(
                    frame: &frame,
                    useQuarterStreamID: true,
                    useContextID: true,
                    connection: connection,
                    stats: &connection.stats,
                    in: &connection.context.eventContext
                )
                XCTFail("Should have thrown error for frame creation")
            }
        } catch {
            // Expect error
        }
    }

    func testDatagramLengthWriting() throws {
        let expectedBytes: [UInt8] = [
            0x31,
            0x04,
            0xaa, 0xbb, 0xcc, 0x44,
        ]
        var frame = Frame(count: expectedBytes.count)
        defer {
            frame.finalize(success: true)
        }
        var sendData = Frame(copyBuffer: [0xaa, 0xbb, 0xcc, 0x44])
        defer {
            sendData.finalize(success: true)
        }
        try FrameDatagram.write(
            frame: &frame,
            hasLength: true,
            flowID: nil,
            contextID: nil,
            data: sendData,
            stats: &stats
        )
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
    }

    func testDatagramLengthWritingEmpty() throws {
        let expectedBytes: [UInt8] = [
            0x31,
            0x00,
        ]
        var frame = Frame(count: expectedBytes.count)
        defer {
            frame.finalize(success: true)
        }
        var sendData = Frame(count: 0)
        defer {
            sendData.finalize(success: true)
        }
        try FrameDatagram.write(
            frame: &frame,
            hasLength: true,
            flowID: nil,
            contextID: nil,
            data: sendData,
            stats: &stats
        )
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
    }

    func testDatagramLengthFlowIDWriting() throws {
        let expectedBytes: [UInt8] = [
            0x31,
            0x06,
            0x40, 0x4d,
            0xaa, 0xbb, 0xcc, 0x44,
        ]
        var frame = Frame(count: expectedBytes.count)
        defer {
            frame.finalize(success: true)
        }
        var sendData = Frame(copyBuffer: [0xaa, 0xbb, 0xcc, 0x44])
        defer {
            sendData.finalize(success: true)
        }
        try FrameDatagram.write(
            frame: &frame,
            hasLength: true,
            flowID: QUICDatagramFlowID(77),
            contextID: nil,
            data: sendData,
            stats: &stats
        )
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
    }

    func testDatagramLengthFlowIDWritingEmpty() throws {
        let expectedBytes: [UInt8] = [
            0x31,
            0x02,
            0x40, 0x4d,
        ]
        var frame = Frame(count: expectedBytes.count)
        defer {
            frame.finalize(success: true)
        }
        var sendData = Frame(count: 0)
        defer {
            sendData.finalize(success: true)
        }
        try FrameDatagram.write(
            frame: &frame,
            hasLength: true,
            flowID: QUICDatagramFlowID(77),
            contextID: nil,
            data: sendData,
            stats: &stats
        )
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
    }

    func testDatagramLengthContextIDWriting() throws {
        let expectedBytes: [UInt8] = [
            0x31,
            0x05,
            0x0d,
            0xaa, 0xbb, 0xcc, 0x44,
        ]
        var frame = Frame(count: expectedBytes.count)
        defer {
            frame.finalize(success: true)
        }
        var sendData = Frame(copyBuffer: [0xaa, 0xbb, 0xcc, 0x44])
        defer {
            sendData.finalize(success: true)
        }
        try FrameDatagram.write(
            frame: &frame,
            hasLength: true,
            flowID: nil,
            contextID: 13,
            data: sendData,
            stats: &stats
        )
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
    }

    func testDatagramLengthContextIDWritingEmpty() throws {
        let expectedBytes: [UInt8] = [
            0x31,
            0x01,
            0x0d,
        ]
        var frame = Frame(count: expectedBytes.count)
        defer {
            frame.finalize(success: true)
        }
        var sendData = Frame(count: 0)
        defer {
            sendData.finalize(success: true)
        }
        try FrameDatagram.write(
            frame: &frame,
            hasLength: true,
            flowID: nil,
            contextID: 13,
            data: sendData,
            stats: &stats
        )
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
    }

    func testDatagramLengthFlowIDContextIDWriting() throws {
        let expectedBytes: [UInt8] = [
            0x31,
            0x07,
            0x40, 0x4d,
            0x0d,
            0xaa, 0xbb, 0xcc, 0x44,
        ]
        var frame = Frame(count: expectedBytes.count)
        defer {
            frame.finalize(success: true)
        }
        var sendData = Frame(copyBuffer: [0xaa, 0xbb, 0xcc, 0x44])
        defer {
            sendData.finalize(success: true)
        }
        try FrameDatagram.write(
            frame: &frame,
            hasLength: true,
            flowID: QUICDatagramFlowID(77),
            contextID: 13,
            data: sendData,
            stats: &stats
        )
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
    }

    func testDatagramLengthFlowIDContextIDWritingEmpty() throws {
        let expectedBytes: [UInt8] = [
            0x31,
            0x03,
            0x40, 0x4d,
            0x0d,
        ]
        var frame = Frame(count: expectedBytes.count)
        defer {
            frame.finalize(success: true)
        }
        var sendData = Frame(count: 0)
        defer {
            sendData.finalize(success: true)
        }
        try FrameDatagram.write(
            frame: &frame,
            hasLength: true,
            flowID: QUICDatagramFlowID(77),
            contextID: 13,
            data: sendData,
            stats: &stats
        )
        XCTAssertTrue(frame.allBytesCopy!.elementsEqual(expectedBytes))
    }

    func testDatagramLengthShortBuffer() throws {
        var frame = Frame(count: 5)
        defer {
            frame.finalize(success: true)
        }
        var sendData = Frame(copyBuffer: [0xaa, 0xbb, 0xcc, 0x44])
        defer {
            sendData.finalize(success: true)
        }
        XCTAssertThrowsError(
            try FrameDatagram.write(
                frame: &frame,
                hasLength: true,
                flowID: nil,
                contextID: nil,
                data: sendData,
                stats: &stats
            )
        )
    }

    func testDatagramNoLengthParsing() throws {
        try connection.context.onQueue {
            // Test parsing a datagram frame without length
            let data: [UInt8] = [0xaa, 0xbb, 0xcc, 0x44, 0xde, 0xad, 0xbe, 0xef]
            var bytes: [UInt8] = [
                0x30,  // Datagram frame type (no length field)
                0x40, 0x4d,
                0x0d,
            ]
            // Add the data to the end
            for byte in data {
                bytes.append(byte)
            }
            var frame = Frame(copyBuffer: bytes)
            var quicFrame = try FrameDatagram(
                frame: &frame,
                useQuarterStreamID: true,
                useContextID: true,
                connection: connection,
                stats: &connection.stats,
                in: &connection.context.eventContext
            )

            XCTAssertEqual(quicFrame.flowID?.value, 77)
            XCTAssertEqual(quicFrame.contextID, 13)
            XCTAssertEqual(quicFrame.length, 8)
            XCTAssertEqual(quicFrame.data, data)
            quicFrame.frame.finalize(success: true)
            frame.finalize(success: true)
        }
    }

    func testDatagramBadLengthParsing() throws {
        let connection = NetworkContext.implicitContext.onQueue {
            let connection = QUICConnection(context: NetworkContext.implicitContext)
            connection.setLocalMaxDatagramFrameSizeFromExternalTest(65535)
            return connection
        }
        defer { connection.context.onQueue { connection.destroyFromExternalTest() } }

        let bytes: [UInt8] = [
            0x31,  // type: DATAGRAM with length
            0x00,  // Length VLE = 0  → rawLength = 0
            0x00,  // flowID VLE = 0  → headerOverhead = 1
            0x00, 0x00,  // remainingBytes = 2
        ]
        var threwError = false
        do {
            try connection.context.onQueue {
                var frame = Frame(copyBuffer: bytes)
                defer {
                    frame.finalize(success: true)
                }
                // Ask to parse flow ID and context ID, even though the length doesn't allow for them
                var quicFrame = try FrameDatagram(
                    frame: &frame,
                    useQuarterStreamID: true,
                    useContextID: false,
                    connection: connection,
                    stats: &connection.stats,
                    in: &connection.context.eventContext
                )

                quicFrame.frame.finalize(success: true)
            }
        } catch {
            threwError = true
        }

        XCTAssertTrue(threwError, "Expected thrown error")
    }

    // RFC 9221, Section 3: max_datagram_frame_size covers the frame type, length and payload, so a frame of
    // exactly that size is accepted. The flow ID counts towards it too.
    func testDatagramOfExactlyTheMaximumFrameSizeIsAccepted() throws {
        let connection = NetworkContext.implicitContext.onQueue {
            let connection = QUICConnection(context: NetworkContext.implicitContext)
            connection.setLocalMaxDatagramFrameSizeFromExternalTest(100)
            return connection
        }
        defer { connection.context.onQueue { connection.destroyFromExternalTest() } }

        // Type (1) + length (2) + payload (97) = 100.
        let withoutFlowID: [UInt8] = [0x31, 0x40, 0x61] + [UInt8](repeating: 0xAA, count: 97)
        // Type (1) + length (2) + flow ID (2) + payload (95) = 100.
        let withFlowID: [UInt8] = [0x31, 0x40, 0x61, 0x40, 0x4d] + [UInt8](repeating: 0xAA, count: 95)

        for (bytes, useFlowID, payloadLength) in [(withoutFlowID, false, 97), (withFlowID, true, 95)] {
            try connection.context.onQueue {
                var frame = Frame(copyBuffer: bytes)
                defer {
                    frame.finalize(success: true)
                }
                var quicFrame = try FrameDatagram(
                    frame: &frame,
                    useQuarterStreamID: useFlowID,
                    useContextID: false,
                    connection: connection,
                    stats: &connection.stats,
                    in: &connection.context.eventContext
                )
                XCTAssertEqual(quicFrame.length, payloadLength)
                quicFrame.frame.finalize(success: true)
            }
        }
    }

    /// The largest payload a datagram flow can send, with or without a flow ID, when the peer's
    /// max_datagram_frame_size is `remoteMaxDatagramFrameSize` and the path's MSS is 1200 bytes.
    private func usableDatagramSize(
        remoteMaxDatagramFrameSize: Int,
        flowID: QUICDatagramFlowID? = nil
    ) -> (usable: Int, remoteMaximum: Int) {
        let clock = TestClockContext("QUICFrameTests")
        let connection = clock.onQueue {
            QUICConnection(context: clock.context)
        }
        defer { clock.onQueue { connection.destroyFromExternalTest() } }

        return clock.onQueue {
            var path = QUICPath.makeFromExternalTest(parent: connection)
            path.set(interface: nil, priority: 0, isInitial: true)
            connection.fromExternal { eventContext in
                path.assignDCID(QUICConnectionID(8), in: &eventContext)
            }
            path.mss = 1200
            connection.remoteMaximumUDPPayloadSize = TransportParameters.maxUDPPayloadSize
            connection.setRemoteMaxDatagramFrameSize(remoteMaxDatagramFrameSize)

            var flow = QUICDatagramFlow(parent: connection, inbound: false)
            flow.setup(datagramFlowID: flowID, contextID: nil, logPrefixer: LogPrefixer())
            flow.updateUsableDatagramFrameSize(connection: connection, path: path)
            let usable = flow.usableDatagramSize
            connection.fromExternal { eventContext in
                flow.unregisterEventManager(in: &eventContext)
            }
            path.destroyFromExternalTest()
            return (usable, connection.remoteMaxDatagramFrameSize)
        }
    }

    // The peer's max_datagram_frame_size is 1100 and the path's MSS is 1200 bytes. The limit covers
    // the whole DATAGRAM frame (RFC 9221, Section 3), so a flow can send at most 1097 bytes: 1100 less
    // a byte of frame type and two bytes of length. The packet builder drops a longer datagram
    // without sending it.
    func testDatagramSizeLeavesRoomForTheFrameTypeAndLength() {
        XCTAssertEqual(usableDatagramSize(remoteMaxDatagramFrameSize: 1100).usable, 1097)
    }

    // As above, but the flow puts flow ID 0 in front of the payload. The one-byte encoding of the flow
    // ID also counts towards the peer's max_datagram_frame_size of 1100, so the flow can send at most
    // 1096 bytes.
    func testFlowIDCountsTowardsThePeerMaximumDatagramFrameSize() {
        XCTAssertEqual(
            usableDatagramSize(remoteMaxDatagramFrameSize: 1100, flowID: QUICDatagramFlowID(0)).usable,
            1096
        )
    }

    // The peer sends a max_datagram_frame_size of 65537. That is a valid variable-length integer, so
    // the transport parameters that carry it parse. The connection clamps it to 65535, the largest
    // size it supports, and a flow can still send a datagram as large as a 1200-byte packet allows
    // after the packet overhead and three bytes of frame header: at least 1095 bytes.
    func testPeerMaximumDatagramFrameSizeAbove65535IsAcceptedAndClamped() throws {
        var transportParameters = TransportParameters()
        transportParameters.append(.maxDatagramFrameSize(value: 65537))
        let data = try transportParameters.serialize()
        let parsed = try TransportParameters.deserialize(data.span, logPrefixer: LogPrefixer())
        let remoteMaxDatagramFrameSize = parsed.intValue(.maxDatagramFrameSize)
        XCTAssertEqual(remoteMaxDatagramFrameSize, 65537)

        let size = usableDatagramSize(remoteMaxDatagramFrameSize: remoteMaxDatagramFrameSize)
        XCTAssertEqual(size.remoteMaximum, 65535)
        XCTAssertGreaterThanOrEqual(size.usable, 1095)
        XCTAssertLessThan(size.usable, 1200)
    }

    // A packet that carries only a DATAGRAM frame is declared lost and handed to `retransmitPacket`.
    // The frame records nothing to retransmit, so nothing is sent or queued again. RFC 9221,
    // Section 5.2: "Although DATAGRAM frames are not retransmitted upon loss detection, they are
    // ack-eliciting ([RFC9002])."
    func testLostDatagramIsNotRetransmitted() {
        let clock = TestClockContext("QUICFrameTests")
        let connection = clock.onQueue {
            QUICConnection(context: clock.context)
        }
        defer { clock.onQueue { connection.destroyFromExternalTest() } }

        clock.onQueue {
            var pendingItems = PendingItems(packetNumberSpace: .applicationData)
            var packet = SentPacketRecord()
            packet.identifier = .init(space: .applicationData, number: 1)
            packet.isAckEliciting = true
            packet.isInFlightEligible = true
            packet.totalLength = 1000
            FrameDatagram.addToTransmittedItems(&packet.transmittedItems, from: &pendingItems)
            XCTAssertFalse(packet.transmittedItems.hasRetransmissibleItems)

            var discardInitialRecoveryState = false
            let sentCount = connection.fromExternal { eventContext in
                connection.retransmitPacket(
                    packet,
                    discardInitialRecoveryState: &discardInitialRecoveryState,
                    in: &eventContext
                ).count
            }
            XCTAssertEqual(sentCount, 0)
            XCTAssertFalse(connection.applicationPendingItems.hasPendingItems)
        }
    }

    // A DATAGRAM frame makes its packet ack-eliciting, so the receiver acknowledges it (RFC 9221,
    // Section 5.2). It also counts towards bytes in flight, so DATAGRAM frames are congestion
    // controlled and their loss reduces the congestion window (RFC 9221, Section 5.4).
    func testDatagramFrameIsAckElicitingAndCongestionControlled() {
        XCTAssertTrue(PrioritizedSendableItems.datagram.isAckEliciting)
        XCTAssertTrue(PrioritizedSendableItems.datagram.isInFlightEligible)
    }

    func testIsAckEliciting() throws {
        // padding, acks and close frames are not ack eliciting
        XCTAssertFalse(
            QUICFrame.padding(
                frame: FramePadding(
                    packetNumberSpace: PacketNumberSpace.initial,
                    padding: 0
                )
            ).isAckEliciting
        )

        XCTAssertFalse(
            QUICFrame.ack(
                frame: FrameAck(
                    packetNumberSpace: .initial,
                    largest: 1024,
                    delay: 0
                )
            ).isAckEliciting
        )

        XCTAssertFalse(
            QUICFrame.ack(
                frame: FrameAck(
                    packetNumberSpace: .initial,
                    largest: 1024,
                    delay: 0
                )
            ).isAckEliciting
        )

        XCTAssertFalse(
            QUICFrame.ack(
                frame: FrameAck(packetNumberSpace: .initial, largest: 2048, delay: 1)
            ).isAckEliciting
        )

        XCTAssertFalse(
            QUICFrame.applicationClose(
                frame: FrameApplicationClose(
                    errorCode: 0
                )
            ).isAckEliciting
        )

        XCTAssertFalse(
            QUICFrame.connectionClose(
                frame: FrameConnectionClose(
                    errorCode: 0,
                    frameType: .ack
                )
            ).isAckEliciting
        )

        // All other frame types are are eliciting
        XCTAssertTrue(
            QUICFrame.ping(
                frame: FramePing(
                    packetNumberSpace: .initial
                )
            ).isAckEliciting
        )

        XCTAssertTrue(
            QUICFrame.resetStream(
                frame: FrameResetStream(id: QUICStreamID(1), code: 2, finalSize: 3)
            ).isAckEliciting
        )

        XCTAssertTrue(
            QUICFrame.stopSending(frame: FrameStopSending(id: QUICStreamID(1), code: 2)).isAckEliciting
        )
        XCTAssertTrue(
            QUICFrame.crypto(
                frame: FrameCrypto(
                    packetNumberSpace: .initial,
                    offset: 0,
                    data: []
                )
            ).isAckEliciting
        )

        XCTAssertTrue(
            QUICFrame.newToken(frame: FrameNewToken(token: [0])).isAckEliciting
        )

        XCTAssertTrue(
            QUICFrame.stream(frame: FrameStreamReceived(id: QUICStreamID(0), offset: 0, data: [])).isAckEliciting
        )

        XCTAssertTrue(
            QUICFrame.maxData(frame: FrameMaxData(max: 1024)).isAckEliciting
        )

        XCTAssertTrue(
            QUICFrame.maxStreamData(
                frame: FrameMaxStreamData(id: QUICStreamID(42), max: 4200)
            ).isAckEliciting
        )

        XCTAssertTrue(
            QUICFrame.maxStreamsBidirectional(
                frame: FrameMaxStreamsBidirectional(max: 2048)
            ).isAckEliciting
        )

        XCTAssertTrue(
            QUICFrame.maxStreamsUnidirectional(
                frame: FrameMaxStreamsUnidirectional(max: 1024)
            ).isAckEliciting
        )

        XCTAssertTrue(
            QUICFrame.dataBlocked(frame: FrameDataBlocked(limit: 10000)).isAckEliciting
        )

        XCTAssertTrue(
            QUICFrame.streamDataBlocked(
                frame: FrameStreamDataBlocked(id: QUICStreamID(0), limit: 20000)
            ).isAckEliciting
        )

        XCTAssertTrue(
            QUICFrame.streamsBlockedBidirectional(
                frame: FrameStreamsBlockedBidirectional(limit: 22222)
            ).isAckEliciting
        )

        XCTAssertTrue(
            QUICFrame.streamsBlockedUnidirectional(
                frame: FrameStreamsBlockedUnidirectional(
                    limit: 40000
                )
            ).isAckEliciting
        )

        XCTAssertTrue(
            QUICFrame.newToken(frame: FrameNewToken(token: [1])).isAckEliciting
        )

        XCTAssertTrue(
            QUICFrame.retireConnectionID(
                frame: FrameRetireConnectionID(sequence: 33333)
            ).isAckEliciting
        )

        XCTAssertTrue(
            QUICFrame.pathChallenge(frame: FramePathChallenge(data: 1234)).isAckEliciting
        )

        XCTAssertTrue(
            QUICFrame.pathResponse(frame: FramePathResponse(data: 1234)).isAckEliciting
        )

        XCTAssertTrue(
            QUICFrame.handshakeDone(frame: FrameHandshakeDone()).isAckEliciting
        )
    }

    func testFrameTypeTraitsMatchRFC9000Table3() throws {
        // RFC 9000, Section 12.4, Table 3, transcribed as (types, name, Pkts, Spec). The table lists
        // CONNECTION_CLOSE (0x1c-0x1d) as "ih01": only type 0x1c can appear in Initial or Handshake
        // packets, so the row is split here. DATAGRAM is from RFC 9221, Section 4. Verified errata are
        // applied: 7365 (RETIRE_CONNECTION_ID is not allowed in 0-RTT, "__01" -> "___1") and 8240
        // (CONNECTION_CLOSE does not count toward bytes in flight, "N" -> "NC").
        let table: [(types: ClosedRange<UInt64>, name: String, pkts: String, spec: String)] = [
            (0x00...0x00, "PADDING", "IH01", "NP"),
            (0x01...0x01, "PING", "IH01", ""),
            (0x02...0x03, "ACK", "IH_1", "NC"),
            (0x04...0x04, "RESET_STREAM", "__01", ""),
            (0x05...0x05, "STOP_SENDING", "__01", ""),
            (0x06...0x06, "CRYPTO", "IH_1", ""),
            (0x07...0x07, "NEW_TOKEN", "___1", ""),
            (0x08...0x0f, "STREAM", "__01", "F"),
            (0x10...0x10, "MAX_DATA", "__01", ""),
            (0x11...0x11, "MAX_STREAM_DATA", "__01", ""),
            (0x12...0x13, "MAX_STREAMS", "__01", ""),
            (0x14...0x14, "DATA_BLOCKED", "__01", ""),
            (0x15...0x15, "STREAM_DATA_BLOCKED", "__01", ""),
            (0x16...0x17, "STREAMS_BLOCKED", "__01", ""),
            (0x18...0x18, "NEW_CONNECTION_ID", "__01", "P"),
            (0x19...0x19, "RETIRE_CONNECTION_ID", "___1", ""),
            (0x1a...0x1a, "PATH_CHALLENGE", "__01", "P"),
            (0x1b...0x1b, "PATH_RESPONSE", "___1", "P"),
            (0x1c...0x1c, "CONNECTION_CLOSE", "IH01", "NC"),
            (0x1d...0x1d, "CONNECTION_CLOSE", "__01", "NC"),
            (0x1e...0x1e, "HANDSHAKE_DONE", "___1", ""),
            (0x30...0x31, "DATAGRAM", "__01", ""),
        ]

        for row in table {
            let pkts = Array(row.pkts)
            XCTAssertEqual(pkts.count, 4, row.name)
            // Initial and Handshake share a single trait.
            XCTAssertEqual(pkts[0] == "I", pkts[1] == "H", row.name)

            var expected: QUICFrameTraits = []
            if pkts[0] == "I" { expected.insert(.allowedInHandshake) }
            if pkts[2] == "0" { expected.insert(.allowedIn0RTT) }
            // N.B.: "1" is ignored because it's always true.
            if !row.spec.contains("N") { expected.insert(.ackEliciting) }
            if row.spec.contains("P") { expected.insert(.probing) }
            // RFC 9002, Section 2: a packet is in flight when it is ack-eliciting or contains PADDING.
            if expected.contains(.ackEliciting) || row.name == "PADDING" { expected.insert(.inFlight) }
            if row.spec.contains("C") { XCTAssertFalse(expected.contains(.inFlight), row.name) }

            for code in row.types {
                let type = try XCTUnwrap(FrameType(rawValue: code), "\(row.name) 0x\(String(code, radix: 16))")
                XCTAssertEqual(type.rawValue, code, row.name)
                XCTAssertEqual(
                    type.traits.rawValue,
                    expected.rawValue,
                    "\(row.name) 0x\(String(code, radix: 16))"
                )
            }
        }

        // Every frame type the implementation knows about must be covered by the table.
        for type in FrameType.allCases {
            XCTAssertTrue(
                table.contains { $0.types.contains(type.rawValue) },
                "\(type.description) 0x\(String(type.rawValue, radix: 16)) missing from table"
            )
        }
    }
}

#endif
