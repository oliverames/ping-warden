import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

enum TCPProbe {
    private struct ResolvedAddress {
        let family: Int32
        let socktype: Int32
        let proto: Int32
        let addressBytes: [UInt8]
    }

    final class CancellationToken: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    private struct AddressCacheKey: Hashable {
        let host: String
        let port: UInt16
    }

    private struct AddressCacheEntry {
        let addresses: [ResolvedAddress]
        let expiresAt: Date
    }

    private static let addressCacheLock = NSLock()
    private nonisolated(unsafe) static var addressCache: [AddressCacheKey: AddressCacheEntry] = [:]
    private static let addressCacheTTL: TimeInterval = 5 * 60
    private static let addressCacheLimit = 128

    // Latency in milliseconds; nil on failure.
    static func measureLatency(
        host: String,
        port: UInt16,
        timeoutSeconds: Int = 1,
        cancellationToken: CancellationToken? = nil
    ) -> Double? {
        let sanitizedTimeout = max(1, timeoutSeconds)
        let deadline = DispatchTime.now() + .seconds(sanitizedTimeout)
        guard cancellationToken?.isCancelled != true,
              let addresses = resolveAddresses(
                  host: host,
                  port: port,
                  deadline: deadline,
                  cancellationToken: cancellationToken
              ),
              !addresses.isEmpty else {
            return nil
        }

        for address in addresses {
            guard cancellationToken?.isCancelled != true,
                  DispatchTime.now() < deadline else {
                return nil
            }
            if let latencyMs = connectSingle(
                address,
                deadline: deadline,
                cancellationToken: cancellationToken
            ) {
                return latencyMs
            }
        }
        return nil
    }

    static func connect(host: String, port: UInt16, timeoutSeconds: Int = 1) -> Bool {
        measureLatency(host: host, port: port, timeoutSeconds: timeoutSeconds) != nil
    }

    // MARK: - Resolution

    private static func resolveAddresses(
        host: String,
        port: UInt16,
        deadline: DispatchTime,
        cancellationToken: CancellationToken?
    ) -> [ResolvedAddress]? {
        if isIPLiteral(host) {
            return resolveAddressesBlocking(host: host, port: port, numericOnly: true)
        }

        let cacheKey = AddressCacheKey(host: host.lowercased(), port: port)
        if let cached = cachedAddresses(for: cacheKey) {
            return cached
        }

        final class ResultBox: @unchecked Sendable {
            var addresses: [ResolvedAddress]?
            let semaphore = DispatchSemaphore(value: 0)
        }

        let box = ResultBox()
        let thread = Thread {
            let resolved = resolveAddressesBlocking(host: host, port: port, numericOnly: false)
            box.addresses = resolved
            if let resolved, !resolved.isEmpty {
                cacheAddresses(resolved, for: cacheKey)
            }
            box.semaphore.signal()
        }
        thread.name = "TCPProbe.resolve"
        thread.stackSize = 512 * 1024
        thread.start()

        while true {
            guard cancellationToken?.isCancelled != true else { return nil }
            let remainingMilliseconds = millisecondsRemaining(until: deadline)
            guard remainingMilliseconds > 0 else { return nil }
            let sliceDeadline = DispatchTime.now() + .milliseconds(Int(min(remainingMilliseconds, 100)))
            if box.semaphore.wait(timeout: sliceDeadline) == .success {
                break
            }
        }
        guard let addresses = box.addresses, !addresses.isEmpty else { return nil }
        return addresses
    }

    private static func cachedAddresses(for key: AddressCacheKey) -> [ResolvedAddress]? {
        addressCacheLock.lock()
        defer { addressCacheLock.unlock() }
        guard let entry = addressCache[key] else { return nil }
        guard entry.expiresAt > Date() else {
            addressCache.removeValue(forKey: key)
            return nil
        }
        return entry.addresses
    }

    private static func cacheAddresses(_ addresses: [ResolvedAddress], for key: AddressCacheKey) {
        addressCacheLock.lock()
        let now = Date()
        addressCache = addressCache.filter { $0.value.expiresAt > now }
        if addressCache[key] == nil,
           addressCache.count >= addressCacheLimit,
           let oldestKey = addressCache.min(by: { $0.value.expiresAt < $1.value.expiresAt })?.key {
            addressCache.removeValue(forKey: oldestKey)
        }
        addressCache[key] = AddressCacheEntry(
            addresses: addresses,
            expiresAt: now.addingTimeInterval(addressCacheTTL)
        )
        addressCacheLock.unlock()
    }

    static func resetAddressCacheForTesting() {
        addressCacheLock.lock()
        addressCache.removeAll()
        addressCacheLock.unlock()
    }

    static var addressCacheEntryCountForTesting: Int {
        addressCacheLock.lock()
        defer { addressCacheLock.unlock() }
        return addressCache.count
    }

