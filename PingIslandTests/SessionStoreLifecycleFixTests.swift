import XCTest
@testable import Ping_Island

/// Regression coverage for session-lifecycle fixes in SessionStore,
/// ConversationParser and the phantom-session filter.
final class SessionStoreLifecycleFixTests: XCTestCase {
    private let clientInfo = SessionClientInfo(
        kind: .claudeCode,
        profileID: "claude_code",
        name: "Claude Code",
        bundleIdentifier: "com.anthropic.claudecode"
    )

    private func makeEvent(
        sessionId: String,
        event: String,
        status: String,
        tool: String? = nil,
        toolUseId: String? = nil,
        toolInput: [String: AnyCodable]? = nil
    ) -> HookEvent {
        HookEvent(
            sessionId: sessionId,
            cwd: "/tmp/project",
            event: event,
            status: status,
            provider: .claude,
            clientInfo: clientInfo,
            pid: nil,
            tty: nil,
            tool: tool,
            toolInput: toolInput,
            toolUseId: toolUseId,
            notificationType: nil,
            message: nil
        )
    }

    // MARK: - SubagentStop

    func testSubagentStopLabelledEndedDoesNotEndParentSession() async {
        let sessionId = "claude-subagentstop-\(UUID().uuidString)"
        let store = SessionStore.shared

        await store.process(.hookReceived(makeEvent(
            sessionId: sessionId, event: "PreToolUse", status: "running_tool",
            tool: "Bash", toolUseId: "tool-a", toolInput: ["command": AnyCodable("ls")]
        )))
        await store.process(.hookReceived(makeEvent(
            sessionId: sessionId, event: "PermissionRequest", status: "waiting_for_approval",
            tool: "Bash", toolUseId: "tool-a", toolInput: ["command": AnyCodable("ls")]
        )))
        await store.process(.permissionAutoApprovalChanged(sessionId: sessionId, isEnabled: true))

        // Older bridges label SubagentStop as "ended" (event name contains "stop").
        await store.process(.hookReceived(makeEvent(
            sessionId: sessionId, event: "SubagentStop", status: "ended"
        )))

        let session = await store.session(for: sessionId)
        XCTAssertNotEqual(session?.phase, .ended)
        XCTAssertTrue(session?.phase.isWaitingForApproval ?? false)
        XCTAssertEqual(session?.activePermission?.toolUseId, "tool-a")
        XCTAssertTrue(session?.autoApprovePermissions ?? false)

        await store.process(.sessionArchived(sessionId: sessionId))
    }

    func testPlainStopStillEndsSession() async {
        let sessionId = "claude-stop-\(UUID().uuidString)"
        let store = SessionStore.shared

        await store.process(.hookReceived(makeEvent(
            sessionId: sessionId, event: "UserPromptSubmit", status: "processing"
        )))
        await store.process(.hookReceived(makeEvent(
            sessionId: sessionId, event: "Stop", status: "ended"
        )))

        let session = await store.session(for: sessionId)
        XCTAssertEqual(session?.phase, .ended)

        await store.process(.sessionArchived(sessionId: sessionId))
    }

    // MARK: - Late transcript sync

    func testLateSyncWithInterruptMarkerDoesNotPromoteIdleSession() async {
        let sessionId = "claude-interrupt-\(UUID().uuidString)"
        let store = SessionStore.shared

        await store.process(.hookReceived(makeEvent(
            sessionId: sessionId, event: "UserPromptSubmit", status: "processing"
        )))
        await store.process(.interruptDetected(sessionId: sessionId))
        var session = await store.session(for: sessionId)
        XCTAssertEqual(session?.phase, .idle)

        // Debounced sync lands after the interrupt and carries the marker
        // ("[Request interrupted by user]") plus an older assistant message.
        let marker = ChatMessage(id: "m-int", role: .user, timestamp: Date(), content: [.interrupted])
        let older = ChatMessage(
            id: "m-old", role: .assistant,
            timestamp: Date().addingTimeInterval(-30), content: [.text("working")]
        )
        await store.process(.fileUpdated(FileUpdatePayload(
            sessionId: sessionId, cwd: "/tmp/project", messages: [older, marker],
            isIncremental: true, completedToolIds: [], toolResults: [:], structuredResults: [:]
        )))
        session = await store.session(for: sessionId)
        XCTAssertEqual(session?.phase, .idle)

        // A genuinely new message does promote.
        let fresh = ChatMessage(
            id: "m-new", role: .user,
            timestamp: Date().addingTimeInterval(5), content: [.text("next")]
        )
        await store.process(.fileUpdated(FileUpdatePayload(
            sessionId: sessionId, cwd: "/tmp/project", messages: [fresh],
            isIncremental: true, completedToolIds: [], toolResults: [:], structuredResults: [:]
        )))
        session = await store.session(for: sessionId)
        XCTAssertEqual(session?.phase, .processing)

        await store.process(.sessionArchived(sessionId: sessionId))
    }

