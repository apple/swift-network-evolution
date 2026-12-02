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
final class SwiftNetworkQUICEarlyDataTests: NetTestCase {

    // 10.0.0.20
    static let localIPv4Address: [UInt8] = [0x0a, 0x00, 0x00, 0x14]

    // 10.0.0.117
    static let remoteIPv4Address: [UInt8] = [0x0a, 0x00, 0x00, 0x75]

    // fd5a:3a11:d884:7340:78:60e4:d854:8595
    static let localIPv6Address: [UInt8] = [
        0xfd, 0x5a, 0x3a, 0x11, 0xd8, 0x84, 0x73, 0x40, 0x00, 0x78, 0x60, 0xe4, 0xd8, 0x54, 0x85, 0x95,
    ]

    // fd5a:3a11:d884:7340:8a7:8ada:1c36:6864
    static let remoteIPv6Address: [UInt8] = [
        0xfd, 0x5a, 0x3a, 0x11, 0xd8, 0x84, 0x73, 0x40, 0x08, 0xa7, 0x8a, 0xda, 0x1c, 0x36, 0x68, 0x64,
    ]

    var epskData: [UInt8] = [
        0xbe, 0x0c, 0x69, 0x0b, 0x9f, 0x66, 0x57, 0x5a, 0x1d, 0x76, 0x6b, 0x54, 0xe3, 0x68,
        0xc8, 0x4e,
    ]
    var epskIdentity: [UInt8] = [0x65, 0x70, 0x73, 0x6B]
    var serverSigningKey = P256.Signing.PrivateKey()
    func createQUICTestOptions(
        server: Bool = false,
        enableEarlyData: Bool,
        sourceConnectionIDLength: Int = 0,
        resumedTransportParameters: [UInt8]? = nil,
        resendRejectedEarlyDataAutomatically: Bool = false
    ) -> ProtocolOptions<QUICProtocol> {
        var tlsOptions = SwiftTLSProtocol.Options()
        tlsOptions.applicationProtocols = ["network_test"]
        tlsOptions.serverName = "quic-test.local"
        tlsOptions.enableEarlyData = enableEarlyData
        tlsOptions.resumedQUICTransportParameters = resumedTransportParameters
        tlsOptions.setExternalPSK(identity: epskIdentity, epsk: epskData)

        let quicOptions = QUICStreamProtocol.options()
        quicOptions.modifyTLSOptions { $0 = tlsOptions }

        if sourceConnectionIDLength > 0 {
            quicOptions.modifyConnectionOptions { $0.sourceConnectionIDLength = sourceConnectionIDLength }
        }

        if resendRejectedEarlyDataAutomatically {
            quicOptions.modifyConnectionOptions { $0.resendRejectedEarlyDataAutomatically = true }
        }

        return quicOptions
    }

    func transferPackets(
        sender: DatagramLowerHarness<TestDatagramLinkageFamily>,
        receiver: DatagramLowerHarness<TestDatagramLinkageFamily>,
        maximumBurst: Int
    ) -> Int {
        var packetsSent: Int = 0
        for _ in 0..<maximumBurst {  // limit burst amount
            if let outboundPacket = sender.extractLastOutboundPacket() {
                receiver.setNextInboundPacket(outboundPacket)
                packetsSent += 1
            } else {
                break
            }
        }
        return packetsSent
    }

    struct PairedUDPIPPaths {
        var client: DatagramLowerHarness<TestDatagramLinkageFamily>
        var server: DatagramLowerHarness<TestDatagramLinkageFamily>

        var clientTop: TestDatagramLinkageFamily.Lower
        var serverTop: TestDatagramLinkageFamily.Lower

