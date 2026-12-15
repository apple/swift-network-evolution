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

#if canImport(SwiftNetworkTestSupport)
@_spi(Essentials) import SwiftNetworkTestSupport
#endif

#if canImport(SwiftNetworkTestHarness)
@_spi(TestHarness) @_spi(Essentials) @_spi(ProtocolProvider) import SwiftNetworkTestHarness
#endif

#if canImport(CryptoKit)
import CryptoKit
#elseif canImport(Crypto)
import Crypto
#endif

@available(Network 0.1.0, *)
func setAckFrame(_: PacketNumberSpace, _: consuming QUICFrame, _: Bool) {
}

/// Test-only conveniences that supply a fixed time.
///
/// The production signatures deliberately require a time, so that datapath code cannot
/// silently reach for the real clock. Most ACK tests are about packet-number bookkeeping
/// and not about time at all, so restating `now:` several hundred times would be noise.
/// The default here is a *fixed* instant, so those tests stay deterministic. A test
/// whose premise is timing calls the full form and passes its own instant.
@available(Network 0.1.0, *)
extension Ack {
    // only required by the test currently
    mutating func size(
        for packetNumberSpace: PacketNumberSpace,
        ecnCounter: ECNCounter? = nil
    ) -> Int {
        buildForTesting(
            for: packetNumberSpace,
            setAckFrame: setAckFrame,
            ecnCounter: ecnCounter
        )
    }

    /// Collects the blocks produced by `withBlocks` into a heap array. Tests only;
    /// production code must stay on the `SmallArray` path of `withBlocks`.
    static func blocks(
        frame: borrowing FrameAck,
        oldestPacketNumber: PacketNumber = .initial
    ) -> [AckBlock] {
        var blocks: [AckBlock] = []
        withBlocks(frame: frame, oldestPacketNumber: oldestPacketNumber) { blocks.append($0) }
        return blocks
    }

    mutating func append(packetNumberSpace: PacketNumberSpace, packetNumber: PacketNumber) {
        self.append(
            packetNumberSpace: packetNumberSpace,
            packetNumber: packetNumber,
            now: .testBase
        )
    }

    mutating func buildForTesting(
        for packetNumberSpace: PacketNumberSpace,
        setAckFrame: (PacketNumberSpace, consuming QUICFrame, Bool) -> Void,
        ecnCounter: ECNCounter? = nil
    ) -> Int {
        self.buildForTesting(
            for: packetNumberSpace,
            setAckFrame: setAckFrame,
            ecnCounter: ecnCounter,
            now: .testBase
        )
    }
}

@available(Network 0.1.0, *)
let ackTestsLogPrefixer: LogPrefixer = LogPrefixer("[AckTests]")

@available(Network 0.1.0, *)
final class AckTests: XCTestCase {
    var ack = Ack(logPrefixer: ackTestsLogPrefixer)

    override func setUp() {
        ack.delaySize = 2
    }
    override func tearDown() {
        XCTAssertTrue(ack.consistencyCheck())
    }

