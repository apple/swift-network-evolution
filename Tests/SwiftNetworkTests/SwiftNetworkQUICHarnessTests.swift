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
@_spi(Essentials) @_spi(ProtocolProvider) import Network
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

#if canImport(Dispatch)
import Dispatch
#endif

#if IMPORT_SWIFTTLS
#if canImport(SwiftTLS)
@available(Network 0.1.0, *)
final class SwiftNetworkQUICHarnessTests: NetTestCase {

    // MARK: Handshake tests

    func testQUICHandshake() {
        QUICTestHarness().runQUICTest()
    }

    #if canImport(Dispatch)
    func testQUICHandshakeConcurrent() throws {
        // Threads need the system clock; a mock clock is driven from one thread.
        try XCTSkipUnless(QUICTestHarness.usesRealTime, "Needs the system clock")

        let context = NetworkContext(identifier: "concurrent")
        let queue = DispatchQueue(label: "concurrent queue", attributes: .concurrent)
        let group = DispatchGroup()
        for i in 0..<20 {
            group.enter()
            queue.async {
                QUICTestHarness(realTime: context).runQUICTest(identifier: "Concurrent\(i)")
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: DispatchTime.now() + .seconds(5)), .success)
    }
    #endif

    func testQUICHandshakeSequential() {
        // Successive connections on one `NetworkContext`, a single serial queue, must all complete.
        let shared = ManualTimeContext("concurrent")
        for i in 0..<20 {
            QUICTestHarness(manual: shared).runQUICTest(identifier: "Sequential\(i)")
        }
    }

    func testQUICHandshakeWithShortPackets() {
        let clientOptions = QUICProtocol.options()
        clientOptions.modifyConnectionOptions { $0.testSendingShortPackets = true }
        QUICTestHarness().runQUICTest(clientOptions: clientOptions)
    }

    func testQUICHandshakeWithGiantALPNList() {
        var alpnList = ["network_test"]
        for i in 0..<100 {
            alpnList.append("network_test_\(i)")
        }

        let clientOptions = QUICProtocol.options()
        var tlsOptions = clientOptions.tlsOptions
        tlsOptions.applicationProtocols = alpnList
        clientOptions.modifyTLSOptions { $0 = tlsOptions }

        QUICTestHarness().runQUICTest(clientOptions: clientOptions)
    }

    func testQUICHandshakeWithBadALPNList() {
        let clientOptions = QUICProtocol.options()
        var tlsOptions = clientOptions.tlsOptions
        tlsOptions.applicationProtocols = ["bad_alpn"]
        clientOptions.modifyTLSOptions { $0 = tlsOptions }

        QUICTestHarness().runQUICTest(
            expectHandshakeError: .init(quicTransportError: QUICTransportError(Int64(0x0100), "TLS error")!),
            timeout: 10.0,
            clientOptions: clientOptions
        )
    }

    // A server that advertises more than 2^60 initial bidirectional streams violates the
    // transport parameter limits, so the client closes from `reportReady` when TLS reports the
    // handshake as connected. Here that happens while the client is processing the server's
    // flight, so the close is deferred until the packet has been handled.
    func testQUICHandshakeWithInvalidServerTransportParameters() {
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions { $0.initialMaxStreamsBidirectional = Constants.maxStreamLimit + 1 }

        QUICTestHarness().runQUICTest(
            expectHandshakeError: .init(
                quicTransportError: QUICTransportError(.transportParameterError, "initial FC over limit")
            ),
            serverOptions: serverOptions
        )
    }

    #if EXPORT_SWIFTTLS
    // The same invalid transport parameters, but the client verifies the server asynchronously.
    // TLS then completes the handshake from its own async continuation rather than from inside
    // the client's packet processing, so `reportReady`, and the close it raises, runs while crypto
    // is still handling the connected event from TLS.
    func testQUICHandshakeWithInvalidServerTransportParametersAfterAsyncVerification() {
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions { $0.initialMaxStreamsBidirectional = Constants.maxStreamLimit + 1 }

        let clientOptions = QUICProtocol.options()
        var tlsOptions = clientOptions.tlsOptions
        tlsOptions.tlsOptions.asyncVerifier = AsyncVerifier(availableCertificateTypes: [.rawPublicKey]) { info in
            guard let deliverResult = info.deliverResult else {
                return .invalid(reason: "No way to deliver an async result")
            }
            // Deliver from off the context, as a real verifier would; the TLS instance has to
            // hop back onto the context itself.
            DispatchQueue.global().async {
                deliverResult(.valid)
            }
            return .waiting
        }
        clientOptions.modifyTLSOptions { $0 = tlsOptions }

        QUICTestHarness().runQUICTest(
            expectHandshakeError: .init(
                quicTransportError: QUICTransportError(.transportParameterError, "initial FC over limit")
            ),
            clientOptions: clientOptions,
            serverOptions: serverOptions
        )
    }
    #endif

    #if EXPORT_SWIFTTLS
    func testQUICHandshakeForceAES128() {
        let clientOptions = QUICProtocol.options()
        var tlsOptions = clientOptions.tlsOptions
        tlsOptions.tlsOptions.supportedCipherSuites = [.AES128GCM_SHA256]
        clientOptions.modifyTLSOptions { $0 = tlsOptions }

        let serverOptions = QUICProtocol.options()
        var serverTLSOptions = serverOptions.tlsOptions
        serverTLSOptions.tlsOptions.supportedCipherSuites = [.AES128GCM_SHA256]
        serverOptions.modifyTLSOptions { $0 = serverTLSOptions }

        QUICTestHarness().runQUICTest(
            clientOptions: clientOptions,
            serverOptions: serverOptions
        )
    }

    func testQUICHandshakeForceAES256() {
        let clientOptions = QUICProtocol.options()
        var tlsOptions = clientOptions.tlsOptions
        tlsOptions.tlsOptions.supportedCipherSuites = [.AES256GCM_SHA384]
        clientOptions.modifyTLSOptions { $0 = tlsOptions }

        let serverOptions = QUICProtocol.options()
        var serverTLSOptions = serverOptions.tlsOptions
        serverTLSOptions.tlsOptions.supportedCipherSuites = [.AES256GCM_SHA384]
        serverOptions.modifyTLSOptions { $0 = serverTLSOptions }

        QUICTestHarness().runQUICTest(
            clientOptions: clientOptions,
            serverOptions: serverOptions
        )
    }

    func testQUICHandshakeForceChaCha() {
        let clientOptions = QUICProtocol.options()
        var tlsOptions = clientOptions.tlsOptions
        tlsOptions.tlsOptions.supportedCipherSuites = [.chacha20Poly1305_SHA256]
        clientOptions.modifyTLSOptions { $0 = tlsOptions }

        let serverOptions = QUICProtocol.options()
        var serverTLSOptions = serverOptions.tlsOptions
        serverTLSOptions.tlsOptions.supportedCipherSuites = [.chacha20Poly1305_SHA256]
        serverOptions.modifyTLSOptions { $0 = serverTLSOptions }

        QUICTestHarness().runQUICTest(
            clientOptions: clientOptions,
            serverOptions: serverOptions
        )
    }

