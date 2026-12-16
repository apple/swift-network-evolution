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

#if canImport(SwiftNetworkTestSupport)
@_spi(Essentials) import SwiftNetworkTestSupport
#endif

#if IMPORT_SWIFTTLS
#if EXPORT_SWIFTTLS
@_spi(SwiftTLSOptions) @_spi(SwiftTLSProtocol) import SwiftTLS
#else
@_spi(SwiftTLSOptions) @_spi(SwiftTLSProtocol) @_weakLinked internal import SwiftTLS
#endif
#endif

#if canImport(CryptoKit)
import CryptoKit
#elseif canImport(Crypto)
import Crypto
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

#if IMPORT_SWIFTTLS
#if canImport(SwiftTLS)
@available(Network 0.1.0, *)
final class SwiftNetworkQUICIdleTests: NetTestCase {
    func testQUICConnectionIdleTracksOwedAck() {
        // The idle state reported to the lower protocol must account for outstanding
        // transmit obligations, not just the application's idle mark.
        // A connection that still owes the peer an ACK is not idle.
        QUICTestHarness().runQUICTest(
            dataBlock: Array("Hello World!".utf8),
            afterHandshake: { harness in
                // The test relies on the client still owing a delayed ACK for the echoed
                // data when the idle state is evaluated, and sends that ACK explicitly.
                // Stretch the delayed ACK timer so it cannot fire on its own before then;
                // with the default 25ms delay, time passing fires it first, whether the harness
                // advances the mock clock or real time elapses.
                harness.onContext {
                    if let client = harness.state?.clientInstance {
                        client.fromExternal { eventContext in
                            client.ack.maxDelay = .seconds(30)
                            // The handshake may have already armed the timer with the default
                            // delay, and scheduling a delayed ACK keeps an armed deadline, so
                            // re-arm it with the extended delay.
                            if client.ack.timerScheduled, let timerID = client.ack.timerID {
                                client.timer.reschedule(
                                    identifier: timerID,
                                    fromNow: client.ack.maxDelay,
                                    timerNow: client.now,
                                    in: &eventContext
                                )
                            }
                        }
                    }
                    // Keep the server's view of the client's ACK delay consistent, otherwise
                    // its PTO fires while the ACK is held and the probe forces an immediate ACK.
                    _ = harness.state?.serverInstance.withCurrentPath { (path: inout QUICPath) in
                        path.rtt.remoteMaxAckDelay = .seconds(30)
                    }
                }
            },
            afterData: { harness in
                // Verify the reported idle state follows the transmit obligations
                harness.onContext {
                    let client = harness.state?.clientInstance
                    XCTAssertNotNil(client, "Client instance needs to be present to proceed")
                    if let client {
                        XCTAssertFalse(
                            (client.withCurrentPath { (path: inout QUICPath) in path.reportedIdleEvent } ?? true),
                            "Client should not have reported idle before the application marks idle"
                        )

                        for upperHarness in harness.state?.clientHarness.upperHarnesses ?? [] {
                            upperHarness.invokeConnectionIdleEvent()
                        }

                        // The echoed data has been received but not acknowledged yet, so
                        // a delayed ACK is still owed and the connection is not idle.
                        XCTAssertGreaterThan(
                            client.ack.unackedPacketCount,
                            0,
                            "Client should still owe the peer a delayed ACK"
                        )
                        XCTAssertFalse(
                            (client.withCurrentPath { (path: inout QUICPath) in path.reportedIdleEvent } ?? true),
                            "Client should not have reported idle while an ACK is owed to the peer"
                        )

                        // Once the delayed ACK has been sent there are no obligations left.
                        // The instant comes from the harness because that is the clock the
                        // delayed-ACK deadline was armed against.
                        client.fromExternal { eventContext in
                            client.fireDelayedAckTimer(at: harness.now, in: &eventContext)
                        }
                        XCTAssertEqual(
                            client.ack.unackedPacketCount,
                            0,
                            "Client should not owe the peer an ACK once the delayed ACK has been sent"
                        )
                        XCTAssertTrue(
                            (client.withCurrentPath { (path: inout QUICPath) in path.reportedIdleEvent } ?? false),
                            "Client should have reported idle once the owed ACK has been sent"
                        )

                        for upperHarness in harness.state?.clientHarness.upperHarnesses ?? [] {
                            upperHarness.invokeConnectionReusedEvent()
                        }
                        XCTAssertFalse(
                            (client.withCurrentPath { (path: inout QUICPath) in path.reportedIdleEvent } ?? true),
                            "Client should not have reported idle after the application reuses the connection"
                        )
                    }
                }
            }
        )
    }

