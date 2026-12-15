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

@available(Network 0.1.0, *)
final class CubicTests: XCTestCase {

    var rtt: RTT!
    let mss = Constants.initialMSS
    var cubic: Cubic!
    var state = CongestionControlState()
    // These tests drive the algorithm directly, with no path to pace.
    var noPacer = Pacer()
    var pacer: Pacer = Pacer(enabled: true)
    let defaultCongestionWindow = UInt64(12000)

    override func setUp() {
        let logPrefixer = LogPrefixer("[CubicTests]")
        state = CongestionControlState()
        cubic = Cubic(state: &state, pacer: &pacer, mss: mss, logPrefixer: logPrefixer)
        rtt = RTT(logPrefixer: logPrefixer)
    }

    func testCubicMSS() {
        // Test MSS > congestion window
        XCTAssertEqual(state.availableCongestionWindow, defaultCongestionWindow)
        cubic.mssChanged(state: &state, mss: 65000)
        XCTAssertEqual(state.availableCongestionWindow, 65000)
        cubic.reset(state: &state, mss: Constants.initialMSS)
        // Test MSS < congestion window
        XCTAssertEqual(state.availableCongestionWindow, defaultCongestionWindow)
        cubic.mssChanged(state: &state, mss: 10)
        XCTAssertEqual(state.availableCongestionWindow, defaultCongestionWindow)
        cubic.reset(state: &state, mss: Constants.initialMSS)
    }

    func testCubicReset() {
        XCTAssertEqual(state.availableCongestionWindow, defaultCongestionWindow)
        let time = NetworkClock.Instant.testBase
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.ackBegin(state: &state)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.ackEnd(state: &state, rtt: rtt, pacer: &noPacer, mss: mss, packetsLost: false, now: time)
        XCTAssertEqual(state.availableCongestionWindow, 13000)
        cubic.reset(state: &state, mss: Constants.initialMSS)
        XCTAssertEqual(state.availableCongestionWindow, defaultCongestionWindow)
    }

    func testCubicLostPackets() {
        XCTAssertEqual(state.availableCongestionWindow, defaultCongestionWindow)
        // "Send" some packets and declare them lost
        let time = NetworkClock.Instant.testBase
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetLost(
            state: &state,
            bytesLost: 1000,
            largestLostSentTime: time,
            mss: mss,
            smoothedRTT: .microseconds(0),
            now: time
        )
        XCTAssertEqual(state.availableCongestionWindow, 8400)
        // See if we can send another packet
        XCTAssertTrue(cubic.canSend(state: state, packetLength: 1000))
    }

    func testCubicSlowStart() {
        rtt.smoothedRTT = .microseconds(0)
        // "Send" some packets and declare one of them lost
        var time = NetworkClock.Instant.testBase
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.ackBegin(state: &state)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.ackEnd(state: &state, rtt: rtt, pacer: &noPacer, mss: mss, packetsLost: false, now: time)
        cubic.packetLost(
            state: &state,
            bytesLost: 1000,
            largestLostSentTime: time,
            mss: mss,
            smoothedRTT: .microseconds(0),
            now: time
        )
        XCTAssertEqual(state.availableCongestionWindow, 11900)
        // Make sure that another successful packet doesn't cause us to continue slow start
        time = NetworkClock.Instant.testBase.advanced(by: .microseconds(100))
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.ackBegin(state: &state)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.ackEnd(state: &state, rtt: rtt, pacer: &noPacer, mss: mss, packetsLost: false, now: time)
        XCTAssertEqual(state.availableCongestionWindow, 11953)
    }

    func testCubicECN() {
        rtt.smoothedRTT = .microseconds(0)
        XCTAssertEqual(state.availableCongestionWindow, defaultCongestionWindow)
        // Test that CE counts will reduce the congestion window immediately and move CUBIC to Congestion avoidance
        var time = NetworkClock.Instant.testBase
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.ackBegin(state: &state)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.processECN(
            state: &state,
            ceCount: 1,
            packetsAcked: 6,
            largestSentPN: 5,
            largestAckedPN: 5,
            largestAckedSentTime: time,
            mss: mss,
            smoothedRTT: rtt.smoothedRTT,
            now: time
        )
        cubic.ackEnd(state: &state, rtt: rtt, pacer: &noPacer, mss: mss, packetsLost: false, now: time)
        XCTAssertEqual(state.availableCongestionWindow, 8400)
        time = NetworkClock.Instant.testBase.advanced(by: .microseconds(100))
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.ackBegin(state: &state)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.ackEnd(state: &state, rtt: rtt, pacer: &noPacer, mss: mss, packetsLost: false, now: time)
        // congestion window grows during congestion avoidance
        XCTAssertEqual(state.availableCongestionWindow, 8475)
    }

