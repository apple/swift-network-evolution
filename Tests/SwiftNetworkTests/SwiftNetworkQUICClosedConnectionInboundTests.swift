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

#if IMPORT_SWIFTTLS
#if canImport(SwiftTLS)
@available(Network 0.1.0, *)
final class SwiftNetworkQUICClosedConnectionInboundTests: NetTestCase {
    /// Runs `body` on the harness context once the server has finished the receive batch that closed
    /// it. The server's disconnect completion runs in the middle of that batch, so the check is
    /// queued behind it.
    private func afterServerClosed(
        _ harness: QUICTestHarness,
        trigger: @escaping (QUICConnection) -> Void,
        check: @escaping (QUICConnection) -> Void
    ) {
        var checked = false
        harness.onContext {
            guard let state = harness.state else {
                XCTFail("Harness state is gone")
                return
            }
            state.serverHarness.waitForDisconnected {
                // Queued behind the rest of the receive batch that closed the server.
                harness.context.async {
                    check(state.serverInstance)
                    checked = true
                }
            }
            trigger(state.clientInstance)
        }
        // Recorded and waited on rather than asserted in the callback: if the server never closes,
        // the callback never fires and the check would silently not run.
        harness.wait(until: { checked }, timeout: 5.0, "the server to process the closing batch")
    }

    // Should not be probing when connection is taken down
    func testPeerApplicationCloseDoesNotStartPathValidation() {
        QUICTestHarness().runQUICTest(
            afterHandshake: { harness in
                self.afterServerClosed(
                    harness,
                    trigger: { _ in
                        harness.state?.clientHarness.stop(error: .init(quicApplicationError: 0, reason: ""))
                    },
                    check: { server in
                        XCTAssertTrue(server.state.isTerminal, "Server did not close: \(server.state)")
                        var pathStates: [QUICPathState] = []
                        server.applyToAllPaths { (path: borrowing QUICPath) in pathStates.append(path.state) }
                        XCTAssertFalse(
                            pathStates.contains(.probing),
                            "Closed server connection started path validation: \(pathStates)"
                        )
                    }
                )
            }
        )
    }

    // When a datagram in a batch closes the connection, future datagrams should not be processed
    func testDatagramBehindClosingDatagramIsNotProcessed() {
        // Add link delay to make sure the client HANDSHAKE_DONE and PING packet arrive in the same batch
        QUICTestHarness().runQUICTest(
            serverLinkDelay: .milliseconds(50),
            afterHandshake: { harness in
                self.afterServerClosed(
                    harness,
                    trigger: { client in
                        client.fromExternal { eventContext in
                            client.withPendingItems(for: .applicationData) { $0.handshakeDone = true }
                            client.sendFrames(in: &eventContext)
                            client.withPendingItems(for: .applicationData) { $0.ping = true }
                            client.sendFrames(in: &eventContext)
                        }
                    },
                    check: { server in
                        XCTAssertTrue(server.state.isTerminal, "Server did not close: \(server.state)")
                        var pathStates: [QUICPathState] = []
                        server.applyToAllPaths { (path: borrowing QUICPath) in pathStates.append(path.state) }
                        XCTAssertFalse(
                            pathStates.contains(.probing),
                            "Closed server connection started path validation: \(pathStates)"
                        )
                        // The probe is a ~1200 byte datagram sent from a closing connection.
                        var challengesSent: [Int] = []
                        server.applyToAllPaths { (path: borrowing QUICPath) in
                            challengesSent.append(path.challengesSent)
                        }
                        XCTAssertEqual(
                            challengesSent.reduce(0, +),
                            0,
                            "Closed server connection sent PATH_CHALLENGE: \(challengesSent)"
                        )
                    }
                )
            }
        )
    }

    /// Seals `payload` as a 1-RTT packet from the server with its current keys and its next packet number,
    /// and returns the datagram, so the test can deliver it to the client later.
    private func sealServerPacket(payload: [UInt8], _ harness: QUICTestHarness) -> [UInt8]? {
        var bytes: [UInt8]?
        harness.onContext {
            guard var frame = harness.state?.serverInstance.sealTestOneRTTPacket(payload: payload) else { return }
            bytes = frame.span?.withUnsafeBufferPointer { Array($0) }
            frame.finalize(success: true)
        }
        return bytes
    }

