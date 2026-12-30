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

#if canImport(CryptoKit)
import CryptoKit
#elseif canImport(Crypto)
import Crypto
#endif

@available(Network 0.1.0, *)
final class QUICConnectionTests: XCTestCase {
    var connection: QUICConnection!
    override func setUp() {
        connection = NetworkContext.implicitContext.onQueue {
            QUICConnection(context: NetworkContext.implicitContext)
        }
    }

    override func tearDown() {
        // The connection was built directly rather than attached to a stack, so nothing else
        // hands its event state back.
        connection.context.onQueue { self.connection.destroyFromExternalTest() }
        connection = nil
    }

    /// A call nested inside a pinned scope must leave the outer readings in place; otherwise the
    /// pin is gone when the nested call returns, `getSendTime` reads the two clocks separately,
    /// and `Pacer` derives the offset between the clock domains from a mismatched pair.
    func testANestedCallLeavesTheOuterReadingsInPlace() {
        connection.context.onQueue {
            self.connection.withPinnedClock {
                let readingsAtEntry = self.connection.pinnedClock
                XCTAssertNotNil(readingsAtEntry)

                self.connection.fromExternal { eventContext in
                    self.connection.serviceReceivedDatagrams(path: 0, in: &eventContext)
                }

                XCTAssertEqual(self.connection.pinnedClock?.continuous, readingsAtEntry?.continuous)
                XCTAssertEqual(self.connection.pinnedClock?.absolute, readingsAtEntry?.absolute)
            }

            XCTAssertNil(self.connection.pinnedClock)
        }
    }

    /// The outermost call releases the pin on the way out; otherwise the connection answers every
    /// later read with the same instant for the rest of its life.
    func testTheOutermostCallReleasesThePin() {
        connection.context.onQueue {
            self.connection.fromExternal { eventContext in
                self.connection.serviceReceivedDatagrams(path: 0, in: &eventContext)
            }

            XCTAssertNil(self.connection.pinnedClock)
        }
    }

    func testCreateInboundStreams() throws {
        self.connection.context.onQueue {
            let zeroStreamID: QUICStreamID = QUICStreamID(0)
            NetworkContext.implicitContext.async {
                self.connection.fromExternal { eventContext in
                    let _ = self.connection.createInboundStreams(
                        streamID: zeroStreamID,
                        in: &eventContext
                    )
                }
            }
        }
    }

