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
@testable import SwiftNetwork
#endif

@available(Network 0.1.0, *)
final class SwiftNetworkSlotMapTests: XCTestCase {

    struct SlotMapElement: ~Copyable {
        let value: Int
        init(value: Int) {
            self.value = value
        }
    }

    func testAdding() throws {
        var slotMap = NetworkSlotMap<SlotMapElement>()
        XCTAssertTrue(slotMap.isEmpty)
        XCTAssertEqual(slotMap.count, 0)

        let first = SlotMapElement(value: 1)
        _ = slotMap.insert(first)
        XCTAssertTrue(!slotMap.isEmpty)
        XCTAssertEqual(slotMap.count, 1)

        let second = SlotMapElement(value: 2)
        _ = slotMap.insert(second)
        XCTAssertTrue(!slotMap.isEmpty)
        XCTAssertEqual(slotMap.count, 2)

        let third = SlotMapElement(value: 3)
        _ = slotMap.insert(third)
        XCTAssertTrue(!slotMap.isEmpty)
        XCTAssertEqual(slotMap.count, 3)
    }

    func testRemovingFromStart() throws {
        var slotMap = NetworkSlotMap<SlotMapElement>()
        XCTAssertTrue(slotMap.isEmpty)
        XCTAssertEqual(slotMap.count, 0)

        let first = SlotMapElement(value: 1)
        let firstIndex = slotMap.insert(first)
        XCTAssertTrue(!slotMap.isEmpty)
        XCTAssertEqual(slotMap.count, 1)

        let second = SlotMapElement(value: 2)
        let secondIndex = slotMap.insert(second)
        XCTAssertTrue(!slotMap.isEmpty)
        XCTAssertEqual(slotMap.count, 2)

        let third = SlotMapElement(value: 3)
        let thirdIndex = slotMap.insert(third)
        XCTAssertTrue(!slotMap.isEmpty)
        XCTAssertEqual(slotMap.count, 3)

        slotMap.remove(index: firstIndex)
        XCTAssertTrue(!slotMap.isEmpty)
        XCTAssertEqual(slotMap.count, 2)

        slotMap.remove(index: secondIndex)
        XCTAssertTrue(!slotMap.isEmpty)
        XCTAssertEqual(slotMap.count, 1)

        slotMap.remove(index: thirdIndex)
        XCTAssertTrue(slotMap.isEmpty)
        XCTAssertEqual(slotMap.count, 0)
    }

    func testRemovingFromEnd() throws {
        var slotMap = NetworkSlotMap<SlotMapElement>()
        XCTAssertTrue(slotMap.isEmpty)
        XCTAssertEqual(slotMap.count, 0)

        let first = SlotMapElement(value: 1)
        let firstIndex = slotMap.insert(first)
        XCTAssertTrue(!slotMap.isEmpty)
        XCTAssertEqual(slotMap.count, 1)

        let second = SlotMapElement(value: 2)
        let secondIndex = slotMap.insert(second)
        XCTAssertTrue(!slotMap.isEmpty)
        XCTAssertEqual(slotMap.count, 2)

        let third = SlotMapElement(value: 3)
        let thirdIndex = slotMap.insert(third)
        XCTAssertTrue(!slotMap.isEmpty)
        XCTAssertEqual(slotMap.count, 3)

        slotMap.remove(index: thirdIndex)
        XCTAssertTrue(!slotMap.isEmpty)
        XCTAssertEqual(slotMap.count, 2)

        slotMap.remove(index: secondIndex)
        XCTAssertTrue(!slotMap.isEmpty)
        XCTAssertEqual(slotMap.count, 1)

        slotMap.remove(index: firstIndex)
        XCTAssertTrue(slotMap.isEmpty)
        XCTAssertEqual(slotMap.count, 0)
    }