    func testQUICHandshakeNegotiateChaCha() {
        let clientOptions = QUICProtocol.options()
        var tlsOptions = clientOptions.tlsOptions
        tlsOptions.tlsOptions.supportedCipherSuites = [.chacha20Poly1305_SHA256]
        clientOptions.modifyTLSOptions { $0 = tlsOptions }

        let serverOptions = QUICProtocol.options()
        var serverTLSOptions = serverOptions.tlsOptions
        serverTLSOptions.tlsOptions.supportedCipherSuites = [.AES256GCM_SHA384, .chacha20Poly1305_SHA256]
        serverOptions.modifyTLSOptions { $0 = serverTLSOptions }

        QUICTestHarness().runQUICTest(
            clientOptions: clientOptions,
            serverOptions: serverOptions
        )
    }

    func testQUICHandshakeCiphersuiteMismatch() {
        let clientOptions = QUICProtocol.options()
        var tlsOptions = clientOptions.tlsOptions
        tlsOptions.tlsOptions.supportedCipherSuites = [.chacha20Poly1305_SHA256]
        clientOptions.modifyTLSOptions { $0 = tlsOptions }

        let serverOptions = QUICProtocol.options()
        var serverTLSOptions = serverOptions.tlsOptions
        serverTLSOptions.tlsOptions.supportedCipherSuites = [.AES256GCM_SHA384]
        serverOptions.modifyTLSOptions { $0 = serverTLSOptions }

        QUICTestHarness().runQUICTest(
            expectHandshakeError: .init(quicTransportError: QUICTransportError(Int64(0x0100), "TLS error")!),
            clientOptions: clientOptions,
            serverOptions: serverOptions
        )
    }
    #endif

    func testQUICHandshakeWithSCIDLength() {
        let clientOptions = QUICProtocol.options()
        clientOptions.modifyConnectionOptions { $0.sourceConnectionIDLength = 10 }
        QUICTestHarness().runQUICTest(clientOptions: clientOptions)
    }

    func testQUICHandshakeWithInitialServerSCID() {
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions { $0.initialSourceConnectionID = QUICConnectionID(10) }
        serverOptions.modifyConnectionOptions { $0.initialStatelessResetToken = QUICStatelessResetToken() }
        QUICTestHarness().runQUICTest(serverOptions: serverOptions)
    }

    func testQUICHandshakeWithManualServerCIDs() {
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions { $0.initialSourceConnectionID = QUICConnectionID(10) }
        serverOptions.modifyConnectionOptions { $0.initialStatelessResetToken = QUICStatelessResetToken() }
        serverOptions.modifyConnectionOptions { $0.disableAutomaticNewConnectionIDs = true }
        QUICTestHarness().runQUICTest(
            serverOptions: serverOptions,
            extraServerCIDs: [
                (QUICConnectionID(10), QUICStatelessResetToken()),
                (QUICConnectionID(10), QUICStatelessResetToken()),
                (QUICConnectionID(10), QUICStatelessResetToken()),
            ]
        )
    }

    func testQUICHandshakeWithDelay() {
        QUICTestHarness().runQUICTest(
            clientLinkDelay: .milliseconds(50),
            serverLinkDelay: .milliseconds(50)
        )
    }

    // MARK: Data transfer tests

    func testQUICEchoHelloWorld() {
        QUICTestHarness().runQUICTest(dataBlock: Array("Hello World!".utf8))
    }

    func testQUICEchoHelloWorldMultistream() {
        QUICTestHarness().runQUICTest(
            streamCount: 4,
            dataBlock: Array("Hello World!".utf8)
        )
    }

    func testQUICEchoHelloWorldMarkIdle() {
        QUICTestHarness().runQUICTest(
            dataBlock: Array("Hello World!".utf8),
            shouldMarkIdle: true
        )
    }

    func testQUICEchoHelloWorldMultistreamMarkIdle() {
        QUICTestHarness().runQUICTest(
            streamCount: 4,
            dataBlock: Array("Hello World!".utf8),
            shouldMarkIdle: true
        )
    }

    func testQUICEchoHelloWorldMultistreamWithMaxStreamsIncreasing() {
        // In this test the client should start with an initial max of 8 bidirectional streams.
        // We are telling the client to open 16 bidirectional streams and so the server should
        // detect that the client is about to hit the remote stream limit and provide a MAX_STREAMS
        // update to 16 streams so the client should be able finish opening all 16 streams.
        QUICTestHarness().runQUICTest(
            streamCount: 16,
            dataBlock: Array("Hello World!".utf8),
            sendMaxStreamUpdate: true
        )
    }

    func testQUICEchoHelloWorldMultistreamWithPendingStreams() {
        // In this test the client should start with an initial max streams of 8.
        // The client will open 8 streams and then open 1 more stream and have it go into pending because the client has reached its local max.
        // Send a MAX_STREAMS frame from the server to raise the client's stream limit and start the pending stream.
        // The pending stream should then go into ready and send / receive data.
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions { $0.initialMaxStreamsBidirectional = 8 }
        QUICTestHarness().runQUICServerTestForPendingBidirectional(
            dataBlock: Array("Hello World!".utf8),
            serverOptions: serverOptions
        )
    }

    func testQUIC50BidirectionalStreams() {
        // Server advertises that the client can open 50 bidirectional streams
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions { $0.initialMaxStreamsBidirectional = 50 }
        QUICTestHarness().runQUICTest(
            streamCount: 50,
            dataBlock: Array("Hello World!".utf8),
            serverOptions: serverOptions
        )
    }

    func testQUIC1000BidirectionalStreamsEcho1k() {
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions { $0.initialMaxStreamsBidirectional = 1000 }
        QUICTestHarness().runQUICTest(
            streamCount: 1000,
            blockSize: 1000,
            blockCount: 1,
            serverOptions: serverOptions
        )
    }

    func testQUICConnectionCloseError() {
        QUICTestHarness().runQUICTest(
            streamCount: 2,
            dataBlock: Array("Hello World!".utf8),
            applicationError: 10,  // PROTOCOL_VIOLATION
            applicationErrorReason: "QUIC Error thrown from test"
        )
    }