        init(
            context: NetworkContext,
            storage: TestNetworkProtocolStorage,
            identifier: String,
            clientEndpoint: Endpoint,
            serverEndpoint: Endpoint,
            maximumDatagramSize: Int = 1500
        ) {
            let (clientUDPUpper, clientUDPLower) = storage.createTestUDPInstance()
            clientTop = clientUDPLower

            let clientUDPOptions = UDPProtocol.options()
            clientUDPOptions.noMetadata = true
            clientUDPOptions.setLogID(prefix: "C", parent: identifier, protocolLogIDNumber: 2)
            clientUDPOptions.setProtocolInstance(clientUDPLower.identifier)

            let (clientIPUpper, clientIPLower) = storage.createTestIPInstance()

            let clientIPOptions = IPProtocol.options()
            clientIPOptions.setLogID(prefix: "C", parent: identifier, protocolLogIDNumber: 3)
            clientIPOptions.setProtocolInstance(clientIPLower.identifier)

            let (serverUDPUpper, serverUDPLower) = storage.createTestUDPInstance()
            serverTop = serverUDPLower

            let serverUDPOptions = UDPProtocol.options()
            serverUDPOptions.noMetadata = true
            serverUDPOptions.setLogID(prefix: "L", parent: identifier, protocolLogIDNumber: 2)
            serverUDPOptions.setProtocolInstance(serverUDPLower.identifier)

            let (serverIPUpper, serverIPLower) = storage.createTestIPInstance()

            let serverIPOptions = IPProtocol.options()
            serverIPOptions.setLogID(prefix: "L", parent: identifier, protocolLogIDNumber: 3)
            serverIPOptions.setProtocolInstance(serverIPLower.identifier)

            let clientParameters = Parameters(context: context)

            let serverParameters = Parameters(context: context)

            let clientPath = PathProperties(parameters: clientParameters)
            let serverPath = PathProperties(parameters: serverParameters)

            clientParameters.defaultStack.transport = .udp(clientUDPOptions)
            clientParameters.defaultStack.internet = .ip(clientIPOptions)

            serverParameters.defaultStack.transport = .udp(serverUDPOptions)
            serverParameters.defaultStack.internet = .ip(serverIPOptions)

            let (clientLowerHarness, clientLowerHarnessLinkage) = storage.createDatagramLowerHarness(
                identifier: "Client" + identifier,
                context: context
            )
            client = clientLowerHarness

            let (serverLowerHarness, serverLowerHarnessLinkage) = storage.createDatagramLowerHarness(
                identifier: "Server" + identifier,
                context: context
            )
            server = serverLowerHarness

            client.maximumOutputSize = maximumDatagramSize
            server.maximumOutputSize = maximumDatagramSize

            // Attach from the upper linkage so both directions are bound: the upper protocol's
            // `lower` is set, and `invokeAttachLowerProtocol` calls back into
            // `invokeAttachUpperProtocol` on the lower protocol.
            try! clientUDPUpper.invokeAttachLowerProtocol(
                clientIPLower,
                remote: serverEndpoint,
                local: clientEndpoint,
                parameters: clientParameters,
                path: clientPath
            )
            try! clientIPUpper.invokeAttachLowerProtocol(
                clientLowerHarnessLinkage,
                remote: serverEndpoint,
                local: clientEndpoint,
                parameters: clientParameters,
                path: clientPath
            )

            try! serverUDPUpper.invokeAttachLowerProtocol(
                serverIPLower,
                remote: clientEndpoint,
                local: serverEndpoint,
                parameters: serverParameters,
                path: serverPath
            )
            try! serverIPUpper.invokeAttachLowerProtocol(
                serverLowerHarnessLinkage,
                remote: clientEndpoint,
                local: serverEndpoint,
                parameters: serverParameters,
                path: serverPath
            )
        }

        private func transferPackets(
            sender: DatagramLowerHarness<TestDatagramLinkageFamily>,
            receiver: DatagramLowerHarness<TestDatagramLinkageFamily>,
            maximumBurst: Int
        ) -> Int {
            var packetsSent: Int = 0
            for _ in 0..<maximumBurst {
                if let outboundPacket = sender.extractLastOutboundPacket() {
                    receiver.setNextInboundPacket(outboundPacket)
                    packetsSent += 1
                } else {
                    break
                }
            }
            return packetsSent
        }

