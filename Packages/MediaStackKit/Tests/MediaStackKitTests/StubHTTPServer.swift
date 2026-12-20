import Foundation
import Network

/// Minimal HTTP/1.1 server for provisioning tests.
///
/// It answers every request with a single response and closes the connection,
/// which keeps parsing trivial. The production `HTTPClient` talks to it through
/// `URLSession`, so the tests exercise the real request/response path instead of
/// a mock of our own client.
final class StubHTTPServer: @unchecked Sendable {
    typealias Handler = @Sendable (
        _ method: String,
        _ path: String,
        _ headers: [String: String]
    ) -> (status: Int, body: String)

    /// Variant that also sees the request body, for routes whose contract
    /// depends on it (Seerr's login, for example, rejects a body that carries
    /// a hostname once one is configured).
    typealias BodyHandler = @Sendable (
        _ method: String,
        _ path: String,
        _ headers: [String: String],
        _ body: String
    ) -> (status: Int, body: String)

    private let handler: BodyHandler
    private let listener: NWListener
    private let queue = DispatchQueue(label: "StubHTTPServer")
    private let lock = NSLock()
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    convenience init(handler: @escaping Handler) throws {
        try self.init(bodyHandler: { method, path, headers, _ in
            handler(method, path, headers)
        })
    }

    init(bodyHandler: @escaping BodyHandler) throws {
        self.handler = bodyHandler
        self.listener = try NWListener(using: .tcp, on: .any)
    }

    func start() throws -> Int {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled:
                ready.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
        ready.wait()
        guard let port = listener.port?.rawValue else {
            throw StubServerError.notListening
        }
        return Int(port)
    }

    func stop() {
        listener.cancel()
        lock.lock()
        let active = Array(connections.values)
        connections.removeAll()
        lock.unlock()
        for connection in active {
            connection.cancel()
        }
    }

    private func accept(_ connection: NWConnection) {
        lock.lock()
        connections[ObjectIdentifier(connection)] = connection
        lock.unlock()
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data {
                buffer.append(data)
            }

            if let headerRange = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let headerText = String(
                    data: buffer[..<headerRange.lowerBound],
                    encoding: .utf8
                ) ?? ""
                let lines = headerText.components(separatedBy: "\r\n")
                let parts = (lines.first ?? "").split(separator: " ")
                let method = parts.first.map(String.init) ?? "GET"
                let target = parts.count > 1 ? String(parts[1]) : "/"
                let path = target.split(separator: "?", maxSplits: 1)
                    .first.map(String.init) ?? target
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    let name = line[..<colon]
                        .trimmingCharacters(in: .whitespaces)
                        .lowercased()
                    let value = line[line.index(after: colon)...]
                        .trimmingCharacters(in: .whitespaces)
                    headers[name] = value
                }

                let contentLength = Int(headers["content-length"] ?? "0") ?? 0
                let bodyStart = headerRange.upperBound
                if buffer.count - bodyStart < contentLength {
                    self.receive(connection, buffer: buffer)
                    return
                }

                let body = String(
                    data: buffer[bodyStart..<(bodyStart + contentLength)],
                    encoding: .utf8
                ) ?? ""
                let response = self.handler(method, path, headers, body)
                self.respond(connection, status: response.status, body: response.body)
                return
            }

            if isComplete || error != nil {
                connection.cancel()
                self.remove(connection)
                return
            }
            self.receive(connection, buffer: buffer)
        }
    }

    private func respond(_ connection: NWConnection, status: Int, body: String) {
        let payload = Data(body.utf8)
        let head = """
            HTTP/1.1 \(status) \(Self.reason(for: status))\r
            Content-Type: application/json\r
            Content-Length: \(payload.count)\r
            Connection: close\r
            \r

            """
        var response = Data(head.utf8)
        response.append(payload)
        connection.send(content: response, completion: .contentProcessed { [weak self] _ in
            connection.cancel()
            self?.remove(connection)
        })
    }

    private func remove(_ connection: NWConnection) {
        lock.lock()
        connections.removeValue(forKey: ObjectIdentifier(connection))
        lock.unlock()
    }

    private static func reason(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 204: return "No Content"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        default: return "Status"
        }
    }
}

enum StubServerError: Error {
    case notListening
}
