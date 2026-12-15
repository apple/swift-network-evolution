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

import Synchronization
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

/// The datagrams one endpoint's bridge sent, with the time each was sent.
@available(Network 0.1.0, *)
final class QUICBridgeSentDatagrams: @unchecked Sendable {
    struct Datagram {
        let time: NetworkClock.Instant
        let firstByte: UInt8
        let size: Int

        /// The header form, the fixed bit and the long header packet type.
        var longHeaderType: UInt8 { firstByte & 0xf0 }
        var isInitial: Bool { longHeaderType == 0xc0 }
        var isHandshake: Bool { longHeaderType == 0xe0 }
    }

    // Read on the thread that runs the context. The mock scheduler is only used from that thread.
    private let scheduler: ManualScheduler?
    private let datagrams = Mutex<[Datagram]>([])

    init(_ harness: QUICTestHarness) {
        self.scheduler = harness.scheduler
    }

    var handler: BridgeObserveFrameHandler {
        { [self] firstByte, size in
            let time = self.scheduler?.now ?? .systemNow
            self.datagrams.withLock { $0.append(Datagram(time: time, firstByte: firstByte, size: size)) }
        }
    }

    /// For a bridge that reports only first bytes. It records a size of zero.
    var firstByteHandler: BridgeObserveFirstByteHandler {
        { [self] firstByte in
            let time = self.scheduler?.now ?? .systemNow
            self.datagrams.withLock { $0.append(Datagram(time: time, firstByte: firstByte, size: 0)) }
        }
    }

    var all: [Datagram] { datagrams.withLock { $0 } }
    var count: Int { datagrams.withLock { $0.count } }

    /// The time of the first datagram of each burst. Datagrams sent less than a millisecond after the one
    /// before them belong to the same burst, such as the two datagrams one PTO can send.
    var burstTimes: [NetworkClock.Instant] { Self.burstTimes(all[...]) }

    /// The time of the first datagram of each burst in `datagrams`, as `burstTimes` counts them.
    static func burstTimes(_ datagrams: ArraySlice<Datagram>) -> [NetworkClock.Instant] {
        var times: [NetworkClock.Instant] = []
        var last: NetworkClock.Instant?
        for datagram in datagrams {
            if let last, last.duration(to: datagram.time) < .milliseconds(1) {
                continue
            }
            times.append(datagram.time)
            last = datagram.time
        }
        return times
    }
}

/// A client attached to the bridge with no server behind it. The test plays the server: it reads the
/// client's state directly and injects the server's packets into the client's port.
@available(Network 0.1.0, *)
final class QUICLoneClient {
    let instance: QUICConnection
    let flow: NewStreamFlowHarness<TestStreamLinkageFamily>
    /// The error the client reported to the application, set by the flow's error callback.
    var reportedError: NetworkError?

    init(instance: QUICConnection, flow: NewStreamFlowHarness<TestStreamLinkageFamily>) {
        self.instance = instance
        self.flow = flow
    }

    /// The client's current DCID and SCID. Before the client receives a server packet, the DCID is its
    /// original DCID, from which both sides derive the Initial keys.
    var connectionIDs: (dcid: QUICConnectionID, scid: QUICConnectionID)? {
        instance.withCurrentPath { (path: inout QUICPath) -> (QUICConnectionID, QUICConnectionID)? in
            guard let dcid = path.dcid, let scid = path.scid else { return nil }
            return (dcid, scid)
        } ?? nil
    }
}

/// Attaches a client to the bridge, as `QUICTestHarness.quicHandshake` does, and starts its handshake.
/// Nothing listens on the server port, so every datagram the client sends is lost; `sent` still sees them.
@available(Network 0.1.0, *)
func startLoneQUICClient(
    _ harness: QUICTestHarness,
    clientOptions: ProtocolOptions<QUICProtocol> = QUICProtocol.options(),
    sent: QUICBridgeSentDatagrams
) throws -> QUICLoneClient {
    var result: QUICLoneClient?
    harness.onContext {
        guard
            let endpoint = harness.attachEndpoint(
                isServer: false,
                options: clientOptions,
                observeFrameHandler: sent.handler
            )
        else {
            return
        }
        let client = QUICLoneClient(instance: endpoint.instance, flow: endpoint.flow)
        endpoint.flow.waitForError { error in
            if let error {
                client.reportedError = error
            }
        }
        endpoint.flow.start()
        result = client
    }
    let client = try XCTUnwrap(result, "Failed to attach the client")
    harness.wait(until: { sent.count > 0 }, timeout: 5.0, "the client to send its first Initial")
    return client
}

