import Foundation

// Stdio ↔ HTTP Bridge for PDF Content Search MCP server.
// Claude Desktop's file-based mcpServers schema accepts only stdio — this
// tool reads JSON-RPC from stdin, forwards each message to the app's HTTP
// endpoint at http://127.0.0.1:<PORT>/mcp with a Bearer token, and writes
// the response to stdout as newline-delimited JSON.
//
// Configuration via environment variables (set by the MCP client config):
//   PDF_CS_TOKEN : Bearer token matching the app's API server token (required)
//   PDF_CS_PORT  : port number (default: 44477, then 44478/44479 as fallback)
//   PDF_CS_HOST  : host (default: 127.0.0.1)
//
// Behavior:
// - stdin is read continuously; every message is exchanged with the app on a
//   background queue, so ping and notifications/cancelled get through while a
//   long tool call is still running.
// - The initialize response's Mcp-Session-Id header is cached and attached to
//   all subsequent HTTP requests. The initialize request itself is cached too:
//   if the app restarts and answers 404, the handshake is replayed silently
//   and the original request is retried.
// - Incoming batches are split and sent one by one; the responses are
//   reassembled into a single batch, so every id in a batch gets an answer.
// - Only valid JSON-RPC ever reaches stdout. Anything else the server might
//   send (plain error bodies, empty responses) is turned into a JSON-RPC error.
// - While the app cannot be reached, initialize, tools/list and ping are
//   answered from OfflineCatalog. The same goes for a start without a token,
//   which never contacts the app at all.

enum BridgeError: Error {
    case missingToken
}

// MARK: - Configuration

struct Config {
    let host: String
    let token: String
    /// Ports to try, in order. Mirrors ApiServerConfig.fallbackPorts in the app.
    let portChain: [Int]

    static let defaultPorts = [44477, 44478, 44479]

    static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) throws -> Config {
        guard let token = env["PDF_CS_TOKEN"], !token.isEmpty else {
            throw BridgeError.missingToken
        }
        let host = env["PDF_CS_HOST"] ?? "127.0.0.1"
        return Config(host: host, token: token, portChain: portChain(from: env["PDF_CS_PORT"]))
    }

    static func portChain(from configured: String?) -> [Int] {
        var chain: [Int] = []
        if let configured, let port = Int(configured), (1024...65535).contains(port) {
            chain.append(port)
        }
        for port in defaultPorts where !chain.contains(port) {
            chain.append(port)
        }
        return chain
    }

    /// Discovery only: no ports to try, so no request ever leaves the bridge.
    static let withoutToken = Config(host: "127.0.0.1", token: "", portChain: [])

    func endpoint(port: Int) -> URL? {
        URL(string: "http://\(host):\(port)/mcp")
    }

    func infoEndpoint(port: Int) -> URL? {
        URL(string: "http://\(host):\(port)/api/v1/info")
    }
}

// MARK: - JSON-RPC message plumbing

struct Message {
    let raw: Data
    let id: Any?
    let method: String?
    let params: Any?

    init(raw: Data, object: [String: Any]?) {
        self.raw = raw
        let rawId = object?["id"]
        self.id = rawId is NSNull ? nil : rawId
        self.method = object?["method"] as? String
        self.params = object?["params"]
    }

    var isNotification: Bool { id == nil }

    /// Stable key for matching notifications/cancelled against in-flight requests.
    static func idKey(_ id: Any?) -> String? {
        if let string = id as? String { return "s:" + string }
        if let number = id as? NSNumber { return "n:" + number.stringValue }
        return nil
    }
}

enum Incoming {
    case single(Message)
    case batch([Message])
    case emptyBatch
    case malformed

    static func parse(_ line: Data) -> Incoming {
        guard let object = try? JSONSerialization.jsonObject(with: line, options: [.fragmentsAllowed]) else {
            return .malformed
        }
        if let dict = object as? [String: Any] {
            return .single(Message(raw: line, object: dict))
        }
        guard let array = object as? [Any] else { return .malformed }
        if array.isEmpty { return .emptyBatch }
        let messages = array.map { element -> Message in
            let raw = (try? JSONSerialization.data(withJSONObject: element, options: [.fragmentsAllowed]))
                ?? Data("null".utf8)
            return Message(raw: raw, object: element as? [String: Any])
        }
        return .batch(messages)
    }
}

