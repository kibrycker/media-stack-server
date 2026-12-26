import Darwin
import Foundation

enum PortChecker {
    /// Истина, когда TCP-порт можно занять локально на каждом адресе,
    /// на котором может слушать компонент.
    ///
    /// Компоненты занимают IPv6 wildcard (`[::]`, как делает Servarr),
    /// IPv4 wildcard или IPv4 loopback, и проверка одного из них не видит
    /// остальные: macOS без труда занимает `127.0.0.1`, пока двойной
    /// слушатель `[::]` всё ещё держит порт. Такая проверка сочтёт занятый
    /// порт свободным, следующий запуск вступит в гонку со старым сокетом и
    /// умрёт с «address already in use». Поэтому семейства адресов
    /// проверяются по очереди с тем же поведением `SO_REUSEADDR`, что и у
    /// самих серверов: порт считается свободным, только если он не занят ни
    /// на одном адресе (старые соединения в TIME_WAIT не учитываются).
    static func isFree(port: Int) -> Bool {
        guard (1...65535).contains(port) else { return false }
        return probe(port: port, family: AF_INET6, host: nil) != .busy
            && probe(port: port, family: AF_INET, host: "0.0.0.0") != .busy
            && probe(port: port, family: AF_INET, host: "127.0.0.1") != .busy
    }

    private enum ProbeResult {
        /// Ничего не привязано к этому адресу: порт свободен.
        case free
        /// Слушатель держит этот адрес.
        case busy
        /// Семейство адресов недоступно на этой машине, поэтому на нём
        /// тоже ничего не может слушать.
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

        // Порт без слушателя свободен, даже если старые соединения в
        // TIME_WAIT, поэтому настраиваем повторное использование так же,
        // как делают проверяемые нами серверы.
        var reuse: Int32 = 1
        setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_REUSEADDR,
            &reuse,
            socklen_t(MemoryLayout<Int32>.size)
        )

        if family == AF_INET6 {
            // Нулевой адрес — это IPv6 wildcard.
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
            // Неожиданная ошибка не должна читаться как «свободно»: ждать
            // порт безвредно, а запуск в сокет, который ещё держат, — нет.
            return .busy
        }
    }

    /// Истина, если TCP-соединение с loopback-портом укладывается в таймаут.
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