@available(Network 0.1.0, *)
func stopLoneQUICClient(_ client: QUICLoneClient, _ harness: QUICTestHarness) {
    harness.onContext {
        client.flow.stop()
        client.flow.teardown()
        // The error callback holds the client, which holds the flow. The flow drops the callback only
        // when it reports an error, so clear it here for a client that stopped without one.
        client.flow.completions.error = nil
        harness.storage.releaseHeldInstances()
    }
    if let scheduler = harness.scheduler {
        XCTAssertTrue(
            scheduler.run(until: { scheduler.scheduledCount == 0 }, limit: .seconds(600)),
            "Timers were still armed ten minutes on"
        )
    }
}

/// An ACK frame acknowledging packet 0 only: largest 0, ACK delay 0, no additional ranges, first range 0.
let loneClientAckOfPacketZero: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x00]

/// Plays the server's first Initial: a packet sealed with the server's Initial keys, from a server
/// whose SCID is `serverConnectionID`, carrying `payload`.
@available(Network 0.1.0, *)
func injectLoneClientServerInitial(
    payload: [UInt8] = loneClientAckOfPacketZero,
    serverConnectionID: QUICConnectionID = QUICConnectionID(QUICConnectionID.defaultServerSCIDLength),
    to client: QUICLoneClient,
    _ harness: QUICTestHarness
) {
    harness.onContext {
        guard let (originalDCID, clientSCID) = client.connectionIDs else {
            XCTFail("The client has no connection IDs")
            return
        }
        guard
            let frame = sealTestInitialPacket(
                isClient: false,
                keyDCID: originalDCID,
                destinationConnectionID: clientSCID,
                sourceConnectionID: serverConnectionID,
                payload: payload,
                datagramSize: Constants.minimumInitialDatagramSize
            )
        else {
            return
        }
        BridgeDatagramProtocol.BridgeInstance.injectDatagram(frame, to: harness.clientPort)
    }
}

@available(Network 0.1.0, *)
final class SwiftNetworkQUICRetryTokenTests: NetTestCase {
    /// Plays a Retry from a server whose new SCID is `serverConnectionID`, addressed to the client and
    /// authenticated against `originalDCID`, or the client's current DCID when it is nil, and waits for
    /// the client to receive it.
    private func injectRetry(
        token: [UInt8],
        serverConnectionID: QUICConnectionID = QUICConnectionID(QUICConnectionID.defaultServerSCIDLength),
        originalDCID: QUICConnectionID? = nil,
        corruptTag: Bool = false,
        to client: QUICLoneClient,
        _ harness: QUICTestHarness,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let receivedBefore = client.instance.rxPacketCount
        harness.onContext {
            guard let (clientDCID, clientSCID) = client.connectionIDs else {
                XCTFail("The client has no connection IDs")
                return
            }
            do throws(QUICError) {
                let retry = try QUICRetryPacket(
                    destinationConnectionID: clientSCID,
                    sourceConnectionID: serverConnectionID,
                    originalDCID: originalDCID ?? clientDCID,
                    token: token
                )
                var bytes = try retry.serialize()
                if corruptTag {
                    bytes[bytes.count - 1] ^= 0x01
                }
                BridgeDatagramProtocol.BridgeInstance.injectDatagram(Frame(copyBuffer: bytes), to: harness.clientPort)
            } catch {
                XCTFail("Failed to build the Retry: \(error.info.description)")
            }
        }
        harness.wait(
            until: { client.instance.rxPacketCount > receivedBefore },
            timeout: 5.0,
            "the client to receive the Retry",
            file: file,
            line: line
        )
    }

    func testQUICInternalServerForceRetryDuringInitial() throws {
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions { $0.retry = true }
        serverOptions.modifyConnectionOptions {
            $0.sourceConnectionID = [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08]
        }

        QUICTestHarness().runQUICTest(
            serverOptions: serverOptions,
            afterHandshake: { harness in
                harness.onContext {
                    XCTAssertNotNil(
                        harness.state?.clientInstance.initialToken,
                        "Client should have an initial retry token"
                    )
                    // The server's token was reset after verifying the client token.
                    XCTAssertNil(
                        harness.state?.serverInstance.initialToken,
                        "Server must discard the retry token once validated, so it is never sent in an INITIAL"
                    )
                }
            }
        )
    }

    func testQUICInternalServerForceRetryDuringInitialWithGiantALPNList() throws {
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions { $0.retry = true }
        serverOptions.modifyConnectionOptions {
            $0.sourceConnectionID = [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08]
        }

        var alpnList = ["network_test"]
        for i in 0..<100 {
            alpnList.append("network_test_\(i)")
        }

        let clientOptions = QUICProtocol.options()
        var tlsOptions = clientOptions.tlsOptions
        tlsOptions.applicationProtocols = alpnList
        clientOptions.modifyTLSOptions { $0 = tlsOptions }

        QUICTestHarness().runQUICTest(
            clientOptions: clientOptions,
            serverOptions: serverOptions,
            afterHandshake: { harness in
                harness.onContext {
                    XCTAssertNotNil(
                        harness.state?.clientInstance.initialToken,
                        "Client should have an initial retry token"
                    )
                    // The server's token was reset after verifying the client token.
                    XCTAssertNil(
                        harness.state?.serverInstance.initialToken,
                        "Server must discard the retry token once validated, so it is never sent in an INITIAL"
                    )
                }
            }
        )
    }

