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
#endif

/// The paths a many-to-many protocol multiplexes, stored in a gappy array.
///
/// A path's identifier is made when the path is inserted, and is the path's slot in the array plus one, so
/// `0` / `MultiplexingPathIdentifier.none` is never a path. A lookup goes straight to the slot, without a search.
/// A slot is reused as soon as its path is removed.
///
/// Paths are only ever reached by borrowing: `withPath` lends out the stored path, in place, for the duration of a
/// closure. The entries are exclusively accessed for the whole of a borrow, so the closure must not reach them again.
@available(Network 0.1.0, *)
@_spi(ProtocolProvider)
public struct MultiplexedPathEntries<Path: ~Copyable>: ~Copyable {
    @usableFromInline var paths = NetworkGappyArray<Path>()

    public init() {}

    public var count: Int { paths.count }

    public var isEmpty: Bool { paths.isEmpty }

    @inline(always)
    private static func identifier(slot: Int) -> MultiplexingPathIdentifier {
        MultiplexingPathIdentifier(truncatingIfNeeded: slot + 1)
    }

    /// The slot a path is in, or `nil` if no path has the identifier.
    ///
    /// - Parameter pathID: The identifier of the path to look up.
    /// - Returns: The path's slot in the array.
    @inline(always)
    public func slot(of pathID: MultiplexingPathIdentifier) -> Int? {
        let slot = Int(truncatingIfNeeded: pathID) - 1
        guard slot >= 0, slot < paths.slotCount, paths.isOccupied(slot: slot) else { return nil }
        return slot
    }

    /// Whether a path has the identifier.
    public func contains(_ pathID: MultiplexingPathIdentifier) -> Bool {
        slot(of: pathID) != nil
    }

    /// The identifier of the first path, if there is one.
    public var firstPathIdentifier: MultiplexingPathIdentifier? {
        for slot in 0..<paths.slotCount where paths.isOccupied(slot: slot) {
            return Self.identifier(slot: slot)
        }
        return nil
    }

    /// The number of slots, occupied or free. An iteration over the identifiers covers the slots up to this number
    /// (see `nextPathIdentifier`).
    var entryCount: Int { paths.slotCount }

    /// The identifier of the next path at or after `position`, before `end`, moving `position` past it.
    ///
    /// An iteration that is not holding the entries, so that what it does between steps can reach them, uses this in
    /// place of a snapshot of the identifiers, which would allocate.
    ///
    /// - Parameter position: The slot to start from.
    /// - Parameter end: The slot to stop before.
    /// - Returns: The identifier of the next path, or `nil` when there are no more.
    @inline(always)
    func nextPathIdentifier(from position: inout Int, before end: Int) -> MultiplexingPathIdentifier? {
        let end = min(end, paths.slotCount)
        while position < end {
            let slot = position
            position &+= 1
            if paths.isOccupied(slot: slot) { return Self.identifier(slot: slot) }
        }
        return nil
    }

    /// A snapshot of every identifier, safe to iterate while the entries are modified.
    public var pathIdentifiers: [MultiplexingPathIdentifier] {
        var identifiers: [MultiplexingPathIdentifier] = []
        identifiers.reserveCapacity(paths.count)
        for slot in 0..<paths.slotCount where paths.isOccupied(slot: slot) {
            identifiers.append(Self.identifier(slot: slot))
        }
        return identifiers
    }

    /// Adds a path, and returns the identifier it is found by.
    ///
    /// The identifier is made here, and handed to `assignIdentifier` so that the path holds it before it is stored.
    ///
    /// - Parameters:
    ///   - path: The path to add.
    ///   - assignIdentifier: Gives the path its identifier.
    /// - Returns: The identifier of the path.
    public mutating func insert(
        _ path: consuming Path,
        assignIdentifier: (inout Path, MultiplexingPathIdentifier) -> Void
    ) -> MultiplexingPathIdentifier {
        let identifier = Self.identifier(slot: paths.nextInsertionSlot)
        var path = path
        assignIdentifier(&path, identifier)
        _ = paths.insert(path)
        return identifier
    }

    /// Removes the path and hands it to the caller.
    ///
    /// - Parameter pathID: The identifier of the path to remove.
    /// - Returns: The path, or `nil` if there is none with that identifier.
    public mutating func remove(_ pathID: MultiplexingPathIdentifier) -> Path? {
        guard let slot = slot(of: pathID) else { return nil }
        return paths.take(slot: slot)
    }

    /// Lends out the path with the given identifier, in place, or returns `nil` if there is none.
    ///
    /// - Parameter pathID: The identifier of the path to look up.
    /// - Parameter body: The closure to receive the borrowed path.
    /// - Returns: What `body` returns, or `nil` if there is no such path.
    @inline(always)
    public mutating func withPath<R: ~Copyable, E: Error>(
        _ pathID: MultiplexingPathIdentifier,
        _ body: (inout Path) throws(E) -> R
    ) throws(E) -> R? {
        guard let slot = slot(of: pathID) else { return nil }
        return try paths.withElement(slot: slot, body)
    }

    /// Lends out every path in turn.
    ///
    /// - Parameter body: The closure to receive each path.
    public mutating func forEachPath(_ body: (inout Path) -> Void) {
        paths.forEachElement(body)
    }

    /// Destroys every path, without any cleanup of its own. A path that holds an event state to unregister
    /// (`destroy(in:)`) has to be destroyed before this is called.
    public mutating func removeAll() {
        paths = NetworkGappyArray<Path>()
    }
}
