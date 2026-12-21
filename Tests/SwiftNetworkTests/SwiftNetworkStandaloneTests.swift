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

import Foundation
import XCTest

#if !NETWORK_NO_SWIFT_QUIC && !targetEnvironment(simulator) && (os(iOS) || os(macOS) || os(Linux) || os(Android))

#if canImport(SwiftNetwork)
@_spi(Essentials) @_spi(ProtocolProvider) @testable import SwiftNetwork
#elseif canImport(Network)
@_spi(Essentials) @_spi(ProtocolProvider) @testable import Network
#endif

#if canImport(CryptoKit)
import CryptoKit
#elseif canImport(Crypto)
import Crypto
#endif

// Drives protocols with no linkages: the test is the application above, the network below, and the
// scheduler. Nothing here uses the test harness or a dispatch queue.

@available(Network 0.1.0, *)
extension Array where Element == StandaloneEvent {
    func contains(connected flow: StandaloneFlowID?) -> Bool {
        contains { if case .connected(let f) = $0 { return f == flow } else { return false } }
    }

    func contains(disconnected flow: StandaloneFlowID?) -> Bool {
        contains { if case .disconnected(let f, _) = $0 { return f == flow } else { return false } }
    }

    func contains(inboundDataAvailable flow: StandaloneFlowID?) -> Bool {
        contains { if case .inboundDataAvailable(let f) = $0 { return f == flow } else { return false } }
    }

    var newInboundFlows: [StandaloneFlowID] {
        compactMap { if case .newInboundFlow(let f, _) = $0 { return f } else { return nil } }
    }

    var quicEvents: [QUICEvent] {
        compactMap { if case .network(let e) = $0 { return e.quicEvent } else { return nil } }
    }
}

/// Two environments joined by shuttling packets, with one shared clock.
@available(Network 0.1.0, *)
final class StandaloneLoopback {
    static let start = NetworkClock.Instant.zero.advanced(by: .seconds(1_000))

    let clientEnvironment = StandaloneEnvironment(identifier: "standalone-client", now: start)
    let serverEnvironment = StandaloneEnvironment(identifier: "standalone-server", now: start)
    var clientEvents: [StandaloneEvent] = []
    var serverEvents: [StandaloneEvent] = []
    var now = start

    func collectEvents() {
        clientEnvironment.drainEvents { clientEvents.append($0) }
        serverEnvironment.drainEvents { serverEvents.append($0) }
    }

    /// Moves everything `sender` queued on `senderPath` to `receiver`'s `receiverPath`.
    func shuttle<A: StandaloneManyToManyProtocol & ~Copyable, B: StandaloneManyToManyProtocol & ~Copyable>(
        _ sender: borrowing A,
        _ senderPath: StandalonePathID,
        _ receiver: borrowing B,
        _ receiverPath: StandalonePathID
    ) -> Int {
        let datagrams = sender.takeOutboundDatagrams(path: senderPath)
        for datagram in datagrams {
            receiver.receiveFromBelow(path: receiverPath, datagram)
        }
        return datagrams.count
    }

    /// Runs both sides until `condition` holds, jumping the clock to the next timer when the
    /// network goes quiet. Returns whether `condition` held.
    func run<C: StandaloneManyToManyProtocol & ~Copyable, S: StandaloneManyToManyProtocol & ~Copyable>(
        client: borrowing C,
        clientPath: StandalonePathID,
        server: borrowing S,
        serverPath: StandalonePathID,
        limit: NetworkDuration = .seconds(30),
        until condition: () -> Bool
    ) -> Bool {
        let deadline = now.advanced(by: limit)
        for _ in 0..<10_000 {
            clientEnvironment.turn(now: now)
            serverEnvironment.turn(now: now)
            collectEvents()
            var moved = shuttle(client, clientPath, server, serverPath)
            moved += shuttle(server, serverPath, client, clientPath)
            collectEvents()
            if condition() { return true }
            if moved > 0 || clientEnvironment.needsAsync || serverEnvironment.needsAsync { continue }
            let next = [clientEnvironment.nextTimerDeadline, serverEnvironment.nextTimerDeadline].compactMap { $0 }
                .min()
            guard let next, next <= deadline else { return false }
            now = max(next, now)
        }
        return false
    }
}

@available(Network 0.1.0, *)
final class SwiftNetworkStandaloneTests: NetTestCase {

    static let localIPv4Address: [UInt8] = [0x0a, 0x00, 0x00, 0x14]
    static let remoteIPv4Address: [UInt8] = [0x0a, 0x00, 0x00, 0x75]

    var localEndpoint: Endpoint { Endpoint(address: IPv4Address(Self.localIPv4Address)!, port: 1234) }
    var remoteEndpoint: Endpoint { Endpoint(address: IPv4Address(Self.remoteIPv4Address)!, port: 2345) }

    // MARK: - UDP

    func testStandaloneUDP() throws {
        let environment = StandaloneEnvironment(now: StandaloneLoopback.start)
        let udp = try StandaloneUDP(local: localEndpoint, remote: remoteEndpoint, environment: environment)

        udp.connect()
        environment.turn()
        var events: [StandaloneEvent] = []
        environment.drainEvents { events.append($0) }
        XCTAssertTrue(events.contains(connected: nil), "UDP should report connected")

        XCTAssertTrue(udp.write(Array("hello".utf8)))
        XCTAssertEqual(udp.takeOutboundPackets(), [SwiftNetworkUDPTests.outputIPv4Packet])

        udp.receiveFromBelow(SwiftNetworkUDPTests.inputIPv4Packet)
        environment.drainEvents { events.append($0) }
        XCTAssertTrue(events.contains(inboundDataAvailable: nil), "UDP should report inbound data")
        XCTAssertEqual(udp.read(), Array("there\n".utf8))
        XCTAssertNil(udp.read())

        // A UDP instance with nothing pending asks for no timers and no callbacks.
        XCTAssertNil(environment.nextTimerDeadline)
        XCTAssertFalse(environment.needsAsync)

        udp.disconnect(error: nil)
        udp.close()
        XCTAssertEqual(environment.scheduler.scheduledTimerCount, 0)
    }

    // MARK: - TLS record

    #if HAS_SWIFTTLS_RECORD && IMPORT_SWIFTTLS && canImport(SwiftTLS)

