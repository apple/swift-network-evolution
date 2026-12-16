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
@_spi(Essentials) import SwiftNetworkTestSupport
#elseif canImport(Network)
@_spi(Essentials) @_spi(ProtocolProvider) import Network
#endif

#if canImport(SwiftNetworkTestHarness)
@_spi(TestHarness) @_spi(Essentials) @_spi(ProtocolProvider) import SwiftNetworkTestHarness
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

#if canImport(Dispatch)
import Dispatch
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
final class SwiftNetworkQUICUngracefulCloseTests: NetTestCase {
    func testQUICServerUnreachable() throws {
        let clientOptions = QUICProtocol.options()
        clientOptions.modifyConnectionOptions { $0.idleTimeout = .seconds(2) }

        // Drop 100% of packets from the client to make the server unreachable
        QUICTestHarness().runQUICTest(
            expectHandshakeError: .posix(ETIMEDOUT),
            clientDrops: .init(0...Int.max),
            clientOptions: clientOptions
        )
    }

    #if !os(Linux) && !os(Android) && canImport(Dispatch)
    func testQUICConcurrentClientConnectionTimeouts() throws {
        // Runs on the system clock whichever clock the other tests use: a mock clock is driven from
        // one thread, and these clients run on many.

        // Drop 100% of packets from the client to make the server unreachable
        // Times out 100 clients connection close to the same time
        // This tests ensures that timers are still able to fire if needed even when the connection is going down.
        let context = NetworkContext(identifier: "concurrent")
        let queue = DispatchQueue(label: "concurrent queue", attributes: .concurrent)
        let group = DispatchGroup()
        for _ in 0..<100 {
            group.enter()
            queue.async {
                let clientOptions = QUICProtocol.options()
                clientOptions.modifyConnectionOptions { $0.idleTimeout = .seconds(2) }
                QUICTestHarness(realTime: context).runQUICTest(
                    expectHandshakeError: .posix(ETIMEDOUT),
                    clientDrops: .init(0...Int.max),
                    clientOptions: clientOptions
                )
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: DispatchTime.now() + .seconds(10)), .success)
    }
    #endif

    func testQUICSequentialClientConnectionTimeouts() throws {
        // Clients whose packets are all dropped reach their idle timeout in turn on one context and
        // clock; timers must keep firing while a connection goes down.
        let shared = ManualTimeContext("concurrent")
        for _ in 0..<100 {
            let clientOptions = QUICProtocol.options()
            clientOptions.modifyConnectionOptions { $0.idleTimeout = .seconds(2) }
            QUICTestHarness(manual: shared).runQUICTest(
                expectHandshakeError: .posix(ETIMEDOUT),
                clientDrops: .init(0...Int.max),
                clientOptions: clientOptions
            )
        }
    }

    func testQUICIdleTimeout() throws {
        let clientOptions = QUICProtocol.options()
        clientOptions.modifyConnectionOptions { $0.idleTimeout = .seconds(2) }
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions { $0.idleTimeout = .seconds(2) }

        QUICTestHarness().runQUICTest(
            clientOptions: clientOptions,
            serverOptions: serverOptions,
            afterHandshake: { harness in
                var reportedError: NetworkError?
                harness.onContext {
                    harness.state?.serverHarness.waitForError { error in
                        reportedError = error
                    }
                }
                // Record and wait: nothing has arrived when `onContext` returns, so an assertion in
                // the callback would never run.
                harness.wait(until: { reportedError != nil }, timeout: 5.0, "server idle timeout")
                XCTAssertEqual(reportedError, NetworkError.posix(ETIMEDOUT))
            }
        )
    }

    func testQUICServerTimeoutAfterClientDrops() throws {
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions { $0.idleTimeout = .seconds(2) }

        // Drop all packets to the server after the first
        QUICTestHarness().runQUICTest(
            expectHandshakeError: .posix(ETIMEDOUT),
            clientDrops: .init(1...Int.max),
            serverOptions: serverOptions,
        )
    }

