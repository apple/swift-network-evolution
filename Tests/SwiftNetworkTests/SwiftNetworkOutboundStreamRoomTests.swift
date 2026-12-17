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

#if canImport(SwiftNetwork)
@_spi(Essentials) @_spi(ProtocolProvider) @testable import SwiftNetwork
#elseif canImport(Network)
@_spi(Essentials) @_spi(ProtocolProvider) @testable import Network
#endif

#if !NETWORK_EMBEDDED
@available(Network 0.1.0, *)
final class SwiftNetworkOutboundStreamRoomTests: NetTestCase {
    /// What a lower protocol was asked for room, and how.
    fileprivate final class Requests {
        var plainRequests = 0
        var sizedLengths: [Int] = []
    }

    /// An external stream protocol with everything but the room requests stubbed out.
    fileprivate class StubStreamLower {
        let identifier: InstanceIdentifier
        let requests = Requests()

        init(identifier: InstanceIdentifier) {
            self.identifier = identifier
        }

        func protocolIsConnected(in eventContext: inout NetworkContext.EventContext) -> Bool { true }
        func connect(for instance: InstanceIdentifier, in eventContext: inout NetworkContext.EventContext) {}
        func disconnect(
            error: NetworkError?,
            for instance: InstanceIdentifier,
            in eventContext: inout NetworkContext.EventContext
        ) {}
        func detach(
            for instance: InstanceIdentifier,
            in eventContext: inout NetworkContext.EventContext
        ) throws(NetworkError) {}
        func teardown(in eventContext: inout NetworkContext.EventContext) {}
        func handleApplicationEvent(
            event: ApplicationEvent,
            for instance: InstanceIdentifier,
            in eventContext: inout NetworkContext.EventContext
        ) {}
        func getMetadata<P: NetworkProtocol>(
            for instance: InstanceIdentifier,
            in eventContext: inout NetworkContext.EventContext
        ) -> ProtocolMetadata<P>? { nil }
        func getMetrics(
            requestedNetworkMetric: RequestedNetworkMetrics,
            for instance: InstanceIdentifier,
            in eventContext: inout NetworkContext.EventContext
        ) -> NetworkMetrics? { nil }
        func invokeAttachUpperProtocol(
            _ upperProtocol: BaseInboundStreamLinkage,
            remote: Endpoint?,
            local: Endpoint?,
            parameters: Parameters?,
            path: PathProperties?
        ) throws(NetworkError) {}
        func receiveStreamData(
            minimumBytes: Int,
            maximumBytes: Int,
            for instance: InstanceIdentifier,
            in eventContext: inout NetworkContext.EventContext
        ) throws(NetworkError) -> FrameArray? { nil }
        func sendStreamData(
            _ streamData: consuming FrameArray,
            from instance: InstanceIdentifier,
            in eventContext: inout NetworkContext.EventContext
        ) throws(NetworkError) {
            streamData.finalizeAllFramesAsFailed()
        }
        func getOutboundStreamDataRoomAvailable(
            for instance: InstanceIdentifier,
            in eventContext: inout NetworkContext.EventContext
        ) throws(NetworkError) -> Int {
            requests.plainRequests += 1
            return 100
        }
    }

    /// A lower protocol that sizes its room to the write.
    fileprivate final class SizingStreamLower: StubStreamLower, ExternalOutboundStreamLinkage {
        func getOutboundStreamDataRoomAvailable(
            forWriteOf length: Int,
            for instance: InstanceIdentifier,
            in eventContext: inout NetworkContext.EventContext
        ) throws(NetworkError) -> Int {
            requests.sizedLengths.append(length)
            return length
        }
    }

    /// A lower protocol that answers every room request the same way.
    fileprivate final class PlainStreamLower: StubStreamLower, ExternalOutboundStreamLinkage {}

    /// Wraps the lower protocol `makeLower` builds in a linkage, runs `body` against it, and returns the lower.
    @discardableResult
    private func withLinkage<Lower: ExternalOutboundStreamLinkage>(
        _ makeLower: @escaping (InstanceIdentifier) -> Lower,
        _ body: @escaping (BaseOutboundStreamLinkage, InstanceIdentifier, inout NetworkContext.EventContext) -> Void
    ) -> Lower? {
        let context = NetworkContext(identifier: #function)
        context.activate()
        let done = XCTestExpectation()
        var lower: Lower?
        context.async {
            var lowerManager = ProtocolEventManager()
            let lowerIdentifier = InstanceIdentifier(eventManager: &lowerManager, in: &context.eventContext)
            var upperManager = ProtocolEventManager()
            let upperIdentifier = InstanceIdentifier(eventManager: &upperManager, in: &context.eventContext)
            let made = makeLower(lowerIdentifier)
            lower = made
            body(BaseOutboundStreamLinkage(external: made), upperIdentifier, &context.eventContext)
            lowerManager.unregister(in: &context.eventContext)
            upperManager.unregister(in: &context.eventContext)
            done.fulfill()
        }
        wait(for: [done], timeout: 5.0)
        return lower
    }

    /// The length of the write reaches an external protocol that sizes its room to it.
    func testWriteLengthReachesExternalProtocol() {
        let lower = withLinkage(SizingStreamLower.init(identifier:)) { linkage, upper, eventContext in
            let room = try? linkage.getOutboundStreamDataRoomAvailable(forWriteOf: 1234, for: upper, in: &eventContext)
            XCTAssertEqual(room, 1234)
        }
        XCTAssertEqual(lower?.requests.sizedLengths, [1234])
        XCTAssertEqual(lower?.requests.plainRequests, 0)
    }

    /// An external protocol that does not size its room is asked as it is for any write.
    func testExternalProtocolWithoutSizingGetsThePlainRequest() {
        let lower = withLinkage(PlainStreamLower.init(identifier:)) { linkage, upper, eventContext in
            let room = try? linkage.getOutboundStreamDataRoomAvailable(forWriteOf: 1234, for: upper, in: &eventContext)
            XCTAssertEqual(room, 100)
        }
        XCTAssertEqual(lower?.requests.plainRequests, 1)
        XCTAssertEqual(lower?.requests.sizedLengths, [])
    }

    /// The request without a length still reaches a protocol that sizes its room, without a length.
    func testPlainRequestStillReachesSizingProtocol() {
        let lower = withLinkage(SizingStreamLower.init(identifier:)) { linkage, upper, eventContext in
            let room = try? linkage.getOutboundStreamDataRoomAvailable(for: upper, in: &eventContext)
            XCTAssertEqual(room, 100)
        }
        XCTAssertEqual(lower?.requests.plainRequests, 1)
        XCTAssertEqual(lower?.requests.sizedLengths, [])
    }
}
#endif