    func testStandaloneTLSRecord() throws {
        let serverKey = P256.Signing.PrivateKey()

        let clientOptions = SwiftTLSProtocol.options()
        var clientTLS = SwiftTLSProtocol.Options()
        clientTLS.applicationProtocols = ["network_test"]
        clientTLS.serverName = "tls-test.local"
        clientTLS.trustedRawPublicKeyCertificates = [[UInt8](serverKey.publicKey.derRepresentation)]
        clientOptions.replacePerProtocolOptions(clientTLS)

        let serverOptions = SwiftTLSProtocol.options()
        var serverTLS = SwiftTLSProtocol.Options()
        serverTLS.applicationProtocols = ["network_test"]
        serverTLS.serverName = "tls-test.local"
        serverTLS.rawPrivateKey = [UInt8](serverKey.rawRepresentation)
        serverOptions.replacePerProtocolOptions(serverTLS)

        let clientEnvironment = StandaloneEnvironment(identifier: "tls-client", now: StandaloneLoopback.start)
        let serverEnvironment = StandaloneEnvironment(identifier: "tls-server", now: StandaloneLoopback.start)
        let client = try StandaloneTLSRecord(
            options: clientOptions,
            isServer: false,
            local: localEndpoint,
            remote: remoteEndpoint,
            environment: clientEnvironment
        )
        let server = try StandaloneTLSRecord(
            options: serverOptions,
            isServer: true,
            local: remoteEndpoint,
            remote: localEndpoint,
            environment: serverEnvironment
        )

        var clientEvents: [StandaloneEvent] = []
        var serverEvents: [StandaloneEvent] = []
        func collect() {
            clientEnvironment.drainEvents { clientEvents.append($0) }
            serverEnvironment.drainEvents { serverEvents.append($0) }
        }

        func shuttle<A: StandaloneOneToOneProtocol & ~Copyable, B: StandaloneOneToOneProtocol & ~Copyable>(
            _ sender: borrowing A,
            _ receiver: borrowing B
        ) -> Int {
            let packets = sender.takeOutboundPackets()
            for packet in packets {
                receiver.receiveFromBelow(packet)
            }
            return packets.count
        }

        server.connect()
        client.connect()
        var rounds = 0
        while !(clientEvents.contains(connected: nil) && serverEvents.contains(connected: nil)) {
            clientEnvironment.turn()
            serverEnvironment.turn()
            collect()
            let moved = shuttle(client, server) + shuttle(server, client)
            collect()
            rounds += 1
            if moved == 0 || rounds > 100 { break }
        }
        XCTAssertTrue(clientEvents.contains(connected: nil), "TLS client should finish the handshake")
        XCTAssertTrue(serverEvents.contains(connected: nil), "TLS server should finish the handshake")

        XCTAssertTrue(client.write(Array("hello over tls".utf8)))
        _ = shuttle(client, server)
        collect()
        XCTAssertTrue(serverEvents.contains(inboundDataAvailable: nil))
        XCTAssertEqual(server.read()?.bytes, Array("hello over tls".utf8))

        client.disconnect(error: nil)
        server.disconnect(error: nil)
        client.close()
        server.close()
    }

    #endif

    // MARK: - QUIC

    let serverSigningKey = P256.Signing.PrivateKey()

    func quicOptions(server: Bool, datagram: Bool = false) -> ProtocolOptions<QUICProtocol> {
        var tlsOptions = SwiftTLSProtocol.Options()
        tlsOptions.applicationProtocols = ["network_test"]
        tlsOptions.serverName = "quic-test.local"
        if server {
            tlsOptions.rawPrivateKey = [UInt8](serverSigningKey.rawRepresentation)
        } else {
            tlsOptions.trustedRawPublicKeyCertificates = [[UInt8](serverSigningKey.publicKey.derRepresentation)]
        }
        let options = QUICProtocol.options()
        options.modifyTLSOptions { $0 = tlsOptions }
        if server {
            options.modifyConnectionOptions { $0.initialSourceConnectionID = QUICConnectionID(10) }
            options.modifyConnectionOptions { $0.initialStatelessResetToken = QUICStatelessResetToken() }
        }
        if datagram {
            options.modifyPerProtocolOptions { streamOptions in
                streamOptions.modifyQUICConnectionOptions { connectionOptions in
                    connectionOptions.datagramQuarterStreamID = true
                    connectionOptions.datagramEnableFlowID = true
                    connectionOptions.maxDatagramFrameSize = 65535
                }
            }
        }
        return options
    }

    func makeClient(
        _ loopback: StandaloneLoopback,
        datagram: Bool = false,
        releasesFlowsOnDisconnect: Bool = false
    ) throws -> StandaloneQUICConnection {
        try StandaloneQUICConnection(
            options: quicOptions(server: false, datagram: datagram),
            isServer: false,
            local: localEndpoint,
            remote: remoteEndpoint,
            environment: loopback.clientEnvironment,
            releasesFlowsOnDisconnect: releasesFlowsOnDisconnect
        )
    }

    func makeServer(
        _ loopback: StandaloneLoopback,
        datagram: Bool = false,
        releasesFlowsOnDisconnect: Bool = false
    ) throws -> StandaloneQUICConnection {
        try StandaloneQUICConnection(
            options: quicOptions(server: true, datagram: datagram),
            isServer: true,
            local: remoteEndpoint,
            remote: localEndpoint,
            environment: loopback.serverEnvironment,
            acceptsInboundDatagramFlows: datagram,
            releasesFlowsOnDisconnect: releasesFlowsOnDisconnect
        )
    }

    func drive(
        _ loopback: StandaloneLoopback,
        _ client: borrowing StandaloneQUICConnection,
        _ server: borrowing StandaloneQUICConnection,
        until condition: () -> Bool
    ) -> Bool {
        loopback.run(
            client: client,
            clientPath: client.primaryPath,
            server: server,
            serverPath: server.primaryPath,
            until: condition
        )
    }

