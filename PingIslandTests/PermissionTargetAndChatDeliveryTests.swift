import Foundation
import XCTest
@testable import Ping_Island

/// Covers the "answer exactly the permission the user saw" rule and the
/// chat-input safety checks.
final class PermissionTargetAndChatDeliveryTests: XCTestCase {
    // MARK: - Helpers

    private func toolItem(_ id: String, status: ToolStatus) -> ChatHistoryItem {
        ChatHistoryItem(
            id: id,
            type: .toolCall(
                ToolCallItem(
                    name: "Bash",
                    input: ["command": "ls"],
                    status: status,
                    result: nil,
                    structuredResult: nil,
                    subagentTools: []
                )
            ),
            timestamp: Date(timeIntervalSince1970: 1)
        )
    }

    private func waitingSession(active: String, chatItems: [ChatHistoryItem]) -> SessionState {
        SessionState(
            sessionId: "s1",
            cwd: "/tmp/project",
            phase: .waitingForApproval(
                PermissionContext(toolUseId: active, toolName: "Bash", toolInput: nil, receivedAt: Date())
            ),
            chatItems: chatItems
        )
    }

    // MARK: - Permission target

    func testLegacyCallerWithoutToolUseIdTargetsActivePermission() {
        let session = waitingSession(active: "P2", chatItems: [])
        XCTAssertEqual(SessionMonitor.resolvePermissionTarget(in: session, requestedToolUseId: nil), "P2")
    }

    func testRenderedToolUseIdThatIsStillActiveIsAnswered() {
        let session = waitingSession(active: "P1", chatItems: [toolItem("P1", status: .waitingForApproval)])
        XCTAssertEqual(SessionMonitor.resolvePermissionTarget(in: session, requestedToolUseId: "P1"), "P1")
    }

    /// Parallel subagents share a sessionId. A newer P2 replaced P1 as the active
    /// permission, but P1 is still waiting. A click on P1 must answer P1, not P2.
    func testClickOnOlderStillPendingPermissionTargetsItNotTheNewerOne() {
        let session = waitingSession(
            active: "P2",
            chatItems: [
                toolItem("P1", status: .waitingForApproval),
                toolItem("P2", status: .waitingForApproval)
            ]
        )
        XCTAssertEqual(SessionMonitor.resolvePermissionTarget(in: session, requestedToolUseId: "P1"), "P1")
    }

    func testClickOnPermissionThatIsNoLongerPendingIsDropped() {
        let session = waitingSession(
            active: "P2",
            chatItems: [
                toolItem("P1", status: .running),
                toolItem("P2", status: .waitingForApproval)
            ]
        )
        XCTAssertNil(SessionMonitor.resolvePermissionTarget(in: session, requestedToolUseId: "P1"))
    }

    func testClickOnUnknownPermissionIsDropped() {
        let session = waitingSession(active: "P2", chatItems: [])
        XCTAssertNil(SessionMonitor.resolvePermissionTarget(in: session, requestedToolUseId: "P-gone"))
    }

    func testNoActivePermissionAndNoRequestedIdResolvesToNil() {
        let session = SessionState(sessionId: "s1", cwd: "/tmp", phase: .processing)
        XCTAssertNil(SessionMonitor.resolvePermissionTarget(in: session, requestedToolUseId: nil))
    }

    // MARK: - Chat input availability

    private func claudeSession(phase: SessionPhase, pane: String?, tty: String?, isInTmux: Bool) -> SessionState {
        SessionState(
            sessionId: "s1",
            cwd: "/tmp/project",
            clientInfo: SessionClientInfo(kind: .claudeCode, tmuxPaneIdentifier: pane),
            tty: tty,
            isInTmux: isInTmux,
            phase: phase
        )
    }

    func testEndedSessionCannotSendEvenWithTtyAndPane() {
        let session = claudeSession(phase: .ended, pane: "%3", tty: "ttys003", isInTmux: true)
        XCTAssertFalse(ChatMessageDelivery.canSend(to: session))
    }

    func testPaneIdentifierCountsAsInTmuxWhenPidIsMissing() {
        let session = claudeSession(phase: .waitingForInput, pane: "%3", tty: nil, isInTmux: false)
        XCTAssertTrue(ChatMessageDelivery.canSend(to: session))
    }

    func testNotInTmuxCannotSend() {
        let session = claudeSession(phase: .waitingForInput, pane: nil, tty: "ttys003", isInTmux: false)
        XCTAssertFalse(ChatMessageDelivery.canSend(to: session))
    }

    func testLegacyTmuxWithTtyCanSend() {
        let session = claudeSession(phase: .idle, pane: nil, tty: "ttys003", isInTmux: true)
        XCTAssertTrue(ChatMessageDelivery.canSend(to: session))
    }

    // MARK: - Parsing

    func testListPanesParsingHandlesSessionNamesWithSpacesViaPaneId() {
        let output = "%1\t/dev/ttys001\n%7\t/dev/ttys009\n"
        XCTAssertEqual(ChatMessageDelivery.paneId(inListPanesOutput: output, matchingTTY: "ttys009"), "%7")
        XCTAssertEqual(ChatMessageDelivery.paneId(inListPanesOutput: output, matchingTTY: "/dev/ttys001"), "%1")
        XCTAssertNil(ChatMessageDelivery.paneId(inListPanesOutput: output, matchingTTY: "ttys002"))
    }

    func testForegroundClaudeDetection() {
        // Native install: argv[0] is "claude" even though the kernel name is the version.
        XCTAssertTrue(ChatMessageDelivery.hasForegroundClaude(inPSOutput: "Ss   -zsh\nS+   claude\n"))
        XCTAssertTrue(ChatMessageDelivery.hasForegroundClaude(inPSOutput: "S+   /Users/me/.local/bin/claude\n"))
        // Claude exists but is not foreground: the shell owns the pane.
        XCTAssertFalse(ChatMessageDelivery.hasForegroundClaude(inPSOutput: "S    claude\nSs+  -zsh\n"))
        // Ended session: only a shell is left.
        XCTAssertFalse(ChatMessageDelivery.hasForegroundClaude(inPSOutput: "Ss+  -zsh\n"))
        XCTAssertFalse(ChatMessageDelivery.hasForegroundClaude(inPSOutput: "S+   claude-helper\n"))
    }

    func testSendKeysArgumentsTerminateOptionsBeforeLiteralText() {
        XCTAssertEqual(
            ToolApprovalHandler.literalSendKeysArguments(target: "%3", keys: "-h please"),
            ["send-keys", "-t", "%3", "-l", "--", "-h please"]
        )
    }
}