    func testRandomAddAndRemove() throws {
        var slotMap = NetworkSlotMap<SlotMapElement>()
        XCTAssertTrue(slotMap.isEmpty)
        XCTAssertEqual(slotMap.count, 0)

        // Add 50 elements
        var indices = [NetworkStateIndex]()
        for i in 1...50 {
            let element = SlotMapElement(value: i)
            let newIndex = slotMap.insert(element)
            indices.append(newIndex)
        }

        XCTAssertTrue(!slotMap.isEmpty)
        XCTAssertEqual(slotMap.count, 50)

        // Remove random 25 elements
        indices.shuffle()
        for _ in 1...25 {
            let indexToRemove = indices.popLast()!
            slotMap.remove(index: indexToRemove)
        }

        XCTAssertTrue(!slotMap.isEmpty)
        XCTAssertEqual(slotMap.count, 25)

        // Add 75 elements
        for i in 1...75 {
            let element = SlotMapElement(value: i)
            let newIndex = slotMap.insert(element)
            indices.append(newIndex)
        }

        XCTAssertTrue(!slotMap.isEmpty)
        XCTAssertEqual(slotMap.count, 100)

        // Remove all elements in random order
        indices.shuffle()
        for index in indices {
            slotMap.remove(index: index)
        }

        XCTAssertTrue(slotMap.isEmpty)
        XCTAssertEqual(slotMap.count, 0)
    }

    func testNoneIsNeverIssued() throws {
        var slotMap = NetworkSlotMap<SlotMapElement>()
        XCTAssertTrue(NetworkStateIndex.none.isNone)

        for i in 1...20 {
            let index = slotMap.insert(SlotMapElement(value: i))
            XCTAssertFalse(index.isNone)
            XCTAssertNotEqual(index, .none)
            XCTAssertNotEqual(index.rawValue, 0)
        }
    }

    // The generation is a UInt32 that wraps, and zero is reserved for `.none`. Crossing the wrap
    // boundary must skip zero, or a live index would compare equal to `.none`.
    func testGenerationWrapSkipsNone() throws {
        var slotMap = NetworkSlotMap<SlotMapElement>()
        slotMap.setGenerationForTesting(.max - 1)

        // Last generation before wrapping.
        let beforeWrap = slotMap.insert(SlotMapElement(value: 1))
        XCTAssertFalse(beforeWrap.isNone)

        // This insertion wraps the counter, which must land on 1 rather than 0.
        let afterWrap = slotMap.insert(SlotMapElement(value: 2))
        XCTAssertFalse(afterWrap.isNone)
        XCTAssertNotEqual(afterWrap, .none)
        XCTAssertNotEqual(afterWrap, beforeWrap)

        // Slot 0 wrapped to generation 1, so the raw value is just the slot.
        let next = slotMap.insert(SlotMapElement(value: 3))
        XCTAssertFalse(next.isNone)
        XCTAssertNotEqual(next, afterWrap)
    }

    // A slot reused after removal must produce an index distinct from the one it replaced, so a
    // stale index is never mistaken for the new occupant.
    func testReusedSlotGetsDistinctIndex() throws {
        var slotMap = NetworkSlotMap<SlotMapElement>()

        // Three elements, so removing the middle one leaves a gap rather than trimming the end.
        let first = slotMap.insert(SlotMapElement(value: 1))
        let second = slotMap.insert(SlotMapElement(value: 2))
        let third = slotMap.insert(SlotMapElement(value: 3))

        slotMap.remove(index: second)
        let reused = slotMap.insert(SlotMapElement(value: 4))

        XCTAssertNotEqual(reused, second)
        XCTAssertNotEqual(reused.rawValue, second.rawValue)
        XCTAssertEqual(slotMap[reused].value, 4)

        // The untouched indices still address their original elements.
        XCTAssertEqual(slotMap[first].value, 1)
        XCTAssertEqual(slotMap[third].value, 3)
    }

