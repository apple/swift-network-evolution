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

// This index is used to refer to a location (as in NetworkSlotMap) without
// exposing numeric properties. It also contains a generation to detect invalid
// reuse of indices.
//
// The all-zeros value is reserved for `.none`, so this type needs no `Optional` wrapper — an
// `Optional` would otherwise add a whole word of padding to every aggregate holding one.
// `NetworkSlotMap` never issues generation zero, which is what keeps `.none` distinct from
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

    // The slot this index refers to in a `NetworkSlotMap`.
    @usableFromInline var slot: Int { Int(index) }

    init(rawValue: UInt64) {
        self.index = UInt32(truncatingIfNeeded: rawValue)
        self.generation = UInt32(truncatingIfNeeded: rawValue >> 32)
    }

    // The absence of an index. Never equal to an index issued by a `NetworkSlotMap`.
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

// A slot map: non-copyable elements, each found by a slot that is assigned when the element is inserted and stays the same
// until it is removed. A removed element's slot becomes vacant and is reused by a later insert. This is similar to
// how interface indices (if_index) are used in kernel networking stacks. The elements have no particular order.
//
// Slots are kept apart from storage. The elements live packed together in `elements`, with no holes between them
// and no `Optional` around each one, and `positionOfSlot` maps each slot to the position of its element in
// `elements`, or to `vacant`. Finding an element, or finding that a slot is vacant, is one load from that small
// table: the element itself is never read to find out. Removing an element moves the last element into its place,
// which changes that element's position but never its slot.
//
// While every element is at the position equal to its slot, a lookup uses the slot directly without reading the
// table (`slotsArePositions`). That holds for a map that only grows and shrinks at the end, such as one that holds
// a single element at a time, and it holds again whenever removals leave only elements at their own slots.
//
// At most `maximumCount` elements are held, so that every slot and position fits in 32 bits, with `UInt32.max`
// left over to mark a vacant slot.
@available(Network 0.1.0, *)
@usableFromInline
struct NetworkSlotMap<Element: ~Copyable>: ~Copyable {

    // The most elements that can be held. One below `UInt32.max`, so that `UInt32.max` is never a real slot or
    // position and can mark a vacant slot.
    static var maximumCount: UInt32 { UInt32.max - 1 }

    // The entry in `positionOfSlot` for a slot that holds no element.
    @inlinable
    static var vacant: UInt32 { UInt32.max }

    // The elements, packed. The order is not the slot order: removing an element moves the last one into its place.
    @usableFromInline var elements = NetworkUniqueArray<Element>()

    // For each slot, the position of its element in `elements`, or `vacant`. Both tables are unique arrays rather
    // than `Array`, so an insert or removal updates them without a copy-on-write check.
    @usableFromInline var positionOfSlot = NetworkUniqueArray<UInt32>()

    // For each position in `elements`, the slot of the element there.
    fileprivate var slotOfPosition = NetworkUniqueArray<UInt32>()

    // Vacant slots waiting to be reused, last in, first out. A slot appears here exactly when it is vacant and it is
    // not the last slot.
    fileprivate var freeSlots: [UInt32] = []

    // How many elements are at a position other than their slot.
    @usableFromInline var misplacedCount = 0

    // Whether a slot can be used as the position of its element without reading `positionOfSlot`. When no element is
    // misplaced, the occupied slots are exactly `0..<count`, each at the position equal to it, and every other slot
    // is vacant.
    @inlinable
    @inline(always)
    var slotsArePositions: Bool { misplacedCount == 0 }

    // Increments once for every element that is added, wrapping around on overflow and skipping
    // zero: generation zero is reserved for `NetworkStateIndex.none`. Wrapping means a generation
    // repeats after 2^32 insertions, so two indices for the same slot collide only if one
    // outlives four billion intervening insertions.
    private var generation: UInt32 = 0

    // Where the element in an occupied `slot` is in `elements`. Traps if the slot is vacant.
    @inlinable
    @inline(always)
    func position(ofOccupied slot: Int) -> Int {
        if slotsArePositions {
            precondition(
                UInt(bitPattern: slot) < UInt(bitPattern: elements.count),
                "NetworkSlotMap slot holds no element"
            )
            return slot
        }
        let position = positionOfSlot[slot]
        precondition(position != Self.vacant, "NetworkSlotMap slot holds no element")
        return Int(position)
    }

    @inlinable
    subscript(position: NetworkStateIndex) -> Element {
        _modify {
            yield &elements[self.position(ofOccupied: position.slot)]
        }
        _read {
            yield elements[self.position(ofOccupied: position.slot)]
        }
    }

    func isPresent(_ index: NetworkStateIndex) -> Bool {
        let slot = index.slot
        return slot < positionOfSlot.count && isOccupied(slot: slot)
    }

    var count: Int { elements.count }

    var isEmpty: Bool { elements.count == 0 }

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
    // For a caller that treats a slot as the identity of what is in it, as the path entries do. These work with the
    // slot alone, without the generation that `NetworkStateIndex` carries.

    // The number of slots, occupied or vacant. Slots are `0..<slotCount`.
    @inlinable
    var slotCount: Int { positionOfSlot.count }

    // Whether `slot`, which must be below `slotCount`, holds an element.
    @inlinable
    func isOccupied(slot: Int) -> Bool {
        if slotsArePositions {
            return UInt(bitPattern: slot) < UInt(bitPattern: elements.count)
        }
        return positionOfSlot[slot] != Self.vacant
    }

