import XCTest

final class BridgeIntegrationTests: XCTestCase {
    private var server: StubServer!
    private var bridge: BridgeProcess!

    override func tearDown() {
        bridge?.stop()
        server?.stop()
        bridge = nil
        server = nil
        super.tearDown()
    }

    private func start(_ handler: @escaping (StubServer.Request) -> StubServer.Reply,
                       port: UInt16 = 0,
                       configuredPort: UInt16? = nil) throws {
        server = try StubServer(port: port, handler: handler)
        bridge = try BridgeProcess(env: [
            "PDF_CS_TOKEN": "test-token",
            "PDF_CS_HOST": "127.0.0.1",
            "PDF_CS_PORT": String(configuredPort ?? server.port),
        ])
    }

    private static func result(id: Any, _ payload: [String: Any] = [:]) -> StubServer.Reply {
        .json(["jsonrpc": "2.0", "id": id, "result": payload])
    }

    private static func initializeReply(session: String) -> StubServer.Reply {
        .json(["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": "2025-03-26"]], sessionId: session)
    }

    private func handshake() throws {
        bridge.send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#)
        let response = try bridge.nextObject()
        XCTAssertEqual(response["id"] as? Int, 1)
    }

    // MARK: stdin stays readable during a long tool call

    func testPingIsAnsweredWhileToolCallIsStillRunning() throws {
        try start { request in
            guard request.path == "/mcp" else { return StubServer.info(for: request) }
            switch request.rpcMethod {
            case "initialize": return Self.initializeReply(session: "s1")
            case "tools/call":
                Thread.sleep(forTimeInterval: 1.5)
                return Self.result(id: request.rpcId ?? 0, ["content": []])
            default: return Self.result(id: request.rpcId ?? 0)
            }
        }
        try handshake()

        bridge.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"slow"}}"#)
        bridge.send(#"{"jsonrpc":"2.0","id":3,"method":"ping"}"#)

        let first = try bridge.nextObject(timeout: 3)
        XCTAssertEqual(first["id"] as? Int, 3, "ping must not queue behind the tool call")
        let second = try bridge.nextObject(timeout: 5)
        XCTAssertEqual(second["id"] as? Int, 2)
    }

    func testToolCallLongerThanTheOldThirtySecondTimeoutSucceeds() throws {
        try start { request in
            guard request.path == "/mcp" else { return StubServer.info(for: request) }
            if request.rpcMethod == "initialize" { return Self.initializeReply(session: "s1") }
            Thread.sleep(forTimeInterval: 32)
            return Self.result(id: request.rpcId ?? 0, ["content": []])
        }
        try handshake()

        bridge.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"ocr"}}"#)
        let response = try bridge.nextObject(timeout: 60)
        XCTAssertEqual(response["id"] as? Int, 2)
        XCTAssertNotNil(response["result"], "expected a result, got \(response)")
    }

    // MARK: initialize replay

    func testSessionIsReplayedTransparentlyAfterAppRestart() throws {
        let restarted = NSLock()
        var appRestarted = false
        var initializeCount = 0

        try start { request in
            guard request.path == "/mcp" else { return StubServer.info(for: request) }
            switch request.rpcMethod {
            case "initialize":
                restarted.lock()
                initializeCount += 1
                let session = appRestarted ? "s2" : "s1"
                restarted.unlock()
                return Self.initializeReply(session: session)
            case "notifications/initialized":
                return StubServer.Reply(status: 202, headers: [:], body: Data())
            default:
                restarted.lock()
                let expected = appRestarted ? "s2" : "s1"
                restarted.unlock()
                guard request.sessionId == expected else {
                    // exactly what the app does after a restart: plain JSON, not JSON-RPC
                    return .json(["error": "Session not found or expired"], status: 404)
                }
                return Self.result(id: request.rpcId ?? 0, ["tools": []])
            }
        }
        try handshake()

        restarted.lock()
        appRestarted = true
        restarted.unlock()

        bridge.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        let response = try bridge.nextObject(timeout: 10)
        XCTAssertEqual(response["id"] as? Int, 2)
        XCTAssertNotNil(response["result"], "replay should have retried the request, got \(response)")
        XCTAssertNil(response["error"])

        restarted.lock()
        XCTAssertEqual(initializeCount, 2, "handshake should have been replayed once")
        restarted.unlock()

        bridge.expectNoOutput(within: 0.5) // the replayed initialize answer stays internal
    }

    func testUnrecoverableSessionLossYieldsJsonRpcError() throws {
        try start { request in
            guard request.path == "/mcp" else { return StubServer.info(for: request) }
            if request.rpcMethod == "initialize" { return Self.initializeReply(session: "s1") }
            return .json(["error": "Session not found or expired"], status: 404)
        }
        try handshake()

        bridge.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        let response = try bridge.nextObject(timeout: 10)
        XCTAssertEqual(response["jsonrpc"] as? String, "2.0")
        XCTAssertEqual(response["id"] as? Int, 2)
        XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, -32001)
    }

    func testNonJsonRpcBodyNeverReachesStdout() throws {
        try start { request in
            guard request.path == "/mcp" else { return StubServer.info(for: request) }
            if request.rpcMethod == "initialize" { return Self.initializeReply(session: "s1") }
            return StubServer.Reply(status: 200, headers: ["Content-Type": "text/html"], body: Data("<html>nope</html>".utf8))
        }
        try handshake()

        bridge.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        let response = try bridge.nextObject(timeout: 5)
        XCTAssertEqual(response["id"] as? Int, 2)
        XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, -32603)
    }

    func testGateRejectionExplainsItself() throws {
        try start { request in
            guard request.path == "/mcp" else { return StubServer.info(for: request) }
            if request.rpcMethod == "initialize" { return Self.initializeReply(session: "s1") }
            return .json(["error": ["code": "forbidden", "message": "Request rejected: cross-origin request."]], status: 403)
        }
        try handshake()

        bridge.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        let response = try bridge.nextObject(timeout: 5)
        let error = try XCTUnwrap(response["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? Int, -32001)
        XCTAssertTrue((error["message"] as? String ?? "").contains("cross-origin"), "message was \(error)")
    }

    // MARK: batches

    func testBatchIsSplitAndEveryIdIsAnswered() throws {
        try start { request in
            guard request.path == "/mcp" else { return StubServer.info(for: request) }
            if request.rpcMethod == "initialize" { return Self.initializeReply(session: "s1") }
            if request.rpcId == nil { return StubServer.Reply(status: 202, headers: [:], body: Data()) }
            return Self.result(id: request.rpcId ?? 0)
        }
        try handshake()

        bridge.send(#"[{"jsonrpc":"2.0","id":2,"method":"ping"},{"jsonrpc":"2.0","method":"notifications/initialized"},{"jsonrpc":"2.0","id":"three","method":"ping"}]"#)
        let responses = try bridge.nextArray(timeout: 5)
        XCTAssertEqual(responses.count, 2)
        XCTAssertEqual(responses[0]["id"] as? Int, 2)
        XCTAssertEqual(responses[1]["id"] as? String, "three")

        let posted = server.requests.filter { $0.path == "/mcp" }
        XCTAssertFalse(posted.contains { (try? JSONSerialization.jsonObject(with: $0.body)) is [Any] },
                       "the bridge must not post batches")
    }

    func testBatchErrorsCarryEveryId() throws {
        try start { request in
            guard request.path == "/mcp" else { return StubServer.info(for: request) }
            if request.rpcMethod == "initialize" { return Self.initializeReply(session: "s1") }
            return .json(["error": "nope"], status: 401)
        }
        try handshake()

        bridge.send(#"[{"jsonrpc":"2.0","id":2,"method":"ping"},{"jsonrpc":"2.0","id":3,"method":"ping"}]"#)
        let responses = try bridge.nextArray(timeout: 5)
        XCTAssertEqual(responses.map { $0["id"] as? Int }, [2, 3])
        for response in responses {
            XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, -32001)
        }
    }

    func testEmptyBatchIsRejectedAsInvalidRequest() throws {
        try start { request in StubServer.info(for: request) }
        bridge.send("[]")
        let response = try bridge.nextObject(timeout: 5)
        XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, -32600)
        XCTAssertTrue(response["id"] is NSNull)
    }

    func testGarbageOnStdinYieldsParseError() throws {
        try start { request in StubServer.info(for: request) }
        bridge.send("this is not json")
        let response = try bridge.nextObject(timeout: 5)
        XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? Int, -32700)
    }

    func testNotificationsProduceNoOutput() throws {
        try start { request in
            guard request.path == "/mcp" else { return StubServer.info(for: request) }
            if request.rpcMethod == "initialize" { return Self.initializeReply(session: "s1") }
            return StubServer.Reply(status: 202, headers: [:], body: Data())
        }
        try handshake()
        bridge.send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        bridge.expectNoOutput(within: 0.5)
    }

    // MARK: port discovery

    func testConfiguredPortIsSkippedWhenNothingListensThere() throws {
        let dead = try freePort()
        let stub: StubServer
        do {
            stub = try StubServer(port: 44477) { request in
                guard request.path == "/mcp" else { return StubServer.info(for: request) }
                return Self.initializeReply(session: "s1")
            }
        } catch {
            throw XCTSkip("port 44477 is taken — is PDF Content Search running?")
        }
        server = stub
        bridge = try BridgeProcess(env: [
            "PDF_CS_TOKEN": "test-token",
            "PDF_CS_HOST": "127.0.0.1",
            "PDF_CS_PORT": String(dead),
        ])

        try handshake()
        XCTAssertTrue(server.requests.contains { $0.path == "/api/v1/info" },
                      "port discovery should have probed the info endpoint")
    }

    func testInfoIsProbedBeforeTheFirstPost() throws {
        try start { request in
            guard request.path == "/mcp" else { return StubServer.info(for: request) }
            return Self.initializeReply(session: "s1")
        }
        try handshake()

        let paths = server.requests.map { $0.path }
        XCTAssertEqual(paths.first, "/api/v1/info")
        XCTAssertTrue(paths.contains("/mcp"))
        XCTAssertEqual(paths.filter { $0 == "/api/v1/info" }.count, 1, "the resolved port should be cached")
    }

    func testUnreachableAppStillListsToolsButRefusesCalls() throws {
        // 127.0.0.2 is loopback but unused, so the whole fallback chain fails fast.
        bridge = try BridgeProcess(env: [
            "PDF_CS_TOKEN": "test-token",
            "PDF_CS_HOST": "127.0.0.2",
            "PDF_CS_PORT": String(try freePort()),
        ])

        bridge.send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#)
        let handshake = try bridge.nextObject(timeout: 30)
        XCTAssertEqual(handshake["id"] as? Int, 1)
        XCTAssertEqual((handshake["result"] as? [String: Any])?["protocolVersion"] as? String, "2025-03-26")

        bridge.send(#"{"jsonrpc":"2.0","id":"l","method":"tools/list"}"#)
        let list = try bridge.nextObject(timeout: 30)
        XCTAssertEqual(list["id"] as? String, "l")
        let tools = try XCTUnwrap((list["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        XCTAssertTrue(tools.contains { $0["name"] as? String == "search_documents" })
        XCTAssertTrue(tools.allSatisfy { ($0["annotations"] as? [String: Any])?["readOnlyHint"] is Bool })

        bridge.send(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"search_documents"}}"#)
        let call = try bridge.nextObject(timeout: 30)
        XCTAssertEqual(call["id"] as? Int, 3)
        XCTAssertEqual((call["error"] as? [String: Any])?["code"] as? Int, -32000)
    }

    func testAppStartedAfterTheClientIsUsedWithoutReconnecting() throws {
        let port = try freePort()
        bridge = try BridgeProcess(env: [
            "PDF_CS_TOKEN": "test-token", "PDF_CS_HOST": "127.0.0.1", "PDF_CS_PORT": String(port),
        ])
        bridge.send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#)
        XCTAssertNotNil(try bridge.nextObject(timeout: 30)["result"])

        server = try StubServer(port: port) { request in
            if request.path == "/api/v1/info" { return StubServer.info(for: request) }
            return Self.result(id: 2, ["from": "app"])
        }
        bridge.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"x"}}"#)
        let response = try bridge.nextObject(timeout: 30)
        XCTAssertEqual((response["result"] as? [String: Any])?["from"] as? String, "app")
    }

    func testWithoutTokenToolsAreListedAndCallsNameTheMissingToken() throws {
        bridge = try BridgeProcess(env: [:])
        bridge.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        XCTAssertNotNil(try bridge.nextObject()["result"])
        bridge.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"x"}}"#)
        let error = try XCTUnwrap(try bridge.nextObject()["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? Int, -32001)
        XCTAssertTrue((error["message"] as? String)?.contains("PDF_CS_TOKEN") == true)
    }

    /// Binds and releases a port so nothing listens on it.
    private func freePort() throws -> UInt16 {
        let probe = try StubServer { request in StubServer.info(for: request) }
        let port = probe.port
        probe.stop()
        Thread.sleep(forTimeInterval: 0.2)
        return port
    }
}