    #if canImport(SwiftNetwork)
    func testQUICConnectionReportsIdleWhenABatchEndSendsTheOwedAck() {
        // An ACK held while the application batches goes out when the batch ends, and that is the last
        // thing the connection owed: the idle state must be re-evaluated then.
        QUICTestHarness().runQUICTest(
            dataBlock: Array("Hello World!".utf8),
            afterHandshake: { harness in
                harness.onContext {
                    if let client = harness.state?.clientInstance {
                        client.fromExternal { eventContext in
                            client.ack.maxDelay = .seconds(30)
                            if client.ack.timerScheduled, let timerID = client.ack.timerID {
                                client.timer.reschedule(
                                    identifier: timerID,
                                    fromNow: client.ack.maxDelay,
                                    timerNow: client.now,
                                    in: &eventContext
                                )
                            }
                        }
                    }
                    _ = harness.state?.serverInstance.withCurrentPath { (path: inout QUICPath) in
                        path.rtt.remoteMaxAckDelay = .seconds(30)
                    }
                }
            },
            afterData: { harness in
                guard let state = harness.state else {
                    XCTFail("State must be non-nil")
                    return
                }
                harness.onContext {
                    let client = state.clientInstance
                    for upperHarness in state.clientHarness.upperHarnesses {
                        upperHarness.invokeConnectionIdleEvent()
                    }
                    XCTAssertGreaterThan(client.ack.unackedPacketCount, 0, "the client owes an ACK")
                    XCTAssertFalse(
                        (client.withCurrentPath { (path: inout QUICPath) in path.reportedIdleEvent } ?? true)
                    )

                    // The ACK for what arrives next is due at once, but the batch holds it.
                    state.clientHarness.invokeApplicationEvent(.outboundDataBatchStart)
                    client.ack.ackAgressively()
                    state.serverInstance.fromExternal { eventContext in
                        state.serverInstance.withPendingItems(for: .applicationData) { $0.ping = true }
                        state.serverInstance.sendFrames(in: &eventContext)
                    }
                }
                harness.allow(.milliseconds(2))
                harness.flush()
                harness.onContext {
                    let client = state.clientInstance
                    XCTAssertTrue(client.applicationPendingItems.isAckOnly, "only an ACK is waiting")
                    XCTAssertFalse(
                        (client.withCurrentPath { (path: inout QUICPath) in path.reportedIdleEvent } ?? true),
                        "an ACK is owed"
                    )

                    state.clientHarness.invokeApplicationEvent(.outboundDataBatchEnd)
                    XCTAssertFalse(client.applicationPendingItems.hasPendingItems, "the batch's end sends the ACK")
                    XCTAssertTrue(
                        (client.withCurrentPath { (path: inout QUICPath) in path.reportedIdleEvent } ?? false),
                        "the connection reports idle once the batch's end has sent the last ACK it owed"
                    )
                }
            }
        )
    }
    #endif