        func transferPackets(maximumBurst: Int = 10) -> Int {
            (transferPackets(sender: client, receiver: server, maximumBurst: maximumBurst)
                + transferPackets(sender: server, receiver: client, maximumBurst: maximumBurst))
        }
    }

    @discardableResult
    func quicStackHandshake(
        clientEndpoint: Endpoint,
        serverEndpoint: Endpoint,
        dataToSend: [UInt8]? = nil,
        acceptEarlyData: Bool = true,
        resumedTransportParameters: [UInt8]? = nil,
        expectFailure: Bool = false,
        resendRejectedEarlyDataAutomatically: Bool = false,
        expectRoomReopenedAfterRejection: Bool = false,
        openSecondStreamDuringEarlyData: Bool = false,
        cancelFirstStreamBeforeHandshake: Bool = false,
        beforeFirstFlight: ((_ client: QUICConnection, _ server: QUICConnection) -> Void)? = nil
    ) -> [UInt8]? {
        let clientParameters = Parameters()

        let expectation = XCTestExpectation()
        let context = clientParameters.context
        var clientConnected = false
        var serverConnected = false
        var clientUpperHarness: StreamUpperHarness<TestStreamLinkageFamily>?
        var serverUpperHarness: NewStreamFlowHarness<TestStreamLinkageFamily>?
        var clientQUICInstance: InstanceIdentifier?
        var serverQUICInstance: InstanceIdentifier?
        var secondUpperHarness: StreamUpperHarness<TestStreamLinkageFamily>?
        var secondStreamConnectedBeforeHandshake: Bool?
        var packetsTransferred = false
        var clientHarnessTornDown = false

        let storage = TestNetworkProtocolStorage(context: context)

        var pairedPathsArray = [PairedUDPIPPaths]()
        #if !NETWORK_PRIVATE
        var quicConnections: [QUICConnection] = []
        #endif

        // Every exit has to run this: a connection left up keeps its timers armed on the shared
        // implicit context, and keeps running during the tests that follow in the same process.
        func stopAndTearDown() {
            let stopExpectation = XCTestExpectation()
            context.async {
                secondUpperHarness?.stop()
                if !clientHarnessTornDown {
                    clientUpperHarness?.stop()
                }
                serverUpperHarness?.stop()

                secondUpperHarness?.teardown()
                if !clientHarnessTornDown {
                    clientUpperHarness?.teardown()
                }
                serverUpperHarness?.teardown()
                storage.releaseHeldInstances()
                stopExpectation.fulfill()
            }
            wait(for: [stopExpectation], timeout: 10.0)
            #if !NETWORK_PRIVATE
            waitForQUICConnectionsToFinish(quicConnections, on: context)
            #endif
        }

        var earlyDataRejected = false
        var remoteTransportParameters: [UInt8]? = nil
        let rejectedExpectation = XCTestExpectation()
        let errorExpectation = XCTestExpectation()
        let roomReopenedExpectation = XCTestExpectation()

        context.async {
            defer { expectation.fulfill() }

            let pairedPaths = PairedUDPIPPaths(
                context: context,
                storage: storage,
                identifier: "1",
                clientEndpoint: clientEndpoint,
                serverEndpoint: serverEndpoint
            )
            pairedPathsArray.append(pairedPaths)

            let clientPath = PathProperties(parameters: clientParameters)
            let (clientQUICStreamListener, _, clientQUICMultipath) = storage.createTestQUICInstance()
            clientQUICInstance = clientQUICStreamListener.identifier
            #if !NETWORK_PRIVATE
            if let connection = storage.quicInstance(for: clientQUICStreamListener.base) {
                quicConnections.append(connection)
            }
            #endif

            let clientQUICOptions: ProtocolOptions<QUICProtocol>
            clientQUICOptions = self.createQUICTestOptions(
                server: false,
                enableEarlyData: true,
                resumedTransportParameters: resumedTransportParameters,
                resendRejectedEarlyDataAutomatically: resendRejectedEarlyDataAutomatically
            )
            clientQUICOptions.setLogID(prefix: "C", parent: "1", protocolLogIDNumber: 1)
            clientQUICOptions.setProtocolInstance(clientQUICStreamListener.identifier)

            clientParameters.defaultStack.prepend(applicationProtocol: .quic(clientQUICOptions))

            let (clientUpperHarnessInstance, clientUpperHarnessLinkage) = storage.createStreamUpperHarness(
                identifier: "Client",
                local: clientEndpoint,
                remote: serverEndpoint,
                parameters: clientParameters,
                path: clientPath,
                context: context
            )
            clientUpperHarness = clientUpperHarnessInstance
            guard let clientUpperHarness else {
                XCTFail("Failed to attach stack to client upper harness")
                return
            }

            do {
                try clientQUICStreamListener.invokeAttachUpperProtocolToNewFlow(
                    clientUpperHarnessLinkage,
                    remote: serverEndpoint,
                    local: clientEndpoint,
                    parameters: clientParameters,
                    path: clientPath
                )
            } catch {
                XCTFail("Failed to attach client upper harness to QUIC: \(error)")
                return
            }

            do {
                var clientQUICMultipath = clientQUICMultipath
                try clientQUICMultipath.invokeAttachLowerProtocolForNewPath(
                    pairedPaths.clientTop,
                    remote: serverEndpoint,
                    local: clientEndpoint,
                    parameters: clientParameters,
                    path: clientPath
                )
            } catch {
                XCTFail("Failed to attach client stack: \(error)")
                return
            }

            var serverParameters = Parameters()
            serverParameters.isServer = true
            let serverPath = PathProperties(parameters: serverParameters)
            let (serverQUICStreamListener, _, serverQUICMultipath) = storage.createTestQUICInstance()
            serverQUICInstance = serverQUICStreamListener.identifier
            #if !NETWORK_PRIVATE
            if let connection = storage.quicInstance(for: serverQUICStreamListener.base) {
                quicConnections.append(connection)
            }
            #endif

            let serverQUICOptions = self.createQUICTestOptions(server: true, enableEarlyData: acceptEarlyData)
            serverQUICOptions.setLogID(prefix: "L", parent: "1", protocolLogIDNumber: 1)
            serverQUICOptions.setProtocolInstance(serverQUICStreamListener.identifier)

            serverParameters.defaultStack.prepend(applicationProtocol: .quic(serverQUICOptions))

            let (serverUpperHarnessInstance, serverUpperHarnessLinkage) = storage.createNewStreamFlowHarness(
                identifier: "Server",
                local: serverEndpoint,
                remote: clientEndpoint,
                parameters: serverParameters,
                path: serverPath,
                context: context
            )
            serverUpperHarness = serverUpperHarnessInstance
            guard let serverUpperHarness else {
                XCTFail("Failed to attach QUIC to server upper harness")
                return
            }

            do {
                // Attach from the upper linkage so both directions are bound.
                try serverUpperHarnessLinkage.invokeAttachLowerProtocol(
                    serverQUICStreamListener,
                    remote: clientEndpoint,
                    local: serverEndpoint,
                    parameters: serverParameters,
                    path: serverPath
                )
            } catch {
                XCTFail("Failed to attach server upper harness to QUIC: \(error)")
                return
            }

            do {
                var serverQUICMultipath = serverQUICMultipath
                try serverQUICMultipath.invokeAttachLowerProtocolForNewPath(
                    pairedPaths.serverTop,
                    remote: clientEndpoint,
                    local: serverEndpoint,
                    parameters: serverParameters,
                    path: serverPath
                )
            } catch {
                XCTFail("Failed to attach server stack: \(error)")
                return
            }

            clientUpperHarness.completions.earlyDataRejected = {
                earlyDataRejected = true
                rejectedExpectation.fulfill()
            }

            clientUpperHarness.completions.receivedRemoteTransportParameters = { state in
                remoteTransportParameters = state
            }

            if expectFailure {
                clientUpperHarness.waitForError { error in
                    XCTAssertNotNil(error, "QUIC client did not report error")
                    errorExpectation.fulfill()
                }
            }

            serverUpperHarness.start { connected in
                serverConnected = true
                // The cancelled stream takes the client connection with it
                if !expectFailure, !cancelFirstStreamBeforeHandshake {
                    XCTAssertTrue(connected, "QUIC server failed to become connected")
                }
                expectation.fulfill()
            }

            clientUpperHarness.start { connected in
                clientConnected = true
                if !cancelFirstStreamBeforeHandshake {
                    XCTAssertTrue(connected, "QUIC client failed to become connected")
                }
            }

            if let dataToSend {
                Logger.test.info("Writing data to send")
                let wrote = clientUpperHarness.write(dataToSend, earlyData: true)
                XCTAssertTrue(wrote, "QUIC client failed to write")

                if expectRoomReopenedAfterRejection {
                    // The early data fills the send queue, so the stream reports no room and a
                    // writer waits to be told it has some again.
                    var roomWithEarlyDataQueued: Int?
                    do {
                        roomWithEarlyDataQueued = try clientUpperHarness.invokeGetOutboundStreamDataRoomAvailable()
                    } catch {
                        XCTFail("Reading the room failed: \(error)")
                    }
                    XCTAssertEqual(roomWithEarlyDataQueued, 0, "The early data must leave the stream with no room")
                    clientUpperHarness.discardPendingOutboundRoomAvailable()
                    clientUpperHarness.fromExternal { eventContext in
                        clientUpperHarness.waitForOutboundRoomAvailable(in: &eventContext) { _ in
                            roomReopenedExpectation.fulfill()
                        }
                    }
                }
            }

            if cancelFirstStreamBeforeHandshake {
                clientUpperHarness.stop()
                clientUpperHarness.teardown()
                clientHarnessTornDown = true
            }

            if openSecondStreamDuringEarlyData {
                let (secondHarness, secondLinkage) = storage.createStreamUpperHarness(
                    identifier: "Second",
                    local: clientEndpoint,
                    remote: serverEndpoint,
                    parameters: clientParameters,
                    path: clientPath,
                    context: context
                )
                secondUpperHarness = secondHarness
                do {
                    try clientQUICStreamListener.invokeAttachUpperProtocolToNewFlow(
                        secondLinkage,
                        remote: serverEndpoint,
                        local: clientEndpoint,
                        parameters: clientParameters,
                        path: clientPath
                    )
                } catch {
                    XCTFail("Failed to attach the second stream to QUIC: \(error)")
                    return
                }
                secondHarness.start { connected in
                    secondStreamConnectedBeforeHandshake = connected && !packetsTransferred
                }
            }

            if let beforeFirstFlight {
                guard let clientConnection = storage.quicInstance(for: clientQUICStreamListener.base),
                    let serverConnection = storage.quicInstance(for: serverQUICStreamListener.base)
                else {
                    XCTFail("Failed to find the QUIC connections")
                    return
                }
                beforeFirstFlight(clientConnection, serverConnection)
            }

            packetsTransferred = true
            while !serverConnected {
                if pairedPaths.transferPackets() == 0 {
                    break
                }
            }
        }

        if expectFailure {
            wait(for: [errorExpectation], timeout: 5.0)
        } else {

            wait(for: [expectation], timeout: 10.0)
            if !cancelFirstStreamBeforeHandshake {
                XCTAssertTrue(clientConnected, "QUIC stack client wasn't connected")
            }
            if !cancelFirstStreamBeforeHandshake {
                XCTAssertTrue(serverConnected, "QUIC stack server wasn't connected")

                XCTAssertNotNil(clientQUICInstance)
                XCTAssertNotNil(serverQUICInstance)
            }

            if openSecondStreamDuringEarlyData {
                XCTAssertEqual(
                    secondStreamConnectedBeforeHandshake,
                    true,
                    "A stream opened during early data did not connect before the handshake"
                )
            }

            if let dataToSend, !cancelFirstStreamBeforeHandshake {
                if !acceptEarlyData, !resendRejectedEarlyDataAutomatically {
                    wait(for: [rejectedExpectation], timeout: 5.0)
                    XCTAssertTrue(earlyDataRejected, "Early data not rejected")
                    if expectRoomReopenedAfterRejection {
                        wait(for: [roomReopenedExpectation], timeout: 5.0)
                        stopAndTearDown()
                        return nil
                    }
                    context.async {
                        Logger.test.info("Re-writing data to send")
                        let wrote = clientUpperHarness?.write(dataToSend) ?? false
                        XCTAssertTrue(wrote, "QUIC client failed to write")
                    }
                } else {
                    XCTAssertFalse(earlyDataRejected, "Early data rejected")
                }

                let receiveExpectation = XCTestExpectation()
                context.async {
                    Logger.test.info("Trying to read data")
                    func attemptServerRead() {
                        if pairedPathsArray.first?.transferPackets() == 0 {
                            // Wait for new writes from the client to be sent
                            context.async {
                                attemptServerRead()
                            }
                            return
                        }
                        Logger.test.info("Trying to read data")
                        if let readData = serverUpperHarness?.upperHarnesses.first?.read() {
                            XCTAssertEqual(readData, dataToSend)
                            receiveExpectation.fulfill()
                        }
                    }
                    attemptServerRead()
                }
                wait(for: [receiveExpectation], timeout: 5.0)
            }
        }

        stopAndTearDown()

        return remoteTransportParameters
    }

