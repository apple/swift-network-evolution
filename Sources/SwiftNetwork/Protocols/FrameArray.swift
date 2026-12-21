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

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
public struct FrameArray: ~Copyable {
    private var frames: NetworkUniqueDeque<Frame>

    public init(frame: consuming Frame) {
        self.frames = NetworkUniqueDeque<Frame>(minimumCapacity: 1)
        self.frames.append(frame)
    }

    public var isEmpty: Bool {
        self.frames.isEmpty
    }

    init(frames: consuming NetworkUniqueDeque<Frame>) {
        self.frames = frames
    }

    public init() {
        self.frames = NetworkUniqueDeque<Frame>()
    }

    public init(capacity: Int) {
        self.frames = NetworkUniqueDeque<Frame>(minimumCapacity: capacity)
    }

    @_optimize(speed)
    public mutating func add(frame: consuming Frame) {
        self.frames.append(frame)
    }

    @_optimize(speed)
    public mutating func add(frames: consuming FrameArray) {
        // Taking the incoming storage is only a win when this side would have to grow to hold
        // the incoming frames. A drained queue that kept its capacity has room already, and
        // adopting a smaller buffer would throw that capacity away.
        if self.frames.isEmpty, self.frames.capacity < frames.count {
            self.frames = frames.frames
        } else {
            // removeFirst avoids transferring the frame as an optional which has overhead
            while !frames.frames.isEmpty {
                self.frames.append(frames.frames.removeFirst())
            }
        }
    }

    public mutating func prepend(frame: consuming Frame) {
        self.frames.prepend(frame)
    }

    public var count: Int {
        frames.count
    }

    /// The number of frames the array can hold before its storage has to grow.
    var capacity: Int {
        frames.capacity
    }

    #if !NETWORK_EMBEDDED
    #if compiler(<6.5)
    @_lifetime(borrow self)
    func bytes(at index: Int) -> RawSpan? {
        // The Lifetimes feature can't propagate dependence out of UniqueDeque's borrow
        // subscript, so extract the frame's heap pointer inside a single borrow expression
        // and rebuild the span unchecked. The frame storage is heap-allocated and owned by
        // self, so the pointer stays valid for the borrow of self.
        var buffer: UnsafeRawBufferPointer?
        peekFrame(at: index) { frame in
            frame.span?.withUnsafeBufferPointer { bytes in
                unsafe buffer = UnsafeRawBufferPointer(bytes)
            }
        }
        if let buffer = unsafe buffer {
            return unsafe _overrideLifetime(unsafe RawSpan(_unsafeBytes: buffer), borrowing: self)
        }
        return nil
    }
    #else
    @_lifetime(borrow self)
    func bytes(at index: Int) -> RawSpan? {
        frames[index].bytes
    }
    #endif
    #endif

    func peekFrame<R>(at index: Int, _ access: (borrowing Frame) -> R) -> R {
        access(frames[index])
    }

    @_optimize(speed)
    public mutating func popFirst() -> Frame? {
        frames.popFirst()
    }

    /// Removes and returns the first frame. The array must not be empty.
    ///
    /// Unlike `popFirst()` this never wraps the large `Frame` in an `Optional`, which saves the
    /// outlined enum tag stores and loads.
    public mutating func removeFirst() -> Frame {
        frames.removeFirst()
    }

    public func peekFirstFrame<R>(_ access: (borrowing Frame) -> R) -> R {
        access(frames[0])

    }

    public mutating func mutablePeekFirstFrame<R>(_ access: (inout Frame) -> R) -> R {
        access(&frames[0])
    }

    @_optimize(speed)
    public mutating func iterateMutableFrames(startingAt startIndex: Int = 0, _ enumerator: (inout Frame) -> Bool) {
        let count = frames.count
        var index = startIndex
        while index < count {
            if !enumerator(&frames[index]) {
                return
            }
            index &+= 1
        }
    }

    /// Finalizes the frames from `startIndex` to the end as failed, and removes them.
    mutating func finalizeFramesAsFailed(startingAt startIndex: Int) {
        let count = frames.count
        var index = startIndex
        while index < count {
            frames[index].finalize(success: false)
            index &+= 1
        }
        frames.removeLast(count - startIndex)
    }

    public enum FrameIterationResult: ~Copyable {
        case continueIterating
        case stopIterating
        case removeFrameAndContinue
        case replaceWithFramesAndContinue(FrameArray)
    }