    func testDelayedAckTimerCanSendPMTUDProbe() {
        // Sending a delayed ACK can also send a PMTUD probe, and sending the probe reads
        // the connection's ACK state, so the timer must not still hold that state when it
        // sends.
        let clientOptions = QUICProtocol.options()
        clientOptions.connectionOptions.pmtudIgnoreCost = true
        // Start the client at the minimum MTU (1280 including the 28 byte IPv4/UDP header)
        // while the path allows more, so the PMTUD search has room to grow and isn't
        // finished by the first probe.
        clientOptions.connectionOptions.initialPacketSize = 1252
        let serverOptions = QUICProtocol.options()
        serverOptions.connectionOptions.pmtudIgnoreCost = true

        QUICTestHarness().runQUICTest(
            dataBlock: Array("Hello World!".utf8),
            clientOptions: clientOptions,
            serverOptions: serverOptions,
            afterData: { harness in
                harness.onContext {
                    let client = harness.state?.clientInstance
                    XCTAssertNotNil(client, "Client instance needs to be present to proceed")
                    if let client, let pathID = client.currentPathID {
                        XCTAssertGreaterThan(
                            client.ack.unackedPacketCount,
                            0,
                            "Client should still owe the peer a delayed ACK"
                        )

                        // Acknowledge a probe short of the path maximum, which leaves the
                        // next probe due on the next transmission.
                        let ipUDPHeaderSize =
                            client.withPath(pathID) { (path: inout QUICPath) in
                                path.pmtudState.currentPathMTU - path.mss
                            } ?? 0
                        client.fromExternal { eventContext in
                            client.acknowledgedPMTUDProbe(
                                on: pathID,
                                packetNumber: client.protector.getPacketNumber(for: .applicationData),
                                mss: 1492 - ipUDPHeaderSize,
                                in: &eventContext
                            )
                        }
                        let canSendProbe =
                            client.withPath(pathID) { (path: inout QUICPath) -> Bool in
                                path.withPMTUDState { (state: inout PMTUDState, path: inout QUICPath) in
                                    state.canSendProbe(on: &path, hasPendingItems: false)
                                }
                            } ?? false
                        XCTAssertTrue(
                            canSendProbe,
                            "Client should have a PMTUD probe ready to send alongside the delayed ACK"
                        )

                        // The instant comes from the harness because that is the clock the
                        // delayed-ACK deadline was armed against.
                        client.fromExternal { eventContext in
                            client.fireDelayedAckTimer(at: harness.now, in: &eventContext)
                        }

                        XCTAssertEqual(
                            client.ack.unackedPacketCount,
                            0,
                            "Client should not owe the peer an ACK once the delayed ACK has been sent"
                        )
                    }
                }
            }
        )
    }