    func testParseInboundPacket() {
        typealias TestVector = (
            input: [UInt8], version: UInt32?, expectedDCID: QUICConnectionID?,
            expectedSCID: QUICConnectionID?, expectedRetryToken: [UInt8]?, description: String
        )
        // 8 byte dcid
        let scidData: [UInt8] = [
            0x92, 0x0a, 0xac, 0x45,
            0xd8, 0xf1, 0x01, 0xa3,
        ]
        let dcidData: [UInt8] = [
            0x91, 0x0b, 0xab, 0x41,
            0xd8, 0xf1, 0x01, 0xa2,
        ]
        let retryTokenShort: [UInt8] = [
            0x68, 0x65, 0x72, 0x65, 0x20, 0x69, 0x73, 0x20, 0x61, 0x20, 0x72, 0x65, 0x74, 0x72,
            0x79, 0x20,
            0x74, 0x6F, 0x6B, 0x65, 0x6E, 0x20, 0x6D, 0x61, 0x64, 0x65, 0x20, 0x66, 0x6F, 0x72,
            0x20, 0x74,
            0x65, 0x73, 0x74, 0x69, 0x6E, 0x67, 0x68, 0x65, 0x72, 0x65, 0x20, 0x69, 0x73, 0x20,
            0x69, 0x73,
            0x68, 0x65, 0x72, 0x65, 0x20, 0x69, 0x73, 0x20, 0x61, 0x20, 0x72, 0x65, 0x74, 0x72,
            0x79, 0x20,
            0x74, 0x6F, 0x6B, 0x65, 0x6E, 0x20, 0x6D, 0x61, 0x64, 0x65, 0x20, 0x66, 0x6F, 0x72,
            0x20, 0x74,
            0x65, 0x73, 0x74, 0x69, 0x6E, 0x67, 0x68, 0x65, 0x72, 0x65, 0x20, 0x69, 0x73, 0x20,
            0x69, 0x73,
        ]
        let retryTokenLong: [UInt8] = [
            0x68, 0x65, 0x72, 0x65, 0x20, 0x69, 0x73, 0x20, 0x61, 0x20, 0x72, 0x65, 0x74, 0x72,
            0x79, 0x20,
            0x74, 0x6F, 0x6B, 0x65, 0x6E, 0x20, 0x6D, 0x61, 0x64, 0x65, 0x20, 0x66, 0x6F, 0x72,
            0x20, 0x74,
            0x65, 0x73, 0x74, 0x69, 0x6E, 0x67, 0x68, 0x65, 0x72, 0x65, 0x20, 0x69, 0x73, 0x20,
            0x69, 0x73,
            0x68, 0x65, 0x72, 0x65, 0x20, 0x69, 0x73, 0x20, 0x61, 0x20, 0x72, 0x65, 0x74, 0x72,
            0x79, 0x20,
            0x74, 0x6F, 0x6B, 0x65, 0x6E, 0x20, 0x6D, 0x61, 0x64, 0x65, 0x20, 0x66, 0x6F, 0x72,
            0x20, 0x74,
            0x65, 0x73, 0x74, 0x69, 0x6E, 0x67, 0x68, 0x65, 0x72, 0x65, 0x20, 0x69, 0x73, 0x20,
            0x69, 0x73,
            0x68, 0x65, 0x72, 0x65, 0x20, 0x69, 0x73, 0x20, 0x61, 0x20, 0x72, 0x65, 0x74, 0x72,
            0x79, 0x20,
            0x74, 0x6F, 0x6B, 0x65, 0x6E, 0x20, 0x6D, 0x61, 0x64, 0x65, 0x20, 0x66, 0x6F, 0x72,
            0x20, 0x74,
        ]
        var dcids: [QUICConnectionID] = []
        var scids: [QUICConnectionID] = []
        for i in 1...8 {
            // incoming dcids are the connection's scid
            dcids.append(.init(scidData, size: i)!)
            scids.append(.init(dcidData, size: i)!)
        }

        let vectors: [TestVector] = [
            // short headers
            (
                [
                    0x60, 0x92, 0x0a, 0xac, 0x45, 0xd8, 0xf1, 0x01,
                    0xa3, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00,
                    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                ],
                nil,
                dcids[7],
                nil,
                [],
                "Valid short header, 8b dcid"
            ),
            // long headers - contains version, DCID length, DCID, SCID length, SCID
            (
                [
                    0xc0, 0x00, 0x00, 0x00, 0x01, 0x08, 0x92, 0x0a,
                    0xac, 0x45, 0xd8, 0xf1, 0x01, 0xa3, 0x08, 0x91,
                    0x0b, 0xab, 0x41, 0xd8, 0xf1, 0x01, 0xa2, 0x00,
                    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                    0x00, 0x00, 0x00, 0x00, 0x00, 0xcd,
                ],
                UInt32(1),
                dcids[7],
                scids[7],
                [],
                "Valid long header, 8b dcid"
            ),
            // long header - retry packet - contains version, DCID length, DCID, SCID length, SCID, retry token, retry tag
            (
                [
                    0xF0, 0x00, 0x00, 0x00, 0x01, 0x08, 0x92, 0x0a,
                    0xac, 0x45, 0xd8, 0xf1, 0x01, 0xa3, 0x08, 0x91,
                    0x0b, 0xab, 0x41, 0xd8, 0xf1, 0x01, 0xa2, 0x68,
                    0x65, 0x72, 0x65, 0x20, 0x69, 0x73, 0x20, 0x61,
                    0x20, 0x72, 0x65, 0x74, 0x72, 0x79, 0x20, 0x74,
                    0x6F, 0x6B, 0x65, 0x6E, 0x20, 0x6D, 0x61, 0x64,
                    0x65, 0x20, 0x66, 0x6F, 0x72, 0x20, 0x74, 0x65,
                    0x73, 0x74, 0x69, 0x6E, 0x67, 0x68, 0x65, 0x72,
                    0x65, 0x20, 0x69, 0x73, 0x20, 0x69, 0x73, 0x68,
                    0x65, 0x72, 0x65, 0x20, 0x69, 0x73, 0x20, 0x61,
                    0x20, 0x72, 0x65, 0x74, 0x72, 0x79, 0x20, 0x74,
                    0x6F, 0x6B, 0x65, 0x6E, 0x20, 0x6D, 0x61, 0x64,
                    0x65, 0x20, 0x66, 0x6F, 0x72, 0x20, 0x74, 0x65,
                    0x73, 0x74, 0x69, 0x6E, 0x67, 0x68, 0x65, 0x72,
                    0x65, 0x20, 0x69, 0x73, 0x20, 0x69, 0x73, 0x68,
                    0x65, 0x72, 0x65, 0x20, 0x69, 0x73, 0x20, 0x61,
                    0x20, 0x72, 0x65, 0x74, 0x72, 0x79, 0x20, 0x74,
                    0x6F, 0x6B, 0x65, 0x6E, 0x20, 0x6D, 0x61, 0x64,
                    0x65, 0x20, 0x66, 0x6F, 0x72, 0x20, 0x74, 0x01,
                    0x02, 0x03, 0x04, 0x01, 0x02, 0x03, 0x04, 0x01,
                    0x02, 0x03, 0x04, 0x01, 0x02, 0x03, 0x04,
                ],
                UInt32(1),
                dcids[7],
                scids[7],
                retryTokenLong,
                "Valid long header, 8b dcid"
            ),
            // long header - retry packet - contains version, DCID length, DCID, SCID length, SCID, retry token short, retry tag, no padding
            (
                [
                    0xF0, 0x00, 0x00, 0x00, 0x01, 0x08, 0x92, 0x0a,
                    0xac, 0x45, 0xd8, 0xf1, 0x01, 0xa3, 0x08, 0x91,
                    0x0b, 0xab, 0x41, 0xd8, 0xf1, 0x01, 0xa2, 0x68,
                    0x65, 0x72, 0x65, 0x20, 0x69, 0x73, 0x20, 0x61,
                    0x20, 0x72, 0x65, 0x74, 0x72, 0x79, 0x20, 0x74,
                    0x6F, 0x6B, 0x65, 0x6E, 0x20, 0x6D, 0x61, 0x64,
                    0x65, 0x20, 0x66, 0x6F, 0x72, 0x20, 0x74, 0x65,
                    0x73, 0x74, 0x69, 0x6E, 0x67, 0x68, 0x65, 0x72,
                    0x65, 0x20, 0x69, 0x73, 0x20, 0x69, 0x73, 0x68,
                    0x65, 0x72, 0x65, 0x20, 0x69, 0x73, 0x20, 0x61,
                    0x20, 0x72, 0x65, 0x74, 0x72, 0x79, 0x20, 0x74,
                    0x6F, 0x6B, 0x65, 0x6E, 0x20, 0x6D, 0x61, 0x64,
                    0x65, 0x20, 0x66, 0x6F, 0x72, 0x20, 0x74, 0x65,
                    0x73, 0x74, 0x69, 0x6E, 0x67, 0x68, 0x65, 0x72,
                    0x65, 0x20, 0x69, 0x73, 0x20, 0x69, 0x73, 0x01,
                    0x02, 0x03, 0x04, 0x01, 0x02, 0x03, 0x04, 0x01,
                    0x02, 0x03, 0x04, 0x01, 0x02, 0x03, 0x04,
                ],
                UInt32(1),
                dcids[7],
                scids[7],
                retryTokenShort,
                "Valid long header, 8b dcid"
            ),
            // failure modes
            (
                [
                    0xc0, 0x00, 0x00, 0x00, 0x01, 0x08, 0x92, 0x0a,
                    0xac, 0x45, 0xd8, 0xf1, 0x01, 0xa3, 0x00, 0x00,
                ],
                nil,
                nil,
                nil,
                nil,
                "long header, too short"
            ),
            ([] as [UInt8], nil, nil, nil, nil, "invalid quic packet"),
        ]

        for vector in vectors {
            var routingHeader: QUICRoutingHeader?
            let testData = vector.input
            testData.withUnsafeBufferPointer { bufferPointer in
                let rawBufferPointer = UnsafeRawBufferPointer(bufferPointer)
                routingHeader =
                    QUICConnectionUtilities
                    .parseInboundPacket(
                        rawBufferPointer,
                        shortHeaderDestinationCIDLength: vector.expectedDCID?.length ?? 0
                    )
            }
            XCTAssertTrue(
                vector.expectedDCID == routingHeader?.destinationConnectionID,
                "\(vector.description) (static api)"
            )
            XCTAssertTrue(
                vector.expectedSCID == routingHeader?.sourceConnectionID,
                "\(vector.description) (static api)"
            )
            XCTAssertTrue(
                vector.version == routingHeader?.version,
                "\(vector.description) (static api)"
            )
            XCTAssertTrue(
                vector.expectedRetryToken == routingHeader?.token,
                "\(vector.description) (static api)"
            )
        }
    }