    private static func isIPLiteral(_ host: String) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            return true
        }
        var v6 = in6_addr()
        return inet_pton(AF_INET6, host, &v6) == 1
    }

    private static func resolveAddressesBlocking(host: String, port: UInt16, numericOnly: Bool) -> [ResolvedAddress]? {
        // addrinfo declares its members in a different order on Darwin and Glibc, so assign fields by name.
        var hints = addrinfo()
        hints.ai_flags = numericOnly ? (AI_NUMERICSERV | AI_NUMERICHOST) : AI_NUMERICSERV
        hints.ai_family = AF_UNSPEC
        #if canImport(Glibc)
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #else
        hints.ai_socktype = SOCK_STREAM
        #endif
        hints.ai_protocol = Int32(IPPROTO_TCP)

        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &result)

        // Per POSIX, `result` is unspecified when getaddrinfo() fails, so freeaddrinfo() must not be called on it.
        guard status == 0, let resolved = result else {
            return nil
        }
        defer { freeaddrinfo(resolved) }

        var addresses: [ResolvedAddress] = []
        var current: UnsafeMutablePointer<addrinfo>? = resolved
        while let info = current {
            if let addrPtr = info.pointee.ai_addr, info.pointee.ai_addrlen > 0 {
                let byteCount = Int(info.pointee.ai_addrlen)
                let bytes = UnsafeRawBufferPointer(start: UnsafeRawPointer(addrPtr), count: byteCount)
                addresses.append(ResolvedAddress(
                    family: info.pointee.ai_family,
                    socktype: info.pointee.ai_socktype,
                    proto: info.pointee.ai_protocol,
                    addressBytes: Array(bytes)
                ))
            }
            current = info.pointee.ai_next
        }
        return addresses
    }

    // MARK: - Connect

    private static func connectSingle(
        _ resolved: ResolvedAddress,
        deadline: DispatchTime,
        cancellationToken: CancellationToken?
    ) -> Double? {
        let socketFD = socket(resolved.family, resolved.socktype, resolved.proto)
        guard socketFD >= 0 else {
            return nil
        }
        defer { close(socketFD) }

        let currentFlags = fcntl(socketFD, F_GETFL, 0)
        guard currentFlags >= 0,
              fcntl(socketFD, F_SETFL, currentFlags | O_NONBLOCK) >= 0 else {
            return nil
        }

        let startTime = DispatchTime.now()
        let connectResult = resolved.addressBytes.withUnsafeBytes { raw -> Int32 in
            guard let base = raw.baseAddress else { return -1 }
            let sockaddrPtr = base.assumingMemoryBound(to: sockaddr.self)
            return systemConnect(socketFD, sockaddrPtr, socklen_t(raw.count))
        }
        if connectResult == 0 {
            return elapsedMs(since: startTime)
        }

        if errno != EINPROGRESS {
            return nil
        }

        var pollFD = pollfd(fd: socketFD, events: Int16(POLLOUT), revents: 0)
        while true {
            guard cancellationToken?.isCancelled != true else { return nil }
            let remainingMs = millisecondsRemaining(until: deadline)
            guard remainingMs > 0 else {
                return nil
            }
            let sliceMs = pollSliceMilliseconds(
                remaining: remainingMs,
                isCancellable: cancellationToken != nil
            )
            let pollResult = poll(&pollFD, 1, sliceMs)
            if pollResult > 0 {
                break
            }
            if pollResult == 0 {
                continue
            }
            if errno != EINTR {
                return nil
            }
        }

        var socketError: Int32 = 0
        var errorLen = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(socketFD, SOL_SOCKET, SO_ERROR, &socketError, &errorLen) == 0,
              socketError == 0 else {
            return nil
        }
        return elapsedMs(since: startTime)
    }

    static func pollSliceMilliseconds(remaining: Int32, isCancellable: Bool) -> Int32 {
        isCancellable ? min(remaining, 100) : remaining
    }

    private static func elapsedMs(since start: DispatchTime) -> Double {
        let elapsedNanoseconds = DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds
        return Double(elapsedNanoseconds) / 1_000_000.0
    }

    private static func millisecondsRemaining(until deadline: DispatchTime) -> Int32 {
        let now = DispatchTime.now().uptimeNanoseconds
        guard deadline.uptimeNanoseconds > now else { return 0 }
        let remainingNanoseconds = deadline.uptimeNanoseconds - now
        let roundedMilliseconds = (remainingNanoseconds + 999_999) / 1_000_000
        return Int32(min(roundedMilliseconds, UInt64(Int32.max)))
    }

    // The enum's own `connect(host:port:)` shadows the libc symbol.
    private static func systemConnect(
        _ fd: Int32,
        _ addr: UnsafePointer<sockaddr>?,
        _ len: socklen_t
    ) -> Int32 {
        #if canImport(Darwin)
        return Darwin.connect(fd, addr, len)
        #elseif canImport(Glibc)
        return Glibc.connect(fd, addr, len)
        #endif
    }
}