    // A paced client grows its congestion window above the initial window, then sends after 60 s of
    // idle and again after more than 3 minutes of idle. The first send must leave the window alone;
    // the second must first reset the window to the initial window for the path MSS, raise the slow
    // start threshold to at least 0.7 of the old window, and restart the pacer at its startup rate.
    // Swift QUIC only does this on a paced path, so the client enables pacing.
    func testIdleOverThreeMinutesResetsTheWindowBeforeTheNextSend() throws {
        // Runs on a mock clock whichever clock the other tests use: it waits out more than 4 minutes
        // of idle.
        let clientOptions = QUICProtocol.options()
        clientOptions.modifyConnectionOptions {
            $0.enablePacing = true
            $0.pmtud = false
            $0.idleTimeout = .seconds(300)
        }
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions { $0.idleTimeout = .seconds(300) }
        QUICTestHarness(manual: ManualTimeContext(#function)).runQUICTest(
            blockSize: 20000,
            blockCount: 1,
            clientLinkDelay: .milliseconds(50),
            serverLinkDelay: .milliseconds(50),
            timeout: 30,
            clientOptions: clientOptions,
            serverOptions: serverOptions,
            afterData: { harness in
                guard let opened = harness.quietClientStream() else { return }
                let (client, stream) = opened
                // The window the connection started with, ten packets of the path MSS (RFC 9002
                // Section 7.2). The harness path allows 1472-byte packets, which makes it 14720 bytes.
                let initialWindow = client.withCurrentPath { Cubic.initialCongestionWindow($0.mss) } ?? 0
                func congestionState() -> (window: UInt64, slowStartThreshold: UInt64) {
                    var snapshot = DataTransferSnapshot()
                    let window =
                        client.withCurrentPath { path -> UInt64 in
                            path.congestionControlFilloutDataTransferSnapshot(snapshot: &snapshot)
                            return path.congestionControlWindow
                        } ?? 0
                    return (window, snapshot.transportSlowStartThreshold)
                }

                var grown: UInt64 = 0
                harness.onContext {
                    XCTAssertEqual(client.withCurrentPath { client.isPacing(on: $0) }, true)
                    grown = congestionState().window
                }
                XCTAssertGreaterThan(grown, initialWindow, "The transfer should have grown the window")

                harness.allow(.seconds(60))
                harness.onContext {
                    XCTAssertTrue(stream.write([UInt8](repeating: 0x65, count: 100)))
                }
                harness.onContext {
                    XCTAssertGreaterThanOrEqual(
                        congestionState().window,
                        grown,
                        "60 s of idle must not reset the window"
                    )
                }

                harness.wait(
                    until: { client.recovery.totalAckElicitingPacketsInFlight == 0 },
                    timeout: 5,
                    "the client to have nothing in flight"
                )
                var before = (window: UInt64(0), slowStartThreshold: UInt64(0))
                harness.onContext { before = congestionState() }

                harness.allow(.seconds(181))
                harness.onContext {
                    XCTAssertTrue(stream.write([UInt8](repeating: 0x66, count: 100)))
                }
                harness.onContext {
                    let after = congestionState()
                    XCTAssertEqual(after.window, min(before.window, initialWindow))
                    XCTAssertEqual(
                        after.slowStartThreshold,
                        max(before.slowStartThreshold, max(UInt64(Double(before.window) * 0.7), initialWindow))
                    )
                    client.withCurrentPath { path in
                        XCTAssertEqual(path.pacer.rate, path.pacer.startupRate, "The pacer should restart")
                        XCTAssertEqual(path.pacer.burstSize, path.pacer.startUpBurstSize)
                    }
                }
            }
        )
    }

    // The client advertises a max_idle_timeout of 300 s and the server one of 10 s, so the idle timeout
    // both use is 10 s (RFC 9000, Section 10.1). After the handshake nothing is sent. The client must
    // still be connected after 9 s, and must close with ETIMEDOUT once 10 s have passed, not after 300 s.
    func testIdleTimeoutIsTheSmallerOfBothAdvertisedValues() throws {
        let clientOptions = QUICProtocol.options()
        clientOptions.modifyConnectionOptions {
            $0.idleTimeout = .seconds(300)
            $0.pmtud = false
        }
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions {
            $0.idleTimeout = .seconds(10)
            $0.pmtud = false
        }
        QUICTestHarness(manual: ManualTimeContext(#function)).runQUICTest(
            clientOptions: clientOptions,
            serverOptions: serverOptions,
            afterHandshake: { harness in
                guard let client = harness.state?.clientInstance else {
                    XCTFail("No client connection")
                    return
                }
                var reportedError: NetworkError?
                harness.onContext {
                    XCTAssertEqual(client.idleTimeout, .seconds(10))
                    harness.state?.clientHarness.waitForError { reportedError = $0 }
                }
                harness.allow(.seconds(9))
                harness.onContext {
                    XCTAssertEqual(client.state, .connected, "The client timed out before 10 s")
                }
                harness.allow(.seconds(2))
                harness.onContext {
                    XCTAssertTrue(client.state.isTerminal, "The client did not time out after 10 s")
                    XCTAssertEqual(reportedError, NetworkError.posix(ETIMEDOUT))
                }
            }
        )
    }
}
#endif
#endif
#endif