    /// A handshake that finishes from an asynchronous certificate verification reports ready on a
    /// turn of its own: the continuation runs on the TLS instance's event state, and crypto reaches
    /// the connection through a direct reference rather than a linkage, so the connection's own
    /// state is idle. Readying the streams that were opened while the handshake was still in flight
    /// delivers `connected` up from each of them, which the connection can only do while it is in a
    /// call -- synchronous verification only gets that for free because it lands inside packet
    /// processing.
    func testPendingStreamReadiedWhenHandshakeCompletesAsynchronously() {
        guard let stack = makeAsynchronousHandshakeStack() else { return }
        defer { destroy(stack) }

        XCTAssertFalse(stack.harness.receivedConnected)

        onAsynchronousHandshakeTurn(stack.connection) { crypto, eventContext in
            crypto.handleConnectedEvent(in: &eventContext)
        }

        XCTAssertTrue(stack.harness.receivedConnected, "The pending stream never saw connected")
    }

    /// The handshake is announced to the streams that were waiting on it, once each, and not to a
    /// stream opened on the connection afterwards: that stream never waited on a handshake, and
    /// building the connection's report for every stream of a busy connection is pure overhead.
    func testHandshakeCompleteReportedOnlyToStreamsThatWaitedOnIt() {
        guard let stack = makeAsynchronousHandshakeStack() else { return }
        defer { destroy(stack) }

        stack.connection.context.onQueue {
            XCTAssertTrue(stack.harness.handshakeReports.isEmpty)
        }

        onAsynchronousHandshakeTurn(stack.connection) { crypto, eventContext in
            crypto.handleConnectedEvent(in: &eventContext)
        }
        XCTAssertTrue(stack.harness.receivedConnected, "The pending stream never saw connected")

        stack.connection.context.onQueue {
            let reports = stack.harness.handshakeReports
            XCTAssertEqual(reports.count, 1, "The pending stream should see the handshake exactly once")
            XCTAssertEqual(reports.first?.protocolIdentifier, QUICConnectionProtocol.identifier)
        }

        // A stream opened once the connection is established does not get a report of its own.
        var lateHarness: StreamUpperHarness<TestStreamLinkageFamily>?
        let attached = XCTestExpectation(description: "late stream attached")
        stack.connection.context.async {
            let (harness, harnessLinkage) = stack.storage.createStreamUpperHarness(
                identifier: "Late",
                local: stack.local,
                remote: stack.remote,
                parameters: stack.parameters,
                path: stack.path,
                context: .implicitContext
            )
            lateHarness = harness
            do {
                try stack.streamListener.invokeAttachUpperProtocolToNewFlow(
                    harnessLinkage,
                    remote: stack.remote,
                    local: stack.local,
                    parameters: stack.parameters,
                    path: stack.path
                )
            } catch {
                XCTFail("Failed to attach a late stream: \(error)")
            }
            harness.start { _ in }
            attached.fulfill()
        }
        wait(for: [attached], timeout: 5.0)

        stack.connection.context.onQueue {
            XCTAssertTrue(
                lateHarness?.handshakeReports.isEmpty ?? false,
                "A stream opened after the handshake should not be sent the connection's report"
            )
            lateHarness?.teardown()
        }
    }