    #if !NETWORK_PRIVATE
    var fakeTransportParameters: TransportParameters {
        var transportParameters = TransportParameters()
        transportParameters.append(.initialMaxStreamsBidirectional(value: 8))
        transportParameters.append(.initialMaxStreamsUnidirectional(value: 8))
        transportParameters.append(.initialMaxStreamDataBidirectionalLocal(value: 2 * 1024 * 1024))
        transportParameters.append(.initialMaxStreamDataBidirectionalRemote(value: 2 * 1024 * 1024))
        transportParameters.append(.initialMaxStreamDataUnidirectional(value: 2 * 1024 * 1024))
        return transportParameters
    }
    #endif

    func testQUICExternalPSK() {
        let ipv4Client = Endpoint(address: IPv4Address(SwiftNetworkQUICEarlyDataTests.localIPv4Address)!, port: 1234)
        let ipv4Server = Endpoint(address: IPv4Address(SwiftNetworkQUICEarlyDataTests.localIPv4Address)!, port: 8080)
        quicStackHandshake(clientEndpoint: ipv4Client, serverEndpoint: ipv4Server)
    }

    #if !NETWORK_PRIVATE
    func testQUICExternalPSKWithEarlyData() {
        let ipv4Client = Endpoint(address: IPv4Address(SwiftNetworkQUICEarlyDataTests.localIPv4Address)!, port: 1234)
        let ipv4Server = Endpoint(address: IPv4Address(SwiftNetworkQUICEarlyDataTests.localIPv4Address)!, port: 8080)
        let transportParameters = fakeTransportParameters
        let serializedParameters = try? transportParameters.serialize(forEarlyData: true)
        quicStackHandshake(
            clientEndpoint: ipv4Client,
            serverEndpoint: ipv4Server,
            dataToSend: Array("Hello World!".utf8),
            resumedTransportParameters: serializedParameters
        )
    }
    #endif

