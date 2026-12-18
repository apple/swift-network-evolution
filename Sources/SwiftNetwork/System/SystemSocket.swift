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

enum SocketType: CUnsignedInt, Sendable {
    case stream
    case datagram
    case raw

    #if !NETWORK_STANDALONE
    var socketType: Int32 {
        switch self {
        case .stream:
            #if os(Linux) && canImport(Glibc)
            return CInt(SOCK_STREAM.rawValue)
            #else
            return SOCK_STREAM
            #endif
        case .datagram:
            #if os(Linux) && canImport(Glibc)
            return CInt(SOCK_DGRAM.rawValue)
            #else
            return SOCK_DGRAM
            #endif
        case .raw:
            #if os(Linux) && canImport(Glibc)
            return CInt(SOCK_RAW.rawValue)
            #else
            return SOCK_RAW
            #endif
        }
    }
    #endif  // Embedded - #if !NETWORK_EMBEDDED

}

/// A type that creates a cross-platform socket.
// Availability due to Swift's typed throws (`throws(NetworkError)`) and `IPAddress`
@available(anyAppleOS 26, *)
class SystemSocket {

    /// Socket file descriptor
    private var sockfd: CInt = -1

    convenience init(
        protocolFamily: AddressFamily,
        sockType: SocketType,
        protocolSubType: Int32,
        nonBlocking: Bool = false
    ) throws(NetworkError) {
        try self.init(
            rawProtocolFamily: CInt(protocolFamily.rawValue),
            sockType: sockType,
            protocolSubType: protocolSubType,
            nonBlocking: nonBlocking
        )
    }

    /// Creates a socket in a protocol family that AddressFamily has no case for.
    init(
        rawProtocolFamily: CInt,
        sockType: SocketType,
        protocolSubType: Int32,
        nonBlocking: Bool = false
    ) throws(NetworkError) {

        self.sockfd = try SystemSocket.createSocket(
            protocolFamily: rawProtocolFamily,
            sockType: sockType,
            protocolSubType: protocolSubType
        )
        #if !NETWORK_STANDALONE
        if nonBlocking {
            try self.setSocketAsNonBlocking()
        }

        // Make sure the file descriptor is valid
        guard self.sockfd > 0 else {
            Logger.system.error("File descriptor is bad, could not create socket")
            throw NetworkError.posix(EINVAL)
        }
        #endif
    }

    /// Takes ownership of a socket that's already connected, such as one a listener accepted. The
    /// socket closes when this object goes away, and also when this initializer throws after it
    /// has taken the socket.
    init(adopting descriptor: CInt) throws(NetworkError) {
        // The rest of this class treats descriptor 0 as invalid.
        guard descriptor > 0 else { throw NetworkError.posix(EBADF) }
        self.sockfd = descriptor
        #if !NETWORK_STANDALONE
        try self.setSocketAsNonBlocking()
        #endif
    }

