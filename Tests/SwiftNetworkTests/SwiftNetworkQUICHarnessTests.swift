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
        // Runs on the system clock whichever clock the other tests use: a mock clock is driven from
        // one thread, and these handshakes run on many.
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

#if canImport(SwiftNetwork)
// Path MTU discovery on the harness's IPv4 loopback path. The probe sizes below are UDP payload
// sizes: the probed MTU minus 28 bytes of IPv4 and UDP headers. The client starts at 1200 bytes on
// an interface with an MTU of 1500, so every size in the MTU table between the two is probed. The
// harness only runs over IPv4, so these tests do not cover IPv6, whose headers take 48 bytes.
@available(Network 0.1.0, *)
extension SwiftNetworkQUICHarnessTests {

    /// The UDP payload sizes of the probes for the MTUs 1280, 1300, 1350, 1370, 1390, 1410, 1430,
    /// 1450, 1492 and 1500, which follow the starting MTU of 1228 in the MTU table.
    private static let pmtudProbeSizesTo1500 = [1252, 1272, 1322, 1342, 1362, 1382, 1402, 1422, 1464, 1472]

    // After the handshake the idle client probes every MTU in the table from 1280 to the interface MTU
    // of 1500, one probe at a time, each once the previous one is acknowledged. The search ends at
    // 1500 with a maximum segment size of 1472.
    func testProbesClimbTheMTUTableToTheInterfaceMTU() {
        pmtudRunHandshake { harness, client, probes in
            harness.wait(until: { !pmtudPathIsSearching(client) }, timeout: 10.0, "path MTU discovery to finish")
            XCTAssertEqual(probes.pmtudProbeSizes, Self.pmtudProbeSizesTo1500)
            XCTAssertEqual(pmtudMSS(client, harness), 1472)
        }
    }

    // The server's max_udp_payload_size transport parameter is 1400. The client probes up to an MTU
    // of 1410 (1382 bytes), then probes exactly 1400 bytes in place of the next MTU in the table,
    // 1430, and stops there with a maximum segment size of 1400.
    func testProbingStopsAtThePeerMaximumUDPPayloadSize() {
        let serverOptions = QUICProtocol.options()
        serverOptions.connectionOptions.maxUDPPayloadSize = 1400
        pmtudRunHandshake(serverOptions: serverOptions) { harness, client, probes in
            harness.wait(until: { !pmtudPathIsSearching(client) }, timeout: 10.0, "path MTU discovery to finish")
            XCTAssertEqual(probes.pmtudProbeSizes, [1252, 1272, 1322, 1342, 1362, 1382, 1400])
            XCTAssertEqual(pmtudMSS(client, harness), 1400)
        }
    }

    // Once the client has discovered an MTU of 1500, every datagram it sends is lost. It sends 1300
    // bytes of stream data, which fit in one 1472-byte packet, and the probe timer fires. The maximum
    // segment size stays at 1472 for the first three probe timeouts and drops to 1252 (an MTU of 1280)
    // on the fourth. Once datagrams get through again, the server receives every byte.
    func testFourthProbeTimeoutFallsBackToTheMinimumMTU() {
        pmtudRunBlackhole(streamBytes: 1300)
    }

    // As in the blackhole test above, but the client sends 1230 bytes, which fit in one packet at the
    // discovered MTU but not at the minimum MTU, so the data must be split over two packets after the
    // fallback. The server receives every byte.
    func testDataCloseToTheMinimumMTUIsSplitAfterTheFallback() {
        pmtudRunBlackhole(streamBytes: 1230)
    }

    // The client sends its Initial packets at 1322 bytes (an MTU of 1350), so it starts probing at the
    // next MTU in the table, 1370, and climbs to 1500. When a blackhole follows, the fourth probe
    // timeout drops the maximum segment size back to the initial size of 1322, not to 1252: the
    // connection never sets a maximum segment size below the one it started with.
    func testHighInitialPacketSizeProbesUpFromItAndFallsBackToIt() {
        let clientOptions = QUICProtocol.options()
        clientOptions.connectionOptions.initialPacketSize = 1322
        pmtudRunBlackhole(
            streamBytes: 1400,
            clientOptions: clientOptions,
            clientMTU: 1500,
            expectedProbeSizes: [1342, 1362, 1382, 1402, 1422, 1464, 1472],
            fallbackMSS: 1322
        )
    }

    // After the client has discovered an MTU of 1500, a packet too big message reports an MTU of 1300,
    // below the current MTU. The client drops its maximum segment size to 1252 (an MTU of 1280) at
    // once, and its next probe is for the reported MTU of 1300 (1272 bytes). RFC 8899, Section 4.6.2,
    // for BASE_PLPMTU <= PL_PTB_SIZE < PLPMTU: "The PLPMTU SHOULD be set to BASE_PLPMTU (the PLPMTU is
    // reduced to the BASE_PLPMTU to avoid unnecessary packet loss when a black hole is encountered)."
    func testPacketTooBigBelowTheCurrentMTUFallsBackAndProbesTheReportedMTU() {
        pmtudRunHandshake { harness, client, probes in
            harness.wait(until: { !pmtudPathIsSearching(client) }, timeout: 10.0, "path MTU discovery to finish")
            XCTAssertEqual(pmtudMSS(client, harness), 1472)
            let probesBefore = probes.pmtudProbeSizes.count

            harness.onContext {
                pmtudPacketTooBig(client, nextMTU: 1300)
            }
            XCTAssertEqual(pmtudMSS(client, harness), 1252)
            harness.wait(
                until: { probes.pmtudProbeSizes.count > probesBefore },
                timeout: 5.0,
                "a probe after the packet too big message"
            )
            XCTAssertEqual(probes.pmtudProbeSizes.dropFirst(probesBefore).first, 1272)
        }
    }

    // After the client has discovered an MTU of 1500, a packet too big message reports an MTU of 1227,
    // one byte less than the 1228-byte MTU that carries a 1200-byte UDP payload over IPv4. The client
    // must ignore it: its maximum segment size stays 1472 and it sends no probe. RFC 9000, Section
    // 14.2.1: "An endpoint MUST ignore an ICMP message that claims the PMTU has decreased below QUIC's
    // smallest allowed maximum datagram size."
    func testPacketTooBigBelowTheSmallestDatagramSizeIsIgnored() {
        pmtudRunHandshake { harness, client, probes in
            harness.wait(until: { !pmtudPathIsSearching(client) }, timeout: 10.0, "path MTU discovery to finish")
            let probesBefore = probes.pmtudProbeSizes.count

            harness.onContext {
                pmtudPacketTooBig(client, nextMTU: 1227)
            }
            _ = harness.reached({ false }, within: 2.0)
            XCTAssertEqual(pmtudMSS(client, harness), 1472)
            XCTAssertEqual(probes.pmtudProbeSizes.count, probesBefore, "No probe may follow an ignored message")
        }
    }

    // The client has confirmed an MTU of 1300 and its probe for 1350 is in flight when a packet too big
    // message reports an MTU of 1300. The search ends there: the acknowledgment of the 1350 probe
    // that follows does not raise the maximum segment size above 1272, and no further probe is sent.
    // RFC 8899, Section 5.2: "The state is exited to enter SEARCH_COMPLETE when the PROBE_COUNT
    // reaches MAX_PROBES, a validated PTB is received that corresponds to the last successfully probed
    // size (PL_PTB_SIZE = PLPMTU), or a probe of size MAX_PLPMTU is acknowledged (PLPMTU = MAX_PLPMTU)."
    //
    // The packet too big message is delivered when the client sends the 1350 probe (1322 bytes), not
    // when the test sees the MTU reach 1300. The MTU stays at 1300 only until the 1350 probe is
    // acknowledged, which on the system clock can happen between two polls of the test thread.
    func testPacketTooBigAtTheCurrentMTUEndsTheSearch() {
        let packetTooBig = PMTUDPacketTooBigOnProbe(probeSize: 1322, nextMTU: 1300)
        pmtudRunHandshake(packetTooBig: packetTooBig) { harness, client, probes in
            harness.wait(
                until: { packetTooBig.mtuWhenDelivered != nil },
                timeout: 10.0,
                "the packet too big message sent with the 1350 probe"
            )
            harness.onContext {
                XCTAssertEqual(packetTooBig.mtuWhenDelivered, 1300, "The 1300 probe was not acknowledged first")
                XCTAssertEqual(packetTooBig.searchingAfterDelivery, false, "The search did not end")
            }

            // Long enough for the 1350 probe to be acknowledged and for any further probe to go out.
            _ = harness.reached({ false }, within: 2.0)
            XCTAssertEqual(probes.pmtudProbeSizes, [1252, 1272, 1322])
            XCTAssertEqual(pmtudMSS(client, harness), 1272)
        }
    }

    /// Runs the handshake with the client starting at 1200 bytes on an interface with an MTU of 1500,
    /// and records what the client sends, then runs `body` with the client connection. With
    /// `packetTooBig`, the client also gets a packet too big message when it sends the probe that
    /// `packetTooBig` names.
    private func pmtudRunHandshake(
        clientOptions: ProtocolOptions<QUICProtocol> = QUICProtocol.options(),
        serverOptions: ProtocolOptions<QUICProtocol> = QUICProtocol.options(),
        clientMTU: Int = 1200,
        packetTooBig: PMTUDPacketTooBigOnProbe? = nil,
        body: @escaping (QUICTestHarness, QUICConnection, QUICBridgeSentDatagrams) -> Void
    ) {
        // These tests check that an idle connection probes, so the cost of a probe is not weighed
        // against the bytes it would save.
        clientOptions.connectionOptions.pmtudIgnoreCost = true
        let harness = QUICTestHarness()
        let sent = QUICBridgeSentDatagrams(harness)
        let record = sent.handler
        packetTooBig?.attach(to: harness)
        let observe: BridgeObserveFrameHandler = { firstByte, size in
            record?(firstByte, size)
            packetTooBig?.observe(firstByte: firstByte, size: size)
        }
        harness.runQUICTest(
            clientOptions: clientOptions,
            serverOptions: serverOptions,
            // `afterData` rather than `afterHandshake`: the harness counts the streams it opened
            // itself before `afterData` runs, and some tests open one of their own.
            afterData: { harness in
                guard let client = harness.state?.clientInstance else {
                    XCTFail("Client instance missing after handshake")
                    return
                }
                body(harness, client, sent)
            },
            bridgeObserveFrameHandler: observe,
            clientMTU: clientMTU,
            clientInterfaceMTU: 1500
        )
    }

    private func pmtudRunBlackhole(
        streamBytes: Int,
        clientOptions: ProtocolOptions<QUICProtocol> = QUICProtocol.options(),
        clientMTU: Int = 1200,
        expectedProbeSizes: [Int] = pmtudProbeSizesTo1500,
        fallbackMSS: Int = 1252
    ) {
        pmtudRunHandshake(clientOptions: clientOptions, clientMTU: clientMTU) { harness, client, probes in
            harness.wait(until: { !pmtudPathIsSearching(client) }, timeout: 10.0, "path MTU discovery to finish")
            XCTAssertEqual(probes.pmtudProbeSizes, expectedProbeSizes)
            XCTAssertEqual(pmtudMSS(client, harness), 1472)

            guard let clientStream = harness.createNewStream(identifier: "C1") else {
                XCTFail("Failed to create client stream")
                return
            }
            var serverStream: StreamUpperHarness<TestStreamLinkageFamily>?
            harness.onContext {
                harness.state?.serverHarness.waitForNewFlow {
                    serverStream = harness.state?.serverHarness.upperHarnesses.last
                }
            }

            // Every datagram the client sends from here on is lost, starting with the stream data.
            harness.onContext {
                harness.setClientDatagramDrops(DatagramDrops(0...Int.max - 1))
                XCTAssertTrue(clientStream.write([UInt8](repeating: 0x5a, count: streamBytes), sendFIN: true))
            }

            harness.wait(until: { pmtudPTOCount(client) >= 3 }, timeout: 10.0, "the probe timer to fire three times")
            XCTAssertEqual(pmtudMSS(client, harness), 1472, "The MSS fell back before the fourth PTO")
            harness.wait(until: { pmtudPTOCount(client) >= 4 }, timeout: 10.0, "the probe timer to fire a fourth time")
            XCTAssertEqual(pmtudMSS(client, harness), fallbackMSS, "The fourth PTO did not fall back")

            harness.onContext {
                harness.setClientDatagramDrops(nil)
            }
            var bytesReceived = 0
            harness.wait(
                until: {
                    while let read = serverStream?.readAndDrop(), read > 0 { bytesReceived += read }
                    return bytesReceived == streamBytes
                },
                timeout: 30.0,
                "the server to receive every byte"
            )
        }
    }
}

@available(Network 0.1.0, *)
extension QUICBridgeSentDatagrams {
    /// The sizes of the short header datagrams of at least 1200 bytes. After the handshake an idle client
    /// sends nothing else that large, and the server, which starts at its path maximum, sends no probes.
    fileprivate var pmtudProbeSizes: [Int] {
        all.filter { $0.firstByte & 0x80 == 0 && $0.size >= 1200 }.map(\.size)
    }
}