    #if canImport(SwiftNetwork)
    // The client loses its only path with stream data still to send. Nothing is in flight, so PTO never
    // fires, and with no idle timeout only the path recovery timer closes the connection.
    func testQUICClientWithQueuedDataClosesWhenItsPathGoesAway() throws {
        let clientOptions = QUICProtocol.options()
        clientOptions.modifyConnectionOptions {
            $0.idleTimeout = .zero
            $0.pathRecoveryTimeout = .seconds(2)
        }
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions { $0.idleTimeout = .zero }

        QUICTestHarness().runQUICTest(
            dataBlock: Array("Hello World!".utf8),
            sendFIN: false,
            clientOptions: clientOptions,
            serverOptions: serverOptions,
            afterData: { harness in
                guard let client = harness.state?.clientInstance,
                    let clientStream = harness.state?.clientHarness.upperHarnesses.first
                else {
                    XCTFail("No client connection or stream")
                    return
                }
                harness.wait(
                    until: { client.recovery.totalAckElicitingPacketsInFlight == 0 },
                    timeout: 5.0,
                    "client data to be acknowledged"
                )

                harness.onContext {
                    guard let pathID = client.currentPathID,
                        let pathProperties = client.withPath(pathID, { (path: inout QUICPath) in path.pathProperties })
                    else {
                        XCTFail("No client path")
                        return
                    }
                    client.fromExternal { eventContext in
                        client.handlePathChanged(
                            path: pathID,
                            event: .unavailable,
                            pathProperties: pathProperties,
                            in: &eventContext
                        )
                    }
                    XCTAssertTrue(clientStream.write(Array("Still queued".utf8)))
                }
                harness.flush()

                harness.onContext {
                    XCTAssertTrue(client.applicationPendingItems.hasUnsentApplicationData, "Data not queued")
                    XCTAssertEqual(client.recovery.totalAckElicitingPacketsInFlight, 0, "Data sent without a path")
                    XCTAssertTrue(client.isPathRecoveryTimerArmed, "Path recovery timer not armed")
                }

                var reportedError: NetworkError?
                harness.onContext {
                    harness.state?.clientHarness.waitForError { error in
                        reportedError = error
                    }
                }
                harness.wait(until: { reportedError != nil }, timeout: 5.0, "client path recovery timeout")
                XCTAssertEqual(reportedError, NetworkError.posix(ETIMEDOUT))
            }
        )
    }
    #endif

    func testQUICServerApplicationCloseBeforeHandshakeComplete() throws {
        // Drop all packets to the server after the first. The client completes the handshake, but the
        // server never sees the client's Finished, so it closes while its key state is still .handshake
        weak var weakClient: QUICConnection?
        weak var weakServer: QUICConnection?
        QUICTestHarness().runQUICTest(
            clientDrops: .init(1...Int.max),
            waitForServerConnected: false,
            afterHandshake: { harness in
                weakClient = harness.state?.clientInstance
                weakServer = harness.state?.serverInstance
                var clientDisconnected = false
                harness.onContext {
                    harness.state?.clientHarness.waitForDisconnected {
                        clientDisconnected = true
                    }
                    harness.state?.serverHarness.stop(error: .init(quicApplicationError: 10, reason: "test"))
                }
                // Recorded and waited on rather than asserted inside the callback: the close has
                // to travel before the client sees it, so an assertion in there would never run.
                // Well below the 30 s idle timeout the client falls back to if it loses the close
                harness.wait(until: { clientDisconnected }, timeout: 5.0, "client to see the close")
                // RFC 9000 Section 10.2.3: a Handshake packet carries CONNECTION_CLOSE with
                // APPLICATION_ERROR instead of APPLICATION_CLOSE.
                XCTAssertEqual(
                    harness.state?.clientInstance.closeError?.code,
                    QUICTransportError.QUICTransportErrorCode.applicationError.rawValue,
                    "Server sent APPLICATION_CLOSE in a Handshake packet"
                )
            }
        )

        // On the system clock the connections finish closing after this returns, so only a mock clock
        // can check; a connection still alive here keeps its timer, and the timer keeps the connection.
        if !QUICTestHarness.usesRealTime {
            XCTAssertNil(weakClient, "The client connection must be released once the test ends")
            XCTAssertNil(weakServer, "The server connection must be released once the test ends")
        }
    }