    func testFinalSyncAfterStopDoesNotResumeEndedSession() async {
        let sessionId = "claude-final-sync-\(UUID().uuidString)"
        let store = SessionStore.shared

        await store.process(.hookReceived(makeEvent(
            sessionId: sessionId, event: "UserPromptSubmit", status: "processing"
        )))
        await store.process(.hookReceived(makeEvent(
            sessionId: sessionId, event: "Stop", status: "ended"
        )))

        // The turn's own user prompt, written before Stop, arrives late.
        let prompt = ChatMessage(
            id: "p1", role: .user,
            timestamp: Date().addingTimeInterval(-10), content: [.text("hi")]
        )
        await store.process(.fileUpdated(FileUpdatePayload(
            sessionId: sessionId, cwd: "/tmp/project", messages: [prompt],
            isIncremental: true, completedToolIds: [], toolResults: [:], structuredResults: [:]
        )))

        let session = await store.session(for: sessionId)
        XCTAssertEqual(session?.phase, .ended)

        await store.process(.sessionArchived(sessionId: sessionId))
    }

    // MARK: - Reentrancy

    func testConcurrentHookEventsForOneSessionAreAllApplied() async {
        let sessionId = "claude-reentrancy-\(UUID().uuidString)"
        let store = SessionStore.shared

        await store.process(.hookReceived(makeEvent(
            sessionId: sessionId, event: "UserPromptSubmit", status: "processing"
        )))

        // Interleave many events: each one suspends inside processHookEvent
        // (actor hops), so a stale write-back would drop the others' tools.
        let toolIds = (0..<16).map { "tool-\($0)" }
        await withTaskGroup(of: Void.self) { group in
            for toolId in toolIds {
                group.addTask {
                    await store.process(.hookReceived(self.makeEvent(
                        sessionId: sessionId, event: "PreToolUse", status: "running_tool",
                        tool: "Read", toolUseId: toolId
                    )))
                }
            }
        }

        let session = await store.session(for: sessionId)
        let presentIds = Set(session?.chatItems.map(\.id) ?? [])
        XCTAssertEqual(presentIds.intersection(toolIds).count, toolIds.count)

        await store.process(.sessionArchived(sessionId: sessionId))
    }

    func testApprovalSurvivesInterleavedHookEvent() async {
        let sessionId = "claude-reentrancy-approval-\(UUID().uuidString)"
        let store = SessionStore.shared

        await store.process(.hookReceived(makeEvent(
            sessionId: sessionId, event: "PreToolUse", status: "running_tool",
            tool: "Bash", toolUseId: "tool-a"
        )))

        async let approval: Void = store.process(.hookReceived(makeEvent(
            sessionId: sessionId, event: "PermissionRequest", status: "waiting_for_approval",
            tool: "Bash", toolUseId: "tool-a", toolInput: ["command": AnyCodable("rm -rf build")]
        )))
        async let other: Void = store.process(.hookReceived(makeEvent(
            sessionId: sessionId, event: "Notification", status: "notification"
        )))
        _ = await (approval, other)

        let session = await store.session(for: sessionId)
        XCTAssertTrue(session?.phase.isWaitingForApproval ?? false)
        XCTAssertEqual(session?.activePermission?.toolUseId, "tool-a")

        await store.process(.sessionArchived(sessionId: sessionId))
    }

    // MARK: - Next queued approval keeps its input

    func testNextQueuedApprovalCarriesToolInput() async {
        let sessionId = "claude-queued-input-\(UUID().uuidString)"
        let store = SessionStore.shared

        for (toolId, command) in [("tool-1", "echo one"), ("tool-2", "echo two")] {
            await store.process(.hookReceived(makeEvent(
                sessionId: sessionId, event: "PreToolUse", status: "running_tool",
                tool: "Bash", toolUseId: toolId, toolInput: ["command": AnyCodable(command)]
            )))
            await store.process(.hookReceived(makeEvent(
                sessionId: sessionId, event: "PermissionRequest", status: "waiting_for_approval",
                tool: "Bash", toolUseId: toolId, toolInput: ["command": AnyCodable(command)]
            )))
        }

        var session = await store.session(for: sessionId)
        let first = session?.activePermission?.toolUseId
        XCTAssertNotNil(first)
        await store.process(.permissionApproved(sessionId: sessionId, toolUseId: first ?? ""))

        session = await store.session(for: sessionId)
        let next = session?.activePermission
        XCTAssertNotNil(next)
        XCTAssertNotEqual(next?.toolUseId, first)
        let expected = next?.toolUseId == "tool-1" ? "echo one" : "echo two"
        XCTAssertEqual(next?.toolInput?["command"]?.value as? String, expected)

        await store.process(.sessionArchived(sessionId: sessionId))
    }