    func testStandaloneQUICHandshakeAndStreamEcho() throws {
        let loopback = StandaloneLoopback()
        let client = try makeClient(loopback)
        let server = try makeServer(loopback)

        server.connect()
        client.connect()
        let stream = try client.openStream()
        client.connect(flow: stream)

        XCTAssertTrue(
            drive(loopback, client, server) {
                loopback.clientEvents.contains(connected: stream) && loopback.clientEvents.contains(connected: nil)
            },
            "QUIC client should finish the handshake"
        )

        // The server learns about a stream when data for it arrives.
        XCTAssertTrue(client.writeStream(flow: stream, Array("hello quic".utf8), sendFIN: true))
        XCTAssertTrue(
            drive(loopback, client, server) { !loopback.serverEvents.newInboundFlows.isEmpty },
            "server should see the new stream"
        )
        let serverStream = try XCTUnwrap(loopback.serverEvents.newInboundFlows.first)
        XCTAssertTrue(
            drive(loopback, client, server) { loopback.serverEvents.contains(connected: nil) },
            "the server should report the connection connected"
        )

        // Data that arrived with the stream is already readable; the event only announces data that
        // arrives later.
        let received = try XCTUnwrap(server.readStream(flow: serverStream))
        XCTAssertEqual(received.bytes, Array("hello quic".utf8))
        XCTAssertTrue(received.isFinal)

        // The new-flow event stands for the flow's connect and for the data it arrived with, so
        // neither is reported again.
        XCTAssertFalse(loopback.serverEvents.contains(connected: serverStream))
        XCTAssertFalse(loopback.serverEvents.contains(inboundDataAvailable: serverStream))

        // Echo it back.
        XCTAssertTrue(server.writeStream(flow: serverStream, received.bytes, sendFIN: true))
        XCTAssertTrue(drive(loopback, client, server) { loopback.clientEvents.contains(inboundDataAvailable: stream) })
        let echoed = try XCTUnwrap(client.readStream(flow: stream))
        XCTAssertEqual(echoed.bytes, Array("hello quic".utf8))
        XCTAssertTrue(echoed.isFinal)

        client.teardown(flow: stream)
        server.teardown(flow: serverStream)
        client.close()
        server.close()
    }

    /// With `releasesFlowsOnDisconnect`, a flow is gone once its disconnect has been taken from the
    /// queue, and the owner's `teardown(flow:)` for it does nothing.
    func testStandaloneQUICReleasesFlowsOnDisconnect() throws {
        let loopback = StandaloneLoopback()
        let client = try makeClient(loopback, releasesFlowsOnDisconnect: true)
        let server = try makeServer(loopback, releasesFlowsOnDisconnect: true)
        server.connect()
        client.connect()
        let stream = try client.openStream()
        client.connect(flow: stream)
        XCTAssertTrue(drive(loopback, client, server) { loopback.clientEvents.contains(connected: stream) })

        // A request and its response, each with a FIN.
        XCTAssertTrue(client.writeStream(flow: stream, Array("ping".utf8), sendFIN: true))
        XCTAssertTrue(drive(loopback, client, server) { !loopback.serverEvents.newInboundFlows.isEmpty })
        let serverStream = try XCTUnwrap(loopback.serverEvents.newInboundFlows.first)
        let request = try XCTUnwrap(server.readStream(flow: serverStream))
        XCTAssertEqual(request.bytes, Array("ping".utf8))
        XCTAssertTrue(server.writeStream(flow: serverStream, Array("pong".utf8), sendFIN: true))
        XCTAssertTrue(drive(loopback, client, server) { loopback.clientEvents.contains(inboundDataAvailable: stream) })
        let response = try XCTUnwrap(client.readStream(flow: stream))
        XCTAssertEqual(response.bytes, Array("pong".utf8))
        XCTAssertTrue(response.isFinal)

        // Both directions are done: each side reports the stream disconnected, and releases it.
        XCTAssertTrue(
            drive(loopback, client, server) {
                loopback.clientEvents.contains(disconnected: stream)
                    && loopback.serverEvents.contains(disconnected: serverStream)
            },
            "both sides should report the stream disconnected"
        )
        XCTAssertNil(client.readStream(flow: stream), "a released flow takes no more calls")
        XCTAssertNil(server.readStream(flow: serverStream))
        client.teardown(flow: stream)
        server.teardown(flow: serverStream)

        // A flow ID names the flow's link slot, which the next flow reuses. The released flow's ID
        // must not reach the flow that took its place.
        let next = try client.openStream()
        XCTAssertNotEqual(next, stream)
        client.connect(flow: next)
        client.teardown(flow: stream)
        XCTAssertNil(client.readStream(flow: stream))
        XCTAssertTrue(client.writeStream(flow: next, Array("again".utf8), sendFIN: true), "the new flow is untouched")
        client.teardown(flow: next)

        client.close()
        server.close()
    }

    /// Streams that hold more than the flow-control windows allow wait for credit, and come back to the
    /// send list as the peer's ACKs and window updates arrive. Every byte of every stream must arrive.
    func testStandaloneQUICStreamsLargerThanTheWindowsComplete() throws {
        let loopback = StandaloneLoopback()
        let client = try makeClient(loopback)
        let server = try makeServer(loopback)
        server.connect()
        client.connect()

        let streamCount = 8
        let size = 3 << 20
        func pattern(_ stream: Int, _ index: Int) -> UInt8 { UInt8(truncatingIfNeeded: index &* 31 &+ stream) }
        var streams: [StandaloneFlowID] = []
        for _ in 0..<streamCount {
            let flow = try client.openStream()
            client.connect(flow: flow)
            streams.append(flow)
        }
        XCTAssertTrue(
            drive(loopback, client, server) {
                streams.allSatisfy { loopback.clientEvents.contains(connected: $0) }
            },
            "the streams should connect"
        )
        for (stream, flow) in streams.enumerated() {
            let bytes = (0..<size).map { pattern(stream, $0) }
            XCTAssertTrue(client.writeStream(flow: flow, bytes, sendFIN: true))
        }

        var received: [StandaloneFlowID: [UInt8]] = [:]
        var finished: Set<StandaloneFlowID> = []
        let done = drive(loopback, client, server) {
            for flow in loopback.serverEvents.newInboundFlows where !finished.contains(flow) {
                while let read = server.readStream(flow: flow) {
                    received[flow, default: []].append(contentsOf: read.bytes)
                    if read.isFinal {
                        finished.insert(flow)
                        break
                    }
                    if read.bytes.isEmpty { break }
                }
            }
            return finished.count == streamCount
        }
        XCTAssertTrue(done, "every stream should arrive complete")
        XCTAssertEqual(received.count, streamCount)
        // The server sees the streams in the order the client opened them.
        for (stream, flow) in loopback.serverEvents.newInboundFlows.enumerated() {
            let bytes = received[flow] ?? []
            XCTAssertEqual(bytes.count, size)
            XCTAssertTrue(
                bytes.enumerated().allSatisfy { $0.element == pattern(stream, $0.offset) },
                "stream \(stream)"
            )
        }

        for flow in streams { client.teardown(flow: flow) }
        for flow in loopback.serverEvents.newInboundFlows { server.teardown(flow: flow) }
        client.close()
        server.close()
    }