    func testAckInsertInitial() {
        ack.append(packetNumberSpace: .initial, packetNumber: 0)
        ack.append(packetNumberSpace: .initial, packetNumber: 1)
        ack.append(packetNumberSpace: .initial, packetNumber: 2)
        ack.append(packetNumberSpace: .initial, packetNumber: 3)
        ack.append(packetNumberSpace: .initial, packetNumber: 4)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 1)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .handshake), 0)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 0)
    }

    func testAckInsertHandshake() {
        ack.append(packetNumberSpace: .handshake, packetNumber: 0)
        ack.append(packetNumberSpace: .handshake, packetNumber: 1)
        ack.append(packetNumberSpace: .handshake, packetNumber: 2)
        ack.append(packetNumberSpace: .handshake, packetNumber: 3)
        ack.append(packetNumberSpace: .handshake, packetNumber: 4)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 0)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .handshake), 1)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 0)
    }

    func testAckInsertApplicationData() {
        ack.append(packetNumberSpace: .applicationData, packetNumber: 0)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 1)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 2)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 3)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 4)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 0)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .handshake), 0)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 1)
    }

    func testAckInsertAllPNSpaces() {
        ack.append(packetNumberSpace: .initial, packetNumber: 0)
        ack.append(packetNumberSpace: .handshake, packetNumber: 1)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 2)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 1)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .handshake), 1)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 1)
    }

    func testAckInsertDuplicates() {
        ack.append(packetNumberSpace: .initial, packetNumber: 0)
        ack.append(packetNumberSpace: .handshake, packetNumber: 0)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 0)
        ack.append(packetNumberSpace: .initial, packetNumber: 0)
        ack.append(packetNumberSpace: .handshake, packetNumber: 0)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 0)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 1)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .handshake), 1)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 1)
    }

    func testAckInsertExtension() {
        // block_end extension
        ack.append(packetNumberSpace: .initial, packetNumber: 0)
        ack.append(packetNumberSpace: .initial, packetNumber: 1)

        // block_start extension
        ack.append(packetNumberSpace: .initial, packetNumber: 5)
        ack.append(packetNumberSpace: .initial, packetNumber: 4)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 2)
    }

    func testAckInsertBlockBefore() {
        ack.append(packetNumberSpace: .initial, packetNumber: 5)
        ack.append(packetNumberSpace: .initial, packetNumber: 4)
        ack.append(packetNumberSpace: .initial, packetNumber: 0)
        ack.append(packetNumberSpace: .initial, packetNumber: 1)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 2)
    }

    func testAckInsertBlocks2() {
        ack.append(packetNumberSpace: .initial, packetNumber: 0)
        ack.append(packetNumberSpace: .initial, packetNumber: 1)

        ack.append(packetNumberSpace: .initial, packetNumber: 4)
        ack.append(packetNumberSpace: .initial, packetNumber: 5)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 2)
    }

    func testAckInsertBlocks3() {
        ack.append(packetNumberSpace: .initial, packetNumber: 0)
        ack.append(packetNumberSpace: .initial, packetNumber: 1)
        ack.append(packetNumberSpace: .initial, packetNumber: 4)
        ack.append(packetNumberSpace: .initial, packetNumber: 5)
        ack.append(packetNumberSpace: .initial, packetNumber: 7)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 3)
    }

    func testAckInsertBlocks5() {
        ack.append(packetNumberSpace: .initial, packetNumber: 0)
        ack.append(packetNumberSpace: .initial, packetNumber: 1)
        ack.append(packetNumberSpace: .initial, packetNumber: 4)
        ack.append(packetNumberSpace: .initial, packetNumber: 5)
        ack.append(packetNumberSpace: .initial, packetNumber: 10)
        ack.append(packetNumberSpace: .initial, packetNumber: 11)
        ack.append(packetNumberSpace: .initial, packetNumber: 20)
        ack.append(packetNumberSpace: .initial, packetNumber: 30)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 5)

    }

    func testAckInsertBlocks11() {
        ack.append(packetNumberSpace: .initial, packetNumber: 0)
        ack.append(packetNumberSpace: .initial, packetNumber: 1)
        ack.append(packetNumberSpace: .initial, packetNumber: 3)
        ack.append(packetNumberSpace: .initial, packetNumber: 4)
        ack.append(packetNumberSpace: .initial, packetNumber: 6)
        ack.append(packetNumberSpace: .initial, packetNumber: 7)
        ack.append(packetNumberSpace: .initial, packetNumber: 9)
        ack.append(packetNumberSpace: .initial, packetNumber: 10)
        ack.append(packetNumberSpace: .initial, packetNumber: 12)
        ack.append(packetNumberSpace: .initial, packetNumber: 13)
        ack.append(packetNumberSpace: .initial, packetNumber: 15)
        ack.append(packetNumberSpace: .initial, packetNumber: 16)
        ack.append(packetNumberSpace: .initial, packetNumber: 18)
        ack.append(packetNumberSpace: .initial, packetNumber: 19)
        ack.append(packetNumberSpace: .initial, packetNumber: 21)
        ack.append(packetNumberSpace: .initial, packetNumber: 22)
        ack.append(packetNumberSpace: .initial, packetNumber: 24)
        ack.append(packetNumberSpace: .initial, packetNumber: 25)
        ack.append(packetNumberSpace: .initial, packetNumber: 27)
        ack.append(packetNumberSpace: .initial, packetNumber: 28)
        ack.append(packetNumberSpace: .initial, packetNumber: 30)
        ack.append(packetNumberSpace: .initial, packetNumber: 31)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 11)
    }

    func testAckPacketsMissingBetween() {
        ack.append(packetNumberSpace: .initial, packetNumber: 0)
        ack.append(packetNumberSpace: .initial, packetNumber: 1)
        ack.append(packetNumberSpace: .initial, packetNumber: 2)
        ack.append(packetNumberSpace: .initial, packetNumber: 3)
        // Gap [4,6]
        ack.append(packetNumberSpace: .initial, packetNumber: 7)
        ack.append(packetNumberSpace: .initial, packetNumber: 8)
        ack.append(packetNumberSpace: .initial, packetNumber: 9)

        // New packet creates a gap from the previous largest received.
        XCTAssertTrue(
            ack.packetsMissingBetween(
                packetNumberSpace: .initial,
                packetNumberLow: 9,
                packetNumberHigh: 12
            )
        )
        // Newly received packet has the next packet number.
        XCTAssertFalse(
            ack.packetsMissingBetween(
                packetNumberSpace: .initial,
                packetNumberLow: 9,
                packetNumberHigh: 10
            )
        )
        XCTAssertFalse(
            ack.packetsMissingBetween(
                packetNumberSpace: .initial,
                packetNumberLow: 8,
                packetNumberHigh: 10
            )
        )
        XCTAssertFalse(
            ack.packetsMissingBetween(
                packetNumberSpace: .initial,
                packetNumberLow: 7,
                packetNumberHigh: 10
            )
        )
        XCTAssertTrue(
            ack.packetsMissingBetween(
                packetNumberSpace: .initial,
                packetNumberLow: 3,
                packetNumberHigh: 10
            )
        )
        XCTAssertTrue(
            ack.packetsMissingBetween(
                packetNumberSpace: .initial,
                packetNumberLow: 2,
                packetNumberHigh: 10
            )
        )
        XCTAssertTrue(
            ack.packetsMissingBetween(
                packetNumberSpace: .initial,
                packetNumberLow: 1,
                packetNumberHigh: 10
            )
        )
    }

    func testInsertBlockOutOfOrder1() {
        for i in 10...20 {
            ack.append(
                packetNumberSpace: .applicationData,
                packetNumber: PacketNumber(
                    Int64(i)
                )
            )
        }
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 1)
        for i in 30...40 {
            ack.append(
                packetNumberSpace: .applicationData,
                packetNumber: PacketNumber(
                    Int64(i)
                )
            )
        }
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 2)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 7)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 3)
    }

    func testInsertBlockOutOfOrder2() {
        for i in 10...20 {
            ack.append(
                packetNumberSpace: .applicationData,
                packetNumber: PacketNumber(
                    Int64(i)
                )
            )
        }
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 1)
        for i in 30...40 {
            ack.append(
                packetNumberSpace: .applicationData,
                packetNumber: PacketNumber(
                    Int64(i)
                )
            )
        }
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 2)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 27)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 3)
    }

    func testAckCoalescing2() {
        ack.append(packetNumberSpace: .initial, packetNumber: 0)
        ack.append(packetNumberSpace: .initial, packetNumber: 1)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 1)
        ack.append(packetNumberSpace: .initial, packetNumber: 3)
        ack.append(packetNumberSpace: .initial, packetNumber: 4)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 2)
        ack.append(packetNumberSpace: .initial, packetNumber: 2)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 1)
    }

    func testAckCoalescing3() {
        ack.append(packetNumberSpace: .initial, packetNumber: 0)
        ack.append(packetNumberSpace: .initial, packetNumber: 1)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 1)
        ack.append(packetNumberSpace: .initial, packetNumber: 3)
        ack.append(packetNumberSpace: .initial, packetNumber: 4)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 2)
        ack.append(packetNumberSpace: .initial, packetNumber: 6)
        ack.append(packetNumberSpace: .initial, packetNumber: 7)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 3)
        ack.append(packetNumberSpace: .initial, packetNumber: 2)
        ack.append(packetNumberSpace: .initial, packetNumber: 5)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 1)
    }

    func testAckOfAck() {
        ack.append(packetNumberSpace: .initial, packetNumber: 0)
        ack.append(packetNumberSpace: .initial, packetNumber: 1)
        ack.append(packetNumberSpace: .initial, packetNumber: 3)
        ack.append(packetNumberSpace: .initial, packetNumber: 4)
        ack.append(packetNumberSpace: .initial, packetNumber: 6)
        ack.append(packetNumberSpace: .initial, packetNumber: 7)
        ack.append(packetNumberSpace: .initial, packetNumber: 9)
        ack.append(packetNumberSpace: .initial, packetNumber: 10)
        ack.append(packetNumberSpace: .initial, packetNumber: 12)
        ack.append(packetNumberSpace: .initial, packetNumber: 13)
        ack.append(packetNumberSpace: .initial, packetNumber: 15)
        ack.append(packetNumberSpace: .initial, packetNumber: 16)
        ack.append(packetNumberSpace: .initial, packetNumber: 18)
        ack.append(packetNumberSpace: .initial, packetNumber: 19)
        ack.append(packetNumberSpace: .initial, packetNumber: 21)
        ack.append(packetNumberSpace: .initial, packetNumber: 22)
        ack.append(packetNumberSpace: .initial, packetNumber: 24)
        ack.append(packetNumberSpace: .initial, packetNumber: 25)
        ack.append(packetNumberSpace: .initial, packetNumber: 27)
        ack.append(packetNumberSpace: .initial, packetNumber: 28)
        ack.append(packetNumberSpace: .initial, packetNumber: 30)
        ack.append(packetNumberSpace: .initial, packetNumber: 31)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 11)
        ack.acknowledged(packetNumberSpace: .initial, between: 0, and: 1)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 10)
        ack.acknowledged(packetNumberSpace: .initial, between: 3, and: 3)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 10)
        ack.acknowledged(packetNumberSpace: .initial, between: 3, and: 4)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 9)
        ack.acknowledged(packetNumberSpace: .initial, between: 6, and: 7)
        ack.acknowledged(packetNumberSpace: .initial, between: 9, and: 10)
        ack.acknowledged(packetNumberSpace: .initial, between: 12, and: 13)
        ack.acknowledged(packetNumberSpace: .initial, between: 15, and: 16)
        ack.acknowledged(packetNumberSpace: .initial, between: 18, and: 19)
        ack.acknowledged(packetNumberSpace: .initial, between: 21, and: 22)
        ack.acknowledged(packetNumberSpace: .initial, between: 24, and: 25)
        ack.acknowledged(packetNumberSpace: .initial, between: 27, and: 28)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 1)
        ack.acknowledged(packetNumberSpace: .initial, between: 30, and: 31)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 0)
    }

    func testAckOfAckWithReorder() {
        for i in 10...20 {
            ack.append(
                packetNumberSpace: .applicationData,
                packetNumber: PacketNumber(
                    Int64(i)
                )
            )
        }
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 1)
        for i in 30...40 {
            ack.append(
                packetNumberSpace: .applicationData,
                packetNumber: PacketNumber(
                    Int64(i)
                )
            )
        }
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 2)
        for i in 25...28 {
            ack.append(
                packetNumberSpace: .applicationData,
                packetNumber: PacketNumber(
                    Int64(i)
                )
            )
        }
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 3)
        ack.acknowledged(packetNumberSpace: .applicationData, between: 10, and: 20)
        ack.acknowledged(packetNumberSpace: .applicationData, between: 30, and: 40)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 1)
        ack.acknowledged(packetNumberSpace: .applicationData, between: 25, and: 28)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 0)
    }

    func testAckProcessLargest() {
        let frame = FrameAck(
            packetNumberSpace: .initial,
            largest: 100,
            delay: 0,
            ranges: [FrameAckRange(gap: 0, range: 0)]
        )
        let blocks = Ack.blocks(frame: frame)
        XCTAssertEqual(blocks.count, 1)
        for block in blocks {
            XCTAssertEqual(block.start, 100)
            XCTAssertEqual(block.end, 100)
        }
    }

    func testAckProcessBlock1() {
        let frame = FrameAck(
            packetNumberSpace: .initial,
            largest: 10,
            delay: 0,
            ranges: [FrameAckRange(gap: 0, range: 10)]
        )

        let blocks = Ack.blocks(frame: frame)
        XCTAssertEqual(blocks.count, 1)
        for block in blocks {
            XCTAssertEqual(block.start, 0)
            XCTAssertEqual(block.end, 10)
        }
    }

    func testAckProcessGap1() {
        let frame = FrameAck(
            packetNumberSpace: .initial,
            largest: 7,
            delay: 0,
            ranges: [FrameAckRange(gap: 0, range: 2), FrameAckRange(gap: 0, range: 2)]
        )
        var blockNumber = 0

        for block in Ack.blocks(frame: frame) {
            if blockNumber == 0 {
                XCTAssertEqual(block.start, 5)
                XCTAssertEqual(block.end, 7)
            } else if blockNumber == 1 {
                XCTAssertEqual(block.start, 1)
                XCTAssertEqual(block.end, 3)
            } else {
                XCTAssertFalse(true)
            }
            blockNumber += 1
        }
    }
    func testAckSizeBlock0() {
        XCTAssertEqual(ack.size(for: .initial), 0)
    }

    func testAckSizeBlock1() {
        ack.append(packetNumberSpace: .initial, packetNumber: 0)
        XCTAssertEqual(ack.size(for: .initial), 6)
        ack.append(packetNumberSpace: .initial, packetNumber: 1)
        XCTAssertEqual(ack.size(for: .initial), 6)
    }

    func testAckSizeBlock2() {
        ack.append(packetNumberSpace: .initial, packetNumber: 0)
        ack.append(packetNumberSpace: .initial, packetNumber: 1)
        ack.append(packetNumberSpace: .initial, packetNumber: 3)
        ack.append(packetNumberSpace: .initial, packetNumber: 4)
        XCTAssertEqual(ack.size(for: .initial), 8)
    }

    func testAckSizeBlock5() {
        ack.append(packetNumberSpace: .initial, packetNumber: 100000)
        ack.append(packetNumberSpace: .initial, packetNumber: 100001)
        ack.append(packetNumberSpace: .initial, packetNumber: 100003)
        ack.append(packetNumberSpace: .initial, packetNumber: 100004)
        ack.append(packetNumberSpace: .initial, packetNumber: 100006)
        ack.append(packetNumberSpace: .initial, packetNumber: 100007)
        ack.append(packetNumberSpace: .initial, packetNumber: 100009)
        ack.append(packetNumberSpace: .initial, packetNumber: 100010)
        ack.append(packetNumberSpace: .initial, packetNumber: 100012)
        ack.append(packetNumberSpace: .initial, packetNumber: 100013)
        XCTAssertEqual(ack.size(for: .initial), 17)
    }

    func testAckSizeBlockWithECN() {
        ack.append(packetNumberSpace: .initial, packetNumber: 100000)
        ack.append(packetNumberSpace: .initial, packetNumber: 100001)
        ack.append(packetNumberSpace: .initial, packetNumber: 100003)
        ack.append(packetNumberSpace: .initial, packetNumber: 100004)
        ack.append(packetNumberSpace: .initial, packetNumber: 100006)
        ack.append(packetNumberSpace: .initial, packetNumber: 100007)
        ack.append(packetNumberSpace: .initial, packetNumber: 100009)
        ack.append(packetNumberSpace: .initial, packetNumber: 100010)
        ack.append(packetNumberSpace: .initial, packetNumber: 100012)
        ack.append(packetNumberSpace: .initial, packetNumber: 100013)
        let ecnCounter = ECNCounter(ect0: 64, ect1: 128, ce: 2)
        // size would be 17 without the ACK_ECN frame.
        XCTAssertEqual(ack.size(for: .initial, ecnCounter: ecnCounter), 22)
    }

    func testAckFlush() {
        ack.append(packetNumberSpace: .initial, packetNumber: 0)
        ack.append(packetNumberSpace: .initial, packetNumber: 1)
        ack.append(packetNumberSpace: .initial, packetNumber: 3)
        ack.append(packetNumberSpace: .initial, packetNumber: 4)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 2)
        ack.flush(for: .initial)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .initial), 0)
    }

    func testAckDelayMeasuredForEachFrame() {
        // A fixed delay size skips building the frame, and the frame carries the delay.
        ack.delaySize = 0
        var delay: UInt64?
        let captureDelay: (PacketNumberSpace, consuming QUICFrame, Bool) -> Void = { _, frame, _ in
            guard case .ack(let ackFrame) = frame else {
                XCTFail("Expected an ACK frame")
                return
            }
            delay = ackFrame.delay
        }
        let base = NetworkClock.Instant.testBase
        let exponent = ack.localDelayExponent

        ack.append(packetNumberSpace: .applicationData, packetNumber: 0, now: base)
        _ = ack.buildForTesting(
            for: .applicationData,
            setAckFrame: captureDelay,
            now: base.advanced(by: .milliseconds(10))
        )
        XCTAssertEqual(delay, UInt64(10_000) >> exponent)

        // The next frame must measure its delay from the receipt of the new largest
        // packet number, not reuse the delay of the previous frame.
        delay = nil
        ack.append(
            packetNumberSpace: .applicationData,
            packetNumber: 1,
            now: base.advanced(by: .milliseconds(20))
        )
        _ = ack.buildForTesting(
            for: .applicationData,
            setAckFrame: captureDelay,
            now: base.advanced(by: .milliseconds(21))
        )
        XCTAssertEqual(delay, UInt64(1_000) >> exponent)
    }

    func testAckBitstringBasic() {
        let frame1 = FrameAck(
            packetNumberSpace: .initial,
            largest: 10,
            delay: 0,
            ranges: [FrameAckRange(gap: 0, range: 10)]
        )
        let frame2 = FrameAck(
            packetNumberSpace: .initial,
            largest: 12,
            delay: 0,
            ranges: [FrameAckRange(gap: 0, range: 12)]
        )

        var bitstring1 = AckBitstring(frame: frame1, oldestPN: 0)
        var bitstring2 = AckBitstring(frame: frame2, oldestPN: 0)
        var numPackets = 0
        for packetNumber in bitstring1.xor(other: &bitstring2, firstPN: 0, lastPN: frame2.largest) {
            XCTAssert(packetNumber >= 11 && packetNumber <= 12)
            numPackets += 1
        }
        XCTAssertEqual(numPackets, 2)
    }

    func testAckBitstringExpansion() {
        let frame1 = FrameAck(
            packetNumberSpace: .initial,
            largest: 10000,
            delay: 0,
            ranges: [FrameAckRange(gap: 0, range: 10000)]
        )
        let frame2 = FrameAck(
            packetNumberSpace: .initial,
            largest: 10002,
            delay: 0,
            ranges: [FrameAckRange(gap: 0, range: 10002)]
        )

        var bitstring1 = AckBitstring(frame: frame1, oldestPN: 0)
        var bitstring2 = AckBitstring(frame: frame2, oldestPN: 0)
        var numPackets = 0
        for packetNumber in bitstring1.xor(other: &bitstring2, firstPN: 0, lastPN: frame2.largest) {
            XCTAssert(packetNumber >= 10000 && packetNumber <= 10002)
            numPackets += 1
        }
        XCTAssertEqual(numPackets, 2)
    }

    func testAckBitstringWordBoundary() {
        let frame1 = FrameAck(
            packetNumberSpace: .initial,
            largest: 63,
            delay: 0,
            ranges: [FrameAckRange(gap: 0, range: 63)]
        )
        let frame2 = FrameAck(
            packetNumberSpace: .initial,
            largest: 64,
            delay: 0,
            ranges: [FrameAckRange(gap: 0, range: 64)]
        )

        var bitstring1 = AckBitstring(frame: frame1, oldestPN: 0)
        var bitstring2 = AckBitstring(frame: frame2, oldestPN: 0)
        var numPackets = 0
        for packetNumber in bitstring1.xor(other: &bitstring2, firstPN: 0, lastPN: frame2.largest) {
            XCTAssert(packetNumber == 64)
            numPackets += 1
        }

        XCTAssertEqual(numPackets, 1)

    }

    func testAckBitstringSeparateWords() {
        let frame1 = FrameAck(
            packetNumberSpace: .initial,
            largest: 20,
            delay: 0,
            ranges: [FrameAckRange(gap: 0, range: 20)]
        )
        let frame2 = FrameAck(
            packetNumberSpace: .initial,
            largest: 100,
            delay: 0,
            ranges: [FrameAckRange(gap: 0, range: 100)]
        )

        var bitstring1 = AckBitstring(frame: frame1, oldestPN: 0)
        var bitstring2 = AckBitstring(frame: frame2, oldestPN: 0)
        var numPackets = 0
        for packetNumber in bitstring1.xor(other: &bitstring2, firstPN: 0, lastPN: frame2.largest) {
            XCTAssert(packetNumber > 20 && packetNumber <= 100)
            numPackets += 1
        }
        XCTAssertEqual(numPackets, 80)
    }

    func testAckBitstringTrimming() {
        let frame1 = FrameAck(
            packetNumberSpace: .initial,
            largest: 10000,
            delay: 0,
            ranges: [FrameAckRange(gap: 0, range: 10000)]
        )
        let frame2 = FrameAck(
            packetNumberSpace: .initial,
            largest: 10002,
            delay: 0,
            ranges: [FrameAckRange(gap: 0, range: 10002)]
        )

        var bitstring1 = AckBitstring(frame: frame1, oldestPN: 0)
        var bitstring2 = AckBitstring(frame: frame2, oldestPN: 0)
        var numPackets = 0
        for packetNumber in bitstring1.xor(other: &bitstring2, firstPN: 0, lastPN: frame2.largest) {
            XCTAssert(packetNumber >= 10000 && packetNumber <= 10002)
            numPackets += 1
        }
        XCTAssertEqual(numPackets, 2)
        // Bitstrings were trimmed at this point.  Check again.
        swap(&bitstring1, &bitstring2)
        let frame3 = FrameAck(
            packetNumberSpace: .initial,
            largest: 10004,
            delay: 0,
            ranges: [FrameAckRange(gap: 0, range: 10004)]
        )
        numPackets = 0
        for packetNumber in bitstring1.xor(
            other: &bitstring2,
            firstPN: 1024,
            lastPN: frame3.largest
        ) {
            XCTAssert(packetNumber >= 10000 && packetNumber <= 10004)
            numPackets += 1
        }

        XCTAssertEqual(numPackets, 2)
    }

    func testAckBitstringStress() {
        var oldestPN = PacketNumber(0)
        var bitstring1 = AckBitstring()
        var bitstring2 = AckBitstring()

        for packetNumber in stride(from: 1, through: 100_000, by: 2) {
            let frame = FrameAck(
                packetNumberSpace: .initial,
                largest: PacketNumber(Int64(packetNumber)),
                delay: 0,
                ranges: [FrameAckRange(gap: 0, range: PacketNumber(Int64(packetNumber)))]
            )
            bitstring2.reinit(frame: frame, oldestPN: oldestPN)
            var numPackets = 0
            for innerPacketNumber in bitstring1.xor(
                other: &bitstring2,
                firstPN: oldestPN,
                lastPN: frame.largest
            ) {
                XCTAssert(
                    innerPacketNumber >= PacketNumber(Int64(packetNumber - 1))
                        && innerPacketNumber < PacketNumber(Int64(packetNumber + 2))
                )
                numPackets += 1
            }

            XCTAssertEqual(numPackets, 2)
            swap(&bitstring1, &bitstring2)

            // Move oldestPN forward to emulate a real connection.
            if oldestPN == 0 && packetNumber > 1000 {
                oldestPN = 1000
            }
            if oldestPN == 1000 && packetNumber > 5000 {
                oldestPN = 5000
            }
            if oldestPN == 5000 && packetNumber > 10000 {
                oldestPN = 10000
            }
        }
    }

    // Initial values for ACK gen count
    func testAckGenCountInitial() {
        XCTAssertEqual(ack.getGenerationCount(for: .initial, now: .zero), 0)
        XCTAssertEqual(ack.getGenerationCount(for: .handshake, now: .zero), 0)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 0)
    }

    // ACK gen count is always 0 during the handshake
    func testAckGenCountHandshake() {
        ack.append(packetNumberSpace: .initial, packetNumber: 1)
        XCTAssertEqual(ack.getGenerationCount(for: .initial, now: .zero), 0)
        ack.append(packetNumberSpace: .initial, packetNumber: 2)
        XCTAssertEqual(ack.getGenerationCount(for: .initial, now: .zero), 0)
        XCTAssertEqual(ack.getGenerationCount(for: .handshake, now: .zero), 0)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 0)
    }

    func testAckGenCountTrivial() {
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 0)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 0)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 1)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 1)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 1)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 2)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 1)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 3)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 1)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 4)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 1)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 5)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 1)
    }

    // Tests the generation count with a single gap
    func testAckGenCountGap() {
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 0)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 0)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 1)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 1)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 1)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 2)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 1)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 4)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 2)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 5)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 2)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 6)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 2)
    }

    // Tests the generation count after adding another ACK block
    func testAckGenCountMultiGap() {
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 0)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 0)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 1)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 1)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 1)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 2)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 1)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 4)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 2)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 5)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 2)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 7)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 3)
    }

    // Tests the generation count after removing an ACK block
    func testAckGenCountGapRemoved() {
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 0)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 0)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 1)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 1)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 1)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 2)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 1)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 4)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 2)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 5)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 2)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 7)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 3)
        ack.acknowledged(packetNumberSpace: .applicationData, between: 0, and: 2)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 4)
    }

    // Tests the generation count after removing all ACK blocks
    func testAckGenCountEmptyBlock() {
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 0)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 0)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 1)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 1)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 1)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 2)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 1)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 4)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 2)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 5)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 2)
        ack.acknowledged(packetNumberSpace: .applicationData, between: 0, and: 2)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 3)
        ack.acknowledged(packetNumberSpace: .applicationData, between: 4, and: 5)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 4)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 7)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 5)
    }
    // Tests that we increment the generation count every 5ms
    func testAckGenCount5ms() {
        XCTAssertEqual(
            ack.getGenerationCount(for: .applicationData, now: NetworkClock.Instant(milliseconds: 5)),
            0
        )
        ack.append(packetNumberSpace: .applicationData, packetNumber: 0)
        XCTAssertEqual(
            ack.getGenerationCount(for: .applicationData, now: NetworkClock.Instant(milliseconds: 5)),
            1
        )
        ack.append(packetNumberSpace: .applicationData, packetNumber: 1)
        XCTAssertEqual(
            ack.getGenerationCount(for: .applicationData, now: NetworkClock.Instant(milliseconds: 5)),
            1
        )
        ack.append(packetNumberSpace: .applicationData, packetNumber: 2)
        XCTAssertEqual(
            ack.getGenerationCount(for: .applicationData, now: NetworkClock.Instant(milliseconds: 5)),
            1
        )
        ack.append(packetNumberSpace: .applicationData, packetNumber: 3)
        XCTAssertEqual(
            ack.getGenerationCount(for: .applicationData, now: NetworkClock.Instant(milliseconds: 10)),
            2
        )
        XCTAssertEqual(
            ack.getGenerationCount(for: .applicationData, now: NetworkClock.Instant(milliseconds: 13)),
            2
        )
        XCTAssertEqual(
            ack.getGenerationCount(for: .applicationData, now: NetworkClock.Instant(milliseconds: 20)),
            3
        )
    }

    // Tests that we increment the generation count when sending a CE marked ACK.
    func testAckGenCountCE() {
        ack.append(packetNumberSpace: .applicationData, packetNumber: 1)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 2)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 3)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 4)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 5)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 6)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 7)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 1)
        let ecnCounter = ECNCounter(ect0: 0, ect1: 0, ce: 1)
        let _ = ack.size(for: .applicationData, ecnCounter: ecnCounter)
        XCTAssertEqual(ack.getGenerationCount(for: .applicationData, now: .zero), 2)
    }

    #if NETWORK_PERF_TESTS
    func testAckBuildPerformance() {
        for pn in stride(from: 1, to: 1_000_000, by: 2) {
            ack.append(packetNumberSpace: .applicationData, packetNumber: PacketNumber(Int64(pn)))
        }
        var size: Int?
        measure {
            size = ack.buildForTesting(for: .applicationData, setAckFrame: setAckFrame)
        }
        XCTAssertEqual(size, 1_000_010)
    }
    #endif

    func testAckPingThresholdTriggered() {
        // Create blocks to exceed the ping threshold
        ack.append(packetNumberSpace: .applicationData, packetNumber: 0)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 2)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 4)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 6)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 8)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 10)

        // Verify we have more than 5 blocks
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 6)
        XCTAssertGreaterThan(
            ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData),
            Ack.pingThreshold
        )

        let pingExpectation = XCTestExpectation(description: "Wait for ping callback")
        var pingFrameRequested = false
        let testSetAckFrame: (PacketNumberSpace, consuming QUICFrame, Bool) -> Void = {
            _,
            _,
            shouldPing in
            pingFrameRequested = shouldPing
            pingExpectation.fulfill()
        }
        let _ = ack.assemble(
            for: .applicationData,
            isAckSet: false,
            setAckFrame: testSetAckFrame,
            ecnCounter: nil,
            now: .testBase
        )
        wait(for: [pingExpectation], timeout: 2.0)
        XCTAssertTrue(
            pingFrameRequested,
            "PING frame should be requested when block count exceeds ping threshold"
        )
    }

    func testAckPingThresholdNotTriggered() {
        // Do not exceed the ping threshold
        ack.append(packetNumberSpace: .applicationData, packetNumber: 0)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 1)  // No gap
        ack.append(packetNumberSpace: .applicationData, packetNumber: 3)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 5)
        ack.append(packetNumberSpace: .applicationData, packetNumber: 7)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 4)
        XCTAssertLessThanOrEqual(
            ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData),
            Ack.pingThreshold
        )

        // Since the ping threshold was not hit here pingFrameRequested should be false
        let pingExpectation = XCTestExpectation(description: "Wait for ping callback")
        var pingFrameRequested = false
        let testSetAckFrame: (PacketNumberSpace, consuming QUICFrame, Bool) -> Void = {
            _,
            _,
            shouldPing in
            pingFrameRequested = shouldPing
            pingExpectation.fulfill()
        }
        let _ = ack.assemble(
            for: .applicationData,
            isAckSet: false,
            setAckFrame: testSetAckFrame,
            ecnCounter: nil,
            now: .testBase
        )
        wait(for: [pingExpectation], timeout: 2.0)
        // Verify that a PING frame was NOT requested
        XCTAssertFalse(
            pingFrameRequested,
            "PING frame should NOT be requested when block count is at or below ping threshold"
        )
    }

    func testBitstringGrowth() {
        var bitstring = AckBitstring()
        XCTAssertTrue(bitstring.size == 64, "Bitstring should have an initial size of 64")
        // Exceed past 64 * 64
        bitstring.nset(start: 0, stop: 4480)
        // The count should now be doubled from the start
        XCTAssertTrue(bitstring.size == 128, "Bitstring should have an initial size of 128")
        // Exceed again past 128 * 64
        bitstring.nset(start: 0, stop: 13000)
        XCTAssertTrue(bitstring.size == 256, "Bitstring should have an initial size of 256")

        // This should not resize
        let maxStopWord = PacketNumber.max
        bitstring.nset(start: 0, stop: maxStopWord)
        XCTAssertTrue(bitstring.size == 256, "Bitstring should have an initial size of 256")
    }

    func testAckFrameWithManyRanges() {
        var ranges: [FrameAckRange] = []
        for i in 0..<100 {
            ranges.append(FrameAckRange(gap: 0, range: PacketNumber(Int64(i))))
        }
        let frame = FrameAck(
            packetNumberSpace: .initial,
            largest: 10,
            delay: 0,
            ranges: ranges
        )
        XCTAssertTrue(frame.ranges.count == 100)
    }

    func testAckBlockIterator() {
        let frame = FrameAck(
            packetNumberSpace: .initial,
            largest: 10,
            delay: 0,
            ranges: [
                FrameAckRange(gap: 0, range: 4),
                FrameAckRange(gap: 1, range: 2),
            ]
        )

        let seq = Ack.blocks(frame: frame)

        var emittedBlocks = 0
        for block in seq {
            if emittedBlocks == 0 {
                XCTAssertEqual(block.start, 6)
                XCTAssertEqual(block.end, 10)
            } else {
                XCTAssertEqual(block.start, 1)
                XCTAssertEqual(block.end, 3)
            }
            emittedBlocks += 1
        }
        XCTAssertEqual(emittedBlocks, 2)
    }

    func testAckBlocksOldestPacketNumberFilter() {
        let frame = FrameAck(
            packetNumberSpace: .initial,
            largest: 10,
            delay: 0,
            ranges: [
                FrameAckRange(gap: 0, range: 4),
                FrameAckRange(gap: 1, range: 2),
            ]
        )

        // The second block ends at 3, so an oldest packet number of 4 drops it.
        let blocks = Ack.blocks(frame: frame, oldestPacketNumber: 4)
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks.first?.start, 6)
        XCTAssertEqual(blocks.first?.end, 10)
    }

    func testAckBlockIteratorInvalidUnderflow() {
        // Generate a FrameAck with invalid gaps that could create underflow
        let frame = FrameAck(
            packetNumberSpace: .initial,
            largest: 0,
            delay: 0,
            ranges: [
                FrameAckRange(gap: 0, range: PacketNumber.max),
                FrameAckRange(gap: PacketNumber.max, range: 1),
            ]
        )

        let seq = Ack.blocks(frame: frame)

        var emittedBlocks = 0
        for _ in seq {
            emittedBlocks += 1
        }
        XCTAssertEqual(emittedBlocks, 0)
    }

    // Appending more than Ack.maxAckBlocks (256) separate blocks must cause the
    // oldest (lowest-PN) block to be dropped when the ACK is sized/assembled, and
    // the block count must converge to 256.
    func testAckMaxBlocksCap() {
        // PNs spaced by 2 leave a one-packet gap between each, so no two blocks
        // coalesce: 257 appends -> 257 separate blocks.
        for i in 0...256 {
            ack.append(packetNumberSpace: .applicationData, packetNumber: PacketNumber(Int64(i * 2)))
        }
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 257)

        // Sizing the ACK drives AckSpace.build(), which trims one block because the
        // count (257) exceeds Ack.maxAckBlocks.
        XCTAssertGreaterThan(ack.size(for: .applicationData), 0)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 256)

        // The dropped block must be the oldest one (the block covering PN 0).
        // Re-appending PN 0 proves it: if PN 0 is no longer covered the append
        // creates a fresh block (count -> 257); had any other block been dropped,
        // PN 0 would still be covered and the append would be a no-op duplicate.
        ack.append(packetNumberSpace: .applicationData, packetNumber: 0)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 257)
        // Clean up that probe block so the cap-stability check below starts at 256.
        ack.acknowledged(packetNumberSpace: .applicationData, between: 0, and: 0)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 256)

        // The cap is stable: 256 is not > Ack.maxAckBlocks, so a second sizing
        // removes nothing.
        XCTAssertGreaterThan(ack.size(for: .applicationData), 0)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 256)
    }

    // Exactly Ack.maxAckBlocks (256) blocks must not trigger trimming: the guard
    // is "> 256", not ">= 256".
    func testAckMaxBlocksBoundary() {
        for i in 0..<256 {
            ack.append(packetNumberSpace: .applicationData, packetNumber: PacketNumber(Int64(i * 2)))
        }
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 256)

        XCTAssertGreaterThan(ack.size(for: .applicationData), 0)
        XCTAssertEqual(ack.blocksForPacketNumberSpace(packetNumberSpace: .applicationData), 256)
    }

}