    // The element at an occupied `slot`.
    @inlinable
    subscript(slot slot: Int) -> Element {
        _modify { yield &elements[position(ofOccupied: slot)] }
        _read { yield elements[position(ofOccupied: slot)] }
    }

    // Lends out the element at an occupied `slot`, in place.
    @inlinable
    mutating func withElement<R: ~Copyable, E: Error>(
        slot: Int,
        _ body: (inout Element) throws(E) -> R
    ) throws(E) -> R {
        try body(&elements[position(ofOccupied: slot)])
    }

    // The slot the next `insert` will use.
    var nextInsertionSlot: Int { freeSlots.last.map { Int($0) } ?? positionOfSlot.count }

    // Lends out the element at `slot` if it holds one, with a single table lookup, or returns `nil` without calling
    // `body`.
    @inlinable
    @inline(always)
    mutating func withElement<R: ~Copyable, E: Error>(
        ifOccupied slot: Int,
        _ body: (inout Element) throws(E) -> R
    ) throws(E) -> R? {
        let position: Int
        if slotsArePositions {
            guard UInt(bitPattern: slot) < UInt(bitPattern: elements.count) else { return nil }
            position = slot
        } else {
            guard UInt(bitPattern: slot) < UInt(bitPattern: positionOfSlot.count) else { return nil }
            let entry = positionOfSlot[slot]
            guard entry != Self.vacant else { return nil }
            position = Int(entry)
        }
        return try body(&elements[position])
    }

    // Removes the element at `slot` and hands it back to the caller instead of destroying it. Returns `nil`, and
    // changes nothing, if there is no element to take.
    mutating func take(slot: Int) -> Element? {
        guard slot >= 0, slot < positionOfSlot.count, isOccupied(slot: slot) else { return nil }
        return takeOccupied(slot: slot)
    }

    // Removes the element at an occupied `slot` and hands it back to the caller. Traps if the slot is vacant.
    @inline(always)
    mutating func takeOccupied(slot: Int) -> Element {
        defer { trimVacantSlotsIfNecessary() }

        // Take the element out and move the last element straight into its place, so `elements` stays packed. That
        // is two moves of an element; a swap followed by a removal would be four.
        let position = self.position(ofOccupied: slot)
        let last = elements.count - 1
        if slot != position {
            misplacedCount -= 1
        }
        let taken: Element
        if position != last {
            taken = exchange(&elements[position], with: elements.removeLast())
            let movedSlot = slotOfPosition[last]
            slotOfPosition[position] = movedSlot
            positionOfSlot[Int(movedSlot)] = UInt32(truncatingIfNeeded: position)
            // The moved element leaves the last position and moves into the taken element's position
            if Int(movedSlot) != last {
                misplacedCount -= 1
            }
            if Int(movedSlot) != position {
                misplacedCount += 1
            }
        } else {
            taken = elements.removeLast()
        }
        slotOfPosition.removeLast()

        if slot == positionOfSlot.count - 1 {
            // The last slot goes away rather than becoming vacant
            positionOfSlot.removeLast()
        } else {
            // The slot becomes vacant, for a later insert to reuse
            positionOfSlot[slot] = Self.vacant
            freeSlots.append(UInt32(truncatingIfNeeded: slot))
        }
        return taken
    }

    mutating func insert(_ element: consuming Element) -> NetworkStateIndex {
        let generation = nextGeneration()
        let position = UInt32(truncatingIfNeeded: elements.count)
        let slot: UInt32
        if let freeSlot = freeSlots.popLast() {
            slot = freeSlot
            positionOfSlot[Int(slot)] = position
        } else {
            guard let newSlot = UInt32(exactly: positionOfSlot.count), newSlot < Self.maximumCount else {
                preconditionFailure("NetworkSlotMap exceeded its maximum count")
            }
            slot = newSlot
            positionOfSlot.append(position)
        }
        elements.append(element)
        slotOfPosition.append(slot)
        if slot != position {
            misplacedCount += 1
        }
        return NetworkStateIndex(index: slot, generation: generation)
    }

    // Lends out every live element in turn, in slot order.
    @inline(always)
    mutating func forEachElement(_ body: (inout Element) -> Void) {
        for slot in 0..<positionOfSlot.count where isOccupied(slot: slot) {
            body(&elements[Int(positionOfSlot[slot])])
        }
    }

    // Whether the last slot is vacant. False when there are no slots.
    private var lastSlotIsVacant: Bool {
        let count = positionOfSlot.count
        return count > 0 && positionOfSlot[count - 1] == Self.vacant
    }

    // Gives up the vacant slots at the end of the table, so that the slot table shrinks back after many removals.
    internal mutating func trimVacantSlotsIfNecessary() {
        guard lastSlotIsVacant else {
            // Nothing to trim unless the last slot is vacant
            return
        }

        guard freeSlots.count * 10 > positionOfSlot.count else {
            // Only trim once vacant slots are more than 10% of all slots
            return
        }

        // Remove vacant slots from the end
        while lastSlotIsVacant {
            positionOfSlot.removeLast()
        }
        // Forget the slots that no longer exist, in one pass rather than once per slot removed
        let remaining = positionOfSlot.count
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
