import Foundation
import XCTest

/// Runs the built bridge binary and talks to it over stdin/stdout.
final class BridgeProcess {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()

    private let lock = NSCondition()
    private var lines: [Data] = []
    private var buffer = Data()
    private var log = Data()

    var stderrText: String { String(data: log, encoding: .utf8) ?? "" }

    init(env: [String: String]) throws {
        process.executableURL = BridgeProcess.binaryURL
        process.environment = env
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors

        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            self?.collect(handle.availableData)
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
            self?.log.append(handle.availableData)
        }
        try process.run()
    }

    private func collect(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            lines.append(buffer.subdata(in: buffer.startIndex..<newline))
            buffer.removeSubrange(buffer.startIndex...newline)
        }
        lock.broadcast()
        lock.unlock()
    }

    func send(_ json: String) {
        input.fileHandleForWriting.write(Data((json + "\n").utf8))
    }

    /// Next line from stdout, parsed as a JSON-RPC object.
    func nextObject(timeout: TimeInterval = 5) throws -> [String: Any] {
        let raw = try nextLine(timeout: timeout)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any],
                             "not a JSON-RPC object: \(String(data: raw, encoding: .utf8) ?? "<binary>")")
    }

    func nextArray(timeout: TimeInterval = 5) throws -> [[String: Any]] {
        let raw = try nextLine(timeout: timeout)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [[String: Any]],
                             "not a JSON-RPC batch: \(String(data: raw, encoding: .utf8) ?? "<binary>")")
    }

    func nextLine(timeout: TimeInterval = 5) throws -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        lock.lock()
        defer { lock.unlock() }
        while lines.isEmpty {
            guard lock.wait(until: deadline) else {
                throw NSError(domain: "BridgeProcess", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "timeout waiting for stdout"])
            }
        }
        return lines.removeFirst()
    }

    func expectNoOutput(within seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
        lock.lock()
        let pending = lines.count
        lock.unlock()
        XCTAssertEqual(pending, 0, "bridge wrote unexpected output")
    }

    func stop() {
        try? input.fileHandleForWriting.close()
        process.waitUntilExit()
        output.fileHandleForReading.readabilityHandler = nil
        errors.fileHandleForReading.readabilityHandler = nil
    }

    static var binaryURL: URL {
        let bundle = Bundle(for: BridgeProcess.self).bundleURL.deletingLastPathComponent()
        return bundle.appendingPathComponent("pdf-content-search-mcp")
    }
}