    func testQUICInternalClientForceRetryDuringInitialFollowedByDataExchange() throws {
        let dataBlock: [UInt8] = Array("Hello World!".utf8)
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions { $0.retry = true }
        serverOptions.modifyConnectionOptions {
            $0.sourceConnectionID = [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08]
        }

        QUICTestHarness().runQUICTest(
            dataBlock: dataBlock,
            serverOptions: serverOptions,
            afterHandshake: { harness in
                harness.onContext {
                    XCTAssertNotNil(
                        harness.state?.clientInstance.initialToken,
                        "Client should have an initial retry token"
                    )
                    // The server's token was reset after verifying the client token.
                    XCTAssertNil(
                        harness.state?.serverInstance.initialToken,
                        "Server must discard the retry token once validated, so it is never sent in an INITIAL"
                    )
                }
            }
        )
    }

    // MARK: - Retry from a server the test plays

    // The server answers the client's first Initial with a Retry. The client must send a new full-size
    // Initial addressed to the Retry's SCID, keep its own SCID, store the token for its Initials, and accept a
    // server Initial protected with keys derived from the new DCID. RFC 9000 Section 17.2.5.3 forbids
    // resetting the packet number after a Retry, so the new Initial is packet 1.
    func testClientAnswersRetryWithTokenAndContinuesPacketNumbers() throws {
        let harness = QUICTestHarness()
        let sent = QUICBridgeSentDatagrams(harness)
        let client = try startLoneQUICClient(harness, sent: sent)
        defer { stopLoneQUICClient(client, harness) }

        let originalSCID = try XCTUnwrap(client.connectionIDs?.scid)
        harness.onContext {
            XCTAssertEqual(client.instance.protector.getPacketNumber(for: .initial), PacketNumber(1))
        }

        let token = (0..<16).map { UInt8($0 * 0x11) }
        let retrySCID = QUICConnectionID(QUICConnectionID.defaultServerSCIDLength)
        let sentBefore = sent.count
        injectRetry(token: token, serverConnectionID: retrySCID, to: client, harness)
        harness.wait(until: { sent.count > sentBefore }, timeout: 5.0, "the client to answer the Retry")

        harness.onContext {
            XCTAssertEqual(client.instance.state, .initialSent)
            XCTAssertEqual(client.instance.initialToken, token)
            XCTAssertEqual(client.connectionIDs?.dcid, retrySCID, "The new Initial must go to the Retry's SCID")
            XCTAssertEqual(client.connectionIDs?.scid, originalSCID, "The client must not change its SCID")
            XCTAssertEqual(
                client.instance.protector.getPacketNumber(for: .initial),
                PacketNumber(2),
                "The Initial that answers the Retry must be packet 1, not packet 0 again"
            )
        }
        let answer = try XCTUnwrap(sent.all.last)
        XCTAssertTrue(answer.isInitial)
        XCTAssertGreaterThanOrEqual(answer.size, Constants.minimumInitialDatagramSize)

        // An ACK of packet 1 only, the Initial that carried the token.
        injectLoneClientServerInitial(
            payload: [0x02, 0x01, 0x00, 0x00, 0x00],
            serverConnectionID: retrySCID,
            to: client,
            harness
        )
        harness.onContext {
            XCTAssertEqual(client.instance.state, .handshake, "The client did not accept the server's Initial")
            XCTAssertNil(client.instance.closeError)
        }
    }

    // The client accepts a Retry, then receives a second one. RFC 9000 Section 17.2.5.2 lets a client process
    // at most one Retry, so the client must discard the second and keep the first Retry's token and SCID.
    func testClientDiscardsSecondRetry() throws {
        let harness = QUICTestHarness()
        let sent = QUICBridgeSentDatagrams(harness)
        let client = try startLoneQUICClient(harness, sent: sent)
        defer { stopLoneQUICClient(client, harness) }

        let token: [UInt8] = Array(repeating: 0xa5, count: 16)
        let retrySCID = QUICConnectionID(QUICConnectionID.defaultServerSCIDLength)
        let originalDCID = try XCTUnwrap(client.connectionIDs?.dcid)
        var sentBefore = sent.count
        injectRetry(token: token, serverConnectionID: retrySCID, to: client, harness)
        harness.wait(until: { sent.count > sentBefore }, timeout: 5.0, "the client to answer the Retry")

        // Authenticated against the original DCID, as a second Retry from the same server would be.
        sentBefore = sent.count
        injectRetry(token: Array(repeating: 0x5a, count: 16), originalDCID: originalDCID, to: client, harness)
        harness.onContext {
            XCTAssertEqual(client.instance.initialToken, token)
            XCTAssertEqual(client.connectionIDs?.dcid, retrySCID)
            XCTAssertEqual(sent.count, sentBefore, "The client answered the second Retry")
        }
    }