    func testCubicECNEnterCWR() {
        rtt.smoothedRTT = .microseconds(0)
        XCTAssertEqual(state.availableCongestionWindow, defaultCongestionWindow)
        // Test that CE counts will reduce congestion window, enter congestion window recovery and after that we don't decrease congestion window for 1RTT even we receive new CE counts
        var time = NetworkClock.Instant.testBase
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.ackBegin(state: &state)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.processECN(
            state: &state,
            ceCount: 1,
            packetsAcked: 4,
            largestSentPN: 5,
            largestAckedPN: 3,
            largestAckedSentTime: time,
            mss: mss,
            smoothedRTT: rtt.smoothedRTT,
            now: time
        )
        // availableCongestionWindow = congestionWindow - bytesInFlight = 8400 - 2000 = 6400
        XCTAssertEqual(state.availableCongestionWindow, 6400)
        time = NetworkClock.Instant.testBase.advanced(by: .microseconds(100))
        cubic.ackBegin(state: &state)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.processECN(
            state: &state,
            ceCount: 2,
            packetsAcked: 6,
            largestSentPN: 5,
            largestAckedPN: 5,
            largestAckedSentTime: time,
            mss: mss,
            smoothedRTT: rtt.smoothedRTT,
            now: time
        )
        cubic.ackEnd(state: &state, rtt: rtt, pacer: &noPacer, mss: mss, packetsLost: false, now: time)
        // congestion window is the same 8400, bytes in flight has reduced to 0
        XCTAssertEqual(state.availableCongestionWindow, 8400)
    }

    // CE marks reported through the path must reach the path's congestion controller,
    // not a discarded copy of it.
    func testCubicECNThroughPathReducesCongestionWindow() {
        let connection = NetworkContext.implicitContext.onQueue {
            QUICConnection(context: NetworkContext.implicitContext)
        }
        defer { connection.context.onQueue { connection.destroyFromExternalTest() } }
        connection.context.onQueue {
            var path = QUICPath.makeFromExternalTest(parent: connection)
            path.set(interface: nil, priority: 1, isInitial: true)
            XCTAssertEqual(path.congestionControlName, "CUBIC")
            XCTAssertEqual(path.congestionControlWindow, defaultCongestionWindow)

            let time = NetworkClock.Instant.systemNow
            for _ in 0..<6 {
                path.congestionControlPacketsSent(bytesSent: 1000)
            }
            path.congestionControlAckBegin()
            for _ in 0..<6 {
                path.congestionControlPacketsAcked(bytesAcked: 1000, sentTime: time)
            }
            path.congestionControlProcessECN(
                ceCount: 1,
                packetsAcked: 6,
                largestSentPN: 5,
                largestAckedPN: 5,
                largestAckedSentTime: time,
                mss: mss,
                smoothedRTT: rtt.smoothedRTT
            )
            // CUBIC reduces the window by beta (0.7) on a new CE mark: 12000 * 0.7 = 8400.
            XCTAssertEqual(path.congestionControlWindow, 8400)

            // A repeated, unchanged CE count is not a new congestion signal.
            path.congestionControlProcessECN(
                ceCount: 1,
                packetsAcked: 6,
                largestSentPN: 5,
                largestAckedPN: 5,
                largestAckedSentTime: time,
                mss: mss,
                smoothedRTT: rtt.smoothedRTT
            )
            XCTAssertEqual(path.congestionControlWindow, 8400)
            path.destroyFromExternalTest()
        }
    }

    func testCubicAckDuringRecovery() {
        rtt.smoothedRTT = .microseconds(0)
        // "Send" some packets and declare one of them lost
        var time = NetworkClock.Instant.testBase
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.ackBegin(state: &state)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetLost(
            state: &state,
            bytesLost: 1000,
            largestLostSentTime: time,
            mss: mss,
            smoothedRTT: .microseconds(0),
            now: time
        )
        cubic.ackEnd(state: &state, rtt: rtt, pacer: &noPacer, mss: mss, packetsLost: true, now: time)
        XCTAssertEqual(state.availableCongestionWindow, 8400)
        time = NetworkClock.Instant.testBase.advanced(by: .microseconds(100))
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.ackBegin(state: &state)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.ackEnd(state: &state, rtt: rtt, pacer: &noPacer, mss: mss, packetsLost: false, now: time)
        XCTAssertEqual(state.availableCongestionWindow, 8475)
    }

    func testCubicIdleTimeout() {
        XCTAssertEqual(state.availableCongestionWindow, defaultCongestionWindow)
        let time = NetworkClock.Instant.testBase
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.ackBegin(state: &state)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.ackEnd(state: &state, rtt: rtt, pacer: &noPacer, mss: mss, packetsLost: false, now: time)
        XCTAssertEqual(state.availableCongestionWindow, 18000)
        cubic.idleTimeout(state: &state, mss: mss)
        XCTAssertEqual(state.availableCongestionWindow, defaultCongestionWindow)
    }