    // MARK: - Phantom filter

    func testRemoteClaudeSessionWithoutLocalTranscriptIsNotHidden() {
        let session = SessionState(
            sessionId: "remote-\(UUID().uuidString)",
            cwd: "/srv/project",
            provider: .claude,
            clientInfo: SessionClientInfo(
                kind: .claudeCode,
                name: "Claude Code",
                sessionFilePath: "/nonexistent/remote/\(UUID().uuidString).jsonl"
            ),
            ingress: .remoteBridge,
            phase: .processing
        )
        XCTAssertFalse(session.isLikelyEmptyClaudePlaceholderForUI)
    }

    func testClaudeSessionWithPendingApprovalIsNotHidden() {
        let session = SessionState(
            sessionId: "pending-\(UUID().uuidString)",
            cwd: "/tmp/project",
            provider: .claude,
            clientInfo: SessionClientInfo(
                kind: .claudeCode,
                name: "Claude Code",
                sessionFilePath: "/nonexistent/\(UUID().uuidString).jsonl"
            ),
            phase: .waitingForApproval(PermissionContext(
                toolUseId: "tool-a", toolName: "Bash", toolInput: nil, receivedAt: Date()
            ))
        )
        XCTAssertFalse(session.isLikelyEmptyClaudePlaceholderForUI)
    }

    func testLocalClaudePhantomIsStillHidden() {
        let session = SessionState(
            sessionId: "phantom-\(UUID().uuidString)",
            cwd: "/tmp/project",
            provider: .claude,
            clientInfo: SessionClientInfo(
                kind: .claudeCode,
                name: "Claude Code",
                sessionFilePath: "/nonexistent/\(UUID().uuidString).jsonl"
            ),
            phase: .waitingForInput
        )
        XCTAssertTrue(session.isLikelyEmptyClaudePlaceholderForUI)
    }

    // MARK: - ConversationParser incremental reads

    func testIncrementalParseReturnsOnlyNewMessagesAndWaitsForPartialLine() async throws {
        let sessionId = "parser-tail-\(UUID().uuidString)"
        let path = NSTemporaryDirectory() + "ping-island-\(sessionId).jsonl"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let parser = ConversationParser.shared

        let line1 = "{\"type\":\"user\",\"uuid\":\"u1\",\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"message\":{\"role\":\"user\",\"content\":\"first\"}}\n"
        try line1.write(toFile: path, atomically: true, encoding: .utf8)

        let first = await parser.parseIncremental(sessionId: sessionId, cwd: "/tmp", explicitFilePath: path)
        XCTAssertEqual(first.newMessages.count, 1)

        // No new bytes: nothing new (this used to return the whole transcript).
        let unchanged = await parser.parseIncremental(sessionId: sessionId, cwd: "/tmp", explicitFilePath: path)
        XCTAssertTrue(unchanged.newMessages.isEmpty)

        // A half-written line must not be consumed (or skipped).
        let line2 = "{\"type\":\"assistant\",\"uuid\":\"a1\",\"timestamp\":\"2026-01-01T00:00:01.000Z\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"second\"}]}}\n"
        let splitIndex = line2.index(line2.startIndex, offsetBy: 30)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line2[..<splitIndex].utf8))
        let partial = await parser.parseIncremental(sessionId: sessionId, cwd: "/tmp", explicitFilePath: path)
        XCTAssertTrue(partial.newMessages.isEmpty)

        try handle.write(contentsOf: Data(line2[splitIndex...].utf8))
        try handle.close()
        let completed = await parser.parseIncremental(sessionId: sessionId, cwd: "/tmp", explicitFilePath: path)
        XCTAssertEqual(completed.newMessages.count, 1)
        XCTAssertEqual(completed.newMessages.first?.role, .assistant)
        XCTAssertEqual(completed.allMessages.count, 2)

        await parser.resetState(for: sessionId)
    }
}