    // Gaps are reused in any order, and trimming trailing empty slots must forget exactly the gaps
    // that no longer exist: every surviving element stays addressable, no live slot is handed out
    // twice, and the count stays exact.
    func testGapReuseAndTrimKeepElementsIntact() throws {
        var slotMap = NetworkSlotMap<SlotMapElement>()
        var live = [Int: NetworkStateIndex]()
        var nextValue = 0
        func add() {
            nextValue += 1
            live[nextValue] = slotMap.insert(SlotMapElement(value: nextValue))
        }

        for _ in 0..<40 { add() }
        // Free every other element, then the tail, so there are interior gaps and a trim.
        for value in live.keys.sorted() where value % 2 == 0 {
            slotMap.remove(index: live.removeValue(forKey: value)!)
        }
        for value in live.keys.sorted().suffix(10) {
            slotMap.remove(index: live.removeValue(forKey: value)!)
        }
        XCTAssertEqual(slotMap.count, live.count)

        for _ in 0..<30 { add() }
        XCTAssertEqual(slotMap.count, live.count)
        for (value, index) in live {
            XCTAssertEqual(slotMap[index].value, value)
        }

        // No two live elements share a slot
        XCTAssertEqual(Set(live.values.map { $0.rawValue & 0xFFFF_FFFF }).count, live.count)

        for index in live.values { slotMap.remove(index: index) }
        XCTAssertTrue(slotMap.isEmpty)
    }

    // `take` hands back the value, or `nil` if there was nothing at the index. `XCTAssertNil` cannot
    // look at a noncopyable element, so report the element's value instead.
    func took(_ slotMap: inout NetworkSlotMap<SlotMapElement>, _ index: NetworkStateIndex) -> Int? {
        if let element = slotMap.take(index: index) {
            return element.value
        }
        return nil
    }

    // Removing an index that was already removed must change nothing. If it recorded the slot as
    // free a second time, two later inserts would be given the same slot and the first element
    // would be overwritten and destroyed.
    func testRemovingTheSameIndexTwiceDoesNotCorruptTheFreeSlots() throws {
        var slotMap = NetworkSlotMap<SlotMapElement>()
        let indices = (1...5).map { slotMap.insert(SlotMapElement(value: $0)) }

        XCTAssertEqual(took(&slotMap, indices[2]), 3)
        XCTAssertEqual(slotMap.count, 4)
        // The second removal finds nothing and leaves the array as it was
        XCTAssertNil(took(&slotMap, indices[2]))
        XCTAssertEqual(slotMap.count, 4)

        // Two inserts fill the one gap and then grow the array: they must not share a slot
        let first = slotMap.insert(SlotMapElement(value: 100))
        let second = slotMap.insert(SlotMapElement(value: 200))
        XCTAssertEqual(slotMap.count, 6)
        XCTAssertEqual(slotMap[first].value, 100)
        XCTAssertEqual(slotMap[second].value, 200)
        for (position, expected) in [(0, 1), (1, 2), (3, 4), (4, 5)] {
            XCTAssertEqual(slotMap[indices[position]].value, expected)
        }
    }

    func testTakingAnEmptySlotReturnsNil() throws {
        var slotMap = NetworkSlotMap<SlotMapElement>()
        let indices = (1...4).map { slotMap.insert(SlotMapElement(value: $0)) }
        XCTAssertEqual(took(&slotMap, indices[1]), 2)
        XCTAssertNil(took(&slotMap, indices[1]))
        XCTAssertNil(took(&slotMap, indices[1]))
        XCTAssertEqual(slotMap.count, 3)
        // And the array still works
        let added = slotMap.insert(SlotMapElement(value: 9))
        XCTAssertEqual(slotMap[added].value, 9)
        XCTAssertEqual(slotMap.count, 4)
    }

    // Removing the last slot leaves an empty slot behind it when that one was already free. Removing
    // that slot again must not record a free slot beyond the end of the array, which the next insert
    // would pop and write to.
    func testRemovingAFreedSlotThatIsNowLastDoesNotLeaveAFreeSlotPastTheEnd() throws {
        var slotMap = NetworkSlotMap<SlotMapElement>()
        // Enough elements that a single gap is too small a share to trim the array
        let indices = (0..<100).map { slotMap.insert(SlotMapElement(value: $0)) }
        XCTAssertEqual(took(&slotMap, indices[98]), 98)
        XCTAssertEqual(took(&slotMap, indices[99]), 99)
        XCTAssertEqual(slotMap.count, 98)

        // Slot 98 is free and is now the last slot. Removing it again finds nothing.
        XCTAssertNil(took(&slotMap, indices[98]))
        XCTAssertEqual(slotMap.count, 98)

        let added = (0..<3).map { slotMap.insert(SlotMapElement(value: 1000 + $0)) }
        XCTAssertEqual(slotMap.count, 101)
        for (offset, index) in added.enumerated() {
            XCTAssertEqual(slotMap[index].value, 1000 + offset)
        }
        for position in 0..<98 {
            XCTAssertEqual(slotMap[indices[position]].value, position)
        }
    }