    #if !NETWORK_PRIVATE
    func testQUICClientClosesOnFrameNotAllowedDuringHandshake() throws {
        // Same setup as above, so the server still sends Handshake packets. RFC 9000 §12.4: a frame
        // that is not permitted in a Handshake packet is a PROTOCOL_VIOLATION for the client
        QUICTestHarness().runQUICTest(
            clientDrops: .init(1...Int.max),
            waitForServerConnected: false,
            afterHandshake: { harness in
                var checked = false
                var clientClosed = false
                harness.onContext {
                    if let server = harness.state?.serverInstance {
                        server.fromExternal { eventContext in
                            // HANDSHAKE_DONE is only allowed in 1-RTT packets
                            server.withPendingItems(for: .handshake) { $0.handshakeDone = true }
                            server.sendFrames(in: &eventContext)
                        }
                    }
                    // Queued behind the delivery of that packet. A later check would pass even without
                    // closing on the violation, because the next server packet also closes the client
                    harness.context.async {
                        clientClosed = harness.state?.clientHarness.receivedDisconnected ?? false
                        checked = true
                    }
                }
                harness.wait(until: { checked }, timeout: 5.0, "the client to handle the packet")
                XCTAssertTrue(
                    clientClosed,
                    "Client did not close on a frame not allowed in a Handshake packet"
                )
            }
        )
    }
    #endif

    func testQUICStatelessResetTokenWithSCID() throws {
        // This test seeds the stateless reset token and the SCID on the server.
        // Then sends a stateless reset packet to the client with the seeded token and verifies the connection closes.
        // Adding the SCID here changes which CID the token is tied to.
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions {
            $0.sourceConnectionID = [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08]
        }
        let token: [UInt8] = [
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
        ]
        serverOptions.modifyConnectionOptions { $0.initialStatelessResetToken = QUICStatelessResetToken(token) }
        QUICTestHarness().runQUICTest(
            serverOptions: serverOptions,
            afterHandshake: { harness in
                var reportedError: NetworkError?
                harness.onContext {
                    harness.state?.clientHarness.waitForError { error in
                        reportedError = error
                    }

                    let statelessResetPacket = try! QUICConnectionUtilities.createStatelessResetPacket(
                        token: QUICStatelessResetToken(token)!,
                        triggeringPacketLength: 35
                    )
                    XCTAssertTrue(statelessResetPacket.count < 35, "The stateless reset is too large")
                    BridgeDatagramProtocol.BridgeInstance.injectDatagram(
                        .init(copyBuffer: statelessResetPacket),
                        to: harness.clientPort
                    )
                }
                harness.wait(until: { reportedError != nil }, timeout: 5.0, "client to report the reset")
                XCTAssertEqual(reportedError, NetworkError.posix(ECONNRESET))
            }
        )
    }

    // The server gives the client a stateless reset token, and after the handshake the client receives a
    // stateless reset with that token. The client must report ECONNRESET, enter the draining state and
    // send nothing, in particular no CONNECTION_CLOSE. RFC 9000, Section 10.3.1: "the endpoint MUST enter
    // the draining period and not send any further packets on this connection."
    func testQUICStatelessResetDrainsWithoutSendingConnectionClose() throws {
        let serverOptions = QUICProtocol.options()
        let token: [UInt8] = [
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
        ]
        serverOptions.modifyConnectionOptions { $0.initialStatelessResetToken = QUICStatelessResetToken(token) }
        QUICTestHarness().runQUICTest(
            serverOptions: serverOptions,
            afterHandshake: { harness in
                guard let client = harness.state?.clientInstance else {
                    XCTFail("No client connection")
                    return
                }
                var reportedError: NetworkError?
                var sentBefore = 0
                harness.onContext {
                    harness.state?.clientHarness.waitForError { error in
                        reportedError = error
                    }
                    sentBefore = client.txPacketCount

                    let statelessResetPacket = try! QUICConnectionUtilities.createStatelessResetPacket(
                        token: QUICStatelessResetToken(token)!,
                        triggeringPacketLength: 35
                    )
                    BridgeDatagramProtocol.BridgeInstance.injectDatagram(
                        .init(copyBuffer: statelessResetPacket),
                        to: harness.clientPort
                    )
                }
                harness.wait(until: { reportedError != nil }, timeout: 5.0, "client to report the reset")
                harness.allow(.milliseconds(5))
                XCTAssertEqual(reportedError, NetworkError.posix(ECONNRESET))
                harness.onContext {
                    XCTAssertEqual(client.state, .draining)
                    XCTAssertEqual(client.txPacketCount, sentBefore, "The client sent a packet after the reset")
                }
            }
        )
    }

