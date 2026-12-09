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
class QUICTestHarness {
    // 127.0.0.1
    static let clientIPv4Address: [UInt8] = [0x7f, 0x00, 0x00, 0x01]
    static let serverIPv4Address: [UInt8] = [0x7f, 0x00, 0x00, 0x01]

    let clientPort: UInt16
    let serverPort: UInt16

    let clientEndpoint: Endpoint
    let serverEndpoint: Endpoint

    var serverSigningKey = P256.Signing.PrivateKey()
    var context: NetworkContext

    struct QUICHarnessState {
        let clientHarness: NewStreamFlowHarness<TestStreamLinkageFamily>
        let serverHarness: NewStreamFlowHarness<TestStreamLinkageFamily>

        let clientDatagramHarness: NewDatagramFlowHarness<TestDatagramLinkageFamily>?
        let serverDatagramHarness: NewDatagramFlowHarness<TestDatagramLinkageFamily>?

        let clientInstanceIdentifier: InstanceIdentifier
        let serverInstanceIdentifier: InstanceIdentifier

        let clientInstance: QUICConnection
        let serverInstance: QUICConnection

        // The QUIC listener linkages, kept so later calls (new streams, new datagram flows) can
        // attach more upper protocols to the same connections.
        let clientQUICStreamListener: TestStreamListenerLinkage
        let serverQUICStreamListener: TestStreamListenerLinkage
        let clientQUICDatagramListener: TestDatagramListenerLinkage
        let serverQUICDatagramListener: TestDatagramListenerLinkage
    }
    var state: QUICHarnessState? = nil

    /// Backing storage for every protocol instance and linkage this harness builds.
    lazy var storage = TestNetworkProtocolStorage(context: context)

    /// The scheduler this harness drives, or `nil` when running on the system clock.
    let scheduler: ManualScheduler?

    /// Runs on a mock clock. Harnesses given the same `ManualTimeContext` share one timeline.
    convenience init(manual: ManualTimeContext) {
        self.init(context: manual.context, scheduler: manual.scheduler)
    }

    /// Runs on the system clock, to check that no test passes only because time is mocked. Waits take
    /// real time.
    convenience init(realTime identifier: String) {
        self.init(context: NetworkContext(identifier: identifier), scheduler: nil)
    }

    /// Runs on the system clock on a context shared with other harnesses.
    convenience init(realTime context: NetworkContext) {
        self.init(context: context, scheduler: nil)
    }

    // Not private: a subclass in another file must inherit this, or its own stored properties are
    // left uninitialized.
    init(context: NetworkContext, scheduler: ManualScheduler?) {
        self.context = context
        self.scheduler = scheduler
        self.context.activate()

        clientPort = BridgeDatagramProtocol.BridgeInstance.nextGeneratedPort
        serverPort = BridgeDatagramProtocol.BridgeInstance.nextGeneratedPort
        clientEndpoint = Endpoint(address: IPv4Address(QUICTestHarness.clientIPv4Address)!, port: clientPort)
        serverEndpoint = Endpoint(address: IPv4Address(QUICTestHarness.serverIPv4Address)!, port: serverPort)
    }

    /// Runs on the clock `usesRealTime` selects.
    convenience init(identifier: String = #function) {
        if QUICTestHarness.usesRealTime {
            self.init(realTime: identifier)
        } else {
            self.init(manual: ManualTimeContext(identifier))
        }
    }

    static var usesRealTime: Bool {
        TestClock.usesRealTime
    }

    var now: NetworkClock.Instant {
        self.scheduler?.now ?? .systemNow
    }

    /// Lets `duration` pass: advances a mock clock, and sleeps on the system clock.
    func allow(_ duration: NetworkDuration) {
        if let scheduler = self.scheduler {
            scheduler.advanceTime(by: duration)
        } else {
            self.waitOutRealTime(TimeInterval(duration.milliseconds) / 1000)
        }
    }

    /// Sleeps rather than pumping the run loop, which re-enters XCTest's wait machinery and exhausts
    /// the stack. A real context runs on its own workloop, so this thread only has to get out of the way.
    private func waitOutRealTime(_ interval: TimeInterval) {
        Thread.sleep(forTimeInterval: interval)
    }

    /// Returns whether `condition` held within `seconds` on the harness's clock. Unlike
    /// `wait(until:)` it does not fail the test.
    func reached(_ condition: @escaping () -> Bool, within seconds: TimeInterval) -> Bool {
        if let scheduler = self.scheduler {
            return scheduler.run(until: condition, limit: .milliseconds(Int64(seconds * 1000)))
        }
        return self.pollUntil(condition, timeout: seconds)
    }