/// Delivers a packet too big message to the client when the client sends its first short header
/// datagram of `probeSize` bytes, before the server can receive that datagram.
///
/// The bridge calls observe handlers on the context from inside the client's send, before it queues
/// the datagram's delivery to the server. The message is queued on the same context queue from
/// there, so it reaches the client while the probe is in flight, whichever clock the test runs on.
@available(Network 0.1.0, *)
private final class PMTUDPacketTooBigOnProbe: @unchecked Sendable {
    private let probeSize: Int
    private let nextMTU: Int
    /// Set by `pmtudRunHandshake` before the handshake starts. Holds the harness that runs the client.
    private var harness: QUICTestHarness?
    /// Whether the probe has been seen. Read and written on the context only.
    private var probeSeen = false
    /// The client's path MTU just before the message, or `nil` until it is delivered. Read and
    /// written on the context only.
    private(set) var mtuWhenDelivered: Int?
    /// Whether the client was still searching just after the message. Read and written on the
    /// context only.
    private(set) var searchingAfterDelivery: Bool?

    init(probeSize: Int, nextMTU: Int) {
        self.probeSize = probeSize
        self.nextMTU = nextMTU
    }

    func attach(to harness: QUICTestHarness) {
        self.harness = harness
    }

    func observe(firstByte: UInt8, size: Int) {
        guard firstByte & 0x80 == 0, size == probeSize, !probeSeen, let harness else { return }
        probeSeen = true
        let nextMTU = self.nextMTU
        harness.context.async { [self] in
            guard let client = harness.state?.clientInstance else {
                XCTFail("The client is missing when its probe is sent")
                return
            }
            mtuWhenDelivered = pmtudCurrentPathMTU(client)
            pmtudPacketTooBig(client, nextMTU: nextMTU)
            searchingAfterDelivery = pmtudPathIsSearching(client)
        }
    }
}

@available(Network 0.1.0, *)
private func pmtudPathIsSearching(_ connection: QUICConnection) -> Bool {
    connection.withCurrentPath { (path: inout QUICPath) in path.pmtudIsSearching } ?? false
}

@available(Network 0.1.0, *)
private func pmtudCurrentPathMTU(_ connection: QUICConnection) -> Int {
    connection.withCurrentPath { (path: inout QUICPath) in path.pmtudState.currentPathMTU } ?? 0
}

/// Delivers a packet too big message reporting `nextMTU` for the connection's current path, the way
/// whatever receives ICMP would. Runs on the context.
@available(Network 0.1.0, *)
private func pmtudPacketTooBig(_ connection: QUICConnection, nextMTU: Int) {
    connection.fromExternal { eventContext in
        guard let pathID = connection.currentPathID else {
            XCTFail("Client path missing")
            return
        }
        connection.packetTooBigReceived(nextMTU: nextMTU, on: pathID, in: &eventContext)
    }
}

@available(Network 0.1.0, *)
private func pmtudPTOCount(_ connection: QUICConnection) -> Int {
    connection.withCurrentPath { (path: inout QUICPath) in path.recoveryState.PTOCount } ?? 0
}

@available(Network 0.1.0, *)
private func pmtudMSS(_ connection: QUICConnection, _ harness: QUICTestHarness) -> Int {
    var mss = 0
    harness.onContext {
        mss = connection.withCurrentPath { (path: inout QUICPath) in path.mss } ?? 0
    }
    return mss
}

// MARK: Flow control and stream limits

@available(Network 0.1.0, *)
extension SwiftNetworkQUICHarnessTests {