    #if canImport(Darwin)
    var isIPv6Socket: Bool? {
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let result = withUnsafeMutablePointer(to: &storage) { pointer in
            unsafe pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                unsafe getsockname(self.sockfd, $0, &length)
            }
        }
        guard result == 0 else { return nil }
        switch CInt(storage.ss_family) {
        case AF_INET6: return true
        case AF_INET: return false
        default: return nil
        }
    }
    #endif

    #if canImport(Darwin)
    /// Returns the IP address and port the socket is bound to, or nil if it has none.
    func boundIPAddress() -> (address: any IPAddress, port: UInt16)? {
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let result = withUnsafeMutablePointer(to: &storage) { pointer in
            unsafe pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                unsafe getsockname(self.sockfd, $0, &length)
            }
        }
        guard result == 0 else { return nil }
        return withUnsafePointer(to: &storage) { pointer -> (address: any IPAddress, port: UInt16)? in
            switch unsafe CInt(pointer.pointee.ss_family) {
            // Both address types take their bytes in network order.
            case AF_INET:
                return unsafe pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    let bytes = unsafe withUnsafeBytes(of: $0.pointee.sin_addr) { unsafe Array($0) }
                    guard let address = IPv4Address(bytes) else { return nil }
                    return unsafe (address, UInt16(bigEndian: $0.pointee.sin_port))
                }
            case AF_INET6:
                return unsafe pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    let bytes = unsafe withUnsafeBytes(of: $0.pointee.sin6_addr) { unsafe Array($0) }
                    guard let address = IPv6Address(bytes) else { return nil }
                    return unsafe (address, UInt16(bigEndian: $0.pointee.sin6_port))
                }
            default:
                return nil
            }
        }
    }
    #endif

    /// Creates the actual cross-platform descriptor.
    private static func createSocket(
        protocolFamily: CInt,
        sockType: SocketType,
        protocolSubType: Int32
    ) throws(NetworkError) -> CInt {
        #if os(Linux)
        return try System.syscall(blocking: false) {
            sysSocket(protocolFamily, sockType.socketType, protocolSubType)
        }.result
        #elseif !NETWORK_STANDALONE
        let descriptor = socket(protocolFamily, sockType.socketType, protocolSubType)
        if descriptor < 0 {
            // Report what socket returned, such as EPROTONOSUPPORT for a family the kernel lacks.
            throw NetworkError.posix(errno)
        }
        return descriptor
        #else  // Embedded case - TODO
        return 0
        #endif
    }

    #if !NETWORK_STANDALONE
    public func withFileDescriptor<ReturnType>(_ body: (CInt) throws -> ReturnType) rethrows -> ReturnType {
        try body(self.sockfd)
    }

    /// Optionally sets the socket as non-blocking.
    private func setSocketAsNonBlocking() throws(NetworkError) {
        guard self.sockfd > 0 else {
            Logger.system.error("File descriptor is bad, cannot set non-blocking")
            throw NetworkError.posix(EINVAL)
        }
        try System.setNonBlocking(socket: self.sockfd)
    }

    #if !NETWORK_PRIVATE
    /// Connects the socket to a remote address and port.
    ///
    /// - Parameters:
    ///   - address: The remote `IPAddress` to connect to.
    ///   - port: The remote port to connect to.
    ///   - interfaceIndex: On Darwin, the source interface for connectx, which scopes the
    ///     connection to that interface. Zero means any interface.
    ///   - scopeID: The IPv6 scope ID for a link-local or interface-local address. Zero means none.
    ///   - source: On Darwin, the local address and port for connectx to bind. Nil leaves the
    ///     choice to the kernel. Elsewhere, bind the socket before you connect instead.
    ///   - flags: On Darwin, the connectx flags, such as CONNECT_RESUME_ON_READ_WRITE for TCP Fast
    ///     Open.
    public func connectSocket(
        to address: any IPAddress,
        port: UInt16,
        interfaceIndex: Int,
        scopeID: UInt32,
        source: (address: any IPAddress, port: UInt16)? = nil,
        flags: UInt32 = 0
    ) throws(NetworkError) -> Bool {
        guard self.sockfd > 0 else {
            Logger.system.error("File descriptor is bad, cannot connect socket")
            throw NetworkError.posix(EINVAL)
        }
        return unsafe try address.withSockAddr(port: port, scopeID: scopeID) { (ptr, size) in
            #if canImport(Darwin)
            guard let source else {
                return unsafe try System.connectx(
                    descriptor: self.sockfd,
                    addr: ptr,
                    size: socklen_t(size),
                    interfaceIndex: UInt32(truncatingIfNeeded: interfaceIndex),
                    flags: flags
                )
            }
            return unsafe try source.address.withSockAddr(port: source.port) { (sourcePtr, sourceSize) in
                unsafe try System.connectx(
                    descriptor: self.sockfd,
                    addr: ptr,
                    size: socklen_t(size),
                    interfaceIndex: UInt32(truncatingIfNeeded: interfaceIndex),
                    flags: flags,
                    sourceAddr: sourcePtr,
                    sourceSize: socklen_t(sourceSize)
                )
            }
            #else
            return unsafe try System.connect(descriptor: self.sockfd, addr: ptr, size: socklen_t(size))
            #endif
        }
    }

    /// Connects the socket to the Unix-domain socket at `path`.
    ///
    /// Returns false when the connect is still in progress.
    public func connectSocket(toPath path: String) throws(NetworkError) -> Bool {
        guard self.sockfd > 0 else {
            Logger.system.error("File descriptor is bad, cannot connect socket")
            throw NetworkError.posix(EINVAL)
        }
        var address = sockaddr_un()
        #if canImport(Darwin)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        address.sun_family = sa_family_t(AF_UNIX)
        // withUTF8 is mutating, so it needs a variable. It copies straight from the string's
        // storage, and sun_path needs room for the terminating NUL.
        var path = path
        let pathFits = path.withUTF8 { utf8 in
            guard utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return false }
            withUnsafeMutableBytes(of: &address.sun_path) { unsafe $0.copyBytes(from: utf8) }
            return true
        }
        guard pathFits else {
            throw NetworkError.posix(ENAMETOOLONG)
        }
        let descriptor = self.sockfd
        let result = withUnsafePointer(to: &address) { pointer in
            unsafe pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                Result { () throws(NetworkError) in
                    unsafe try System.connect(
                        descriptor: descriptor,
                        addr: socketAddress,
                        size: socklen_t(MemoryLayout<sockaddr_un>.size)
                    )
                }
            }
        }
        return try result.get()
    }

    /// Binds the socket to an address and port.
    ///
    /// Wraps a call to the system `bind` function.
    public func bindSocket(address: any IPAddress, port: UInt16) throws {
        guard self.sockfd > 0 else {
            Logger.system.error("File descriptor is bad, cannot bind socket")
            throw NetworkError.posix(EINVAL)
        }
        let _ = unsafe try address.withSockAddr(port: port) { (ptr, size) in
            unsafe try System.bind(descriptor: self.sockfd, ptr: ptr, bytes: size)
        }
    }

    /// Connects the socket to a remote address.
    ///
    /// - Parameter address: The remote `IPAddress` to connect to.
    public func connectSocket(to address: any IPAddress) throws(NetworkError) -> Bool {
        guard self.sockfd > 0 else {
            Logger.system.error("File descriptor is bad, cannot connect socket")
            throw NetworkError.posix(EINVAL)
        }
        return unsafe try address.withSockAddr { (ptr, size) in
            unsafe try System.connect(descriptor: self.sockfd, addr: ptr, size: socklen_t(size))
        }
    }

    /// Binds the socket.
    ///
    /// Wraps a call to the system `bind` function.
    public func bindSocket(address: any IPAddress, bytes: Int) throws {
        guard self.sockfd > 0 else {
            Logger.system.error("File descriptor is bad, cannot bind socket")
            throw NetworkError.posix(EINVAL)
        }
        let _ = unsafe try address.withSockAddr { (ptr, size) in
            unsafe try System.bind(descriptor: self.sockfd, ptr: ptr, bytes: bytes)
        }
    }
    #endif

    /// Reads from the socket up to the specified length into the buffer.
    public func read(buffer: UnsafeMutableRawPointer, size: Int) throws -> Int {
        guard self.sockfd > 0 else {
            Logger.system.error("File descriptor is bad, cannot read from socket")
            throw NetworkError.posix(EINVAL)
        }
        return unsafe try System.read(descriptor: self.sockfd, pointer: buffer, size: size).result
    }

    func readIOResult(buffer: UnsafeMutableRawPointer, size: Int) throws(NetworkError) -> IOResult<Int> {
        guard self.sockfd > 0 else {
            throw NetworkError.posix(EINVAL)
        }
        return switch unsafe try System.read(descriptor: self.sockfd, pointer: buffer, size: size) {
        case .processed(let value): .processed(Int(value))
        case .wouldBlock(let value): .wouldBlock(Int(value))
        }
    }

    /// Performs a basic read on a socket. Use this only for control or routing sockets, not for data read from the actual network.
    public func platformRead(buffer: UnsafeMutableRawPointer, size: Int) throws -> Int {
        guard self.sockfd > 0 else {
            Logger.system.error("File descriptor is bad, cannot read from socket")
            throw NetworkError.posix(EINVAL)
        }
        return unsafe sysRead(self.sockfd, buffer, size)
    }

    /// Writes a buffer to the socket up to the specified length.
    public func write(buffer: UnsafeRawPointer, size: Int) throws -> Int {
        guard self.sockfd > 0 else {
            Logger.system.error("File descriptor is bad, cannot write to socket")
            throw NetworkError.posix(EINVAL)
        }
        return unsafe try System.write(descriptor: self.sockfd, pointer: buffer, size: size)
    }

    /// Writes a buffer to the socket, and tells a write that would block apart from one that wrote
    /// zero bytes. `write(buffer:size:)` returns 0 for both.
    func writeIOResult(buffer: UnsafeRawPointer, size: Int) throws(NetworkError) -> IOResult<Int> {
        guard self.sockfd > 0 else {
            throw NetworkError.posix(EINVAL)
        }
        return try System.syscall(blocking: true) {
            unsafe sysWrite(self.sockfd, buffer, size)
        }
    }

    /// Performs a basic write on a socket. Use this only for control or routing sockets, not for data sent to the actual network.
    public func platformWrite(buffer: UnsafeRawPointer, size: Int) throws -> Int {
        guard self.sockfd > 0 else {
            Logger.system.error("File descriptor is bad, cannot write to socket")
            throw NetworkError.posix(EINVAL)
        }
        return unsafe sysWrite(self.sockfd, buffer, size)
    }

    /// Sends a message header on a control socket.
    ///
    /// Use this to send a `msghdr` structure on the socket.
    public func sendmsg(msgHdr: UnsafePointer<msghdr>, flags: CInt) throws -> Int {
        guard self.sockfd > 0 else {
            Logger.system.error("File descriptor is bad, cannot send a message on a socket")
            throw NetworkError.posix(EINVAL)
        }
        return unsafe try System.sendmsg(descriptor: self.sockfd, msgHdr: msgHdr, flags: flags).result
    }

    /// Receives a message buffer on a control socket.
    public func recvmsg(msgHdr: UnsafeMutablePointer<msghdr>, flags: CInt) throws -> Int {
        guard self.sockfd > 0 else {
            Logger.system.error("File descriptor is bad, cannot receive a message on a socket")
            throw NetworkError.posix(EINVAL)
        }
        return unsafe try System.recvmsg(descriptor: self.sockfd, msgHdr: msgHdr, flags: flags).result
    }

    /// Receives one message, and tells a receive that would block apart from an empty datagram.
    /// `recvmsg(msgHdr:flags:)` returns 0 for both.
    func recvmsgIOResult(msgHdr: UnsafeMutablePointer<msghdr>) throws(NetworkError) -> IOResult<Int> {
        guard self.sockfd > 0 else {
            throw NetworkError.posix(EINVAL)
        }
        return unsafe try System.recvmsg(descriptor: self.sockfd, msgHdr: msgHdr, flags: 0)
    }

    /// Sends one message, and tells a send that would block apart from one that sent zero bytes.
    /// `sendmsg(msgHdr:flags:)` returns 0 for both.
    func sendmsgIOResult(msgHdr: UnsafePointer<msghdr>) throws(NetworkError) -> IOResult<Int> {
        guard self.sockfd > 0 else {
            throw NetworkError.posix(EINVAL)
        }
        return unsafe try System.sendmsg(descriptor: self.sockfd, msgHdr: msgHdr, flags: 0)
    }

    // MARK: - Socket options

    /// Set a fixed-size socket option value.
    public func setSocketOption<T>(level: CInt, name: CInt, value: T) throws(NetworkError) {
        guard self.sockfd > 0 else { throw NetworkError.posix(EINVAL) }
        var copy = value
        let size = socklen_t(MemoryLayout<T>.size)
        let result = withUnsafePointer(to: &copy) { ptr -> CInt in
            unsafe ptr.withMemoryRebound(to: UInt8.self, capacity: Int(size)) { rebound in
                unsafe setsockopt(self.sockfd, level, name, rebound, size)
            }
        }
        if result != 0 {
            throw NetworkError.posix(errno)
        }
    }

    /// Set a socket option to the bytes of `bytes`, for an option whose value isn't a fixed-size
    /// type, such as a list of TLVs.
    public func setSocketOption(level: CInt, name: CInt, bytes: [UInt8]) throws(NetworkError) {
        guard self.sockfd > 0 else { throw NetworkError.posix(EINVAL) }
        let result = bytes.withUnsafeBytes { buffer in
            unsafe setsockopt(self.sockfd, level, name, buffer.baseAddress, socklen_t(buffer.count))
        }
        if result != 0 {
            throw NetworkError.posix(errno)
        }
    }

    /// Get a fixed-size socket option value.
    public func getSocketOption<T>(level: CInt, name: CInt, defaultValue: T) throws(NetworkError) -> T {
        guard self.sockfd > 0 else { throw NetworkError.posix(EINVAL) }
        var value = defaultValue
        var size = socklen_t(MemoryLayout<T>.size)
        let result = withUnsafeMutablePointer(to: &value) { ptr -> CInt in
            unsafe ptr.withMemoryRebound(to: UInt8.self, capacity: Int(size)) { rebound in
                unsafe getsockopt(self.sockfd, level, name, rebound, &size)
            }
        }
        if result != 0 {
            throw NetworkError.posix(errno)
        }
        return value
    }

    /// Read pending socket error via SO_ERROR (and clear it). Returns 0 if no error.
    public func getSocketError() -> CInt {
        guard let error = try? getSocketOption(level: SOL_SOCKET, name: SO_ERROR, defaultValue: CInt(0)) else {
            return 0
        }
        return error
    }

    #if canImport(Darwin)
    /// Number of bytes available to read in the socket receive buffer (Darwin only).
    public func availableBytesToRead() -> Int {
        guard let value: CInt = try? getSocketOption(level: SOL_SOCKET, name: SO_NREAD, defaultValue: 0) else {
            return 0
        }
        return Int(value)
    }
    #else
    /// Number of bytes available to read in the socket receive buffer (Linux: FIONREAD).
    public func availableBytesToRead() -> Int {
        guard self.sockfd > 0 else { return 0 }
        var value: CInt = 0
        let result = unsafe ioctl(self.sockfd, UInt(FIONREAD), &value)
        return result == 0 ? Int(value) : 0
    }
    #endif

    public func getReceiveBufferSize() -> CInt {
        guard let size = try? getSocketOption(level: SOL_SOCKET, name: SO_RCVBUF, defaultValue: CInt(0)) else {
            return 0
        }
        return size
    }

    public func getSendBufferSize() -> CInt {
        guard let size = try? getSocketOption(level: SOL_SOCKET, name: SO_SNDBUF, defaultValue: CInt(0)) else {
            return 0
        }
        return size
    }

    public func setReceiveBufferSize(_ bytes: CInt) throws(NetworkError) {
        try setSocketOption(level: SOL_SOCKET, name: SO_RCVBUF, value: bytes)
    }

    public func setSendBufferSize(_ bytes: CInt) throws(NetworkError) {
        try setSocketOption(level: SOL_SOCKET, name: SO_SNDBUF, value: bytes)
    }

    public func setReceiveLowWatermark(_ bytes: CInt) throws(NetworkError) {
        try setSocketOption(level: SOL_SOCKET, name: SO_RCVLOWAT, value: bytes)
    }

    public func setSendLowWatermark(_ bytes: CInt) throws(NetworkError) {
        try setSocketOption(level: SOL_SOCKET, name: SO_SNDLOWAT, value: bytes)
    }

    public func setNoDelay(_ enabled: Bool) throws(NetworkError) {
        let value: CInt = enabled ? 1 : 0
        try setSocketOption(level: CInt(IPPROTO_TCP), name: TCP_NODELAY, value: value)
    }

    public func setKeepalive(enabled: Bool, idleTime: UInt32, interval: UInt32, count: UInt32) throws(NetworkError) {
        let on: CInt = enabled ? 1 : 0
        try setSocketOption(level: SOL_SOCKET, name: SO_KEEPALIVE, value: on)
        if !enabled { return }
        if idleTime > 0 {
            #if canImport(Darwin)
            try setSocketOption(level: CInt(IPPROTO_TCP), name: TCP_KEEPALIVE, value: CInt(idleTime))
            #else
            try setSocketOption(level: CInt(IPPROTO_TCP), name: TCP_KEEPIDLE, value: CInt(idleTime))
            #endif
        }
        if interval > 0 {
            try setSocketOption(level: CInt(IPPROTO_TCP), name: TCP_KEEPINTVL, value: CInt(interval))
        }
        if count > 0 {
            try setSocketOption(level: CInt(IPPROTO_TCP), name: TCP_KEEPCNT, value: CInt(count))
        }
    }

    /// Set the maximum segment size (TCP_MAXSEG). Portable.
    public func setMaximumSegmentSize(_ mss: UInt32) throws(NetworkError) {
        try setSocketOption(level: CInt(IPPROTO_TCP), name: TCP_MAXSEG, value: CInt(mss))
    }

    /// Set TCP_NOTSENT_LOWAT — reduce send-side buffering for latency-sensitive
    /// flows. Portable (Darwin and Linux both define TCP_NOTSENT_LOWAT).
    public func setNotSentLowWatermark(_ bytes: UInt32) throws(NetworkError) {
        #if canImport(Darwin) || canImport(Glibc) || canImport(Android)
        try setSocketOption(level: CInt(IPPROTO_TCP), name: TCP_NOTSENT_LOWAT, value: CInt(bytes))
        #else
        throw NetworkError.posix(ENOTSUP)
        #endif
    }

    #if canImport(Darwin)
    /// SO_NOSIGPIPE — fail a write to a closed peer with EPIPE instead of raising SIGPIPE.
    /// Darwin-only. Linux has no such socket option. It needs MSG_NOSIGNAL on each send, which
    /// this package doesn't pass.
    public func setNoSigPipe(_ enabled: Bool) throws(NetworkError) {
        let value: CInt = enabled ? 1 : 0
        try setSocketOption(level: SOL_SOCKET, name: SO_NOSIGPIPE, value: value)
    }

    /// TCP_NOPUSH — delay sending small segments (Darwin-only; Linux has TCP_CORK
    /// with different semantics, not wired here).
    public func setNoPush(_ enabled: Bool) throws(NetworkError) {
        let value: CInt = enabled ? 1 : 0
        try setSocketOption(level: CInt(IPPROTO_TCP), name: TCP_NOPUSH, value: value)
    }

    /// TCP_NOOPT — disable all TCP options in outgoing segments. Darwin-only.
    public func setNoOptions(_ enabled: Bool) throws(NetworkError) {
        let value: CInt = enabled ? 1 : 0
        try setSocketOption(level: CInt(IPPROTO_TCP), name: TCP_NOOPT, value: value)
    }

    /// TCP_SENDMOREACKS — disable ACK stretching. Darwin-only.
    public func setSendMoreAcks(_ enabled: Bool) throws(NetworkError) {
        let value: CInt = enabled ? 1 : 0
        try setSocketOption(level: CInt(IPPROTO_TCP), name: TCP_SENDMOREACKS, value: value)
    }

    /// TCP_RXT_FINDROP — drop connection after unacked FIN. Darwin-only.
    public func setRetransmitFinDrop(_ enabled: Bool) throws(NetworkError) {
        let value: CInt = enabled ? 1 : 0
        try setSocketOption(level: CInt(IPPROTO_TCP), name: TCP_RXT_FINDROP, value: value)
    }
    #endif

    /// Reuse the local port via SO_REUSEPORT.
    public func setReusableLocalPort(_ enabled: Bool) throws(NetworkError) {
        let value: CInt = enabled ? 1 : 0
        try setSocketOption(level: SOL_SOCKET, name: SO_REUSEPORT, value: value)
    }

    deinit {
        close(self.sockfd)
    }
    #endif  // !Embedded
}

