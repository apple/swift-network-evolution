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
@testable @_spi(ProtocolProvider) import SwiftNetwork
#elseif canImport(Network)
@testable @_spi(Essentials) @_spi(ProtocolProvider) import Network
#endif

@available(Network 0.1.0, *)
final class SwiftNetworkMultiplexedPathEntriesTests: XCTestCase {

    // Counts how many paths have been destroyed, so a test can tell whether the entries destroyed a path
    // it should have handed back, or leaked one it should have destroyed.
    final class DeinitCounter {
        var count = 0
    }

    // A path that is bigger than a handful of words, like a real one. It holds its identifier, which it is given when
    // it is inserted.
    struct TestPath: ~Copyable {
        var pathIdentifier = MultiplexingPathIdentifier.none
        var value: Int
        var padding = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        let counter: DeinitCounter?

        init(value: Int, counter: DeinitCounter? = nil) {
            self.value = value
            self.counter = counter
        }

        deinit {
            counter?.count += 1
        }
    }

    func value(_ entries: inout MultiplexedPathEntries<TestPath>, _ pathID: MultiplexingPathIdentifier) -> Int? {
        entries.withPath(pathID) { (path: inout TestPath) in path.value }
    }

    @discardableResult
    func insert(
        _ entries: inout MultiplexedPathEntries<TestPath>,
        _ path: consuming TestPath
    ) -> MultiplexingPathIdentifier {
        entries.insert(path) { (path: inout TestPath, identifier: MultiplexingPathIdentifier) in
            path.pathIdentifier = identifier
        }
    }

    @discardableResult
    func add(
        _ entries: inout MultiplexedPathEntries<TestPath>,
        _ value: Int,
        counter: DeinitCounter? = nil
    ) -> MultiplexingPathIdentifier {
        insert(&entries, TestPath(value: value, counter: counter))
    }

    func testInsertAssignsTheIdentifierAndBorrowFindsThePath() {
        var entries = MultiplexedPathEntries<TestPath>()
        XCTAssertTrue(entries.isEmpty)
        let a = add(&entries, 10)
        let b = add(&entries, 20)
        XCTAssertNotEqual(a, MultiplexingPathIdentifier.none)
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(value(&entries, a), 10)
        XCTAssertEqual(value(&entries, b), 20)
        // The path holds the identifier it was inserted under
        XCTAssertEqual(entries.withPath(a) { (path: inout TestPath) in path.pathIdentifier }, a)
        XCTAssertTrue(entries.contains(a))
        XCTAssertEqual(entries.firstPathIdentifier, a)
        XCTAssertEqual(entries.pathIdentifiers, [a, b])
    }

    func testBorrowChangesThePathInPlace() {
        var entries = MultiplexedPathEntries<TestPath>()
        let id = add(&entries, 1)
        _ = entries.withPath(id) { (path: inout TestPath) in path.value = 99 }
        XCTAssertEqual(value(&entries, id), 99)
    }

    func testRemoveHandsBackThePathAndItsIdentifierFindsNothing() {
        let counter = DeinitCounter()
        var entries = MultiplexedPathEntries<TestPath>()
        let id = add(&entries, 3, counter: counter)
        var handedBack: Int?
        if let path = entries.remove(id) {
            handedBack = path.value
            XCTAssertEqual(counter.count, 0, "Removing hands the path back, it does not destroy it")
        }
        XCTAssertEqual(handedBack, 3)
        XCTAssertEqual(counter.count, 1, "Dropping the path it was handed back destroys it")
        XCTAssertNil(value(&entries, id))
        XCTAssertFalse(entries.contains(id))
        XCTAssertTrue(entries.remove(id) == nil)
        XCTAssertTrue(entries.isEmpty)
    }

    // A path that is removed leaves its identifier behind in whoever held it, such as a sent packet that is not
    // acknowledged yet. A path inserted afterwards takes the same slot, but not the same identifier, so the old
    // identifier finds nothing instead of the new path.
    func testAStaleIdentifierDoesNotReachThePathThatTookItsSlot() {
        var entries = MultiplexedPathEntries<TestPath>()
        let first = add(&entries, 1)
        let second = add(&entries, 2)
        _ = entries.remove(first)
        let replacement = add(&entries, 3)
        XCTAssertNotEqual(replacement, first, "A slot's identifier changes when another path takes it")
        XCTAssertNil(value(&entries, first), "A stale identifier must not reach the path that took its slot")
        XCTAssertFalse(entries.contains(first))
        XCTAssertTrue(entries.remove(first) == nil)
        XCTAssertEqual(value(&entries, replacement), 3)
        XCTAssertEqual(value(&entries, second), 2)
        XCTAssertEqual(entries.count, 2)
    }

    // The array gives up its empty slots at the end. Their generations go with them, and a path that is inserted
    // where one was does not answer to the old identifier.
    func testAStaleIdentifierMissesAfterTheEndOfTheArrayIsTrimmed() {
        var entries = MultiplexedPathEntries<TestPath>()
        let a = add(&entries, 1)
        let b = add(&entries, 2)
        let c = add(&entries, 3)
        _ = entries.remove(c)
        _ = entries.remove(b)
        XCTAssertEqual(entries.pathIdentifiers, [a])
        let replacement = add(&entries, 4)
        XCTAssertNil(value(&entries, b))
        XCTAssertNil(value(&entries, c))
        XCTAssertEqual(value(&entries, replacement), 4)
        XCTAssertEqual(value(&entries, a), 1)
    }