@available(Network 0.1.0, *)
private let connectedQUICTestClientLogPrefixer = LogPrefixer("[ConnectedQUICTestClient]")

@available(Network 0.1.0, *)
extension ShorthandFrameAck {
    /// The acknowledged packet numbers, highest block first.
    var blocks: [ClosedRange<Int64>] {
        Ack.blockSequence(shorthandFrame: self).map { $0.start.value...$0.end.value }
    }
}

/// A packet the client sent, decoded from the wire.
@available(Network 0.1.0, *)
struct TestClientSentPacket {
    var number: Int64
    /// The ECN codepoint the client set in the IP header.
    var ecn: IPProtocol.ECN
    var isAckEliciting: Bool
    /// The ACK frames in the packet. `FrameAck` is noncopyable, so it cannot be stored in an
    /// array; `ShorthandFrameAck` is a copyable snapshot of it.
    var acks: [ShorthandFrameAck]
}

/// A connected client QUIC connection that a test feeds 1-RTT packets as if they came from the
/// server, and whose sent packets the test decodes.
///
/// The connection is put in the connected state without a handshake. Both ends get 1-RTT keys
/// derived from fixed secrets: the connection holds one set, and `peerProtector` holds the
/// matching set, which seals the injected packets and opens the ones the client sends. The
/// connection switches to its 1-RTT keys when it receives its first 1-RTT packet, so it can only
/// send after that. Time is a mock clock that moves only when the test calls `advance(by:)`.
@available(Network 0.1.0, *)
final class ConnectedQUICTestClient {
    static let clientCID = QUICConnectionID([0xC0, 0xC1, 0xC2, 0xC3])!
    static let serverCID = QUICConnectionID([0x5E, 0x5F, 0x60, 0x61])!