    func testQUICStatelessResetTokenWithoutSCID() throws {
        // This test seeds the stateless reset token on the server.
        // Then sends a stateless reset packet to the client with the seeded token and verifies the connection closes.
        let serverOptions = QUICProtocol.options()
        let token: [UInt8] = [
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
        ]
        serverOptions.modifyConnectionOptions { $0.initialStatelessResetToken = QUICStatelessResetToken(token) }
        QUICTestHarness().runQUICTest(
            serverOptions: serverOptions,
            afterHandshake: { harness in
                var reportedError: NetworkError?
                harness.onContext {
                    harness.state?.clientHarness.waitForError { error in
                        reportedError = error
                    }

                    let statelessResetPacket = try! QUICConnectionUtilities.createStatelessResetPacket(
                        token: QUICStatelessResetToken(token)!,
                        triggeringPacketLength: 35
                    )
                    XCTAssertTrue(statelessResetPacket.count < 35, "The stateless reset is too large")
                    BridgeDatagramProtocol.BridgeInstance.injectDatagram(
                        .init(copyBuffer: statelessResetPacket),
                        to: harness.clientPort
                    )
                }
                harness.wait(until: { reportedError != nil }, timeout: 5.0, "client to report the reset")
                XCTAssertEqual(reportedError, NetworkError.posix(ECONNRESET))
            }
        )
    }

    func testQUICStatelessResetWithUnknownTokenIsIgnored() throws {
        // This test seeds the stateless reset token on the server, then sends the client a
        // stateless reset ending in a different token. The client can't decrypt it and must not
        // match it to any connection ID, so it drops the datagram and the connection carries on:
        // the echo that runQUICTest does afterwards has to complete.
        let serverOptions = QUICProtocol.options()
        let token: [UInt8] = [
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
        ]
        let unknownToken: [UInt8] = [
            0xF1, 0xF2, 0xF3, 0xF4, 0xF5, 0xF6, 0xF7, 0xF8,
            0xF1, 0xF2, 0xF3, 0xF4, 0xF5, 0xF6, 0xF7, 0xF8,
        ]
        serverOptions.modifyConnectionOptions { $0.initialStatelessResetToken = QUICStatelessResetToken(token) }
        QUICTestHarness().runQUICTest(
            dataBlock: Array("Hello World!".utf8),
            serverOptions: serverOptions,
            afterHandshake: { harness in
                var reportedError: NetworkError?
                harness.onContext {
                    harness.state?.clientHarness.waitForError { error in
                        reportedError = error
                    }

                    let statelessResetPacket = try! QUICConnectionUtilities.createStatelessResetPacket(
                        token: QUICStatelessResetToken(unknownToken)!,
                        triggeringPacketLength: 35
                    )
                    XCTAssertTrue(statelessResetPacket.count < 35, "The stateless reset is too large")
                    BridgeDatagramProtocol.BridgeInstance.injectDatagram(
                        .init(copyBuffer: statelessResetPacket),
                        to: harness.clientPort
                    )
                }
                // Give a wrongly accepted reset time to surface as an error.
                harness.allow(.milliseconds(100))
                harness.onContext {
                    XCTAssertEqual(harness.state?.clientInstance.state, .connected)
                    XCTAssertNil(harness.state?.clientInstance.closeError)
                }
                XCTAssertNil(reportedError, "A reset with an unknown token must not close the connection")
            }
        )
    }

    // The client and server exchange stream data, then go quiet with the client's stream still open. When
    // the client's 2 second idle timeout expires, the stream must close with ETIMEDOUT. RFC 9000 Section
    // 10.1 says the connection is closed silently, so the client must send nothing to the server.
    func testIdleTimeoutAfterDataClosesStreamWithTimeoutSilently() {
        let clientOptions = QUICProtocol.options()
        clientOptions.modifyConnectionOptions { $0.idleTimeout = .seconds(2) }
        QUICTestHarness().runQUICTest(
            dataBlock: [UInt8](repeating: 0x61, count: 1000),
            sendFIN: false,
            clientOptions: clientOptions,
            afterData: { harness in
                guard let stream = harness.state?.clientHarness.upperHarnesses.first,
                    let client = harness.state?.clientInstance,
                    let server = harness.state?.serverInstance
                else {
                    XCTFail("No client stream")
                    return
                }
                // Let the last ACKs go out, so that nothing is owed when the idle period starts.
                harness.allow(.milliseconds(100))
                var streamError: NetworkError?
                harness.onContext {
                    stream.waitForError { streamError = $0 }
                }
                let sentBefore = client.txPacketCount
                let serverReceivedBefore = server.rxPacketCount
                let start = harness.now
                harness.wait(until: { streamError != nil }, timeout: 5.0, "the client's idle timeout")
                XCTAssertEqual(streamError, NetworkError.posix(ETIMEDOUT))
                if !QUICTestHarness.usesRealTime {
                    XCTAssertLessThanOrEqual(start.duration(to: harness.now), .seconds(2))
                }
                harness.onContext {
                    XCTAssertTrue(client.state.isTerminal)
                    XCTAssertEqual(client.txPacketCount, sentBefore, "The client sent on idle timeout")
                    XCTAssertEqual(
                        server.rxPacketCount,
                        serverReceivedBefore,
                        "The server received a packet from the client's idle timeout"
                    )
                }
            }
        )
    }