    /// A stream that cannot be given a stream ID when the handshake completes, because the peer's
    /// limit allows none, still belongs to the connection that just handshook, and hears of it once:
    /// both the connection's readying of its streams and the generic walk over the flows that are
    /// still waiting see that stream, and only one of them may announce the handshake.
    func testHandshakeCompleteReportedOnceToStreamWithoutStreamID() {
        guard let stack = makeAsynchronousHandshakeStack(peerMaxBidirectionalStreams: 0) else { return }
        defer { destroy(stack) }

        // A flow that asked to connect before the handshake finished is what the generic walk
        // picks up, so it has to have asked.
        let started = XCTestExpectation(description: "stream asked to connect")
        stack.connection.context.async {
            stack.harness.start { _ in }
            started.fulfill()
        }
        wait(for: [started], timeout: 5.0)

        onAsynchronousHandshakeTurn(stack.connection) { crypto, eventContext in
            crypto.handleConnectedEvent(in: &eventContext)
        }

        stack.connection.context.onQueue {
            XCTAssertFalse(stack.harness.receivedConnected, "The stream cannot be ready without a stream ID")
            XCTAssertEqual(
                stack.harness.handshakeReports.count,
                1,
                "The stream should be told of the handshake exactly once"
            )
        }
    }

    /// An asynchronous certificate verification that *rejects* the peer takes the same turn of its
    /// own, and closing the connection from there has to stay inside the event state that turn
    /// acquired: reaching for it a second time — which the external `async(_:)` entry point does —
    /// is an exclusivity violation, and the deferred close runs through exactly that path.
    func testConnectionClosesWhenAsynchronousCertificateVerificationRejects() {
        guard let stack = makeAsynchronousHandshakeStack() else { return }
        defer { destroy(stack) }

        XCTAssertFalse(stack.harness.receivedDisconnected)

        // Closing is deferred onto a further turn, so wait for the stream's event rather than for a
        // fixed number of turns.
        let disconnected = XCTestExpectation(description: "the rejected handshake reached the stream")
        stack.connection.context.onQueue {
            stack.harness.completions.disconnected = { disconnected.fulfill() }
        }

        onAsynchronousHandshakeTurn(stack.connection) { crypto, eventContext in
            crypto.handleDisconnectedEvent(error: .tls(.handshakeFailed), in: &eventContext)
        }
        wait(for: [disconnected], timeout: 5.0)

        XCTAssertTrue(
            stack.harness.receivedDisconnected,
            "The pending stream never saw the rejected handshake"
        )
        stack.connection.context.onQueue {
            XCTAssertNotNil(stack.connection.closeError, "The connection kept no close error")
            XCTAssertFalse(
                stack.connection.deferClosing,
                "The deferred close never ran, so the close was left half done"
            )
        }
    }

