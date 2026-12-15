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

#if os(Linux) || os(Android)
#if canImport(Glibc)
import Glibc
internal import SwiftNetworkLinuxShim
#elseif canImport(Android)
import Android
#elseif canImport(Musl)
import Musl
internal import SwiftNetworkLinuxShim
#endif
#elseif !NETWORK_STANDALONE
import Darwin
#endif

/**
 * System APIs and system call wrapper support
 */

#if !NETWORK_STANDALONE || NETWORK_DRIVERKIT
#if !NETWORK_DRIVERKIT
let sysIoctl: @convention(c) (CInt, CUnsignedLong, UnsafeMutableRawPointer) -> CInt = unsafe ioctl
#endif
let sysSocket: @convention(c) (CInt, CInt, CInt) -> CInt = socket
#if !NETWORK_DRIVERKIT
let sysFcntl: @Sendable @convention(c) (CInt, CInt, CInt) -> CInt = { fcntl($0, $1, $2) }
#endif
let sysConnect = unsafe connect
#if canImport(Darwin)
let sysConnectx = unsafe connectx
#endif  // canImport(Darwin)
let sysWrite = unsafe write
let sysRead = unsafe read
let sysBind = unsafe bind
#if canImport(Android)
let sysRecvMsg: @convention(c) (CInt, UnsafeMutablePointer<msghdr>, CInt) -> ssize_t = unsafe recvmsg
let sysSendMsg: @convention(c) (CInt, UnsafePointer<msghdr>, CInt) -> ssize_t = unsafe sendmsg
#else
let sysRecvMsg: @convention(c) (CInt, UnsafeMutablePointer<msghdr>?, CInt) -> ssize_t = unsafe recvmsg
let sysSendMsg: @convention(c) (CInt, UnsafePointer<msghdr>?, CInt) -> ssize_t = unsafe sendmsg
let sysIfNameToIndex: @convention(c) (UnsafePointer<CChar>?) -> CUnsignedInt = unsafe if_nametoindex
#endif
#endif

#if os(Linux)
// if_indextoname is not in the Glibc Swift interface so it's bridged from c
let sysIfIndexToName: @convention(c) (CInt, UnsafeMutablePointer<CChar>?) -> UnsafeMutablePointer<CChar>? =
    unsafe SwiftNetworkLinuxShim_if_indextoname
#elseif canImport(Android) && !NETWORK_STANDALONE
// No need for this alias on Android
#elseif !NETWORK_STANDALONE || NETWORK_DRIVERKIT
let sysIfIndexToName: @convention(c) (UInt32, UnsafeMutablePointer<CChar>?) -> UnsafeMutablePointer<CChar>? =
    unsafe if_indextoname
#endif

/// A result for an IO operation that was done on a non-blocking resource.
internal enum IOResult<T: Equatable>: Equatable {

    /// Signals that the IO operation could not be completed as otherwise we would need to block.
    case wouldBlock(T)

    /// Signals that the IO operation was completed.
    case processed(T)
}

extension IOResult where T: FixedWidthInteger {
    var result: T {
        switch self {
        case .processed(let value):
            return value
        case .wouldBlock(_):
            return 0
        }
    }
}

// Availability due to Swift's typed throws (`throws(NetworkError)`)
@available(anyAppleOS 26, *)
extension System {

    #if !NETWORK_STANDALONE || NETWORK_DRIVERKIT

    @inline(always)
    @discardableResult
    static func syscallForbiddingEINVAL<T: FixedWidthInteger>(
        where function: String = #function,
        _ body: () throws(NetworkError) -> T
    )
        throws(NetworkError) -> IOResult<T>
    {
        while true {
            let res = try body()
            if res == -1 {
                #if NETWORK_DRIVERKIT
                let err = get_errno()
                #else
                let err = errno
                #endif
                switch err {
                case EINTR:
                    continue
                case EWOULDBLOCK:
                    return .wouldBlock(0)
                default:
                    throw NetworkError.posix(err)
                }
            }
            return .processed(res)
        }
    }

    @inline(always)
    @discardableResult
    static func syscall<T: FixedWidthInteger>(
        blocking: Bool,
        where function: String = #function,
        _ body: () throws(NetworkError) -> T
    ) throws(NetworkError) -> IOResult<T> {
        while true {
            let res = try body()
            if res == -1 {
                #if NETWORK_DRIVERKIT
                let err = get_errno()
                #else
                let err = errno
                #endif
                switch (err, blocking) {
                case (EINTR, _):
                    continue
                case (EWOULDBLOCK, true):
                    return .wouldBlock(0)
                default:
                    throw NetworkError.posix(err)
                }
            }
            return .processed(res)
        }
    }

    @inline(always)
    @discardableResult
    static func syscallOptional<T>(
        where function: String = #function,
        _ body: () throws(NetworkError) -> UnsafeMutablePointer<T>?
    )
        throws -> UnsafeMutablePointer<T>?
    {
        while true {
            #if NETWORK_DRIVERKIT
            set_errno(0)
            #else
            errno = 0
            #endif
            if let res = unsafe try body() {
                return unsafe res
            } else {
                #if NETWORK_DRIVERKIT
                let err = get_errno()
                #else
                let err = errno
                #endif
                switch err {
                case 0:
                    return nil
                case EINTR:
                    continue
                default:
                    throw NetworkError.posix(err)
                }
            }
        }
    }