    // An index for a slot that no longer exists, because the array was trimmed, finds nothing.
    func testTakingAnIndexPastTheEndReturnsNil() throws {
        var slotMap = NetworkSlotMap<SlotMapElement>()
        let indices = (1...3).map { slotMap.insert(SlotMapElement(value: $0)) }
        XCTAssertEqual(took(&slotMap, indices[2]), 3)
        XCTAssertEqual(took(&slotMap, indices[1]), 2)
        XCTAssertNil(took(&slotMap, indices[2]))
        XCTAssertNil(took(&slotMap, indices[1]))
        XCTAssertEqual(slotMap.count, 1)
        XCTAssertEqual(slotMap[indices[0]].value, 1)
    }

    // `NetworkStateIndex` exists to fit in a single 64-bit word, and to need no `Optional`.
    func testIndexFitsInOneWord() throws {
        XCTAssertEqual(MemoryLayout<NetworkStateIndex>.size, 8)
        XCTAssertEqual(MemoryLayout<NetworkStateIndex>.stride, 8)
    }

    // MARK: Against a model

    final class LiveCount {
        var value = 0
    }

    // An element that counts how many of it are alive, so a test can tell that each was destroyed exactly once.
    struct CountedElement: ~Copyable {
        var value: Int
        let live: LiveCount

        init(value: Int, live: LiveCount) {
            self.value = value
            self.live = live
            live.value += 1
        }

        deinit {
            live.value -= 1
        }
    }

    // SplitMix64, so a failing sequence can be replayed from its seed.
    struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    func takenValue(_ element: consuming CountedElement?) -> Int? {
        switch consume element {
        case .some(let element): return element.value
        case .none: return nil
        }
    }

    // Drives a slot map through a long random sequence of inserts, removals and in-place changes, and checks it
    // against a dictionary of what each slot should hold. Removing an element moves another one in storage, so this
    // covers an element being found by its slot after it has moved, and being destroyed exactly once. With only a few
    // elements live at a time, the map empties often, so lookups go back and forth between using the slot as the
    // position and reading the table.
    func checkRandomOperationsMatchTheModel(seed: UInt64, maximumLive: Int) {
        var rng = SeededGenerator(state: seed)
        let live = LiveCount()
        do {
            var slotMap = NetworkSlotMap<CountedElement>()
            var model: [Int: Int] = [:]
            var nextValue = 0

            for step in 0..<1_000 {
                let context = "seed \(seed), maximum live \(maximumLive), step \(step)"
                var operation = Int.random(in: 0..<10, using: &rng)
                if slotMap.count >= maximumLive && operation < 5 {
                    // Full: take instead of inserting
                    operation = 5
                }
                switch operation {
                case 0..<5:
                    // Insert into the slot the map says it will use, which must be free.
                    let expectedSlot = slotMap.nextInsertionSlot
                    XCTAssertNil(model[expectedSlot], context)
                    nextValue += 1
                    let index = slotMap.insert(CountedElement(value: nextValue, live: live))
                    XCTAssertEqual(index.slot, expectedSlot, context)
                    XCTAssertFalse(index.isNone, context)
                    model[index.slot] = nextValue
                case 5..<8:
                    // Take a slot, occupied or not, including ones just outside the map.
                    let slot = Int.random(in: -1...slotMap.slotCount, using: &rng)
                    let taken = takenValue(slotMap.take(slot: slot))
                    XCTAssertEqual(taken, model.removeValue(forKey: slot), context)
                default:
                    // Change an element in place, through both kinds of access.
                    guard let slot = model.keys.sorted().randomElement(using: &rng) else { break }
                    slotMap.withElement(slot: slot) { $0.value += 1_000_000 }
                    slotMap[slot: slot].value -= 999_999
                    model[slot]! += 1
                }

                let count = slotMap.count
                let isEmpty = slotMap.isEmpty
                let slotCount = slotMap.slotCount
                XCTAssertEqual(count, model.count, context)
                XCTAssertEqual(isEmpty, model.isEmpty, context)
                XCTAssertEqual(live.value, model.count, context)
                XCTAssertTrue(model.keys.allSatisfy { $0 < slotCount }, context)
                for slot in 0..<slotCount {
                    let occupied = slotMap.isOccupied(slot: slot)
                    XCTAssertEqual(occupied, model[slot] != nil, "\(context), slot \(slot)")
                    if let value = model[slot] {
                        let found = slotMap[slot: slot].value
                        XCTAssertEqual(found, value, "\(context), slot \(slot)")
                    }
                }
                // The lookup a path uses, including slots just outside the map.
                for slot in -1...slotCount {
                    let found = slotMap.withElement(ifOccupied: slot) { $0.value }
                    XCTAssertEqual(found, model[slot], "\(context), slot \(slot)")
                }
                var visited: [Int] = []
                slotMap.forEachElement { visited.append($0.value) }
                XCTAssertEqual(visited, model.keys.sorted().map { model[$0]! }, context)
            }
        }
        // Every element was destroyed exactly once.
        XCTAssertEqual(live.value, 0, "seed \(seed), maximum live \(maximumLive)")
    }