    let connection: QUICConnection
    let pathID: MultiplexingPathIdentifier
    private let manual: ManualTimeContext
    /// Holds the connection and the datagram harness; nothing reads it, but it must stay alive.
    private let storage: TestNetworkProtocolStorage
    private let lower: DatagramLowerHarness<TestDatagramLinkageFamily>
    private var peerProtector: Protector
    /// The AEAD tag length of the 1-RTT keys both ends use.
    private let tagLength: UInt8

    /// `ecnEcho`, `ecnMarking` and `l4s` set up the path's ECN state. A connection set up without
    /// parameters leaves ECN off, so a test turns on what it needs here.
    init(ecnEcho: Bool = false, ecnMarking: Bool = false, l4s: Bool = false) {
        manual = ManualTimeContext("ConnectedQUICTestClient")
        manual.context.activate()
        connection = QUICConnection(context: manual.context)
        storage = TestNetworkProtocolStorage(context: manual.context)
        peerProtector = Protector(
            isClient: false,
            destinationCID: Self.serverCID,
            logPrefixer: connectedQUICTestClientLogPrefixer
        )
        let serverSecret = SymmetricKey(size: .bits256)
        let clientSecret = SymmetricKey(size: .bits256)
        func installKeys(_ protector: inout Protector, write: SymmetricKey, read: SymmetricKey) {
            protector.keyUpdate(for: .application, cipherSuite: .aesGCM128SHA256, secret: write, isWrite: true)
            protector.keyUpdate(for: .application, cipherSuite: .aesGCM128SHA256, secret: read, isWrite: false)
        }
        installKeys(&peerProtector, write: serverSecret, read: clientSecret)
        tagLength = peerProtector.getTagSize(for: .phase0)

        let attached = connection.attachTestDatagramPath(
            storage: storage,
            dcid: Self.serverCID,
            scid: Self.clientCID,
            logPrefixer: connectedQUICTestClientLogPrefixer
        ) { path in
            if ecnEcho || ecnMarking {
                let ecn = ECN(
                    echoEnabled: ecnEcho,
                    markingEnabled: ecnMarking,
                    l4sEnabled: l4s,
                    logPrefixer: connectedQUICTestClientLogPrefixer
                )
                path.ecnState = ECNPathState(ecn: ecn)
            }
        }
        lower = attached.lower
        pathID = attached.pathID
        connection.moveToConnectedFromExternalTest()
        connection.localCIDLength = Self.clientCID.length
        installKeys(&connection.protector, write: clientSecret, read: serverSecret)
    }