    /// A connection that receives a stateless reset enters the draining state without sending anything,
    /// as RFC 9000 Section 10.3.1 says; it must not answer with a CONNECTION_CLOSE.
    func testStandaloneQUICStatelessResetSendsNothing() throws {
        let loopback = StandaloneLoopback()
        let token = QUICStatelessResetToken()
        let serverOptions = quicOptions(server: true)
        serverOptions.modifyConnectionOptions { $0.initialStatelessResetToken = token }
        let client = try makeClient(loopback)
        let server = try StandaloneQUICConnection(
            options: serverOptions,
            isServer: true,
            local: remoteEndpoint,
            remote: localEndpoint,
            environment: loopback.serverEnvironment
        )
        server.connect()
        client.connect()
        let stream = try client.openStream()
        client.connect(flow: stream)
        XCTAssertTrue(
            drive(loopback, client, server) {
                loopback.clientEvents.contains(connected: stream) && loopback.clientEvents.contains(connected: nil)
            },
            "the connection should complete its handshake"
        )
        // Let the client finish what it has queued, then see what it sends after the reset.
        _ = client.takeOutboundDatagrams(path: client.primaryPath)

        // What the server's endpoint would send for packets of a connection it lost: unpredictable bytes
        // in the shape of a short header packet, ending in the connection ID's token.
        var reset: [UInt8] = [0x40] + (1..<43).map { UInt8(truncatingIfNeeded: $0 &* 37) }
        reset += token.token
        // Control: the same bytes with a token that matches nothing are dropped silently.
        var other = reset
        other.replaceSubrange((other.count - 16)..., with: QUICStatelessResetToken().token)
        client.receiveFromBelow(path: client.primaryPath, other)
        loopback.clientEnvironment.turn()
        XCTAssertTrue(client.takeOutboundDatagrams(path: client.primaryPath).isEmpty, "undecryptable bytes are dropped")

        client.receiveFromBelow(path: client.primaryPath, reset)
        loopback.clientEnvironment.turn()
        let sent = client.takeOutboundDatagrams(path: client.primaryPath)
        XCTAssertTrue(
            sent.isEmpty,
            "a connection that got a stateless reset sends no CONNECTION_CLOSE: \(sent.count) datagrams"
        )
        XCTAssertTrue(
            drive(loopback, client, server) {
                loopback.clientEvents.contains {
                    if case .disconnected(nil, let error?) = $0 {
                        return error == NetworkError.posix(ECONNRESET)
                    } else {
                        return false
                    }
                }
            },
            "the client should report the connection reset"
        )

        client.teardown(flow: stream)
        client.close()
        server.close()
    }

    /// A flow that disconnects with an error is released too, as one that disconnects cleanly is.
    func testStandaloneQUICReleasesFlowsThatDisconnectWithAnError() throws {
        let loopback = StandaloneLoopback()
        let client = try makeClient(loopback, releasesFlowsOnDisconnect: true)
        let server = try makeServer(loopback, releasesFlowsOnDisconnect: true)
        server.connect()
        client.connect()
        let stream = try client.openStream()
        client.connect(flow: stream)
        XCTAssertTrue(drive(loopback, client, server) { loopback.clientEvents.contains(connected: stream) })
        XCTAssertTrue(client.writeStream(flow: stream, Array("ping".utf8)))
        XCTAssertTrue(drive(loopback, client, server) { !loopback.serverEvents.newInboundFlows.isEmpty })
        let serverStream = try XCTUnwrap(loopback.serverEvents.newInboundFlows.first)

        // The client closes the connection with an application error, which fails the server's stream.
        client.disconnect(error: NetworkError(quicApplicationError: 42))
        XCTAssertTrue(
            drive(loopback, client, server) {
                loopback.serverEvents.contains {
                    if case .disconnected(serverStream, let error?) = $0 {
                        return error.quicApplicationError == 42
                    } else {
                        return false
                    }
                }
            },
            "the server's stream should disconnect with the error: \(loopback.serverEvents.map { "\($0)" }.filter { !$0.contains("connection ID") })"
        )
        XCTAssertNil(server.readStream(flow: serverStream), "a released flow takes no more calls")

        server.teardown(flow: serverStream)
        client.teardown(flow: stream)
        client.close()
        server.close()
    }

    /// The owner can have the protocol take a path down, to keep the paths a peer can make it hold in
    /// check: `abandonPath` makes the protocol drop it, which it reports with `pathRemoved`, and
    /// `removePath` then frees it. The connection goes on over its own path.
    func testStandaloneQUICAbandonsAPath() throws {
        let loopback = StandaloneLoopback()
        let client = try makeClient(loopback)
        var server = try makeServer(loopback)
        server.connect()
        client.connect()
        let stream = try client.openStream()
        client.connect(flow: stream)
        XCTAssertTrue(drive(loopback, client, server) { loopback.clientEvents.contains(connected: stream) })

        // What the server's context holds before the path, which it holds again once the path is freed.
        func registered() -> Int { loopback.serverEnvironment.context.eventContext.protocolEventStates.count }
        let registeredBefore = registered()

        // The peer shows up from a second address: the server makes a path for it.
        let extra = try server.addPath(
            local: remoteEndpoint,
            remote: Endpoint(address: IPv4Address("10.0.0.30")!, port: 5555)
        )
        func removed() -> Bool {
            loopback.serverEvents.contains { if case .pathRemoved(extra) = $0 { return true } else { return false } }
        }
        server.abandonPath(extra)
        XCTAssertTrue(
            drive(loopback, client, server) { removed() },
            "the protocol should take the abandoned path down: \(loopback.serverEvents)"
        )
        server.removePath(extra)
        XCTAssertTrue(server.takeOutbound(path: extra).isEmpty)
        XCTAssertEqual(registered(), registeredBefore, "the freed path's event state is given back")

        // The connection goes on, over the path it runs on.
        XCTAssertTrue(client.writeStream(flow: stream, Array("still here".utf8), sendFIN: true))
        XCTAssertTrue(drive(loopback, client, server) { !loopback.serverEvents.newInboundFlows.isEmpty })
        let serverStream = try XCTUnwrap(loopback.serverEvents.newInboundFlows.first)
        XCTAssertTrue(drive(loopback, client, server) { server.readStream(flow: serverStream)?.bytes.isEmpty == false })

        client.teardown(flow: stream)
        server.teardown(flow: serverStream)
        client.close()
        server.close()
    }

