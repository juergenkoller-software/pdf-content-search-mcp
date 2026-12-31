import Foundation

/// Answers the discovery methods while the app cannot be reached, so a client
/// that starts before the app still connects and MCP directories can list the
/// tools. Everything else keeps failing with a clear message. Once the app is
/// up, requests go through without reconnecting.
enum OfflineCatalog {
    /// Same versions as McpHandler.supportedProtocolVersions in the app.
    static let protocolVersions = ["2025-06-18", "2025-03-26"]

    static func result(for message: Message) -> Any? {
        switch message.method {
        case "initialize":
            let requested = (message.params as? [String: Any])?["protocolVersion"] as? String
            let version = requested.flatMap { protocolVersions.contains($0) ? $0 : nil } ?? protocolVersions[0]
            return [
                "protocolVersion": version,
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "PDF Content Search", "version": appVersion],
                "instructions": "PDF Content Search was not reachable when this session started. Tool calls need the "
                    + "app running with its API server switched on (Settings → Integrations). Once it is, they work "
                    + "without reconnecting.",
            ] as [String: Any]
        case "tools/list":
            return try? JSONSerialization.jsonObject(with: Data(toolsJSON.utf8))
        case "ping":
            return [String: Any]()
        default:
            return nil
        }
    }

    static func line(for message: Message) -> Data? {
        guard let id = message.id, let result = result(for: message) else { return nil }
        return try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])
    }
}
