import Foundation
import XCTest
@testable import Ping_Island

final class CodexRolloutParserIncrementalTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUpWithError() throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-rollout-incremental-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDirectory)
    }

    private let threadId = "019d77a9-b7e4-76d3-996a-adadefcf7a99"

    private func line(_ type: String, _ payload: String, second: Int) -> String {
        #"{"timestamp":"2026-04-10T13:51:\#(String(format: "%02d", second))Z","type":"\#(type)","payload":\#(payload)}"#
    }

    private var metaLine: String {
        line("session_meta", #"{"id":"\#(threadId)","cwd":"/tmp/project","originator":"codex-tui","source":"cli"}"#, second: 0)
    }

    private func userLine(_ text: String, second: Int) -> String {
        line("event_msg", #"{"type":"user_message","message":"\#(text)"}"#, second: second)
    }

    private func agentLine(_ text: String, second: Int) -> String {
        line("event_msg", #"{"type":"agent_message","phase":"final","message":"\#(text)"}"#, second: second)
    }

    private func clientInfo(for url: URL) -> SessionClientInfo {
        SessionClientInfo(kind: .codexCLI, profileID: "codex-cli", name: "Codex", sessionFilePath: url.path)
    }

    private func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    private func parse(_ parser: CodexRolloutParser, _ url: URL) async -> CodexThreadSnapshot? {
        await parser.parseThread(threadId: threadId, fallbackCwd: "/tmp/project", clientInfo: clientInfo(for: url))
    }

    private func parseRequired(_ parser: CodexRolloutParser, _ url: URL) async throws -> CodexThreadSnapshot {
        let snapshot = await parse(parser, url)
        return try XCTUnwrap(snapshot)
    }

    func testAppendParsesOnlyNewLinesAndMatchesFullParse() async throws {
        let url = tempDirectory.appendingPathComponent("rollout-\(threadId).jsonl")
        try ([metaLine, userLine("hi", second: 1)].joined(separator: "\n") + "\n")
            .write(to: url, atomically: true, encoding: .utf8)

        let parser = CodexRolloutParser()
        let first = try await parseRequired(parser, url)
        XCTAssertEqual(first.historyItems.count, 1)
        XCTAssertEqual(first.phase, .processing)

        // Unchanged file: served from cache.
        _ = await parse(parser, url)
        var stats = await parser.stats
        XCTAssertEqual(stats.fullParses, 1)
        XCTAssertEqual(stats.cacheHits, 1)

        try append(agentLine("Hello there", second: 2) + "\n", to: url)
        let second = try await parseRequired(parser, url)
        stats = await parser.stats
        XCTAssertEqual(stats.fullParses, 1, "an append must not trigger a full reparse")
        XCTAssertEqual(stats.incrementalParses, 1)
        XCTAssertEqual(second.historyItems.count, 2)
        XCTAssertEqual(second.preview, "Hello there")
        XCTAssertEqual(second.phase, .idle)

        // The incremental result must equal a fresh full parse of the same file.
        let fresh = try await parseRequired(CodexRolloutParser(), url)
        XCTAssertEqual(second.historyItems.map(\.id), fresh.historyItems.map(\.id))
        XCTAssertEqual(second.preview, fresh.preview)
        XCTAssertEqual(second.phase, fresh.phase)
        XCTAssertEqual(second.conversationInfo.firstUserMessage, fresh.conversationInfo.firstUserMessage)
    }

    func testPartialTrailingLineIsReadAgainOnceComplete() async throws {
        let url = tempDirectory.appendingPathComponent("rollout-\(threadId).jsonl")
        try ([metaLine, userLine("hi", second: 1)].joined(separator: "\n") + "\n")
            .write(to: url, atomically: true, encoding: .utf8)

        let parser = CodexRolloutParser()
        _ = await parse(parser, url)

        let pending = agentLine("Done", second: 3)
        let splitIndex = pending.index(pending.startIndex, offsetBy: pending.count / 2)
        try append(String(pending[..<splitIndex]), to: url)

        let partial = try await parseRequired(parser, url)
        XCTAssertEqual(partial.historyItems.count, 1, "half-written line must not be parsed")

        try append(String(pending[splitIndex...]) + "\n", to: url)
        let complete = try await parseRequired(parser, url)
        XCTAssertEqual(complete.historyItems.count, 2)
        XCTAssertEqual(complete.preview, "Done")

        let fresh = try await parseRequired(CodexRolloutParser(), url)
        XCTAssertEqual(complete.historyItems.map(\.id), fresh.historyItems.map(\.id))
    }

    func testTrailingLineWithoutNewlineIsStillVisible() async throws {
        let url = tempDirectory.appendingPathComponent("rollout-\(threadId).jsonl")
        try [metaLine, userLine("hi", second: 1), agentLine("No newline", second: 2)]
            .joined(separator: "\n")
            .write(to: url, atomically: true, encoding: .utf8)

        let parser = CodexRolloutParser()
        let snapshot = try await parseRequired(parser, url)
        XCTAssertEqual(snapshot.preview, "No newline")
        XCTAssertEqual(snapshot.historyItems.count, 2)

        // Finishing the line later must not duplicate the item.
        try append("\n" + userLine("again", second: 4) + "\n", to: url)
        let next = try await parseRequired(parser, url)
        XCTAssertEqual(next.historyItems.count, 3)
        let fresh = try await parseRequired(CodexRolloutParser(), url)
        XCTAssertEqual(next.historyItems.map(\.id), fresh.historyItems.map(\.id))
    }

    func testTruncatedOrReplacedFileIsReparsedFromScratch() async throws {
        let url = tempDirectory.appendingPathComponent("rollout-\(threadId).jsonl")
        try ([metaLine, userLine("first prompt", second: 1), agentLine("long answer", second: 2)]
            .joined(separator: "\n") + "\n")
            .write(to: url, atomically: true, encoding: .utf8)

        let parser = CodexRolloutParser()
        _ = await parse(parser, url)

        try ([metaLine, userLine("x", second: 5)].joined(separator: "\n") + "\n")
            .write(to: url, atomically: true, encoding: .utf8)
        let snapshot = try await parseRequired(parser, url)
        let stats = await parser.stats
        XCTAssertEqual(stats.fullParses, 2)
        XCTAssertEqual(snapshot.historyItems.count, 1)
        XCTAssertEqual(snapshot.conversationInfo.firstUserMessage, "x")
    }

    func testInPlaceTruncationIsReparsedFromScratch() async throws {
        let url = tempDirectory.appendingPathComponent("rollout-\(threadId).jsonl")
        try ([metaLine, userLine("first prompt", second: 1), agentLine("long answer", second: 2)]
            .joined(separator: "\n") + "\n")
            .write(to: url, atomically: true, encoding: .utf8)

        let parser = CodexRolloutParser()
        _ = await parse(parser, url)

        // Same inode, shorter content.
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data((metaLine + "\n" + userLine("y", second: 6) + "\n").utf8))
        try handle.close()

        let snapshot = try await parseRequired(parser, url)
        let stats = await parser.stats
        XCTAssertEqual(stats.fullParses, 2)
        XCTAssertEqual(snapshot.conversationInfo.firstUserMessage, "y")
    }

    func testEvictDropsCachedState() async throws {
        let url = tempDirectory.appendingPathComponent("rollout-\(threadId).jsonl")
        try (metaLine + "\n" + userLine("hi", second: 1) + "\n").write(to: url, atomically: true, encoding: .utf8)

        let parser = CodexRolloutParser()
        _ = await parse(parser, url)
        var count = await parser.cachedPathCount
        XCTAssertEqual(count, 1)

        await parser.evict(path: url.path)
        count = await parser.cachedPathCount
        XCTAssertEqual(count, 0)

        _ = await parse(parser, url)
        await parser.evict(threadId: threadId)
        count = await parser.cachedPathCount
        XCTAssertEqual(count, 0)

        _ = await parse(parser, url)
        let stats = await parser.stats
        XCTAssertEqual(stats.fullParses, 3)
    }
}