    func testCubicPersistentCongestion() {
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.persistentCongestion(state: &state, mss: mss)
        XCTAssertEqual(state.availableCongestionWindow, 0)
    }

    func testCubicCongestionLimited() {
        // `sentTime` is when the packets went out; `detectedAt` is when their loss was noticed,
        // which is necessarily later. Dating a send after the recovery period it is compared
        // against re-enters recovery on every loss instead of once per round.
        //
        // RFC 9002 Section 7.3.2 allows one reduction per recovery period, and Appendix B opens a
        // new period only for a packet sent after the current one started. Three rounds of sending
        // therefore give three reductions.
        var sentTime = NetworkClock.Instant.testBase
        var detectedAt = sentTime.advanced(by: .microseconds(100))
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.ackBegin(state: &state)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: sentTime)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: sentTime)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: sentTime)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: sentTime)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: sentTime)
        cubic.packetLost(
            state: &state,
            bytesLost: 1000,
            largestLostSentTime: sentTime,
            mss: mss,
            smoothedRTT: .microseconds(0),
            now: detectedAt
        )
        XCTAssertEqual(state.availableCongestionWindow, 8400)
        sentTime = sentTime.advanced(by: .microseconds(1000))
        detectedAt = sentTime.advanced(by: .microseconds(100))
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetLost(
            state: &state,
            bytesLost: 1000,
            largestLostSentTime: sentTime,
            mss: mss,
            smoothedRTT: .microseconds(0),
            now: detectedAt
        )
        cubic.packetLost(
            state: &state,
            bytesLost: 1000,
            largestLostSentTime: sentTime,
            mss: mss,
            smoothedRTT: .microseconds(0),
            now: detectedAt
        )
        cubic.packetLost(
            state: &state,
            bytesLost: 1000,
            largestLostSentTime: sentTime,
            mss: mss,
            smoothedRTT: .microseconds(0),
            now: detectedAt
        )
        cubic.packetLost(
            state: &state,
            bytesLost: 1000,
            largestLostSentTime: sentTime,
            mss: mss,
            smoothedRTT: .microseconds(0),
            now: detectedAt
        )
        sentTime = sentTime.advanced(by: .microseconds(1000))
        detectedAt = sentTime.advanced(by: .microseconds(100))
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetLost(
            state: &state,
            bytesLost: 1000,
            largestLostSentTime: sentTime,
            mss: mss,
            smoothedRTT: .microseconds(0),
            now: detectedAt
        )
        cubic.packetLost(
            state: &state,
            bytesLost: 1000,
            largestLostSentTime: sentTime,
            mss: mss,
            smoothedRTT: .microseconds(0),
            now: detectedAt
        )
        // One reduction per round, three rounds: 12000 -> 8400 -> 5880 -> 4116, each step
        // `UInt64(Double(window) * Cubic.beta)`. Written out rather than as `pow(beta, 3)`, which
        // is 0.34299999999999997 and truncates to 4115; the reductions compound one at a time.
        XCTAssertEqual(state.availableCongestionWindow, 4116)
        XCTAssertFalse(cubic.canSend(state: state, packetLength: 10000))
    }

    func testCubicPacketDiscard() {
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetDiscarded(state: &state, bytesSent: 1000)
        XCTAssertEqual(state.bytesInFlight, 0)
    }

    func testCubicSpuriousRetransmit() {
        let time = NetworkClock.Instant.testBase
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetLost(
            state: &state,
            bytesLost: 1000,
            largestLostSentTime: time,
            mss: mss,
            smoothedRTT: .microseconds(0),
            now: time
        )
        cubic.spuriousRetransmit(state: &state)
        XCTAssertEqual(state.availableCongestionWindow, 9000)
    }

    /// Checks that after undoing a spurious loss, CUBIC grows as if the loss never happened.
    func testCubicSpuriousRetransmitRestoresCubicState() {
        let t0 = NetworkClock.Instant.testBase
        // A real loss leaves CUBIC with a W_max, K and an epoch.
        for _ in 0..<12 {
            cubic.packetSent(state: &state, bytesSent: 1000)
        }
        cubic.ackBegin(state: &state)
        XCTAssertTrue(
            cubic.packetLost(
                state: &state,
                bytesLost: 1000,
                largestLostSentTime: t0,
                mss: mss,
                smoothedRTT: rtt.smoothedRTT,
                now: t0 + .milliseconds(10)
            )
        )
        for _ in 0..<11 {
            cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: t0)
        }
        cubic.ackEnd(state: &state, rtt: rtt, pacer: &noPacer, mss: mss, packetsLost: true, now: t0 + .milliseconds(10))
        XCTAssertEqual(state.congestionWindow, 8400)
        cubic.exchange(
            state: &state,
            rtt: rtt,
            mss: mss,
            packets: 8,
            sentTime: t0 + .milliseconds(20),
            ackTime: t0 + .milliseconds(50)
        )

        var control = cubic!
        var controlState = state
        cubic.spuriousLoss(
            state: &state,
            rtt: rtt,
            mss: mss,
            sentTime: t0 + .milliseconds(60),
            now: t0 + .milliseconds(70)
        )
        XCTAssertNil(cubic.undoState)
        XCTAssertEqual(state.congestionWindow, controlState.congestionWindow)
        XCTAssertEqual(state.slowStartThreshold, controlState.slowStartThreshold)
        XCTAssertEqual(state.recoveryStartTime, controlState.recoveryStartTime)
        XCTAssertEqual(cubic.K, control.K)
        XCTAssertEqual(cubic.numCongestionEvents, control.numCongestionEvents)
        XCTAssertEqual(cubic.totalAcked, control.totalAcked)
        XCTAssertEqual(cubic.tcpTotalAcked, control.tcpTotalAcked)
        XCTAssertEqual(cubic.lastMaxCongestionWindow, control.lastMaxCongestionWindow)
        XCTAssertEqual(cubic.maxCongestionWindow, control.maxCongestionWindow)
        XCTAssertEqual(cubic.originPoint, control.originPoint)
        XCTAssertEqual(cubic.epochStart, control.epochStart)
        XCTAssertEqual(cubic.tcpCongestionWindow, control.tcpCongestionWindow)

        let undoneWindow = state.congestionWindow
        for round in 1...5 {
            let sentTime = t0 + .milliseconds(100 * round)
            let ackTime = sentTime + .milliseconds(50)
            cubic.exchange(state: &state, rtt: rtt, mss: mss, packets: 8, sentTime: sentTime, ackTime: ackTime)
            control.exchange(state: &controlState, rtt: rtt, mss: mss, packets: 8, sentTime: sentTime, ackTime: ackTime)
            XCTAssertEqual(state.congestionWindow, controlState.congestionWindow, "round \(round)")
            XCTAssertEqual(state.slowStartThreshold, controlState.slowStartThreshold, "round \(round)")
        }
        XCTAssertGreaterThan(state.congestionWindow, undoneWindow)
    }

    /// Checks that a genuine loss of a packet sent before an undone loss still reduces the window.
    func testCubicGenuineLossAfterSpuriousRetransmit() {
        let t0 = NetworkClock.Instant.testBase
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.spuriousLoss(
            state: &state,
            rtt: rtt,
            mss: mss,
            sentTime: t0 + .milliseconds(10),
            now: t0 + .milliseconds(20)
        )
        XCTAssertEqual(state.congestionWindow, defaultCongestionWindow)
        XCTAssertEqual(state.slowStartThreshold, UInt64.max)

        // The undo only applies once.
        cubic.spuriousRetransmit(state: &state)
        XCTAssertEqual(state.congestionWindow, defaultCongestionWindow)

        // The first packet, sent before the undone loss, is really lost.
        cubic.ackBegin(state: &state)
        XCTAssertTrue(
            cubic.packetLost(
                state: &state,
                bytesLost: 1000,
                largestLostSentTime: t0,
                mss: mss,
                smoothedRTT: rtt.smoothedRTT,
                now: t0 + .milliseconds(30)
            )
        )
        XCTAssertLessThan(state.congestionWindow, defaultCongestionWindow)
    }

    /// Checks that persistent congestion discards the undo state.
    func testCubicSpuriousRetransmitAfterPersistentCongestion() {
        let t0 = NetworkClock.Instant.testBase
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.ackBegin(state: &state)
        XCTAssertTrue(
            cubic.packetLost(
                state: &state,
                bytesLost: 1000,
                largestLostSentTime: t0,
                mss: mss,
                smoothedRTT: rtt.smoothedRTT,
                now: t0 + .milliseconds(10)
            )
        )
        cubic.persistentCongestion(state: &state, mss: mss)
        XCTAssertNil(cubic.undoState)
        let window = state.congestionWindow
        cubic.spuriousRetransmit(state: &state)
        XCTAssertEqual(state.congestionWindow, window)
    }

    /// Checks that inheriting from another controller keeps the cumulative CE count.
    func testCubicInheritKeepsCECount() {
        var from = CongestionControlState()
        from.ecnCECounter = 5
        cubic.inherit(from: from, state: &state, mss: mss)
        XCTAssertEqual(state.ecnCECounter, 5)
    }

    // Tests that we can enter CA without any loss after idle period
    func testCubicCongestionAvoidance() {
        let time = NetworkClock.Instant.testBase
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.ackBegin(state: &state)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetLost(
            state: &state,
            bytesLost: 1000,
            largestLostSentTime: time,
            mss: mss,
            smoothedRTT: .microseconds(0),
            now: time
        )
        cubic.ackEnd(state: &state, rtt: rtt, pacer: &noPacer, mss: mss, packetsLost: true, now: time)
        XCTAssertEqual(state.availableCongestionWindow, 8400)
        cubic.idleTimeout(state: &state, mss: mss)
        XCTAssertEqual(state.availableCongestionWindow, 8400)
        cubic.packetSent(state: &state, bytesSent: 1200)
        cubic.packetSent(state: &state, bytesSent: 1200)
        cubic.packetSent(state: &state, bytesSent: 1200)
        cubic.ackBegin(state: &state)
        cubic.packetsAcked(state: &state, bytesAcked: 1200, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1200, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1200, sentTime: time)
        cubic.ackEnd(state: &state, rtt: rtt, pacer: &noPacer, mss: mss, packetsLost: false, now: time)
        // Enter CA
        XCTAssertEqual(state.availableCongestionWindow, 12000)
        for _ in 0..<12 {
            cubic.packetSent(state: &state, bytesSent: 1000)
        }
        cubic.ackBegin(state: &state)
        for _ in 0..<12 {
            cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        }
        cubic.ackEnd(state: &state, rtt: rtt, pacer: &noPacer, mss: mss, packetsLost: false, now: time)
        XCTAssertEqual(state.availableCongestionWindow, 13200)

    }

    func testCubicDataTransferSnapshot() {
        var dataTransferSnapshot = DataTransferSnapshot()
        XCTAssertEqual(dataTransferSnapshot.transportCongestionWindow, 0)
        XCTAssertEqual(dataTransferSnapshot.transportSlowStartThreshold, 0)
        cubic.filloutDataTransferSnapshot(state: state, dataTransferSnapshot: &dataTransferSnapshot)

        XCTAssertTrue(dataTransferSnapshot.transportCongestionWindow > 0)
        XCTAssertTrue(dataTransferSnapshot.transportSlowStartThreshold > 0)
        let existingCongestionWindow = dataTransferSnapshot.transportCongestionWindow
        let time = NetworkClock.Instant.testBase
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.packetSent(state: &state, bytesSent: 1000)
        cubic.ackBegin(state: &state)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.packetsAcked(state: &state, bytesAcked: 1000, sentTime: time)
        cubic.ackEnd(state: &state, rtt: rtt, pacer: &noPacer, mss: mss, packetsLost: false, now: time)

        cubic.filloutDataTransferSnapshot(state: state, dataTransferSnapshot: &dataTransferSnapshot)
        XCTAssertEqual(
            dataTransferSnapshot.transportCongestionWindow,
            (existingCongestionWindow + 2000)
        )
    }

    func testCubicExercisingPacer() {
        // Path holds both Pacer and Cubic, thats why its setup this way.
        let connection = NetworkContext.implicitContext.onQueue {
            QUICConnection(context: NetworkContext.implicitContext)
        }
        defer { connection.context.onQueue { connection.destroyFromExternalTest() } }
        connection.context.onQueue {
            var path = QUICPath.makeFromExternalTest(parent: connection)
            path.pacePackets = true
            path.set(interface: nil, priority: 1, isInitial: true)
            // startupRate is 10 Mbps, this will affect the pacing time
            path.pacer.setInitialState(10_000_000, 10000)
            path.pacer.reset()

            XCTAssertEqual(path.pacer.rate, 10_000_000)
            XCTAssertEqual(path.pacer.burstSize, 10000)

            XCTAssertEqual(path.congestionControlWindow, 12000)
            let time = NetworkClock.Instant.systemNow
            for _ in 0..<10 {
                path.congestionControlPacketsSent(bytesSent: 1000)
            }
            path.congestionControlAckBegin()
            for _ in 0..<10 {
                path.congestionControlPacketsAcked(bytesAcked: 1000, sentTime: time)
            }
            path.congestionControlAckEnd(mss: path.mss, packetsLost: false)
            XCTAssertEqual(path.congestionControlWindow, 22000)
            XCTAssertEqual(path.pacer.rate, 132132)

            var sendTimeAbsolute = NetworkClock.Instant(nanoseconds: 0)
            var sendTimeContinuous = NetworkClock.Instant(nanoseconds: 0)
            path.pacedSendTime(
                packetLength: 1500,
                sendTimeAbsolute: &sendTimeAbsolute,
                sendTimeContinuous: &sendTimeContinuous
            )
            let currentTime = NetworkClock.Instant.systemNow
            // First packet should be sent out almost immediately
            XCTAssertTrue(
                sendTimeAbsolute
                    <= (currentTime + NetworkClock.Instant(nanoseconds: 1_000_000).time)
            )
            // Next packet should be greater than the burst size because cubic has it set to 0
            let initialBurstAbsoluteTime = sendTimeAbsolute
            path.pacedSendTime(
                packetLength: 1500,
                sendTimeAbsolute: &sendTimeAbsolute,
                sendTimeContinuous: &sendTimeContinuous
            )
            let timeDifference = sendTimeAbsolute - initialBurstAbsoluteTime
            // This packet should get the default pacing rate of 10ms because the rate is low
            XCTAssertTrue(
                timeDifference.milliseconds
                    == Constants.maxBurstIntervalKernelPacing.milliseconds
            )
            path.destroyFromExternalTest()
        }
    }

    // A smoothed RTT that rounds to zero microseconds must not reach the pacing-rate division; it
    // traps there.
    func testCubicPacerSurvivesASubMicrosecondSmoothedRTT() {
        let connection = NetworkContext.implicitContext.onQueue {
            QUICConnection(context: NetworkContext.implicitContext)
        }
        defer { connection.context.onQueue { connection.destroyFromExternalTest() } }
        connection.context.onQueue {
            var path = QUICPath.makeFromExternalTest(parent: connection)
            path.pacePackets = true
            path.set(interface: nil, priority: 1, isInitial: true)
            path.pacer.setInitialState(10_000_000, 10000)
            path.pacer.reset()

            path.rtt.smoothedRTT = .nanoseconds(400)

            // double-check that the rounding happens as expected
            XCTAssertEqual(
                path.rtt.smoothedRTT.microseconds,
                0,
                "smoothedRTT is expected to round to zero microseconds"
            )

            let time = NetworkClock.Instant.systemNow
            path.congestionControlPacketsSent(bytesSent: 1000)
            path.congestionControlAckBegin()
            path.congestionControlPacketsAcked(bytesAcked: 1000, sentTime: time)
            path.congestionControlAckEnd(mss: path.mss, packetsLost: false)

            // Now that we haven't trapped, assert the rate is as expected. One packet
            // acked takes the window to 13000, slow start doubles it, and the 100ms fallback divides.
            XCTAssertEqual(path.pacer.rate, 26000 * System.Time.USEC_PER_SEC / 100_000)
            path.destroyFromExternalTest()
        }
    }

    // A new Cubic controller seeds its pacer with a startup rate of the initial window per 100 ms and
    // a burst of one MSS. Six full-size packets asked for at the same time must therefore go out
    // 10 ms apart, the first at once.
    func testCubicStartupRateSpacesFullSizePackets10msApart() {
        var state = CongestionControlState()
        var pacer = Pacer(enabled: true)
        _ = Cubic(state: &state, pacer: &pacer, mss: mss, logPrefixer: LogPrefixer("[CubicTests]"))
        XCTAssertEqual(state.congestionWindow, 12000)
        XCTAssertEqual(pacer.startupRate, 120_000)
        XCTAssertEqual(pacer.startUpBurstSize, UInt32(mss))
        XCTAssertEqual(pacer.rate, pacer.startupRate)
        XCTAssertEqual(pacer.burstSize, pacer.startUpBurstSize)

        let now = NetworkClock.Instant.testBase
        let sendTimes = pacedSendTimes(&pacer, lengths: Array(repeating: UInt16(mss), count: 6), now: now)
        XCTAssertEqual(sendTimes.first, now, "The first packet goes out at once")
        let intervals = zip(sendTimes, sendTimes.dropFirst()).map { $0.duration(to: $1) }
        XCTAssertEqual(intervals, Array(repeating: .milliseconds(10), count: 5))
    }

    // MARK: Aggregated ack accounting

    /// Puts `controlState` into recovery, with one packet in flight sent before it and ten after.
    /// Returns the sent time of a packet from before recovery and one from after.
    private func enterRecovery(
        cubic: inout Cubic,
        state controlState: inout CongestionControlState
    ) -> (before: NetworkClock.Instant, after: NetworkClock.Instant) {
        let before = NetworkClock.Instant.testBase
        let detectedAt = before + .milliseconds(10)
        for _ in 0..<11 {
            cubic.packetSent(state: &controlState, bytesSent: 1000)
        }
        cubic.packetLost(
            state: &controlState,
            bytesLost: 1000,
            largestLostSentTime: before,
            mss: mss,
            smoothedRTT: .microseconds(0),
            now: detectedAt
        )
        return (before, detectedAt + .milliseconds(1))
    }

    /// One aggregate call must leave the same state as a call per packet, for packets sent both
    /// before and after recovery started.
    func testCubicAggregateAckMatchesPerPacketAcks() {
        let logPrefixer = LogPrefixer("[CubicTests]")
        var perPacketState = CongestionControlState()
        var perPacketPacer = Pacer(enabled: true)
        var perPacket = Cubic(state: &perPacketState, pacer: &perPacketPacer, mss: mss, logPrefixer: logPrefixer)
        var aggregateState = CongestionControlState()
        var aggregatePacer = Pacer(enabled: true)
        var aggregate = Cubic(state: &aggregateState, pacer: &aggregatePacer, mss: mss, logPrefixer: logPrefixer)

        let times = enterRecovery(cubic: &perPacket, state: &perPacketState)
        _ = enterRecovery(cubic: &aggregate, state: &aggregateState)
        XCTAssertEqual(perPacketState.recoveryStartTime, aggregateState.recoveryStartTime)

        // Three packets from before recovery, which must not grow the window, and five from after.
        let sentTimes = [
            times.before, times.after, times.after, times.before, times.after, times.after, times.before, times.after,
        ]
        perPacket.ackBegin(state: &perPacketState)
        for sentTime in sentTimes {
            perPacket.packetsAcked(state: &perPacketState, bytesAcked: 1000, sentTime: sentTime)
        }
        let credited = sentTimes.filter { !aggregateState.packetInRecovery(sentTime: $0) }.count * 1000
        XCTAssertEqual(credited, 5000)
        aggregate.ackBegin(state: &aggregateState)
        aggregateState.packetsAcked(
            bytesAcked: sentTimes.count * 1000,
            creditedBytes: credited,
            log: logPrefixer
        )

        XCTAssertEqual(aggregateState.bytesInFlight, perPacketState.bytesInFlight)
        XCTAssertEqual(aggregateState.bytesAcked, perPacketState.bytesAcked)
        XCTAssertEqual(aggregateState.bytesAcked, 5000)

        let now = times.after + .milliseconds(5)
        perPacket.ackEnd(
            state: &perPacketState,
            rtt: rtt,
            pacer: &perPacketPacer,
            mss: mss,
            packetsLost: false,
            now: now
        )
        aggregate.ackEnd(
            state: &aggregateState,
            rtt: rtt,
            pacer: &aggregatePacer,
            mss: mss,
            packetsLost: false,
            now: now
        )
        XCTAssertEqual(aggregateState.congestionWindow, perPacketState.congestionWindow)
        XCTAssertEqual(aggregateState.slowStartThreshold, perPacketState.slowStartThreshold)
        XCTAssertEqual(aggregateState.availableCongestionWindow, perPacketState.availableCongestionWindow)
    }

    /// Packets sent only before recovery leave flight but add nothing to the window.
    func testCubicAggregateAckOfPreRecoveryPacketsOnlyReleasesBytesInFlight() {
        let times = enterRecovery(cubic: &cubic, state: &state)
        let inFlight = state.bytesInFlight
        let window = state.congestionWindow
        cubic.ackBegin(state: &state)
        state.packetsAcked(bytesAcked: 3000, creditedBytes: 0, log: LogPrefixer("[CubicTests]"))
        cubic.ackEnd(state: &state, rtt: rtt, pacer: &noPacer, mss: mss, packetsLost: false, now: times.after)
        XCTAssertEqual(state.bytesInFlight, inFlight - 3000)
        XCTAssertEqual(state.congestionWindow, window)
    }

    /// The batch reports once, and splits credit by sent time against the recovery start time.
    func testAckedBytesBatchMatchesPerPacketAcksOnAPath() {
        let connection = NetworkContext.implicitContext.onQueue {
            QUICConnection(context: NetworkContext.implicitContext)
        }
        defer {
            connection.context.onQueue {
                connection.destroyAllPaths(in: &connection.context.eventContext)
                connection.destroyFromExternalTest()
            }
        }
        connection.context.onQueue {
            var pathIDs: [MultiplexingPathIdentifier] = []
            for _ in 0..<2 {
                var path = QUICPath.makeFromExternalTest(parent: connection)
                path.set(interface: nil, priority: 1, isInitial: true)
                pathIDs.append(connection.addTestPath(path))
            }
            let batched = pathIDs[0]
            let perPacket = pathIDs[1]

            let before = NetworkClock.Instant.testBase
            for pathID in pathIDs {
                connection.testPath(pathID) { (path: inout QUICPath) in
                    for _ in 0..<6 {
                        path.congestionControlPacketsSent(bytesSent: 1000)
                    }
                    _ = path.congestionControlPacketsLost(
                        bytesLost: 1000,
                        largestLostSentTime: before,
                        mss: path.mss,
                        smoothedRTT: .microseconds(0)
                    )
                }
            }
            // The paths lost their packet at slightly different clock readings, so pick sent times
            // that fall on the same side of both recovery start times.
            let firstStart = connection.testPath(batched) { $0.congestionControlRecoveryStartTime }
            let secondStart = connection.testPath(perPacket) { $0.congestionControlRecoveryStartTime }
            XCTAssertGreaterThan(min(firstStart, secondStart), .zero)
            let beforeRecovery = min(firstStart, secondStart) - .milliseconds(1)
            let after = max(firstStart, secondStart) + .milliseconds(1)

            let sentTimes = [beforeRecovery, after, after, beforeRecovery, after]
            var batch = Recovery.InnerState.AckedBytesBatch(pathID: batched, connection: connection)
            connection.testPath(batched) { $0.congestionControlAckBegin() }
            connection.testPath(perPacket) { $0.congestionControlAckBegin() }
            for sentTime in sentTimes {
                batch.add(bytes: 1000, sentTime: sentTime)
                connection.testPath(perPacket) { (path: inout QUICPath) in
                    path.congestionControlPacketsAcked(bytesAcked: 1000, sentTime: sentTime)
                }
            }
            // Nothing is reported until the flush.
            XCTAssertEqual(connection.testPath(batched) { $0.congestionControlBytesInFlight }, 5000)
            batch.flush(connection: connection)
            // A second flush has nothing left to report.
            batch.flush(connection: connection)

            let batchedInFlight = connection.testPath(batched) { $0.congestionControlBytesInFlight }
            let perPacketInFlight = connection.testPath(perPacket) { $0.congestionControlBytesInFlight }
            XCTAssertEqual(batchedInFlight, perPacketInFlight)
            XCTAssertEqual(batchedInFlight, 0)
            for pathID in pathIDs {
                connection.testPath(pathID) { (path: inout QUICPath) in
                    path.congestionControlAckEnd(mss: path.mss, packetsLost: false)
                }
            }
            XCTAssertEqual(
                connection.testPath(batched) { $0.congestionControlWindow },
                connection.testPath(perPacket) { $0.congestionControlWindow }
            )
        }
    }

    /// A flush after the recovery start time changed, as a spurious-loss undo does, judges later
    /// packets against the restored time.
    func testAckedBytesBatchJudgesPacketsAgainstTheRecoveryStartAtFlush() {
        let connection = NetworkContext.implicitContext.onQueue {
            QUICConnection(context: NetworkContext.implicitContext)
        }
        defer {
            connection.context.onQueue {
                connection.destroyAllPaths(in: &connection.context.eventContext)
                connection.destroyFromExternalTest()
            }
        }
        connection.context.onQueue {
            var newPath = QUICPath.makeFromExternalTest(parent: connection)
            newPath.set(interface: nil, priority: 1, isInitial: true)
            let pathID = connection.addTestPath(newPath)

            let sent = NetworkClock.Instant.testBase
            connection.testPath(pathID) { (path: inout QUICPath) in
                for _ in 0..<4 {
                    path.congestionControlPacketsSent(bytesSent: 1000)
                }
                path.congestionControlAckBegin()
            }
            // No recovery yet: the packet counts, and the flush releases it.
            var batch = Recovery.InnerState.AckedBytesBatch(pathID: pathID, connection: connection)
            batch.add(bytes: 1000, sentTime: sent)
            batch.flush(connection: connection)

            // Recovery starts now. A packet sent at the recovery start time no longer counts. The batch reads the
            // new time once it is told the old one is out of date, as the spurious-loss undo does.
            connection.testPath(pathID) { (path: inout QUICPath) in
                _ = path.congestionControlPacketsLost(
                    bytesLost: 1000,
                    largestLostSentTime: sent,
                    mss: path.mss,
                    smoothedRTT: .microseconds(0)
                )
            }
            batch.refreshRecoveryStartTime(connection: connection)
            let recoveryStart = connection.testPath(pathID) { $0.congestionControlRecoveryStartTime }
            XCTAssertGreaterThan(recoveryStart, .zero)
            let window = connection.testPath(pathID) { $0.congestionControlWindow }
            connection.testPath(pathID) { $0.congestionControlAckBegin() }
            batch.add(bytes: 1000, sentTime: recoveryStart)
            batch.flush(connection: connection)
            connection.testPath(pathID) { (path: inout QUICPath) in
                path.congestionControlAckEnd(mss: path.mss, packetsLost: false)
            }
            XCTAssertEqual(connection.testPath(pathID) { $0.congestionControlWindow }, window)
            XCTAssertEqual(connection.testPath(pathID) { $0.congestionControlBytesInFlight }, 1000)
        }
    }
}

#endif
