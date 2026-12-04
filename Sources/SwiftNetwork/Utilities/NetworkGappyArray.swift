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

#if canImport(BasicContainers)
import BasicContainers
internal import DequeModule
#endif

// This index is used to refer to a location (as in NetworkGappyArray) without
// exposing numeric properties. It also contains a generation to detect invalid
// reuse of indices.
//
// The all-zeros value is reserved for `.none`, so this type needs no `Optional` wrapper — an
// `Optional` would otherwise add a whole word of padding to every aggregate holding one.
// `NetworkGappyArray` never issues generation zero, which is what keeps `.none` distinct from
// every index it hands out.
@available(Network 0.1.0, *)
@usableFromInline
struct NetworkStateIndex: Hashable, Sendable {
    @usableFromInline let index: UInt32
    @usableFromInline let generation: UInt32

    fileprivate init(index: UInt32, generation: UInt32) {
        self.index = index
        self.generation = generation
    }

    fileprivate init() {
        self.index = 0
        self.generation = 0
    }

    fileprivate func indexWithGeneration(_ generation: UInt32) -> Self {
        .init(index: index, generation: generation)
    }

    // The position this index refers to, for use as a `NetworkGappyArray` offset.
    @usableFromInline var slot: Int { Int(index) }

    init(rawValue: UInt64) {
        self.index = UInt32(truncatingIfNeeded: rawValue)
        self.generation = UInt32(truncatingIfNeeded: rawValue >> 32)
    }

    // The absence of an index. Never equal to an index issued by a `NetworkGappyArray`.
    static let none = NetworkStateIndex()

    var isNone: Bool { self == .none }

    // The whole index as one opaque word, for callers that persist a slot's identity beyond the
    // element's lifetime: it carries the generation, so a reused slot is not mistaken for the
    // original. `.none` is zero, so zero remains available as a caller-side sentinel.
    var rawValue: UInt64 {
        UInt64(index) | (UInt64(generation) << 32)
    }

    // Hashing the halves as one word rather than combining them separately; this makes hashing
    // as cheap as it would be for a single stored `UInt64`.
    @usableFromInline func hash(into hasher: inout Hasher) {
        hasher.combine(rawValue)
    }
}

// A "gappy array" is an array of non-copyable elements where the index of
// an element does not change once it is added. The index will remain until
// the element is removed. When the element is removed, this can create a
// "gap" in the array which can be re-used by new elements.
//
// This type does not convey any particular order, but is used to be a condensed
// way of holding elements that have fast lookup. This is similar to how
// interface indices (if_index) is used in kernel networking stacks.
//
// The array holds at most `maximumCount` elements, so that a position always fits in the 32
// bits `NetworkStateIndex` gives it.
@available(Network 0.1.0, *)
@usableFromInline
struct NetworkGappyArray<Element: ~Copyable>: ~Copyable {

    // The most elements this array can hold. One below `UInt32.max` so that the top position
    // stays available as a sentinel for future use.
    static var maximumCount: UInt32 { UInt32.max - 1 }

    // Array of elements, which may have gaps
    @usableFromInline var elements = NetworkUniqueArray<Element?>()

    // Free slots in the elements array, reused last in, first out. A slot appears here exactly
    // when its element is `nil` and it is not the last slot.
    fileprivate var freeSlots: [UInt32] = []

    // Increments once for every element that is added, wrapping around on overflow and skipping
    // zero: generation zero is reserved for `NetworkStateIndex.none`. Wrapping means a generation
    // repeats after 2^32 insertions, so two indices for the same slot collide only if one
    // outlives four billion intervening insertions.
    private var generation: UInt32 = 0

    @inlinable
    subscript(position: NetworkStateIndex) -> Element {
        _modify {
            yield &elements[position.slot]!
        }
        mutating _read {
            yield elements[position.slot]!
        }
    }

    func isPresent(_ index: NetworkStateIndex) -> Bool {
        let slot = index.slot
        return slot < elements.count && elements[slot] != nil
    }

    var count: Int { elements.count - freeSlots.count }

    var isEmpty: Bool { count == 0 }