    /// `condition` must be evaluated on the context: it reads progress recorded by stack callbacks on
    /// that queue, and reading it from this thread would race those writes.
    private func pollUntil(_ condition: @escaping () -> Bool, timeout: TimeInterval) -> Bool {
        // Monotonic, because the wall clock can jump.
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeout * 1_000_000_000)
        while true {
            if self.evaluateOnContext(condition) {
                return true
            }
            if DispatchTime.now().uptimeNanoseconds >= deadline {
                return false
            }
            self.waitOutRealTime(0.005)
        }
    }

    private func evaluateOnContext(_ condition: @escaping () -> Bool) -> Bool {
        var holds = false
        let evaluated = DispatchSemaphore(value: 0)
        self.context.async {
            holds = condition()
            evaluated.signal()
        }
        evaluated.wait()
        return holds
    }

    /// Runs `body` on the context and returns once it has finished; a mock clock runs the queue on
    /// this thread instead of blocking.
    ///
    /// On a mock clock this asserts that `body` ran: callers put their assertions inside it, so
    /// otherwise a `body` that never ran would let the test pass having checked nothing. On the system
    /// clock a `body` that never runs hangs.
    func onContext(_ body: @escaping () -> Void, file: StaticString = #filePath, line: UInt = #line) {
        var ran = false
        let finished = DispatchSemaphore(value: 0)
        self.context.async {
            body()
            ran = true
            finished.signal()
        }
        if let scheduler = self.scheduler {
            scheduler.run()
        } else {
            finished.wait()
        }
        XCTAssertTrue(ran, "work queued on the context never ran", file: file, line: line)
    }

    /// Waits for work already queued on the context. Work those blocks queue in turn has only run on
    /// a mock clock; use `wait(until:)` when a test depends on it.
    func flush(file: StaticString = #filePath, line: UInt = #line) {
        self.onContext({}, file: file, line: line)
    }

    /// Drives the stack until `condition` holds, and fails the test if `seconds` elapse first.
    ///
    /// A test whose subject arrives in a callback must record it and wait here: an assertion inside
    /// the callback never runs if the callback never fires.
    func wait(
        until condition: @escaping () -> Bool,
        timeout seconds: TimeInterval,
        _ what: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let reached = self.reached(condition, within: seconds)
        XCTAssertTrue(reached, "timed out waiting for \(what)", file: file, line: line)
    }

    func updateQUICOptions(
        _ quicOptions: ProtocolOptions<QUICProtocol>,
        server: Bool = false,
        datagram: Bool = false
    ) {
        var tlsOptions = quicOptions.tlsOptions
        if tlsOptions.applicationProtocols?.isEmpty ?? true {
            tlsOptions.applicationProtocols = ["network_test"]
        }
        tlsOptions.serverName = "quic-test.local"
        if server {
            tlsOptions.rawPrivateKey = [UInt8](serverSigningKey.rawRepresentation)
        } else {
            // Trusted raw public keys take precedence over an async verifier, so leave them unset
            // when a test supplies its own verifier.
            #if EXPORT_SWIFTTLS
            let usesAsyncVerifier = tlsOptions.tlsOptions.asyncVerifier != nil
            #else
            let usesAsyncVerifier = false
            #endif
            if !usesAsyncVerifier {
                tlsOptions.trustedRawPublicKeyCertificates = [[UInt8](serverSigningKey.publicKey.derRepresentation)]
            }
        }
        quicOptions.modifyTLSOptions { $0 = tlsOptions }

        if datagram {
            quicOptions.modifyPerProtocolOptions { streamOptions in
                if !server {
                    streamOptions.isDatagram = true
                    streamOptions.associatedStreamID = 0
                }

                streamOptions.modifyQUICConnectionOptions { connectionOptions in
                    connectionOptions.datagramQuarterStreamID = true
                    connectionOptions.datagramEnableFlowID = true
                    connectionOptions.maxDatagramFrameSize = 65535
                }
            }
        }
    }

    func quicHandshake(
        datagram: Bool = false,
        expectHandshakeError: NetworkError? = nil,
        clientLinkDelay: NetworkDuration = .zero,
        serverLinkDelay: NetworkDuration = .zero,
        clientDrops: DatagramDrops? = nil,
        serverDrops: DatagramDrops? = nil,
        waitForServerConnected: Bool = true,  // false: return once the client alone is connected
        timeout: TimeInterval = 5.0,
        clientOptions: ProtocolOptions<QUICProtocol> = QUICProtocol.options(),
        serverOptions: ProtocolOptions<QUICProtocol> = QUICProtocol.options(),
        bridgeObserveFirstByteHandler: BridgeObserveFirstByteHandler = nil,
        clientBridgeObserveFirstByteHandler: BridgeObserveFirstByteHandler = nil,
        bridgeObserveFrameHandler: BridgeObserveFrameHandler = nil,
        clientMTU: Int = 1500,
        clientInterfaceMTU: Int? = nil,
        serverMTU: Int = 1500
    ) throws(NetworkError) {
        var clientConnected = false
        var serverConnected = false
        var handshakeFinished = false

        var matchedError = false
        var receivedError: NetworkError? = nil

        // Async onto the context to attach the protocol stack and start the handshake
        context.async {
            // Setup client parameters
            var clientParameters = Parameters(context: self.context)
            clientParameters.isServer = false

            // Build the QUIC connection through storage so its listener/multipath linkages are
            // storage-backed and can dispatch calls back into the instance.
            var (clientQUICStreamListener, clientQUICDatagramListener, clientQUICMultipath) =
                self.storage.createTestQUICInstance()
            guard let clientInstance = self.storage.quicInstance(for: clientQUICStreamListener.base) else {
                XCTFail("Failed to create client QUIC instance")
                handshakeFinished = true
                return
            }
            let clientInstanceIdentifier = clientQUICStreamListener.identifier
            self.updateQUICOptions(clientOptions, server: false, datagram: datagram)
            clientOptions.setLogID(
                prefix: "C",
                parent: "1",
                protocolLogIDNumber: 1
            )
            clientOptions.setProtocolInstance(clientInstanceIdentifier)
            clientParameters.defaultStack.transport = .quic(clientOptions)

            let clientBridge = self.storage.createTestBridgeDatagramInstance()
            let clientBridgeOptions = BridgeDatagramProtocol.options()
            clientBridgeOptions.observeFirstByteHandler =
                clientBridgeObserveFirstByteHandler ?? bridgeObserveFirstByteHandler
            clientBridgeOptions.observeFrameHandler = bridgeObserveFrameHandler
            clientBridgeOptions.setProtocolInstance(clientBridge.identifier)
            clientBridgeOptions.linkDelay = clientLinkDelay
            clientBridgeOptions.datagramDrops = clientDrops
            clientParameters.defaultStack.link = .custom(clientBridgeOptions)

            var clientPath = PathProperties(parameters: clientParameters)
            #if !NETWORK_PRIVATE
            // Note that this reaches cross module on an internal property.
            // PathProperties.mtu reports 0 without a direct interface, so always set one.
            clientPath.directInterface = Interface(
                index: 1,
                name: "lo0",
                type: .loopback,
                subtype: .other,
                mtu: clientInterfaceMTU ?? clientMTU
            )
            #endif
            clientPath.effectiveMTU = UInt32(clientMTU)

            // Setup server parameters
            var serverParameters = Parameters(context: self.context)
            serverParameters.isServer = true

            var (serverQUICStreamListener, serverQUICDatagramListener, serverQUICMultipath) =
                self.storage.createTestQUICInstance()
            guard let serverInstance = self.storage.quicInstance(for: serverQUICStreamListener.base) else {
                XCTFail("Failed to create server QUIC instance")
                handshakeFinished = true
                return
            }
            let serverInstanceIdentifier = serverQUICStreamListener.identifier
            serverOptions.setLogID(
                prefix: "L",
                parent: "1",
                protocolLogIDNumber: 1
            )
            self.updateQUICOptions(serverOptions, server: true, datagram: datagram)
            serverOptions.setProtocolInstance(serverInstanceIdentifier)
            serverParameters.defaultStack.transport = .quic(serverOptions)

            let serverBridge = self.storage.createTestBridgeDatagramInstance()
            let serverBridgeOptions = BridgeDatagramProtocol.options()
            serverBridgeOptions.observeFirstByteHandler = bridgeObserveFirstByteHandler
            serverBridgeOptions.observeFrameHandler = bridgeObserveFrameHandler
            serverBridgeOptions.setProtocolInstance(serverBridge.identifier)
            serverBridgeOptions.linkDelay = serverLinkDelay
            serverBridgeOptions.datagramDrops = serverDrops
            serverParameters.defaultStack.link = .custom(serverBridgeOptions)

            var serverPath = PathProperties(parameters: serverParameters)
            #if !NETWORK_PRIVATE
            // Note that this reaches cross module on an internal property.
            // PathProperties.mtu reports 0 without a direct interface, so always set one.
            serverPath.directInterface = Interface(
                index: 1,
                name: "lo0",
                type: .loopback,
                subtype: .other,
                mtu: serverMTU
            )
            #endif
            serverPath.effectiveMTU = UInt32(serverMTU)

            // Attach client
            let (clientHarness, clientHarnessLinkage) = self.storage.createNewStreamFlowHarness(
                identifier: "Client",
                local: self.clientEndpoint,
                remote: self.serverEndpoint,
                parameters: clientParameters,
                path: clientPath,
                context: self.context
            )

            do {
                // Attach from the upper linkage so both directions are bound.
                try clientHarnessLinkage.invokeAttachLowerProtocol(
                    clientQUICStreamListener,
                    remote: self.serverEndpoint,
                    local: self.clientEndpoint,
                    parameters: clientParameters,
                    path: clientPath
                )
            } catch {
                XCTFail("Failed to attach client upper harness to QUIC")
            }

            do {
                try clientQUICMultipath.invokeAttachLowerProtocolForNewPath(
                    clientBridge,
                    remote: self.serverEndpoint,
                    local: self.clientEndpoint,
                    parameters: clientParameters,
                    path: clientPath
                )
            } catch {
                XCTFail("Failed to attach QUIC client to datagram bridge")
            }

            // Attach server
            let (serverHarness, serverHarnessLinkage) = self.storage.createNewStreamFlowHarness(
                identifier: "Server",
                local: self.serverEndpoint,
                remote: self.clientEndpoint,
                parameters: serverParameters,
                path: serverPath,
                context: self.context
            )

            do {
                // Attach from the upper linkage so both directions are bound.
                try serverHarnessLinkage.invokeAttachLowerProtocol(
                    serverQUICStreamListener,
                    remote: self.clientEndpoint,
                    local: self.serverEndpoint,
                    parameters: serverParameters,
                    path: serverPath
                )
            } catch {
                XCTFail("Failed to attach server upper harness to QUIC")
            }

            do {
                try serverQUICMultipath.invokeAttachLowerProtocolForNewPath(
                    serverBridge,
                    remote: self.clientEndpoint,
                    local: self.serverEndpoint,
                    parameters: serverParameters,
                    path: serverPath
                )
            } catch {
                XCTFail("Failed to attach QUIC server to datagram bridge")
            }

            // Attach datagram harnesses
            let clientDatagramHarness: NewDatagramFlowHarness<TestDatagramLinkageFamily>?
            let serverDatagramHarness: NewDatagramFlowHarness<TestDatagramLinkageFamily>?

            if datagram {
                let (clientDatagramHarnessInstance, clientDatagramHarnessLinkage) =
                    self.storage.createNewDatagramFlowHarness(
                        identifier: "Client",
                        local: self.clientEndpoint,
                        remote: self.serverEndpoint,
                        parameters: clientParameters,
                        path: clientPath,
                        context: self.context
                    )
                clientDatagramHarness = clientDatagramHarnessInstance

                do {
                    try clientDatagramHarnessLinkage.invokeAttachLowerProtocol(
                        clientQUICDatagramListener,
                        remote: self.serverEndpoint,
                        local: self.clientEndpoint,
                        parameters: clientParameters,
                        path: clientPath
                    )
                } catch {
                    XCTFail("Failed to attach client datagram harness to QUIC: \(error)")
                }

                let (serverDatagramHarnessInstance, serverDatagramHarnessLinkage) =
                    self.storage.createNewDatagramFlowHarness(
                        identifier: "Server",
                        local: self.serverEndpoint,
                        remote: self.clientEndpoint,
                        parameters: serverParameters,
                        path: serverPath,
                        context: self.context
                    )
                serverDatagramHarness = serverDatagramHarnessInstance

                do {
                    try serverDatagramHarnessLinkage.invokeAttachLowerProtocol(
                        serverQUICDatagramListener,
                        remote: self.clientEndpoint,
                        local: self.serverEndpoint,
                        parameters: serverParameters,
                        path: serverPath
                    )
                } catch {
                    XCTFail("Failed to attach server datagram harness to QUIC")
                }
            } else {
                clientDatagramHarness = nil
                serverDatagramHarness = nil
            }

            self.state = QUICHarnessState(
                clientHarness: clientHarness,
                serverHarness: serverHarness,
                clientDatagramHarness: clientDatagramHarness,
                serverDatagramHarness: serverDatagramHarness,
                clientInstanceIdentifier: clientInstanceIdentifier,
                serverInstanceIdentifier: serverInstanceIdentifier,
                clientInstance: clientInstance,
                serverInstance: serverInstance,
                clientQUICStreamListener: clientQUICStreamListener,
                serverQUICStreamListener: serverQUICStreamListener,
                clientQUICDatagramListener: clientQUICDatagramListener,
                serverQUICDatagramListener: serverQUICDatagramListener
            )

            clientHarness.waitForError { error in
                if let error {
                    Logger.test.info("Client reported error \(error)")
                    receivedError = error
                }
                if error == expectHandshakeError {
                    matchedError = true
                    handshakeFinished = true
                }
            }

            serverHarness.waitForError { error in
                if let error {
                    Logger.test.info("Server reported error \(error)")
                    receivedError = error
                }
                if error == expectHandshakeError {
                    matchedError = true
                    handshakeFinished = true
                }
            }

            serverHarness.start { connected in
                if connected {
                    serverConnected = true
                    if expectHandshakeError == nil, waitForServerConnected {
                        handshakeFinished = true  // server transitions to connected last, wait for it
                    }
                }
            }
            clientHarness.start { connected in
                if connected {
                    clientConnected = true
                    if expectHandshakeError == nil, !waitForServerConnected {
                        handshakeFinished = true
                    }
                }
            }
        }

        wait(until: { handshakeFinished }, timeout: timeout, "QUIC connection to be established")

        if let expectHandshakeError {
            XCTAssertFalse(clientConnected && serverConnected, "QUIC client and server incorrectly became connected")
            XCTAssertTrue(
                matchedError,
                "Failed to get expected error \(expectHandshakeError), received \(receivedError.debugDescription)"
            )

            stop()

            throw NetworkError.posix(ENOTCONN)
        }

        XCTAssertTrue(clientConnected, "QUIC client failed to become connected")
        XCTAssertTrue(serverConnected || !waitForServerConnected, "QUIC server failed to become connected")
        XCTAssertNotNil(state, "Result cannot be nil here for the tests to proceed")
        guard clientConnected, serverConnected || !waitForServerConnected else {
            XCTFail("This test cannot continue without both client and server being connected")
            throw NetworkError.posix(EINVAL)
        }
    }

    /// `beforeOpening` runs on the context in the same turn that opens the stream, before it is
    /// attached, so nothing the peer sends can arrive between the two.
    func createNewStream(
        identifier: String,
        quicOptions: ProtocolOptions<QUICProtocol> = QUICProtocol.options(),
        serverInitiated: Bool = false,
        beforeOpening: (() -> Void)? = nil
    ) -> StreamUpperHarness<TestStreamLinkageFamily>? {
        var handlerInstance: QUICConnection?
        var handlerListener: TestStreamListenerLinkage?
        if serverInitiated {
            handlerInstance = state?.serverInstance
            handlerListener = state?.serverQUICStreamListener
        } else {
            handlerInstance = state?.clientInstance
            handlerListener = state?.clientQUICStreamListener
        }
        guard let instance = handlerInstance, let listenerLinkage = handlerListener else {
            XCTFail("No instance found")
            return nil
        }
        var upperHarnessConnected = false
        let parameters = Parameters(context: context)

        var upperHarness: StreamUpperHarness<TestStreamLinkageFamily>?
        var newStreamFinished = false
        let options = quicOptions.deepCopy()
        context.async {
            beforeOpening?()
            options.setLogID(
                prefix: identifier,
                parent: "",
                protocolLogIDNumber: 1
            )
            options.setProtocolInstance(instance.identifier)
            parameters.defaultStack.transport = .custom(options)
            var path = PathProperties(parameters: parameters)
            path.effectiveMTU = 1500

            let (streamUpperHarness, streamUpperHarnessLinkage) = self.storage.createStreamUpperHarness(
                identifier: identifier,
                local: self.clientEndpoint,
                remote: self.serverEndpoint,
                parameters: parameters,
                path: path,
                context: parameters.context
            )

            do {
                try listenerLinkage.invokeAttachUpperProtocolToNewFlow(
                    streamUpperHarnessLinkage,
                    remote: self.serverEndpoint,
                    local: self.clientEndpoint,
                    parameters: parameters,
                    path: path
                )
            } catch {
                XCTFail("Failed to attach new QUIC stream: \(error)")
                newStreamFinished = true
                return
            }
            upperHarness = streamUpperHarness

            guard let upperHarness else {
                newStreamFinished = true
                return
            }

            upperHarness.start { connected in
                if connected {
                    upperHarnessConnected = true
                    newStreamFinished = true
                }
            }
        }
        wait(until: { newStreamFinished }, timeout: 5.0, "new QUIC stream to be ready")

        XCTAssertTrue(upperHarnessConnected, "New QUIC stream failed to become ready")

        guard upperHarnessConnected else {
            return nil
        }

        if let upperHarness {
            if serverInitiated {
                state?.serverHarness.upperHarnesses.append(upperHarness)
            } else {
                state?.clientHarness.upperHarnesses.append(upperHarness)
            }
        }

        return upperHarness
    }

    private func createNewDatagramFlow(
        identifier: String,
        quicOptions: ProtocolOptions<QUICProtocol> = QUICProtocol.options()
    ) -> DatagramUpperHarness<TestDatagramLinkageFamily>? {
        guard let instance = state?.clientInstance,
            let listenerLinkage = state?.clientQUICDatagramListener
        else {
            XCTFail("No instance found")
            return nil
        }
        var upperHarnessConnected = false
        let parameters = Parameters(context: context)

        var upperHarness: DatagramUpperHarness<TestDatagramLinkageFamily>?
        var newFlowFinished = false
        let options = quicOptions.deepCopy()
        context.async {
            options.setLogID(
                prefix: identifier,
                parent: "",
                protocolLogIDNumber: 1
            )
            options.setProtocolInstance(instance.identifier)
            parameters.defaultStack.transport = .custom(options)
            var path = PathProperties(parameters: parameters)
            path.effectiveMTU = 1500

            let (datagramUpperHarness, datagramUpperHarnessLinkage) = instance.fromExternal { eventContext in
                self.storage.createDatagramUpperHarness(
                    identifier: identifier,
                    local: self.clientEndpoint,
                    remote: self.serverEndpoint,
                    parameters: parameters,
                    path: path,
                    context: parameters.context,
                    in: &eventContext
                )
            }

            do {
                try listenerLinkage.invokeAttachUpperProtocolToNewFlow(
                    datagramUpperHarnessLinkage,
                    remote: self.serverEndpoint,
                    local: self.clientEndpoint,
                    parameters: parameters,
                    path: path
                )
            } catch {
                XCTFail("Failed to attach new QUIC datagram flow: \(error)")
                newFlowFinished = true
                return
            }
            upperHarness = datagramUpperHarness

            guard let upperHarness else {
                newFlowFinished = true
                return
            }

            upperHarness.start { connected in
                if connected {
                    upperHarnessConnected = true
                    newFlowFinished = true
                }
            }
        }
        wait(until: { newFlowFinished }, timeout: 5.0, "new QUIC datagram flow to be ready")

        XCTAssertTrue(upperHarnessConnected, "New QUIC datagram flow failed to become ready")

        guard upperHarnessConnected else {
            return nil
        }

        if let upperHarness {
            state?.clientDatagramHarness?.upperHarnesses.append(upperHarness)
        }

        return upperHarness
    }

    private func markIdle() {
        guard let state else {
            XCTFail("State must be non-nil")
            return
        }
        var idleCompleteFinished = false
        context.async {
            for upperHarness in state.clientHarness.upperHarnesses {
                upperHarness.invokeConnectionIdleEvent()
            }
            for upperHarness in state.serverHarness.upperHarnesses {
                upperHarness.invokeConnectionIdleEvent()
            }
            idleCompleteFinished = true
        }
        wait(until: { idleCompleteFinished }, timeout: 5.0, "marking idle")
    }

    private func stop() {
        guard let state else {
            XCTFail("State must be non-nil")
            return
        }
        var stopCompleteFinished = false
        context.async {
            state.clientHarness.stop()
            state.serverHarness.stop()
            state.clientDatagramHarness?.stop()
            state.serverDatagramHarness?.stop()
            state.clientHarness.teardown()
            state.serverHarness.teardown()
            state.clientDatagramHarness?.teardown()
            state.serverDatagramHarness?.teardown()
            self.storage.releaseHeldInstances()
            stopCompleteFinished = true
            self.state = nil
        }
        wait(until: { stopCompleteFinished }, timeout: 5.0, "stop/teardown to complete")
        // A real context keeps running after the test and finishes closing its connections, but a mock
        // clock moves only when told to. Run it on until nothing is armed; a timer that stays armed
        // keeps its context, and so the scheduler, alive. The limit only stops a timer that re-arms
        // itself forever from stalling the test.
        if let scheduler = self.scheduler {
            XCTAssertTrue(
                scheduler.run(until: { scheduler.scheduledCount == 0 }, limit: .seconds(600)),
                "Timers were still armed ten minutes on"
            )
        }
    }

    func echoDataOnStream(
        dataGenerator: TestDataGenerator,
        streamIndex: Int,
        readChunkSize: Int = .max,
        timeout: TimeInterval = 5.0,
        shouldBatchSends: Bool = false
    ) {
        guard let state else {
            XCTFail("State must be non-nil")
            return
        }

        guard state.clientHarness.upperHarnesses.count > streamIndex else {
            XCTFail("Stream index \(streamIndex) is out of bounds")
            return
        }

        var serverReadFinished = false
        var clientReadFinished = false

        var serverStreamFinished = false
        let clientStreamHarness = state.clientHarness.upperHarnesses[streamIndex]

        var serverStreamHarness: StreamUpperHarness<TestStreamLinkageFamily>? = nil

        // Set up waiting for a server stream
        context.async {
            state.serverHarness.waitForNewFlow {
                guard let serverStream = state.serverHarness.upperHarnesses.last else {
                    serverStreamFinished = true
                    return
                }
                serverStreamHarness = serverStream
                serverStreamFinished = true
            }
        }

        // Write on the client stream
        context.async {
            var chunkCount = 1
            if shouldBatchSends {
                state.clientHarness.invokeApplicationEvent(.outboundDataBatchStart)
            }
            for dataChunk in dataGenerator {
                var writeResult = false
                if dataGenerator.numberOfBlocks == chunkCount && dataGenerator.sendFIN {
                    writeResult = clientStreamHarness.write(dataChunk, sendFIN: true)
                } else {
                    writeResult = clientStreamHarness.write(dataChunk)
                }
                XCTAssertTrue(writeResult)
                chunkCount += 1
            }
            if shouldBatchSends {
                state.clientHarness.invokeApplicationEvent(.outboundDataBatchEnd)
            }
        }

        // Wait for the server stream
        wait(until: { serverStreamFinished }, timeout: timeout, "server to receive stream")
        XCTAssertNotNil(serverStreamHarness)
        guard let serverStreamHarness else { return }

        // Block for reading on the client
        var clientReadBytes = 0
        var clientReadHandler: ((inout NetworkContext.EventContext, Bool) -> Void)? = nil
        // The read handlers capture themselves: each re-registers via
        // `waitForInboundDataAvailable`, which stores the closure on the
        // harness's completions. Break the retain cycle.
        defer { clientReadHandler = nil }
        clientReadHandler = { state, hasData in
            defer {
                if hasData {
                    // Schedule a follow-on read
                    clientStreamHarness.waitForInboundDataAvailable(in: &state) { state, success in
                        clientReadHandler?(&state, success)
                    }
                }
            }

            while let response = clientStreamHarness.read(upTo: readChunkSize, in: &state) {
                do {
                    try dataGenerator.validate(at: clientReadBytes, data: response)
                } catch {
                    XCTFail("Client received data that failed to validate: \(error)")
                    clientReadFinished = true
                    return
                }
                clientReadBytes += response.count
            }

            if clientReadBytes >= dataGenerator.totalSize {
                if dataGenerator.sendFIN {
                    let receivedFIN = clientStreamHarness.receivedFIN
                    XCTAssertTrue(receivedFIN, "Client failed to receive FIN from server")
                }
                clientReadFinished = true
                return
            }
        }

        // Block for reading on the server
        var serverReadBytes = 0
        var serverReadHandler: ((inout NetworkContext.EventContext, Bool) -> Void)? = nil
        defer { serverReadHandler = nil }
        serverReadHandler = { state, hasData in
            defer {
                if hasData {
                    // Schedule a follow-on read
                    serverStreamHarness.waitForInboundDataAvailable(in: &state) { state, success in
                        serverReadHandler?(&state, success)
                    }
                }
            }

            while let response = serverStreamHarness.read(in: &state) {
                do {
                    try dataGenerator.validate(at: serverReadBytes, data: response)
                } catch {
                    XCTFail("Server received data that failed to validate: \(error)")
                    serverReadFinished = true
                    return
                }
                serverReadBytes += response.count

                let receivedFIN = serverStreamHarness.receivedFIN
                let writeResult = serverStreamHarness.write(response, sendFIN: receivedFIN, in: &state)
                XCTAssertTrue(writeResult, "Server failed send response")
            }

            if serverReadBytes >= dataGenerator.totalSize {
                if dataGenerator.sendFIN {
                    let receivedFIN = serverStreamHarness.receivedFIN
                    XCTAssertTrue(receivedFIN, "Server failed to receive FIN from client")
                }
                serverReadFinished = true
                return
            }
        }

        context.async {
            serverStreamHarness.fromExternal { eventContext in
                serverReadHandler?(&eventContext, true)
            }
            clientStreamHarness.fromExternal { eventContext in
                clientReadHandler?(&eventContext, true)
            }
        }

        wait(until: { serverReadFinished }, timeout: timeout, "server read \(streamIndex) to complete")
        wait(until: { clientReadFinished }, timeout: timeout, "client read \(streamIndex) to complete")

        // Only stop the server stream once the client has received every echoed byte. Stopping it
        // earlier closes both directions, and the server would then refuse to retransmit echo data
        // that was dropped on the way to the client.
        if dataGenerator.sendFIN {
            context.async {
                serverStreamHarness.fromExternal { eventContext in
                    if serverStreamHarness.receivedFIN {
                        serverStreamHarness.stop(in: &eventContext)
                    }
                }
            }
        }

        // If FINs are sent, also ensure that the streams move to disconnected
        if dataGenerator.sendFIN {
            var clientDisconnectedFinished = false
            var serverDisconnectedFinished = false
            context.async {
                clientStreamHarness.waitForDisconnected {
                    clientDisconnectedFinished = true
                }
                serverStreamHarness.waitForDisconnected {
                    serverDisconnectedFinished = true
                }
            }
            wait(until: { clientDisconnectedFinished }, timeout: timeout, "client stream to close")
            wait(until: { serverDisconnectedFinished }, timeout: timeout, "server stream to close")
        }
    }

    private func echoDatagrams(
        dataGenerator: TestDataGenerator,
        datagramFlow: DatagramUpperHarness<TestDatagramLinkageFamily>,
        timeout: TimeInterval = 5.0,
        shouldBatchSends: Bool = false
    ) {
        guard let state else {
            XCTFail("State must be non-nil")
            return
        }

        guard let serverDatagramHarness = state.serverDatagramHarness else {
            XCTFail("Server datagram harness must be non-nil")
            return
        }

        var serverReadFinished = false
        var clientReadFinished = false

        var serverDatagramFlowFinished = false
        let clientDatagramFlow = datagramFlow

        var serverDatagramFlow: DatagramUpperHarness<TestDatagramLinkageFamily>? = nil

        // Set up waiting for a server flow
        context.async {
            serverDatagramHarness.waitForNewFlow {
                guard let serverFlow = serverDatagramHarness.upperHarnesses.last else {
                    serverDatagramFlowFinished = true
                    return
                }
                serverDatagramFlow = serverFlow
                serverDatagramFlowFinished = true
            }
        }

        // Write on the client flow
        context.async {
            var chunkCount = 1
            if shouldBatchSends {
                state.clientHarness.invokeApplicationEvent(.outboundDataBatchStart)
            }
            for dataChunk in dataGenerator {
                let writeResult = clientDatagramFlow.write(dataChunk)
                XCTAssertTrue(writeResult)
                chunkCount += 1
            }
            if shouldBatchSends {
                state.clientHarness.invokeApplicationEvent(.outboundDataBatchEnd)
            }
        }

        // Wait for the server stream
        wait(until: { serverDatagramFlowFinished }, timeout: timeout, "server to receive stream")
        XCTAssertNotNil(serverDatagramFlow)
        guard let serverDatagramFlow else { return }

        // Block for reading on the client
        var clientReadBytes = 0
        var clientReadHandler: ((inout NetworkContext.EventContext, Bool) -> Void)? = nil
        // The read handlers capture themselves: each re-registers via
        // `waitForInboundDataAvailable`, which stores the closure on the
        // harness's completions. Break the retain cycle.
        defer { clientReadHandler = nil }
        clientReadHandler = { state, hasData in
            defer {
                if hasData {
                    // Schedule a follow-on read
                    clientDatagramFlow.waitForInboundDataAvailable(in: &state) { state, success in
                        clientReadHandler?(&state, success)
                    }
                }
            }

            while let response = clientDatagramFlow.read(in: &state) {
                do {
                    try dataGenerator.validate(at: clientReadBytes, data: response)
                } catch {
                    XCTFail("Client received data that failed to validate: \(error)")
                    clientReadFinished = true
                    return
                }
                clientReadBytes += response.count
            }

            if clientReadBytes >= dataGenerator.totalSize {
                clientReadFinished = true
                return
            }
        }

        // Block for reading on the server
        var serverReadBytes = 0
        var serverReadHandler: ((inout NetworkContext.EventContext, Bool) -> Void)? = nil
        defer { serverReadHandler = nil }
        serverReadHandler = { state, hasData in
            defer {
                if hasData {
                    // Schedule a follow-on read
                    serverDatagramFlow.waitForInboundDataAvailable(in: &state) { state, success in
                        serverReadHandler?(&state, success)
                    }
                }
            }

            while let response = serverDatagramFlow.read(in: &state) {
                do {
                    try dataGenerator.validate(at: serverReadBytes, data: response)
                } catch {
                    XCTFail("Server received data that failed to validate: \(error)")
                    serverReadFinished = true
                    return
                }
                serverReadBytes += response.count

                let writeResult = serverDatagramFlow.write(response, in: &state)
                XCTAssertTrue(writeResult, "Server failed send response")
            }

            if serverReadBytes >= dataGenerator.totalSize {
                serverReadFinished = true
                return
            }
        }

        context.async {
            serverDatagramFlow.fromExternal { eventContext in
                serverReadHandler?(&eventContext, true)
            }
            clientDatagramFlow.fromExternal { eventContext in
                clientReadHandler?(&eventContext, true)
            }
        }

        wait(until: { serverReadFinished }, timeout: timeout, "server read to complete")
        wait(until: { clientReadFinished }, timeout: timeout, "client read to complete")
    }

    private func validateStreamMetadata(
        index clientStreamIndex: Int,
        datagram: Bool
    ) {
        guard let state else {
            XCTFail("State must be non-nil")
            return
        }

        guard state.clientHarness.upperHarnesses.count > clientStreamIndex else {
            XCTFail("Client stream index \(clientStreamIndex) is out of bounds")
            return
        }

        let clientStreamHarness = state.clientHarness.upperHarnesses[clientStreamIndex]

        let metadata: ProtocolMetadata<QUICProtocol>? = clientStreamHarness.getMetadata()
        XCTAssertNotNil(metadata)
        if let metadata {
            let streamID = metadata.streamID
            XCTAssertNotNil(streamID)
            if let streamID {
                Logger.test.debug("Opened stream ID \(streamID)")
                XCTAssertEqual(streamID, UInt64(clientStreamIndex * 4))
            }
            if datagram {
                XCTAssertTrue(metadata.isDatagram)
            } else {
                XCTAssertTrue(metadata.isBidirectional)
            }
        }

        guard state.serverHarness.upperHarnesses.count > clientStreamIndex else {
            XCTFail("Server stream index \(clientStreamIndex) is out of bounds")
            return
        }
        let serverHarness = state.serverHarness.upperHarnesses[clientStreamIndex]
        let serverMetadata: ProtocolMetadata<QUICProtocol>? = serverHarness.getMetadata()
        XCTAssertNotNil(serverMetadata)
        if let serverMetadata {
            let streamID = serverMetadata.streamID
            XCTAssertNotNil(streamID)
            if let streamID {
                Logger.test.debug("Opened stream ID \(streamID)")
                XCTAssertEqual(streamID, UInt64(clientStreamIndex * 4))
            }
            if datagram {
                XCTAssertTrue(serverMetadata.isDatagram)
            } else {
                XCTAssertTrue(serverMetadata.isBidirectional)
            }
        }
    }

    func runQUICTest(
        identifier: String = #function,
        streamCount: Int = 0,
        datagram: Bool = false,
        dataBlock: [UInt8]? = nil,
        expectHandshakeError: NetworkError? = nil,
        blockSize: Int = 0,
        blockCount: Int = 0,
        sendFIN: Bool = true,
        clientLinkDelay: NetworkDuration = .zero,
        serverLinkDelay: NetworkDuration = .zero,
        clientDrops: DatagramDrops? = nil,
        serverDrops: DatagramDrops? = nil,
        waitForServerConnected: Bool = true,
        clientReadChunkSize: Int = Int.max,
        timeout: TimeInterval = 5.0,
        applicationError: UInt64? = nil,
        applicationErrorReason: String? = nil,
        sendApplicationCloseError: Bool = false,
        sendStreamResetError: Bool = false,
        sendStreamStopSendingError: Bool = false,
        verifyResetStreamHalfClosure: Bool = false,
        shouldMarkIdle: Bool = false,
        shouldBatchSends: Bool = false,
        clientOptions: ProtocolOptions<QUICProtocol> = QUICProtocol.options(),
        serverOptions: ProtocolOptions<QUICProtocol> = QUICProtocol.options(),
        sendMaxStreamUpdate: Bool = false,
        validateMetrics: Bool = false,
        extraServerCIDs: [(QUICConnectionID, QUICStatelessResetToken)] = .init(),
        afterHandshake: ((QUICTestHarness) -> Void)? = nil,  // Block to run after handshake is complete
        afterData: ((QUICTestHarness) -> Void)? = nil,  // Block to run after handshake is complete
        bridgeObserveFirstByteHandler: BridgeObserveFirstByteHandler = nil,
        bridgeObserveFrameHandler: BridgeObserveFrameHandler = nil,
        clientMTU: Int = 1500,
        clientInterfaceMTU: Int? = nil,
        serverMTU: Int = 1500
    ) {
        // Start with the handshake
        Logger.test.debug("Test phase: Handshake")

        var sendFIN = sendFIN
        if datagram {
            sendFIN = false
        }

        do {
            try quicHandshake(
                datagram: datagram,
                expectHandshakeError: expectHandshakeError,
                clientLinkDelay: clientLinkDelay,
                serverLinkDelay: serverLinkDelay,
                clientDrops: clientDrops,
                serverDrops: serverDrops,
                waitForServerConnected: waitForServerConnected,
                timeout: timeout,
                clientOptions: clientOptions,
                serverOptions: serverOptions,
                bridgeObserveFirstByteHandler: bridgeObserveFirstByteHandler,
                bridgeObserveFrameHandler: bridgeObserveFrameHandler,
                clientMTU: clientMTU,
                clientInterfaceMTU: clientInterfaceMTU,
                serverMTU: serverMTU
            )
        } catch {
            if expectHandshakeError == nil {
                XCTFail("Handshake needs to complete to proceed")
            }
            return
        }

        if !extraServerCIDs.isEmpty {
            var extraCIDFinished = false
            context.async {
                let serverMetadata: ProtocolMetadata<QUICProtocol>? = self.state?.serverHarness.getMetadata()
                XCTAssertNotNil(serverMetadata)
                if let serverMetadata {
                    let activeConnectionIDLimit = serverMetadata.connectionMetadata?.activeConnectionIDLimit
                    XCTAssertNotNil(activeConnectionIDLimit)
                    if let activeConnectionIDLimit {
                        XCTAssertGreaterThanOrEqual(activeConnectionIDLimit, extraServerCIDs.count)
                    }
                }

                for (cid, resetToken) in extraServerCIDs {
                    self.state?.serverHarness.invokeApplicationEvent(
                        .init(quicEvent: .announceNewInboundConnectionID(cid, statelessResetToken: resetToken))
                    )
                }

                XCTAssertEqual(self.state?.serverHarness.newInboundCIDEventCount, extraServerCIDs.count)
                extraCIDFinished = true
            }
            wait(until: { extraCIDFinished }, timeout: 5.0, "QUIC CIDs to be delivered")
        }

        if let afterHandshake {
            afterHandshake(self)
        }

        if !datagram {
            // Transfer stream data
            var streamCount = streamCount
            if streamCount == 0 && (dataBlock != nil || blockCount > 0) {
                // If there is some data to transfer, make sure there is at least one stream
                streamCount = 1
            }

            for index in 0..<streamCount {
                Logger.test.debug("Test phase: Data Transfer (flow index \(index))")

                let addedStreamHandler = createNewStream(
                    identifier: "C\(index+1)",
                    quicOptions: clientOptions
                )
                XCTAssertNotNil(addedStreamHandler)

                var generator: TestDataGenerator? = nil
                if let dataBlock {
                    generator = TestDataGenerator(singleDataBlock: dataBlock, sendFIN: sendFIN)
                } else if blockSize > 0, blockCount > 0 {
                    generator = TestDataGenerator(
                        blockSize: blockSize,
                        numberOfBlocks: blockCount,
                        uniqueBits: UInt8(clamping: index),
                        sendFIN: sendFIN
                    )
                }

                if let generator {
                    echoDataOnStream(
                        dataGenerator: generator,
                        streamIndex: index,
                        readChunkSize: clientReadChunkSize,
                        timeout: timeout,
                        shouldBatchSends: shouldBatchSends
                    )
                } else {
                    XCTAssertTrue(dataBlock == nil && blockSize == 0 && blockCount == 0)
                }

                // When the client is setup an inputHandler (stream) is setup right
                // away so there will always be metadata available on the client.
                // On the server side the inputHandler (stream) is only created when
                // handleNewFlow is called in NewFlowHandler.
                // The server will only call handleNewFlow for newly create client streams
                // sending data, not for the handshake.
                var metadataFinished = false
                context.async {
                    self.validateStreamMetadata(index: index, datagram: datagram)
                    metadataFinished = true
                }
                wait(until: { metadataFinished }, timeout: 2.0, "QUIC metadata to be fetched")

                // Detect if the server needs to send a MAX_STREAMS update
                if sendMaxStreamUpdate {
                    guard state?.serverHarness.upperHarnesses.count ?? 0 > index else {
                        XCTFail("Server application layer index \(index) is out of bounds")
                        return
                    }
                    var maxStreamFinished = false
                    context.async {
                        let serverHarness = self.state?.serverHarness.upperHarnesses[index]
                        if let serverHarness,
                            let serverMetadata: ProtocolMetadata<QUICProtocol> = serverHarness.getMetadata()
                        {
                            guard
                                let remoteMaxStreamsForPeer = serverMetadata.connectionMetadata?
                                    .getRemoteMaxStreamsBidirectional()
                            else {
                                XCTFail("Server application layer index \(index) is out of bounds")
                                return
                            }
                            // Trigger the update on remoteMaxStreams - 2 so the frame can be processed on the next stream creation
                            if UInt64(index) == (remoteMaxStreamsForPeer - 2) {
                                // Set the new max streams limit to the number of streams the client wants to open
                                serverMetadata.connectionMetadata?.setLocalMaxStreamsBidirectional(
                                    localMaxStreamsBidirectional: UInt64(streamCount)
                                )
                            }
                        }
                    }
                    maxStreamFinished = true
                    wait(until: { maxStreamFinished }, timeout: 2.0, "QUIC max stream to be fetched")
                }
            }

            // Count the final number of streams in each direction
            if let state {
                XCTAssertEqual(state.clientHarness.upperHarnesses.count, streamCount)
                XCTAssertEqual(state.serverHarness.upperHarnesses.count, streamCount)
                for serverUpperHarness in state.serverHarness.upperHarnesses {
                    XCTAssertTrue(
                        serverUpperHarness.receivedConnected,
                        "Server input handler should have returned true"
                    )
                }
            }
        } else {
            Logger.test.debug("Test phase: Data Transfer (Datagram)")

            // Datagram case
            let datagramFlow = createNewDatagramFlow(
                identifier: identifier,
                quicOptions: clientOptions
            )
            XCTAssertNotNil(datagramFlow)
            guard let datagramFlow else { return }

            var generator: TestDataGenerator? = nil
            if let dataBlock {
                generator = TestDataGenerator(singleDataBlock: dataBlock, sendFIN: sendFIN)
            } else if blockSize > 0, blockCount > 0 {
                generator = TestDataGenerator(blockSize: blockSize, numberOfBlocks: blockCount, uniqueBits: 0)
            }

            if let generator {
                echoDatagrams(
                    dataGenerator: generator,
                    datagramFlow: datagramFlow,
                    timeout: timeout,
                    shouldBatchSends: shouldBatchSends
                )
            } else {
                XCTAssertTrue(dataBlock == nil && blockSize == 0 && blockCount == 0)
            }
        }

        if let afterData {
            afterData(self)
        }

        if validateMetrics {
            if let serverHarness = state?.serverHarness, let clientHarness = state?.clientHarness {
                var clientReports: NetworkMetrics?
                var serverReports: NetworkMetrics?
                var snapshotFinished = false
                context.async {
                    clientReports = clientHarness.getMetrics(requestedNetworkMetric: .dataTransferSnapshot)
                    serverReports = serverHarness.getMetrics(requestedNetworkMetric: .dataTransferSnapshot)
                    XCTAssertNotNil(clientReports)
                    XCTAssertNotNil(serverReports)
                    snapshotFinished = true
                }
                wait(until: { snapshotFinished }, timeout: 5.0, "QUIC connection to receive metrics")
                // Now validate the protocol establishment report
                clientReports = nil
                serverReports = nil
                var protocolEstablishmentReportFinished = false
                context.async {
                    clientReports = clientHarness.getMetrics(requestedNetworkMetric: .protocolEstablishmentReports)
                    serverReports = serverHarness.getMetrics(requestedNetworkMetric: .protocolEstablishmentReports)
                    XCTAssertNotNil(clientReports)
                    XCTAssertNotNil(serverReports)
                    protocolEstablishmentReportFinished = true
                }
                wait(until: { protocolEstablishmentReportFinished }, timeout: 5.0, "protocolEstablishmentReport")
            } else {
                XCTFail("There should be saved server and client harnesses")
            }
        }

        // If applicationError is present, act upon that here
        if let applicationError, let applicationErrorReason {
            if let serverHarness = state?.serverHarness, let clientHarness = state?.clientHarness {
                var errorFinished = false
                var networkError: NetworkError?
                serverHarness.waitForError { code in
                    guard let code else {
                        XCTAssertNotNil(code, "Error must be invoked with a valid error code")
                        errorFinished = true
                        return
                    }
                    networkError = code
                    errorFinished = true
                }
                context.async {
                    if sendApplicationCloseError {
                        clientHarness.stop(
                            error: .init(quicApplicationError: applicationError, reason: applicationErrorReason)
                        )
                    } else {
                        if let transportError = QUICTransportError(applicationError, applicationErrorReason) {
                            clientHarness.stop(error: .init(quicTransportError: transportError))
                        }
                    }
                }
                wait(until: { errorFinished }, timeout: 2.0, "eCONNRESET error")
                XCTAssertNotNil(networkError, "Application error should be set")
                // NOTE that converting to Int32 here should be safe for applicationError because these values should be lower in value
                if sendApplicationCloseError {
                    XCTAssertEqual(
                        networkError?.quicApplicationError,
                        Int64(applicationError),
                        "Server should be taken down by connection close error"
                    )
                    XCTAssertEqual(
                        UInt64(state?.serverInstance.applicationCloseError?.code ?? 0),
                        applicationError,
                        "APPLICATION_CLOSE error codes do not match"
                    )
                    XCTAssertEqual(
                        state?.serverInstance.applicationCloseError?.reason,
                        applicationErrorReason,
                        "APPLICATION_CLOSE error reasons do not match"
                    )
                } else {
                    XCTAssertEqual(
                        networkError?.quicTransportError,
                        Int64(applicationError),
                        "Server should be taken down by connection close error"
                    )
                    XCTAssertEqual(
                        UInt64(state?.serverInstance.closeError?.code ?? 0),
                        applicationError,
                        "CONNECTION_CLOSE error codes do not match"
                    )
                    XCTAssertEqual(
                        state?.serverInstance.closeError?.reason,
                        applicationErrorReason,
                        "CONNECTION_CLOSE error reasons do not match"
                    )
                }

            } else {
                XCTFail("There should be saved server input handlers")
            }
        }

        let testStreamError = (sendStreamResetError || sendStreamStopSendingError)
        if let applicationError, testStreamError {
            if let serverUpperHarness = state?.serverHarness.upperHarnesses.first,
                let clientUpperHarness = state?.clientHarness.upperHarnesses.first
            {
                // Sends error code with STOP_SENDING / RESET_STREAM
                var errorFinished = false
                var networkError: NetworkError?
                // Set up error handler before triggering the error
                let errorBlock: ((inout NetworkContext.EventContext, NetworkError?) -> Void) = { state, code in
                    guard let code,
                        let applicationErrorCode = code.quicApplicationError
                    else {
                        XCTAssertNotNil(code, "Error must be invoked with a valid error code")
                        errorFinished = true
                        return
                    }
                    networkError = code
                    XCTAssertEqual(
                        UInt64(applicationErrorCode),
                        applicationError,
                        "Application error codes do not match"
                    )

                    if let metadata: ProtocolMetadata<QUICProtocol> = serverUpperHarness.getMetadata(
                        in: &state
                    ), let errorCode = metadata.applicationError {
                        // Match the sent error in the metadata
                        XCTAssertEqual(errorCode, applicationError, "Application error codes do not match")
                    } else {
                        XCTFail("There should input handler metadata to read application error from")
                    }
                    errorFinished = true
                }
                serverUpperHarness.waitForInboundAborted(completion: errorBlock)
                serverUpperHarness.waitForOutboundAborted(completion: errorBlock)

                context.async {
                    if sendStreamResetError {
                        clientUpperHarness.abortOutbound(
                            error: .init(quicApplicationError: applicationError, reason: applicationErrorReason)
                        )
                    } else if sendStreamStopSendingError {
                        clientUpperHarness.abortInbound(
                            error: .init(quicApplicationError: applicationError, reason: applicationErrorReason)
                        )
                    }
                }
                wait(until: { errorFinished }, timeout: 4.0, "eCONNRESET error")
                XCTAssertNotNil(networkError, "Application error should be set")

                if verifyResetStreamHalfClosure {
                    XCTAssertFalse(
                        serverUpperHarness.receivedDisconnected,
                        "Server stream must not be disconnected — only the read side was reset"
                    )

                    var halfClosureFinished = false
                    let halfClosurePayload = Array("half-closure-test".utf8)
                    context.async {
                        clientUpperHarness.waitForInboundDataAvailable { state, _ in
                            let data = clientUpperHarness.read(in: &state)
                            XCTAssertEqual(
                                data,
                                halfClosurePayload,
                                "Client should receive the data written by the server"
                            )
                            halfClosureFinished = true
                        }
                        let writeResult = serverUpperHarness.write(halfClosurePayload)
                        XCTAssertTrue(writeResult, "Server should be able to write after peer's RESET_STREAM")
                    }
                    wait(until: { halfClosureFinished }, timeout: 4.0, "halfClosure")
                }
            } else {
                XCTFail("There should be saved server input handlers")
            }
        }

        if shouldMarkIdle {
            markIdle()
        }

        Logger.test.debug("Test phase: Termination")
        stop()
    }

    enum AbortKind {
        case reset
        case stopSending
    }

    /// When a STREAM frame creates a new inbound flow and an abort frame
    /// (RESET_STREAM / STOP_SENDING) targeting that same flow arrives in the
    /// same packet, the abort event is queued through the flow's upper
    /// linkage — which is still `.none` because the new-flow event hasn't been
    /// processed yet. The abort event is queued and delivered later
    ///
    /// - Parameter abortKind: `.reset` to send RESET_STREAM (causes
    ///   `inboundAborted`), `.stopSending` to send STOP_SENDING (causes
    ///   `outboundAborted`).
    func runQUICNewStreamWithImmediateAbort(
        abortKind: AbortKind,
        applicationError: UInt64 = 42,
        timeout: TimeInterval = 4.0
    ) {
        do {
            try quicHandshake()
        } catch {
            XCTFail("Handshake failed: \(error)")
            return
        }

        guard let clientStream = createNewStream(identifier: "C1") else {
            XCTFail("Failed to create client stream")
            return
        }

        var serverFlowFinished = false
        var serverAbortFinished = false
        var serverStream: StreamUpperHarness<TestStreamLinkageFamily>?

        context.async {
            self.state?.serverHarness.waitForNewFlow {
                guard let stream = self.state?.serverHarness.upperHarnesses.last else {
                    XCTFail("Server flow missing")
                    serverFlowFinished = true
                    return
                }
                serverStream = stream
                switch abortKind {
                case .reset:
                    stream.waitForInboundAborted { error in
                        XCTAssertNotNil(error, "Server should see inbound abort")
                        XCTAssertTrue(
                            stream.receivedConnected,
                            "Connected event must drain before the abort event"
                        )
                        serverAbortFinished = true
                    }
                case .stopSending:
                    stream.waitForOutboundAborted { error in
                        XCTAssertNotNil(error, "Server should see outbound abort")
                        XCTAssertTrue(
                            stream.receivedConnected,
                            "Connected event must drain before the abort event"
                        )
                        serverAbortFinished = true
                    }
                }
                serverFlowFinished = true
            }
        }

        // Send data + abort in tight succession so they coalesce into the
        // same outbound packet. The server then processes the STREAM frame
        // (creating the flow) and the abort frame (targeting that flow) in
        // one pass.
        context.async {
            _ = clientStream.write(Array("hello".utf8))
            switch abortKind {
            case .reset:
                clientStream.abortOutbound(error: .init(quicApplicationError: applicationError))
            case .stopSending:
                clientStream.abortInbound(error: .init(quicApplicationError: applicationError))
            }
        }

        wait(until: { serverFlowFinished }, timeout: timeout, "server sees new flow")
        wait(until: { serverAbortFinished }, timeout: timeout, "server sees inbound abort event")

        _ = serverStream  // silence unused-warning; harness keeps strong ref
        stop()
    }

    /// `RESET_STREAM` is the very first frame the server sees for a fresh
    /// peer-initiated bidi stream — no preceding `STREAM` frame. The server
    /// must still create the inbound flow and deliver the inbound-aborted
    /// event for the reset to be observable end-to-end.
    func runQUICResetStreamFirstFrameOnNewStream(
        applicationError: UInt64 = 42,
        timeout: TimeInterval = 4.0
    ) {
        do {
            try quicHandshake()
        } catch {
            XCTFail("Handshake failed: \(error)")
            return
        }

        guard let clientStream = createNewStream(identifier: "C1") else {
            XCTFail("Failed to create client stream")
            return
        }

        var serverFlowFinished = false
        var serverAbortFinished = false
        var serverStream: StreamUpperHarness<TestStreamLinkageFamily>?

        context.async {
            self.state?.serverHarness.waitForNewFlow {
                guard let stream = self.state?.serverHarness.upperHarnesses.last else {
                    XCTFail("Server flow missing")
                    serverFlowFinished = true
                    return
                }
                serverStream = stream
                stream.waitForInboundAborted { error in
                    XCTAssertNotNil(error, "Server should see inbound abort from RESET_STREAM")
                    XCTAssertEqual(
                        error?.quicApplicationError,
                        Int64(applicationError),
                        "Application error code should be propagated from RESET_STREAM"
                    )
                    serverAbortFinished = true
                }
                serverFlowFinished = true
            }
        }

        // Reset with no prior write so the only frame the client emits for
        // this stream id is RESET_STREAM. There is no STREAM frame to
        // stride-create the flow ahead of the reset.
        context.async {
            clientStream.abortOutbound(error: .init(quicApplicationError: applicationError))
        }

        wait(until: { serverFlowFinished }, timeout: timeout, "server sees new flow")
        wait(until: { serverAbortFinished }, timeout: timeout, "server sees inbound abort event")

        _ = serverStream  // silence unused-warning; harness keeps strong ref
        stop()
    }

    /// `STOP_SENDING` is the very first frame the server sees for a fresh
    /// peer-initiated bidi stream — no preceding `STREAM` frame. Receiving it
    /// opens the stream (RFC 9000, Section 3.5), so the server must create the
    /// inbound flow and deliver the outbound-aborted event.
    func runQUICStopSendingFirstFrameOnNewStream(
        applicationError: UInt64 = 42,
        timeout: TimeInterval = 4.0
    ) {
        do {
            try quicHandshake()
        } catch {
            XCTFail("Handshake failed: \(error)")
            return
        }

        guard let clientStream = createNewStream(identifier: "C1") else {
            XCTFail("Failed to create client stream")
            return
        }

        var serverFlowFinished = false
        var serverAbortFinished = false
        var serverStream: StreamUpperHarness<TestStreamLinkageFamily>?

        context.async {
            self.state?.serverHarness.waitForNewFlow {
                guard let stream = self.state?.serverHarness.upperHarnesses.last else {
                    XCTFail("Server flow missing")
                    serverFlowFinished = true
                    return
                }
                serverStream = stream
                stream.waitForOutboundAborted { error in
                    XCTAssertEqual(
                        error?.quicApplicationError,
                        Int64(applicationError),
                        "Application error code should be propagated from STOP_SENDING"
                    )
                    serverAbortFinished = true
                }
                serverFlowFinished = true
            }
        }

        // Stop reading with no prior write so the only frame the client emits
        // for this stream id is STOP_SENDING.
        context.async {
            clientStream.abortInbound(error: .init(quicApplicationError: applicationError))
        }

        wait(until: { serverFlowFinished }, timeout: timeout, "server sees new flow")
        wait(until: { serverAbortFinished }, timeout: timeout, "server sees outbound abort event")

        _ = serverStream  // silence unused-warning; harness keeps strong ref
        stop()
    }

    /// A frame for a peer-initiated stream above the next expected one also opens every
    /// lower-numbered stream of that type (RFC 9000, Section 3.2). Each of them is decremented
    /// from the active count when it closes, so each must be counted when it opens; otherwise the
    /// count runs low and MAX_STREAMS hands the peer more streams than the concurrency cap.
    ///
    /// With `localStreamsFirst`, the server first opens that many streams of the type itself.
    /// Those are limited by the client's MAX_STREAMS, not ours, and closing them never decrements
    /// the peer's active count, so counting them would permanently use up the peer's slots until
    /// MAX_STREAMS is never sent again.
    func runQUICImplicitlyOpenedStreamsCountAsActive(unidirectional: Bool, localStreamsFirst: Int = 0) {
        do {
            try quicHandshake()
        } catch {
            XCTFail("Handshake failed: \(error)")
            return
        }

        let streamOptions = QUICProtocol.options()
        streamOptions.isUnidirectional = unidirectional
        for index in 0..<localStreamsFirst {
            guard createNewStream(identifier: "S\(index)", quicOptions: streamOptions, serverInitiated: true) != nil
            else {
                XCTFail("Failed to create server stream \(index)")
                return
            }
        }

        // The client's third stream of the type: 8 (bidirectional) or 10 (unidirectional).
        let streamID = QUICStreamID(UInt32(unidirectional ? 10 : 8))
        onContext {
            guard let server = self.state?.serverInstance else {
                XCTFail("Server instance needs to be present to proceed")
                return
            }
            func activeInboundStreams() -> Int {
                unidirectional
                    ? server.unidirectionalStreams.activeInboundStreamsRemaining()
                    : server.bidirectionalStreams.activeInboundStreamsRemaining()
            }
            let largestOutboundStreamID =
                unidirectional
                ? server.unidirectionalStreams.largestOutboundStreamID
                : server.bidirectionalStreams.largestOutboundStreamID
            XCTAssertEqual(
                largestOutboundStreamID.map { Int($0.indexAmongSameTypeAndInitiator) + 1 } ?? 0,
                localStreamsFirst,
                "The server should have opened \(localStreamsFirst) streams of its own"
            )
            XCTAssertEqual(
                activeInboundStreams(),
                0,
                "Streams the server opened must not count against the peer's concurrency limit"
            )
            server.fromExternal { eventContext in
                let result = server.createInboundStreams(streamID: streamID, in: &eventContext)
                XCTAssertTrue(result.created, "Stream \(streamID) should be created")
            }
            XCTAssertEqual(
                activeInboundStreams(),
                3,
                "Streams opened implicitly below \(streamID) must count as active"
            )
        }

        stop()
    }

    /// The client sends a request without FIN and resets its send side. The server reads the
    /// request, and responds with data + FIN only after the client has the `RESET_STREAM` ACKed.
    ///
    /// Both streams then have one part in "resetReceived" and the other done: the client reads the
    /// response to "dataRead", the server gets its FIN ACKed to "dataReceived". Both are closed
    /// so both must see the disconnected event.
    func runQUICResetStreamBeforeResponse(
        applicationError: UInt64 = 42,
        timeout: TimeInterval = 4.0
    ) {
        do {
            try quicHandshake()
        } catch {
            XCTFail("Handshake failed: \(error)")
            return
        }

        guard let clientStream = createNewStream(identifier: "C1") else {
            XCTFail("Failed to create client stream")
            return
        }

        let request = Array("GET /foo".utf8)
        let response = Array("<b>Success</b>".utf8)
        var serverStream: StreamUpperHarness<TestStreamLinkageFamily>?
        var serverAbortFinished = false
        var clientResponse: [UInt8] = []
        var clientDisconnected = false
        var serverDisconnected = false
        var serverCloseError: NetworkError?
        var clientCloseError: NetworkError?

        context.async {
            clientStream.waitForDisconnected {
                clientDisconnected = true
            }
            clientStream.waitForError { error in
                clientCloseError = error
            }
            self.state?.serverHarness.waitForNewFlow { state in
                guard let stream = self.state?.serverHarness.upperHarnesses.last else {
                    XCTFail("Server flow missing")
                    return
                }
                XCTAssertEqual(stream.read(in: &state), request, "Server should read the request")
                stream.waitForInboundAborted { _ in
                    serverAbortFinished = true
                }
                stream.waitForDisconnected {
                    serverDisconnected = true
                }
                stream.waitForError { error in
                    serverCloseError = error
                }
                serverStream = stream
            }
            XCTAssertTrue(clientStream.write(request), "Client failed to write the request")
        }
        wait(until: { serverStream != nil }, timeout: timeout, "server sees new flow")

        context.async {
            clientStream.abortOutbound(error: .init(quicApplicationError: applicationError))
        }
        wait(until: { serverAbortFinished }, timeout: timeout, "server sees RESET_STREAM")
        // Let the server's ACK of the RESET_STREAM reach the client before the response goes out.
        self.allow(.milliseconds(100))

        #if canImport(SwiftNetwork)
        onContext {
            let client = self.state?.clientInstance
            let sendState = client?.someFlowIdentifier.flatMap { flowID in
                client?.withFlow(flowID) { $0.sendState }
            }
            XCTAssertEqual(sendState, .resetReceived, "RESET_STREAM must be ACKed before the response")
        }
        #endif

        context.async {
            clientStream.waitForInboundDataAvailable { state, _ in
                clientResponse += clientStream.read(in: &state) ?? []
            }
            let wrote = serverStream?.write(response, sendFIN: true) ?? false
            XCTAssertTrue(wrote, "Server failed to write the response")
        }
        wait(until: { clientStream.receivedFIN }, timeout: timeout, "client reads the response")
        XCTAssertEqual(clientResponse, response)

        wait(until: { clientDisconnected }, timeout: timeout, "client stream to close")
        wait(until: { serverDisconnected }, timeout: timeout, "server stream to close")
        // The server's receive side was reset by the peer, so its close must report that.
        XCTAssertEqual(serverCloseError, NetworkError.posix(ECONNRESET), "Server close should report the peer reset")
        // The client's own send side was reset, which is reported the same way whichever event closes it.
        XCTAssertEqual(clientCloseError, NetworkError.posix(ECONNRESET), "Client close should report its reset")
        Logger.test.debug("Test phase: Termination")
        stop()
    }

    /// The mirror of `runQUICResetStreamBeforeResponse`. The client sends a request with FIN, and the
    /// server resets its send side instead of responding.
    ///
    /// The client's stream has "dataReceived" on the send side and "resetReceived" on the receive side;
    /// the server's has "dataRead" and "resetReceived". Both are closed, so both must
    /// see the disconnected event.
    func runQUICResetStreamInsteadOfResponse(
        applicationError: UInt64 = 42,
        timeout: TimeInterval = 4.0
    ) {
        do {
            try quicHandshake()
        } catch {
            XCTFail("Handshake failed: \(error)")
            return
        }

        guard let clientStream = createNewStream(identifier: "C1") else {
            XCTFail("Failed to create client stream")
            return
        }

        let request = Array("GET /foo".utf8)
        var serverStream: StreamUpperHarness<TestStreamLinkageFamily>?
        var clientAbortFinished = false
        var clientDisconnected = false
        var serverDisconnected = false
        var clientCloseError: NetworkError?

        context.async {
            clientStream.waitForInboundAborted { _ in
                clientAbortFinished = true
            }
            clientStream.waitForDisconnected {
                clientDisconnected = true
            }
            clientStream.waitForError { error in
                clientCloseError = error
            }
            self.state?.serverHarness.waitForNewFlow { state in
                guard let stream = self.state?.serverHarness.upperHarnesses.last else {
                    XCTFail("Server flow missing")
                    return
                }
                XCTAssertEqual(stream.read(in: &state), request, "Server should read the request")
                stream.waitForDisconnected {
                    serverDisconnected = true
                }
                serverStream = stream
            }
            XCTAssertTrue(clientStream.write(request, sendFIN: true), "Client failed to write the request")
        }
        wait(until: { serverStream != nil }, timeout: timeout, "server sees new flow")

        context.async {
            serverStream?.abortOutbound(error: .init(quicApplicationError: applicationError))
        }
        wait(until: { clientAbortFinished }, timeout: timeout, "client sees RESET_STREAM")

        wait(until: { clientDisconnected }, timeout: timeout, "client stream to close")
        wait(until: { serverDisconnected }, timeout: timeout, "server stream to close")
        // The client's receive side was reset by the peer, so its close must report that.
        XCTAssertEqual(clientCloseError, NetworkError.posix(ECONNRESET), "Client close should report the peer reset")
        Logger.test.debug("Test phase: Termination")
        stop()
    }

    /// Both sides reset their send side. The client's `RESET_STREAM` is ACKed before the server resets
    /// its own, so the client's send side is "resetReceived" when the peer's reset arrives.
    ///
    /// Both directions of both streams are then reset, so both streams are closed and must see the
    /// disconnected event.
    func runQUICResetStreamFromBothSides(
        applicationError: UInt64 = 42,
        timeout: TimeInterval = 4.0
    ) {
        do {
            try quicHandshake()
        } catch {
            XCTFail("Handshake failed: \(error)")
            return
        }

        guard let clientStream = createNewStream(identifier: "C1") else {
            XCTFail("Failed to create client stream")
            return
        }

        let request = Array("GET /foo".utf8)
        var serverStream: StreamUpperHarness<TestStreamLinkageFamily>?
        var serverAbortFinished = false
        var clientAbortFinished = false
        var clientDisconnected = false
        var serverDisconnected = false
        var clientCloseError: NetworkError?
        var serverCloseError: NetworkError?

        context.async {
            clientStream.waitForInboundAborted { _ in
                clientAbortFinished = true
            }
            clientStream.waitForDisconnected {
                clientDisconnected = true
            }
            clientStream.waitForError { error in
                clientCloseError = error
            }
            self.state?.serverHarness.waitForNewFlow { state in
                guard let stream = self.state?.serverHarness.upperHarnesses.last else {
                    XCTFail("Server flow missing")
                    return
                }
                XCTAssertEqual(stream.read(in: &state), request, "Server should read the request")
                stream.waitForInboundAborted { _ in
                    serverAbortFinished = true
                }
                stream.waitForDisconnected {
                    serverDisconnected = true
                }
                stream.waitForError { error in
                    serverCloseError = error
                }
                serverStream = stream
            }
            XCTAssertTrue(clientStream.write(request), "Client failed to write the request")
        }
        wait(until: { serverStream != nil }, timeout: timeout, "server sees new flow")

        context.async {
            clientStream.abortOutbound(error: .init(quicApplicationError: applicationError))
        }
        wait(until: { serverAbortFinished }, timeout: timeout, "server sees RESET_STREAM")
        // Let the server's ACK of the RESET_STREAM reach the client before the server resets.
        self.allow(.milliseconds(100))

        #if canImport(SwiftNetwork)
        onContext {
            let client = self.state?.clientInstance
            let sendState = client?.someFlowIdentifier.flatMap { flowID in
                client?.withFlow(flowID) { $0.sendState }
            }
            XCTAssertEqual(sendState, .resetReceived, "RESET_STREAM must be ACKed before the peer resets")
        }
        #endif

        context.async {
            serverStream?.abortOutbound(error: .init(quicApplicationError: applicationError))
        }
        wait(until: { clientAbortFinished }, timeout: timeout, "client sees RESET_STREAM")

        wait(until: { clientDisconnected }, timeout: timeout, "client stream to close")
        wait(until: { serverDisconnected }, timeout: timeout, "server stream to close")
        XCTAssertEqual(clientCloseError, NetworkError.posix(ECONNRESET), "Client close should report the reset")
        XCTAssertEqual(serverCloseError, NetworkError.posix(ECONNRESET), "Server close should report the reset")
        Logger.test.debug("Test phase: Termination")
        stop()
    }

    /// Closes a stream that still has unread inbound bytes using `stop()`, which
    /// tears down both directions at once and so emits a `RESET_STREAM`.
    ///
    /// When the peer ACKs that `RESET_STREAM`, the ACK walk closes the stream, and
    /// closing a stream flushes frames. That flush re-enters `sendFrames()` while
    /// `recovery` is still exclusively borrowed for ACK processing, which traps
    /// under Swift's exclusivity enforcement. The trap fires on the ACK, well
    /// after `stop()` has returned, so this waits for the round trip to complete.
    ///
    /// - Parameter readBeforeStop: When `true`, drain the bytes first. The trap
    ///   does not depend on unread data, so both variants must survive.
    func runQUICStopStreamAfterPeerWrite(
        readBeforeStop: Bool = false,
        payloadSize: Int = 4000,
        timeout: TimeInterval = 5.0
    ) {
        do {
            try quicHandshake(timeout: timeout)
        } catch {
            XCTFail("Handshake failed: \(error)")
            return
        }

        guard let clientStream = createNewStream(identifier: "C1") else {
            XCTFail("Failed to create client stream")
            return
        }

        var serverFlowFinished = false
        var serverStream: StreamUpperHarness<TestStreamLinkageFamily>?
        context.async {
            self.state?.serverHarness.waitForNewFlow {
                serverStream = self.state?.serverHarness.upperHarnesses.last
                serverFlowFinished = true
            }
        }
        context.async {
            let wrote = clientStream.write([UInt8](repeating: 0x41, count: payloadSize))
            XCTAssertTrue(wrote, "Client failed to write payload")
        }
        wait(until: { serverFlowFinished }, timeout: timeout, "server sees new flow")
        XCTAssertNotNil(serverStream, "Server flow missing")

        var stopFinished = false
        context.async {
            if readBeforeStop {
                while serverStream?.read() != nil {}
            }
            // Tears down both directions, so a RESET_STREAM goes out.
            serverStream?.stop()
            stopFinished = true
        }
        wait(until: { stopFinished }, timeout: timeout, "server stops the stream")

        // The trap happens when the ACK for the RESET_STREAM comes back, so give
        // the round trip time to land before checking the connection is alive.
        self.allow(.seconds(1))

        // Reaching this point at all means the ACK was processed without trapping.
        // Confirm both endpoints are still usable rather than wedged.
        var stateFinished = false
        context.async {
            if let server = self.state?.serverInstance {
                XCTAssertNil(
                    server.closeError,
                    "Server connection should not have closed with an error"
                )
            } else {
                XCTFail("Server connection missing")
            }
            if let client = self.state?.clientInstance {
                XCTAssertNil(
                    client.closeError,
                    "Client connection should not have closed with an error"
                )
            } else {
                XCTFail("Client connection missing")
            }
            stateFinished = true
        }
        wait(until: { stateFinished }, timeout: timeout, "connections still healthy")

        // A fresh stream must still work end to end, proving the deferred frame
        // flush after ACK processing was not simply dropped.
        guard let followUpStream = createNewStream(identifier: "C2") else {
            XCTFail("Could not open a stream after stopping the first one")
            return
        }
        let followUpPayload = Array("after-stop".utf8)
        var followUpFinished = false
        context.async {
            self.state?.serverHarness.waitForNewFlow { eventContext in
                guard let stream = self.state?.serverHarness.upperHarnesses.last else {
                    XCTFail("Follow-up server flow missing")
                    followUpFinished = true
                    return
                }
                XCTAssertEqual(
                    stream.read(in: &eventContext),
                    followUpPayload,
                    "Follow-up stream should deliver its payload intact"
                )
                followUpFinished = true
            }
        }
        context.async {
            let wrote = followUpStream.write(followUpPayload)
            XCTAssertTrue(wrote, "Failed to write on the follow-up stream")
        }
        wait(until: { followUpFinished }, timeout: timeout, "follow-up stream delivers data")

        Logger.test.debug("Test phase: Termination")
        stop()
    }

    /// Repeatedly opens a stream, has the peer send `chunkSize` bytes on it, and
    /// then aborts both directions from the receiving side *without ever reading
    /// the inbound bytes*.
    ///
    /// Every one of those dropped bytes consumed connection-level flow control
    /// credit. If that credit is not returned, the connection-level receive
    /// window is permanently consumed and, after enough rounds, the peer can no
    /// longer send anything at all — the connection stalls even though both
    /// endpoints are healthy and no stream limit has been reached.
    ///
    /// The server advertises a deliberately small initial `MAX_DATA` (and a
    /// generous stream limit) so that connection-level flow control, rather than
    /// the concurrent-stream cap, is what runs out first.
    ///
    /// - Parameter readBeforeAbort: When `true`, the receiving side drains the
    ///   bytes before aborting. That is the control case: credit is returned via
    ///   the normal read path, and the loop must not stall. When `false`, the
    ///   bytes are dropped unread, which is the case under test.
    func runQUICDropUnreadInboundBytesLoop(
        rounds: Int = 20,
        chunkSize: Int = 4000,
        initialMaxData: UInt64 = 40_000,
        readBeforeAbort: Bool = false,
        timeout: TimeInterval = 4.0
    ) {
        let serverOptions = QUICProtocol.options()
        serverOptions.modifyConnectionOptions { $0.initialMaxData = initialMaxData }
        serverOptions.modifyConnectionOptions { $0.initialMaxStreamDataBidirectionalRemote = initialMaxData }
        serverOptions.modifyConnectionOptions { $0.initialMaxStreamDataBidirectionalLocal = initialMaxData }
        // Keep the stream limits well clear of `rounds` so that a stall can only
        // be caused by connection-level flow control.
        serverOptions.modifyConnectionOptions { $0.initialMaxStreamsBidirectional = UInt64(rounds * 2 + 10) }
        serverOptions.modifyConnectionOptions { $0.maximumConcurrentBidirectionalStreams = rounds * 2 + 10 }

        do {
            try quicHandshake(timeout: timeout, serverOptions: serverOptions)
        } catch {
            XCTFail("Handshake failed: \(error)")
            return
        }

        // Total bytes dropped must exceed the advertised window several times
        // over, so a missing credit update is guaranteed to exhaust it.
        XCTAssertGreaterThan(
            UInt64(rounds * chunkSize),
            initialMaxData,
            "Test must send more than the initial window to exercise credit return"
        )

        for round in 0..<rounds {
            guard let clientStream = createNewStream(identifier: "C\(round)") else {
                XCTFail(
                    "Stalled at round \(round): could not open a stream. Connection-level "
                        + "credit for dropped inbound bytes was never returned."
                )
                return
            }

            var serverFlowFinished = false
            var serverStream: StreamUpperHarness<TestStreamLinkageFamily>?
            context.async {
                self.state?.serverHarness.waitForNewFlow {
                    serverStream = self.state?.serverHarness.upperHarnesses.last
                    serverFlowFinished = true
                }
            }
            context.async {
                let wrote = clientStream.write([UInt8](repeating: 0x41, count: chunkSize))
                XCTAssertTrue(wrote, "Client failed to write on round \(round)")
            }

            // A stalled connection shows up here: the bytes never arrive because
            // the client has no send credit left. `reached` rather than `wait(until:)`: the failure
            // path below collects diagnostics that explain the stall.
            guard self.reached({ serverFlowFinished }, within: timeout) else {
                #if canImport(SwiftNetwork)
                var diagnostics = ""
                var diagnosticsFinished = false
                context.async {
                    if let client = self.state?.clientInstance, let server = self.state?.serverInstance {
                        let sendWindow =
                            Int64(client.flowControlState.outboundMaxData) - Int64(client.sendOffset)
                        diagnostics =
                            "client sent \(client.sendOffset) of \(client.flowControlState.outboundMaxData) "
                            + "allowed (remaining send window \(sendWindow)); server advertised MAX_DATA "
                            + "\(server.flowControlState.inboundMaxData) with largest received offset "
                            + "\(server.lastReceivedOffset)"
                    }
                    diagnosticsFinished = true
                }
                wait(until: { diagnosticsFinished }, timeout: timeout, "collect stall state")
                #else
                let diagnostics = "flow control state unavailable"
                #endif

                XCTFail(
                    "Connection stalled at round \(round) after dropping \(round * chunkSize) unread "
                        + "inbound bytes: \(diagnostics). Flow control credit for inbound bytes that the "
                        + "application never read was not returned to the peer."
                )
                return
            }

            var abortFinished = false
            context.async {
                if readBeforeAbort {
                    // Control case: consume the bytes through the normal read
                    // path, which is what returns credit today.
                    while serverStream?.read() != nil {}
                }
                // Abort both directions so the stream is fully torn down and its
                // slot released, leaving flow control as the only limit.
                serverStream?.abortInbound(error: .init(quicApplicationError: 7))
                serverStream?.abortOutbound(error: .init(quicApplicationError: 7))
                abortFinished = true
            }
            wait(until: { abortFinished }, timeout: timeout, "abort \(round)")

            // Let the STOP_SENDING / RESET_STREAM exchange settle so the credit
            // update, if any, reaches the client before the next round.
            self.allow(.milliseconds(150))

            var checkFinished = false
            context.async {
                if let server = self.state?.serverInstance {
                    XCTAssertNil(
                        server.closeError,
                        "Server closed the connection on round \(round) instead of crediting "
                            + "the dropped inbound bytes"
                    )
                }
                checkFinished = true
            }
            wait(until: { checkFinished }, timeout: timeout, "check \(round)")
        }

        // Having completed every round, confirm the peer still has room to send:
        // the credit for all the dropped bytes was genuinely returned.
        #if canImport(SwiftNetwork)
        var finalFinished = false
        context.async {
            if let client = self.state?.clientInstance {
                let totalDropped = UInt64(rounds * chunkSize)
                XCTAssertGreaterThan(
                    client.flowControlState.outboundMaxData,
                    totalDropped,
                    "After dropping \(totalDropped) unread bytes, the peer's send limit must have "
                        + "advanced beyond them, otherwise the dropped bytes permanently consumed "
                        + "connection flow control credit"
                )
            } else {
                XCTFail("Client connection missing; cannot verify returned credit")
            }
            finalFinished = true
        }
        wait(until: { finalFinished }, timeout: timeout, "final credit check")
        #endif

        Logger.test.debug("Test phase: Termination")
        stop()
    }

    #if canImport(SwiftNetwork)
    /// Sends `totalBytes` from a client stream in `chunkSize` writes, one per `interval`, as an
    /// application that produces data at its own pace does.
    ///
    /// The interval must be long enough that acknowledgments keep up, since otherwise the
    /// congestion window fills and the queue grows. With the queue kept to about one chunk however
    /// much has been sent, its length says nothing about the size of the transfer. Returns the
    /// maximum segment size the client's path started and ended with, or `nil` if the transfer
    /// did not complete.
    ///
    /// With `startingSizeIsPathMaximum`, path MTU discovery is told that the path allows no more
    /// than the starting size, which ends its first search. It then searches again only when its
    /// timer fires, every `pmtudUpdateInterval`. With `idleTime`, the connection sits idle that
    /// long after the transfer, so the timer fires with nothing to send.
    func runPacedTransfer(
        totalBytes: Int,
        chunkSize: Int,
        interval: NetworkDuration,
        startingSizeIsPathMaximum: Bool = false,
        pmtudUpdateInterval: NetworkDuration? = nil,
        idleTime: NetworkDuration = .zero,
        timeout: TimeInterval = 30.0
    ) -> (initial: Int, final: Int)? {
        // The client starts at the minimum packet size on a path that allows more, so only path
        // MTU discovery can raise it.
        do {
            if startingSizeIsPathMaximum {
                let clientOptions = QUICProtocol.options()
                clientOptions.connectionOptions.initialPacketSize = 1252
                clientOptions.connectionOptions.pmtudUpdateInterval = pmtudUpdateInterval
                try quicHandshake(clientOptions: clientOptions)
            } else {
                try quicHandshake(clientMTU: 1200, clientInterfaceMTU: 1500)
            }
        } catch {
            XCTFail("Handshake failed: \(error)")
            return nil
        }

        guard let clientStream = createNewStream(identifier: "C1"), let clientConnection = state?.clientInstance else {
            XCTFail("Failed to create client stream")
            return nil
        }

        var initialMaximumSegmentSize = 0
        onContext {
            initialMaximumSegmentSize = clientConnection.withCurrentPath { (path: inout QUICPath) in path.mss } ?? 0
        }

        if startingSizeIsPathMaximum {
            onContext {
                clientConnection.fromExternal { eventContext in
                    guard let currentPathID = clientConnection.currentPathID,
                        clientConnection.withPathWorkFromRecovery(
                            currentPathID,
                            { (path: inout QUICPath) in
                                path.withPMTUDState { (state: inout PMTUDState, path: inout QUICPath) in
                                    state.packetTooBigReceived(
                                        on: &path,
                                        nextMTU: state.currentPathMTU,
                                        in: &eventContext
                                    )
                                }
                            }
                        ) != nil
                    else {
                        XCTFail("Client path missing")
                        return
                    }
                }
            }
        }

        var bytesReceived = 0
        var serverReadHandler: ((inout NetworkContext.EventContext, Bool) -> Void)?
        defer { serverReadHandler = nil }
        context.async {
            self.state?.serverHarness.waitForNewFlow { eventContext in
                guard let serverStream = self.state?.serverHarness.upperHarnesses.last else {
                    XCTFail("Server flow missing")
                    return
                }
                serverReadHandler = { eventContext, _ in
                    while true {
                        let bytesRead = serverStream.readAndDrop(in: &eventContext)
                        if bytesRead == 0 {
                            break
                        }
                        bytesReceived += bytesRead
                    }
                    serverStream.waitForInboundDataAvailable(in: &eventContext) { eventContext, available in
                        serverReadHandler?(&eventContext, available)
                    }
                }
                serverReadHandler?(&eventContext, true)
            }
        }

        var bytesWritten = 0
        var pacingTimers: [TimerReference] = []
        var writeNextChunk: (() -> Void)?
        defer { writeNextChunk = nil }
        writeNextChunk = {
            let length = min(chunkSize, totalBytes - bytesWritten)
            XCTAssertTrue(
                clientStream.write(
                    [UInt8](repeating: 0x5a, count: length),
                    sendFIN: bytesWritten + length == totalBytes
                )
            )
            bytesWritten += length
            if bytesWritten < totalBytes {
                pacingTimers.append(self.context.scheduleTimer(duration: interval) { writeNextChunk?() })
            }
        }
        context.async {
            writeNextChunk?()
        }

        wait(until: { bytesReceived == totalBytes }, timeout: timeout, "the server to receive every byte")

        if idleTime > .zero {
            var idleElapsed = false
            context.async {
                pacingTimers.append(self.context.scheduleTimer(duration: idleTime) { idleElapsed = true })
            }
            wait(until: { idleElapsed }, timeout: timeout, "the connection to sit idle")
        }

        var finalMaximumSegmentSize = 0
        onContext {
            finalMaximumSegmentSize = clientConnection.withCurrentPath { (path: inout QUICPath) in path.mss } ?? 0
        }
        stop()
        return (initialMaximumSegmentSize, finalMaximumSegmentSize)
    }
    #endif

    /// A clean close of a send side that never wrote any data must be encoded as a
    /// zero-length `STREAM` frame with the FIN bit set (RFC 9000 §3.1 / §19.8), not
    /// a `RESET_STREAM`.
    ///
    /// Reproduces the asymmetric scenario: the client opens a bidi stream and sends
    /// `"ping"` + FIN — its send side went `.ready → .send`. The server reads
    /// `"ping"` then closes the stream having never written, so its send side is still
    /// `.ready` and the close is clean (`outboundApplicationError == nil`).
    /// The client's receive side must reach a clean end-of-stream.
    func runEmptyFinCleanCloseSendsFinNotReset(timeout: TimeInterval = 4.0) {
        do {
            try quicHandshake()
        } catch {
            XCTFail("Handshake failed: \(error)")
            return
        }

        guard let clientStream = createNewStream(identifier: "C1") else {
            XCTFail("Failed to create client stream")
            return
        }

        var serverFlowFinished = false
        var serverClosedFinished = false
        // The client must observe a clean end-of-stream.
        var clientClosedFinished = false

        var serverStream: StreamUpperHarness<TestStreamLinkageFamily>?
        var clientResetError: String?

        // The client's receive side must reach a clean end-of-stream.
        clientStream.waitForInboundAborted { error in
            clientResetError = error?.description ?? "no error"
        }
        clientStream.waitForDisconnected {
            clientClosedFinished = true
        }

        // Client drains its receive side so the server's FIN is consumed and the
        // stream can reach a clean close.
        var clientReadHandler: ((inout NetworkContext.EventContext, Bool) -> Void)? = nil
        defer { clientReadHandler = nil }
        clientReadHandler = { state, _ in
            while clientStream.read(in: &state) != nil {}
            clientStream.waitForInboundDataAvailable(in: &state) { state, available in
                clientReadHandler?(&state, available)
            }
        }

        context.async {
            self.state?.serverHarness.waitForNewFlow { state in
                guard let stream = self.state?.serverHarness.upperHarnesses.last else {
                    XCTFail("Server flow missing")
                    serverFlowFinished = true
                    return
                }
                serverStream = stream
                serverFlowFinished = true

                // Read the client's "ping" (present as of the new-flow event), then
                // close the stream having never written. The send side is still
                // `.ready`, so this clean close (no application error) must emit a
                // zero-length STREAM+FIN, not RESET_STREAM.
                while stream.read(in: &state) != nil {}
                stream.stop(in: &state)
                serverClosedFinished = true
            }
        }

        // Open the stream with a real payload + FIN so the server learns the flow.
        context.async {
            let wrote = clientStream.write(Array("ping".utf8), sendFIN: true)
            XCTAssertTrue(wrote, "Client failed to write ping")
            clientStream.fromExternal { eventContext in
                clientReadHandler?(&eventContext, true)
            }
        }

        wait(until: { serverFlowFinished }, timeout: timeout, "server sees new flow")
        wait(until: { serverClosedFinished }, timeout: timeout, "serverClosed")
        // Negative assertion: no abort may arrive while time passes.
        self.allow(.milliseconds(500))
        XCTAssertNil(
            clientResetError,
            "Client received RESET_STREAM(\(clientResetError ?? "")) instead of a clean FIN — a clean close "
                + "of a send side that never wrote must be a zero-length STREAM+FIN (RFC 9000 §3.1 / §19.8)."
        )
        // And confirm that the client saw the FIN.
        wait(until: { clientClosedFinished }, timeout: timeout, "client observes clean close")

        #if canImport(SwiftNetwork)
        // The server's send side must have finished via FIN, i.e. the state should be
        // in .dataSent, or .dataReceived.
        if let serverConnection = state?.serverInstance,
            let serverFlowID = serverConnection.someFlowIdentifier,
            let serverSendState = serverConnection.withFlow(serverFlowID, { $0.sendState })
        {
            XCTAssertTrue(
                serverSendState == .dataSent || serverSendState == .dataReceived,
                "Server send side must reach a clean FIN terminal state, got \(serverSendState)"
            )
        } else {
            XCTFail("Server stream flow missing; cannot verify send state")
        }
        #endif

        _ = serverStream  // silence unused-warning; harness keeps strong ref
        stop()
    }

    /// A stream created on a connection that is already up must report a bounded room before the
    /// application writes anything; otherwise the room stays unbounded until a write queues data.
    func runOutboundRoomIsBoundedBeforeDataQueued() {
        do {
            try quicHandshake()
        } catch {
            XCTFail("Handshake failed: \(error)")
            return
        }

        guard let clientStream = createNewStream(identifier: "C1") else {
            XCTFail("Failed to create client stream")
            return
        }

        var roomWithNothingQueued: Int?
        onContext {
            do {
                roomWithNothingQueued = try clientStream.invokeGetOutboundStreamDataRoomAvailable()
            } catch {
                XCTFail("Reading the room failed: \(error)")
            }
        }

        XCTAssertNotNil(roomWithNothingQueued)
        if let room = roomWithNothingQueued {
            XCTAssertGreaterThan(room, 0, "A stream with nothing queued must have room to write")
            XCTAssertLessThan(
                room,
                Int.max,
                "The room must be computed before any write queues data; Int.max means it was not"
            )
        }
        stop()
    }

    /// Fills the connection's send queue from one stream, then checks the room of other streams.
    ///
    /// A stream with little or nothing queued of its own has nothing whose sending would reopen a
    /// zero room. It must keep room to write, whether it already existed or is opened afterwards;
    /// otherwise it can never send.
    func runOutboundRoomOfStreamWithNothingQueuedIgnoresOtherStreams(
        chunkCount: Int = 4,
        chunkSize: Int = 16 * 1024
    ) {
        do {
            try quicHandshake()
        } catch {
            XCTFail("Handshake failed: \(error)")
            return
        }

        guard let busyStream = createNewStream(identifier: "C1"),
            let quietStream = createNewStream(identifier: "C2")
        else {
            XCTFail("Failed to create client streams")
            return
        }

        var busyStreamRoom: Int?
        var quietStreamRoomAfterWriting: Int?
        #if canImport(SwiftNetwork)
        var filledPendingBytes: UInt64?
        #endif
        onContext {
            for _ in 0..<chunkCount {
                XCTAssertTrue(busyStream.write([UInt8](repeating: 0x5a, count: chunkSize)))
            }
            // `flowControlState` is internal to the package. The internal Network build only sees
            // the SPI surface, so it cannot read the connection's queue directly and falls back to
            // the busy stream's own room below.
            #if canImport(SwiftNetwork)
            filledPendingBytes = self.state?.clientInstance.flowControlState.pendingOutboundBytesToSend
            #endif
            do {
                busyStreamRoom = try busyStream.invokeGetOutboundStreamDataRoomAvailable()
                XCTAssertTrue(quietStream.write([UInt8](repeating: 0x5a, count: 100)))
                quietStreamRoomAfterWriting = try quietStream.invokeGetOutboundStreamDataRoomAvailable()
            } catch {
                XCTFail("Reading the room failed: \(error)")
            }
        }

        XCTAssertEqual(busyStreamRoom, 0, "The stream that filled the connection's queue must report no room")
        XCTAssertGreaterThan(
            quietStreamRoomAfterWriting ?? 0,
            0,
            "A stream with only a little queued must have room even when other streams fill the connection's queue"
        )

        // The peer ACKs immediately, so between turns the queued data goes out and the
        // congestion window grows. Fill the queue again in the turn that opens the later stream,
        // so that its room is set while the queue is as full as it was.
        #if canImport(SwiftNetwork)
        var pendingBytesWhenLaterStreamOpened: UInt64?
        let refillQueue = {
            guard let connection = self.state?.clientInstance, let filledPendingBytes else {
                XCTFail("Client instance needs to be present to proceed")
                return
            }
            var refills = 0
            while connection.flowControlState.pendingOutboundBytesToSend < filledPendingBytes
                && refills < 16 * chunkCount
            {
                XCTAssertTrue(busyStream.write([UInt8](repeating: 0x5a, count: chunkSize)))
                refills += 1
            }
            pendingBytesWhenLaterStreamOpened = connection.flowControlState.pendingOutboundBytesToSend
        }
        #else
        var busyStreamRoomWhenLaterStreamOpened: Int?
        let refillQueue = {
            var refills = 0
            while ((try? busyStream.invokeGetOutboundStreamDataRoomAvailable()) ?? 0) > 0
                && refills < 16 * chunkCount
            {
                XCTAssertTrue(busyStream.write([UInt8](repeating: 0x5a, count: chunkSize)))
                refills += 1
            }
            do {
                busyStreamRoomWhenLaterStreamOpened = try busyStream.invokeGetOutboundStreamDataRoomAvailable()
            } catch {
                XCTFail("Reading the room failed: \(error)")
            }
        }
        #endif
        guard let laterStream = createNewStream(identifier: "C3", beforeOpening: refillQueue) else {
            XCTFail("Failed to create a stream while the connection's queue is full")
            return
        }
        #if canImport(SwiftNetwork)
        XCTAssertGreaterThanOrEqual(
            pendingBytesWhenLaterStreamOpened ?? 0,
            filledPendingBytes ?? UInt64.max,
            "The connection's queue must be full when the later stream opens"
        )
        #else
        XCTAssertEqual(
            busyStreamRoomWhenLaterStreamOpened,
            0,
            "The stream serving the connection's queue must still have no room when the later stream opens"
        )
        #endif
        var laterStreamRoom: Int?
        onContext {
            do {
                laterStreamRoom = try laterStream.invokeGetOutboundStreamDataRoomAvailable()
            } catch {
                XCTFail("Reading the room failed: \(error)")
            }
        }
        XCTAssertGreaterThan(
            laterStreamRoom ?? 0,
            0,
            "A stream opened while other streams fill the connection's queue must have room to write"
        )
        stop()
    }

    /// Fills the connection's send queue from one stream while another has a little queued of its
    /// own, then waits for the second stream's writer to be told it has room again.
    ///
    /// The second stream has no room because the connection is full, not because of its own queue,
    /// so its writer must be woken when the room returns to the connection, whichever stream's
    /// bytes were sent.
    func runOutboundRoomReturnsToStreamWaitingBehindOtherStreams(
        unidirectional: Bool = false,
        chunkCount: Int = 4,
        chunkSize: Int = 16 * 1024,
        timeout: TimeInterval = 5.0
    ) {
        let clientOptions = QUICProtocol.options()
        let serverOptions = QUICProtocol.options()
        if unidirectional {
            clientOptions.isUnidirectional = true
            serverOptions.isUnidirectional = true
        }
        do {
            try quicHandshake(clientOptions: clientOptions, serverOptions: serverOptions)
        } catch {
            XCTFail("Handshake failed: \(error)")
            return
        }

        guard let busyStream = createNewStream(identifier: "C1", quicOptions: clientOptions),
            let waitingStream = createNewStream(identifier: "C2", quicOptions: clientOptions)
        else {
            XCTFail("Failed to create client streams")
            return
        }

        var dataQueued = false
        var roomReturned = false
        var waitingStreamRoom: Int?
        context.async {
            for _ in 0..<chunkCount {
                XCTAssertTrue(busyStream.write([UInt8](repeating: 0x5a, count: chunkSize)))
            }
            // More than a packet, so the stream does not get the packet's worth a stream with
            // nothing queued is left.
            XCTAssertTrue(waitingStream.write([UInt8](repeating: 0x5a, count: 4000)))
            do {
                waitingStreamRoom = try waitingStream.invokeGetOutboundStreamDataRoomAvailable()
            } catch {
                XCTFail("Reading the room failed: \(error)")
            }
            // Room announcements from the writes above are not the one this test waits for.
            waitingStream.discardPendingOutboundRoomAvailable()
            waitingStream.fromExternal { eventContext in
                waitingStream.waitForOutboundRoomAvailable(in: &eventContext) { _ in
                    roomReturned = true
                }
            }
            dataQueued = true
        }

        wait(until: { dataQueued }, timeout: timeout, "the data to be queued and the room read")
        XCTAssertEqual(
            waitingStreamRoom,
            0,
            "A stream with a packet queued must have no room while other streams fill the connection"
        )
        if waitingStreamRoom == 0 {
            wait(until: { roomReturned }, timeout: timeout, "the waiting stream's room to be announced")
        }
        stop()
    }

    /// Queues more data on a stream in one turn than the connection can send, then checks what the
    /// stream tells the application about its room for more.
    ///
    /// No acknowledgment can arrive within the turn, so all but the first congestion window of
    /// data is still waiting when the room is read. The stream must report no room then, and must
    /// announce room again once acknowledgments let the waiting data go out.
    func runOutboundRoomFollowsQueuedData(
        chunkCount: Int = 4,
        chunkSize: Int = 16 * 1024,
        timeout: TimeInterval = 5.0
    ) {
        do {
            try quicHandshake()
        } catch {
            XCTFail("Handshake failed: \(error)")
            return
        }

        guard let clientStream = createNewStream(identifier: "C1") else {
            XCTFail("Failed to create client stream")
            return
        }

        var dataQueued = false
        var roomReopened = false
        var roomWithDataWaiting: Int?

        context.async {
            for _ in 0..<chunkCount {
                XCTAssertTrue(clientStream.write([UInt8](repeating: 0x5a, count: chunkSize)))
            }
            do {
                roomWithDataWaiting = try clientStream.invokeGetOutboundStreamDataRoomAvailable()
            } catch {
                XCTFail("Reading the room failed: \(error)")
            }
            // Room announcements from the writes above are not the one this test waits for.
            clientStream.discardPendingOutboundRoomAvailable()
            clientStream.fromExternal { eventContext in
                clientStream.waitForOutboundRoomAvailable(in: &eventContext) { _ in
                    roomReopened = true
                }
            }
            dataQueued = true
        }

        wait(until: { dataQueued }, timeout: timeout, "the data to be queued and the room read")
        XCTAssertEqual(
            roomWithDataWaiting,
            0,
            "A stream with more data waiting than the connection can send must report no room for more"
        )
        if roomWithDataWaiting == 0 {
            wait(until: { roomReopened }, timeout: timeout, "the room to be announced again")
        }
        stop()
    }

    #if canImport(SwiftNetwork)
    /// A send started by loss recovery builds packets without an event context to hand the
    /// application. When it reopens a stream's room for more data, the announcement has to reach
    /// the application once the send completes; nothing else is guaranteed to run afterwards.
    func runRecoverySendAnnouncesReopenedRoom(timeout: TimeInterval = 5.0) {
        do {
            try quicHandshake()
        } catch {
            XCTFail("Handshake failed: \(error)")
            return
        }

        guard let clientStream = createNewStream(identifier: "C1"), let clientConnection = state?.clientInstance else {
            XCTFail("Failed to create client stream")
            return
        }

        var attempted = false
        var prerequisitesMet = false
        var announced = false

        context.async {
            clientConnection.fromExternal { eventContext in
                defer { attempted = true }
                guard let flowID = clientConnection.someFlowIdentifier,
                    let currentPathID = clientConnection.currentPathID,
                    clientConnection.hasPath(currentPathID)
                else {
                    return
                }
                prerequisitesMet = true

                clientStream.discardPendingOutboundRoomAvailable()

                clientStream.waitForOutboundRoomAvailable(in: &eventContext) { _ in
                    announced = true
                }

                // Queue the announcement the way packet building does when space reopens, so the
                // recovery send has an event to deliver.
                _ = clientConnection.withFlow(flowID) { (flow: inout QUICStreamInstance) in
                    clientConnection.queueOutboundRoomAvailableEvent(for: &flow)
                }

                var discardInitialRecoveryState = false
                _ = clientConnection.withPathWorkFromRecovery(currentPathID) { (path: inout QUICPath) in
                    clientConnection.sendFramesFromRecovery(
                        on: &path,
                        discardInitialRecoveryState: &discardInitialRecoveryState,
                        in: &eventContext
                    )
                }
            }
        }

        // Without a stream flow and path there is nothing to announce, so stop waiting once the
        // attempt has been made; otherwise a missing announcement shows up as the timeout.
        wait(until: { announced || (attempted && !prerequisitesMet) }, timeout: timeout, "the room announcement")

        XCTAssertTrue(prerequisitesMet, "The client connection has no stream flow or path to send on")
        XCTAssertTrue(announced, "The recovery send did not deliver the queued room-available event")

        stop()
    }

    /// A probe, a send that ignores the congestion window (a PTO, a keepalive, a forced retransmit),
    /// must send at most two packets even when much more is queued; otherwise each expiry puts a full
    /// burst of bytes in flight that nothing will acknowledge.
    ///
    /// Returns the number of packets the probe sent, or `nil` if the test could not set up a probe.
    func runProbeSendWithQueuedData(queuedByteCount: Int = 200_000, timeout: TimeInterval = 5.0) -> Int? {
        do {
            try quicHandshake()
        } catch {
            XCTFail("Handshake failed: \(error)")
            return nil
        }

        guard let clientStream = createNewStream(identifier: "C1"), let clientConnection = state?.clientInstance else {
            XCTFail("Failed to create client stream")
            return nil
        }

        var attempted = false
        var probePacketCount: Int?

        context.async {
            clientStream.fromExternal { eventContext in
                defer { attempted = true }

                // Everything is queued and sent inside one event context, so the peer cannot acknowledge
                // anything before the probe goes out.
                let queued = clientStream.write(
                    [UInt8](repeating: 0xAB, count: queuedByteCount),
                    sendFIN: false,
                    in: &eventContext
                )
                XCTAssertTrue(queued, "Failed to queue data on the client stream")

                // Sending stops at the congestion window, so what remains queued is what a probe can burst.
                XCTAssertTrue(
                    clientConnection.applicationPendingItems.hasPendingItems,
                    "The client has nothing left to send; the probe has nothing to burst"
                )

                let packetsBefore = clientConnection.stats.connectionStatistics[.txPackets] ?? 0
                clientConnection.sendFrames(ignoreCongestionWindow: true, in: &eventContext)
                let packetsAfter = clientConnection.stats.connectionStatistics[.txPackets] ?? 0
                probePacketCount = packetsAfter - packetsBefore
            }
        }

        wait(until: { attempted }, timeout: timeout, "the probe send")

        stop()
        return probePacketCount
    }
    #endif

    func runQUICServerTestForPendingBidirectional(
        identifier: String = #function,
        dataBlock: [UInt8],
        timeout: TimeInterval = 5.0,
        clientOptions: ProtocolOptions<QUICProtocol> = QUICProtocol.options(),
        serverOptions: ProtocolOptions<QUICProtocol> = QUICProtocol.options()
    ) {
        XCTAssertNoThrow(
            try quicHandshake(
                timeout: timeout,
                clientOptions: clientOptions,
                serverOptions: serverOptions
            )
        )

        // Create 8 streams, just up to the limit
        for index in 0..<8 {
            let addedStreamHandler = createNewStream(identifier: "C\(index+1)")
            XCTAssertNotNil(addedStreamHandler, "Stream \(index) should be created successfully")
            let generator = TestDataGenerator(singleDataBlock: dataBlock)
            echoDataOnStream(
                dataGenerator: generator,
                streamIndex: index,
                timeout: timeout
            )
        }

        // Send MAX_STREAMS update from the server to allow more streams and start the pending stream above
        var maxStreamsUpdateFinished = false
        context.async {
            // Create a new stream by hand, this should put us over the remote max streams limit
            let parameters = Parameters(context: self.context)
            let options = QUICProtocol.options()
            options.setLogID(
                prefix: identifier,
                parent: "",
                protocolLogIDNumber: 1
            )
            options.setProtocolInstance(self.state!.clientInstance.identifier)
            parameters.defaultStack.transport = .custom(options)
            let path = PathProperties(parameters: parameters)

            guard let listenerLinkage = self.state?.clientQUICStreamListener else {
                XCTFail("No client QUIC stream listener")
                return
            }
            let (ninthStream, ninthStreamLinkage) = self.storage.createStreamUpperHarness(
                identifier: identifier,
                local: self.clientEndpoint,
                remote: self.serverEndpoint,
                parameters: parameters,
                path: path,
                context: self.context
            )

            do {
                try listenerLinkage.invokeAttachUpperProtocolToNewFlow(
                    ninthStreamLinkage,
                    remote: self.serverEndpoint,
                    local: self.clientEndpoint,
                    parameters: parameters,
                    path: path
                )
            } catch {
                XCTFail("Failed to attach the ninth QUIC stream: \(error)")
                return
            }
            // This stream should be added as pending because its over the stream limit
            ninthStream.start()
            self.state?.clientHarness.upperHarnesses.append(ninthStream)
            Logger.test.debug("Stream 9 should not be in pending state")

            if let serverHandler = self.state?.serverHarness.upperHarnesses.first,
                let serverMetadata: ProtocolMetadata<QUICProtocol> = serverHandler.getMetadata()
            {
                serverMetadata.connectionMetadata?.setLocalMaxStreamsBidirectional(localMaxStreamsBidirectional: 16)
                maxStreamsUpdateFinished = true
            }
        }
        wait(until: { maxStreamsUpdateFinished }, timeout: timeout, "mAX_STREAMS update to be processed")

        // Send on the 9th stream now
        if state?.clientHarness.upperHarnesses.count ?? 0 >= 8 {
            let generator = TestDataGenerator(singleDataBlock: dataBlock)
            echoDataOnStream(
                dataGenerator: generator,
                streamIndex: 8,  // Should be the stream created above
                timeout: timeout
            )
        }
        XCTAssertEqual(state?.clientHarness.upperHarnesses.count, 9, "Should have 9 streams total")
        stop()
    }

    func runQUICServerTestWithUnidirectionalStreams(
        identifier: String = #function,
        streamCount: Int = 1,
        dataBlock: [UInt8],
        timeout: TimeInterval = 5.0,
        streamIDsToValidate: [UInt64] = [],
        clientOptions: ProtocolOptions<QUICProtocol> = QUICProtocol.options(),
        serverOptions: ProtocolOptions<QUICProtocol> = QUICProtocol.options(),
        sendMaxStreamUpdate: Bool = false
    ) {
        // NOTE: This test was intended to be used with small data blocks, for large data blocks use TestDataGenerator
        Logger.test.debug("Test phase: Handshake")

        clientOptions.isUnidirectional = true
        serverOptions.isUnidirectional = true

        XCTAssertNoThrow(
            try quicHandshake(
                timeout: timeout,
                clientOptions: clientOptions,
                serverOptions: serverOptions
            )
        )

        // There will be one input handler created on the client side already so start at 1 here.
        // For unidirectional streams, write on the client and validate the read on the server
        // Do this for each unidirectional stream one at a time so we do not corrupt the nextInputPacket
        for index in 0..<streamCount {
            let clientStream = createNewStream(
                identifier: "C\(index+1)",
                quicOptions: clientOptions
            )
            XCTAssertNotNil(clientStream)
            let generator = TestDataGenerator(singleDataBlock: dataBlock)
            var clientWriteFinished = false
            context.async {
                Logger.test.debug("Client writing data: \(dataBlock)")
                let writeResult = clientStream?.write(generator.block)
                XCTAssertNotNil(writeResult, "writeResult should not be nil")
                XCTAssertTrue(writeResult!, "Client write failed for stream \(index)")
                clientWriteFinished = true
            }
            wait(until: { clientWriteFinished }, timeout: timeout, "client write to complete")

            // Wait for the server side stream to pass through handleNewFlow and become connected
            var serverHandlerFinished = false
            func checkForServerHandler() {
                if state?.serverHarness.upperHarnesses.count ?? 0 > index {
                    let serverHandler = state?.serverHarness.upperHarnesses[index]
                    if let serverHandler, serverHandler.receivedConnected {
                        serverHandlerFinished = true
                        return
                    }
                }
                context.async {
                    checkForServerHandler()
                }
            }
            context.async {
                checkForServerHandler()
            }
            wait(until: { serverHandlerFinished }, timeout: timeout, "server input handler \(index)")

            // The server stream read needs to be processed and validated before continuing on to the next client write
            var serverReadFinished = false
            let serverHandlerIndex = index
            context.async {
                func attemptServerRead() {
                    guard serverHandlerIndex < self.state?.serverHarness.upperHarnesses.count ?? 0 else {
                        self.context.async {
                            attemptServerRead()
                        }
                        return
                    }
                    let serverUpperHarness = self.state?.serverHarness.upperHarnesses[serverHandlerIndex]
                    if let serverUpperHarness, let response = serverUpperHarness.read() {
                        Logger.test.debug("Server read data: \(response)")
                        do {
                            try generator.validate(at: 0, data: response)
                            // If validated without error consider the read good
                        } catch {
                            XCTFail("Error caught while validating data at index \(index), error: \(error)")
                        }
                        serverReadFinished = true
                    } else {
                        self.context.async {
                            attemptServerRead()
                        }
                    }
                }
                attemptServerRead()
            }
            wait(until: { serverReadFinished }, timeout: timeout, "server read \(index) to complete")

            var metadataCheckFinished = false
            context.async {
                if streamIDsToValidate.count > 0 {
                    let streamIDAtIndex = streamIDsToValidate[index]
                    let metadata: ProtocolMetadata<QUICProtocol>? = clientStream?.getMetadata()
                    XCTAssertNotNil(metadata)
                    if let metadata {
                        let streamID = metadata.streamID
                        XCTAssertNotNil(streamID)
                        if let streamID {
                            XCTAssertEqual(
                                streamID,
                                streamIDAtIndex,
                                "Unidirectional stream did not match, expected: \(streamIDAtIndex), received: \(streamID)"
                            )
                        }
                    }
                }
                // Detect if the server needs to send a MAX_STREAMS update
                if sendMaxStreamUpdate {
                    guard self.state?.serverHarness.upperHarnesses.count ?? 0 > index else {
                        XCTFail("Server application layer index \(index) is out of bounds")
                        return
                    }
                    let serverHarness = self.state?.serverHarness.upperHarnesses[index]
                    if let serverHarness,
                        let serverMetadata: ProtocolMetadata<QUICProtocol> = serverHarness.getMetadata()
                    {
                        guard
                            let remoteMaxStreamsForPeer = serverMetadata.connectionMetadata?
                                .getRemoteMaxStreamsUnidirectional()
                        else {
                            XCTFail("Server application layer index \(index) is out of bounds")
                            return
                        }
                        // Trigger the update on remoteMaxStreams - 2 so the frame can be processed on the next stream creation
                        if UInt64(index) == (remoteMaxStreamsForPeer - 2) {
                            // Set the new max streams limit to the number of streams the client wants to open
                            serverMetadata.connectionMetadata?.setLocalMaxStreamsUnidirectional(
                                localMaxStreamsUnidirectional: UInt64(streamCount)
                            )
                        }
                    }
                }

                metadataCheckFinished = true
            }
            wait(until: { metadataCheckFinished }, timeout: timeout, "check metadata")
        }
        XCTAssertEqual(
            state?.serverHarness.upperHarnesses.count,
            streamCount,
            "Expected \(streamCount) server input handlers, but got \(state?.serverHarness.upperHarnesses.count ?? 0)"
        )

        Logger.test.debug("Test phase: Termination")
        stop()
    }

    func runQUICServerInitiatedUnidirectionalStreams(
        identifier: String = #function,
        streamCount: Int = 1,
        dataBlock: [UInt8],
        timeout: TimeInterval = 5.0,
        streamIDsToValidate: [UInt64] = [],
        clientOptions: ProtocolOptions<QUICProtocol> = QUICProtocol.options(),
        serverOptions: ProtocolOptions<QUICProtocol> = QUICProtocol.options()
    ) {
        // NOTE: This test was intended to be used with small data blocks, for large data blocks use TestDataGenerator

        clientOptions.isUnidirectional = true
        serverOptions.isUnidirectional = true

        XCTAssertNoThrow(
            try quicHandshake(
                timeout: timeout,
                clientOptions: clientOptions,
                serverOptions: serverOptions
            )
        )

        for index in 0..<streamCount {
            let addedStreamHandler = createNewStream(
                identifier: "C\(index+1)",
                quicOptions: serverOptions,
                serverInitiated: true
            )
            XCTAssertNotNil(addedStreamHandler)
        }
        guard let clientHarness = state?.clientHarness else {
            XCTFail("Failure to unwrap clientHarness")
            return
        }

        for (index, serverHarness) in state!.serverHarness.upperHarnesses.enumerated() {
            let generator = TestDataGenerator(singleDataBlock: dataBlock)
            var serverWriteFinished = false
            context.async {
                Logger.test.debug("Client writing data: \(dataBlock)")
                let writeResult = serverHarness.write(generator.block)
                XCTAssertTrue(writeResult, "Server write failed for stream \(index)")
                serverWriteFinished = true
            }
            wait(until: { serverWriteFinished }, timeout: timeout, "server write \(index) to complete")

            // Wait for the client side stream to pass through handleNewFlow and become connected
            var clientHandlerFinished = false
            func checkForClientHandler() {
                if clientHarness.upperHarnesses.count > index {
                    let clientHandler = clientHarness.upperHarnesses[index]

                    if clientHandler.receivedConnected {
                        clientHandlerFinished = true
                        return
                    }
                }
                context.async {
                    checkForClientHandler()
                }
            }
            context.async {
                checkForClientHandler()
            }
            wait(until: { clientHandlerFinished }, timeout: timeout, "client input handler \(index)")

            // The client stream read needs to be processed and validated before continuing on to the next server write
            var clientReadFinished = false
            let clientHandlerIndex = index
            context.async {
                func attemptClientRead() {
                    guard clientHandlerIndex < clientHarness.upperHarnesses.count else {
                        self.context.async {
                            attemptClientRead()
                        }
                        return
                    }
                    let clientUpperHarness = clientHarness.upperHarnesses[clientHandlerIndex]
                    if let response = clientUpperHarness.read() {
                        Logger.test.debug("Client read data: \(response)")
                        do {
                            try generator.validate(at: 0, data: response)
                            // If validated without error consider the read good
                        } catch {
                            XCTFail("Error caught while validating data at index \(index), error: \(error)")
                        }
                        clientReadFinished = true
                    } else {
                        self.context.async {
                            attemptClientRead()
                        }
                    }
                }
                attemptClientRead()
            }
            wait(until: { clientReadFinished }, timeout: timeout, "client read \(index) to complete")

            var metadataCheckFinished = false
            context.async {
                if streamIDsToValidate.count > 0 {
                    let streamIDAtIndex = streamIDsToValidate[index]
                    let metadata: ProtocolMetadata<QUICProtocol>? = serverHarness.getMetadata()
                    XCTAssertNotNil(metadata)
                    if let metadata {
                        let streamID = metadata.streamID
                        XCTAssertNotNil(streamID)
                        if let streamID {
                            XCTAssertEqual(
                                streamID,
                                streamIDAtIndex,
                                "Unidirectional stream did not match, expected: \(streamIDAtIndex), received: \(streamID)"
                            )
                        }
                    }
                }
                metadataCheckFinished = true
            }
            wait(until: { metadataCheckFinished }, timeout: timeout, "check metadata")
        }
        XCTAssertEqual(
            clientHarness.upperHarnesses.count,
            streamCount,
            "Expected \(streamCount) client input handlers, but got \(clientHarness.upperHarnesses.count)"
        )

        Logger.test.debug("Test phase: Termination")
        stop()
    }

    func runQUICTestUnidirectionalAndBidirectionalStreams(
        identifier: String = #function,
        streamCount: Int = 1,
        dataBlock: [UInt8],
        timeout: TimeInterval = 5.0,
        streamIDsToValidate: [UInt64] = [],
        clientOptions: ProtocolOptions<QUICProtocol> = QUICProtocol.options(),
        serverOptions: ProtocolOptions<QUICProtocol> = QUICProtocol.options()
    ) {

        XCTAssertNoThrow(
            try quicHandshake(
                timeout: timeout,
                clientOptions: clientOptions,
                serverOptions: serverOptions
            )
        )

        // Create one unidirectional stream and make a small write
        clientOptions.isUnidirectional = true
        let addedStreamHandler = createNewStream(
            identifier: "C1",
            quicOptions: clientOptions,
            serverInitiated: true
        )
        var clientWriteFinished = false
        context.async {
            Logger.test.debug("Client writing data: \(dataBlock)")
            let writeResult = addedStreamHandler?.write(dataBlock)
            XCTAssertNotNil(writeResult, "writeResult should not be nil")
            XCTAssertTrue(writeResult!, "Client write failed to write on the unidirectional stream")
            clientWriteFinished = true
        }
        wait(until: { clientWriteFinished }, timeout: timeout, "client write to complete")

        // Now create more bidirectional streams and write on them
        clientOptions.isUnidirectional = false

        for index in 1..<(streamCount + 1) {
            Logger.test.debug("Test phase: Data Transfer (flow index \(index))")

            let addedStreamHandler = createNewStream(
                identifier: "C\(index)",
                quicOptions: clientOptions
            )
            XCTAssertNotNil(addedStreamHandler)

            echoDataOnStream(
                dataGenerator: TestDataGenerator(singleDataBlock: dataBlock, sendFIN: true),
                streamIndex: index,
                readChunkSize: dataBlock.count,
                timeout: timeout
            )
        }

        Logger.test.debug("Test phase: Termination")
        stop()
    }

}
#endif
#endif
#endif