    /// A client takes down a path it is told to abandon too: every path a standalone connection has, the owner
    /// gave it.
    func testStandaloneQUICClientAbandonsAPath() throws {
        let loopback = StandaloneLoopback()
        var client = try makeClient(loopback)
        let server = try makeServer(loopback)
        server.connect()
        client.connect()
        let stream = try client.openStream()
        client.connect(flow: stream)
        XCTAssertTrue(drive(loopback, client, server) { loopback.clientEvents.contains(connected: stream) })
        func registered() -> Int { loopback.clientEnvironment.context.eventContext.protocolEventStates.count }
        let registeredBefore = registered()

        let extra = try client.addPath(
            local: Endpoint(address: IPv4Address("10.0.0.21")!, port: 1234),
            remote: remoteEndpoint
        )
        client.abandonPath(extra)
        XCTAssertTrue(
            drive(loopback, client, server) {
                loopback.clientEvents.contains {
                    if case .pathRemoved(extra) = $0 { return true } else { return false }
                }
            },
            "the client should take the abandoned path down"
        )
        client.removePath(extra)
        XCTAssertEqual(registered(), registeredBefore, "the freed path's event state is given back")

        XCTAssertTrue(client.writeStream(flow: stream, Array("still here".utf8), sendFIN: true))
        XCTAssertTrue(drive(loopback, client, server) { !loopback.serverEvents.newInboundFlows.isEmpty })

        client.teardown(flow: stream)
        for inbound in loopback.serverEvents.newInboundFlows { server.teardown(flow: inbound) }
        client.close()
        server.close()
    }

    /// `removePath` frees a path only once the protocol has removed it: the protocol keeps calling the
    /// link of a path it uses.
    func testStandaloneQUICRemovePathLeavesPathsTheProtocolUses() throws {
        let loopback = StandaloneLoopback()
        var client = try makeClient(loopback)
        let server = try makeServer(loopback)
        server.connect()
        client.connect()
        let stream = try client.openStream()
        client.connect(flow: stream)
        XCTAssertTrue(drive(loopback, client, server) { loopback.clientEvents.contains(connected: stream) })

        let extra = try client.addPath(
            local: Endpoint(address: IPv4Address("10.0.0.21")!, port: 1234),
            remote: remoteEndpoint
        )
        XCTAssertNotEqual(extra, client.primaryPath)
        client.removePath(extra)  // The protocol still uses it.
        client.removePath(client.primaryPath)  // Nor the primary path, while it is in use.
        client.removePath(StandalonePathID(rawValue: 9999))  // Unknown.

        XCTAssertTrue(client.writeStream(flow: stream, Array("still works".utf8), sendFIN: true))
        XCTAssertTrue(drive(loopback, client, server) { !loopback.serverEvents.newInboundFlows.isEmpty })
        let serverStream = try XCTUnwrap(loopback.serverEvents.newInboundFlows.first)
        XCTAssertTrue(drive(loopback, client, server) { server.readStream(flow: serverStream)?.bytes.isEmpty == false })

        client.teardown(flow: stream)
        server.teardown(flow: serverStream)
        client.close()
        server.close()
    }

    /// With pacing enabled, the datagrams a connection builds carry the time they should leave at, spread over
    /// the burst, for the owner to send them at: the protocol has no timer of its own for that.
    func testStandaloneQUICPacedDatagramsCarryDepartureTimes() throws {
        let loopback = StandaloneLoopback()
        let clientOptions = quicOptions(server: false)
        clientOptions.modifyConnectionOptions { $0.enablePacing = true }
        let client = try StandaloneQUICConnection(
            options: clientOptions,
            isServer: false,
            local: localEndpoint,
            remote: remoteEndpoint,
            environment: loopback.clientEnvironment
        )
        let server = try makeServer(loopback)
        server.connect()
        client.connect()
        let stream = try client.openStream()
        client.connect(flow: stream)
        XCTAssertTrue(
            drive(loopback, client, server) {
                loopback.clientEvents.contains(connected: stream) && loopback.clientEvents.contains(connected: nil)
            }
        )
        var pending = client.takeOutbound(path: client.primaryPath)
        pending.finalizeAllFramesAsFailed()

        XCTAssertTrue(client.writeStream(flow: stream, [UInt8](repeating: 1, count: 256 * 1024)))
        loopback.clientEnvironment.turn()
        var outbound = client.takeOutbound(path: client.primaryPath)
        var times: [NetworkClock.Instant] = []
        outbound.iterateMutableFrames { frame in
            times.append(frame.departureTime)
            return true
        }
        XCTAssertGreaterThan(times.count, 2, "a burst of datagrams")
        XCTAssertTrue(times.allSatisfy { $0 != .zero }, "each carries a departure time: \(times)")
        XCTAssertEqual(times, times.sorted(), "in order")
        XCTAssertGreaterThan(times.last ?? .zero, times.first ?? .zero, "spread over time, not all at once")
        outbound.finalizeAllFramesAsFailed()

        client.teardown(flow: stream)
        client.close()
        server.close()
    }

    /// A stream held back by the peer's flow control reports no room, and says when room opens.
    func testStandaloneQUICReportsRoomWhenFlowControlCreditArrives() throws {
        let loopback = StandaloneLoopback()
        let client = try makeClient(loopback)
        let serverOptions = quicOptions(server: true)
        serverOptions.modifyConnectionOptions { $0.initialMaxStreamDataBidirectionalRemote = 16 * 1024 }
        let server = try StandaloneQUICConnection(
            options: serverOptions,
            isServer: true,
            local: remoteEndpoint,
            remote: localEndpoint,
            environment: loopback.serverEnvironment
        )
        server.connect()
        client.connect()
        let stream = try client.openStream()
        client.connect(flow: stream)
        XCTAssertTrue(
            drive(loopback, client, server) {
                loopback.clientEvents.contains(connected: stream) && loopback.clientEvents.contains(connected: nil)
            }
        )

        // More than the window: the rest waits for credit.
        XCTAssertTrue(client.writeStream(flow: stream, [UInt8](repeating: 9, count: 100 * 1024)))
        XCTAssertTrue(
            drive(loopback, client, server) { !loopback.serverEvents.newInboundFlows.isEmpty },
            "the server should see the stream"
        )
        let serverStream = try XCTUnwrap(loopback.serverEvents.newInboundFlows.first)
        // Everything the window allows is sent, and the stream has no more room.
        let heldBack = drive(loopback, client, server) { (try? client.outboundRoomAvailable(flow: stream)) == 0 }
        XCTAssertTrue(heldBack, "the peer's window holds the stream back")
        func roomEvents() -> Int {
            loopback.clientEvents.filter {
                if case .outboundRoomAvailable(stream) = $0 { return true } else { return false }
            }.count
        }
        let before = roomEvents()

        // The server reads what arrived, which raises the credit.
        var total = 0
        _ = drive(loopback, client, server) {
            while let read = server.readStream(flow: serverStream), !read.bytes.isEmpty { total += read.bytes.count }
            return roomEvents() > before
        }
        XCTAssertGreaterThan(roomEvents(), before, "room opening is reported")

        client.teardown(flow: stream)
        server.teardown(flow: serverStream)
        client.close()
        server.close()
    }