    func testPeerCloseBeforeIdleTimerStartsReleasesConnection() throws {
        let context = NetworkContext.implicitContext
        weak var closedConnection: QUICConnection?
        try context.onQueue {
            let connection = QUICConnection(context: context)
            defer { connection.destroyFromExternalTest() }
            closedConnection = connection
            try connection.setup(remote: nil, local: nil, parameters: nil, path: nil)
            connection.installCurrentPath(QUICPath.makeFromExternalTest(parent: connection))

            connection.fromExternal { eventContext in
                let errorCode = UInt64(QUICTransportError.QUICTransportErrorCode.internalError.rawValue)
                let close = FrameConnectionClose(errorCode: errorCode, frameType: .crypto)
                _ = connection.processConnectionCloseFrame(close, in: &eventContext)
            }
        }
        XCTAssertNil(closedConnection)
    }

    /// The PTO limit comes from the connection options a connection sets up with, whichever side it is;
    /// without one the connection keeps the default.
    func testMaxPTODurationComesFromConnectionOptions() {
        let limits: [(configured: NetworkDuration?, expected: NetworkDuration)] = [
            (nil, Constants.defaultMaxPTODuration),
            (.seconds(30), .seconds(30)),
        ]
        for isServer in [false, true] {
            for (configured, expected) in limits {
                let storage = TestNetworkProtocolStorage(context: .implicitContext)
                let (streamListener, _, _) = NetworkContext.implicitContext.onQueue {
                    storage.createTestQUICInstance()
                }
                guard let connection = storage.quicInstance(for: streamListener.base) else {
                    XCTFail("Failed to create a QUIC connection")
                    return
                }

                var parameters = Parameters()
                let quicOptions = QUICStreamProtocol.options()
                quicOptions.setProtocolInstance(streamListener.identifier)
                if let configured {
                    quicOptions.modifyConnectionOptions { $0.maxPTODuration = configured }
                }
                parameters.defaultStack.prepend(applicationProtocol: .quic(quicOptions))
                parameters.isServer = isServer
                let path = PathProperties(parameters: parameters)
                let local = Endpoint(hostname: "10.0.0.1", port: 4433)
                let remote = Endpoint(hostname: "10.0.0.2", port: 1234)

                let setUp = XCTestExpectation(description: "connection set up")
                connection.context.async {
                    do {
                        try connection.setup(remote: remote, local: local, parameters: parameters, path: path)
                    } catch {
                        XCTFail("Failed to set up the connection: \(error)")
                    }
                    XCTAssertEqual(
                        connection.maxPTODuration,
                        expected,
                        "Unexpected PTO limit for \(isServer ? "server" : "client") with \(String(describing: configured))"
                    )
                    setUp.fulfill()
                }
                wait(for: [setUp], timeout: 5.0)

                connection.context.onQueue {
                    if !connection.identifier.isNone {
                        connection.destroyFromExternalTest()
                    }
                    storage.releaseHeldInstances()
                }
            }
        }
    }