    func testRandomOperationsMatchTheModel() throws {
        for seed: UInt64 in 1...8 {
            checkRandomOperationsMatchTheModel(seed: seed, maximumLive: .max)
        }
    }

    func testRandomOperationsWithFewLiveElementsMatchTheModel() throws {
        for seed: UInt64 in 1...8 {
            checkRandomOperationsMatchTheModel(seed: seed, maximumLive: 3)
        }
    }

    // Lookups use the slot as the position again once every element is at its own slot, without the map having to
    // empty.
    func testSlotsArePositionsComesBackOnceEveryElementIsAtItsSlot() throws {
        let live = LiveCount()
        do {
            var slotMap = NetworkSlotMap<CountedElement>()
            for value in 0..<3 {
                _ = slotMap.insert(CountedElement(value: value, live: live))
            }
            XCTAssertTrue(slotMap.slotsArePositions)

            // Removing from the end, and inserting there again, keeps every element at its slot.
            XCTAssertEqual(takenValue(slotMap.take(slot: 2)), 2)
            XCTAssertTrue(slotMap.slotsArePositions)
            _ = slotMap.insert(CountedElement(value: 2, live: live))
            XCTAssertTrue(slotMap.slotsArePositions)

            // Removing slot 1 moves slot 2's element into position 1.
            XCTAssertEqual(takenValue(slotMap.take(slot: 1)), 1)
            XCTAssertFalse(slotMap.slotsArePositions)

            // Slot 1 is reused at position 2, so two elements are away from their slots.
            _ = slotMap.insert(CountedElement(value: 10, live: live))
            XCTAssertFalse(slotMap.slotsArePositions)

            // Removing slot 2 moves slot 1's element into position 1: both elements left are at their own slots.
            XCTAssertEqual(takenValue(slotMap.take(slot: 2)), 2)
            XCTAssertTrue(slotMap.slotsArePositions)
            XCTAssertEqual(slotMap.count, 2)
            XCTAssertEqual(slotMap[slot: 0].value, 0)
            XCTAssertEqual(slotMap[slot: 1].value, 10)

            // Removing slot 0 moves slot 1's element to position 0, and removing that one too empties the map.
            XCTAssertEqual(takenValue(slotMap.take(slot: 0)), 0)
            XCTAssertFalse(slotMap.slotsArePositions)
            XCTAssertEqual(takenValue(slotMap.take(slot: 1)), 10)
            XCTAssertTrue(slotMap.slotsArePositions)
            XCTAssertTrue(slotMap.isEmpty)
        }
        XCTAssertEqual(live.value, 0)
    }
}