    // Advances to the next generation, skipping zero so that no issued index can equal
    // `NetworkStateIndex.none`.
    private mutating func nextGeneration() -> UInt32 {
        generation &+= 1
        if generation == 0 {
            generation = 1
        }
        return generation
    }

    // Positions the generation counter so the next insertion crosses the wrap boundary. Exists so
    // a test can reach that boundary without performing 2^32 insertions.
    internal mutating func setGenerationForTesting(_ generation: UInt32) {
        self.generation = generation
    }

    // MARK: Access by slot
    //
    // For a caller that treats a slot's position as the identity of what is in it, as the path entries do. These
    // work with the position alone, without the generation that `NetworkStateIndex` carries.

    // The number of slots, occupied or free. Slots are the positions `0..<slotCount`.
    @inlinable
    var slotCount: Int { elements.count }

    // Whether `slot`, which must be below `slotCount`, holds an element.
    @inlinable
    func isOccupied(slot: Int) -> Bool { elements[slot] != nil }

    // The element at an occupied `slot`.
    @inlinable
    subscript(slot slot: Int) -> Element {
        _modify { yield &elements[slot]! }
        _read { yield elements[slot]! }
    }

    // Lends out the element at an occupied `slot`, in place.
    @inlinable
    mutating func withElement<R: ~Copyable, E: Error>(
        slot: Int,
        _ body: (inout Element) throws(E) -> R
    ) throws(E) -> R {
        try body(&elements[slot]!)
    }

    // The slot the next `insert` will use.
    var nextInsertionSlot: Int { freeSlots.last.map { Int($0) } ?? elements.count }

    // Removes the element at `slot` and hands it back to the caller instead of destroying it. Returns `nil`, and
    // changes nothing, if there is no element to take.
    mutating func take(slot: Int) -> Element? {
        guard slot >= 0, slot < elements.count, elements[slot] != nil else { return nil }
        defer { cleanupGapsIfNecessary() }
        if slot == elements.count - 1 {
            // Removing last element
            return elements.removeLast()
        }

        // Clear element and record the gap
        let taken = elements[slot].take()
        freeSlots.append(UInt32(truncatingIfNeeded: slot))
        return taken
    }

    mutating func insert(_ element: consuming Element) -> NetworkStateIndex {
        let generation = nextGeneration()
        if let slot = freeSlots.popLast() {
            elements[Int(slot)] = consume element
            return NetworkStateIndex(index: slot, generation: generation)
        }
        guard let newIndex = UInt32(exactly: elements.count), newIndex < Self.maximumCount else {
            preconditionFailure("NetworkGappyArray exceeded its maximum count")
        }
        elements.append(element)
        return NetworkStateIndex(index: newIndex, generation: generation)
    }

    // Lends out every live element in turn, in slot order.
    @inline(always)
    mutating func forEachElement(_ body: (inout Element) -> Void) {
        for slot in 0..<elements.count where elements[slot] != nil {
            body(&elements[slot]!)
        }
    }

    internal mutating func cleanupGapsIfNecessary() {
        let count = elements.count
        guard count > 0, elements[count - 1] == nil else {
            // Cannot cleanup gaps at the end
            return
        }

        guard freeSlots.count * 10 > elements.count else {
            // Only cleanup gaps if they represent more than 10% of the total elements
            return
        }

        // Walk elements from end, removing any that are nil
        while true {
            let count = elements.count
            guard count > 0 else { break }  // Array must be non-empty
            guard elements[count - 1] == nil else { break }  // Value must be nil
            elements.removeLast()
        }
        // Forget the slots that no longer exist, in one pass rather than once per slot removed
        let remaining = elements.count
        freeSlots.removeAll { Int($0) >= remaining }
    }

    mutating func remove(index: NetworkStateIndex) {
        _ = take(index: index)
    }

    // Removes the element at `index` and hands it back to the caller instead of destroying it.
    // Returns `nil`, and changes nothing, if there is no element to take.
    mutating func take(index: NetworkStateIndex) -> Element? {
        guard !index.isNone else { return nil }
        return take(slot: index.slot)
    }
}