    /// Processes `frames` on the client as if one packet from the server had carried them, then
    /// finishes the packet the way the receive path does: inbound stream data goes to the
    /// application, and the frames the packet made pending are sent. Like the receive path, it
    /// stops at the first frame whose handler returns false, so the frames after it are not
    /// processed. Returns what each processed frame's handler returned.
    @discardableResult
    private func flowControlClientReceives(
        _ harness: QUICTestHarness,
        _ frames: [FlowControlServerFrame],
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> [Bool] {
        var results: [Bool] = []
        harness.onContext(
            {
                guard let client = harness.state?.clientInstance, let pathID = client.currentPathID else {
                    XCTFail("The client has no current path", file: file, line: line)
                    return
                }
                client.fromExternal { eventContext in
                    for frame in frames where !client.state.isTerminal {
                        let processed = client.processFrame(
                            frame.quicFrame,
                            packetNumberSpace: .applicationData,
                            pathID: pathID,
                            in: &eventContext
                        )
                        results.append(processed)
                        if !processed { break }
                    }
                    client.inboundStopping(path: pathID, in: &eventContext)
                }
            },
            file: file,
            line: line
        )
        return results
    }

    // MARK: RESET_STREAM

    // The server sends 2730 bytes on stream 0 and resets it with a final size of 8000, and then
    // resets it again with a final size of 2331. A second final size that differs from the one
    // already established must close the connection with FINAL_SIZE_ERROR.
    func testResetStreamWithADifferentFinalSizeClosesWithFinalSizeError() {
        QUICTestHarness().runQUICTest(afterData: { harness in
            guard harness.createNewStream(identifier: "C1") != nil else { return }
            self.flowControlClientReceives(
                harness,
                [
                    .stream(id: 0, offset: 0, length: 1365),
                    .stream(id: 0, offset: 1365, length: 1365),
                ]
            )
            self.flowControlClientReceives(harness, [.resetStream(id: 0, code: 100, finalSize: 8000)])
            harness.onContext {
                XCTAssertNil(harness.state?.clientInstance.closeError, "The first final size is valid")
            }

            self.flowControlClientReceives(harness, [.resetStream(id: 0, code: 100, finalSize: 2331)])
            harness.onContext {
                let closeError = harness.state?.clientInstance.closeError
                XCTAssertEqual(closeError?.code, QUICTransportError(.finalSizeError, "").code)
                XCTAssertEqual(
                    closeError?.reason,
                    "received final size different to already established final size"
                )
            }
        })
    }

    // The server sends 5460 bytes on stream 0 in four STREAM frames, and then resets the stream
    // with a final size of 5460. The application reads afterwards and must get each of the 5460
    // bytes exactly once, and the connection must count them once against its limit.
    func testDataReceivedBeforeResetStreamIsReadOnce() {
        QUICTestHarness().runQUICTest(afterData: { harness in
            guard let stream = harness.createNewStream(identifier: "C1") else { return }
            self.flowControlClientReceives(
                harness,
                [
                    .stream(id: 0, offset: 0, length: 1365),
                    .stream(id: 0, offset: 1365, length: 1365),
                ]
            )
            self.flowControlClientReceives(
                harness,
                [
                    .stream(id: 0, offset: 2730, length: 1365),
                    .stream(id: 0, offset: 4095, length: 1365),
                ]
            )
            self.flowControlClientReceives(harness, [.resetStream(id: 0, code: 100, finalSize: 5460)])

            XCTAssertEqual(
                harness.streamTestRead(stream, count: 5460, fin: false, "5460 bytes"),
                testPatternBytes(0..<5460)
            )
            harness.onContext {
                guard let client = harness.state?.clientInstance else { return }
                XCTAssertNil(client.closeError)
                XCTAssertEqual(client.flowControlState.totalInOrderInboundBytesRead, 5460)
            }
        })
    }

    // The server sends bytes 0..<1000 on stream 0, then a RESET_STREAM with a final size of 2000
    // that overtook bytes 1000..<2000, which arrive last. The late bytes must be dropped without
    // an error, so the application reads only the first 1000 bytes.
    func testStreamDataArrivingAfterResetStreamIsDropped() {
        QUICTestHarness().runQUICTest(afterData: { harness in
            guard let stream = harness.createNewStream(identifier: "C1") else { return }
            self.flowControlClientReceives(harness, [.stream(id: 0, offset: 0, length: 1000)])
            self.flowControlClientReceives(harness, [.resetStream(id: 0, code: 100, finalSize: 2000)])
            self.flowControlClientReceives(harness, [.stream(id: 0, offset: 1000, length: 1000)])

            XCTAssertEqual(
                harness.streamTestRead(stream, count: 1000, fin: false, "1000 bytes"),
                testPatternBytes(0..<1000)
            )
            harness.onContext {
                XCTAssertNil(harness.state?.clientInstance.closeError)
            }
        })
    }

    // The server sends 1000 bytes with FIN on stream 0 and, in the same packet, a RESET_STREAM
    // with the same final size of 1000. A RESET_STREAM that agrees with the final size the FIN
    // established is not an error, and the connection stays open.
    func testResetStreamWithTheFinalSizeOfAnEarlierFinIsAccepted() {
        QUICTestHarness().runQUICTest(afterData: { harness in
            guard harness.createNewStream(identifier: "C1") != nil else { return }
            self.flowControlClientReceives(
                harness,
                [
                    .stream(id: 0, offset: 0, length: 1000, fin: true),
                    .resetStream(id: 0, code: 100, finalSize: 1000),
                ]
            )
            harness.onContext {
                guard let client = harness.state?.clientInstance else { return }
                XCTAssertNil(client.closeError)
                XCTAssertFalse(client.state.isTerminal)
            }
        })
    }

    // The client opens unidirectional stream 2 and writes 100 bytes on it, and the server then
    // sends a RESET_STREAM for stream 2. Stream 2 is send-only for the client, so the client must
    // close the connection with STREAM_STATE_ERROR (RFC 9000, Section 19.4).
    func testResetStreamForSendOnlyStreamClosesWithStreamStateError() {
        QUICTestHarness().runQUICTest(afterData: { harness in
            let options = QUICProtocol.options()
            options.isUnidirectional = true
            guard let stream = harness.createNewStream(identifier: "C1", quicOptions: options) else { return }
            harness.onContext {
                XCTAssertNotNil(harness.state?.clientInstance.knownFlows[QUICStreamID(2)])
                XCTAssertTrue(stream.write(testPatternBytes(0..<100)))
            }
            self.flowControlClientReceives(harness, [.resetStream(id: 2, code: 0, finalSize: 100)])
            harness.onContext {
                XCTAssertEqual(
                    harness.state?.clientInstance.closeError?.code,
                    QUICTransportError(.streamStateError, "").code
                )
            }
        })
    }

    // MARK: Frames that are ignored must not drop the rest of the packet

    // A packet is acknowledged even when a frame handler returns false and the frames after it are
    // not processed, so the peer never sends those frames again. A frame that is stale or reordered
    // must therefore be ignored with its handler returning true. The tests below put such a frame
    // first in a packet and a MAX_DATA that raises the client's connection limit by 1000 last, and
    // check that the MAX_DATA is still applied.

    /// The connection limit the server has given the client. Must run on the context.
    private func frameLossClientMaxData(_ harness: QUICTestHarness) -> UInt64 {
        harness.streamTestClient.flowControlState.outboundMaxData
    }

    /// Opens a bidirectional stream from the client, stops it with error 0, and waits until the
    /// client has closed it and removed it from `knownFlows`. Returns the stream ID.
    private func frameLossOpenAndCloseClientStream(
        _ harness: QUICTestHarness,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> UInt32? {
        guard let clientStream = harness.createNewStream(identifier: "C1"),
            let streamID = harness.streamTestStreamID(clientStream)
        else {
            XCTFail("Failed to create client stream", file: file, line: line)
            return nil
        }
        harness.onContext {
            clientStream.stop(error: NetworkError(quicApplicationError: 0))
        }
        harness.wait(until: { clientStream.receivedDisconnected }, timeout: 4.0, "client stream to close")
        frameLossWaitUntilClientForgets(harness, streamID)
        return UInt32(streamID)
    }

    private func frameLossWaitUntilClientForgets(_ harness: QUICTestHarness, _ streamID: UInt64) {
        let client = harness.streamTestClient
        harness.wait(
            until: { client.knownFlows[QUICStreamID(UInt32(streamID))] == nil },
            timeout: 4.0,
            "client to forget the stream"
        )
    }

    // One packet carries a MAX_DATA one byte below the client's connection limit, then a MAX_DATA
    // that raises the limit by 1000. The first MAX_DATA is stale and must be ignored without an
    // error, and the second must still raise the limit.
    func testStaleMaxDataDoesNotDropTheRestOfThePacket() throws {
        let harness = QUICTestHarness()
        try harness.quicHandshake()
        let client = harness.streamTestClient
        var limit: UInt64 = 0
        harness.onContext { limit = self.frameLossClientMaxData(harness) }

        let results = flowControlClientReceives(harness, [.maxData(max: limit - 1), .maxData(max: limit + 1000)])
        XCTAssertEqual(results, [true, true])
        harness.onContext {
            XCTAssertNil(client.closeError)
            XCTAssertEqual(self.frameLossClientMaxData(harness), limit + 1000)
        }
        harness.stop()
    }

    // The client opens bidirectional stream 0 and closes it. One packet then carries a STREAM, a
    // MAX_STREAM_DATA and a STREAM_DATA_BLOCKED for stream 0, which are late retransmissions, and a
    // MAX_DATA. The three stream frames must be ignored without reopening the stream or closing the
    // connection, and the MAX_DATA must still be applied.
    func testFramesForClosedStreamDoNotDropTheRestOfThePacket() throws {
        let harness = QUICTestHarness()
        try harness.quicHandshake()
        guard let streamID = frameLossOpenAndCloseClientStream(harness) else { return }
        let client = harness.streamTestClient
        var limit: UInt64 = 0
        var flowsBefore = 0
        harness.onContext {
            limit = self.frameLossClientMaxData(harness)
            flowsBefore = client.flowCount
        }

        let results = flowControlClientReceives(
            harness,
            [
                .stream(id: streamID, offset: 0, length: 100),
                .maxStreamData(id: streamID, max: 1 << 40),
                .streamDataBlocked(id: streamID, limit: 0),
                .maxData(max: limit + 1000),
            ]
        )
        XCTAssertEqual(results, [true, true, true, true])
        harness.onContext {
            XCTAssertNil(client.closeError)
            XCTAssertEqual(client.flowCount, flowsBefore, "The client must not reopen the stream")
            XCTAssertEqual(self.frameLossClientMaxData(harness), limit + 1000)
        }
        harness.stop()
    }

    // The client sends 1000 bytes on unidirectional stream 2, and the server stops it, which makes the
    // client reset and close the stream. One packet then carries a late MAX_STREAM_DATA for stream 2
    // and a MAX_DATA. Stream 2 was created and closed, so the MAX_STREAM_DATA is stale and must be
    // ignored, not treated as one for a stream that was never created, and the MAX_DATA must still
    // be applied.
    func testMaxStreamDataForClosedSendOnlyStreamIsIgnored() throws {
        let harness = QUICTestHarness()
        try harness.quicHandshake()
        let options = QUICProtocol.options()
        options.isUnidirectional = true
        guard
            let (clientStream, serverStream) = harness.streamTestOpenStreamWithServerSide(
                firstWrite: Array(repeating: 0x61, count: 1000),
                quicOptions: options
            ),
            let streamID = harness.streamTestStreamID(clientStream)
        else { return }
        XCTAssertEqual(streamID, 2)
        _ = harness.streamTestServerStopsSending(clientStream, serverStream, code: 0)
        harness.wait(until: { clientStream.receivedDisconnected }, timeout: 4.0, "client stream to close")
        frameLossWaitUntilClientForgets(harness, streamID)
        let client = harness.streamTestClient
        var limit: UInt64 = 0
        harness.onContext { limit = self.frameLossClientMaxData(harness) }

        let results = flowControlClientReceives(
            harness,
            [.maxStreamData(id: UInt32(streamID), max: 1 << 40), .maxData(max: limit + 1000)]
        )
        XCTAssertEqual(results, [true, true])
        harness.onContext {
            XCTAssertNil(client.closeError)
            XCTAssertEqual(self.frameLossClientMaxData(harness), limit + 1000)
        }
        harness.stop()
    }

    // The client has not opened any unidirectional stream when the server sends MAX_STREAM_DATA for
    // stream 2. The client must close the connection with STREAM_STATE_ERROR (RFC 9000,
    // Section 19.10).
    func testMaxStreamDataForUncreatedLocalStreamClosesWithStreamStateError() throws {
        let harness = QUICTestHarness()
        try harness.quicHandshake()
        let client = harness.streamTestClient

        let results = flowControlClientReceives(harness, [.maxStreamData(id: 2, max: 1 << 40)])
        XCTAssertEqual(results, [false])
        harness.onContext {
            XCTAssertEqual(client.closeError?.code, QUICTransportError(.streamStateError, "").code)
        }
        harness.stop()
    }

    // The first frame the client receives for server-initiated bidirectional stream 1 is a
    // MAX_STREAM_DATA of 2^40, followed by a MAX_DATA in the same packet. The MAX_STREAM_DATA must
    // open the stream and set its send limit to 2^40, and the MAX_DATA must still be applied.
    func testMaxStreamDataThatOpensStreamSetsItsLimit() throws {
        let harness = QUICTestHarness()
        try harness.quicHandshake()
        let client = harness.streamTestClient
        var limit: UInt64 = 0
        harness.onContext { limit = self.frameLossClientMaxData(harness) }

        let results = flowControlClientReceives(
            harness,
            [.maxStreamData(id: 1, max: 1 << 40), .maxData(max: limit + 1000)]
        )
        XCTAssertEqual(results, [true, true])
        harness.onContext {
            XCTAssertNil(client.closeError)
            XCTAssertEqual(client.testStream(1) { $0.flowControlState.outboundMaxData }, 1 << 40)
            XCTAssertEqual(self.frameLossClientMaxData(harness), limit + 1000)
        }
        harness.stop()
    }

    // The first frame the client receives for server-initiated bidirectional stream 1 is a
    // STREAM_DATA_BLOCKED, followed by a MAX_DATA in the same packet. The STREAM_DATA_BLOCKED must
    // open the stream (RFC 9000, Section 3.2), and the MAX_DATA must still be applied.
    func testStreamDataBlockedThatOpensStreamDoesNotDropTheRestOfThePacket() throws {
        let harness = QUICTestHarness()
        try harness.quicHandshake()
        let client = harness.streamTestClient
        var limit: UInt64 = 0
        harness.onContext { limit = self.frameLossClientMaxData(harness) }

        let results = flowControlClientReceives(
            harness,
            [.streamDataBlocked(id: 1, limit: 0), .maxData(max: limit + 1000)]
        )
        XCTAssertEqual(results, [true, true])
        harness.onContext {
            XCTAssertNil(client.closeError)
            XCTAssertNotNil(client.flowIdentifier(forStreamID: QUICStreamID(1)))
            XCTAssertEqual(self.frameLossClientMaxData(harness), limit + 1000)
        }
        harness.stop()
    }

    // The client opens unidirectional stream 2, and the server sends a STREAM_DATA_BLOCKED for it.
    // Stream 2 is send-only for the client, so the client must close the connection with
    // STREAM_STATE_ERROR (RFC 9000, Section 19.13).
    func testStreamDataBlockedForSendOnlyStreamClosesWithStreamStateError() throws {
        let harness = QUICTestHarness()
        try harness.quicHandshake()
        let options = QUICProtocol.options()
        options.isUnidirectional = true
        guard harness.createNewStream(identifier: "C1", quicOptions: options) != nil else {
            XCTFail("Failed to create client stream")
            return
        }
        let client = harness.streamTestClient
        harness.onContext {
            XCTAssertNotNil(client.knownFlows[QUICStreamID(2)])
        }

        let results = flowControlClientReceives(harness, [.streamDataBlocked(id: 2, limit: 0)])
        XCTAssertEqual(results, [false])
        harness.onContext {
            XCTAssertEqual(client.closeError?.code, QUICTransportError(.streamStateError, "").code)
        }
        harness.stop()
    }

    // After the handshake, the client has decided to discard all CRYPTO frames because one did not
    // fit in its buffer. One packet then carries a CRYPTO frame and a MAX_DATA. The CRYPTO frame must
    // be discarded and the MAX_DATA must still be applied, because the packet is acknowledged
    // (RFC 9000, Section 7.5).
    func testDiscardedCryptoFrameDoesNotDropTheRestOfThePacket() throws {
        let harness = QUICTestHarness()
        try harness.quicHandshake()
        let client = harness.streamTestClient
        var limit: UInt64 = 0
        harness.onContext {
            limit = self.frameLossClientMaxData(harness)
            client.discardCryptoFrames = true
        }

        let results = flowControlClientReceives(
            harness,
            [.crypto(offset: 0, length: 100), .maxData(max: limit + 1000)]
        )
        XCTAssertEqual(results, [true, true])
        harness.onContext {
            XCTAssertNil(client.closeError)
            XCTAssertEqual(self.frameLossClientMaxData(harness), limit + 1000)
        }
        harness.stop()
    }

    // MARK: Sending against the peer's stream limit

    /// The server allows `streamLimit` bytes on each stream the client opens. The client writes
    /// `writes` while the link holds its packets back, so it sends exactly `streamLimit` bytes and a
    /// STREAM_DATA_BLOCKED. With `partialCredit`, a MAX_STREAM_DATA for that many bytes arrives
    /// next, and the client must send up to the new limit and a second STREAM_DATA_BLOCKED. Then
    /// the server's own MAX_STREAM_DATA opens the stream, and every byte must reach the server in
    /// order.
    private func flowControlRunSendBlockedByStreamLimit(
        streamLimit: UInt64,
        writes: [Int],
        partialCredit: UInt64? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions { $0.initialMaxStreamDataBidirectionalRemote = streamLimit }
        let total = writes.reduce(0, +)

        QUICTestHarness(manual: ManualTimeContext(#function)).runQUICTest(
            clientLinkDelay: .milliseconds(50),
            serverOptions: serverOptions,
            afterData: { harness in
                guard let clientStream = harness.createNewStream(identifier: "C1") else { return }

                var serverStream: StreamUpperHarness<TestStreamLinkageFamily>?
                harness.onContext {
                    harness.state?.serverHarness.waitForNewFlow {
                        serverStream = harness.state?.serverHarness.upperHarnesses.last
                    }
                    var offset = 0
                    for count in writes {
                        XCTAssertTrue(
                            clientStream.write(testPatternBytes(offset..<(offset + count))),
                            file: file,
                            line: line
                        )
                        offset += count
                    }
                }

                // Checks the send offset of the client's stream 0 and, unless it is nil, how many
                // STREAM_DATA_BLOCKED frames the client has sent.
                func checkStream(sendOffset: UInt64, blockedFrames: Int?) {
                    harness.onContext {
                        guard let client = harness.state?.clientInstance else { return }
                        let found: Void? = client.testStream(0) { stream in
                            XCTAssertEqual(stream.sendOffset, sendOffset, file: file, line: line)
                            guard let blockedFrames else { return }
                            XCTAssertTrue(stream.hasSentDataBlocked, file: file, line: line)
                            XCTAssertEqual(
                                client.stats[.txStreamDataBlockedFrames],
                                blockedFrames,
                                file: file,
                                line: line
                            )
                        }
                        XCTAssertNotNil(found, "The client has no stream 0", file: file, line: line)
                    }
                }

                // Only the peer's limit can be sent.
                checkStream(sendOffset: streamLimit, blockedFrames: 1)
                if let partialCredit {
                    self.flowControlClientReceives(
                        harness,
                        [.maxStreamData(id: 0, max: partialCredit)],
                        file: file,
                        line: line
                    )
                    checkStream(sendOffset: partialCredit, blockedFrames: 2)
                }

                harness.wait(
                    until: { serverStream != nil },
                    timeout: 5,
                    "the server to see the stream",
                    file: file,
                    line: line
                )
                guard let serverStream else { return }
                XCTAssertEqual(
                    harness.streamTestRead(
                        serverStream,
                        count: total,
                        fin: false,
                        "every byte",
                        file: file,
                        line: line
                    ),
                    testPatternBytes(0..<total),
                    file: file,
                    line: line
                )
                checkStream(sendOffset: UInt64(total), blockedFrames: nil)
            }
        )
    }

    // The server allows 5000 bytes on the stream and the client writes 10000. The client sends
    // 5000 bytes and STREAM_DATA_BLOCKED with a limit of 5000; once the server grants more, the
    // remaining 5000 bytes follow in order.
    func testWriteLargerThanStreamLimitWaitsForMaxStreamData() {
        flowControlRunSendBlockedByStreamLimit(streamLimit: 5000, writes: [10000])
    }

    // The server allows 100 bytes on the stream. The application writes 1400 bytes and then eight
    // more times, 7600 bytes in all, while the client has sent only 100 bytes and
    // STREAM_DATA_BLOCKED. Once the server grants more, all 7600 bytes reach it in the order written.
    func testWritesQueuedWhileBlockedByStreamLimitAreSentInOrder() {
        flowControlRunSendBlockedByStreamLimit(
            streamLimit: 100,
            writes: [1400, 1400, 200, 1200, 100, 400, 500, 400, 2000]
        )
    }

    // The server allows 10 bytes on the stream. The application writes 100 bytes and then eleven
    // more times, 6600 bytes in all, and the client sends 10 bytes and STREAM_DATA_BLOCKED with a
    // limit of 10. A MAX_STREAM_DATA of 99 makes it send 89 more and a second STREAM_DATA_BLOCKED
    // with a limit of 99. Once the server grants more, all 6600 bytes reach it in order.
    func testPartialMaxStreamDataIsUsedExactlyAndReportsBlockedAgain() {
        flowControlRunSendBlockedByStreamLimit(
            streamLimit: 10,
            writes: [100, 200, 100, 500, 200, 400, 100, 4000, 100, 200, 300, 400],
            partialCredit: 99
        )
    }

    // MARK: Stream limits

    // The server allows the client no unidirectional streams. The client opens one, which must wait
    // without a stream ID; once the server raises its limit with MAX_STREAMS_UNI, the stream opens as
    // stream 2, the client's first unidirectional stream, and its 100 bytes reach the server.
    func testUnidirectionalStreamOpensOnlyAfterMaxStreams() {
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions { $0.initialMaxStreamsUnidirectional = 0 }
        let request = testPatternBytes(0..<100)

        QUICTestHarness().runQUICTest(
            serverOptions: serverOptions,
            afterData: { harness in
                guard let state = harness.state else { return }
                let options = QUICProtocol.options()
                options.isUnidirectional = true
                guard
                    let clientStream = harness.createNewStream(
                        identifier: "C1",
                        quicOptions: options,
                        waitForConnected: false
                    )
                else { return }

                harness.allow(.milliseconds(100))
                harness.onContext {
                    let client = state.clientInstance
                    XCTAssertEqual(
                        client.unidirectionalStreams.pendingStartStreams.count,
                        1,
                        "The stream must wait for the peer's limit"
                    )
                    XCTAssertFalse(clientStream.receivedConnected)
                    XCTAssertNil(client.knownFlows[QUICStreamID(UInt32(2))])
                }

                var serverStream: StreamUpperHarness<TestStreamLinkageFamily>?
                harness.onContext {
                    state.serverHarness.waitForNewFlow {
                        serverStream = state.serverHarness.upperHarnesses.last
                    }
                    let server = state.serverInstance
                    server.fromExternal { eventContext in
                        server.updateMaxUnidirectionalStreamsFromApplication(10, in: &eventContext)
                    }
                }
                harness.wait(until: { clientStream.receivedConnected }, timeout: 5, "the stream to open")
                harness.onContext {
                    XCTAssertNotNil(state.clientInstance.knownFlows[QUICStreamID(UInt32(2))])
                    XCTAssertTrue(clientStream.write(request))
                }
                harness.wait(until: { serverStream != nil }, timeout: 5, "the server to see the stream")
                guard let serverStream else { return }
                XCTAssertEqual(
                    harness.streamTestRead(serverStream, count: request.count, fin: false, "the request"),
                    request
                )
            }
        )
    }
}

/// A frame the flow control tests hand to the client as if the server had sent it.
@available(Network 0.1.0, *)
private enum FlowControlServerFrame {
    /// `length` bytes starting at `offset`. Byte `n` of the stream has the value `n % 256`, so a
    /// reader can check that every byte arrived at its offset.
    case stream(id: UInt32, offset: UInt64, length: Int, fin: Bool = false)
    case resetStream(id: UInt32, code: UInt64, finalSize: UInt64)
    case stopSending(id: UInt32, code: UInt64)
    case maxStreamData(id: UInt32, max: UInt64)
    case maxData(max: UInt64)
    case streamDataBlocked(id: UInt32, limit: UInt64)
    /// `length` bytes of CRYPTO data starting at `offset`, in the application data space.
    case crypto(offset: UInt64, length: Int)

    var quicFrame: QUICFrame {
        switch self {
        case .stream(let id, let offset, let length, let fin):
            let data = testPatternBytes(Int(offset)..<(Int(offset) + length))
            return .stream(frame: FrameStreamReceived(id: QUICStreamID(id), offset: offset, data: data, isFinal: fin))
        case .resetStream(let id, let code, let finalSize):
            return .resetStream(frame: FrameResetStream(id: QUICStreamID(id), code: code, finalSize: finalSize))
        case .stopSending(let id, let code):
            return .stopSending(frame: FrameStopSending(id: QUICStreamID(id), code: code))
        case .maxStreamData(let id, let max):
            return .maxStreamData(frame: FrameMaxStreamData(id: QUICStreamID(id), max: max))
        case .maxData(let max):
            return .maxData(frame: FrameMaxData(max: max))
        case .streamDataBlocked(let id, let limit):
            return .streamDataBlocked(frame: FrameStreamDataBlocked(id: QUICStreamID(id), limit: limit))
        case .crypto(let offset, let length):
            let data = testPatternBytes(Int(offset)..<(Int(offset) + length))
            return .crypto(frame: FrameCrypto(packetNumberSpace: .applicationData, offset: offset, data: data))
        }
    }
}

@available(Network 0.1.0, *)
extension SwiftNetworkQUICHarnessTests {
    // MARK: Closing a stream

    // The client opens a bidirectional stream and stops it with no error before sending anything. The
    // peer must receive STOP_SENDING with code 0 and a zero-length FIN, not a RESET_STREAM, because
    // Swift QUIC closes a send side cleanly unless the application gives an error.
    func testStopOnFreshBidirectionalStreamSendsStopSendingAndFin() throws {
        let harness = QUICTestHarness()
        try harness.quicHandshake()
        guard let clientStream = harness.createNewStream(identifier: "C1"),
            let streamID = harness.streamTestStreamID(clientStream)
        else {
            XCTFail("Failed to create client stream")
            return
        }
        XCTAssertEqual(streamID, 0)
        let client = harness.streamTestClient
        let server = harness.streamTestServer

        var resetsBefore = 0
        harness.onContext {
            resetsBefore = client.stats[.txStreamResetFrames]
            clientStream.stop()
        }
        harness.wait(
            until: {
                let snapshot = harness.streamTestSnapshot(server, streamID)
                return snapshot?.receivedStopSending == true && snapshot?.finalSize != nil
            },
            timeout: 4.0,
            "server receives STOP_SENDING and FIN"
        )
        harness.onContext {
            let snapshot = harness.streamTestSnapshot(server, streamID)
            XCTAssertEqual(snapshot?.outboundApplicationError, 0, "STOP_SENDING must carry code 0")
            XCTAssertEqual(snapshot?.finalSize, 0, "The FIN must end the stream at offset 0")
            XCTAssertEqual(snapshot?.resetReceived, false, "A clean stop must not send RESET_STREAM")
            XCTAssertEqual(client.stats[.txStreamResetFrames], resetsBefore)
        }
        // The server answers STOP_SENDING with its own RESET_STREAM, which ends the client's receive side.
        harness.wait(until: { clientStream.receivedDisconnected }, timeout: 4.0, "client stream to close")
        harness.stop()
    }

    // The client opens a unidirectional stream and stops it with no error before sending anything. The
    // peer must receive only a zero-length FIN: no STOP_SENDING, because the client has no receive
    // side, and no RESET_STREAM.
    func testStopOnFreshUnidirectionalStreamSendsOnlyFin() throws {
        let harness = QUICTestHarness()
        try harness.quicHandshake()
        let options = QUICProtocol.options()
        options.isUnidirectional = true
        guard let clientStream = harness.createNewStream(identifier: "C1", quicOptions: options),
            let streamID = harness.streamTestStreamID(clientStream)
        else {
            XCTFail("Failed to create client stream")
            return
        }
        XCTAssertEqual(streamID, 2)
        let client = harness.streamTestClient
        let server = harness.streamTestServer

        var resetsBefore = 0
        var stopSendingsBefore = 0
        harness.onContext {
            resetsBefore = client.stats[.txStreamResetFrames]
            stopSendingsBefore = client.stats[.txStreamStopSendingFrames]
            clientStream.stop()
        }
        harness.wait(
            until: { harness.streamTestSnapshot(server, streamID)?.finalSize != nil },
            timeout: 4.0,
            "server receives FIN"
        )
        harness.onContext {
            let snapshot = harness.streamTestSnapshot(server, streamID)
            XCTAssertEqual(snapshot?.finalSize, 0)
            XCTAssertEqual(snapshot?.resetReceived, false)
            XCTAssertEqual(client.stats[.txStreamResetFrames], resetsBefore)
            XCTAssertEqual(client.stats[.txStreamStopSendingFrames], stopSendingsBefore)
        }
        harness.stop()
    }

    /// The client opens a bidirectional stream, sends `firstWrite` on it, which the peer reads, and then
    /// stops it with application error 40. The peer must receive STOP_SENDING with code 40 and RESET_STREAM
    /// with code 40 and a final size of the bytes sent.
    private func runStopWithError(firstWrite: [UInt8], file: StaticString = #filePath, line: UInt = #line) throws {
        let harness = QUICTestHarness()
        try harness.quicHandshake()
        guard
            let clientStream = firstWrite.isEmpty
                ? harness.createNewStream(identifier: "C1")
                : harness.streamTestOpenStreamWithServerSide(firstWrite: firstWrite)?.client,
            let streamID = harness.streamTestStreamID(clientStream)
        else {
            XCTFail("Failed to create client stream", file: file, line: line)
            return
        }
        let server = harness.streamTestServer

        harness.onContext {
            clientStream.stop(error: NetworkError(quicApplicationError: 40))
        }
        harness.streamTestWaitForReset(
            server,
            streamID,
            code: 40,
            finalSize: UInt64(firstWrite.count),
            file: file,
            line: line
        )
        harness.onContext {
            let snapshot = harness.streamTestSnapshot(server, streamID)
            XCTAssertEqual(snapshot?.receivedStopSending, true, file: file, line: line)
            XCTAssertEqual(snapshot?.outboundApplicationError, 40, "STOP_SENDING code", file: file, line: line)
        }
        harness.wait(until: { clientStream.receivedDisconnected }, timeout: 4.0, "client stream to close")
        harness.stop()
    }

    // The client opens a bidirectional stream and stops it with application error 40 before sending
    // anything. The peer must receive STOP_SENDING with code 40 and RESET_STREAM with code 40 and final
    // size 0.
    func testStopWithErrorOnFreshStreamSendsStopSendingAndResetStream() throws {
        try runStopWithError(firstWrite: [])
    }

    // The client sends 100 bytes on a bidirectional stream and then stops it with application error 40.
    // The peer must receive STOP_SENDING with code 40 and RESET_STREAM with code 40 and final size 100.
    func testStopWithErrorAfterSendingSendsResetStreamWithSentSize() throws {
        try runStopWithError(firstWrite: Array(repeating: 0x61, count: 100))
    }

    // The client sends 100 bytes with FIN, the peer acknowledges them, and the client then stops the
    // stream with application error 0. The send side is in Data Recvd, so only STOP_SENDING may go out.
    func testStopWithErrorAfterFinAcknowledgedSendsOnlyStopSending() throws {
        let harness = QUICTestHarness()
        try harness.quicHandshake()
        guard let clientStream = harness.createNewStream(identifier: "C1"),
            let streamID = harness.streamTestStreamID(clientStream)
        else {
            XCTFail("Failed to create client stream")
            return
        }
        let client = harness.streamTestClient
        let server = harness.streamTestServer

        harness.onContext {
            XCTAssertTrue(clientStream.write(Array(repeating: 0x61, count: 100), sendFIN: true))
        }
        harness.wait(
            until: { harness.streamTestSnapshot(client, streamID)?.sendState == .dataReceived },
            timeout: 4.0,
            "the peer to acknowledge the FIN"
        )

        var resetsBefore = 0
        harness.onContext {
            resetsBefore = client.stats[.txStreamResetFrames]
            clientStream.stop(error: NetworkError(quicApplicationError: 0))
        }
        harness.wait(
            until: { harness.streamTestSnapshot(server, streamID)?.receivedStopSending == true },
            timeout: 4.0,
            "server receives STOP_SENDING"
        )
        harness.onContext {
            let snapshot = harness.streamTestSnapshot(server, streamID)
            XCTAssertEqual(snapshot?.outboundApplicationError, 0)
            XCTAssertEqual(snapshot?.resetReceived, false, "The client must not reset a finished send side")
            XCTAssertEqual(snapshot?.finalSize, 100)
            XCTAssertEqual(client.stats[.txStreamResetFrames], resetsBefore)
        }
        harness.stop()
    }

    // The server opens a bidirectional stream and sends 100 bytes with FIN; the client reads them all
    // and then stops the stream with application error 0. The receive side is in Data Read, so only
    // RESET_STREAM with final size 0 may go out.
    func testStopWithErrorAfterReadingFinSendsOnlyResetStream() throws {
        let harness = QUICTestHarness()
        try harness.quicHandshake()
        guard
            let (clientStream, _) = harness.streamTestOpenStreamWithServerSide(
                firstWrite: Array(repeating: 0x61, count: 100),
                fin: true,
                serverInitiated: true
            ),
            let streamID = harness.streamTestStreamID(clientStream)
        else { return }
        XCTAssertEqual(streamID, 1)
        let client = harness.streamTestClient
        let server = harness.streamTestServer
        harness.onContext {
            XCTAssertEqual(harness.streamTestSnapshot(client, streamID)?.receiveState, .dataRead)
        }

        var stopSendingsBefore = 0
        harness.onContext {
            stopSendingsBefore = client.stats[.txStreamStopSendingFrames]
            clientStream.stop(error: NetworkError(quicApplicationError: 0))
        }
        harness.streamTestWaitForReset(server, streamID, code: 0, finalSize: 0)
        harness.onContext {
            let snapshot = harness.streamTestSnapshot(server, streamID)
            XCTAssertEqual(snapshot?.receivedStopSending, false, "The client must not stop a finished receive side")
            XCTAssertEqual(client.stats[.txStreamStopSendingFrames], stopSendingsBefore)
        }
        harness.wait(until: { clientStream.receivedDisconnected }, timeout: 4.0, "client stream to close")
        harness.stop()
    }

    // MARK: Receiving STOP_SENDING

    // The client sends 1000 bytes and the peer stops the client's sending with code 100. The client
    // must answer with RESET_STREAM (code 100, final size 1000), send no more STREAM frames on the
    // stream, and still receive the 1000 bytes the peer sends afterwards. Swift QUIC copies the code
    // from STOP_SENDING, as RFC 9000 Section 3.5 recommends: "An endpoint SHOULD copy the error code
    // from the STOP_SENDING frame to the RESET_STREAM frame it sends, but it can use any application
    // error code."
    func testStopSendingResetsSendSideAndKeepsReceiveSideOpen() throws {
        let harness = QUICTestHarness()
        try harness.quicHandshake()
        guard
            let (clientStream, serverStream) = harness.streamTestOpenStreamWithServerSide(
                firstWrite: Array(repeating: 0x61, count: 1000)
            ),
            let streamID = harness.streamTestStreamID(clientStream)
        else { return }

        let abortError = harness.streamTestServerStopsSending(clientStream, serverStream, code: 100)
        XCTAssertEqual(abortError?.quicApplicationError, 100)
        harness.streamTestWaitForReset(harness.streamTestServer, streamID, code: 100, finalSize: 1000)
        harness.streamTestAssertWriteNotSent(clientStream, "No STREAM frame may follow RESET_STREAM")

        harness.onContext {
            XCTAssertTrue(serverStream.write(Array(repeating: 0x63, count: 1000)))
        }
        let received = harness.streamTestRead(clientStream, count: 1000, fin: false, "client reads after STOP_SENDING")
        XCTAssertEqual(received, Array(repeating: 0x63, count: 1000))
        harness.onContext {
            XCTAssertFalse(clientStream.receivedDisconnected, "The receive side is still open")
        }
        harness.stop()
    }

    // The client sends 1000 bytes, the peer stops the client's sending with code 100 and then sends
    // 1000 bytes with FIN. The client must still read all of it, and the stream closes once it has.
    func testStopSendingThenFinClosesStreamAfterRead() throws {
        let harness = QUICTestHarness()
        try harness.quicHandshake()
        guard
            let (clientStream, serverStream) = harness.streamTestOpenStreamWithServerSide(
                firstWrite: Array(repeating: 0x61, count: 1000)
            ),
            let streamID = harness.streamTestStreamID(clientStream)
        else { return }

        _ = harness.streamTestServerStopsSending(clientStream, serverStream, code: 100)
        harness.streamTestWaitForReset(harness.streamTestServer, streamID, code: 100, finalSize: 1000)
        harness.onContext {
            XCTAssertFalse(clientStream.receivedDisconnected, "The receive side is still open")
            XCTAssertTrue(serverStream.write(Array(repeating: 0x63, count: 1000), sendFIN: true))
        }
        let received = harness.streamTestRead(clientStream, count: 1000, fin: true, "client reads 1000 bytes and FIN")
        XCTAssertEqual(received, Array(repeating: 0x63, count: 1000))
        harness.wait(until: { clientStream.receivedDisconnected }, timeout: 4.0, "client stream to close")
        harness.stop()
    }

    // The client sends 1000 bytes, reads the peer's 1000 bytes and FIN, and only then receives
    // STOP_SENDING with code 100. The client must answer with RESET_STREAM (final size 1000), and the
    // stream closes at once because both directions are done.
    func testStopSendingAfterReadingFinResetsAndClosesStream() throws {
        let harness = QUICTestHarness()
        try harness.quicHandshake()
        guard
            let (clientStream, serverStream) = harness.streamTestOpenStreamWithServerSide(
                firstWrite: Array(repeating: 0x61, count: 1000)
            ),
            let streamID = harness.streamTestStreamID(clientStream)
        else { return }
        let client = harness.streamTestClient

        harness.onContext {
            XCTAssertTrue(serverStream.write(Array(repeating: 0x63, count: 1000), sendFIN: true))
        }
        XCTAssertEqual(
            harness.streamTestRead(clientStream, count: 1000, fin: true, "client reads 1000 bytes and FIN").count,
            1000
        )
        harness.onContext {
            XCTAssertEqual(harness.streamTestSnapshot(client, streamID)?.receiveState, .dataRead)
            XCTAssertFalse(clientStream.receivedDisconnected, "The send side is still open")
            serverStream.abortInbound(error: NetworkError(quicApplicationError: 100))
        }
        harness.streamTestWaitForReset(harness.streamTestServer, streamID, code: 100, finalSize: 1000)
        harness.wait(until: { clientStream.receivedDisconnected }, timeout: 4.0, "client stream to close")
        harness.streamTestAssertWriteNotSent(clientStream, "A closed stream must not send")
        harness.stop()
    }

    // The client sends 1000 bytes on a unidirectional stream and the peer stops it with code 0. The
    // client must answer with RESET_STREAM (code 0, final size 1000), and the stream closes at once
    // because it has no receive side.
    func testStopSendingOnUnidirectionalStreamResetsAndClosesStream() throws {
        let harness = QUICTestHarness()
        try harness.quicHandshake()
        let options = QUICProtocol.options()
        options.isUnidirectional = true
        guard
            let (clientStream, serverStream) = harness.streamTestOpenStreamWithServerSide(
                firstWrite: Array(repeating: 0x61, count: 1000),
                quicOptions: options
            ),
            let streamID = harness.streamTestStreamID(clientStream)
        else { return }
        XCTAssertEqual(streamID, 2)

        let abortError = harness.streamTestServerStopsSending(clientStream, serverStream, code: 0)
        XCTAssertEqual(abortError?.quicApplicationError, 0)
        harness.streamTestWaitForReset(harness.streamTestServer, streamID, code: 0, finalSize: 1000)
        harness.wait(until: { clientStream.receivedDisconnected }, timeout: 4.0, "client stream to close")
        harness.streamTestAssertWriteNotSent(clientStream, "A closed stream must not send")
        harness.stop()
    }

    // The server opens a bidirectional stream, sends 1000 bytes and resets its send side with code 100.
    // The client can still send 1000 bytes on the stream. When the server then sends STOP_SENDING with
    // code 100, the client must answer with RESET_STREAM (final size 1000) and close the stream with
    // ECONNRESET, since both directions are now reset.
    func testStopSendingAfterResetStreamClosesStream() throws {
        let harness = QUICTestHarness()
        try harness.quicHandshake()
        guard
            let (clientStream, serverStream) = harness.streamTestOpenStreamWithServerSide(
                firstWrite: Array(repeating: 0x61, count: 1000),
                serverInitiated: true
            ),
            let streamID = harness.streamTestStreamID(clientStream)
        else { return }
        let client = harness.streamTestClient

        var inboundAbortError: NetworkError?
        var closeError: NetworkError?
        harness.onContext {
            clientStream.waitForInboundAborted { error in inboundAbortError = error }
            clientStream.waitForError { error in closeError = error }
            serverStream.abortOutbound(error: NetworkError(quicApplicationError: 100))
        }
        harness.wait(until: { inboundAbortError != nil }, timeout: 4.0, "client sees RESET_STREAM")
        XCTAssertEqual(inboundAbortError?.quicApplicationError, 100)
        harness.onContext {
            XCTAssertEqual(harness.streamTestSnapshot(client, streamID)?.receiveState, .resetReceived)
            XCTAssertFalse(clientStream.receivedDisconnected, "The send side is still open")
            XCTAssertTrue(clientStream.write(Array(repeating: 0x62, count: 1000)))
        }
        XCTAssertEqual(
            harness.streamTestRead(serverStream, count: 1000, fin: false, "server reads the client's 1000 bytes"),
            Array(repeating: 0x62, count: 1000)
        )

        let outboundAbortError = harness.streamTestServerStopsSending(clientStream, serverStream, code: 100)
        XCTAssertEqual(outboundAbortError?.quicApplicationError, 100)
        harness.wait(until: { clientStream.receivedDisconnected }, timeout: 4.0, "client stream to close")
        XCTAssertEqual(closeError, NetworkError.posix(ECONNRESET))
        harness.streamTestWaitForReset(harness.streamTestServer, streamID, code: 100, finalSize: 1000)
        harness.stop()
    }

    // The client stops a stream with error 0 and the stream closes. The server then sends STOP_SENDING
    // for that closed stream. The client must ignore it: no new stream, no RESET_STREAM, no connection
    // error, and a new stream still carries data.
    func testStopSendingForClosedStreamIsIgnored() throws {
        let harness = QUICTestHarness()
        try harness.quicHandshake()
        guard let clientStream = harness.createNewStream(identifier: "C1"),
            let streamID = harness.streamTestStreamID(clientStream)
        else {
            XCTFail("Failed to create client stream")
            return
        }
        let client = harness.streamTestClient
        let server = harness.streamTestServer

        harness.onContext {
            clientStream.stop(error: NetworkError(quicApplicationError: 0))
        }
        harness.wait(until: { clientStream.receivedDisconnected }, timeout: 4.0, "client stream to close")
        harness.wait(
            until: { client.flowIdentifier(forStreamID: QUICStreamID(UInt32(streamID))) == nil },
            timeout: 4.0,
            "client to forget the stream"
        )

        var stopSendingsReceivedBefore = 0
        var resetsBefore = 0
        var flowsBefore = 0
        harness.onContext {
            stopSendingsReceivedBefore = client.stats[.rxStreamStopSendingFrames]
            resetsBefore = client.stats[.txStreamResetFrames]
            flowsBefore = client.flowCount
            server.fromExternal { eventContext in
                server.applicationPendingItems.addStreamStopSending(streamID: QUICStreamID(UInt32(streamID)), code: 100)
                server.sendFrames(in: &eventContext)
            }
        }
        harness.wait(
            until: { client.stats[.rxStreamStopSendingFrames] > stopSendingsReceivedBefore },
            timeout: 4.0,
            "client receives the second STOP_SENDING"
        )
        harness.allow(.milliseconds(100))
        harness.onContext {
            XCTAssertNil(client.closeError, "STOP_SENDING for a closed stream is not an error")
            XCTAssertEqual(client.state, .connected)
            XCTAssertEqual(client.flowCount, flowsBefore, "The client must not reopen the stream")
            XCTAssertEqual(client.stats[.txStreamResetFrames], resetsBefore)
        }

        guard let (_, _) = harness.streamTestOpenStreamWithServerSide(firstWrite: Array("after".utf8)) else {
            XCTFail("A new stream must still work")
            return
        }
        harness.stop()
    }

    // The server opens a bidirectional stream and sends 1000 bytes, which the client reads. One packet
    // then carries STOP_SENDING (code 100), 1000 more bytes and RESET_STREAM (code 100, final size 2000).
    // The client has never sent on the stream, so it must answer with RESET_STREAM (code 100, final
    // size 0), report both aborts, and close the stream with ECONNRESET. The test hands the three frames
    // to the client in one turn, followed by the end of the receive batch, which is what one packet
    // carrying them does. Swift QUIC discards unread data when the reset closes the stream, so the test
    // does not check the second 1000 bytes. RFC 9000 Section 3.2 allows this: "An implementation MAY
    // interrupt delivery of stream data, discard any data that was not consumed, and signal the receipt
    // of the RESET_STREAM."
    func testStopSendingStreamAndResetStreamInOnePacketClosesStream() throws {
        let harness = QUICTestHarness()
        try harness.quicHandshake()
        guard
            let (clientStream, _) = harness.streamTestOpenStreamWithServerSide(
                firstWrite: Array(repeating: 0x61, count: 1000),
                serverInitiated: true
            ),
            let streamID = harness.streamTestStreamID(clientStream)
        else { return }
        let client = harness.streamTestClient

        var inboundAbortError: NetworkError?
        var outboundAbortError: NetworkError?
        var closeError: NetworkError?
        harness.onContext {
            clientStream.waitForInboundAborted { error in inboundAbortError = error }
            clientStream.waitForOutboundAborted { error in outboundAbortError = error }
            clientStream.waitForError { error in closeError = error }
        }
        let id = UInt32(streamID)
        flowControlClientReceives(
            harness,
            [
                .stopSending(id: id, code: 100),
                .stream(id: id, offset: 1000, length: 1000),
                .resetStream(id: id, code: 100, finalSize: 2000),
            ]
        )
        harness.wait(until: { clientStream.receivedDisconnected }, timeout: 4.0, "client stream to close")
        XCTAssertEqual(inboundAbortError?.quicApplicationError, 100)
        XCTAssertEqual(outboundAbortError?.quicApplicationError, 100)
        XCTAssertEqual(closeError, NetworkError.posix(ECONNRESET))
        // The client never sent on the stream, so its RESET_STREAM has a final size of 0.
        harness.streamTestWaitForReset(harness.streamTestServer, streamID, code: 100, finalSize: 0)
        harness.onContext {
            XCTAssertNil(client.closeError)
        }
        harness.stop()
    }

    // MARK: Opening streams

    // The server opens unidirectional streams 3, 7 and 11 and sends on 7 first, then 3, then 11. Data
    // on 7 opens 3 as well, and the data that arrives for 3 afterwards must still reach the flow the
    // client opened for 3.
    func testOutOfOrderInboundStreamsAreOpenedImplicitly() throws {
        let harness = QUICTestHarness()
        try harness.quicHandshake()
        let options = QUICProtocol.options()
        options.isUnidirectional = true
        var serverStreams: [StreamUpperHarness<TestStreamLinkageFamily>] = []
        for index in 0..<3 {
            guard
                let stream = harness.createNewStream(
                    identifier: "S\(index)",
                    quicOptions: options,
                    serverInitiated: true
                )
            else {
                XCTFail("Failed to create server stream \(index)")
                return
            }
            serverStreams.append(stream)
        }
        XCTAssertEqual(serverStreams.map { harness.streamTestStreamID($0) }, [3, 7, 11])
        guard let clientHarness = harness.state?.clientHarness else { return }

        func clientStreamIDs() -> [UInt64] {
            clientHarness.upperHarnesses.compactMap { stream in
                let metadata: ProtocolMetadata<QUICProtocol>? = stream.getMetadata()
                return metadata?.streamID
            }
        }
        let payloads: [UInt64: [UInt8]] = [3: Array("three".utf8), 7: Array("seven".utf8), 11: Array("eleven".utf8)]

        harness.onContext {
            XCTAssertTrue(serverStreams[1].write(payloads[7]!))
        }
        harness.wait(until: { clientHarness.upperHarnesses.count == 2 }, timeout: 4.0, "client opens streams 3 and 7")
        harness.onContext {
            XCTAssertEqual(clientStreamIDs(), [3, 7], "Stream 3 opens first, implicitly")
            XCTAssertTrue(serverStreams[0].write(payloads[3]!))
            XCTAssertTrue(serverStreams[2].write(payloads[11]!))
        }
        harness.wait(until: { clientHarness.upperHarnesses.count == 3 }, timeout: 4.0, "client opens stream 11")

        var received: [UInt64: [UInt8]] = [:]
        harness.wait(
            until: {
                for stream in clientHarness.upperHarnesses {
                    let metadata: ProtocolMetadata<QUICProtocol>? = stream.getMetadata()
                    guard let streamID = metadata?.streamID else { continue }
                    while let bytes = stream.read() { received[streamID, default: []] += bytes }
                }
                return received == payloads
            },
            timeout: 4.0,
            "client reads every stream"
        )
        XCTAssertEqual(received, payloads)
        harness.stop()
    }

    // The peer allows 8 bidirectional streams. The client opens 8 and a ninth, which waits and sends
    // STREAMS_BLOCKED; MAX_STREAMS 9 lets it start as stream 32. A tenth waits and sends STREAMS_BLOCKED
    // once more, and is stopped. An eleventh waits without sending STREAMS_BLOCKED again, because the
    // limit has not changed, and is stopped. After MAX_STREAMS 10 neither stopped stream starts, and the
    // next stream gets ID 36, so the stopped streams used no stream ID.
    func testStoppedPendingStreamsDoNotUseStreamIDsOrRepeatStreamsBlocked() throws {
        let harness = QUICTestHarness()
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions { $0.initialMaxStreamsBidirectional = 8 }
        try harness.quicHandshake(serverOptions: serverOptions)
        let client = harness.streamTestClient
        let server = harness.streamTestServer

        // Counts the STREAMS_BLOCKED frames the server received, retransmissions included.
        func streamsBlockedReceived() -> Int {
            server.stats[.rxStreamBlockedFrames]
        }
        var blockedBefore = 0
        harness.onContext { blockedBefore = streamsBlockedReceived() }

        for index in 0..<8 {
            guard harness.createNewStream(identifier: "C\(index)") != nil else {
                XCTFail("Failed to create stream \(index)")
                return
            }
        }

        guard let ninth = harness.createNewStream(identifier: "C8", waitForConnected: false) else { return }
        harness.wait(until: { streamsBlockedReceived() > blockedBefore }, timeout: 4.0, "first STREAMS_BLOCKED")
        harness.onContext {
            XCTAssertFalse(ninth.receivedConnected)
            XCTAssertEqual(client.bidirectionalStreams.previousRemoteMaxStreams, 8, "STREAMS_BLOCKED carries 8")
            server.fromExternal { eventContext in
                server.updateMaxBidirectionalStreamsFromApplication(9, in: &eventContext)
            }
        }
        harness.wait(until: { ninth.receivedConnected }, timeout: 4.0, "ninth stream to start")
        XCTAssertEqual(harness.streamTestStreamID(ninth), 32)

        var blockedAfterNinth = 0
        harness.onContext { blockedAfterNinth = streamsBlockedReceived() }
        guard let tenth = harness.createNewStream(identifier: "C9", waitForConnected: false) else { return }
        harness.wait(until: { streamsBlockedReceived() > blockedAfterNinth }, timeout: 4.0, "second STREAMS_BLOCKED")
        harness.onContext {
            XCTAssertEqual(client.bidirectionalStreams.previousRemoteMaxStreams, 9, "STREAMS_BLOCKED carries 9")
            tenth.stop()
        }
        // On the system clock the client's PTO can fire before the server's delayed ACK arrives and
        // send STREAMS_BLOCKED again. Waiting past that lets the count settle before the eleventh stream.
        harness.allow(.milliseconds(200))
        var blockedAfterTenth = 0
        harness.onContext { blockedAfterTenth = streamsBlockedReceived() }

        guard let eleventh = harness.createNewStream(identifier: "C10", waitForConnected: false) else { return }
        harness.allow(.milliseconds(200))
        harness.onContext {
            XCTAssertEqual(
                streamsBlockedReceived(),
                blockedAfterTenth,
                "The limit is unchanged, so no new STREAMS_BLOCKED"
            )
            eleventh.stop()
            server.fromExternal { eventContext in
                server.updateMaxBidirectionalStreamsFromApplication(10, in: &eventContext)
            }
        }
        harness.allow(.milliseconds(200))
        harness.onContext {
            XCTAssertFalse(tenth.receivedConnected, "A stopped pending stream must not start")
            XCTAssertFalse(eleventh.receivedConnected, "A stopped pending stream must not start")
        }

        guard let twelfth = harness.createNewStream(identifier: "C11") else {
            XCTFail("Failed to create the stream after MAX_STREAMS 10")
            return
        }
        XCTAssertEqual(harness.streamTestStreamID(twelfth), 36)
        harness.stop()
    }
}

/// What one side of a connection knows about one of its streams, read on the context.
@available(Network 0.1.0, *)
private struct StreamTestSnapshot {
    let sendState: QUICSendStreamState
    let receiveState: QUICReceiveStreamState
    /// Set by a STREAM frame with FIN or by a RESET_STREAM frame.
    let finalSize: UInt64?
    let resetReceived: Bool
    let receivedStopSending: Bool
    /// The code of the RESET_STREAM this side received.
    let inboundApplicationError: UInt64?
    /// The code of the STOP_SENDING this side received.
    let outboundApplicationError: UInt64?
}

@available(Network 0.1.0, *)
extension QUICTestHarness {
    fileprivate var streamTestClient: QUICConnection { state!.clientInstance }
    fileprivate var streamTestServer: QUICConnection { state!.serverInstance }

    /// Reads the stream with `streamID` on `connection`. Must run on the context.
    fileprivate func streamTestSnapshot(_ connection: QUICConnection, _ streamID: UInt64) -> StreamTestSnapshot? {
        connection.testStream(streamID) { stream in
            StreamTestSnapshot(
                sendState: stream.sendState,
                receiveState: stream.receiveState,
                finalSize: stream.finalSize,
                resetReceived: stream.resetReceived,
                receivedStopSending: stream.receivedStopSending,
                inboundApplicationError: stream.inboundApplicationError,
                outboundApplicationError: stream.outboundApplicationError
            )
        }
    }

    fileprivate func streamTestStreamID(_ stream: StreamUpperHarness<TestStreamLinkageFamily>) -> UInt64? {
        var streamID: UInt64?
        onContext {
            let metadata: ProtocolMetadata<QUICProtocol>? = stream.getMetadata()
            streamID = metadata?.streamID
        }
        return streamID
    }

    /// Opens a stream from the client, or from the server with `serverInitiated`, writes `firstWrite` on
    /// it, with FIN when `fin` is set, and returns it with the stream the peer opens for it once the peer
    /// has read `firstWrite`.
    fileprivate func streamTestOpenStreamWithServerSide(
        firstWrite: [UInt8],
        fin: Bool = false,
        serverInitiated: Bool = false,
        quicOptions: ProtocolOptions<QUICProtocol> = QUICProtocol.options(),
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> (client: StreamUpperHarness<TestStreamLinkageFamily>, server: StreamUpperHarness<TestStreamLinkageFamily>)? {
        guard
            let opened = createNewStream(
                identifier: serverInitiated ? "S1" : "C1",
                quicOptions: quicOptions,
                serverInitiated: serverInitiated
            )
        else {
            XCTFail("Failed to create the stream", file: file, line: line)
            return nil
        }
        let peerHarness = serverInitiated ? state?.clientHarness : state?.serverHarness
        var accepted: StreamUpperHarness<TestStreamLinkageFamily>?
        onContext {
            peerHarness?.waitForNewFlow {
                accepted = peerHarness?.upperHarnesses.last
            }
            XCTAssertTrue(opened.write(firstWrite, sendFIN: fin), "Failed to write", file: file, line: line)
        }
        wait(until: { accepted != nil }, timeout: 4.0, "the peer to see the new stream", file: file, line: line)
        guard let accepted else { return nil }
        let received = streamTestRead(
            accepted,
            count: firstWrite.count,
            fin: fin,
            "the first write",
            file: file,
            line: line
        )
        XCTAssertEqual(received, firstWrite, file: file, line: line)
        return serverInitiated ? (accepted, opened) : (opened, accepted)
    }

    /// Reads from `stream` until `count` bytes have arrived, and FIN as well when `fin` is set.
    fileprivate func streamTestRead(
        _ stream: StreamUpperHarness<TestStreamLinkageFamily>,
        count: Int,
        fin: Bool,
        _ what: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> [UInt8] {
        var received: [UInt8] = []
        wait(
            until: {
                while let bytes = stream.read() { received += bytes }
                return received.count >= count && (!fin || stream.receivedFIN)
            },
            timeout: 4.0,
            what,
            file: file,
            line: line
        )
        return received
    }

    /// Waits for `connection` to receive a RESET_STREAM on `streamID`, and checks its code and final size.
    fileprivate func streamTestWaitForReset(
        _ connection: QUICConnection,
        _ streamID: UInt64,
        code: UInt64,
        finalSize: UInt64,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        wait(
            until: { self.streamTestSnapshot(connection, streamID)?.resetReceived == true },
            timeout: 4.0,
            "RESET_STREAM",
            file: file,
            line: line
        )
        onContext {
            let snapshot = self.streamTestSnapshot(connection, streamID)
            XCTAssertEqual(snapshot?.inboundApplicationError, code, "RESET_STREAM code", file: file, line: line)
            XCTAssertEqual(snapshot?.finalSize, finalSize, "RESET_STREAM final size", file: file, line: line)
        }
    }

    /// Has `serverStream` send STOP_SENDING with `code`, and returns the error the client reports once
    /// its send side on `clientStream` is aborted.
    fileprivate func streamTestServerStopsSending(
        _ clientStream: StreamUpperHarness<TestStreamLinkageFamily>,
        _ serverStream: StreamUpperHarness<TestStreamLinkageFamily>,
        code: Int64,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> NetworkError? {
        var abortError: NetworkError?
        onContext {
            clientStream.waitForOutboundAborted { error in abortError = error }
            serverStream.abortInbound(error: NetworkError(quicApplicationError: code))
        }
        wait(until: { abortError != nil }, timeout: 4.0, "the client to see STOP_SENDING", file: file, line: line)
        return abortError
    }

    /// Writes on `stream`, whose send side is closed, and checks that the client sends no STREAM frame.
    fileprivate func streamTestAssertWriteNotSent(
        _ stream: StreamUpperHarness<TestStreamLinkageFamily>,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let client = streamTestClient
        var streamFramesBefore = 0
        onContext {
            streamFramesBefore = client.stats[.txStreamFrames]
            _ = stream.write(Array(repeating: 0x62, count: 1000))
        }
        allow(.milliseconds(100))
        onContext {
            XCTAssertEqual(client.stats[.txStreamFrames], streamFramesBefore, message, file: file, line: line)
        }
    }
}

@available(Network 0.1.0, *)
extension QUICConnection {
    /// Runs `body` with the stream with `streamID` and returns what it returns, or nil if there is no such
    /// stream. Must run on the context. A closed stream stays in the flow table until its upper protocol
    /// detaches, so it can still be read here.
    fileprivate func testStream<R>(_ streamID: UInt64, _ body: (inout QUICStreamInstance) -> R) -> R? {
        var result: R?
        applyToAllFlows { (stream: inout QUICStreamInstance) in
            guard stream.streamID?.value == streamID else { return }
            result = body(&stream)
        }
        return result
    }
}

@available(Network 0.1.0, *)
extension SwiftNetworkQUICHarnessTests {
    // MARK: Handshake timeouts and anti-deadlock

    // The server never answers. The client must retransmit its Initial in a full-size datagram at each PTO,
    // doubling the PTO each time, and give up with ETIMEDOUT, sending a CONNECTION_CLOSE, once its PTOs have
    // lasted `maxPTODuration` (20 seconds by default). The first PTO comes 999 ms after the Initial: the
    // 333 ms initial RTT plus four times its 166.5 ms variance.
    func testClientRetransmitsInitialWithDoublingPTOAndTimesOutWhenServerIsSilent() throws {
        // Runs on a mock clock whichever clock the other tests use: it waits out 20 seconds of PTOs.
        let harness = QUICTestHarness(manual: ManualTimeContext(#function))
        let sent = QUICBridgeSentDatagrams(harness)
        let client = try startLoneQUICClient(harness, sent: sent)
        defer { stopLoneQUICClient(client, harness) }

        harness.wait(until: { client.reportedError != nil }, timeout: 60, "the client to give up")
        XCTAssertEqual(client.reportedError, .posix(ETIMEDOUT))

        for datagram in sent.all {
            XCTAssertTrue(datagram.isInitial, "The client sent a non-Initial datagram: \(datagram.firstByte)")
            XCTAssertGreaterThanOrEqual(datagram.size, Constants.minimumInitialDatagramSize)
        }
        // The first burst is the client's Initial and the last its CONNECTION_CLOSE; the others are PTOs.
        let burstTimes = sent.burstTimes
        guard burstTimes.count >= 6, let closeTime = burstTimes.last else {
            XCTFail("Expected an Initial, at least four PTOs and a CONNECTION_CLOSE, got \(burstTimes.count) bursts")
            return
        }
        let gaps = handshakeAssertGapsDouble(Array(burstTimes.dropLast()))
        XCTAssertEqual(gaps[0].milliseconds, 999, accuracy: 5, "The first PTO came \(gaps[0]) after the Initial")
        XCTAssertEqual(
            burstTimes[1].duration(to: closeTime).milliseconds,
            Constants.defaultMaxPTODuration.milliseconds,
            accuracy: 5,
            "The client must give up when its PTOs have lasted the maximum PTO duration"
        )
        XCTAssertLessThan(burstTimes[0].duration(to: closeTime), Constants.defaultIdleTimeout)
    }

    // 100 ms after the client's Initial, the server's Initial acknowledges it and carries nothing else, so
    // the client has nothing in flight and no Handshake keys. RFC 9002 Section 6.2.2.1 still requires the
    // client to arm the PTO and send an Initial in a datagram of at least 1200 bytes when it fires. It must
    // keep probing with a doubling PTO, the first one 300 ms after its Initial (the 100 ms RTT plus four
    // times its 50 ms variance), and give up with ETIMEDOUT once its PTOs have lasted `maxPTODuration`. It
    // still has no Handshake keys then, so its CONNECTION_CLOSE goes out in an Initial packet.
    func testClientWithAcknowledgedInitialKeepsSendingInitialProbes() throws {
        // Runs on a mock clock whichever clock the other tests use: it waits out 20 seconds of PTOs.
        let harness = QUICTestHarness(manual: ManualTimeContext(#function))
        let sent = QUICBridgeSentDatagrams(harness)
        let client = try startLoneQUICClient(harness, sent: sent)
        defer { stopLoneQUICClient(client, harness) }

        harness.allow(.milliseconds(100))
        injectLoneClientServerInitial(to: client, harness)
        harness.onContext {
            XCTAssertEqual(client.instance.state, .handshake, "The client did not accept the server's Initial")
            XCTAssertEqual(
                client.instance.recovery.totalAckElicitingPacketsInFlight,
                0,
                "The server's ACK should leave nothing in flight"
            )
        }
        let initialTime = try XCTUnwrap(sent.all.first?.time)
        let sentBeforeProbes = sent.count

        harness.wait(until: { client.reportedError != nil }, timeout: 60, "the client to give up")
        let giveUpTime = harness.now
        XCTAssertEqual(client.reportedError, .posix(ETIMEDOUT))

        for probe in sent.all.dropFirst(sentBeforeProbes) {
            XCTAssertTrue(probe.isInitial, "The client sent a non-Initial probe: \(probe.firstByte)")
            XCTAssertGreaterThanOrEqual(probe.size, Constants.minimumInitialDatagramSize)
        }
        // The last burst is the client's CONNECTION_CLOSE, sent when it gives up; the others are PTOs.
        let burstTimes = sent.burstTimes.filter { $0 > initialTime }
        XCTAssertGreaterThanOrEqual(burstTimes.count, 6, "The client stopped probing")
        guard let firstProbeTime = burstTimes.first, let closeTime = burstTimes.last else { return }
        XCTAssertEqual(initialTime.duration(to: firstProbeTime).milliseconds, 300, accuracy: 5)
        handshakeAssertGapsDouble(Array(burstTimes.dropLast()))
        XCTAssertEqual(
            firstProbeTime.duration(to: closeTime).milliseconds,
            Constants.defaultMaxPTODuration.milliseconds,
            accuracy: 5,
            "The client must give up when its PTOs have lasted the maximum PTO duration"
        )
        XCTAssertLessThanOrEqual(closeTime, giveUpTime)
    }

    // The server's Initial arrives, so the client has Handshake keys, but every later server datagram is
    // lost. RFC 9002 Section 6.2.2.1 requires the client to keep sending Handshake probes, with a doubling
    // PTO, even though it has nothing in flight. Once its PTOs have lasted `maxPTODuration` it gives up with
    // ETIMEDOUT and sends a CONNECTION_CLOSE in a Handshake packet. The server's own PTO limit and idle
    // timeout are pushed out so that the error comes from the client.
    func testClientMissingServerHandshakeKeepsSendingHandshakeProbes() throws {
        // Runs on a mock clock whichever clock the other tests use: it waits out 20 seconds of PTOs.
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions {
            $0.maxPTODuration = .zero
            $0.idleTimeout = .seconds(120)
        }
        let harness = QUICTestHarness(manual: ManualTimeContext(#function))
        let sent = QUICBridgeSentDatagrams(harness)
        XCTAssertThrowsError(
            try harness.quicHandshake(
                expectHandshakeError: .posix(ETIMEDOUT),
                clientLinkDelay: .milliseconds(50),
                serverLinkDelay: .milliseconds(50),
                serverDrops: .init(1...Int.max),
                timeout: 60,
                serverOptions: serverOptions,
                clientBridgeObserveFirstByteHandler: sent.firstByteHandler
            )
        )

        let datagrams = sent.all
        guard let firstHandshake = datagrams.firstIndex(where: { $0.isHandshake }) else {
            XCTFail("The client never sent a Handshake packet")
            return
        }
        XCTAssertFalse(
            datagrams[firstHandshake...].contains { $0.isInitial },
            "The client probed with an Initial although it had Handshake keys"
        )
        // The last burst is the client's CONNECTION_CLOSE; the others are PTOs.
        let burstTimes = QUICBridgeSentDatagrams.burstTimes(datagrams[firstHandshake...])
        guard burstTimes.count >= 6, let closeTime = burstTimes.last else {
            XCTFail("Expected at least five PTOs and a CONNECTION_CLOSE, got \(burstTimes.count) bursts")
            return
        }
        let probeTimes = Array(burstTimes.dropLast())
        handshakeAssertGapsDouble(probeTimes)
        // The first probe is the client's first Handshake packet. Sending it discards the Initial keys and
        // resets the PTO state, so the PTO duration limit is counted from the second probe.
        XCTAssertEqual(
            probeTimes[1].duration(to: closeTime).milliseconds,
            Constants.defaultMaxPTODuration.milliseconds,
            accuracy: 5,
            "The client must give up when its PTOs have lasted the maximum PTO duration"
        )
    }

    // The server's Initial carries a PATH_CHALLENGE, which RFC 9000 Section 12.4 does not permit in Initial
    // packets. The client must close the connection with PROTOCOL_VIOLATION, naming PATH_CHALLENGE (0x1a) as
    // the frame that caused it, and report the failure to the application. The client has no Handshake keys
    // yet, so its CONNECTION_CLOSE must go out in an Initial packet, padded to at least 1200 bytes, rather
    // than wait in the Handshake space where it could never be sent.
    func testServerInitialWithPathChallengeClosesWithProtocolViolation() throws {
        let harness = QUICTestHarness()
        let sent = QUICBridgeSentDatagrams(harness)
        let client = try startLoneQUICClient(harness, sent: sent)
        defer { stopLoneQUICClient(client, harness) }
        let sentBefore = sent.count

        let pathChallenge: [UInt8] = [0x1a, 0x01, 0x2f, 0xaa, 0xdd, 0x33, 0x9d, 0x1a, 0x1c]
        injectLoneClientServerInitial(payload: loneClientAckOfPacketZero + pathChallenge, to: client, harness)
        harness.wait(until: { client.instance.closeError != nil }, timeout: 5.0, "the client to close")
        XCTAssertEqual(
            client.instance.closeError?.code,
            QUICTransportError.QUICTransportErrorCode.protocolViolation.rawValue
        )
        XCTAssertEqual(client.instance.closeFrameType, .pathChallenge)
        XCTAssertTrue(client.instance.state.isTerminal, "The client did not close: \(client.instance.state)")
        harness.wait(until: { client.reportedError != nil }, timeout: 5.0, "the client to report the failure")

        let closeDatagrams = sent.all.dropFirst(sentBefore)
        XCTAssertEqual(closeDatagrams.count, 1, "The client must send one datagram with its CONNECTION_CLOSE")
        XCTAssertTrue(closeDatagrams.first?.isInitial ?? false, "The CONNECTION_CLOSE must be in an Initial packet")
        XCTAssertGreaterThanOrEqual(closeDatagrams.first?.size ?? 0, Constants.minimumInitialDatagramSize)
        harness.onContext {
            XCTAssertFalse(client.instance.withPendingItems(for: .initial) { $0.connectionClose })
            XCTAssertFalse(
                client.instance.withPendingItems(for: .handshake) { $0.connectionClose },
                "No CONNECTION_CLOSE may be left waiting for Handshake keys"
            )
        }
    }

    // MARK: ICMP during the handshake

    // A client that has sent its first Initial and has heard nothing back receives a packet too big message
    // reporting an MTU of 1280. PMTUD only starts once the handshake is confirmed, so the client must ignore
    // the message: its maximum segment size does not change and it sends nothing in response.
    func testPacketTooBigDuringTheHandshakeIsIgnored() throws {
        let harness = QUICTestHarness()
        let sent = QUICBridgeSentDatagrams(harness)
        let client = try startLoneQUICClient(harness, sent: sent)
        defer { stopLoneQUICClient(client, harness) }
        let sentBefore = sent.count

        let mssBefore = pmtudMSS(client.instance, harness)
        harness.onContext {
            pmtudPacketTooBig(client.instance, nextMTU: 1280)
        }
        XCTAssertGreaterThan(mssBefore, 0)
        XCTAssertEqual(pmtudMSS(client.instance, harness), mssBefore)
        XCTAssertEqual(sent.count, sentBefore, "The client must not send anything because of the message")
    }

    // MARK: Connection ID lengths

    // A client configured for 8, 12 or 20 byte connection IDs must complete the handshake with an SCID of
    // that length, and every connection ID it issues afterwards in NEW_CONNECTION_ID frames must have the
    // same length.
    func testClientConnectionIDsHaveTheConfiguredLength() {
        for length in [8, 12, 20] {
            let clientOptions = QUICProtocol.options()
            clientOptions.modifyConnectionOptions { $0.sourceConnectionIDLength = length }
            QUICTestHarness().runQUICTest(
                clientOptions: clientOptions,
                afterHandshake: { harness in
                    guard let client = harness.state?.clientInstance, let server = harness.state?.serverInstance
                    else {
                        XCTFail("No client or server")
                        return
                    }
                    harness.wait(
                        until: { server.remoteCIDs.count > 1 },
                        timeout: 5.0,
                        "the server to receive the client's NEW_CONNECTION_ID frames"
                    )
                    harness.onContext {
                        let serverDCID = server.withCurrentPath { (path: inout QUICPath) in path.dcid } ?? nil
                        XCTAssertEqual(serverDCID?.length, length, "Server DCID for a \(length) byte client CID")
                        for remoteCID in server.remoteCIDs.managedConnectionIDs {
                            XCTAssertEqual(
                                remoteCID.connectionID.length,
                                length,
                                "CID sequence \(remoteCID.sequenceNumber) for a \(length) byte client CID"
                            )
                        }
                        for localCID in client.localCIDs.managedConnectionIDs {
                            XCTAssertEqual(localCID.connectionID.length, length)
                        }
                    }
                }
            )
        }
    }

    // MARK: Key update

    // After the handshake, the server starts a key update by sending a packet in key phase 1. The client
    // must decrypt it with the next keys and, as RFC 9001 Section 6.2 requires, switch its own send keys to
    // key phase 1, so the server sees the client's acknowledgment in key phase 1 and switches too. The server
    // then starts a second update, back to key phase 0 with the third generation of keys, which both must
    // follow in the same way. The echo that runs afterwards must complete in the final key phase.
    func testClientFollowsServerInitiatedKeyUpdates() {
        QUICTestHarness().runQUICTest(
            dataBlock: [UInt8](repeating: UInt8(ascii: "a"), count: 100),
            afterHandshake: { harness in
                guard let client = harness.state?.clientInstance, let server = harness.state?.serverInstance else {
                    XCTFail("No client or server")
                    return
                }
                harness.onContext {
                    XCTAssertEqual(client.keyState, .phase0)
                    XCTAssertEqual(server.keyState, .phase0)
                }
                for nextKeyState in [PacketKeyState.phase1, .phase0] {
                    handshakeServerSendsPingWithNextKeys(nextKeyState, harness)
                    harness.wait(
                        until: { client.keyState == nextKeyState },
                        timeout: 5.0,
                        "the client to switch to \(nextKeyState)"
                    )
                    harness.wait(
                        until: { server.keyState == nextKeyState },
                        timeout: 5.0,
                        "the server to see the client's packets in \(nextKeyState)"
                    )
                    harness.onContext {
                        XCTAssertNil(client.closeError)
                        XCTAssertNil(server.closeError)
                    }
                }
            },
            afterData: { harness in
                harness.onContext {
                    XCTAssertEqual(harness.state?.clientInstance.keyState, .phase0)
                    XCTAssertEqual(harness.state?.serverInstance.keyState, .phase0)
                    XCTAssertNil(harness.state?.clientInstance.closeError)
                }
            }
        )
    }
}

/// Checks that each gap between bursts is twice the one before it, within 10%, and returns the gaps.
@available(Network 0.1.0, *)
@discardableResult
private func handshakeAssertGapsDouble(
    _ burstTimes: [NetworkClock.Instant],
    file: StaticString = #filePath,
    line: UInt = #line
) -> [NetworkDuration] {
    var gaps: [NetworkDuration] = []
    for index in burstTimes.indices.dropFirst() {
        gaps.append(burstTimes[index - 1].duration(to: burstTimes[index]))
    }
    for index in gaps.indices.dropFirst() {
        let ratio = Double(gaps[index].microseconds) / Double(gaps[index - 1].microseconds)
        XCTAssertEqual(
            ratio,
            2.0,
            accuracy: 0.2,
            "Gap \(index + 1) is \(gaps[index]), the gap before it \(gaps[index - 1])",
            file: file,
            line: line
        )
    }
    return gaps
}

/// Starts a key update on the server, the way a peer that initiates one does: it derives the next
/// packet protection keys and sends a PING protected with them, with the Key Phase bit set to
/// `nextKeyState`. The server connection itself keeps sending with its current keys until it sees the
/// client answer in the new key phase.
@available(Network 0.1.0, *)
private func handshakeServerSendsPingWithNextKeys(_ nextKeyState: PacketKeyState, _ harness: QUICTestHarness) {
    harness.onContext {
        guard let server = harness.state?.serverInstance else {
            XCTFail("The server is missing after the handshake")
            return
        }
        XCTAssertNotEqual(server.keyState, nextKeyState)
        server.protector.trafficUpdate(previousKeyState: server.keyState)
        guard let frame = server.sealTestOneRTTPacket(payload: [0x01], keyState: nextKeyState) else { return }
        BridgeDatagramProtocol.BridgeInstance.injectDatagram(frame, to: harness.clientPort)
    }
}
@available(Network 0.1.0, *)
extension SwiftNetworkQUICHarnessTests {
    // MARK: PTO probes when nothing reaches the server

    /// Runs a QUIC test with a 50 ms link delay each way, which gives a 100 ms RTT. After the data
    /// exchange it opens a client stream once nothing is in flight, then runs `body` while every
    /// datagram the client sends is dropped.
    private func recoveryRunWithBlackholedClient(
        _ clientOptions: ProtocolOptions<QUICProtocol> = QUICProtocol.options(),
        body: @escaping (QUICTestHarness, QUICConnection, StreamUpperHarness<TestStreamLinkageFamily>) -> Void
    ) {
        clientOptions.modifyConnectionOptions { $0.pmtud = false }
        QUICTestHarness().runQUICTest(
            dataBlock: Array("hello".utf8),
            clientLinkDelay: .milliseconds(50),
            serverLinkDelay: .milliseconds(50),
            timeout: 30,
            clientOptions: clientOptions,
            afterData: { harness in
                guard let opened = harness.quietClientStream() else { return }
                let (client, stream) = opened
                harness.onContext { harness.setClientDatagramDrops(DatagramDrops(0...Int.max)) }
                body(harness, client, stream)
                harness.onContext { harness.setClientDatagramDrops(nil) }
            }
        )
    }

    // After the handshake the client sends 1000 bytes and nothing it sends reaches the server. Each
    // PTO probe must carry those same 1000 bytes, and the time between PTOs must double each time,
    // starting at one PTO (RFC 9002 Section 6.2.1). A PTO retransmits up to two outstanding packets,
    // so the first PTO sends one probe and each later PTO sends two.
    func testPTORetransmitsTheUnacknowledgedDataWithExponentialBackoff() {
        recoveryRunWithBlackholedClient { harness, client, stream in
            let largestBefore = client.recoveryLargestSentApplicationPacket
            var probeTimeout = NetworkDuration.zero
            harness.onContext {
                probeTimeout = client.withCurrentPath { Recovery.computedPTO(rtt: $0.rtt) } ?? .zero
                XCTAssertTrue(stream.write([UInt8](repeating: 0x61, count: 1000)))
            }
            harness.allow(.seconds(9))

            var packets: [RecoverySentPacket] = []
            harness.onContext {
                packets = client.recoveryAckElicitingPackets(after: largestBefore)
            }
            XCTAssertGreaterThanOrEqual(packets.count, 6, "Expected the original packet and several probes")
            for packet in packets {
                XCTAssertEqual(
                    packet.streams,
                    [RecoveryStreamRange(offset: 0, length: 1000)],
                    "Packet \(packet.number) should carry the 1000 unacknowledged bytes"
                )
            }

            // Packets sent at the same instant were sent by the same PTO.
            var rounds: [(time: NetworkClock.Instant, count: Int)] = []
            for packet in packets {
                if let last = rounds.last, last.time == packet.sentTime {
                    rounds[rounds.count - 1].count += 1
                } else {
                    rounds.append((packet.sentTime, 1))
                }
            }
            XCTAssertGreaterThanOrEqual(rounds.count, 5)
            XCTAssertEqual(rounds.first?.count, 1, "The data is sent once")
            XCTAssertEqual(rounds.dropFirst().first?.count, 1, "The first PTO has only one packet to retransmit")
            for round in rounds.dropFirst(2) {
                XCTAssertEqual(round.count, 2, "Later PTOs retransmit two packets")
            }

            guard !QUICTestHarness.usesRealTime, rounds.count >= 2 else { return }
            let gaps = zip(rounds, rounds.dropFirst()).map { $0.time.duration(to: $1.time) }
            XCTAssertLessThanOrEqual(
                abs((gaps[0] - probeTimeout).microseconds),
                1000,
                "The first PTO fires one PTO after the data"
            )
            for (gap, nextGap) in zip(gaps, gaps.dropFirst()) {
                XCTAssertLessThanOrEqual(
                    abs((nextGap - gap * 2).microseconds),
                    1000,
                    "Each PTO must wait twice as long as the one before: \(gaps)"
                )
            }
        }
    }

    // The client sends data that almost fills its congestion window, and nothing reaches the server.
    // With nothing new to send, the PTO must send two probes that carry data already sent (RFC 9002
    // Section 6.2.4), even though they do not fit in the congestion window, and data written after
    // that must wait for the window.
    func testPTOWithNothingNewRetransmitsTwoPacketsBeyondTheCongestionWindow() {
        recoveryRunWithBlackholedClient { harness, client, stream in
            let largestBefore = client.recoveryLargestSentApplicationPacket
            var written = 0
            harness.onContext {
                let available = client.withCurrentPath { $0.congestionControlAvailableCongestionWindow } ?? 0
                written = Int(available) - 1500
                XCTAssertTrue(stream.write([UInt8](repeating: 0x62, count: written)))
            }
            var original: [RecoverySentPacket] = []
            harness.onContext {
                original = client.recoveryApplicationPackets.filter { $0.number > largestBefore }
            }
            let originalRanges = original.flatMap(\.streams)
            XCTAssertEqual(originalRanges.reduce(0) { $0 + $1.length }, UInt64(written), "All the data should be sent")
            XCTAssertEqual(originalRanges.map { $0.offset + $0.length }.max(), UInt64(written))
            let largestOriginal = original.last?.number ?? largestBefore

            harness.wait(
                until: { !client.recoveryAckElicitingPackets(after: largestOriginal).isEmpty },
                timeout: 5,
                "the PTO"
            )
            harness.onContext {
                let probes = client.recoveryAckElicitingPackets(after: largestOriginal)
                XCTAssertEqual(probes.count, 2, "The PTO should send two probes")
                for probe in probes {
                    XCTAssertFalse(probe.streams.isEmpty, "Probe \(probe.number) should retransmit data")
                    for range in probe.streams {
                        XCTAssertTrue(
                            originalRanges.contains(range),
                            "Probe \(probe.number) sent \(range), which was not sent before"
                        )
                    }
                }
                client.withCurrentPath { path in
                    XCTAssertGreaterThan(
                        path.congestionControlBytesInFlight,
                        path.congestionControlWindow,
                        "The probes must be sent regardless of the congestion window"
                    )
                }
            }

            var packetsAfterProbes = 0
            harness.onContext { packetsAfterProbes = client.recoveryAckElicitingPackets(after: largestOriginal).count }
            harness.onContext {
                XCTAssertTrue(stream.write([UInt8](repeating: 0x63, count: 1000)))
            }
            harness.onContext {
                XCTAssertEqual(
                    client.recoveryAckElicitingPackets(after: largestOriginal).count,
                    packetsAfterProbes,
                    "New data must wait for the congestion window"
                )
                XCTAssertTrue(client.applicationPendingItems.stream, "The new data should stay queued")
            }
        }
    }

    // The client writes more than its congestion window holds, so some data stays queued, and
    // nothing reaches the server. The PTO must send that queued data rather than retransmit
    // (RFC 9002 Section 6.2.4), starting at the first byte not yet sent, in at most two packets.
    func testPTOSendsQueuedNewDataBeforeRetransmitting() {
        recoveryRunWithBlackholedClient { harness, client, stream in
            let largestBefore = client.recoveryLargestSentApplicationPacket
            var written = 0
            harness.onContext {
                let available = client.withCurrentPath { $0.congestionControlAvailableCongestionWindow } ?? 0
                written = Int(available) + 6000
                XCTAssertTrue(stream.write([UInt8](repeating: 0x64, count: written)))
            }
            var sentEnd: UInt64 = 0
            var largestOriginal = largestBefore
            harness.onContext {
                let original = client.recoveryApplicationPackets.filter { $0.number > largestBefore }
                sentEnd = original.flatMap(\.streams).map { $0.offset + $0.length }.max() ?? 0
                largestOriginal = original.last?.number ?? largestBefore
                XCTAssertTrue(
                    client.applicationPendingItems.stream,
                    "Some data should be held by the congestion window"
                )
            }
            XCTAssertLessThan(sentEnd, UInt64(written))

            harness.wait(
                until: { !client.recoveryAckElicitingPackets(after: largestOriginal).isEmpty },
                timeout: 5,
                "the PTO"
            )
            harness.onContext {
                let probes = client.recoveryAckElicitingPackets(after: largestOriginal)
                XCTAssertTrue((1...2).contains(probes.count), "The PTO sent \(probes.count) probes")
                let ranges = probes.flatMap(\.streams)
                XCTAssertEqual(ranges.first?.offset, sentEnd, "The probe should start at the first unsent byte")
                for range in ranges {
                    XCTAssertGreaterThanOrEqual(range.offset, sentEnd, "The probe retransmitted \(range)")
                }
            }
        }
    }
}

/// What Recovery holds about one application data packet the client sent.
@available(Network 0.1.0, *)
private struct RecoverySentPacket {
    let number: Int64
    let sentTime: NetworkClock.Instant
    let isAckEliciting: Bool
    let streams: [RecoveryStreamRange]
}

/// One STREAM range a sent packet carries.
private struct RecoveryStreamRange: Equatable {
    let offset: UInt64
    let length: UInt64
}

@available(Network 0.1.0, *)
extension QUICConnection {
    /// The application data packets Recovery holds, oldest first.
    fileprivate var recoveryApplicationPackets: [RecoverySentPacket] {
        recovery.withImmutableInnerState(packetNumberSpace: .applicationData) { innerState in
            var packets: [RecoverySentPacket] = []
            for index in 0..<innerState.outstandingPackets.count {
                innerState.findSentPacketEntry(index: index) { entry in
                    var streams: [RecoveryStreamRange] = []
                    for streamIndex in 0..<entry.packet.transmittedItems.sentStreams.count {
                        let sentStream = entry.packet.transmittedItems.sentStreams[streamIndex]
                        streams.append(RecoveryStreamRange(offset: sentStream.offset, length: sentStream.length))
                    }
                    packets.append(
                        RecoverySentPacket(
                            number: entry.packet.number.value,
                            sentTime: entry.sentTime,
                            isAckEliciting: entry.packet.isAckEliciting,
                            streams: streams
                        )
                    )
                }
            }
            return packets
        }
    }

    /// The largest application data packet number sent. ACK-only packets take packet numbers too,
    /// although Recovery does not hold them.
    fileprivate var recoveryLargestSentApplicationPacket: Int64 {
        recovery.withImmutableInnerState(packetNumberSpace: .applicationData) { $0.largestSentPacketNumber.value }
    }

    /// The ack-eliciting application data packets Recovery holds numbered above `number`.
    fileprivate func recoveryAckElicitingPackets(after number: Int64) -> [RecoverySentPacket] {
        recoveryApplicationPackets.filter { $0.number > number && $0.isAckEliciting }
    }
}
#endif
#endif
#endif
#endif