    func testQUICExternalPSKWithEarlyDataResumption() {
        let ipv4Client = Endpoint(address: IPv4Address(SwiftNetworkQUICEarlyDataTests.localIPv4Address)!, port: 1234)
        let ipv4Server = Endpoint(address: IPv4Address(SwiftNetworkQUICEarlyDataTests.localIPv4Address)!, port: 8080)
        let transportParameters = quicStackHandshake(
            clientEndpoint: ipv4Client,
            serverEndpoint: ipv4Server,
            dataToSend: Array("Hello World!".utf8)
        )

        XCTAssertNotNil(
            transportParameters,
            "QUIC client failed to get transport parameters from server for resumption"
        )
        guard let transportParameters else { return }

        quicStackHandshake(
            clientEndpoint: ipv4Client,
            serverEndpoint: ipv4Server,
            dataToSend: Array("Hello World!".utf8),
            resumedTransportParameters: transportParameters
        )
    }

    /// The H3 control stream relies on this to send SETTINGS with the first request.
    func testStreamOpenedDuringEarlyDataConnectsBeforeTheHandshake() {
        let ipv4Client = Endpoint(address: IPv4Address(SwiftNetworkQUICEarlyDataTests.localIPv4Address)!, port: 1234)
        let ipv4Server = Endpoint(address: IPv4Address(SwiftNetworkQUICEarlyDataTests.localIPv4Address)!, port: 8080)
        let transportParameters = quicStackHandshake(
            clientEndpoint: ipv4Client,
            serverEndpoint: ipv4Server,
            dataToSend: Array("Hello World!".utf8)
        )
        guard let transportParameters else {
            XCTFail("QUIC client failed to get transport parameters from server for resumption")
            return
        }

        quicStackHandshake(
            clientEndpoint: ipv4Client,
            serverEndpoint: ipv4Server,
            dataToSend: Array("Hello World!".utf8),
            resumedTransportParameters: transportParameters,
            openSecondStreamDuringEarlyData: true
        )
    }

