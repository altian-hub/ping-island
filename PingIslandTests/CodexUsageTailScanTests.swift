import Foundation
import XCTest
@testable import Ping_Island

final class CodexUsageTailScanTests: XCTestCase {
    private func tokenCountLine(usedPercent: Double, timestamp: String) -> String {
        let object: [String: Any] = [
            "timestamp": timestamp,
            "type": "event_msg",
            "payload": [
                "type": "token_count",
                "rate_limits": [
                    "primary": ["used_percent": usedPercent, "window_minutes": 300, "resets_at": 1_775_158_295],
                ],
            ],
        ]
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private func fillerLine(_ index: Int) -> String {
        #"{"timestamp":"2026-04-03T02:00:00.000Z","type":"event_msg","payload":{"type":"agent_message","message":"filler \#(index) \#(String(repeating: "x", count: 200))"}}"#
    }

    func testFindsLastRateLimitAcrossChunkBoundaries() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-usage-tail-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("2026/04/03/rollout-tail.jsonl")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        // An early and a later rate-limit line, each followed by enough filler
        // to push them several tail chunks away from the end of the file.
        var lines = [tokenCountLine(usedPercent: 10, timestamp: "2026-04-03T01:00:00.000Z")]
        lines += (0..<3_000).map(fillerLine)
        lines.append(tokenCountLine(usedPercent: 42, timestamp: "2026-04-03T01:30:00.000Z"))
        lines += (0..<3_000).map(fillerLine)
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)

        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        XCTAssertGreaterThan(size, CodexUsageLoader.tailChunkSize * 2)

        let snapshot = try XCTUnwrap(CodexUsageLoader.loadLatestSnapshot(from: url, modifiedAt: Date()))
        XCTAssertEqual(snapshot.windows.first?.roundedUsedPercentage, 42)
    }

    func testFindsRateLimitOnFirstLineOfFile() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-usage-head-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("rollout-head.jsonl")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        var lines = [tokenCountLine(usedPercent: 7, timestamp: "2026-04-03T01:00:00.000Z")]
        lines += (0..<2_000).map(fillerLine)
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)

        let snapshot = try XCTUnwrap(CodexUsageLoader.loadLatestSnapshot(from: url, modifiedAt: Date()))
        XCTAssertEqual(snapshot.windows.first?.roundedUsedPercentage, 7)
    }

    func testStopsAtNewestFileWithRateLimits() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-usage-newest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let newURL = root.appendingPathComponent("rollout-new.jsonl")
        let oldURL = root.appendingPathComponent("rollout-old.jsonl")
        try (tokenCountLine(usedPercent: 50, timestamp: "2026-04-03T01:00:00.000Z") + "\n")
            .write(to: newURL, atomically: true, encoding: .utf8)
        try (tokenCountLine(usedPercent: 5, timestamp: "2026-04-02T01:00:00.000Z") + "\n")
            .write(to: oldURL, atomically: true, encoding: .utf8)
        // Event time 2026-04-03T01:00Z is after the old file's mtime, so the old
        // file can be skipped.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_775_178_000)], ofItemAtPath: newURL.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: oldURL.path)

        let snapshot = try XCTUnwrap(try CodexUsageLoader.load(fromRootURL: root))
        XCTAssertEqual(snapshot.windows.first?.roundedUsedPercentage, 50)
    }
}