    /// Runs an echo that leaves the client's stream open, then delivers a CONNECTION_CLOSE with `code` from
    /// the server, followed by a PING. The client must enter the draining state and send no packet at all
    /// after the close, not even one in answer to the PING (RFC 9000 Section 10.2.2). Passes `check` the error
    /// the client's stream closed with.
    private func runPeerClose(
        code: UInt8,
        check: @escaping (_ harness: QUICTestHarness, _ streamError: NetworkError?) -> Void
    ) {
        QUICTestHarness().runQUICTest(
            dataBlock: Array("Hello World!".utf8),
            sendFIN: false,
            afterData: { harness in
                guard let stream = harness.state?.clientHarness.upperHarnesses.first,
                    let client = harness.state?.clientInstance
                else {
                    XCTFail("No client stream")
                    return
                }
                var streamDisconnected = false
                var streamError: NetworkError?
                harness.onContext {
                    stream.waitForDisconnected { streamDisconnected = true }
                    stream.waitForError { streamError = $0 }
                }
                // Both are sealed now, while the server still has its keys, and delivered in this order.
                // The CONNECTION_CLOSE frame has type 0x1c, `code`, frame type 0 and an empty reason phrase.
                guard let close = self.sealServerPacket(payload: [0x1c, code, 0x00, 0x00], harness),
                    let ping = self.sealServerPacket(payload: [0x01], harness)
                else {
                    return
                }
                let sentBefore = client.txPacketCount
                harness.injectToClient(close)
                harness.wait(until: { streamDisconnected }, timeout: 5.0, "the client stream to close")
                harness.onContext {
                    XCTAssertEqual(client.state, .draining)
                }
                harness.allow(.milliseconds(5))
                XCTAssertEqual(client.txPacketCount - sentBefore, 0, "The client answered the CONNECTION_CLOSE")
                harness.injectToClient(ping)
                harness.allow(.milliseconds(5))
                XCTAssertEqual(client.txPacketCount - sentBefore, 0, "The client answered a packet while draining")
                check(harness, streamError)
            }
        )
    }

    // With a stream open, the client receives a CONNECTION_CLOSE with NO_ERROR, then a PING. The stream
    // must close with ENOTCONN, so the application learns that the peer closed the connection even though
    // the peer gave no error, and the client must send nothing after the close.
    func testPeerConnectionCloseWithNoErrorClosesStreamAndClientStopsSending() {
        runPeerClose(code: 0x00) { harness, streamError in
            XCTAssertEqual(streamError, NetworkError.posix(ENOTCONN))
            harness.onContext {
                XCTAssertTrue(harness.state?.clientInstance.state.isTerminal ?? false)
                XCTAssertNil(harness.state?.clientInstance.closeError)
            }
        }
    }

    // With a stream open, the client receives a CONNECTION_CLOSE with PROTOCOL_VIOLATION, then a PING. The
    // stream must close with the peer's error, and the client must send nothing after the close (RFC 9000
    // Section 10.2.2). The client keeps the connection's state for three PTOs (RFC 9000 Section 10.2) and
    // then releases it.
    func testPeerConnectionCloseWithErrorReportsItAndDrains() {
        runPeerClose(code: 0x0a) { harness, streamError in
            XCTAssertEqual(
                streamError,
                NetworkError(
                    quicTransportError: QUICTransportError(.protocolViolation, "")
                )
            )
            guard let client = harness.state?.clientInstance else { return }
            harness.onContext {
                XCTAssertEqual(
                    client.closeError?.code,
                    QUICTransportError.QUICTransportErrorCode.protocolViolation.rawValue
                )
                XCTAssertTrue(client.receivedConnectionClose)
            }
            harness.wait(until: { client.currentPathID == nil }, timeout: 5.0, "the draining period to end")
        }
    }

    // With a stream open, the client receives an APPLICATION_CLOSE with error code 0x2a and reason "bye".
    // The stream must close with that application error, the connection metadata the application holds
    // must carry the code and reason, and the client must enter the draining state without sending
    // anything.
    func testPeerApplicationCloseStoresErrorInMetadataAndDrains() {
        QUICTestHarness().runQUICTest(
            dataBlock: Array("Hello World!".utf8),
            sendFIN: false,
            afterData: { harness in
                guard let stream = harness.state?.clientHarness.upperHarnesses.first,
                    let client = harness.state?.clientInstance
                else {
                    XCTFail("No client stream")
                    return
                }
                var streamError: NetworkError?
                var metadata: QUICConnectionProtocol.QUICConnectionMetadata?
                harness.onContext {
                    stream.waitForError { streamError = $0 }
                    metadata = client.connectionMetadata
                }
                // The APPLICATION_CLOSE frame has type 0x1d, code 0x2a, reason length 3 and reason "bye".
                guard let close = self.sealServerPacket(payload: [0x1d, 0x2a, 0x03] + Array("bye".utf8), harness)
                else {
                    return
                }
                let sentBefore = client.txPacketCount
                harness.injectToClient(close)
                harness.wait(until: { streamError != nil }, timeout: 5.0, "the client stream to close")
                harness.allow(.milliseconds(5))
                XCTAssertEqual(streamError?.quicApplicationError, 0x2a)
                harness.onContext {
                    XCTAssertEqual(client.state, .draining)
                    XCTAssertEqual(metadata?.applicationError, 0x2a)
                    XCTAssertEqual(metadata?.applicationErrorReason, "bye")
                }
                XCTAssertEqual(client.txPacketCount - sentBefore, 0, "The client answered the APPLICATION_CLOSE")
            }
        )
    }
}
#endif
#endif
#endif