    func testStreamCancelledBeforeHandshakeDetachesCleanly() {
        let ipv4Client = Endpoint(address: IPv4Address(SwiftNetworkQUICEarlyDataTests.localIPv4Address)!, port: 1234)
        let ipv4Server = Endpoint(address: IPv4Address(SwiftNetworkQUICEarlyDataTests.localIPv4Address)!, port: 8080)
        let transportParameters = quicStackHandshake(
            clientEndpoint: ipv4Client,
            serverEndpoint: ipv4Server,
            dataToSend: Array("Hello World!".utf8)
        )
        guard let transportParameters else {
            XCTFail("QUIC client failed to get transport parameters from server for resumption")
            return
        }

        quicStackHandshake(
            clientEndpoint: ipv4Client,
            serverEndpoint: ipv4Server,
            dataToSend: Array("Hello World!".utf8),
            resumedTransportParameters: transportParameters,
            cancelFirstStreamBeforeHandshake: true
        )
    }

    #if !NETWORK_PRIVATE
    func testQUICExternalPSKWithEarlyDataInvalidTransportParameters() throws {
        let ipv4Client = Endpoint(address: IPv4Address(SwiftNetworkQUICEarlyDataTests.localIPv4Address)!, port: 1234)
        let ipv4Server = Endpoint(address: IPv4Address(SwiftNetworkQUICEarlyDataTests.localIPv4Address)!, port: 8080)
        var transportParameters = fakeTransportParameters
        transportParameters.remove(.initialMaxStreamsBidirectional)
        transportParameters.append(.initialMaxStreamsBidirectional(value: 16))
        let serializedParameters = try? transportParameters.serialize(forEarlyData: true)
        quicStackHandshake(
            clientEndpoint: ipv4Client,
            serverEndpoint: ipv4Server,
            dataToSend: Array("Hello World!".utf8),
            resumedTransportParameters: serializedParameters,
            expectFailure: true
        )
    }