    func testStopLeavesNoTimerArmedOnAMockClock() {
        let manual = ManualTimeContext(#function)
        QUICTestHarness(manual: manual).runQUICTest(
            streamCount: 2,
            dataBlock: Array("Hello World!".utf8),
            applicationError: 10,  // PROTOCOL_VIOLATION
            applicationErrorReason: "QUIC Error thrown from test"
        )
        XCTAssertEqual(
            manual.scheduler.scheduledCount,
            0,
            "A timer left armed keeps its context, and so the scheduler, alive"
        )
    }

    func testQUICApplicationCloseError() {
        QUICTestHarness().runQUICTest(
            streamCount: 2,
            dataBlock: Array("Hello World!".utf8),
            applicationError: 102,  // Application specific error code (Not a code from ConnectionCloseError)
            applicationErrorReason: "Application error reason to test",
            sendApplicationCloseError: true
        )
    }

    func testQUICApplicationCloseErrorWithOverlappingCode() {
        QUICTestHarness().runQUICTest(
            streamCount: 2,
            dataBlock: Array("Hello World!".utf8),
            // Application specific error code (SHOULD *NOT* map to a code from ConnectionCloseError)
            applicationError: 8,
            applicationErrorReason: "Application error reason to test",
            sendApplicationCloseError: true
        )
    }

    func testQUICStreamResetError() {
        QUICTestHarness().runQUICTest(
            streamCount: 2,
            dataBlock: Array("Hello World!".utf8),
            sendFIN: false,  // Don't send a FIN, to allow the stream to reset
            applicationError: 10,  // Application error code
            sendStreamResetError: true
        )
    }

    func testQUICStreamStopSendingError() {
        QUICTestHarness().runQUICTest(
            streamCount: 2,
            dataBlock: Array("Hello World!".utf8),
            sendFIN: false,  // Don't send a FIN, to allow the stream to have stop-sending
            applicationError: 102,  // Application error code
            sendStreamStopSendingError: true
        )
    }

    func testQUICNewStreamRaceWithResetStream() {
        QUICTestHarness().runQUICNewStreamWithImmediateAbort(abortKind: .reset)
    }

    func testQUICNewStreamRaceWithStopSending() {
        QUICTestHarness().runQUICNewStreamWithImmediateAbort(abortKind: .stopSending)
    }

    func testQUICResetStreamFirstFrameOnNewStream() {
        QUICTestHarness().runQUICResetStreamFirstFrameOnNewStream()
    }

    func testQUICStopSendingFirstFrameOnNewStream() {
        QUICTestHarness().runQUICStopSendingFirstFrameOnNewStream()
    }

    func testQUICImplicitlyOpenedBidirectionalStreamsCountAsActive() {
        QUICTestHarness().runQUICImplicitlyOpenedStreamsCountAsActive(unidirectional: false)
    }

    func testQUICImplicitlyOpenedUnidirectionalStreamsCountAsActive() {
        QUICTestHarness().runQUICImplicitlyOpenedStreamsCountAsActive(unidirectional: true)
    }

    func testQUICLocalBidirectionalStreamsDoNotCountAgainstPeerLimit() {
        QUICTestHarness().runQUICImplicitlyOpenedStreamsCountAsActive(unidirectional: false, localStreamsFirst: 4)
    }

    func testQUICLocalUnidirectionalStreamsDoNotCountAgainstPeerLimit() {
        QUICTestHarness().runQUICImplicitlyOpenedStreamsCountAsActive(unidirectional: true, localStreamsFirst: 4)
    }

    func testQUICOutboundRoomFollowsQueuedData() {
        QUICTestHarness().runOutboundRoomFollowsQueuedData()
    }

    func testQUICOutboundRoomIsBoundedBeforeDataQueued() {
        QUICTestHarness().runOutboundRoomIsBoundedBeforeDataQueued()
    }

    func testQUICOutboundRoomOfStreamWithNothingQueuedIgnoresOtherStreams() {
        QUICTestHarness().runOutboundRoomOfStreamWithNothingQueuedIgnoresOtherStreams()
    }

    func testQUICOutboundRoomReturnsToStreamWaitingBehindOtherStreams() {
        QUICTestHarness().runOutboundRoomReturnsToStreamWaitingBehindOtherStreams()
    }

    func testQUICOutboundRoomReturnsToUnidirectionalStreamWaitingBehindOtherStreams() {
        QUICTestHarness().runOutboundRoomReturnsToStreamWaitingBehindOtherStreams(unidirectional: true)
    }

    #if canImport(SwiftNetwork)
    func testQUICRecoverySendAnnouncesReopenedRoom() {
        QUICTestHarness().runRecoverySendAnnouncesReopenedRoom()
    }

    /// A PTO sends one or two probe datagrams (RFC 9002 Section 6.2.4). A burst of the ordinary 40 packets
    /// puts bytes in flight that nothing acknowledges, since a probe goes out when the window is full.
    func testQUICProbeSendBurstsAtMostTwoPackets() {
        let probePacketCount = QUICTestHarness().runProbeSendWithQueuedData()
        XCTAssertEqual(probePacketCount, 2, "A probe must send exactly two packets when more is queued")
    }
    #endif

    #if canImport(SwiftNetwork)
    func testQUICPacedTransferRaisesMaximumSegmentSize() {
        guard
            let segmentSizes = QUICTestHarness().runPacedTransfer(
                totalBytes: 600_000,
                chunkSize: 6000,
                interval: .milliseconds(15)
            )
        else {
            XCTFail("The transfer did not complete")
            return
        }

        XCTAssertGreaterThan(
            segmentSizes.final,
            segmentSizes.initial,
            "Path MTU discovery must not depend on the length of the send queue"
        )
    }

    func testQUICIdleConnectionDoesNotProbePathMTUWhenTimerFires() {
        guard
            let segmentSizes = QUICTestHarness().runPacedTransfer(
                totalBytes: 2_000_000,
                chunkSize: 6000,
                interval: .milliseconds(15),
                startingSizeIsPathMaximum: true,
                pmtudUpdateInterval: .seconds(8),
                idleTime: .seconds(5)
            )
        else {
            XCTFail("The transfer did not complete")
            return
        }

        XCTAssertEqual(
            segmentSizes.final,
            segmentSizes.initial,
            "A connection that has gone idle must not probe when the path MTU timer fires"
        )
    }

    func testQUICEachPathMTUProbeIsPaidForBySubsequentBytes() {
        guard
            let segmentSizes = QUICTestHarness().runPacedTransfer(
                totalBytes: 2_500_000,
                chunkSize: 6000,
                interval: .milliseconds(15)
            )
        else {
            XCTFail("The transfer did not complete")
            return
        }

        XCTAssertEqual(
            segmentSizes.final,
            1272,
            "Each probe must wait for enough new bytes to pay for it; 1272 is the second probe size"
        )
    }

    func testQUICSmallMessagesDoNotProbePathMTU() {
        guard
            let segmentSizes = QUICTestHarness().runPacedTransfer(
                totalBytes: 700_000,
                chunkSize: 100,
                interval: .milliseconds(1)
            )
        else {
            XCTFail("The transfer did not complete")
            return
        }

        XCTAssertEqual(
            segmentSizes.final,
            segmentSizes.initial,
            "A connection that only sends small messages gains nothing from a larger MTU"
        )
    }

    func testQUICSmallPacedTransferDoesNotProbePathMTU() {
        guard
            let segmentSizes = QUICTestHarness().runPacedTransfer(
                totalBytes: 30_000,
                chunkSize: 6000,
                interval: .milliseconds(15)
            )
        else {
            XCTFail("The transfer did not complete")
            return
        }

        XCTAssertEqual(
            segmentSizes.final,
            segmentSizes.initial,
            "A connection that sends little must not probe the path"
        )
    }
    #endif

    func testQUICEmptyFinCleanCloseSendsFinNotReset() {
        QUICTestHarness().runEmptyFinCleanCloseSendsFinNotReset()
    }

    func testQUICResetStreamDoesNotAffectOppositeDirection() {
        QUICTestHarness().runQUICTest(
            streamCount: 1,
            dataBlock: Array("Hello World!".utf8),
            sendFIN: false,
            applicationError: 42,
            sendStreamResetError: true,
            verifyResetStreamHalfClosure: true
        )
    }

    // A RESET_STREAM ACKed before the peer's response ends must not keep either stream open.
    func testQUICResetStreamBeforeResponseClosesBothStreams() {
        QUICTestHarness().runQUICResetStreamBeforeResponse()
    }

    // The server resetting its send side instead of responding must also close both streams.
    func testQUICResetStreamInsteadOfResponseClosesBothStreams() {
        QUICTestHarness().runQUICResetStreamInsteadOfResponse()
    }

    // Both sides resetting, with the first RESET_STREAM ACKed before the second, must close both streams.
    func testQUICResetStreamFromBothSidesClosesBothStreams() {
        QUICTestHarness().runQUICResetStreamFromBothSides()
    }

    // MARK: Flow control credit for unread inbound bytes

    // Inbound bytes that the application never reads still consumed
    // connection-level flow control credit. Dropping the stream must return that
    // credit, or the connection-level receive window is permanently consumed and
    // the peer eventually cannot send at all.
    func testQUICDropUnreadInboundBytesReturnsFlowControlCredit() {
        QUICTestHarness().runQUICDropUnreadInboundBytesLoop()
    }

    // Control for the test above: the same loop, but the application drains the
    // bytes before aborting. Credit is returned through the normal read path, so
    // this must not stall. If both tests fail, the cause is not credit accounting.
    func testQUICReadInboundBytesBeforeAbortReturnsFlowControlCredit() {
        QUICTestHarness().runQUICDropUnreadInboundBytesLoop(readBeforeAbort: true)
    }

    // A single large drop, bigger than the whole advertised window, must also be
    // credited back rather than leaving the peer permanently blocked.
    func testQUICDropLargeUnreadInboundBlockReturnsFlowControlCredit() {
        QUICTestHarness().runQUICDropUnreadInboundBytesLoop(
            rounds: 6,
            chunkSize: 10_000,
            initialMaxData: 20_000
        )
    }

    // MARK: Closing a stream from inside ACK processing

    // Closing a stream with `stop()` sends a RESET_STREAM. Processing the peer's
    // ACK for it closes the stream, which flushes frames — re-entering
    // `sendFrames()` while `recovery` is still borrowed for ACK processing.
    func testQUICStopStreamWithUnreadBytesSurvivesResetAck() {
        QUICTestHarness().runQUICStopStreamAfterPeerWrite()
    }

    // The same close path, with the inbound bytes drained first: the re-entry does
    // not depend on there being unread data.
    func testQUICStopStreamAfterReadingSurvivesResetAck() {
        QUICTestHarness().runQUICStopStreamAfterPeerWrite(readBeforeStop: true)
    }

    func testQUICEcho40KiB() {
        QUICTestHarness().runQUICTest(blockSize: 10240, blockCount: 4)
    }

    func testQUICEcho40KiBBatched() {
        QUICTestHarness().runQUICTest(blockSize: 10240, blockCount: 4, shouldBatchSends: true)
    }

    #if canImport(SwiftNetwork)
    /// While the application batches its sends, the packets the connection receives are not answered
    /// on the spot: whatever is pending to send (control frames, and the ACK that goes with them) waits
    /// for the batch to end and goes out with what the application writes, instead of as a datagram of
    /// its own ahead of it.
    func testReceivedPacketsAreNotAnsweredDuringAnApplicationBatch() {
        let manual = ManualTimeContext(#function)
        QUICTestHarness(manual: manual).runQUICTest(
            streamCount: 1,
            blockSize: 1000,
            blockCount: 1,
            sendFIN: false,
            afterData: { harness in
                guard let state = harness.state else {
                    XCTFail("State must be non-nil")
                    return
                }
                let client = state.clientHarness.upperHarnesses[0]

                // Let anything left over from the echo settle, then start a batch on the receiving side
                // with a frame waiting to be sent, which is more than a lone ACK, so receiving
                // packets would send at once.
                harness.allow(.milliseconds(200))
                harness.flush()
                harness.onContext {
                    XCTAssertFalse(state.serverInstance.applicationPendingItems.ping)
                    state.serverHarness.invokeApplicationEvent(.outboundDataBatchStart)
                    state.serverInstance.applicationPendingItems.ping = true
                    XCTAssertTrue(client.write(Array(repeating: 0x2a, count: 2000)))
                }
                harness.allow(.milliseconds(2))
                harness.flush()

                // The packets arrived, and the frame is still waiting.
                var receivedBytes = 0
                var waitingDuringBatch = false
                harness.onContext {
                    receivedBytes = state.serverInstance.stats.connectionStatistics[.rxStreamBytes] ?? 0
                    waitingDuringBatch = state.serverInstance.applicationPendingItems.ping
                }
                XCTAssertGreaterThanOrEqual(receivedBytes, 2000, "the server received the client's data")
                XCTAssertTrue(waitingDuringBatch, "nothing is sent in answer to the packets during the batch")

                // The batch ends, and what was waiting goes out.
                harness.onContext { state.serverHarness.invokeApplicationEvent(.outboundDataBatchEnd) }
                harness.allow(.milliseconds(2))
                harness.flush()
                var waitingAfterBatch = true
                harness.onContext { waitingAfterBatch = state.serverInstance.applicationPendingItems.ping }
                XCTAssertFalse(waitingAfterBatch, "what was waiting goes out when the batch ends")
            }
        )
    }
    #endif

    #if canImport(SwiftNetwork)
    /// Whatever calls to send while the application batches, a lone ACK waits for the batch's end,
    /// even one that is due at once: the stream removal that follows a read, for one, asks to send.
    func testALoneAckIsHeldForAnApplicationBatchWhateverAsksToSend() {
        let manual = ManualTimeContext(#function)
        QUICTestHarness(manual: manual).runQUICTest(
            streamCount: 1,
            blockSize: 1000,
            blockCount: 1,
            sendFIN: false,
            afterData: { harness in
                guard let state = harness.state else {
                    XCTFail("State must be non-nil")
                    return
                }
                let client = state.clientHarness.upperHarnesses[0]
                let server = state.serverInstance

                harness.allow(.milliseconds(200))
                harness.flush()
                harness.onContext {
                    state.serverHarness.invokeApplicationEvent(.outboundDataBatchStart)
                    // The ACK for what arrives is due at once.
                    server.ack.ackAgressively()
                    XCTAssertTrue(client.write(Array(repeating: 0x2a, count: 500)))
                }
                harness.allow(.milliseconds(2))
                harness.flush()

                var sentBefore = 0
                var sentDuring = 0
                harness.onContext {
                    sentBefore = server.stats.connectionStatistics[.txPackets] ?? 0
                    XCTAssertTrue(server.applicationPendingItems.isAckOnly, "only an ACK is waiting")
                    XCTAssertGreaterThan(server.ack.immediateAcks, 0)
                    server.fromExternal { eventContext in
                        _ = server.sendFrames(in: &eventContext)
                    }
                    sentDuring = server.stats.connectionStatistics[.txPackets] ?? 0
                }
                XCTAssertEqual(sentDuring, sentBefore, "no ACK goes out on its own during the batch")

                var sentAfter = 0
                harness.onContext {
                    state.serverHarness.invokeApplicationEvent(.outboundDataBatchEnd)
                    sentAfter = server.stats.connectionStatistics[.txPackets] ?? 0
                }
                XCTAssertGreaterThan(sentAfter, sentBefore, "the held ACK goes out when the batch ends")
            }
        )
    }
    #endif

    #if canImport(SwiftNetwork)
    /// An ACK that is due at once because enough packets arrived, not because of reordering or a CE
    /// mark (`immediateAcks` stays 0), is held for the application batch and goes out when the batch
    /// ends, instead of waiting for the delayed-ACK timer.
    func testAnAckDueForThePacketCountGoesOutWhenAnApplicationBatchEnds() {
        let manual = ManualTimeContext(#function)
        QUICTestHarness(manual: manual).runQUICTest(
            streamCount: 1,
            blockSize: 1000,
            blockCount: 1,
            sendFIN: false,
            afterData: { harness in
                guard let state = harness.state else {
                    XCTFail("State must be non-nil")
                    return
                }
                let client = state.clientHarness.upperHarnesses[0]
                let server = state.serverInstance

                harness.allow(.milliseconds(200))
                harness.flush()
                harness.onContext {
                    XCTAssertEqual(server.ack.immediateAcks, 0)
                    state.serverHarness.invokeApplicationEvent(.outboundDataBatchStart)
                    // More than one packet's worth, so the ACK is due at once for the packet count.
                    XCTAssertTrue(client.write(Array(repeating: 0x2a, count: 3000)))
                }
                harness.allow(.milliseconds(2))
                harness.flush()

                var sentBefore = 0
                harness.onContext {
                    sentBefore = server.stats.connectionStatistics[.txPackets] ?? 0
                    XCTAssertGreaterThan(server.ack.unackedPacketCount, 1, "more than one packet arrived")
                    XCTAssertEqual(server.ack.immediateAcks, 0, "nothing forces an immediate ACK")
                    XCTAssertTrue(server.applicationPendingItems.isAckOnly, "only an ACK is waiting")
                }

                var sentAfter = 0
                harness.onContext {
                    state.serverHarness.invokeApplicationEvent(.outboundDataBatchEnd)
                    sentAfter = server.stats.connectionStatistics[.txPackets] ?? 0
                    XCTAssertFalse(server.applicationPendingItems.hasPendingItems, "the ACK went out")
                }
                XCTAssertGreaterThan(
                    sentAfter,
                    sentBefore,
                    "the ACK goes out when the batch ends, not when the delayed-ACK timer fires"
                )
            }
        )
    }
    #endif

    func testQUICEcho40KiBSmallReads() {
        QUICTestHarness().runQUICTest(blockSize: 10240, blockCount: 4, clientReadChunkSize: 1000)
    }

    func testQUICEcho40KiBWithDelay() {
        QUICTestHarness().runQUICTest(
            blockSize: 10240,
            blockCount: 4,
            clientLinkDelay: .milliseconds(50),
            serverLinkDelay: .milliseconds(50)
        )
    }

    func testQUICEcho40KiBNoPMTUD() {
        let clientOptions = QUICProtocol.options()
        clientOptions.modifyConnectionOptions { $0.pmtud = false }

        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions { $0.pmtud = false }

        QUICTestHarness().runQUICTest(
            blockSize: 10240,
            blockCount: 4,
            clientOptions: clientOptions,
            serverOptions: serverOptions
        )
    }

    func testQUICEcho40KiBMultistream() {
        QUICTestHarness().runQUICTest(streamCount: 4, blockSize: 10240, blockCount: 4)
    }

    func testQUICEcho40KiBMultistreamWithMetrics() {
        QUICTestHarness().runQUICTest(
            streamCount: 8,
            blockSize: 10240,
            blockCount: 8,
            validateMetrics: true
        )
    }

    func testQUIC13AutomaticStreams() {
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions { $0.initialMaxStreamsBidirectional = 5 }
        serverOptions.modifyConnectionOptions { $0.maximumConcurrentBidirectionalStreams = 5 }
        QUICTestHarness().runQUICTest(
            streamCount: 13,
            blockSize: 10240,
            blockCount: 4,
            serverOptions: serverOptions
        )
    }

    func testQUIC100AutomaticStreams() {
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions { $0.initialMaxStreamsBidirectional = 8 }
        serverOptions.modifyConnectionOptions { $0.maximumConcurrentBidirectionalStreams = 8 }
        QUICTestHarness().runQUICTest(
            streamCount: 100,
            blockSize: 10240,
            blockCount: 4,
            serverOptions: serverOptions
        )
    }

    func testQUICEcho100KiB() {
        QUICTestHarness().runQUICTest(blockSize: 10240, blockCount: 10)
    }

    // Good test for resuming the StreamSendBuffer at a particular index
    func testQUICEcho300KiB() {
        QUICTestHarness().runQUICTest(blockSize: 300, blockCount: 1000)
    }

    // 1MiB == 1,048,576, this is 1,024,000
    func testQUICEcho1MiB() {
        QUICTestHarness().runQUICTest(blockSize: 10240, blockCount: 100)
    }

    // ACKs should be bundled on outgoing STREAM frames rather than going out in their own
    // packet as much as possible, this test tracks that.
    func testQUICEcho1MiBAckBundling() {
        let observedPacketSizes = Mutex<[Int]>([])
        let observeFrameHandler: BridgeObserveFrameHandler = { firstByte, byteCount in
            // Identify short header packet to accumulate the total sizes at the end
            guard (firstByte & 0xC0) == 0x40 else { return }
            observedPacketSizes.withLock { $0.append(byteCount) }
        }

        QUICTestHarness().runQUICTest(
            blockSize: 10240,
            blockCount: 100,
            bridgeObserveFrameHandler: observeFrameHandler
        )

        let packetSizes = observedPacketSizes.withLock { $0 }
        XCTAssertFalse(packetSizes.isEmpty, "packetSizes should not be empty")

        // A standalone ACK (no STREAM data) fits comfortably under 100 bytes, but a
        // packet carrying STREAM data is padded out much closer to the path's MTU.
        let ackOnlySizeThreshold = 100
        let ackOnlyPacketCount = packetSizes.filter { $0 < ackOnlySizeThreshold }.count
        // A receiver ACKs every second ack-eliciting packet immediately (RFC 9000
        // Section 13.2.2), so an ACK goes out alone whenever no STREAM data is ready
        // at that point. Those must stay a small fraction of the packets.
        XCTAssertLessThan(
            ackOnlyPacketCount * 20,  // Fewer than 5% of packets, an arbitrary threshold
            packetSizes.count,
            "Most packets should bundle an ACK with STREAM data rather than going out alone"
        )
    }

    #if !NETWORK_PRIVATE
    // Note: These tests takes too long to in for automation
    // Changed to 30 seconds to give it leeway to run locally
    // This passes "swift test" built default, ie. non-release, after ~9sec
    // Built release "swift test -c release" it passes in ~0.15sec
    func testQUICEcho10MiB() {
        // This is big enough to hit MAX_STREAM_DATA limits/Congestion
        QUICTestHarness().runQUICTest(blockSize: 10_240, blockCount: 1024, timeout: 30.0)
    }

    #if !DEBUG
    // These tests are big enough to hit MAX_DATA limits/Congestion

    // Built release "swift test -c release" it passes in ~0.3sec
    func testQUICEcho20MiB() throws {
        try XCTSkipIf(true)
        QUICTestHarness().runQUICTest(blockSize: 10_240, blockCount: 2 * 1024, timeout: 1000.0)
    }

    // Built release "swift test -c release" it passes in ~1.5sec
    func testQUICEcho100MiB() throws {
        try XCTSkipIf(true)
        QUICTestHarness().runQUICTest(blockSize: 10_240, blockCount: 10_240, timeout: 2000.0)
    }

    // Built release "swift test -c release" it passes in ~15sec
    func testQUICEcho1GiB() throws {
        try XCTSkipIf(true)
        QUICTestHarness().runQUICTest(blockSize: 10_240, blockCount: 100 * 1_024, timeout: 20000.0)
    }
    #endif
    #endif

    // MARK: Loss tests

    func testQUICDrop1ClientPacket() {
        QUICTestHarness().runQUICTest(blockSize: 10240, blockCount: 4, clientDrops: .init(10))
    }

    func testQUICDrop1ServerPacket() {
        QUICTestHarness().runQUICTest(blockSize: 10240, blockCount: 4, serverDrops: .init(10))
    }

    func testQUICDrop2ClientPackets() {
        QUICTestHarness().runQUICTest(blockSize: 10240, blockCount: 4, clientDrops: .init(20...21))
    }

    func testQUICDrop2ServerPackets() {
        QUICTestHarness().runQUICTest(blockSize: 10240, blockCount: 4, serverDrops: .init(20...21))
    }

    func testQUICDrop10ClientPackets() {
        QUICTestHarness().runQUICTest(blockSize: 10240, blockCount: 4, clientDrops: .init(20...29))
    }

    func testQUICDrop10ServerPackets() {
        QUICTestHarness().runQUICTest(blockSize: 10240, blockCount: 4, serverDrops: .init(20...29))
    }

    func testQUICDropClientInitial() {
        QUICTestHarness().runQUICTest(blockSize: 1000, blockCount: 4, clientDrops: .init(0))
    }

    func testQUICDropServerInitial() {
        QUICTestHarness().runQUICTest(blockSize: 1000, blockCount: 4, serverDrops: .init(0))
    }

    func testQUICDropBothInitials() {
        QUICTestHarness().runQUICTest(
            blockSize: 5000,
            blockCount: 1,
            clientDrops: .init([0...1, 6...6]),
            serverDrops: .init([0...0])
        )
    }

    func testQUICDropServerHandshake() {
        QUICTestHarness().runQUICTest(blockSize: 1000, blockCount: 4, serverDrops: .init(1))
    }

    func testQUICDropServerInitialAndHandshake() {
        QUICTestHarness().runQUICTest(blockSize: 1000, blockCount: 4, serverDrops: .init([0...0, 3...3]))
    }

    func testQUICDropScenario1() {
        QUICTestHarness().runQUICTest(
            blockSize: 5000,
            blockCount: 1,
            clientDrops: .init([0...1]),
            serverDrops: .init([0...0, 2...3]),
            timeout: 10
        )
    }

    func testQUICDropScenario2() {
        QUICTestHarness().runQUICTest(
            blockSize: 5000,
            blockCount: 1,
            clientDrops: .init([3...3, 6...6]),
            serverDrops: .init([0...0, 2...2, 6...6]),
            timeout: 10
        )
    }

    /// The first byte of a long header packet with its low nibble masked off: the header form, the
    /// fixed bit and the packet type.
    private enum LongHeaderPacketType: UInt8 {
        case initial = 0xc0
        case handshake = 0xe0
    }

    /// Runs a handshake and checks that the client's PTO probe was a Handshake packet. The client must
    /// send a Handshake packet after its last Initial; otherwise it sends nothing the server can use to
    /// validate its address, and the server stays blocked by the anti-amplification limit. When
    /// `initialPacketsBeforeHandshake` is given, the client must send exactly that many Initial packets
    /// before its first Handshake packet; an extra Initial means the probe went in the wrong space.
    private func assertClientProbesInHandshakeSpace(
        clientDrops: DatagramDrops? = nil,
        serverDrops: DatagramDrops?,
        initialPacketsBeforeHandshake: Int? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let clientPacketTypes = Mutex<[LongHeaderPacketType?]>([])
        XCTAssertNoThrow(
            try QUICTestHarness().quicHandshake(
                clientLinkDelay: .milliseconds(10),
                serverLinkDelay: .milliseconds(10),
                clientDrops: clientDrops,
                serverDrops: serverDrops,
                timeout: 10,
                clientBridgeObserveFirstByteHandler: { firstByte in
                    clientPacketTypes.withLock { $0.append(LongHeaderPacketType(rawValue: firstByte & 0xf0)) }
                }
            ),
            file: file,
            line: line
        )
        let packetTypes = clientPacketTypes.withLock { $0 }
        guard let firstHandshake = packetTypes.firstIndex(of: .handshake) else {
            XCTFail("the client never sent a Handshake packet", file: file, line: line)
            return
        }
        XCTAssertFalse(
            packetTypes[firstHandshake...].contains(.initial),
            "the client sent an Initial after its first Handshake packet",
            file: file,
            line: line
        )
        if let initialPacketsBeforeHandshake {
            XCTAssertEqual(
                packetTypes[..<firstHandshake].filter { $0 == .initial }.count,
                initialPacketsBeforeHandshake,
                "the client's PTO probe must be a Handshake packet, not another Initial",
                file: file,
                line: line
            )
        }
    }

    // The server's first flight is lost, so the client receives only a late Handshake packet. It then
    // holds Handshake keys but no 1-RTT keys, and has nothing in flight. Its probe must be a Handshake
    // packet; otherwise it sends nothing, the server stays blocked by the anti-amplification limit, and
    // the handshake never completes.
    func testQUICDropClientProbesInHandshakeSpaceWithoutOneRTTKeys() {
        assertClientProbesInHandshakeSpace(
            clientDrops: .init(1...10),
            serverDrops: .init(1...5)
        )
    }

    // The server's Initial arrives but its Handshake flight is lost, so the client holds Handshake keys
    // without having received a Handshake packet, and has nothing in flight. Its PTO probe must be a
    // Handshake packet; otherwise it sends another Initial, which RFC 9002 Section 6.2.2.1 allows only
    // for a client without Handshake keys. The client sends its Initial and an Initial acknowledging the
    // server's Initial before the probe.
    func testQUICDropClientProbesInHandshakeSpaceWithHandshakeKeysButNoHandshakePacket() {
        assertClientProbesInHandshakeSpace(serverDrops: .init(1...3), initialPacketsBeforeHandshake: 2)
    }

    func testQUICDropScenario3() {
        QUICTestHarness().runQUICTest(
            blockSize: 5000,
            blockCount: 1,
            clientLinkDelay: .milliseconds(10),
            serverLinkDelay: .milliseconds(10),
            clientDrops: .init([1...7]),
            serverDrops: .init([1...9]),
            timeout: 15
        )
    }

    #if !os(Linux)
    func testQUICSevereDrops() throws {
        // Induce severe drops (100 in each direction) to heavily exercise recovery
        // The patterns of drops were generated randomly, but shown to hit pathological cases.
        // They are statically included here to ensure that behavior is hit consistently.
        let streamCount = 4
        let blockSize = 10240
        let blockCount = 100
        let clientDrops = DatagramDrops([
            35...39, 185...189,
            357...361, 413...417,
            446...450, 843...847,
            1002...1006, 1458...1462,
            1537...1541, 1578...1582,
            1858...1862, 1986...1990,
            2041...2045, 2205...2209,
            2236...2240, 2252...2256,
            2297...2301, 2446...2450,
            2855...2859, 2893...2897,
            2950...2954, 2953...2957,
            2955...2959, 3121...3125,
            3478...3482, 3567...3571,
            3584...3588, 3704...3708,
            3892...3896, 3912...3916,
        ])
        let serverDrops = DatagramDrops([
            90...94, 137...141,
            295...299, 536...540,
            738...742, 953...957,
            1143...1147, 1314...1318,
            1462...1466, 1536...1540,
            1539...1543, 1617...1621,
            1716...1720, 1841...1845,
            1912...1916, 1970...1974,
            2076...2080, 2393...2397,
            2573...2577, 2900...2904,
            3001...3005, 3099...3103,
            3165...3169, 3213...3217,
            3310...3314, 3311...3315,
            3367...3371, 3522...3526,
            3563...3567, 3594...3598,
        ])

        QUICTestHarness().runQUICTest(
            streamCount: streamCount,
            blockSize: blockSize,
            blockCount: blockCount,
            clientDrops: clientDrops,
            serverDrops: serverDrops,
            timeout: 20
        )
    }
    #endif

    func testQUICBlockClientPacketGeneration() {
        var clientDrops = DatagramDrops(10)
        clientDrops.blockPacketGeneration = true
        QUICTestHarness().runQUICTest(blockSize: 500000, blockCount: 1, clientDrops: clientDrops)
    }

    // MARK: Datagram tests

    func testQUICDatagramHelloWorld() {
        QUICTestHarness().runQUICTest(datagram: true, dataBlock: Array("Hello World!".utf8))
    }

    func testQUICDatagram1() {
        QUICTestHarness().runQUICTest(datagram: true, blockSize: 1000, blockCount: 1)
    }

    func testQUICDatagram10() {
        QUICTestHarness().runQUICTest(datagram: true, blockSize: 1000, blockCount: 10)
    }

    func testQUICDatagram10Batched() {
        // The batch is flushed at once, and two of these datagrams don't fit in one packet, so the
        // rest have to wait for the next packets rather than being dropped
        QUICTestHarness().runQUICTest(
            datagram: true,
            blockSize: 1000,
            blockCount: 10,
            shouldBatchSends: true
        )
    }

    func testQUICDatagramWithLargeInitialPacketSize() {
        let clientOptions = QUICProtocol.options()
        clientOptions.modifyConnectionOptions { $0.initialPacketSize = 1400 }

        let observedInitialPacketSizes = Mutex<[Int]>([])
        let observeFrameHandler: BridgeObserveFrameHandler = { firstByte, byteCount in
            // Verify initial packet
            guard (firstByte & 0xF0) == 0xC0 else { return }
            observedInitialPacketSizes.withLock { $0.append(byteCount) }
        }

        QUICTestHarness().runQUICTest(
            datagram: true,
            blockSize: 1000,
            blockCount: 10,
            clientOptions: clientOptions,
            bridgeObserveFrameHandler: observeFrameHandler
        )

        XCTAssertFalse(
            observedInitialPacketSizes.withLock { $0.isEmpty },
            "Should have observed at least one Initial packet"
        )
        XCTAssertEqual(observedInitialPacketSizes.withLock { $0.first }, 1400)
    }

    func testQUICDatagramRemoteMaxDatagramFrameSize() {
        QUICTestHarness().runQUICTest(
            datagram: true,
            blockSize: 1000,
            blockCount: 1,
            afterData: { harness in
                harness.onContext {
                    let clientMetadata: ProtocolMetadata<QUICProtocol>? = harness.state?.clientHarness.getMetadata()
                    XCTAssertNotNil(clientMetadata)
                    if let clientMetadata {
                        let clientRemoteSize = clientMetadata.connectionMetadata?.remoteMaxDatagramFrameSize
                        XCTAssertNotNil(clientRemoteSize)
                        XCTAssertEqual(clientRemoteSize, 65535)
                    }
                    let serverMetadata: ProtocolMetadata<QUICProtocol>? = harness.state?.serverHarness.getMetadata()
                    XCTAssertNotNil(serverMetadata)
                    if let serverMetadata {
                        let serverRemoteSize = serverMetadata.connectionMetadata?.remoteMaxDatagramFrameSize
                        XCTAssertNotNil(serverRemoteSize)
                        XCTAssertEqual(serverRemoteSize, 65535)
                    }
                }
            }
        )
    }

    // MARK: Unidirectional tests

    func testQUICHelloWorldUnidirectional() {
        QUICTestHarness().runQUICServerTestWithUnidirectionalStreams(
            streamCount: 4,
            dataBlock: Array("Hello World!".utf8),
            streamIDsToValidate: [2, 6, 10, 14]
        )
    }

    func testQUICHelloWorldUnidirectionalWithMaxStreamsUpdate() {
        // In this test the client should start with an initial max of 8 unidirectional streams.
        // We are telling the client to open 16 unidirectional streams so the server should
        // detect this and provide a MAX_STREAMS update to 16 and the client should be able to finish.
        QUICTestHarness().runQUICServerTestWithUnidirectionalStreams(
            streamCount: 16,
            dataBlock: Array("Hello World!".utf8),
            sendMaxStreamUpdate: true
        )
    }

    func testQUICHelloWorldUnidirectional50() {
        // Server advertises that the client can open 50 unidirectional streams
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions { $0.initialMaxStreamsUnidirectional = 50 }
        QUICTestHarness().runQUICServerTestWithUnidirectionalStreams(
            streamCount: 50,
            dataBlock: Array("Hello World!".utf8),
            serverOptions: serverOptions
        )
    }

    func testQUICHelloWorldUnidirectionalServerInitiated() {
        // Make sure that the server is able to initiate a outbound unidirectional stream to the client
        QUICTestHarness().runQUICServerInitiatedUnidirectionalStreams(
            streamCount: 2,
            dataBlock: Array("Hello World!".utf8),
            streamIDsToValidate: [3, 7]
        )
    }

    func testQUICHelloWorldUnidirectionalServerInitiated50() {
        // Make sure that the server is able to initiate 50 outbound unidirectional stream to the client
        // The client advertises that the server can open exactly 50 unidirectional streams
        let clientOptions = QUICProtocol.options()
        clientOptions.modifyConnectionOptions { $0.initialMaxStreamsUnidirectional = 50 }
        QUICTestHarness().runQUICServerInitiatedUnidirectionalStreams(
            streamCount: 50,
            dataBlock: Array("Hello World!".utf8),
            clientOptions: clientOptions
        )
    }

    func testQUICClientUnidirectionalAndBidirectionalStreams() {
        // This test opens unidirectional and bidirectional streams on the same connection, similar to how HTTP3 would.
        QUICTestHarness().runQUICTestUnidirectionalAndBidirectionalStreams(
            streamCount: 4,
            dataBlock: Array("Hello World!".utf8)
        )
    }

    /// Packets smaller than this are taken to be ACK-only, which are not padded.
    private static let ackOnlySizeThreshold = 100

    /// The 1-RTT packet sizes of an echo with this padding on both sides. PMTUD is off, and the
    /// echo stays inside the initial congestion window, so padding is not cut short.
    private func shortHeaderPacketSizes(
        withPadding padding: TrafficAnalysisDefenses.Padding
    ) -> [Int] {
        let observedPacketSizes = Mutex<[Int]>([])
        let observeFrameHandler: BridgeObserveFrameHandler = { firstByte, byteCount in
            guard (firstByte & 0xC0) == 0x40 else { return }
            observedPacketSizes.withLock { $0.append(byteCount) }
        }

        let clientOptions = QUICProtocol.options()
        clientOptions.modifyConnectionOptions {
            $0.trafficAnalysisDefenses.padding = padding
            $0.pmtud = false
        }
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions {
            $0.trafficAnalysisDefenses.padding = padding
            $0.pmtud = false
        }

        QUICTestHarness().runQUICTest(
            dataBlock: Array("Hello, traffic analysis!".utf8),
            clientOptions: clientOptions,
            serverOptions: serverOptions,
            bridgeObserveFrameHandler: observeFrameHandler
        )
        return observedPacketSizes.withLock { $0 }
    }

    func testQUICEchoTrafficAnalysisFixedSizePadding() {
        let packetSizes = shortHeaderPacketSizes(withPadding: .fixedSize(1100))
        XCTAssertTrue(packetSizes.contains(1100), "the echo's packets should be padded: \(packetSizes)")
        // ACK-only packets are not padded, and nothing in a small echo is larger.
        XCTAssertEqual(
            packetSizes.filter { $0 != 1100 && $0 >= Self.ackOnlySizeThreshold },
            [],
            "every 1-RTT packet but the ACK-only ones should be exactly 1100 bytes"
        )
    }

    func testQUICEchoTrafficAnalysisRoundUpPadding() {
        let packetSizes = shortHeaderPacketSizes(withPadding: .roundUp(toMultipleOf: 128))
        XCTAssertTrue(packetSizes.contains { $0 >= Self.ackOnlySizeThreshold }, "the echo's packets should be sent")
        XCTAssertEqual(
            packetSizes.filter { $0 % 128 != 0 && $0 >= Self.ackOnlySizeThreshold },
            [],
            "every 1-RTT packet but the ACK-only ones should be a multiple of 128 bytes"
        )
    }

    /// Runs an echo with chaff on the client, and returns the 1-RTT packet sizes sent while idle.
    ///
    /// Without padding, chaff packets are full size and the server's ACKs are small, so packets of
    /// 1200 bytes or more are chaff. PMTUD is off so that its probes are not counted. `whileIdle`
    /// runs after three idle seconds, followed by three more.
    private func idlePacketSizes(
        chaff: TrafficAnalysisDefenses.Chaff,
        padding: TrafficAnalysisDefenses.Padding? = nil,
        whileIdle: ((QUICTestHarness) -> Void)? = nil
    ) -> [Int] {
        let isIdle = Mutex(false)
        let idlePacketSizes = Mutex<[Int]>([])
        let observeFrameHandler: BridgeObserveFrameHandler = { firstByte, byteCount in
            guard (firstByte & 0xC0) == 0x40, isIdle.withLock({ $0 }) else { return }
            idlePacketSizes.withLock { $0.append(byteCount) }
        }

        let clientOptions = QUICProtocol.options()
        clientOptions.modifyConnectionOptions {
            $0.trafficAnalysisDefenses = .init(padding: padding, chaff: chaff)
            $0.pmtud = false
        }
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions {
            $0.trafficAnalysisDefenses.padding = padding
            $0.pmtud = false
        }

        QUICTestHarness().runQUICTest(
            dataBlock: Array("Hello, chaff!".utf8),
            clientOptions: clientOptions,
            serverOptions: serverOptions,
            afterData: { harness in
                isIdle.withLock { $0 = true }
                harness.allow(.seconds(3))
                if let whileIdle {
                    whileIdle(harness)
                    harness.allow(.seconds(3))
                }
            },
            bridgeObserveFrameHandler: observeFrameHandler
        )
        return idlePacketSizes.withLock { $0 }
    }

    func testQUICTrafficAnalysisChaffStopsAfterMaximum() {
        // Ten intervals pass while idle; chaff stops after five of them.
        let chaff = TrafficAnalysisDefenses.Chaff(
            interval: .milliseconds(300),
            maximumConsecutiveChaff: 5
        )
        let packetSizes = idlePacketSizes(chaff: chaff)
        let chaffPackets = packetSizes.filter { $0 >= 1200 }
        XCTAssertEqual(chaffPackets.count, 5, "chaff should be five full-size packets: \(packetSizes)")
    }

    func testQUICTrafficAnalysisChaffWithJitterStopsAfterMaximum() {
        let chaff = TrafficAnalysisDefenses.Chaff(
            interval: .milliseconds(300),
            jitter: .milliseconds(100),
            maximumConsecutiveChaff: 5
        )
        let packetSizes = idlePacketSizes(chaff: chaff)
        let chaffPackets = packetSizes.filter { $0 >= 1200 }
        XCTAssertEqual(chaffPackets.count, 5, "chaff should be five full-size packets: \(packetSizes)")
    }

    func testQUICTrafficAnalysisChaffIsPaddedLikeOtherPackets() {
        let chaff = TrafficAnalysisDefenses.Chaff(
            interval: .milliseconds(300),
            maximumConsecutiveChaff: 5
        )
        let packetSizes = idlePacketSizes(chaff: chaff, padding: .fixedSize(1100))
        // The chaff is padded to the fixed size; the server's ACKs of it are not padded.
        XCTAssertGreaterThanOrEqual(packetSizes.filter { $0 == 1100 }.count, 5, "the chaff should be on the wire")
        XCTAssertEqual(
            packetSizes.filter { $0 != 1100 && $0 >= Self.ackOnlySizeThreshold },
            [],
            "every idle 1-RTT packet but the ACK-only ones should be exactly 1100 bytes"
        )
    }

    func testQUICTrafficAnalysisChaffRestartsAfterRealTraffic() {
        let chaff = TrafficAnalysisDefenses.Chaff(
            interval: .milliseconds(300),
            maximumConsecutiveChaff: 3
        )
        let packetSizes = idlePacketSizes(chaff: chaff) { harness in
            // Chaff has stopped; real data starts it again from a count of zero.
            guard let clientStream = harness.createNewStream(identifier: "C2") else {
                XCTFail("Failed to create client stream")
                return
            }
            harness.onContext {
                _ = clientStream.write(Array("Hello again".utf8))
            }
        }
        // The data and the server's ACKs are small; each idle stretch ends in three chaff packets.
        XCTAssertEqual(packetSizes.filter { $0 >= 1200 }.count, 6, "chaff should run twice: \(packetSizes)")
    }
}
#endif
#endif
#endif