    func tearDown() {
        connection.currentPathID = nil
        connection.destroyFromExternalTest()
    }

    /// Moves the mock clock forward, firing any timer that falls due, such as the delayed ACK timer.
    func advance(by duration: NetworkDuration) {
        manual.scheduler.advanceTime(by: duration)
        manual.run()
    }

    /// Runs `body` as an external call into the connection, then runs the work it queued.
    private func runOnConnection<R>(_ body: (inout NetworkContext.EventContext) -> R) {
        _ = connection.fromExternal { eventContext in body(&eventContext) }
        manual.run()
    }

    /// The offset of the Packet Number field in a short header packet. RFC 9001 Section 5.4.2:
    /// "the packet number offset of a short header packet can be calculated as:
    /// pn_offset = 1 + len(connection_id)".
    private static func packetNumberOffset(destination: QUICConnectionID) -> Int {
        1 + destination.length
    }

    // MARK: Packets from the server

    /// A packet payload holding one PING frame. Ack-eliciting.
    static let ping: [UInt8] = [UInt8(FrameType.pingCode)]
    /// A packet payload holding one PADDING frame. Not ack-eliciting.
    static let padding: [UInt8] = [UInt8(FrameType.paddingCode)]

    /// Delivers a datagram holding a 1-RTT packet with the given number and frames, and the given IP
    /// ECN codepoint.
    func receive(_ number: Int64, _ frames: [UInt8] = ping, ecn: IPProtocol.ECN = .nonECT) {
        let pathID = self.pathID
        connection.accessReceivedDatagrams(path: pathID) { datagrams in
            var datagram = sealedServerPacket(number: number, frames: frames)
            datagram.ecnFlag = ecn
            datagrams.add(frame: datagram)
        }
        runOnConnection { connection.serviceReceivedDatagrams(path: pathID, in: &$0) }
    }