#if !NETWORK_PRIVATE && !NETWORK_STANDALONE
// Availability due to Swift's typed throws (`throws(NetworkError)`) and `IPAddress`/`IPv4Address`/`IPv6Address`/`NetlinkAddress`
@available(anyAppleOS 26, *)
extension IPAddress {
    func withSockAddr<T>(_ body: (UnsafePointer<sockaddr>, Int) throws -> T) throws(NetworkError) -> T {
        unsafe try self.withSockAddr(port: 0, body)
    }

    func withSockAddr<T>(
        port: UInt16,
        scopeID: UInt32 = 0,
        _ body: (UnsafePointer<sockaddr>, Int) throws -> T
    ) throws(NetworkError) -> T {
        do {
            if self.addressFamily == .ipv4, let v4Address = self as? IPv4Address {
                var sockaddr4 = sockaddr_in()
                #if canImport(Darwin)
                sockaddr4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                #endif  // Darwin
                sockaddr4.sin_addr = in_addr(s_addr: v4Address.address)
                sockaddr4.sin_family = sa_family_t(AF_INET)
                sockaddr4.sin_port = port.bigEndian
                return try withUnsafeBytes(of: sockaddr4) { p in
                    unsafe try p.withMemoryRebound(
                        to: sockaddr.self,
                        { buffer in
                            unsafe try body(buffer.baseAddress!, p.count)
                        }
                    )
                }
            } else if addressFamily == .ipv6, let v6Address = self as? IPv6Address {
                var sockaddr6 = sockaddr_in6()
                #if canImport(Glibc)
                unsafe sockaddr6.sin6_addr.__in6_u.__u6_addr32 = v6Address.address
                #elseif canImport(Musl)
                unsafe sockaddr6.sin6_addr.__in6_union.__s6_addr32 = v6Address.address
                #elseif canImport(Android)
                unsafe sockaddr6.sin6_addr.in6_u.u6_addr32 = v6Address.address
                #elseif canImport(Darwin)
                sockaddr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                unsafe sockaddr6.sin6_addr.__u6_addr.__u6_addr32 = v6Address.address
                #endif
                sockaddr6.sin6_family = sa_family_t(AF_INET6)
                sockaddr6.sin6_port = port.bigEndian
                sockaddr6.sin6_scope_id = scopeID
                return try withUnsafeBytes(of: sockaddr6) { p in
                    unsafe try p.withMemoryRebound(
                        to: sockaddr.self,
                        { buffer in
                            unsafe try body(buffer.baseAddress!, p.count)
                        }
                    )
                }
            } else if addressFamily == .route, let netlinkAddress = self as? NetlinkAddress {
                return try withUnsafeBytes(of: netlinkAddress.address) { p in
                    unsafe try p.withMemoryRebound(
                        to: sockaddr.self,
                        { buffer in
                            unsafe try body(buffer.baseAddress!, p.count)
                        }
                    )
                }
            } else {
                Logger.system.error("Sockaddr not a valid address family, invalid unsafe pointer")
                throw NetworkError.posix(EINVAL)
            }
        } catch {
            let e = errno
            throw NetworkError.posix(e)
        }
    }
}
#endif