    /// The Version Negotiation packet a server would answer `initial` with, listing `versions`: the
    /// connection IDs of the Initial, swapped.
    func versionNegotiation(answering initial: [UInt8], listing versions: [UInt32]) -> [UInt8] {
        // A long header packet: flags, version, then the destination and source connection IDs.
        let dcidLength = Int(initial[5])
        let dcid = Array(initial[6..<(6 + dcidLength)])
        let scidLength = Int(initial[6 + dcidLength])
        let scid = Array(initial[(7 + dcidLength)..<(7 + dcidLength + scidLength)])
        var packet: [UInt8] = [0xcf, 0, 0, 0, 0, UInt8(scid.count)] + scid
        packet += [UInt8(dcid.count)] + dcid
        for version in versions {
            packet += [
                UInt8(version >> 24), UInt8((version >> 16) & 0xff), UInt8((version >> 8) & 0xff),
                UInt8(version & 0xff),
            ]
        }
        return packet
    }

    /// A Version Negotiation packet is as short as 7 bytes plus its connection IDs and versions, which can be
    /// less than the smallest packet that is protected: a server answering a client that has no source
    /// connection ID with one version it does not share is 19 bytes. It still ends the connection.
    func testStandaloneQUICAcceptsAShortVersionNegotiation() throws {
        let loopback = StandaloneLoopback()
        let client = try makeClient(loopback)
        client.connect()
        loopback.clientEnvironment.turn()
        let initial = try XCTUnwrap(client.takeOutboundDatagrams(path: client.primaryPath).first)
        let negotiation = versionNegotiation(answering: initial, listing: [0x0bad_cafe])
        XCTAssertLessThan(negotiation.count, 21, "shorter than the smallest protected packet")

        client.receiveFromBelow(path: client.primaryPath, negotiation)
        loopback.clientEnvironment.turn()
        var events: [StandaloneEvent] = []
        while let event = loopback.clientEnvironment.nextEvent() { events.append(event) }
        XCTAssertTrue(
            events.contains { if case .disconnected(nil, _) = $0 { return true } else { return false } },
            "a Version Negotiation with no usable version ends the connection: \(events)"
        )
        client.close()
    }

    /// A client discards a Version Negotiation packet that lists the version it used (RFC 9000 Section 6.2):
    /// the server has no reason to send one, and acting on it would restart the handshake.
    func testStandaloneQUICIgnoresVersionNegotiationListingItsVersion() throws {
        // Control: one that lists only a version the client lacks is understood, and ends the connection.
        let control = StandaloneLoopback()
        let controlled = try makeClient(control)
        controlled.connect()
        control.clientEnvironment.turn()
        let controlInitial = try XCTUnwrap(controlled.takeOutboundDatagrams(path: controlled.primaryPath).first)
        controlled.receiveFromBelow(
            path: controlled.primaryPath,
            versionNegotiation(answering: controlInitial, listing: [0x0bad_cafe, 0x0bad_cafd])
        )
        control.clientEnvironment.turn()
        var controlEvents: [StandaloneEvent] = []
        while let event = control.clientEnvironment.nextEvent() { controlEvents.append(event) }
        XCTAssertTrue(
            controlEvents.contains { if case .disconnected(nil, _) = $0 { return true } else { return false } },
            "a Version Negotiation with no usable version ends the connection: \(controlEvents)"
        )
        controlled.close()

        let loopback = StandaloneLoopback()
        let client = try makeClient(loopback)
        let server = try makeServer(loopback)
        server.connect()
        client.connect()
        loopback.clientEnvironment.turn()
        let initial = try XCTUnwrap(client.takeOutboundDatagrams(path: client.primaryPath).first)
        // The server's reply lists the client's own version, QUIC v1.
        client.receiveFromBelow(
            path: client.primaryPath,
            versionNegotiation(answering: initial, listing: [1, 0x0bad_cafe])
        )
        loopback.clientEnvironment.turn()
        XCTAssertTrue(
            client.takeOutboundDatagrams(path: client.primaryPath).isEmpty,
            "the Initial is not sent again"
        )

        // The handshake goes on with the Initial the server now gets.
        server.receiveFromBelow(path: server.primaryPath, initial)
        XCTAssertTrue(
            drive(loopback, client, server) {
                loopback.clientEvents.contains(connected: nil) && loopback.serverEvents.contains(connected: nil)
            },
            "the handshake should complete"
        )
        client.close()
        server.close()
    }

    /// A stream's outbound room is what its flow control and the connection's allow, and it falls as data
    /// is queued: a driver that hands what a stream may take to its writer relies on that.
    func testStandaloneQUICOutboundRoomFallsAsDataIsQueued() throws {
        let loopback = StandaloneLoopback()
        let client = try makeClient(loopback)
        let server = try makeServer(loopback)
        server.connect()
        client.connect()
        let flow = try client.openStream()
        client.connect(flow: flow)
        XCTAssertTrue(
            drive(loopback, client, server) { loopback.clientEvents.contains(connected: flow) },
            "the stream should connect"
        )

        let before = try client.outboundRoomAvailable(flow: flow)
        XCTAssertGreaterThan(before, 0, "a connected stream has room")
        XCTAssertTrue(client.writeStream(flow: flow, [UInt8](repeating: 7, count: 4096)))
        let after = try client.outboundRoomAvailable(flow: flow)
        XCTAssertLessThan(after, before, "queued data takes room")

        XCTAssertThrowsError(try client.outboundRoomAvailable(flow: StandaloneFlowID(rawValue: 12345)))

        client.teardown(flow: flow)
        for inbound in loopback.serverEvents.newInboundFlows { server.teardown(flow: inbound) }
        client.close()
        server.close()
    }