    /// Sets up a connection with the given DATAGRAM flow ID options, then runs `body` on its queue
    /// with the connection and the error setup threw, if any.
    private func withDatagramConnection(
        enableFlowID: Bool,
        quarterStreamID: Bool,
        _ body: (QUICConnection, (any Error)?) -> Void
    ) {
        let storage = TestNetworkProtocolStorage(context: .implicitContext)
        let (streamListener, _, _) = NetworkContext.implicitContext.onQueue {
            storage.createTestQUICInstance()
        }
        guard let connection = storage.quicInstance(for: streamListener.base) else {
            XCTFail("Failed to create a QUIC connection")
            return
        }

        let parameters = Parameters()
        let quicOptions = QUICStreamProtocol.options()
        quicOptions.setProtocolInstance(streamListener.identifier)
        quicOptions.modifyConnectionOptions {
            $0.datagramEnableFlowID = enableFlowID
            $0.datagramQuarterStreamID = quarterStreamID
        }
        parameters.defaultStack.prepend(applicationProtocol: .quic(quicOptions))
        let path = PathProperties(parameters: parameters)

        connection.context.onQueue {
            var setupError: (any Error)? = nil
            do {
                try connection.setup(remote: nil, local: nil, parameters: parameters, path: path)
            } catch {
                setupError = error
            }
            body(connection, setupError)
            if !connection.identifier.isNone {
                connection.destroyFromExternalTest()
            }
            storage.releaseHeldInstances()
        }
    }

    /// Only `datagramQuarterStreamID` decides whether DATAGRAM frames carry a flow ID.
    /// `datagramEnableFlowID` without it asks for allocated flow IDs, which are not supported.
    func testDatagramFlowIDRequiresQuarterStreamID() {
        let cases: [(enableFlowID: Bool, quarterStreamID: Bool)] = [
            (false, false), (false, true), (true, false), (true, true),
        ]
        for (enableFlowID, quarterStreamID) in cases {
            withDatagramConnection(enableFlowID: enableFlowID, quarterStreamID: quarterStreamID) {
                connection,
                error in
                let label = "datagramEnableFlowID \(enableFlowID), datagramQuarterStreamID \(quarterStreamID)"
                if enableFlowID && !quarterStreamID {
                    XCTAssertEqual(error as? NetworkError, NetworkError.posix(EINVAL), label)
                } else {
                    XCTAssertNil(error, label)
                    XCTAssertEqual(connection.datagramUseQuarterStreamID, quarterStreamID, label)
                }
            }
        }
    }