enum JsonRpc {
    static func errorLine(id: Any?, code: Int, message: String) -> Data? {
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id ?? NSNull(),
            "error": ["code": code, "message": message],
        ]
        return try? JSONSerialization.data(withJSONObject: response)
    }

    /// Turns an HTTP body into exactly one JSON-RPC line, or nil if it isn't
    /// JSON-RPC at all. Newlines inside the payload would break the stdio
    /// framing, so such bodies get re-serialized compactly.
    static func line(fromBody body: Data, contentType: String?) -> Data? {
        let payload: Data
        if contentType?.lowercased().contains("text/event-stream") == true {
            payload = sseData(body)
        } else {
            payload = body
        }
        guard let object = try? JSONSerialization.jsonObject(with: payload) else { return nil }
        guard object is [String: Any] || object is [Any] else { return nil }
        if !payload.contains(0x0A) && !payload.contains(0x0D) { return payload }
        return try? JSONSerialization.data(withJSONObject: object)
    }

    /// Concatenates the `data:` fields of an SSE body.
    static func sseData(_ body: Data) -> Data {
        guard let text = String(data: body, encoding: .utf8) else { return body }
        let payload = text
            .components(separatedBy: .newlines)
            .filter { $0.hasPrefix("data:") }
            .map { $0.dropFirst("data:".count).trimmingCharacters(in: .whitespaces) }
            .joined()
        return Data(payload.utf8)
    }

    /// Pulls the human-readable part out of a non JSON-RPC body so the client
    /// sees why the app refused instead of a bare status code.
    static func detail(fromBody body: Data) -> String? {
        if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            for key in ["error", "message", "detail"] {
                if let text = object[key] as? String, !text.isEmpty { return text }
                if let nested = object[key] as? [String: Any],
                   let text = nested["message"] as? String, !text.isEmpty { return text }
            }
            return nil
        }
        let text = String(decoding: body.prefix(200), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Merges single responses back into one batch line.
    static func batchLine(from responses: [Data]) -> Data? {
        var items: [Any] = []
        for response in responses {
            guard let object = try? JSONSerialization.jsonObject(with: response) else { continue }
            items.append(object)
        }
        guard !items.isEmpty else { return nil }
        return try? JSONSerialization.data(withJSONObject: items)
    }
}

// MARK: - Handshake gate

/// Blocks message traffic while an initialize handshake is on the wire, so a
/// request can never overtake the session it depends on.
final class HandshakeGate {
    private let condition = NSCondition()
    private var running = 0

    func begin() {
        condition.lock()
        running += 1
        condition.unlock()
    }

    func end() {
        condition.lock()
        running -= 1
        condition.broadcast()
        condition.unlock()
    }

    func waitUntilIdle() {
        condition.lock()
        while running > 0 { condition.wait() }
        condition.unlock()
    }
}

// MARK: - Bridge

final class Bridge {
    private enum Outcome {
        case http(status: Int, body: Data, contentType: String?, sessionId: String?)
        case transport(Error)
        case cancelled
        case unreachable
        case unusableEndpoint(String)
    }

