import XCTest
@testable import pdf_content_search_mcp

final class ConfigTests: XCTestCase {
    func testPortChainDefaultsWhenUnset() {
        XCTAssertEqual(Config.portChain(from: nil), [44477, 44478, 44479])
    }

    func testConfiguredPortComesFirstAndIsNotDuplicated() {
        XCTAssertEqual(Config.portChain(from: "44479"), [44479, 44477, 44478])
        XCTAssertEqual(Config.portChain(from: "9000"), [9000, 44477, 44478, 44479])
    }

    func testUnusablePortFallsBackToDefaults() {
        XCTAssertEqual(Config.portChain(from: "80"), [44477, 44478, 44479])
        XCTAssertEqual(Config.portChain(from: "nonsense"), [44477, 44478, 44479])
    }

    func testMissingTokenIsRejected() {
        XCTAssertThrowsError(try Config.fromEnvironment([:]))
        XCTAssertThrowsError(try Config.fromEnvironment(["PDF_CS_TOKEN": ""]))
    }

    func testEndpointsUseConfiguredHost() throws {
        let config = try Config.fromEnvironment(["PDF_CS_TOKEN": "t", "PDF_CS_HOST": "localhost"])
        XCTAssertEqual(config.endpoint(port: 44477)?.absoluteString, "http://localhost:44477/mcp")
        XCTAssertEqual(config.infoEndpoint(port: 44477)?.absoluteString, "http://localhost:44477/api/v1/info")
    }
}

final class IncomingTests: XCTestCase {
    func testSingleRequestKeepsRawBytes() {
        let line = Data(#"{"jsonrpc":"2.0","id":7,"method":"ping"}"#.utf8)
        guard case .single(let message) = Incoming.parse(line) else { return XCTFail("expected single") }
        XCTAssertEqual(message.raw, line)
        XCTAssertEqual(message.method, "ping")
        XCTAssertEqual(message.id as? Int, 7)
        XCTAssertFalse(message.isNotification)
    }

    func testNotificationHasNoId() {
        let line = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)
        guard case .single(let message) = Incoming.parse(line) else { return XCTFail("expected single") }
        XCTAssertTrue(message.isNotification)
    }