    /// With Quarter Stream IDs on, a datagram flow takes the Quarter Stream ID of its associated
    /// stream, and setup fails when there is no client-initiated bidirectional stream to derive it from.
    func testDatagramFlowSetupRequiresQuarterStreamID() {
        let cases: [(associatedStreamID: UInt64?, expectedFlowID: UInt64?)] = [
            (0, 0),
            (8, 2),
            (nil, nil),
            (1, nil),
            (2, nil),
            (6, nil),
            // Not a valid stream ID
            (QUICStreamID.maxValid + 1, nil),
        ]
        withDatagramConnection(enableFlowID: false, quarterStreamID: true) { connection, error in
            XCTAssertNil(error)
            for (associatedStreamID, expectedFlowID) in cases {
                let streamOptions = QUICStreamProtocol.options()
                streamOptions.modifyPerProtocolOptions {
                    $0.isDatagram = true
                    $0.associatedStreamID = associatedStreamID
                }
                guard let options = streamOptions.perProtocolOptions else {
                    XCTFail("No QUIC stream options")
                    return
                }
                var flow = QUICDatagramFlow(parent: connection, inbound: false)
                let label = "associated stream ID \(String(describing: associatedStreamID))"
                do {
                    try connection.setupNewDatagramFlow(&flow, with: options)
                    XCTAssertEqual(flow.flowID?.value, expectedFlowID, label)
                } catch {
                    XCTAssertNil(expectedFlowID, "\(label): \(error)")
                    XCTAssertEqual(error as? NetworkError, NetworkError.posix(EINVAL), label)
                }
                connection.fromExternal { eventContext in
                    flow.unregisterEventManager(in: &eventContext)
                }
            }
        }
    }

    /// A packet whose header protection can be removed but whose payload fails authentication is
    /// reported as undecryptable, carrying the last 16 bytes of the datagram as a candidate
    /// Stateless Reset token (RFC 9000 Section 10.3.1).
    func testParseUndecryptablePacketReturnsStatelessResetToken() {
        let destinationConnectionID = QUICConnectionID([0x83, 0x94, 0xc8, 0xf0, 0x3e, 0x51, 0x57, 0x08])!
        let statelessResetToken: [UInt8] = (0..<16).map { UInt8(0xA0 + $0) }
        // Packet number, payload and what would be the AEAD tag. None of it is valid ciphertext.
        let protectedPayload = [UInt8](repeating: 0x5A, count: 48) + statelessResetToken
        let bytes: [UInt8] =
            [
                0xc0,  // Long header, Initial
                0x00, 0x00, 0x00, 0x01,  // Version
                UInt8(destinationConnectionID.length),
            ] + destinationConnectionID.connectionID
            + [
                0x00,  // SCIL
                0x00,  // Token length
                0x40 | UInt8(protectedPayload.count >> 8), UInt8(protectedPayload.count & 0xff),  // Length
            ] + protectedPayload

        connection.context.onQueue {
            // Initial keys derived from the DCID, so header protection can be removed.
            self.connection.protector = Protector(
                isClient: false,
                destinationCID: destinationConnectionID,
                logPrefixer: LogPrefixer("[QUICConnectionTests]")
            )
            var parser = PacketParser(logPrefixer: LogPrefixer("[QUICConnectionTests]"))
            var frame = Frame(copyBuffer: bytes)
            defer {
                frame.finalize(success: true)
            }
            self.connection.fromExternal { eventContext in
                let parsedPacket = self.connection.withPacketParsingState { ack, stats, protector in
                    parser.parse(
                        frame: &frame,
                        connection: self.connection,
                        ack: &ack,
                        protector: &protector,
                        stats: &stats,
                        in: &eventContext
                    )
                }
                guard let parsedPacket else {
                    XCTFail("Expected an undecryptable packet, got nothing")
                    return
                }
                switch consume parsedPacket {
                case .failedDecryption(let token):
                    XCTAssertEqual(token, QUICStatelessResetToken(statelessResetToken))
                case .versionNegotiation:
                    XCTFail("Expected an undecryptable packet, got a VN packet")
                case .retry:
                    XCTFail("Expected an undecryptable packet, got a RETRY packet")
                case .protected:
                    XCTFail("Expected an undecryptable packet, got a protected packet")
                }
            }
            XCTAssertTrue(parser.framesReceived.isEmpty, "No frames must be parsed from an undecryptable packet")
        }
    }