    @_optimize(speed)
    public mutating func iterateMutableFrames(_ enumerator: (inout Frame) -> FrameIterationResult) {
        var count = frames.count
        var index = 0
        while index < count {
            let result = enumerator(&frames[index])
            switch consume result {
            case .continueIterating:
                index += 1
                continue
            case .stopIterating:
                return
            case .removeFrameAndContinue:
                frames.fastRemove(at: index)
                count -= 1
            // Don't increment index
            case .replaceWithFramesAndContinue(var newFrames):
                frames.fastRemove(at: index)
                count -= 1
                let insertCount = newFrames.count
                var insertIndex = index
                while let newFrame = newFrames.popFirst() {
                    frames.insert(newFrame, at: insertIndex)
                    insertIndex += 1
                }
                index += insertCount
                count += insertCount
            }
        }
    }

    public func iterateImmutableFrames(_ enumerator: (borrowing Frame) -> Bool) {
        let count = frames.count
        for index in 0..<count {
            if !enumerator(frames[index]) {
                return
            }
        }
    }

    // Start iterating from a known index
    public func iterateImmutableFrames(startingAt startIndex: Int, _ enumerator: (Int, borrowing Frame) -> Bool) {
        let count = frames.count
        var index = startIndex
        while index < count {
            if !enumerator(index, frames[index]) {
                return
            }
            index &+= 1
        }
    }

    public mutating func drainArrayKeepingCapacity() -> FrameArray {
        let count = self.count
        let returnArray = self
        self = FrameArray(capacity: count)
        return returnArray
    }

    /// Removes and returns every frame. This array takes over the storage of `spareStorage`, which is left without
    /// storage, so a drain allocates nothing. A `spareStorage` that holds frames, or cannot hold as many frames as
    /// were drained, is left untouched and this array allocates storage of the drained size instead, as
    /// `drainArrayKeepingCapacity()` does; adopting it would drop its frames unfinalized, or make the next drain of
    /// that size grow this array.
    public mutating func drainArray(adoptingStorageOf spareStorage: inout FrameArray) -> FrameArray {
        if !spareStorage.isEmpty || spareStorage.capacity < self.count {
            return drainArrayKeepingCapacity()
        }

        var returnArray = FrameArray()
        swap(&returnArray, &self)
        swap(&self, &spareStorage)
        return returnArray
    }

    /// Returns this array's storage if it is empty and holds at least `minimumCapacity` frames, leaving this array
    /// without storage. Otherwise returns a new array with room for `minimumCapacity` frames.
    mutating func takeEmptyStorage(minimumCapacity: Int) -> FrameArray {
        if self.isEmpty, self.capacity >= minimumCapacity {
            var storage = FrameArray()
            swap(&storage, &self)
            return storage
        }
        return FrameArray(capacity: minimumCapacity)
    }

    public mutating func drainArray(maximumFrameCount: Int? = nil) -> FrameArray {
        if let maximumFrameCount, self.count > maximumFrameCount {
            var returnArray = FrameArray()
            while returnArray.count < maximumFrameCount, let frame = self.popFirst() {
                returnArray.add(frame: frame)
            }
            return returnArray
        } else {
            let returnArray = self
            self = FrameArray()
            return returnArray
        }
    }

    mutating func _claim(fromStart: Int, existingLength: Int, removeClaimedFrames: Bool) -> Bool {
        let availableBytes = existingLength
        var bytesToClaim = fromStart
        guard bytesToClaim <= availableBytes else {
            return false
        }

        iterateMutableFrames { frame in
            let availableBytesInFrame = frame.unclaimedLength
            if bytesToClaim >= availableBytesInFrame {
                // Claim full frame
                _ = frame.claim(fromStart: availableBytesInFrame)
                bytesToClaim -= availableBytesInFrame
                if removeClaimedFrames {
                    frame.finalize(success: true)
                    return .removeFrameAndContinue
                }
                return .continueIterating
            } else {
                _ = frame.claim(fromStart: bytesToClaim)
                bytesToClaim = 0
                return .stopIterating
            }
        }
        return true
    }

    public mutating func claim(fromStart: Int, removeClaimedFrames: Bool) -> Bool {
        _claim(fromStart: fromStart, existingLength: self.unclaimedLength, removeClaimedFrames: removeClaimedFrames)
    }