    /// The connection's metadata is there without any flow, once the handshake has completed: it carries
    /// the peer's datagram frame size and takes the keepalive interval.
    func testStandaloneQUICConnectionMetadataNeedsNoFlow() throws {
        let loopback = StandaloneLoopback()
        let client = try makeClient(loopback, datagram: true)
        let server = try makeServer(loopback, datagram: true)
        server.connect()
        client.connect()
        XCTAssertTrue(
            drive(loopback, client, server) { loopback.clientEvents.contains(connected: nil) },
            "the connection should complete its handshake"
        )

        let metadata = try XCTUnwrap(client.getConnectionMetadata()?.connectionMetadata)
        XCTAssertEqual(metadata.remoteMaxDatagramFrameSize, 65535)
        XCTAssertEqual(metadata.getKeepalive(), .zero)
        metadata.setKeepalive(keepAlive: .seconds(7))
        XCTAssertEqual(try XCTUnwrap(client.getConnectionMetadata()?.connectionMetadata).getKeepalive(), .seconds(7))

        client.close()
        server.close()
    }

    /// Opening a unidirectional stream must not make the streams opened after it unidirectional.
    func testStandaloneQUICUnidirectionalOpenDoesNotChangeLaterStreams() throws {
        let loopback = StandaloneLoopback()
        let client = try makeClient(loopback)
        let server = try makeServer(loopback)
        server.connect()
        client.connect()

        let flows = [
            try client.openStream(unidirectional: true),
            try client.openStream(),
            try client.openStream(),
        ]
        for flow in flows { client.connect(flow: flow) }
        XCTAssertTrue(
            drive(loopback, client, server) { flows.allSatisfy { loopback.clientEvents.contains(connected: $0) } },
            "the streams should connect"
        )
        for flow in flows { XCTAssertTrue(client.writeStream(flow: flow, Array("x".utf8), sendFIN: true)) }

        func streamIDs() -> [UInt64] {
            loopback.serverEvents.compactMap {
                if case .newInboundFlow(_, let tag) = $0 { return tag } else { return nil }
            }
        }
        XCTAssertTrue(drive(loopback, client, server) { streamIDs().count == 3 }, "the server should see the streams")
        XCTAssertEqual(
            streamIDs().map { $0 & 0x3 },
            [0x2, 0x0, 0x0],
            "one unidirectional stream, then two bidirectional ones"
        )

        for flow in flows { client.teardown(flow: flow) }
        for case .newInboundFlow(let flow, _) in loopback.serverEvents { server.teardown(flow: flow) }
        client.close()
        server.close()
    }

    /// A connection carries streams and datagram flows both: opening one kind must not depend on, or
    /// change, the options of the other.
    func testStandaloneQUICCarriesStreamsAndDatagramFlowsOnOneConnection() throws {
        let loopback = StandaloneLoopback()
        let client = try makeClient(loopback, datagram: true)
        let server = try makeServer(loopback, datagram: true)
        server.connect()
        client.connect()

        let stream = try client.openStream()
        let datagrams = try client.openDatagramFlow()
        client.connect(flow: stream)
        client.connect(flow: datagrams)
        XCTAssertTrue(
            drive(loopback, client, server) {
                loopback.clientEvents.contains(connected: stream)
                    && loopback.clientEvents.contains(connected: datagrams)
            },
            "the stream and the datagram flow should connect"
        )
        XCTAssertTrue(client.writeStream(flow: stream, Array("stream".utf8), sendFIN: true))
        XCTAssertTrue(client.writeDatagram(flow: datagrams, Array("datagram".utf8)))

        var received: [StandaloneFlowID: [UInt8]] = [:]
        let done = drive(loopback, client, server) {
            for flow in loopback.serverEvents.newInboundFlows {
                if let read = server.readStream(flow: flow) {
                    received[flow, default: []].append(contentsOf: read.bytes)
                } else if let datagram = server.readDatagram(flow: flow) {
                    received[flow, default: []].append(contentsOf: datagram)
                }
            }
            return Set(received.values.map { String(decoding: $0, as: UTF8.self) }) == ["stream", "datagram"]
        }
        XCTAssertTrue(done, "the server should receive the stream's bytes and the datagram: \(received)")

        client.close()
        server.close()
    }

    /// A unidirectional stream gets a unidirectional stream ID (bit 1 of the ID, RFC 9000 Section 2.1),
    /// which the peer is told with the new flow, and the data arrives.
    func testStandaloneQUICUnidirectionalStream() throws {
        let loopback = StandaloneLoopback()
        let client = try makeClient(loopback)
        let server = try makeServer(loopback)
        server.connect()
        client.connect()

        let bidirectional = try client.openStream()
        let unidirectional = try client.openStream(unidirectional: true)
        client.connect(flow: bidirectional)
        client.connect(flow: unidirectional)
        XCTAssertTrue(
            drive(loopback, client, server) {
                loopback.clientEvents.contains(connected: bidirectional)
                    && loopback.clientEvents.contains(connected: unidirectional)
            },
            "both streams should connect"
        )
        XCTAssertTrue(client.writeStream(flow: bidirectional, Array("both ways".utf8), sendFIN: true))
        XCTAssertTrue(client.writeStream(flow: unidirectional, Array("one way".utf8), sendFIN: true))

        func streamIDs() -> [UInt64] {
            loopback.serverEvents.compactMap {
                if case .newInboundFlow(_, let tag) = $0 { return tag } else { return nil }
            }
        }
        XCTAssertTrue(drive(loopback, client, server) { streamIDs().count == 2 }, "the server should see both streams")
        let ids = streamIDs().sorted()
        XCTAssertEqual(
            ids.map { $0 & 0x3 },
            [0x0, 0x2],
            "client-initiated bidirectional, then client-initiated unidirectional"
        )

        let oneWay = try XCTUnwrap(
            loopback.serverEvents.compactMap { event -> StandaloneFlowID? in
                if case .newInboundFlow(let flow, let tag) = event, tag & 0x2 != 0 { return flow } else { return nil }
            }.first
        )
        let read = try XCTUnwrap(server.readStream(flow: oneWay))
        XCTAssertEqual(read.bytes, Array("one way".utf8))
        XCTAssertTrue(read.isFinal)

        client.teardown(flow: bidirectional)
        client.teardown(flow: unidirectional)
        for case .newInboundFlow(let flow, _) in loopback.serverEvents { server.teardown(flow: flow) }
        client.close()
        server.close()
    }