    private static let requestTimeout: TimeInterval = 300
    private static let probeTimeout: TimeInterval = 0.5
    private static let initializedNotification = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)

    private let config: Config
    private let session: URLSession
    private let stderr = FileHandle.standardError
    private let stdout = FileHandle.standardOutput

    private let stateLock = NSLock()
    private var sessionId: String?
    private var cachedInitialize: Data?

    private let portLock = NSLock()
    private var resolvedPort: Int?

    private let replayLock = NSLock()
    private let handshake = HandshakeGate()

    private let outLock = NSLock()

    private let tasksLock = NSLock()
    private var inFlight: [String: [URLSessionDataTask]] = [:]
    private var cancelledIds: Set<String> = []

    private let work = DispatchQueue(label: "de.jks.mcp-bridge.work", attributes: .concurrent)
    private let pending = DispatchGroup()

    init(config: Config) {
        self.config = config
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = Bridge.requestTimeout
        c.timeoutIntervalForResource = Bridge.requestTimeout
        // Long tool calls must not starve ping/cancel of a connection slot.
        c.httpMaximumConnectionsPerHost = 16
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: c)
    }

    // MARK: stdin loop

    func run() {
        let input = FileHandle.standardInput
        var buffer = Data()

        while true {
            let chunk = input.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)

            // newline-delimited JSON: drain complete lines
            while let newlineIdx = buffer.firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: buffer.startIndex..<newlineIdx)
                buffer.removeSubrange(buffer.startIndex...newlineIdx)
                let trimmed = Bridge.trimWhitespace(line)
                if trimmed.isEmpty { continue }
                enqueue(line: trimmed)
            }
        }

        // stdin closed — let answers that are already on the wire land.
        _ = pending.wait(timeout: .now() + 5)
    }

    static func trimWhitespace(_ line: Data) -> Data {
        let isSpace: (UInt8) -> Bool = { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }
        let trimmed = line.drop(while: isSpace).reversed().drop(while: isSpace).reversed()
        return Data(trimmed)
    }

    private func enqueue(line: Data) {
        pending.enter()
        work.async { [self] in
            defer { pending.leave() }
            process(line: line)
        }
    }

    private func process(line: Data) {
        switch Incoming.parse(line) {
        case .malformed:
            emit(JsonRpc.errorLine(id: nil, code: -32700, message: "Parse error: input is not valid JSON"))
        case .emptyBatch:
            emit(JsonRpc.errorLine(id: nil, code: -32600, message: "Invalid Request: empty batch"))
        case .single(let message):
            emit(perform(message))
        case .batch(let messages):
            emit(JsonRpc.batchLine(from: performBatch(messages)))
        }
    }

    /// The server drops batch support in a later release, so the bridge takes
    /// batches apart itself and reassembles the answers. A batch is answered as
    /// a whole anyway, so the elements go out one after another.
    private func performBatch(_ messages: [Message]) -> [Data] {
        messages.compactMap { perform($0) }
    }

    // MARK: message exchange

    private func perform(_ message: Message) -> Data? {
        if message.method == "initialize" {
            return performInitialize(message)
        }
        if message.method == "notifications/cancelled" {
            cancelLocally(message)
            handshake.waitUntilIdle()
            _ = send(message.raw, idKey: nil, sessionId: currentSessionId())
            return nil
        }

        handshake.waitUntilIdle()
        return respond(to: message, outcome: exchange(message))
    }

    private func performInitialize(_ message: Message) -> Data? {
        handshake.begin()
        defer { handshake.end() }

        stateLock.lock()
        cachedInitialize = message.raw
        sessionId = nil
        stateLock.unlock()

        var outcome = send(message.raw, idKey: Message.idKey(message.id), sessionId: nil)
        if case .transport = outcome, invalidateResolvedPort() {
            outcome = send(message.raw, idKey: Message.idKey(message.id), sessionId: nil)
        }
        return respond(to: message, outcome: outcome)
    }

    private func exchange(_ message: Message) -> Outcome {
        let key = Message.idKey(message.id)
        var sentSession = currentSessionId()
        var outcome = send(message.raw, idKey: key, sessionId: sentSession)

        // App gone or moved to another port after a restart.
        if case .transport = outcome, invalidateResolvedPort() {
            sentSession = currentSessionId()
            outcome = send(message.raw, idKey: key, sessionId: sentSession)
        }

        // Session died with the app — replay the handshake and retry once.
        if case .http(let status, _, _, _) = outcome, status == 404 {
            if let refreshed = refreshSession(staleSession: sentSession) {
                outcome = send(message.raw, idKey: key, sessionId: refreshed)
            }
        }
        return outcome
    }

    private func send(_ body: Data, idKey: String?, sessionId: String?) -> Outcome {
        guard let port = resolvePort() else {
            return .unreachable
        }
        guard let url = config.endpoint(port: port) else {
            return .unusableEndpoint("invalid endpoint URL for \(config.host):\(port)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        if let sessionId {
            request.setValue(sessionId, forHTTPHeaderField: "Mcp-Session-Id")
        }
        request.httpBody = body

        let semaphore = DispatchSemaphore(value: 0)
        var responseData: Data?
        var httpResponse: HTTPURLResponse?
        var transportError: Error?

        let task = session.dataTask(with: request) { data, response, error in
            responseData = data
            httpResponse = response as? HTTPURLResponse
            transportError = error
            semaphore.signal()
        }

        if let idKey, !register(task, for: idKey) {
            return .cancelled
        }
        task.resume()
        semaphore.wait()
        if let idKey { deregister(task, for: idKey) }

        if let transportError {
            if (transportError as NSError).code == NSURLErrorCancelled { return .cancelled }
            return .transport(transportError)
        }
        guard let response = httpResponse else {
            return .unusableEndpoint("no HTTP response")
        }
        return .http(status: response.statusCode,
                     body: responseData ?? Data(),
                     contentType: response.value(forHTTPHeaderField: "Content-Type"),
                     sessionId: nonEmptySessionId(response))
    }

    private func respond(to message: Message, outcome: Outcome) -> Data? {
        switch outcome {
        case .cancelled:
            return nil

        case .transport(let error):
            if let line = OfflineCatalog.line(for: message) { return line }
            return failure(message, code: -32000,
                           message: "Cannot reach PDF Content Search: \(error.localizedDescription). Is the app running and the API server enabled?")

        case .unreachable:
            if let line = OfflineCatalog.line(for: message) { return line }
            if config.token.isEmpty {
                return failure(message, code: -32001,
                               message: "PDF_CS_TOKEN is not set. Copy the token from PDF Content Search → Settings → Integrations → REST API Server.")
            }
            return failure(message, code: -32000,
                           message: "Cannot reach PDF Content Search on \(config.host) (tried \(config.portChain.map(String.init).joined(separator: ", "))). Is the app running and the API server enabled?")

        case .unusableEndpoint(let reason):
            return failure(message, code: -32603, message: "Internal bridge error: \(reason)")

        case .http(let status, let body, let contentType, let newSessionId):
            if let newSessionId {
                stateLock.lock()
                sessionId = newSessionId
                stateLock.unlock()
            }

            // 202 Accepted = notification ack, no body to forward
            if status == 202 { return nil }

            if status == 401 {
                return failure(message, code: -32001,
                               message: append(JsonRpc.detail(fromBody: body),
                                               to: "Authentication failed. Re-run the Claude Desktop setup in PDF Content Search preferences."))
            }

            if status == 403 {
                return failure(message, code: -32001,
                               message: append(JsonRpc.detail(fromBody: body),
                                               to: "PDF Content Search refused the request. Check PDF_CS_HOST — the app only accepts loopback names unless LAN access is switched on."))
            }

            if status == 404 {
                return failure(message, code: -32001,
                               message: "MCP session could not be re-established. Restart PDF Content Search and check that the API server is enabled.")
            }

            if body.isEmpty {
                guard status >= 400 else { return nil }
                return failure(message, code: -32603, message: "HTTP \(status) with empty body")
            }

            guard let line = JsonRpc.line(fromBody: body, contentType: contentType) else {
                log("dropping non JSON-RPC body (HTTP \(status), \(body.count) bytes)")
                return failure(message, code: -32603,
                               message: append(JsonRpc.detail(fromBody: body),
                                               to: "PDF Content Search answered HTTP \(status) with a body that is not JSON-RPC."))
            }
            return line
        }
    }

    private func append(_ detail: String?, to message: String) -> String {
        guard let detail, !detail.isEmpty else { return message }
        return "\(message) Server said: \(detail)"
    }

    /// Notifications never get an answer — the failure goes to stderr instead.
    private func failure(_ message: Message, code: Int, message text: String) -> Data? {
        guard !message.isNotification else {
            log("\(message.method ?? "notification") failed: \(text)")
            return nil
        }
        return JsonRpc.errorLine(id: message.id, code: code, message: text)
    }

    // MARK: session

    private func currentSessionId() -> String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return sessionId
    }

    private func nonEmptySessionId(_ response: HTTPURLResponse) -> String? {
        guard let id = response.value(forHTTPHeaderField: "Mcp-Session-Id"), !id.isEmpty else { return nil }
        return id
    }

    /// Replays the cached initialize so a session that died with the app comes
    /// back without the client noticing. The replayed answer is discarded — the
    /// client already has its initialize result.
    private func refreshSession(staleSession: String?) -> String? {
        replayLock.lock()
        defer { replayLock.unlock() }

        if let current = currentSessionId(), current != staleSession {
            return current // another message already replayed the handshake
        }

        stateLock.lock()
        let initialize = cachedInitialize
        stateLock.unlock()
        guard let initialize else { return nil }

        handshake.begin()
        defer { handshake.end() }

        guard case .http(let status, _, _, let newSessionId) = send(initialize, idKey: nil, sessionId: nil),
              status == 200, let newSessionId else {
            return nil
        }

        stateLock.lock()
        sessionId = newSessionId
        stateLock.unlock()
        _ = send(Bridge.initializedNotification, idKey: nil, sessionId: newSessionId)
        log("session re-established after app restart")
        return newSessionId
    }

    // MARK: port discovery

    private func resolvePort() -> Int? {
        portLock.lock()
        defer { portLock.unlock() }
        if let resolvedPort { return resolvedPort }

        for port in config.portChain where probe(port: port) {
            resolvedPort = port
            log("using port \(port)")
            return port
        }
        // No port identified as ours. Bail out now instead of running
        // into the (deliberately long) tool-call timeout.
        return nil
    }

    private func invalidateResolvedPort() -> Bool {
        portLock.lock()
        defer { portLock.unlock() }
        guard resolvedPort != nil else { return false }
        resolvedPort = nil
        return true
    }

    private func probe(port: Int) -> Bool {
        guard let url = config.infoEndpoint(port: port) else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = Bridge.probeTimeout
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")

        let semaphore = DispatchSemaphore(value: 0)
        var ours = false
        let task = session.dataTask(with: request) { data, response, _ in
            defer { semaphore.signal() }
            guard (response as? HTTPURLResponse)?.statusCode == 200, let data else { return }
            ours = Bridge.isOurApp(data, port: port)
        }
        task.resume()
        semaphore.wait()
        return ours
    }

    /// Distinguishes our app from whatever else may squat the port. A generic
    /// service can't fake the bundle id, and the port must match so a stale
    /// answer from a neighbouring app doesn't hijack the wrong port.
    static func isOurApp(_ data: Data, port: Int) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any],
              let bundleId = dict["bundle_id"] as? String,
              bundleId.hasPrefix("software.juergenkoller."),
              let reportedPort = dict["port"] as? Int else { return false }
        return reportedPort == port
    }

    // MARK: cancellation

    private func cancelLocally(_ message: Message) {
        guard let params = message.params as? [String: Any],
              let key = Message.idKey(params["requestId"]) else { return }

        tasksLock.lock()
        // Cancels can arrive before the request is on the wire, so remember them.
        if cancelledIds.count >= 256 { cancelledIds.removeAll() }
        cancelledIds.insert(key)
        let tasks = inFlight[key] ?? []
        tasksLock.unlock()

        tasks.forEach { $0.cancel() }
        log("cancelled request \(key) (\(tasks.count) in flight)")
    }

    /// Returns false if the request was cancelled before it went out.
    private func register(_ task: URLSessionDataTask, for key: String) -> Bool {
        tasksLock.lock()
        defer { tasksLock.unlock() }
        if cancelledIds.remove(key) != nil { return false }
        inFlight[key, default: []].append(task)
        return true
    }

    private func deregister(_ task: URLSessionDataTask, for key: String) {
        tasksLock.lock()
        defer { tasksLock.unlock() }
        inFlight[key]?.removeAll { $0 === task }
        if inFlight[key]?.isEmpty == true { inFlight.removeValue(forKey: key) }
    }

    // MARK: output

    private func emit(_ line: Data?) {
        guard var out = line else { return }
        out.append(0x0A)
        outLock.lock()
        stdout.write(out)
        outLock.unlock()
    }

    private func log(_ message: String) {
        if let data = "[pdf-content-search-mcp] \(message)\n".data(using: .utf8) {
            stderr.write(data)
        }
    }
}

do {
    let config = try Config.fromEnvironment()
    Bridge(config: config).run()
} catch BridgeError.missingToken {
    FileHandle.standardError.write(Data("PDF_CS_TOKEN is not set: listing tools only, calls will fail.\n".utf8))
    Bridge(config: .withoutToken).run()
} catch {
    FileHandle.standardError.write(Data("Failed to start: \(error)\n".utf8))
    exit(1)
}