    /// Removes and returns the leading frames holding up to `maximumByteCount` bytes, splitting the frame that
    /// crosses the limit.
    ///
    /// The work is proportional to the frames returned, not to the frames held, so draining a little from a
    /// long array stays cheap.
    public mutating func drainArray(maximumByteCount: Int) -> FrameArray {
        // Count the whole frames that fit. When they reach the end, or only empty frames follow them, the
        // whole array is returned.
        let count = frames.count
        var wholeFrameCount = 0
        var wholeFrameBytes = 0
        while wholeFrameCount < count, wholeFrameBytes < maximumByteCount {
            let frameLength = frames[wholeFrameCount].unclaimedLength
            guard wholeFrameBytes + frameLength <= maximumByteCount else { break }
            wholeFrameBytes += frameLength
            wholeFrameCount &+= 1
        }
        var trailingIndex = wholeFrameCount
        if wholeFrameBytes == maximumByteCount {
            while trailingIndex < count, frames[trailingIndex].unclaimedLength == 0 {
                trailingIndex &+= 1
            }
        }
        if trailingIndex == count {
            let returnArray = self
            self = FrameArray()
            return returnArray
        }

        var returnArray = FrameArray(capacity: wholeFrameCount + 1)
        for _ in 0..<wholeFrameCount {
            returnArray.add(frame: frames.removeFirst())
        }
        // The first frame left crosses the limit unless the whole frames filled it exactly, so split it.
        if wholeFrameBytes < maximumByteCount {
            let firstFrameLength = frames[0].unclaimedLength
            let partialBytesToReturn = maximumByteCount - wholeFrameBytes
            let partialBytesToKeep = firstFrameLength - partialBytesToReturn

            // The new split frame should allocate the smaller of the two sizes to avoid large allocations
            if partialBytesToReturn < partialBytesToKeep {
                // In this case, the new split frame is the one we return
                var splitFrame = Frame(count: partialBytesToReturn)
                let bytesCopied = frames[0].copyInto(&splitFrame, length: partialBytesToReturn)
                precondition(bytesCopied == partialBytesToReturn)

                // Claim from the start of the original frame
                let claimed = frames[0].claim(fromStart: partialBytesToReturn)
                precondition(claimed)

                // Return the new frame
                returnArray.add(frame: splitFrame)
            } else {
                // In this case, the new split frame is the one we keep
                var splitFrame = Frame(count: partialBytesToKeep)
                let bytesCopied = frames[0].copyInto(
                    &splitFrame,
                    fromOffset: partialBytesToReturn,
                    length: partialBytesToKeep
                )
                precondition(bytesCopied == partialBytesToKeep)

                // Claim from the end of the original frame
                let claimed = frames[0].claim(fromStart: 0, fromEnd: partialBytesToKeep)
                precondition(claimed)

                // Swap the new frame with the original frame
                swap(&splitFrame, &frames[0])

                // Return the split frame (which is really the original frame now)
                returnArray.add(frame: splitFrame)
            }
        }
        return returnArray
    }

    public mutating func finalizeAllFramesAsFailed() {
        // An empty array has nothing to finalize, and whatever storage it kept goes with its owner.
        guard !frames.isEmpty else { return }
        let count = frames.count
        for index in 0..<count {
            frames[index].finalize(success: false)
        }
        frames = .init()
    }

    public var unclaimedLength: Int {
        var length = 0
        iterateImmutableFrames { frame in
            length += frame.unclaimedLength
            return true
        }
        return length
    }

    /// Whether the frames hold at least `minimum` unclaimed bytes. Stops at the frame that reaches it, so the work
    /// is proportional to `minimum`, not to the frames held.
    public func hasUnclaimedLength(atLeast minimum: Int) -> Bool {
        guard minimum > 0 else { return true }
        var length = 0
        iterateImmutableFrames { frame in
            length += frame.unclaimedLength
            return length < minimum
        }
        return length >= minimum
    }

    public var connectionComplete: Bool {
        var connectionComplete = false
        iterateImmutableFrames { frame in
            if frame.connectionComplete {
                connectionComplete = true
                return false
            }
            return true
        }
        return connectionComplete
    }
}

@_spi(ProtocolProvider)
@available(Network 0.1.0, *)
extension NetworkUniqueDeque where Element: ~Copyable {
    @discardableResult
    @inline(always)
    mutating func fastRemove(at index: Int) -> Element {
        if index == 0 {
            return removeFirst()
        }
        return remove(at: index)
    }
}