    func testQUICExternalPSKWithEarlyDataNotAccepted() throws {
        let ipv4Client = Endpoint(address: IPv4Address(SwiftNetworkQUICEarlyDataTests.localIPv4Address)!, port: 1234)
        let ipv4Server = Endpoint(address: IPv4Address(SwiftNetworkQUICEarlyDataTests.localIPv4Address)!, port: 8080)
        let transportParameters = fakeTransportParameters
        let serializedParameters = try? transportParameters.serialize(forEarlyData: true)
        quicStackHandshake(
            clientEndpoint: ipv4Client,
            serverEndpoint: ipv4Server,
            dataToSend: Array("Hello World!".utf8),
            acceptEarlyData: false,
            resumedTransportParameters: serializedParameters
        )
    }

    func testQUICEarlyDataRejectionReopensTheRoomOfAStreamWithQueuedEarlyData() throws {
        let ipv4Client = Endpoint(address: IPv4Address(SwiftNetworkQUICEarlyDataTests.localIPv4Address)!, port: 1234)
        let ipv4Server = Endpoint(address: IPv4Address(SwiftNetworkQUICEarlyDataTests.localIPv4Address)!, port: 8080)
        let serializedParameters = try? fakeTransportParameters.serialize(forEarlyData: true)
        quicStackHandshake(
            clientEndpoint: ipv4Client,
            serverEndpoint: ipv4Server,
            dataToSend: [UInt8](repeating: 0x5a, count: 64 * 1024),
            acceptEarlyData: false,
            resumedTransportParameters: serializedParameters,
            expectRoomReopenedAfterRejection: true
        )
    }