    /// A short header packet sealed with the server's keys. The packet number is always written
    /// in 4 bytes, so the client decodes it correctly however far it is from the largest number
    /// the client has received; tests deliver packets out of order.
    private func sealedServerPacket(number: Int64, frames: [UInt8]) -> Frame {
        let packetNumberSize = EncodedPacketNumber.Size.fourBytes
        let length =
            Self.packetNumberOffset(destination: Self.clientCID) + packetNumberSize.rawValue + frames.count
            + Int(tagLength)
        var frame = Frame(copyBuffer: [UInt8](repeating: 0, count: length))
        var packet = Packet(
            number: PacketNumber(number),
            lastAcked: .none,
            keyState: .phase0,
            destinationConnectionID: Self.clientCID
        )
        packet.overrideSentNumberSize = packetNumberSize
        packet.tagLength = tagLength
        do {
            var payloadLengthOffset: Int?
            var truncatedPacketNumberLength = 0
            try packet.writeHeader(
                into: &frame,
                lastAcked: .none,
                payloadLengthOffset: &payloadLengthOffset,
                truncatedPacketNumberLength: &truncatedPacketNumberLength
            )
            let written = Serializer.serialize(&frame, claim: false) { write throws(SerializationError) in
                try write.buffer(frames)
            }
            XCTAssertTrue(written.isValid, "Unable to write the frames of server packet \(number)")
            _ = frame.unclaim(fromStart: Int(packet.headerLength) + Int(packet.packetNumberLength))
            packet.payloadLength = UInt16(frame.unclaimedLength) - packet.headerLength
            try peerProtector.seal(&packet, frame: &frame)
        } catch {
            XCTFail("Unable to seal server packet \(number): \(error)")
        }
        return frame
    }

    // MARK: Packets from the client

    /// Queues a PING and sends it, as an application write would make the client send a packet.
    func sendPing() {
        connection.withPendingItems(for: .applicationData) { $0.ping = true }
        runOnConnection { connection.sendFrames(in: &$0) }
    }

    /// Removes the datagrams the client has sent since the last call and returns them decoded,
    /// in the order they were sent.
    func takeSentPackets(file: StaticString = #filePath, line: UInt = #line) -> [TestClientSentPacket] {
        var packets: [TestClientSentPacket] = []
        while var frame = lower.pendingOutboundPackets.popFirst() {
            defer { frame.finalize(success: true) }
            let ecn = frame.ecnFlag
            guard let number = openClientPacket(&frame, file: file, line: line) else { continue }
            let decoded = Self.decodeFrames(&frame)
            packets.append(
                TestClientSentPacket(
                    number: number,
                    ecn: ecn,
                    isAckEliciting: decoded.isAckEliciting,
                    acks: decoded.acks
                )
            )
        }
        return packets
    }

    /// Removes the datagrams the client has sent since the last call and returns the ACK frames
    /// in them, in the order they were sent. A packet with no ACK frame adds nothing.
    func takeSentAcks(file: StaticString = #filePath, line: UInt = #line) -> [ShorthandFrameAck] {
        takeSentPackets(file: file, line: line).flatMap(\.acks)
    }

    /// Decrypts, in place, a datagram the client sent and returns its packet number. On return,
    /// `frame` holds only the packet's frames.
    ///
    /// The packet number read from the header is the full number: the server never ACKs, so the
    /// client encodes each packet number in enough bytes to hold all of it.
    private func openClientPacket(_ frame: inout Frame, file: StaticString, line: UInt) -> Int64? {
        var packet = Packet(
            destinationConnectionID: Self.serverCID,
            headerLength: UInt16(Self.packetNumberOffset(destination: Self.serverCID)),
            spin: false
        )
        packet.payloadLength = UInt16(frame.unclaimedLength) - packet.headerLength
        packet.tagLength = tagLength
        do {
            try peerProtector.openHeader(&packet, frame: &frame)
            var number = PacketNumber.none
            var packetNumberLength: UInt8 = 0
            let read = Deserializer.deserialize(&frame, claim: false) { read throws(DeserializationError) in
                var firstByte: UInt8 = 0
                try read.uint8(&firstByte)
                // RFC 9000 Section 17.3.1: "The least significant two bits (those with a mask of
                // 0x03) of byte 0 contain the length of the Packet Number field, encoded as an
                // unsigned two-bit integer that is one less than the length of the Packet Number
                // field in bytes."
                packetNumberLength = (firstByte & 0x03) + 1
                try read.skip(Int(packet.headerLength) - 1)
                try read.packetNumber(&number, pnSize: packetNumberLength)
            }
            guard read.isValid else {
                XCTFail("Unable to read the header of a packet the client sent", file: file, line: line)
                return nil
            }
            packet.number = number
            packet.packetNumberLength = packetNumberLength
            try peerProtector.open(&packet, frame: &frame)
        } catch {
            XCTFail("Unable to open a packet the client sent: \(error)", file: file, line: line)
            return nil
        }
        _ = frame.claim(
            fromStart: Int(packet.headerLength) + Int(packet.packetNumberLength),
            fromEnd: Int(packet.tagLength)
        )
        return packet.number.value
    }

    /// Decodes the PADDING, PING and ACK frames in a packet's payload. Other frames need a
    /// connection to parse, so decoding stops at the first one, and the frames after it do not
    /// count towards `isAckEliciting`.
    private static func decodeFrames(_ frame: inout Frame) -> (acks: [ShorthandFrameAck], isAckEliciting: Bool) {
        var acks: [ShorthandFrameAck] = []
        var isAckEliciting = false
        while frame.unclaimedLength > 0 {
            var rawType: UInt64 = 0
            let read = Deserializer.deserialize(&frame, claim: false) { read throws(DeserializationError) in
                try read.vle(&rawType)
            }
            guard read.isValid, let type = FrameType(rawValue: rawType) else {
                XCTFail("The client sent a frame of unknown type \(rawType)")
                break
            }
            isAckEliciting = isAckEliciting || type.traits.isAckEliciting
            do {
                switch type {
                case .padding:
                    _ = try FramePadding(frame: &frame, packetNumberSpace: .applicationData)
                case .ping:
                    _ = try FramePing(frame: &frame, packetNumberSpace: .applicationData)
                case .ack, .ackECN:
                    let ack = try FrameAck(frame: &frame, packetNumberSpace: .applicationData)
                    acks.append(ShorthandFrameAck(outgoing: true, frame: ack))
                default:
                    return (acks, isAckEliciting)
                }
            } catch {
                XCTFail("Unable to decode a \(type) frame the client sent: \(error)")
                break
            }
        }
        return (acks, isAckEliciting)
    }
}

// MARK: ACKs sent by a connection

// Tests of when a connected client sends ACKs for the 1-RTT packets it receives. The server's
// application packets start at 0 with a PING, and most tests have the server send a packet
// every 10 ms.
@available(Network 0.1.0, *)
final class ConnectionAckTests: XCTestCase {
    private var client: ConnectedQUICTestClient!

    /// The ACK Delay field of an ACK sent when the 25 ms delayed ACK timer fires: 25000 µs scaled
    /// by the default ack_delay_exponent of 3.
    private static let timerAckDelay = UInt64(25_000 >> 3)

    override func setUp() {
        super.setUp()
        client = ConnectedQUICTestClient()
    }

    override func tearDown() {
        client.tearDown()
        client = nil
        super.tearDown()
    }

    private func expectNoAck(_ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(
            client.takeSentAcks(file: file, line: line).map(\.blocks),
            [],
            "No ACK expected \(what)",
            file: file,
            line: line
        )
    }