    /// A Stateless Reset is built to look like a short header packet (RFC 9000 Section 10.3). Once
    /// 1-RTT keys are installed, the parser must get through header protection removal and report it
    /// as undecryptable, carrying the token from the end of the datagram.
    func testParseStatelessResetPacketReturnsToken() throws {
        let statelessResetToken = QUICStatelessResetToken((0..<16).map { UInt8(0xB0 + $0) })!
        // The reset's first byte and the header protection mask are both random, so the key phase
        // bit and the packet number length the parser decodes vary between packets.
        let resets = try (0..<64).map { _ in
            try QUICConnectionUtilities.createStatelessResetPacket(
                token: statelessResetToken,
                triggeringPacketLength: 100
            )
        }

        connection.context.onQueue {
            try? self.connection.setup(remote: nil, local: nil, parameters: nil, path: nil)
            self.connection.moveToConnectedFromExternalTest()
            self.connection.localCIDLength = 8
            self.connection.protector = Protector(
                isClient: true,
                destinationCID: QUICConnectionID(8),
                logPrefixer: LogPrefixer("[QUICConnectionTests]")
            )
            self.connection.protector.keyUpdate(
                for: .application,
                cipherSuite: .aesGCM128SHA256,
                secret: SymmetricKey(size: .bits256),
                isWrite: false
            )
            var parser = PacketParser(logPrefixer: LogPrefixer("[QUICConnectionTests]"))
            for reset in resets {
                var frame = Frame(copyBuffer: reset)
                defer {
                    frame.finalize(success: true)
                }
                self.connection.fromExternal { eventContext in
                    let parsedPacket = self.connection.withPacketParsingState { ack, stats, protector in
                        parser.parse(
                            frame: &frame,
                            connection: self.connection,
                            ack: &ack,
                            protector: &protector,
                            stats: &stats,
                            in: &eventContext
                        )
                    }
                    guard let parsedPacket else {
                        XCTFail("Expected an undecryptable packet, got nothing (first byte \(reset[0]))")
                        return
                    }
                    switch consume parsedPacket {
                    case .failedDecryption(let token):
                        XCTAssertEqual(token, statelessResetToken)
                    case .versionNegotiation:
                        XCTFail("Expected an undecryptable packet, got a VN packet")
                    case .retry:
                        XCTFail("Expected an undecryptable packet, got a RETRY packet")
                    case .protected:
                        XCTFail("Expected an undecryptable packet, got a protected packet")
                    }
                }
            }
            XCTAssertTrue(parser.framesReceived.isEmpty, "No frames must be parsed from a Stateless Reset")
        }
    }

    func testRepeatedEarlyDataAcceptanceKeepsReceivedPacketRecords() {
        connection.context.onQueue {
            self.connection.fromExternal { eventContext in
                self.connection.updateEarlyDataAccepted(true, in: &eventContext)
            }
            XCTAssertTrue(self.connection.earlyDataAccepted)

            let now = self.connection.now
            self.connection.withAckState {
                $0.append(packetNumberSpace: .applicationData, packetNumber: 2, now: now)
            }

            self.connection.fromExternal { eventContext in
                self.connection.updateEarlyDataAccepted(true, in: &eventContext)
            }

            let blocks = self.connection.withAckState {
                $0.blocksForPacketNumberSpace(packetNumberSpace: .applicationData)
            }
            XCTAssertEqual(blocks, 1, "A repeated early data report erased the received packet record")
        }
    }

    func testEarlyDataVerdictIsNotOverturned() {
        connection.context.onQueue {
            self.connection.fromExternal { eventContext in
                self.connection.updateEarlyDataAccepted(false, in: &eventContext)
                self.connection.updateEarlyDataAccepted(true, in: &eventContext)
            }
            XCTAssertFalse(self.connection.earlyDataAccepted)
        }
    }
}

@available(Network 0.1.0, *)
extension QUICConnection {
    /// Takes a client connection that has been set up through the states a handshake moves it
    /// through, to connected, without running the handshake.
    func moveToConnectedFromExternalTest() {
        for next: QUICConnectionState in [.idle, .initialSent, .handshake, .connected]
        where state.canTransition(to: next) {
            state = next
        }
    }
}

#endif