    // The client receives a Retry whose integrity tag does not validate. RFC 9000 Section 17.2.5.2 requires
    // the client to discard it, so the client keeps its original DCID, has no token and sends nothing.
    func testClientDiscardsRetryWithInvalidIntegrityTag() throws {
        let harness = QUICTestHarness()
        let sent = QUICBridgeSentDatagrams(harness)
        let client = try startLoneQUICClient(harness, sent: sent)
        defer { stopLoneQUICClient(client, harness) }

        let originalDCID = try XCTUnwrap(client.connectionIDs?.dcid)
        let sentBefore = sent.count
        injectRetry(token: Array(repeating: 0xa5, count: 16), corruptTag: true, to: client, harness)
        harness.onContext {
            XCTAssertNil(client.instance.initialToken)
            XCTAssertEqual(client.connectionIDs?.dcid, originalDCID)
            XCTAssertEqual(client.instance.state, .initialSent)
            XCTAssertEqual(sent.count, sentBefore, "The client answered a Retry that failed authentication")
        }
    }

    // The client accepts the server's Initial, then receives a Retry. RFC 9000 Section 17.2.5.2 requires a
    // client that has processed an Initial from the server to discard any later Retry, so the client keeps
    // the server's SCID as its DCID, has no token and sends nothing in answer.
    func testClientDiscardsRetryAfterServerInitial() throws {
        let harness = QUICTestHarness()
        let sent = QUICBridgeSentDatagrams(harness)
        let client = try startLoneQUICClient(harness, sent: sent)
        defer { stopLoneQUICClient(client, harness) }

        let originalDCID = try XCTUnwrap(client.connectionIDs?.dcid)
        let serverSCID = QUICConnectionID(QUICConnectionID.defaultServerSCIDLength)
        injectLoneClientServerInitial(serverConnectionID: serverSCID, to: client, harness)
        harness.onContext {
            XCTAssertEqual(client.instance.state, .handshake)
            XCTAssertEqual(client.connectionIDs?.dcid, serverSCID)
        }

        let sentBefore = sent.count
        injectRetry(token: Array(repeating: 0xa5, count: 16), originalDCID: originalDCID, to: client, harness)
        harness.onContext {
            XCTAssertNil(client.instance.initialToken)
            XCTAssertEqual(client.connectionIDs?.dcid, serverSCID)
            XCTAssertEqual(client.instance.state, .handshake)
            XCTAssertEqual(sent.count, sentBefore, "The client answered a Retry after the server's Initial")
        }
    }

    // MARK: - NEW_TOKEN

    // After the handshake, the server sends a NEW_TOKEN frame. The client must keep the token, acknowledge
    // the packet and stay connected, and the echo that follows must complete. Swift QUIC keeps the token on
    // the connection and does not use it for later connections, so the test does not start a second one.
    func testClientKeepsTokenFromNewTokenFrame() {
        let token: [UInt8] = Array(repeating: 0xca, count: 8) + Array(repeating: 0xfe, count: 8)
        QUICTestHarness().runQUICTest(
            dataBlock: Array("Hello World!".utf8),
            afterHandshake: { harness in
                guard let client = harness.state?.clientInstance, let server = harness.state?.serverInstance else {
                    XCTFail("No client or server")
                    return
                }
                var packetNumber: PacketNumber?
                harness.onContext {
                    XCTAssertNil(client.newToken)
                    server.fromExternal { eventContext in
                        packetNumber = server.protector.getPacketNumber(for: .applicationData)
                        server.newToken = token
                        server.withPendingItems(for: .applicationData) { $0.newToken = true }
                        server.sendFrames(in: &eventContext)
                    }
                }
                harness.wait(until: { client.newToken == token }, timeout: 5.0, "the client to receive the token")
                guard let packetNumber else { return }
                harness.wait(
                    until: {
                        let largestAcked = server.largestAckedPacketNumber(space: .applicationData)
                        return largestAcked.value != Int.max && largestAcked >= packetNumber
                    },
                    timeout: 5.0,
                    "the client to acknowledge the NEW_TOKEN packet"
                )
                harness.onContext {
                    XCTAssertEqual(client.state, .connected)
                    XCTAssertNil(client.closeError)
                }
            }
        )
    }
}

#endif
#endif
#endif