    func testQUICExternalPSKWithEarlyDataNotAcceptedAutomaticResent() {
        let ipv4Client = Endpoint(address: IPv4Address(SwiftNetworkQUICEarlyDataTests.localIPv4Address)!, port: 1234)
        let ipv4Server = Endpoint(address: IPv4Address(SwiftNetworkQUICEarlyDataTests.localIPv4Address)!, port: 8080)
        let transportParameters = fakeTransportParameters
        let serializedParameters = try? transportParameters.serialize(forEarlyData: true)
        quicStackHandshake(
            clientEndpoint: ipv4Client,
            serverEndpoint: ipv4Server,
            dataToSend: Array("Hello World!".utf8),
            acceptEarlyData: false,
            resumedTransportParameters: serializedParameters,
            resendRejectedEarlyDataAutomatically: true
        )
    }

    func testQUICServerClosesOnRetireConnectionIDInEarlyData() {
        // RFC 9000 §12.5: RETIRE_CONNECTION_ID cannot be sent in 0-RTT packets (erratum 7365 fixes
        // Table 3 to match), so the server treats one as a PROTOCOL_VIOLATION
        let ipv4Client = Endpoint(address: IPv4Address(SwiftNetworkQUICEarlyDataTests.localIPv4Address)!, port: 1234)
        let ipv4Server = Endpoint(address: IPv4Address(SwiftNetworkQUICEarlyDataTests.localIPv4Address)!, port: 8080)
        let transportParameters = fakeTransportParameters
        let serializedParameters = try? transportParameters.serialize(forEarlyData: true)
        var serverConnection: QUICConnection?
        quicStackHandshake(
            clientEndpoint: ipv4Client,
            serverEndpoint: ipv4Server,
            dataToSend: Array("Hello World!".utf8),
            resumedTransportParameters: serializedParameters,
            expectFailure: true,
            beforeFirstFlight: { client, server in
                serverConnection = server
                client.fromExternal { eventContext in
                    // The client has no Handshake keys yet, so application data goes out in 0-RTT packets
                    client.withPendingItems(for: .applicationData) {
                        $0.addRetireConnectionID(FrameRetireConnectionID(sequence: 0))
                    }
                    client.sendFrames(in: &eventContext)
                }
            }
        )
        XCTAssertEqual(
            serverConnection?.closeError?.code,
            QUICTransportError.QUICTransportErrorCode.protocolViolation.rawValue,
            "Server did not close on RETIRE_CONNECTION_ID in a 0-RTT packet"
        )
        // Processing the frame also fails with PROTOCOL_VIOLATION, so only the frame type shows that
        // the 0-RTT check rejected it
        XCTAssertEqual(serverConnection?.closeFrameType, .retireConnectionID)
    }
    #endif
}
#endif
#endif

#endif
