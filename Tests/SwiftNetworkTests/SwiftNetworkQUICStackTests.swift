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
final class SwiftNetworkQUICStackTests: NetTestCase {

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

    var clientSigningKey = P256.Signing.PrivateKey()
    var serverSigningKey = P256.Signing.PrivateKey()
    func createQUICTestOptions(
        server: Bool = false,
        mutualAuthentication: Bool = false,
        sourceConnectionIDLength: Int = 0
    ) -> ProtocolOptions<QUICProtocol> {
        var tlsOptions = SwiftTLSProtocol.Options()
        tlsOptions.applicationProtocols = ["network_test"]
        tlsOptions.serverName = "quic-test.local"
        if server {
            if mutualAuthentication {
                tlsOptions.clientAuthRequired = true
                tlsOptions.trustedRawPublicKeyCertificates = [[UInt8](clientSigningKey.publicKey.derRepresentation)]
            }
            tlsOptions.rawPrivateKey = [UInt8](serverSigningKey.rawRepresentation)
        } else {
            if mutualAuthentication {
                tlsOptions.rawPrivateKey = [UInt8](clientSigningKey.rawRepresentation)
            }
            tlsOptions.trustedRawPublicKeyCertificates = [[UInt8](serverSigningKey.publicKey.derRepresentation)]
        }

        let quicOptions = QUICStreamProtocol.options()
        quicOptions.modifyTLSOptions { $0 = tlsOptions }

        if sourceConnectionIDLength > 0 {
            quicOptions.modifyConnectionOptions { $0.sourceConnectionIDLength = sourceConnectionIDLength }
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

    func quicStackHandshake(
        clientEndpoint: Endpoint,
        serverEndpoint: Endpoint,
        mutualAuthentication: Bool = false,
        migrateCount: Int = 0,
        dataToSend: [UInt8]? = nil
    ) {
        let clientParameters = Parameters()

        let expectation = XCTestExpectation()
        let context = clientParameters.context

        let storage = TestNetworkProtocolStorage(context: context)

        var clientConnected = false
        var serverConnected = false
        var clientUpperHarness: StreamUpperHarness<TestStreamLinkageFamily>?
        var serverUpperHarness: NewStreamFlowHarness<TestStreamLinkageFamily>?
        var clientQUICMultipathLinkage: TestDatagramMultipathLinkage?
        var serverQUICMultipathLinkage: TestDatagramMultipathLinkage?

        var pairedPathsArray = [PairedUDPIPPaths]()
        #if !NETWORK_PRIVATE
        var quicConnections: [QUICConnection] = []
        #endif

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
            clientQUICMultipathLinkage = clientQUICMultipath
            #if !NETWORK_PRIVATE
            if let connection = storage.quicInstance(for: clientQUICStreamListener.base) {
                quicConnections.append(connection)
            }
            #endif

            let clientQUICOptions: ProtocolOptions<QUICProtocol>
            if migrateCount > 0 {
                clientQUICOptions = self.createQUICTestOptions(
                    server: false,
                    mutualAuthentication: mutualAuthentication,
                    sourceConnectionIDLength: 8
                )
            } else {
                clientQUICOptions = self.createQUICTestOptions(
                    server: false,
                    mutualAuthentication: mutualAuthentication
                )
            }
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
            XCTAssertNotNil(clientUpperHarness, "Failed to attach stack to client upper harness")
            guard let clientUpperHarness else {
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
                XCTAssertTrue(false, "Failed to attach client upper harness to QUIC")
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
                XCTAssertTrue(false, "Failed to attach client stack")
            }

            var serverParameters = Parameters()
            serverParameters.isServer = true
            let serverPath = PathProperties(parameters: serverParameters)
            let (serverQUICStreamListener, _, serverQUICMultipath) = storage.createTestQUICInstance()
            serverQUICMultipathLinkage = serverQUICMultipath
            #if !NETWORK_PRIVATE
            if let connection = storage.quicInstance(for: serverQUICStreamListener.base) {
                quicConnections.append(connection)
            }
            #endif

            let serverQUICOptions = self.createQUICTestOptions(
                server: true,
                mutualAuthentication: mutualAuthentication
            )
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
            XCTAssertNotNil(serverUpperHarness, "Failed to attach QUIC to server upper harness")
            guard let serverUpperHarness else {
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
                XCTAssertTrue(false, "Failed to attach server upper harness to QUIC")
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
                XCTAssertTrue(false, "Failed to attach server stack")
            }

            serverUpperHarness.start { connected in
                serverConnected = true
                XCTAssertTrue(connected, "QUIC stack server failed to become connected")
                expectation.fulfill()
            }

            clientUpperHarness.start { connected in
                clientConnected = true
                XCTAssertTrue(connected, "QUIC stack client failed to become connected")
            }

            while !serverConnected {
                if pairedPaths.transferPackets() == 0 {
                    break
                }
            }
        }

        wait(for: [expectation], timeout: 10.0)
        XCTAssertTrue(clientConnected, "QUIC stack client wasn't connected")
        XCTAssertTrue(serverConnected, "QUIC stack server wasn't connected")

        XCTAssertNotNil(clientQUICMultipathLinkage)
        XCTAssertNotNil(serverQUICMultipathLinkage)
        guard let clientQUICMultipathLinkage, let serverQUICMultipathLinkage else {
            return
        }

        let eventExpectation = XCTestExpectation()
        context.async {
            clientUpperHarness?.invokeConnectionIdleEvent()
            clientUpperHarness?.invokeConnectionReusedEvent()
            pairedPathsArray.first?.client.deliverViableEvent()

            // The handshake validated the path it ran on, on both sides, once it was confirmed.
            // The server confirms it on completing it; the client on HANDSHAKE_DONE, which a
            // further exchange delivers.
            let clientConnection = storage.quicInstance(for: clientQUICMultipathLinkage.base)
            for _ in 0..<10 where clientConnection?.isHandshakeConfirmed == false {
                if pairedPathsArray.first?.transferPackets() == 0 {
                    break
                }
            }
            for (side, linkage) in [("Client", clientQUICMultipathLinkage), ("Server", serverQUICMultipathLinkage)] {
                guard let connection = storage.quicInstance(for: linkage.base) else {
                    XCTFail("\(side) QUIC connection not found")
                    continue
                }
                XCTAssertTrue(connection.isHandshakeConfirmed, "\(side) handshake not confirmed")
                XCTAssertEqual(
                    connection.withCurrentPath { (path: inout QUICPath) in path.state },
                    .validated,
                    "\(side) handshake path not validated"
                )
            }
            eventExpectation.fulfill()
        }
        wait(for: [eventExpectation], timeout: 5.0)

        if let dataToSend {
            let receiveExpectation = XCTestExpectation()
            context.async {
                Logger.test.info("Writing data to send")
                _ = clientUpperHarness?.write(dataToSend)
                for _ in 0..<10 {
                    if pairedPathsArray.first?.transferPackets() == 0 {
                        break
                    }
                    if let readData = serverUpperHarness?.upperHarnesses.first?.read() {
                        XCTAssertEqual(readData, dataToSend)
                        receiveExpectation.fulfill()
                    }
                }
            }
            wait(for: [receiveExpectation], timeout: 5.0)
        }

        for index in 0..<migrateCount {
            let migrationExpectation = XCTestExpectation()
            context.async {
                let pathIndex = 2 + index
                Logger.test.info("Creating path \(pathIndex)")
                let pairedPaths = PairedUDPIPPaths(
                    context: context,
                    storage: storage,
                    identifier: "\(pathIndex)",
                    clientEndpoint: clientEndpoint,
                    serverEndpoint: serverEndpoint
                )
                pairedPathsArray.append(pairedPaths)
                do {
                    let clientParameters = Parameters()
                    let clientPath = PathProperties(parameters: Parameters())
                    let serverParameters = Parameters()
                    let severPath = PathProperties(parameters: Parameters())

                    var clientQUICMultipathLinkage = clientQUICMultipathLinkage
                    try clientQUICMultipathLinkage.invokeAttachLowerProtocolForNewPath(
                        pairedPaths.clientTop,
                        remote: serverEndpoint,
                        local: clientEndpoint,
                        parameters: clientParameters,
                        path: clientPath
                    )
                    var serverQUICMultipathLinkage = serverQUICMultipathLinkage
                    try serverQUICMultipathLinkage.invokeAttachLowerProtocolForNewPath(
                        pairedPaths.serverTop,
                        remote: clientEndpoint,
                        local: serverEndpoint,
                        parameters: serverParameters,
                        path: severPath
                    )
                } catch {
                    XCTAssertTrue(false, "Failed to attach stacks to the new path")
                }

                // First, let the server know about the path
                pairedPaths.server.deliverPathIsNotPrimary()

                // Then, tell the client to switch to the path
                pairedPaths.client.deliverPathIsPrimary()

                for _ in 0..<2 {
                    if pairedPaths.transferPackets() == 0 {
                        break
                    }
                }

                // The client keeps the paths it migrated away from, so it can go back to them
                // without probing again. Each was validated, the handshake path by the handshake
                // and the rest by probing.
                if let clientConnection = storage.quicInstance(for: clientQUICMultipathLinkage.base) {
                    XCTAssertEqual(
                        clientConnection.pathCount,
                        pathIndex,
                        "Unexpected path count after migration \(pathIndex)"
                    )
                    let currentPathID = clientConnection.currentPathID
                    clientConnection.applyToAllPaths { (path: borrowing QUICPath) in
                        guard path.pathIdentifier != currentPathID else { return }
                        XCTAssertTrue(
                            path.isValidated,
                            "Path \(path.pathIdentifier) left in \(path.state) after migration \(pathIndex)"
                        )
                    }
                }

                if let dataToSend {
                    Logger.test.info("Writing data to send on path \(pathIndex)")
                    _ = clientUpperHarness?.write(dataToSend)
                    for _ in 0..<10 {
                        if pairedPaths.transferPackets() == 0 {
                            break
                        }
                        if let readData = serverUpperHarness?.upperHarnesses.first?.read() {
                            XCTAssertEqual(readData, dataToSend)
                            migrationExpectation.fulfill()
                        }
                    }
                } else {
                    migrationExpectation.fulfill()
                }
            }
            wait(for: [migrationExpectation], timeout: 5.0)
        }

        let stopExpectation = XCTestExpectation()
        context.async {
            clientUpperHarness?.stop()
            serverUpperHarness?.stop()

            clientUpperHarness?.teardown()
            serverUpperHarness?.teardown()
            storage.releaseHeldInstances()
            stopExpectation.fulfill()
        }
        wait(for: [stopExpectation], timeout: 10.0)
        #if !NETWORK_PRIVATE
        waitForQUICConnectionsToFinish(quicConnections, on: context)
        #endif
    }

    func testQUICStackHandshakeIPv4() {
        let ipv4Client = Endpoint(address: IPv4Address(SwiftNetworkQUICStackTests.localIPv4Address)!, port: 1234)
        let ipv4Server = Endpoint(address: IPv4Address(SwiftNetworkQUICStackTests.localIPv4Address)!, port: 8080)
        quicStackHandshake(clientEndpoint: ipv4Client, serverEndpoint: ipv4Server)
    }

    func testQUICStackHandshakeIPv6() {
        let ipv6Client = Endpoint(address: IPv6Address(SwiftNetworkQUICStackTests.localIPv6Address)!, port: 1234)
        let ipv6Server = Endpoint(address: IPv6Address(SwiftNetworkQUICStackTests.localIPv6Address)!, port: 8080)
        quicStackHandshake(clientEndpoint: ipv6Client, serverEndpoint: ipv6Server)
    }

    func testQUICStackHandshakeMutualAuthentication() {
        let ipv4Client = Endpoint(address: IPv4Address(SwiftNetworkQUICStackTests.localIPv4Address)!, port: 1234)
        let ipv4Server = Endpoint(address: IPv4Address(SwiftNetworkQUICStackTests.localIPv4Address)!, port: 8080)
        quicStackHandshake(clientEndpoint: ipv4Client, serverEndpoint: ipv4Server, mutualAuthentication: true)
    }

    func testQUICStackHandshakeWithData() {
        let ipv4Client = Endpoint(address: IPv4Address(SwiftNetworkQUICStackTests.localIPv4Address)!, port: 1234)
        let ipv4Server = Endpoint(address: IPv4Address(SwiftNetworkQUICStackTests.localIPv4Address)!, port: 8080)
        quicStackHandshake(
            clientEndpoint: ipv4Client,
            serverEndpoint: ipv4Server,
            dataToSend: Array("Hello World!".utf8)
        )
    }

    func testQUICStackHandshakeMutualAuthenticationWithData() {
        let ipv4Client = Endpoint(address: IPv4Address(SwiftNetworkQUICStackTests.localIPv4Address)!, port: 1234)
        let ipv4Server = Endpoint(address: IPv4Address(SwiftNetworkQUICStackTests.localIPv4Address)!, port: 8080)
        quicStackHandshake(
            clientEndpoint: ipv4Client,
            serverEndpoint: ipv4Server,
            mutualAuthentication: true,
            dataToSend: Array("Hello World!".utf8)
        )
    }

    func testQUICStackHandshakeMigration() {
        let ipv4Client = Endpoint(address: IPv4Address(SwiftNetworkQUICStackTests.localIPv4Address)!, port: 1234)
        let ipv4Server = Endpoint(address: IPv4Address(SwiftNetworkQUICStackTests.localIPv4Address)!, port: 8080)
        quicStackHandshake(clientEndpoint: ipv4Client, serverEndpoint: ipv4Server, migrateCount: 2)
    }

    func testQUICStackHandshakeMigrationWithData() {
        let ipv4Client = Endpoint(address: IPv4Address(SwiftNetworkQUICStackTests.localIPv4Address)!, port: 1234)
        let ipv4Server = Endpoint(address: IPv4Address(SwiftNetworkQUICStackTests.localIPv4Address)!, port: 8080)
        quicStackHandshake(
            clientEndpoint: ipv4Client,
            serverEndpoint: ipv4Server,
            migrateCount: 2,
            dataToSend: Array("Hello World!".utf8)
        )
    }

    func testQUICStackMigrationDoesNotLeakPaths() {
        let ipv4Client = Endpoint(address: IPv4Address(SwiftNetworkQUICStackTests.localIPv4Address)!, port: 1234)
        let ipv4Server = Endpoint(address: IPv4Address(SwiftNetworkQUICStackTests.localIPv4Address)!, port: 8080)
        quicStackHandshake(
            clientEndpoint: ipv4Client,
            serverEndpoint: ipv4Server,
            migrateCount: 4,
            dataToSend: Array("Hello World!".utf8)
        )
    }

    func testQUICPathEvents() {
        // 10.0.0.99 - new client address simulating the client switching network interfaces
        // So this test would be client initiated migration
        let newLocalIPv4Address: [UInt8] = [0x0a, 0x00, 0x00, 0x63]

        let clientEndpoint = Endpoint(
            address: IPv4Address(SwiftNetworkQUICStackTests.localIPv4Address)!,
            port: 1234
        )
        let serverAddress = IPv4Address(SwiftNetworkQUICStackTests.localIPv4Address)!
        let serverPort: UInt16 = UInt16(8080)
        let serverEndpoint = Endpoint(
            address: serverAddress,
            port: serverPort
        )
        // The client gets a new source address; the server address stays fixed.
        let newClientAddress = IPv4Address(newLocalIPv4Address)!
        let newCLientPort = UInt16(4321)
        let newClientEndpoint = Endpoint(
            address: newClientAddress,
            port: newCLientPort
        )

        let clientParameters = Parameters()
        let context = clientParameters.context

        let handshakeExpectation = XCTestExpectation(description: "QUIC handshake complete")
        let pathChangedExpectation = XCTestExpectation(description: "pathChanged event received")
        let pathValidatedExpectation = XCTestExpectation(description: "pathValidated event received")
        let pathCIDAssignedExpectation = XCTestExpectation(description: "pathCIDAssigned event received")
        let pathCurrentExpectation = XCTestExpectation(description: "pathCurrent event received")

        let storage = TestNetworkProtocolStorage(context: context)

        var clientQUICMultipathLinkage: TestDatagramMultipathLinkage?
        var serverQUICMultipathLinkage: TestDatagramMultipathLinkage?
        var clientUpperHarness: StreamUpperHarness<TestStreamLinkageFamily>?
        var serverUpperHarness: NewStreamFlowHarness<TestStreamLinkageFamily>?
        var pairedPathsArray = [PairedUDPIPPaths]()
        #if !NETWORK_PRIVATE
        var quicConnections: [QUICConnection] = []
        #endif

        var receivedPathChangedInfo: QUICPathInfo?
        var receivedPathValidatedInfo: QUICPathInfo?
        var receivedpathCIDAssignedInfo: QUICPathInfo?
        var receivedPathCurrentInfo: QUICPathInfo?

        context.async {
            defer { handshakeExpectation.fulfill() }

            let initialPaths = PairedUDPIPPaths(
                context: context,
                storage: storage,
                identifier: "1",
                clientEndpoint: clientEndpoint,
                serverEndpoint: serverEndpoint
            )
            pairedPathsArray.append(initialPaths)

            let clientQUICOptions = self.createQUICTestOptions(
                server: false,
                sourceConnectionIDLength: 8
            )
            clientQUICOptions.setLogID(prefix: "C", parent: "pathEvents", protocolLogIDNumber: 1)
            let (clientQUICStreamListener, _, clientQUICMultipath) = storage.createTestQUICInstance()
            clientQUICMultipathLinkage = clientQUICMultipath
            #if !NETWORK_PRIVATE
            if let connection = storage.quicInstance(for: clientQUICStreamListener.base) {
                quicConnections.append(connection)
            }
            #endif
            clientQUICOptions.setProtocolInstance(clientQUICStreamListener.identifier)

            clientParameters.defaultStack.prepend(applicationProtocol: .quic(clientQUICOptions))

            let clientPath = PathProperties(parameters: clientParameters)
            let (clientUpperHarnessInstance, clientUpperHarnessLinkage) = storage.createStreamUpperHarness(
                identifier: "Client",
                local: clientEndpoint,
                remote: serverEndpoint,
                parameters: clientParameters,
                path: clientPath,
                context: context
            )
            clientUpperHarness = clientUpperHarnessInstance
            XCTAssertNotNil(clientUpperHarness)
            guard let clientUpperHarness else { return }

            try! clientQUICStreamListener.invokeAttachUpperProtocolToNewFlow(
                clientUpperHarnessLinkage,
                remote: serverEndpoint,
                local: clientEndpoint,
                parameters: clientParameters,
                path: clientPath
            )

            do {
                var clientQUICMultipath = clientQUICMultipath
                try clientQUICMultipath.invokeAttachLowerProtocolForNewPath(
                    initialPaths.clientTop,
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
            let serverQUICOptions = self.createQUICTestOptions(server: true)
            serverQUICOptions.setLogID(prefix: "L", parent: "pathEvents", protocolLogIDNumber: 1)
            let (serverQUICStreamListener, _, serverQUICMultipath) = storage.createTestQUICInstance()
            serverQUICMultipathLinkage = serverQUICMultipath
            #if !NETWORK_PRIVATE
            if let connection = storage.quicInstance(for: serverQUICStreamListener.base) {
                quicConnections.append(connection)
            }
            #endif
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
            XCTAssertNotNil(serverUpperHarness)
            guard let serverUpperHarness else { return }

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
                    initialPaths.serverTop,
                    remote: clientEndpoint,
                    local: serverEndpoint,
                    parameters: serverParameters,
                    path: serverPath
                )
            } catch {
                XCTFail("Failed to attach server stack: \(error)")
                return
            }

            // Register path event callbacks on the server-side connection harness
            serverUpperHarness.completions.pathChanged = { pathInfo in
                receivedPathChangedInfo = pathInfo
                pathChangedExpectation.fulfill()
            }
            serverUpperHarness.completions.pathValidated = { pathInfo in
                receivedPathValidatedInfo = pathInfo
                pathValidatedExpectation.fulfill()
            }

            serverUpperHarness.completions.pathCIDAssigned = { pathInfo in
                receivedpathCIDAssignedInfo = pathInfo
                pathCIDAssignedExpectation.fulfill()
            }

            serverUpperHarness.completions.pathCurrent = { pathInfo in
                receivedPathCurrentInfo = pathInfo
                pathCurrentExpectation.fulfill()
            }

            var serverConnected = false
            serverUpperHarness.start { connected in
                serverConnected = true
                XCTAssertTrue(connected)
                handshakeExpectation.fulfill()
            }

            clientUpperHarness.start { connected in
                XCTAssertTrue(connected)
            }

            while !serverConnected {
                if initialPaths.transferPackets() == 0 { break }
            }
        }

        wait(for: [handshakeExpectation], timeout: 10.0)
        XCTAssertNotNil(clientQUICMultipathLinkage)
        XCTAssertNotNil(serverQUICMultipathLinkage)
        guard var clientQUICMultipathLinkage, var serverQUICMultipathLinkage else { return }

        // Migration: client switches to a new source address, server address is unchanged
        let migrationExpectation = XCTestExpectation(description: "migration path complete")
        context.async {
            defer { migrationExpectation.fulfill() }

            // The server endpoint is the same — only the clients source address changes.
            let migrationPaths = PairedUDPIPPaths(
                context: context,
                storage: storage,
                identifier: "2",
                clientEndpoint: newClientEndpoint,
                serverEndpoint: serverEndpoint,
                maximumDatagramSize: 1500
            )
            pairedPathsArray.append(migrationPaths)

            let clientMigrationParameters = Parameters()
            let serverMigrationParameters = Parameters()

            try! clientQUICMultipathLinkage.invokeAttachLowerProtocolForNewPath(
                migrationPaths.clientTop,
                remote: serverEndpoint,
                local: newClientEndpoint,
                parameters: clientMigrationParameters,
                path: PathProperties(parameters: clientMigrationParameters)
            )
            try! serverQUICMultipathLinkage.invokeAttachLowerProtocolForNewPath(
                migrationPaths.serverTop,
                remote: newClientEndpoint,
                local: serverEndpoint,
                parameters: serverMigrationParameters,
                path: PathProperties(parameters: serverMigrationParameters)
            )

            migrationPaths.server.deliverPathIsNotPrimary()
            migrationPaths.client.deliverPathIsPrimary()

            for _ in 0..<10 {
                if migrationPaths.transferPackets() == 0 { break }
            }
        }

        wait(for: [migrationExpectation], timeout: 10.0)
        wait(
            for: [
                pathChangedExpectation, pathCIDAssignedExpectation, pathValidatedExpectation, pathCurrentExpectation,
            ],
            timeout: 10.0
        )

        XCTAssertNotNil(receivedPathChangedInfo, "Expected pathChanged event")
        XCTAssertNotNil(receivedpathCIDAssignedInfo, "Expected pathCIDAssigned event")
        XCTAssertNotNil(receivedPathValidatedInfo, "Expected pathValidated event")

        // This validations are for the server side so the remote should change here
        if let pathInfo = receivedPathValidatedInfo {
            XCTAssertTrue(pathInfo.isValidated)
            XCTAssertTrue(pathInfo.local == AddressEndpoint(address: serverAddress, port: serverPort))
            XCTAssertTrue(pathInfo.remote == AddressEndpoint(address: newClientAddress, port: newCLientPort))
        }
        if let pathInfo = receivedPathChangedInfo {
            XCTAssertTrue(pathInfo.local == AddressEndpoint(address: serverAddress, port: serverPort))
            XCTAssertTrue(pathInfo.remote == AddressEndpoint(address: newClientAddress, port: newCLientPort))
        }
        if let pathInfo = receivedpathCIDAssignedInfo {
            XCTAssertTrue(pathInfo.local == AddressEndpoint(address: serverAddress, port: serverPort))
            XCTAssertTrue(pathInfo.remote == AddressEndpoint(address: newClientAddress, port: newCLientPort))
        }
        XCTAssertNotNil(receivedPathCurrentInfo, "Expected pathCurrent event")
        if let pathInfo = receivedPathCurrentInfo {
            XCTAssertTrue(pathInfo.local == AddressEndpoint(address: serverAddress, port: serverPort))
            XCTAssertTrue(pathInfo.remote == AddressEndpoint(address: newClientAddress, port: newCLientPort))
        }

        let stopExpectation = XCTestExpectation(description: "stop")
        context.async {
            clientUpperHarness?.stop()
            serverUpperHarness?.stop()
            clientUpperHarness?.teardown()
            serverUpperHarness?.teardown()
            // The storage holds every harness it made so the test can reach them, so dropping them
            // is what breaks the cycle between a harness and the storage its linkage names.
            storage.releaseHeldInstances()
            stopExpectation.fulfill()
        }
        wait(for: [stopExpectation], timeout: 10.0)
        #if !NETWORK_PRIVATE
        waitForQUICConnectionsToFinish(quicConnections, on: context)
        #endif
    }

    // After the handshake the same limit applies to any address the server has not validated yet
    // (RFC 9000 - section 8). A PATH_CHALLENGE datagram may stay below 1200 bytes when the limit does
    // not allow more. One forged 61-byte datagram arrives on a new path whose address
    // never answers.
    func testPathValidationStaysWithinAmplificationLimitOnUnvalidatedPath() {
        // The client defaults to zero-length CIDs, which leaves the server nothing to send on a
        // new path with.
        let clientOptions = QUICProtocol.options()
        clientOptions.connectionOptions.initialSourceConnectionID = QUICConnectionID(8)

        let harness = QUICTestHarness()
        harness.runQUICTest(
            clientOptions: clientOptions,
            afterHandshake: { harness in
                guard let server = harness.state?.serverInstance else {
                    XCTFail("Server instance missing after handshake")
                    return
                }

                // The server needs a spare CID from the client before it can send on a new path.
                var hasSpareCID = false
                for _ in 0..<20 {
                    harness.onContext { hasSpareCID = server.remoteCIDs.contains { !$0.used } }
                    if hasSpareCID { break }
                    _ = XCTWaiter.wait(for: [XCTestExpectation(description: "Wait for a spare CID")], timeout: 0.1)
                }
                XCTAssertTrue(hasSpareCID, "Server never received a spare CID from the client")

                // The path an embedder creates when a datagram arrives from an unknown address.
                let newPort = BridgeDatagramProtocol.BridgeInstance.nextGeneratedPort
                let local = Endpoint(address: IPv4Address(QUICTestHarness.serverIPv4Address)!, port: newPort)
                let unvalidated = Endpoint(address: IPv4Address([192, 0, 2, 1])!, port: 4433)
                var newPath: MultiplexingPathIdentifier?
                harness.onContext {
                    let bridge = harness.storage.createTestBridgeDatagramInstance()
                    let bridgeOptions = BridgeDatagramProtocol.options()
                    bridgeOptions.setProtocolInstance(bridge.identifier)
                    var parameters = Parameters()
                    parameters.context = harness.context
                    parameters.isServer = true
                    parameters.defaultStack.link = .custom(bridgeOptions)
                    var pathProperties = PathProperties(parameters: parameters)
                    pathProperties.effectiveMTU = 1500
                    var instance = server
                    do {
                        _ = try instance.fromExternal { eventContext throws(NetworkError) in
                            try instance.attachLowerProtocolForNewPath(
                                bridge.base,
                                remote: unvalidated,
                                local: local,
                                parameters: parameters,
                                path: pathProperties,
                                completingUpperLinkage: {
                                    harness.storage.completingPathLinkage($0, connection: server)
                                },
                                in: &eventContext
                            )
                        }
                    } catch {
                        XCTFail("Failed to attach the new path: \(error)")
                        return
                    }
                    newPath = server.pathIdentifier(localPort: newPort)
                }
                guard let newPath else {
                    XCTFail("New server path not found")
                    return
                }

                // A short header packet with the server's CID that does not decrypt.
                // Essentially spoofing a packet
                var serverCID: [UInt8] = []
                harness.onContext {
                    serverCID = server.localCIDs.managedConnectionIDs.first?.connectionID.connectionID ?? []
                }
                var forged: [UInt8] = [0x40] + serverCID
                forged += [UInt8](repeating: 0x42, count: 61 - forged.count)

                // The bridge on the new path only receives once its setup has run, and a datagram
                // injected before then is dropped without being counted. Inject until the path has
                // counted one, so exactly one forged datagram is ever received.
                var injected = 0
                var counted = false
                while !counted && injected < 5 {
                    harness.context.async {
                        BridgeDatagramProtocol.BridgeInstance.injectDatagram(Frame(copyBuffer: forged), to: newPort)
                    }
                    injected += 1
                    counted = harness.reached({ server.pathStatistic(newPath, .rxBytes) > 0 }, within: 1.0)
                }
                XCTAssertTrue(counted, "The forged datagram never reached the new path")
                XCTAssertEqual(
                    injected,
                    1,
                    "The forged datagram was dropped \(injected - 1) time(s) before it was counted"
                )

                // Six challenges would go out within 7.75 s (250 ms initial interval, doubling).
                // Nothing ends this wait early, so it lets that much time pass on either clock.
                _ = harness.reached({ false }, within: 9.0)
                var received = 0
                var sent = 0
                var datagrams = 0
                harness.onContext {
                    received = server.pathStatistic(newPath, .rxBytes)
                    sent = server.pathStatistic(newPath, .txBytes)
                    datagrams = server.pathStatistic(newPath, .txPackets)
                }
                XCTAssertEqual(received, forged.count)
                #if canImport(Darwin)
                XCTAssertLessThanOrEqual(
                    sent,
                    3 * received,
                    unsafe "Server sent \(sent) bytes in \(datagrams) datagrams for \(received) received (\(String(format: "%.2f", Double(sent) / Double(max(received, 1))))x)"
                )
                #else
                XCTAssertLessThanOrEqual(
                    sent,
                    3 * received,
                    "Server sent \(sent) bytes in \(datagrams) datagrams for \(received) received (\(String(format: "%.2f", Double(sent) / Double(max(received, 1))))x)"
                )
                #endif

                harness.onContext {
                    server.fromExternal { eventContext in
                        server.tearDownPath(newPath, in: &eventContext)
                    }
                }
            }
        )
    }

    // Every QUIC path event the server delivers to the stack above, in order.
    final class PathEventRecorder {
        struct Event: Equatable, CustomStringConvertible {
            enum Kind: String {
                case changed, cidAssigned, validated, unreachable, current
            }
            let kind: Kind
            let info: QUICPathInfo

            var description: String {
                "\(kind.rawValue)(\(info.local) -> \(info.remote), validated: \(info.isValidated))"
            }
        }

        private(set) var events: [Event] = []

        func record(_ harness: NewStreamFlowHarness<TestStreamLinkageFamily>) {
            harness.completions.pathChanged = { self.events.append(Event(kind: .changed, info: $0)) }
            harness.completions.pathCIDAssigned = { self.events.append(Event(kind: .cidAssigned, info: $0)) }
            harness.completions.pathValidated = { self.events.append(Event(kind: .validated, info: $0)) }
            harness.completions.pathUnreachable = { self.events.append(Event(kind: .unreachable, info: $0)) }
            harness.completions.pathCurrent = { self.events.append(Event(kind: .current, info: $0)) }
        }
    }

    // The server paths `followPeerOntoNewPath` sets up, and the path information the server
    // reports for each.
    struct FollowedPaths {
        let server: QUICConnection
        let firstPath: MultiplexingPathIdentifier
        let newPath: MultiplexingPathIdentifier
        let firstPathInfo: QUICPathInfo
        let newPathInfo: QUICPathInfo
    }

    // Attaches a second path to the server after the handshake, as an embedder does when a
    // datagram arrives from a new address, and has the peer send its highest-numbered non-probing
    // packet there. The server follows it straight away, and starts validating the path, which
    // the peer never answers. Every path event from then on goes to `recorder`. Returns nil, having
    // failed the test, if any of that does not happen.
    private func followPeerOntoNewPath(
        _ harness: QUICTestHarness,
        recorder: PathEventRecorder
    ) -> FollowedPaths? {
        guard let server = harness.state?.serverInstance, let serverHarness = harness.state?.serverHarness else {
            XCTFail("Server instance missing after handshake")
            return nil
        }

        // The server needs a spare CID from the client before it can send on a new path.
        var hasSpareCID = false
        for _ in 0..<20 {
            harness.onContext { hasSpareCID = server.remoteCIDs.contains { !$0.used } }
            if hasSpareCID { break }
            _ = XCTWaiter.wait(for: [XCTestExpectation(description: "Wait for a spare CID")], timeout: 0.1)
        }
        guard hasSpareCID else {
            XCTFail("Server never received a spare CID from the client")
            return nil
        }

        let serverAddress = IPv4Address(QUICTestHarness.serverIPv4Address)!
        let newPort = BridgeDatagramProtocol.BridgeInstance.nextGeneratedPort
        let newRemoteAddress = IPv4Address([192, 0, 2, 1])!
        let newRemotePort: UInt16 = 4433
        var firstPath: MultiplexingPathIdentifier?
        var newPath: MultiplexingPathIdentifier?
        harness.onContext {
            recorder.record(serverHarness)
            firstPath = server.currentPathID

            let bridge = harness.storage.createTestBridgeDatagramInstance()
            let bridgeOptions = BridgeDatagramProtocol.options()
            bridgeOptions.setProtocolInstance(bridge.identifier)
            var parameters = Parameters()
            parameters.context = harness.context
            parameters.isServer = true
            parameters.defaultStack.link = .custom(bridgeOptions)
            var pathProperties = PathProperties(parameters: parameters)
            pathProperties.effectiveMTU = 1500
            var instance = server
            do {
                _ = try instance.fromExternal { eventContext throws(NetworkError) in
                    try instance.attachLowerProtocolForNewPath(
                        bridge.base,
                        remote: Endpoint(address: newRemoteAddress, port: newRemotePort),
                        local: Endpoint(address: serverAddress, port: newPort),
                        parameters: parameters,
                        path: pathProperties,
                        completingUpperLinkage: { harness.storage.completingPathLinkage($0, connection: server) },
                        in: &eventContext
                    )
                }
            } catch {
                XCTFail("Failed to attach the new path: \(error)")
                return
            }
            newPath = server.pathIdentifier(localPort: newPort)
        }
        guard let firstPath, let newPath else {
            XCTFail("Server paths not found")
            return nil
        }
        guard
            harness.reached(
                { server.withPath(newPath) { (path: inout QUICPath) in path.isRouteEstablished } ?? false },
                within: 1.0
            )
        else {
            XCTFail("New server path never came up")
            return nil
        }

        // Well above any packet number the client has used.
        var followed = false
        harness.onContext {
            server.fromExternal { eventContext in
                server.peerSentPacket(number: 1_000_000, isNonProbing: true, on: newPath, in: &eventContext)
            }
            followed =
                server.currentPathID == newPath
                && (server.withPath(newPath) { (path: inout QUICPath) in path.isProbing } ?? false)
        }
        guard followed else {
            XCTFail("Server did not follow the peer onto the new path, or validated it already")
            return nil
        }

        return FollowedPaths(
            server: server,
            firstPath: firstPath,
            newPath: newPath,
            firstPathInfo: QUICPathInfo(
                isValidated: true,
                remote: AddressEndpoint(
                    address: IPv4Address(QUICTestHarness.clientIPv4Address)!,
                    port: harness.clientPort
                ),
                local: AddressEndpoint(address: serverAddress, port: harness.serverPort)
            ),
            newPathInfo: QUICPathInfo(
                isValidated: false,
                remote: AddressEndpoint(address: newRemoteAddress, port: newRemotePort),
                local: AddressEndpoint(address: serverAddress, port: newPort)
            )
        )
    }

    // The peer moves to a new path and comes back before the server has validated it. The server
    // follows it both ways (RFC 9000 9.3), and the stack above has to hear about every step: it
    // tracks the peer's address from them. The way back is to the first path, which is attached
    // differently from the paths after it.
    func testServerReportsFollowingThePeerBackToTheFirstPath() {
        let clientOptions = QUICProtocol.options()
        clientOptions.connectionOptions.initialSourceConnectionID = QUICConnectionID(8)

        let harness = QUICTestHarness()
        harness.runQUICTest(
            clientOptions: clientOptions,
            afterHandshake: { harness in
                let recorder = PathEventRecorder()
                guard let paths = self.followPeerOntoNewPath(harness, recorder: recorder) else {
                    return
                }

                harness.onContext {
                    paths.server.fromExternal { eventContext in
                        paths.server.peerSentPacket(
                            number: 1_000_001,
                            isNonProbing: true,
                            on: paths.firstPath,
                            in: &eventContext
                        )
                    }
                    XCTAssertTrue(paths.server.currentPathID == paths.firstPath, "Server did not follow the peer back")
                    XCTAssertFalse(
                        paths.server.hasPath(paths.newPath),
                        "Server kept the path the peer left"
                    )
                }

                harness.onContext {
                    XCTAssertEqual(
                        recorder.events,
                        [
                            .init(kind: .changed, info: paths.newPathInfo),
                            .init(kind: .cidAssigned, info: paths.newPathInfo),
                            .init(kind: .current, info: paths.newPathInfo),
                            .init(kind: .current, info: paths.firstPathInfo),
                        ]
                    )
                }
            }
        )
    }

    // The path the server followed the peer onto runs out of probes. The server reports that,
    // then goes back to the path the handshake ran on (RFC 9000 9.3.2) and reports that too.
    func testServerReportsFallingBackToTheFirstPath() {
        let clientOptions = QUICProtocol.options()
        clientOptions.connectionOptions.initialSourceConnectionID = QUICConnectionID(8)

        let harness = QUICTestHarness()
        harness.runQUICTest(
            clientOptions: clientOptions,
            afterHandshake: { harness in
                let recorder = PathEventRecorder()
                guard let paths = self.followPeerOntoNewPath(harness, recorder: recorder) else {
                    return
                }

                // Use up the challenges, then build one more packet, which marks the path
                // unreachable. That happens while a packet is being built, so it is the migration
                // timer that moves the server off it.
                harness.onContext {
                    let server = paths.server
                    var now = server.now
                    for _ in 0...QUICPath.maximumPendingChallenges {
                        now = now.advanced(by: .seconds(60))
                        var pendingItems = PendingItems(packetNumberSpace: .applicationData)
                        server.fromExternal { eventContext in
                            server.withPath(paths.newPath) { (path: inout QUICPath) in
                                path.addPathChallenge(to: &pendingItems, now: now, in: &eventContext)
                            }
                        }
                    }
                    XCTAssertEqual(server.pathState(paths.newPath), .unreachable)
                    server.fromExternal { eventContext in
                        server.migrationTimerFired(at: now, in: &eventContext)
                    }
                    XCTAssertTrue(server.currentPathID == paths.firstPath, "Server did not fall back to the first path")
                    XCTAssertFalse(
                        server.hasPath(paths.newPath),
                        "Server kept the path that failed validation"
                    )
                }

                harness.onContext {
                    XCTAssertEqual(
                        recorder.events,
                        [
                            .init(kind: .changed, info: paths.newPathInfo),
                            .init(kind: .cidAssigned, info: paths.newPathInfo),
                            .init(kind: .current, info: paths.newPathInfo),
                            .init(kind: .unreachable, info: paths.newPathInfo),
                            .init(kind: .current, info: paths.firstPathInfo),
                        ]
                    )
                }
            }
        )
    }

    // After the handshake the server validates its current path to the client again: it sends a
    // PATH_CHALLENGE on it, with a PING. The client answers with a PATH_RESPONSE carrying the same
    // data, which validates the path for the server, in one datagram padded to the client's full
    // packet size of 1472 bytes. RFC 9000, Section 8.2.2: "An endpoint MUST expand datagrams that
    // contain a PATH_RESPONSE frame to at least the smallest allowed maximum datagram size of 1200
    // bytes." The PING is there because the server sends path frames on its current path only along
    // with other frames.
    func testClientAnswersAPathChallengeWithAPaddedPathResponse() {
        QUICTestHarness().runQUICTest(
            afterHandshake: { harness in
                guard let client = harness.state?.clientInstance, let server = harness.state?.serverInstance else {
                    XCTFail("Connections missing after handshake")
                    return
                }
                harness.wait(
                    until: { client.isHandshakeConfirmed },
                    timeout: 5.0,
                    "the client to confirm the handshake"
                )

                let clientDatagrams = QUICBridgeSentDatagrams(harness)
                var challengesSent = 0
                harness.onContext {
                    var found = false
                    harness.storage.bridgeDatagramInstances.forEachElement { bridge in
                        if bridge.localEndpoint?.port == harness.clientPort {
                            bridge.observeFrameHandler = clientDatagrams.handler
                            found = true
                        }
                    }
                    XCTAssertTrue(found, "Client bridge not found")

                    server.fromExternal { eventContext in
                        _ = server.withCurrentPath { (path: inout QUICPath) in
                            path.beginValidation(ifNecessary: false, in: &eventContext)
                        }
                        server.applicationPendingItems.ping = true
                        _ = server.sendFrames(in: &eventContext)
                    }
                    challengesSent = server.withCurrentPath { (path: inout QUICPath) in path.challengesSent } ?? 0
                }
                XCTAssertEqual(challengesSent, 1)

                harness.wait(
                    until: { server.withCurrentPath { (path: inout QUICPath) in path.state } == .validated },
                    timeout: 5.0,
                    "the client's answer to validate the server's path"
                )
                let largeDatagrams = clientDatagrams.all.filter { $0.firstByte & 0x80 == 0 && $0.size >= 1200 }
                XCTAssertEqual(largeDatagrams.map(\.size), [1472], "Expected one padded datagram for the PATH_RESPONSE")
            }
        )
    }
}
#endif
#endif

#endif