    /// Checks that the client has sent exactly one ACK since the last check, acknowledging `blocks`
    /// (highest first), and returns it.
    @discardableResult
    private func expectAck(
        _ blocks: [ClosedRange<Int64>],
        _ what: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> ShorthandFrameAck? {
        let acks = client.takeSentAcks(file: file, line: line)
        XCTAssertEqual(acks.count, 1, "Expected one ACK \(what), got \(acks)", file: file, line: line)
        guard let ack = acks.first else { return nil }
        XCTAssertEqual(ack.largest.value, blocks[0].upperBound, "Largest acknowledged \(what)", file: file, line: line)
        XCTAssertEqual(ack.blocks, blocks, "ACK ranges \(what)", file: file, line: line)
        return ack
    }

    /// Receives packet 0, a PING, and checks that the client ACKs it only when the 25 ms delayed
    /// ACK timer fires.
    private func receiveFirstPacketAndDelayedAck(file: StaticString = #filePath, line: UInt = #line) {
        client.receive(0)
        expectNoAck("before the delayed ACK timer fires", file: file, line: line)
        client.advance(by: .milliseconds(25))
        let ack = expectAck([0...0], "for packet 0", file: file, line: line)
        XCTAssertEqual(ack?.delay, Self.timerAckDelay, file: file, line: line)
    }

    /// The time before a packet that starts a new ACK decision: the first of a pair, or a packet
    /// expected to wait for the delayed ACK timer. It is 20 ms rather than the usual 10 ms, so that
    /// the delayed ACK timer armed by the first packet of the previous pair has fired: sending an
    /// ACK does not cancel that timer, and it would otherwise ACK this packet early.
    private static let newDecisionGap: NetworkDuration = .milliseconds(20)

    /// Receives two ack-eliciting packets 10 ms apart and checks that the client ACKs them as soon
    /// as the second arrives.
    private func receivePairAndExpectAck(
        _ first: Int64,
        _ second: Int64,
        acking blocks: [ClosedRange<Int64>],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        client.advance(by: Self.newDecisionGap)
        client.receive(first)
        expectNoAck("after packet \(first) alone", file: file, line: line)
        client.advance(by: .milliseconds(10))
        client.receive(second)
        let ack = expectAck(blocks, "as soon as packet \(second) arrives", file: file, line: line)
        XCTAssertEqual(ack?.delay, 0, "The ACK goes out when the largest packet arrives", file: file, line: line)
    }

    // After packet 0 is ACKed, packet 1 arrives alone. The client ACKs it when the 25 ms delayed
    // ACK timer fires and not 1 ms before, and the ACK reports the 25 ms in its ACK Delay field.
    func testSingleAckElicitingPacketIsAckedAfterMaxAckDelay() {
        XCTAssertEqual(client.connection.ack.maxDelay, .milliseconds(25))
        receiveFirstPacketAndDelayedAck()

        client.advance(by: .milliseconds(10))
        client.receive(1)
        client.advance(by: .milliseconds(24))
        expectNoAck("1 ms before the delayed ACK timer fires")
        client.advance(by: .milliseconds(1))
        let ack = expectAck([0...1], "when the delayed ACK timer fires")
        XCTAssertEqual(ack?.delay, Self.timerAckDelay)
    }

    // After the first packet, the client ACKs every second ack-eliciting packet as soon as it
    // arrives. A PADDING-only packet in between is not ack-eliciting and does not count towards
    // the two, so the ACK after it waits for two more PING packets.
    func testAckEverySecondAckElicitingPacket() {
        receiveFirstPacketAndDelayedAck()
        receivePairAndExpectAck(1, 2, acking: [0...2])
        receivePairAndExpectAck(3, 4, acking: [0...4])
        receivePairAndExpectAck(5, 6, acking: [0...6])

        client.advance(by: .milliseconds(10))
        client.receive(7, ConnectedQUICTestClient.padding)
        expectNoAck("for a PADDING-only packet")
        receivePairAndExpectAck(8, 9, acking: [0...9])
    }

    // Five PADDING-only packets arrive, two of them out of order (6 before 5). None of them is
    // ack-eliciting, so none of them makes the client send an ACK, immediately or from the timer.
    // The next two PING packets are then ACKed together, and the ACK covers all of them.
    func testNonAckElicitingPacketsAreNotAcked() {
        receiveFirstPacketAndDelayedAck()
        receivePairAndExpectAck(1, 2, acking: [0...2])

        for number: Int64 in [3, 4, 6, 5, 7] {
            client.advance(by: .milliseconds(10))
            client.receive(number, ConnectedQUICTestClient.padding)
            expectNoAck("for PADDING-only packet \(number)")
        }
        client.advance(by: .milliseconds(25))
        expectNoAck("from the delayed ACK timer, since only PADDING-only packets are unacknowledged")
        receivePairAndExpectAck(8, 9, acking: [0...9])
    }

    // Five PADDING-only packets arrive marked CE, two of them out of order (6 before 5), and do
    // not make the client send an ACK. The ACK that the next two PING packets bring reports the
    // five CE marks.
    //
    // A CE mark makes the client ACK an ack-eliciting packet at once, but these packets are not
    // ack-eliciting.
    func testCEMarkedNonAckElicitingPacketsAreNotAcked() {
        client.tearDown()
        client = ConnectedQUICTestClient(ecnEcho: true)

        receiveFirstPacketAndDelayedAck()
        client.advance(by: .milliseconds(10))
        client.receive(1)
        client.advance(by: .milliseconds(10))
        client.receive(2)
        let ackBeforeMarks = expectAck([0...2], "for packets 1 and 2")
        XCTAssertNil(ackBeforeMarks?.ecnCounter, "No packet has arrived with an ECN mark yet, so this is a plain ACK")

        for number: Int64 in [3, 4, 6, 5, 7] {
            client.advance(by: .milliseconds(10))
            client.receive(number, ConnectedQUICTestClient.padding, ecn: .ce)
            expectNoAck("for CE-marked PADDING-only packet \(number)")
        }
        client.advance(by: .milliseconds(10))
        client.receive(8)
        expectNoAck("after PING packet 8 alone")
        client.advance(by: .milliseconds(10))
        client.receive(9)
        let ack = expectAck([0...9], "as soon as packet 9 arrives")
        XCTAssertEqual(ack?.ecnCounter?.ect0, 0)
        XCTAssertEqual(ack?.ecnCounter?.ect1, 0)
        XCTAssertEqual(ack?.ecnCounter?.ce, 5)
    }

    // The client only receives. Through a long run of PING packets, with single PADDING-only
    // packets and an out-of-order PADDING-only packet in between, the client keeps ACKing every
    // second ack-eliciting packet. A single PING packet (7, and 23 at the end) is never ACKed at
    // once: the client having nothing of its own to send must not make it ACK immediately.
    func testReceiveOnlyClientKeepsAckingEverySecondPacket() {
        receiveFirstPacketAndDelayedAck()
        receivePairAndExpectAck(1, 2, acking: [0...2])
        receivePairAndExpectAck(3, 4, acking: [0...4])
        receivePairAndExpectAck(5, 6, acking: [0...6])

        client.advance(by: Self.newDecisionGap)
        client.receive(7)
        expectNoAck("after packet 7 alone")
        client.advance(by: .milliseconds(25))
        let timerAck = expectAck([0...7], "when the delayed ACK timer fires")
        XCTAssertEqual(timerAck?.delay, Self.timerAckDelay)

        for number: Int64 in [8, 9, 11, 10, 12] {
            client.advance(by: .milliseconds(10))
            client.receive(number, ConnectedQUICTestClient.padding)
            expectNoAck("for PADDING-only packet \(number)")
        }
        receivePairAndExpectAck(13, 14, acking: [0...14])
        for (padding, first, second): (Int64, Int64, Int64) in [(15, 16, 17), (18, 19, 20)] {
            client.advance(by: .milliseconds(10))
            client.receive(padding, ConnectedQUICTestClient.padding)
            expectNoAck("for PADDING-only packet \(padding)")
            receivePairAndExpectAck(first, second, acking: [0...second])
        }
        receivePairAndExpectAck(21, 22, acking: [0...22])
        receivePairAndExpectAck(23, 24, acking: [0...24])
    }

    // The server numbers all its packets from one counter, so its first 1-RTT packet is number 5.
    // The client ACKs exactly the packets it received, starting at 5, and otherwise follows its
    // usual policy: the first packet waits for the delayed ACK timer, then every second
    // ack-eliciting packet is ACKed at once.
    //
    // Swift does not treat packets 0 to 4, which it never received, as a gap: no ack-eliciting
    // packet below 5 has arrived, and RFC 9000 Section 13.2.1 only asks for an immediate ACK when
    // a packet is missing between two ack-eliciting packets.
    func testPeerUsingOnePacketNumberCounterForAllSpaces() {
        client.receive(5)
        expectNoAck("before the delayed ACK timer fires")
        client.advance(by: .milliseconds(25))
        expectAck([5...5], "for packet 5")

        receivePairAndExpectAck(6, 7, acking: [5...7])
        receivePairAndExpectAck(8, 9, acking: [5...9])
        receivePairAndExpectAck(10, 11, acking: [5...11])
        client.advance(by: Self.newDecisionGap)
        client.receive(12)
        client.advance(by: .milliseconds(25))
        let timerAck = expectAck([5...12], "when the delayed ACK timer fires")
        XCTAssertEqual(timerAck?.delay, Self.timerAckDelay)

        client.advance(by: .milliseconds(10))
        client.receive(13, ConnectedQUICTestClient.padding)
        expectNoAck("for a PADDING-only packet")
        receivePairAndExpectAck(14, 15, acking: [5...15])
    }

    /// Receives `numbers` 10 ms apart and checks that each one is ACKed as soon as it arrives.
    private func receiveEachAndExpectImmediateAck(
        _ numbers: [Int64],
        acking blocks: (Int64) -> [ClosedRange<Int64>],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for number in numbers {
            client.advance(by: .milliseconds(10))
            client.receive(number)
            expectAck(blocks(number), "as soon as packet \(number) arrives", file: file, line: line)
        }
    }

    // Packet 8 is missing when packet 9 arrives. A packet that leaves a gap below it is ACKed at
    // once (RFC 9000 Section 13.2.1), and so are the next 7 ack-eliciting packets (10 to 16); after
    // that the client is back to ACKing every second packet. When packet 8 then arrives late, it
    // is below the largest packet received, so it is ACKed at once, as are the next 7 (19 to 25).
    func testGapMakesClientAckTheNextEightPacketsImmediately() {
        XCTAssertEqual(Ack.immediateAcks, 8)
        receiveFirstPacketAndDelayedAck()
        receivePairAndExpectAck(1, 2, acking: [0...2])
        receivePairAndExpectAck(3, 4, acking: [0...4])
        receivePairAndExpectAck(5, 6, acking: [0...6])

        client.advance(by: Self.newDecisionGap)
        client.receive(7)
        expectNoAck("after packet 7 alone")
        client.advance(by: .milliseconds(10))
        client.receive(9)
        expectAck([9...9, 0...7], "as soon as packet 9 leaves packet 8 missing")
        receiveEachAndExpectImmediateAck(Array(10...16)) { [9...$0, 0...7] }
        receivePairAndExpectAck(17, 18, acking: [9...18, 0...7])

        client.advance(by: .milliseconds(10))
        client.receive(8)
        expectAck([0...18], "as soon as packet 8 arrives late")
        receiveEachAndExpectImmediateAck(Array(19...25)) { [0...$0] }
        receivePairAndExpectAck(26, 27, acking: [0...27])
    }

    // Packet 9 is PADDING only and leaves packet 8 missing. It is not ack-eliciting, so it is not
    // ACKed. Packet 10 is the first ack-eliciting packet above the gap, so it is ACKed at once,
    // as are the next 7 ack-eliciting packets, which include a duplicate of packet 11. Packet 8
    // then arrives late and starts another run of 8 immediate ACKs. The server's packets here are
    // 0.1 ms apart, so the delayed ACK timer never fires.
    func testNonAckElicitingPacketLeavingGapIsNotAckedImmediately() {
        receiveFirstPacketAndDelayedAck()
        for (first, second): (Int64, Int64) in [(1, 2), (3, 4), (5, 6)] {
            client.advance(by: .microseconds(100))
            client.receive(first)
            expectNoAck("after packet \(first) alone")
            client.advance(by: .microseconds(100))
            client.receive(second)
            expectAck([0...second], "as soon as packet \(second) arrives")
        }

        client.advance(by: .microseconds(100))
        client.receive(7)
        expectNoAck("after packet 7 alone")
        client.advance(by: .microseconds(100))
        client.receive(9, ConnectedQUICTestClient.padding)
        expectNoAck("for PADDING-only packet 9, even though it leaves packet 8 missing")
        client.advance(by: .microseconds(100))
        client.receive(10)
        expectAck([9...10, 0...7], "as soon as packet 10 arrives above the gap")

        client.advance(by: .milliseconds(10))
        client.receive(11)
        expectAck([9...11, 0...7], "for packet 11, the first of the next 7")
        client.advance(by: .microseconds(100))
        client.receive(11)
        expectAck([9...11, 0...7], "for the duplicate of packet 11")
        for number: Int64 in 12...16 {
            client.advance(by: .microseconds(100))
            client.receive(number)
            expectAck([9...number, 0...7], "as soon as packet \(number) arrives")
        }
        client.advance(by: .microseconds(100))
        client.receive(17)
        expectNoAck("after packet 17 alone, once the 8 immediate ACKs are used up")
        client.advance(by: .microseconds(100))
        client.receive(18)
        expectAck([9...18, 0...7], "as soon as packet 18 arrives")

        client.advance(by: .microseconds(100))
        client.receive(8)
        expectAck([0...18], "as soon as packet 8 arrives late")
        client.advance(by: .milliseconds(10))
        client.receive(19)
        expectAck([0...19], "as soon as packet 19 arrives")
        for number: Int64 in 20...25 {
            client.advance(by: .microseconds(100))
            client.receive(number)
            expectAck([0...number], "as soon as packet \(number) arrives")
        }
        client.advance(by: .microseconds(100))
        client.receive(26)
        expectNoAck("after packet 26 alone")
        client.advance(by: .microseconds(100))
        client.receive(27)
        expectAck([0...27], "as soon as packet 27 arrives")
    }

    // With a large bandwidth-delay product the client thins its ACKs: once it has ACKed, it holds
    // further ACKs until half a smoothed RTT (10 ms here) has passed, so the three packets that
    // arrive 1 ms after an ACK and the one 10 ms after it are ACKed together. After 5 seconds of
    // silence the bandwidth-delay product measured over the next RTT is small, and the client is
    // back to ACKing every second packet.
    //
    // `Ack.processPending` thins only when the measured bandwidth-delay product is above half the
    // initial stream receive space (1 MB here), and the connection's receive window has grown above
    // twice the initial connection receive space (4 MB). The test sets the bandwidth-delay product
    // to 2 MB and grows the receive window by 4 MB, to 6 MB, directly rather than by sending data.
    func testLargeBandwidthDelayProductThinsAcks() {
        let smoothedRTT: NetworkDuration = .milliseconds(20)
        let largeBDP = 2 * FlowControlGlobals.shared.initialStreamReceiveSpace
        let initialReceiveWindow = FlowControlGlobals.shared.initialConnectionReceiveSpace
        client.connection.updateMaximumUnreadInboundBytesAllowed(increment: UInt64(2 * initialReceiveWindow))
        XCTAssertGreaterThan(
            Int(client.connection.flowControlState.maximumUnreadInboundBytesAllowed),
            2 * initialReceiveWindow
        )
        client.connection.testPath(client.pathID) { (path: inout QUICPath) in
            path.rtt.smoothedRTT = smoothedRTT
            path.bdp.currentBDP = largeBDP
        }

        client.receive(0)
        client.receive(1)
        expectAck([0...1], "for packets 0 and 1, the first ACK, which nothing holds back")

        client.advance(by: .milliseconds(1))
        for number: Int64 in 2...4 {
            client.receive(number)
            expectNoAck("for packet \(number), less than half an RTT after the last ACK")
        }
        client.advance(by: .milliseconds(9))
        client.receive(5)
        expectAck([0...5], "for packet 5, half an RTT after the last ACK")

        client.advance(by: .seconds(5))
        client.receive(6)
        expectNoAck("after packet 6 alone")
        client.connection.testPath(client.pathID) { (path: inout QUICPath) in
            XCTAssertLessThan(path.bdp.currentBDP, largeBDP / 2, "The silence should have reset the measurement")
        }
        client.advance(by: .milliseconds(1))
        client.receive(7)
        expectAck([0...7], "for packet 7, the second packet since the last ACK")
    }

    // With the same large bandwidth-delay product, but a receive window still at its initial size,
    // the client does not thin its ACKs, even though the peer's MAX_DATA of 16 MB leaves it a large
    // send allowance. It ACKs every second packet: packet 3 is ACKed 1 ms after the ACK of packet 1.
    func testLargeSendAllowanceAloneDoesNotThinAcks() {
        let largeBDP = 2 * FlowControlGlobals.shared.initialStreamReceiveSpace
        client.connection.flowControlState.initializeMaxDataValues(
            remoteMaxData: UInt64(4 * largeBDP),
            localMaxData: UInt64(4 * largeBDP)
        )
        XCTAssertGreaterThan(
            Int(client.connection.flowControlState.remainingOutboundBytesAllowed),
            2 * FlowControlGlobals.shared.initialConnectionReceiveSpace
        )
        XCTAssertEqual(
            Int(client.connection.flowControlState.maximumUnreadInboundBytesAllowed),
            FlowControlGlobals.shared.initialConnectionReceiveSpace
        )
        client.connection.testPath(client.pathID) { (path: inout QUICPath) in
            path.rtt.smoothedRTT = .milliseconds(20)
            path.bdp.currentBDP = largeBDP
        }

        client.receive(0)
        client.receive(1)
        expectAck([0...1], "for packets 0 and 1")

        client.advance(by: .milliseconds(1))
        client.receive(2)
        expectNoAck("after packet 2 alone")
        client.receive(3)
        expectAck([0...3], "for packet 3, the second packet since the last ACK")
    }
}

#endif