    /// The stateless reset token the server sends in its transport parameters: 0x0123456789abcdef, twice.
    private static let serverResetToken: [UInt8] = [
        0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef,
        0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef,
    ]

    private func serverOptionsWithResetToken(_ token: [UInt8]) -> ProtocolOptions<QUICProtocol> {
        let options = QUICProtocol.options()
        options.modifyConnectionOptions { $0.initialStatelessResetToken = QUICStatelessResetToken(token) }
        return options
    }

    /// Delivers a datagram of `size` bytes to the client: a short header first byte, unpredictable bytes,
    /// and `token` in the last 16 bytes. Waits for the client to receive it, and returns a closure that
    /// reads the error the client has reported since.
    private func deliverReset(
        size: Int,
        token: [UInt8],
        _ harness: QUICTestHarness,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> () -> NetworkError? {
        guard let client = harness.state?.clientInstance else {
            XCTFail("No client", file: file, line: line)
            return { nil }
        }
        var reportedError: NetworkError?
        harness.onContext {
            harness.state?.clientHarness.waitForError { error in
                reportedError = error
            }
        }
        let receivedBefore = client.rxPacketCount
        let unpredictable = (0..<(size - token.count - 1)).map { _ in UInt8.random(in: 0...255) }
        harness.injectToClient([0x40 | UInt8.random(in: 0...0x3f)] + unpredictable + token)
        harness.wait(
            until: { client.rxPacketCount > receivedBefore },
            timeout: 5.0,
            "the client to receive the \(size) byte datagram",
            file: file,
            line: line
        )
        return { reportedError }
    }

    // After the handshake, the client receives a 17 byte datagram and then a 20 byte one, each ending in the
    // server's stateless reset token. RFC 9000 Section 10.3 says short header packets smaller than 21 bytes
    // are never valid and must be discarded, so the client must stay connected, and the echo that follows
    // must complete.
    func testDatagramsShorterThan21BytesEndingInResetTokenAreIgnored() {
        QUICTestHarness().runQUICTest(
            dataBlock: Array("Hello World!".utf8),
            serverOptions: serverOptionsWithResetToken(Self.serverResetToken),
            afterHandshake: { harness in
                for size in [17, 20] {
                    let reportedError = self.deliverReset(size: size, token: Self.serverResetToken, harness)
                    // Give a wrongly accepted reset time to surface as an error.
                    harness.allow(.milliseconds(100))
                    harness.onContext {
                        XCTAssertEqual(harness.state?.clientInstance.state, .connected, "\(size) bytes")
                        XCTAssertNil(harness.state?.clientInstance.closeError, "\(size) bytes")
                    }
                    XCTAssertNil(reportedError(), "A \(size) byte datagram closed the connection")
                }
            }
        )
    }

    // After the handshake, the client receives a 21 byte stateless reset, the smallest a stateless reset
    // can be (RFC 9000 Section 10.3), carrying the token from the server's transport parameters. The client
    // must end the connection and report ECONNRESET. The client uses zero-length connection IDs, so a 21
    // byte datagram is long enough to reach the token check. `testQUICStatelessResetTokenWithoutSCID`
    // covers a longer reset.
    func testStatelessResetWithServerTokenClosesConnection() {
        QUICTestHarness().runQUICTest(
            serverOptions: serverOptionsWithResetToken(Self.serverResetToken),
            afterHandshake: { harness in
                let reportedError = self.deliverReset(size: 21, token: Self.serverResetToken, harness)
                harness.wait(until: { reportedError() != nil }, timeout: 5.0, "the client to report the reset")
                XCTAssertEqual(reportedError(), NetworkError.posix(ECONNRESET))
                harness.onContext {
                    XCTAssertEqual(harness.state?.clientInstance.localCIDLength, 0)
                    XCTAssertTrue(harness.state?.clientInstance.state.isTerminal ?? false)
                }
            }
        )
    }
}
#endif
#endif

#endif
