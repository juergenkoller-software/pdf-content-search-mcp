import Foundation
import Network

/// Minimal HTTP/1.1 server standing in for the app's API server.
final class StubServer {
    struct Request {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data

        var sessionId: String? { headers["mcp-session-id"] }

        var rpcMethod: String? {
            (try? JSONSerialization.jsonObject(with: body) as? [String: Any])??["method"] as? String
        }

        var rpcId: Any? {
            (try? JSONSerialization.jsonObject(with: body) as? [String: Any])??["id"]
        }
    }

    struct Reply {
        var status = 200
        var headers: [String: String] = ["Content-Type": "application/json"]
        var body = Data()

        static func json(_ object: [String: Any], status: Int = 200, sessionId: String? = nil) -> Reply {
            var reply = Reply(status: status, body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
            if let sessionId { reply.headers["Mcp-Session-Id"] = sessionId }
            return reply
        }
    }

    private(set) var port: UInt16 = 0
    private let listener: NWListener
    private let queue = DispatchQueue(label: "stub.server")
    // Handlers may block (simulating a slow tool call) — one connection must
    // never hold up the next one.
    private let handlers = DispatchQueue(label: "stub.server.handlers", attributes: .concurrent)
    private let handler: (Request) -> Reply

    private let lock = NSLock()
    private var seen: [Request] = []

    var requests: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }

    /// `port` 0 lets the system pick a free one.
    init(port: UInt16 = 0, handler: @escaping (Request) -> Reply) throws {
        self.handler = handler
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any)
        listener = try NWListener(using: parameters)

        let ready = DispatchSemaphore(value: 0)
        var bindFailed = false
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                ready.signal()
            case .failed, .cancelled:
                bindFailed = true
                ready.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, !bindFailed, let bound = listener.port else {
            listener.cancel()
            throw NSError(domain: "StubServer", code: 1)
        }
        self.port = bound.rawValue
    }

    func stop() {
        listener.cancel()
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, _, error in
            guard let self, error == nil else { connection.cancel(); return }
            var buffer = buffer
            if let content { buffer.append(content) }

            guard let request = StubServer.parse(buffer) else {
                self.receive(connection, buffer: buffer)
                return
            }

            self.lock.lock()
            self.seen.append(request)
            self.lock.unlock()

            self.handlers.async {
                let reply = self.handler(request)
                connection.send(content: StubServer.serialize(reply), completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
    }

    private static func parse(_ data: Data) -> Request? {
        guard let separator = data.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: data.subdata(in: data.startIndex..<separator.lowerBound), encoding: .utf8)
        else { return nil }

        let lines = head.components(separatedBy: "\r\n")
        let requestLine = lines[0].split(separator: " ")
        guard requestLine.count >= 2 else { return nil }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[line.startIndex..<colon].lowercased()] =
                String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        }

        let body = data.subdata(in: separator.upperBound..<data.endIndex)
        if let length = Int(headers["content-length"] ?? "0"), body.count < length { return nil }

        return Request(method: String(requestLine[0]), path: String(requestLine[1]), headers: headers, body: body)
    }

    private static func serialize(_ reply: Reply) -> Data {
        var head = "HTTP/1.1 \(reply.status) OK\r\n"
        for (key, value) in reply.headers {
            head += "\(key): \(value)\r\n"
        }
        head += "Content-Length: \(reply.body.count)\r\nConnection: close\r\n\r\n"
        var data = Data(head.utf8)
        data.append(reply.body)
        return data
    }

    /// Answers the port-discovery probe. The reported port is taken from the
    /// Host header so it matches whichever port the OS handed the listener.
    static func info(for request: Request) -> Reply {
        let port = request.headers["host"]?.split(separator: ":").last.flatMap { Int($0) } ?? 0
        return .json(["bundle_id": "software.juergenkoller.pdfcontentsearch", "port": port])
    }
}