    func testExplicitNullIdCountsAsNotification() {
        let line = Data(#"{"jsonrpc":"2.0","id":null,"method":"ping"}"#.utf8)
        guard case .single(let message) = Incoming.parse(line) else { return XCTFail("expected single") }
        XCTAssertTrue(message.isNotification)
    }

    func testBatchIsSplitIntoIndividuallySendableMessages() {
        let line = Data(#"[{"jsonrpc":"2.0","id":1,"method":"ping"},{"jsonrpc":"2.0","method":"x"},{"jsonrpc":"2.0","id":"b","method":"ping"}]"#.utf8)
        guard case .batch(let messages) = Incoming.parse(line) else { return XCTFail("expected batch") }
        XCTAssertEqual(messages.count, 3)
        XCTAssertEqual(messages[0].id as? Int, 1)
        XCTAssertTrue(messages[1].isNotification)
        XCTAssertEqual(messages[2].id as? String, "b")
        for message in messages {
            XCTAssertNotNil(try? JSONSerialization.jsonObject(with: message.raw))
        }
    }

    func testEmptyBatchAndGarbageAreDistinguished() {
        guard case .emptyBatch = Incoming.parse(Data("[]".utf8)) else { return XCTFail("expected emptyBatch") }
        guard case .malformed = Incoming.parse(Data("not json".utf8)) else { return XCTFail("expected malformed") }
        guard case .malformed = Incoming.parse(Data("42".utf8)) else { return XCTFail("expected malformed") }
    }

    func testIdKeySeparatesStringsFromNumbers() {
        XCTAssertEqual(Message.idKey("5"), "s:5")
        XCTAssertEqual(Message.idKey(NSNumber(value: 5)), "n:5")
        XCTAssertNil(Message.idKey(nil))
        XCTAssertNotEqual(Message.idKey("5"), Message.idKey(NSNumber(value: 5)))
    }

    func testCancelledNotificationCarriesRequestId() {
        let line = Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":42,"reason":"user"}}"#.utf8)
        guard case .single(let message) = Incoming.parse(line) else { return XCTFail("expected single") }
        let params = try? XCTUnwrap(message.params as? [String: Any])
        XCTAssertEqual(Message.idKey(params?["requestId"]), "n:42")
    }

    func testLeadingAndTrailingWhitespaceIsStripped() {
        let trimmed = Bridge.trimWhitespace(Data("  {\"a\":1}\r".utf8))
        XCTAssertEqual(String(data: trimmed, encoding: .utf8), "{\"a\":1}")
        XCTAssertTrue(Bridge.trimWhitespace(Data(" \r\t".utf8)).isEmpty)
    }
}

final class JsonRpcTests: XCTestCase {
    private func object(_ data: Data?) -> [String: Any] {
        guard let data, let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return dict
    }

    func testErrorLineKeepsIdType() {
        XCTAssertEqual(object(JsonRpc.errorLine(id: 3, code: -32000, message: "x"))["id"] as? Int, 3)
        XCTAssertEqual(object(JsonRpc.errorLine(id: "abc", code: -32000, message: "x"))["id"] as? String, "abc")
        XCTAssertTrue(object(JsonRpc.errorLine(id: nil, code: -32600, message: "x"))["id"] is NSNull)
    }

    func testErrorLineIsWellFormed() {
        let dict = object(JsonRpc.errorLine(id: 1, code: -32001, message: "expired"))
        XCTAssertEqual(dict["jsonrpc"] as? String, "2.0")
        let error = dict["error"] as? [String: Any]
        XCTAssertEqual(error?["code"] as? Int, -32001)
        XCTAssertEqual(error?["message"] as? String, "expired")
    }

    func testBodyIsForwardedVerbatim() {
        let body = Data(#"{"jsonrpc":"2.0","id":1,"result":{"n":1.0000000000000002}}"#.utf8)
        XCTAssertEqual(JsonRpc.line(fromBody: body, contentType: "application/json"), body)
    }

    func testMultilineBodyIsFlattened() throws {
        let body = Data("{\n  \"jsonrpc\": \"2.0\",\n  \"id\": 1\n}".utf8)
        let line = try XCTUnwrap(JsonRpc.line(fromBody: body, contentType: "application/json"))
        XCTAssertFalse(line.contains(0x0A))
        XCTAssertEqual(object(line)["id"] as? Int, 1)
    }

    func testNonJsonRpcBodiesAreRejected() {
        XCTAssertNil(JsonRpc.line(fromBody: Data(#"Session not found"#.utf8), contentType: "text/plain"))
        XCTAssertNil(JsonRpc.line(fromBody: Data(), contentType: "application/json"))
        XCTAssertNil(JsonRpc.line(fromBody: Data("\"just a string\"".utf8), contentType: "application/json"))
    }

    func testSseBodyIsUnwrapped() throws {
        let body = Data("event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":1}\n\n".utf8)
        let line = try XCTUnwrap(JsonRpc.line(fromBody: body, contentType: "text/event-stream"))
        XCTAssertEqual(object(line)["id"] as? Int, 1)
    }

    func testBatchLineCollectsEveryResponse() throws {
        let responses = [
            Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8),
            Data(#"{"jsonrpc":"2.0","id":"b","error":{"code":-32000,"message":"x"}}"#.utf8),
        ]
        let line = try XCTUnwrap(JsonRpc.batchLine(from: responses))
        let array = try XCTUnwrap(try JSONSerialization.jsonObject(with: line) as? [[String: Any]])
        XCTAssertEqual(array.count, 2)
        XCTAssertEqual(array[0]["id"] as? Int, 1)
        XCTAssertEqual(array[1]["id"] as? String, "b")
    }

    func testBatchOfNotificationsProducesNoLine() {
        XCTAssertNil(JsonRpc.batchLine(from: []))
    }

    func testDetailIsLiftedOutOfTheAppsErrorBodies() {
        XCTAssertEqual(JsonRpc.detail(fromBody: Data(#"{"error":"Session not found or expired"}"#.utf8)),
                       "Session not found or expired")
        XCTAssertEqual(JsonRpc.detail(fromBody: Data(#"{"error":{"code":"forbidden","message":"cross-origin request"}}"#.utf8)),
                       "cross-origin request")
        XCTAssertEqual(JsonRpc.detail(fromBody: Data("plain trouble\n".utf8)), "plain trouble")
        XCTAssertNil(JsonRpc.detail(fromBody: Data()))
        XCTAssertNil(JsonRpc.detail(fromBody: Data(#"{"result":{}}"#.utf8)))
    }
}

final class InfoProbeTests: XCTestCase {
    func testOurInfoPayloadIsRecognised() {
        let body = Data(#"{"bundle_id":"software.juergenkoller.pdfcontentsearch","port":44477}"#.utf8)
        XCTAssertTrue(Bridge.isOurApp(body, port: 44477))
    }

    func testForeignBundleIsRejected() {
        let body = Data(#"{"bundle_id":"com.example.other","port":44477}"#.utf8)
        XCTAssertFalse(Bridge.isOurApp(body, port: 44477))
    }

    func testPortMismatchIsRejected() {
        let body = Data(#"{"bundle_id":"software.juergenkoller.pdfcontentsearch","port":44478}"#.utf8)
        XCTAssertFalse(Bridge.isOurApp(body, port: 44477))
    }

    func testGenericHealthPayloadIsRejected() {
        XCTAssertFalse(Bridge.isOurApp(Data(#"{"status":"ok","version":"1.0","uptime":1}"#.utf8), port: 44477))
        XCTAssertFalse(Bridge.isOurApp(Data("<html></html>".utf8), port: 44477))
    }
}

final class HandshakeGateTests: XCTestCase {
    func testWaitBlocksUntilHandshakeEnds() {
        let gate = HandshakeGate()
        gate.begin()

        let lock = NSLock()
        var handshakeDone = false
        var passedTooEarly = false

        let opened = expectation(description: "gate opened")
        DispatchQueue.global().async {
            gate.waitUntilIdle()
            lock.lock()
            passedTooEarly = !handshakeDone
            lock.unlock()
            opened.fulfill()
        }

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
            lock.lock()
            handshakeDone = true
            lock.unlock()
            gate.end()
        }

        wait(for: [opened], timeout: 2)
        XCTAssertFalse(passedTooEarly, "waiters must not pass while a handshake is running")
    }

    func testIdleGateDoesNotBlock() {
        let gate = HandshakeGate()
        gate.begin()
        gate.end()
        gate.waitUntilIdle()
    }
}