    func testStandaloneQUICConnectionIDEvents() throws {
        let loopback = StandaloneLoopback()
        let client = try makeClient(loopback)
        let server = try makeServer(loopback)
        server.connect()
        client.connect()
        let stream = try client.openStream()
        client.connect(flow: stream)

        XCTAssertTrue(
            loopback.run(
                client: client,
                clientPath: client.primaryPath,
                server: server,
                serverPath: server.primaryPath,
                until: { loopback.clientEvents.contains(connected: stream) }
            )
        )

        // The server announces connection IDs to the client right after the handshake.
        XCTAssertTrue(
            loopback.run(
                client: client,
                clientPath: client.primaryPath,
                server: server,
                serverPath: server.primaryPath,
                until: {
                    loopback.clientEvents.quicEvents.contains {
                        if case .newOutboundConnectionID = $0 { return true } else { return false }
                    }
                }
            ),
            "the client should learn a connection ID the server announced"
        )
        XCTAssertTrue(
            loopback.serverEvents.quicEvents.contains {
                if case .newInboundConnectionID = $0 { return true } else { return false }
            },
            "the server should report the connection IDs it announced"
        )

        // Retiring one is an application event from the client, answered with an event.
        var announced: QUICConnectionID?
        for case .newOutboundConnectionID(let connectionID, _) in loopback.clientEvents.quicEvents {
            announced = connectionID
        }
        let connectionID = try XCTUnwrap(announced)
        client.applicationEvent(.init(quicEvent: .retireOutboundConnectionID(connectionID)))
        loopback.collectEvents()
        XCTAssertTrue(
            loopback.clientEvents.quicEvents.contains {
                if case .retiredOutboundConnectionID(let retired, _) = $0 { return retired == connectionID }
                return false
            },
            "the client should report the connection ID it retired"
        )

        client.close()
        server.close()
    }

    func testStandaloneQUICTimerRetransmission() throws {
        let loopback = StandaloneLoopback()
        let client = try makeClient(loopback)
        let server = try makeServer(loopback)
        server.connect()
        client.connect()
        let stream = try client.openStream()
        client.connect(flow: stream)
        loopback.clientEnvironment.turn(now: loopback.now)

        // Lose the client's first flight.
        let first = client.takeOutboundDatagrams(path: client.primaryPath)
        XCTAssertFalse(first.isEmpty, "the client should have an Initial to send")

        // The client has asked to be woken to retransmit.
        let deadline = try XCTUnwrap(loopback.clientEnvironment.nextTimerDeadline, "a loss timer should be armed")
        XCTAssertGreaterThan(deadline, loopback.now)
        XCTAssertTrue(client.takeOutboundDatagrams(path: client.primaryPath).isEmpty)

        // Firing it produces the retransmission.
        loopback.now = deadline
        loopback.clientEnvironment.turn(now: loopback.now)
        XCTAssertFalse(
            client.takeOutboundDatagrams(path: client.primaryPath).isEmpty,
            "the client should retransmit when its timer fires"
        )

        client.close()
        server.close()
        loopback.clientEnvironment.turn(now: loopback.now)
        XCTAssertEqual(loopback.clientEnvironment.scheduler.scheduledTimerCount, 0, "close cancels timers")
    }

    func testStandaloneQUICDisconnect() throws {
        let loopback = StandaloneLoopback()
        let client = try makeClient(loopback)
        let server = try makeServer(loopback)
        server.connect()
        client.connect()
        let stream = try client.openStream()
        client.connect(flow: stream)

        XCTAssertTrue(drive(loopback, client, server) { loopback.clientEvents.contains(connected: stream) })

        client.disconnect(error: nil)
        XCTAssertTrue(
            drive(loopback, client, server) {
                loopback.clientEvents.contains(disconnected: nil) && loopback.serverEvents.contains(disconnected: nil)
            },
            "both sides should report the disconnect"
        )

        client.close()
        server.close()
    }
    func testStandaloneQUICDatagramFlow() throws {
        let loopback = StandaloneLoopback()
        let client = try makeClient(loopback, datagram: true)
        let server = try makeServer(loopback, datagram: true)
        server.connect()
        client.connect()
        let flow = try client.openDatagramFlow()
        client.connect(flow: flow)
        XCTAssertTrue(
            drive(loopback, client, server) { loopback.clientEvents.contains(connected: flow) },
            "the datagram flow should connect"
        )

        XCTAssertTrue(client.writeDatagram(flow: flow, Array("datagram".utf8)))
        XCTAssertTrue(
            drive(loopback, client, server) { !loopback.serverEvents.newInboundFlows.isEmpty },
            "the server should see the datagram flow"
        )
        let serverFlow = try XCTUnwrap(loopback.serverEvents.newInboundFlows.first)
        XCTAssertTrue(
            drive(loopback, client, server) { server.readDatagram(flow: serverFlow) == Array("datagram".utf8) },
            "the server should receive the datagram"
        )

        client.close()
        server.close()
    }

    /// Calling the wake handler must not make it deeper to call: it once gained two reabstraction thunks
    /// per `runImmediate`, until a long-lived connection overflowed the stack calling or releasing it.
    func testStandaloneSchedulerWakeHandlerDoesNotDeepenWithUse() throws {
        let scheduler = StandaloneScheduler(now: StandaloneLoopback.start)
        nonisolated(unsafe) var depths: [Int] = []
        scheduler.onWorkAvailable = { unsafe depths.append(Thread.callStackSymbols.count) }
        for _ in 0..<1000 {
            scheduler.runImmediate {}
        }
        unsafe XCTAssertEqual(depths.count, 1000)
        unsafe XCTAssertEqual(depths.last, depths.first, "the handler got deeper as it was used")
        scheduler.onWorkAvailable = nil
        scheduler.runImmediate {}
        unsafe XCTAssertEqual(depths.count, 1000, "a cleared handler is not called")
    }

    /// A standalone linkage is its identifier and nothing else: no storage, no object behind it.
    func testStandaloneLinkageHoldsOnlyAnIdentifier() throws {
        let environment = StandaloneEnvironment(now: StandaloneLoopback.start)
        let context = environment.context
        let flow = StandaloneFlowLink.make(
            kind: .stream,
            hasFlowID: false,
            reportsConnectionEvents: true,
            in: &context.eventContext
        )
        let lower = StandaloneLowerLink.make(kind: .datagram, pathID: nil, in: &context.eventContext)
        XCTAssertEqual(flow.inboundStream.identifier, flow.identifier)
        XCTAssertNil(flow.inboundStream.storage)
        XCTAssertEqual(lower.outboundDatagram.identifier, lower.identifier)
        XCTAssertNil(lower.outboundDatagram.storage)
        context.eventContext.standaloneUnregisterLink(identifier: flow.identifier, slot: flow.slot)
        context.eventContext.standaloneUnregisterLink(identifier: lower.identifier, slot: lower.slot)
    }
}

#endif
