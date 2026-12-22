import Darwin
import Foundation

enum PortChecker {
    /// True when the TCP port can be bound locally on every address a
    /// component may listen on.
    ///
    /// Components bind the IPv6 wildcard (`[::]`, what Servarr uses), the IPv4
    /// wildcard or the IPv4 loopback, and probing one of them does not see the
    /// others: macOS happily binds `127.0.0.1` while a dual-mode `[::]`
    /// listener still holds the port. Such a probe reports a busy port as free,
    /// the next spawn races the old socket and dies with “address already in
    /// use”. Every address family is therefore probed in turn with the same
    /// `SO_REUSEADDR` behaviour the servers themselves use, so a port counts as
    /// free only when none of them is taken (old connections in TIME_WAIT do
    /// not count).
    static func isFree(port: Int) -> Bool {
        guard (1...65535).contains(port) else { return false }
        return probe(port: port, family: AF_INET6, host: nil) != .busy
            && probe(port: port, family: AF_INET, host: "0.0.0.0") != .busy
            && probe(port: port, family: AF_INET, host: "127.0.0.1") != .busy
    }

    private enum ProbeResult {
        /// Nothing is bound to this address: the port is free.
        case free
        /// A listener holds this address.
        case busy
        /// The address family is unavailable on this machine, so nothing can
        /// be listening on it either.
        case unavailable
    }

    private static func probe(port: Int, family: Int32, host: String?) -> ProbeResult {
        let descriptor = socket(family, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            return errno == EAFNOSUPPORT || errno == EPROTONOSUPPORT
                ? .unavailable
                : .busy
        }
        defer { close(descriptor) }

        // A port with no listener is free even if old connections are in
        // TIME_WAIT, so match the reuse behaviour of the servers we probe.
        var reuse: Int32 = 1
        setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_REUSEADDR,
            &reuse,
            socklen_t(MemoryLayout<Int32>.size)
        )

        if family == AF_INET6 {
            // A zeroed address is the IPv6 wildcard.
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = in_port_t(UInt16(port).bigEndian)
            let result = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(
                        descriptor,
                        $0,
                        socklen_t(MemoryLayout<sockaddr_in6>.size)
                    )
                }
            }
            return result == 0 ? .free : classify(errno)
        }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        guard let host, inet_pton(AF_INET, host, &address.sin_addr) == 1 else {
            return .busy
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(
                    descriptor,
                    $0,
                    socklen_t(MemoryLayout<sockaddr_in>.size)
                )
            }
        }
        return result == 0 ? .free : classify(errno)
    }

    private static func classify(_ error: Int32) -> ProbeResult {
        switch error {
        case EADDRINUSE:
            return .busy
        case EAFNOSUPPORT, EPROTONOSUPPORT, EADDRNOTAVAIL:
            return .unavailable
        default:
            // An unexpected failure must not read as “free”: waiting for the
            // port is harmless, spawning into a socket that is still held is not.
            return .busy
        }
    }

    /// True when a TCP connection to the loopback port succeeds within the timeout.
    static func canConnect(
        port: Int,
        host: String = "127.0.0.1",
        timeout: TimeInterval = 1
    ) -> Bool {
        guard (1...65535).contains(port) else { return false }
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else { return false }

        let originalFlags = fcntl(descriptor, F_GETFL, 0)
        _ = fcntl(descriptor, F_SETFL, originalFlags | O_NONBLOCK)

        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                connect(
                    descriptor,
                    socketAddress,
                    socklen_t(MemoryLayout<sockaddr_in>.size)
                )
            }
        }

        if result == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var pollDescriptor = pollfd(
            fd: descriptor,
            events: Int16(POLLOUT),
            revents: 0
        )
        let pollResult = poll(
            &pollDescriptor,
            1,
            Int32(max(0, timeout) * 1000)
        )
        guard pollResult > 0 else { return false }

        var socketError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        let optionResult = getsockopt(
            descriptor,
            SOL_SOCKET,
            SO_ERROR,
            &socketError,
            &length
        )
        return optionResult == 0 && socketError == 0
    }
}