    @inline(never)
    static func read(
        descriptor: CInt,
        pointer: UnsafeMutableRawPointer,
        size: size_t
    ) throws(NetworkError) -> IOResult<ssize_t> {
        try System.syscallForbiddingEINVAL {
            unsafe sysRead(descriptor, pointer, size)
        }
    }

    @inline(never)
    static func write(descriptor: CInt, pointer: UnsafeRawPointer, size: Int) throws(NetworkError) -> Int {
        try syscall(blocking: true) {
            unsafe sysWrite(descriptor, pointer, size)
        }.result
    }

    @inline(never)
    static func connect(descriptor: CInt, addr: UnsafePointer<sockaddr>, size: socklen_t) throws(NetworkError) -> Bool {
        do {
            _ = try syscall(blocking: false) {
                unsafe sysConnect(descriptor, addr, size)
            }
            return true
        } catch {
            #if NETWORK_DRIVERKIT
            let errCode = get_errno()
            #else
            let errCode = errno
            #endif
            if errCode == EINPROGRESS {
                return false
            }
            throw NetworkError.posix(errCode)
        }
    }

    #if canImport(Darwin)
    @inline(never)
    static func connectx(
        descriptor: CInt,
        addr: UnsafePointer<sockaddr>,
        size: socklen_t,
        interfaceIndex: UInt32,
        flags: UInt32 = 0,
        sourceAddr: UnsafePointer<sockaddr>? = nil,
        sourceSize: socklen_t = 0
    ) throws(NetworkError) -> Bool {
        var endpoints = unsafe sa_endpoints_t()
        unsafe endpoints.sae_srcif = interfaceIndex
        unsafe endpoints.sae_srcaddr = sourceAddr
        unsafe endpoints.sae_srcaddrlen = sourceSize
        unsafe endpoints.sae_dstaddr = addr
        unsafe endpoints.sae_dstaddrlen = size
        do {
            try withUnsafePointer(to: &endpoints) { endpointsPtr in
                _ = try syscall(blocking: false) {
                    unsafe sysConnectx(
                        descriptor,
                        endpointsPtr,
                        sae_associd_t(SAE_ASSOCID_ANY),
                        flags,
                        nil,
                        0,
                        nil,
                        nil
                    )
                }
            }
            return true
        } catch {
            #if NETWORK_DRIVERKIT
            let errCode = get_errno()
            #else
            let errCode = errno
            #endif
            if errCode == EINPROGRESS {
                return false
            }
            throw NetworkError.posix(errCode)
        }
    }
    #endif  // canImport(Darwin)

    static func bind(descriptor: CInt, ptr: UnsafePointer<sockaddr>, bytes: Int) throws(NetworkError) -> Bool {
        do {
            _ = try syscall(blocking: false) {
                unsafe sysBind(descriptor, ptr, socklen_t(bytes))
            }
            return true
        } catch {
            #if NETWORK_DRIVERKIT
            let errCode = get_errno()
            #else
            let errCode = errno
            #endif
            if errCode == EINVAL {
                return false
            }
            throw NetworkError.posix(errCode)
        }
    }

    static func setNonBlocking(socket: CInt) throws(NetworkError) {
        #if NETWORK_DRIVERKIT
        let flags = fcntl_getfl(socket)
        guard flags != -1 else {
            throw NetworkError.posix(get_errno())
        }
        let ret = fcntl_setfl(socket, flags | O_NONBLOCK)
        if ret == -1 {
            throw NetworkError.posix(get_errno())
        }
        #else
        let flags = try System.fcntl(descriptor: socket, command: F_GETFL, value: 0)
        do {
            let ret = try System.fcntl(descriptor: socket, command: F_SETFL, value: flags | O_NONBLOCK)
            assert(ret == 0, "unexpectedly, fcntl(\(socket), F_SETFL, \(flags) | O_NONBLOCK) returned \(ret)")
        } catch {
            let errCode = errno
            if errCode == EINVAL {
                throw NetworkError.posix(errCode)
            }
            throw error
        }
        #endif
    }

    #if !NETWORK_DRIVERKIT
    static func fcntl(descriptor: CInt, command: CInt, value: CInt) throws(NetworkError) -> CInt {
        try System.syscall(blocking: false) {
            sysFcntl(descriptor, command, value)
        }.result
    }

    /// Cross platform ioctl interface
    static func ioctl(fd: CInt, request: CUnsignedLong, ptr: UnsafeMutableRawPointer) throws(NetworkError) {
        _ = try System.syscall(blocking: false) {
            unsafe sysIoctl(fd, numericCast(request), ptr)
        }
    }
    #endif

    static func recvmsg(
        descriptor: CInt,
        msgHdr: UnsafeMutablePointer<msghdr>,
        flags: CInt
    ) throws(NetworkError) -> IOResult<ssize_t> {
        try syscall(blocking: true) {
            unsafe sysRecvMsg(descriptor, msgHdr, flags)
        }
    }

    static func sendmsg(
        descriptor: CInt,
        msgHdr: UnsafePointer<msghdr>,
        flags: CInt
    ) throws(NetworkError) -> IOResult<ssize_t> {
        try syscall(blocking: true) {
            unsafe sysSendMsg(descriptor, msgHdr, flags)
        }
    }
    #endif  // #if !NETWORK_EMBEDDED
}