    // A path gets its identifier when it is inserted, so any number of paths can be created before the first is
    // inserted, without two of them being given the same identifier.
    func testPathsCreatedBeforeAnyIsInsertedGetDistinctIdentifiers() {
        var entries = MultiplexedPathEntries<TestPath>()
        let first = TestPath(value: 1)
        let second = TestPath(value: 2)
        let third = TestPath(value: 3)
        XCTAssertEqual(first.pathIdentifier, MultiplexingPathIdentifier.none)
        let firstID = insert(&entries, first)
        let secondID = insert(&entries, second)
        let thirdID = insert(&entries, third)
        XCTAssertEqual(Set([firstID, secondID, thirdID]).count, 3)
        XCTAssertEqual(value(&entries, firstID), 1)
        XCTAssertEqual(value(&entries, secondID), 2)
        XCTAssertEqual(value(&entries, thirdID), 3)
        XCTAssertEqual(entries.withPath(secondID) { (path: inout TestPath) in path.pathIdentifier }, secondID)
    }

    func testIdentifiersThatNoPathHasFindNothing() {
        var entries = MultiplexedPathEntries<TestPath>()
        let id = add(&entries, 1)
        // The identifier that means no path
        XCTAssertNil(value(&entries, MultiplexingPathIdentifier.none))
        // The slot is right and the generation is not, or the generation is zero
        XCTAssertNil(value(&entries, id &+ (1 << 32)))
        XCTAssertNil(value(&entries, id & 0xFFFF_FFFF))
        // A slot the array does not have
        XCTAssertNil(value(&entries, (id & ~0xFFFF_FFFF) | 0x7FFF_FFFF))
        XCTAssertNil(value(&entries, -1))
        XCTAssertEqual(value(&entries, id), 1)
    }

    func testRemoveAllDestroysEveryPathAndTheirIdentifiersFindNothing() {
        let counter = DeinitCounter()
        var entries = MultiplexedPathEntries<TestPath>()
        var ids: [MultiplexingPathIdentifier] = []
        for n in 1...5 { ids.append(add(&entries, n, counter: counter)) }
        entries.removeAll()
        XCTAssertEqual(counter.count, 5)
        XCTAssertTrue(entries.isEmpty)
        for id in ids { XCTAssertNil(value(&entries, id)) }
        // A path inserted afterwards does not answer to an identifier from before
        let again = add(&entries, 6)
        XCTAssertFalse(ids.contains(again))
        XCTAssertEqual(value(&entries, again), 6)
    }

    func testEntriesDestroyTheirPathsWhenTheyGo() {
        let counter = DeinitCounter()
        do {
            var entries = MultiplexedPathEntries<TestPath>()
            var ids: [MultiplexingPathIdentifier] = []
            for n in 1...3 { ids.append(add(&entries, n, counter: counter)) }
            _ = entries.remove(ids[1])
        }
        // The removed path was handed back and dropped by `_`, the other two went with the entries
        XCTAssertEqual(counter.count, 3)
    }

    func testForEachVisitsEveryLivePath() {
        var entries = MultiplexedPathEntries<TestPath>()
        add(&entries, 1)
        let two = add(&entries, 2)
        add(&entries, 3)
        _ = entries.remove(two)
        var seen: [Int] = []
        entries.forEachPath { (path: inout TestPath) in seen.append(path.value) }
        XCTAssertEqual(seen, [1, 3])
    }

    // An iteration covers each live path once, skips one removed before it gets there, visits one that takes the
    // place of a removed path, and does not visit one added past the end it started with. It does not hold the
    // entries between steps.
    func testIterationSkipsRemovedPathsAndStopsAtItsEnd() {
        var entries = MultiplexedPathEntries<TestPath>()
        var ids: [MultiplexingPathIdentifier] = []
        for n in 1...4 { ids.append(add(&entries, n)) }
        let end = entries.entryCount
        var position = 0
        var seen: [Int] = []
        while let id = entries.nextPathIdentifier(from: &position, before: end) {
            seen.append(value(&entries, id) ?? -1)
            // 3 is gone before the iteration reaches it
            if seen.count == 1 { _ = entries.remove(ids[2]) }
            // 9 takes the slot 3 left, which is still ahead of the iteration
            if seen.count == 2 { add(&entries, 9) }
            // 10 goes past the end the iteration started with
            if seen.count == 4 { add(&entries, 10) }
        }
        XCTAssertEqual(seen, [1, 2, 9, 4])
        XCTAssertEqual(entries.count, 5)
    }

    // Every identifier that is live finds its own path, and every one that is not finds nothing, through a long run
    // of inserts and removes.
    func testIdentifiersStayRightThroughManyInsertsAndRemoves() {
        var entries = MultiplexedPathEntries<TestPath>()
        var live: [MultiplexingPathIdentifier: Int] = [:]
        var removed: [MultiplexingPathIdentifier] = []
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next() -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(truncatingIfNeeded: state >> 33)
        }
        for step in 0..<2_000 {
            if live.isEmpty || next() % 3 != 0 {
                live[add(&entries, step)] = step
            } else {
                let id = live.keys.sorted()[next() % live.count]
                _ = entries.remove(id)
                live[id] = nil
                removed.append(id)
            }
        }
        XCTAssertEqual(entries.count, live.count)
        for (id, expected) in live { XCTAssertEqual(value(&entries, id), expected) }
        for id in removed where live[id] == nil { XCTAssertNil(value(&entries, id)) }
    }
}
