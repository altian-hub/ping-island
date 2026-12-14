import Foundation
import XCTest
@testable import Ping_Island

/// Covers which `! <cmd>` lines in a Claude reply get auto-typed, and reading the
/// final assistant message from a transcript tail (Mini mode path).
final class BangCommandDetectorTests: XCTestCase {

    // MARK: - Detection

    func testInlineCodeBangCommand() {
        let text = "Saved. To view it, run `! open ~/explainers/topic.html`."
        XCTAssertEqual(BangCommandDetector.command(in: text), "open ~/explainers/topic.html")
    }

    func testFencedBlockBangCommand() {
        let text = """
        Run this to log in:

        ```
        ! gcloud auth login
        ```
        """
        XCTAssertEqual(BangCommandDetector.command(in: text), "gcloud auth login")
    }

    func testLastCommandWins() {
        let text = "First `! ls`, then finally `! open out.html`"
        XCTAssertEqual(BangCommandDetector.command(in: text), "open out.html")
        XCTAssertEqual(BangCommandDetector.candidates(in: text), ["ls", "open out.html"])
    }

    func testDistinctCommandsDropsRepeats() {
        let text = "Run `! open a.html`. If that fails, `! open -a Safari a.html`. Again: `! open a.html`"
        XCTAssertEqual(
            BangCommandDetector.distinctCommands(in: text),
            ["open a.html", "open -a Safari a.html"]
        )
    }

    func testSingleRepeatedCommandIsOneCommand() {
        let text = "`! make` — yes, just `! make`"
        XCTAssertEqual(BangCommandDetector.distinctCommands(in: text), ["make"])
    }

    func testTailCarriesTimestamp() {
        let tail = #"{"type":"assistant","uuid":"a1","timestamp":"2026-12-12T10:00:00.123Z","message":{"content":[{"type":"text","text":"x"}]}}"#
        XCTAssertNotNil(BangCommandDetector.finalAssistantMessage(inTranscriptTail: tail)?.timestamp)
    }

    func testFencedAndInlineKeepTextOrder() {
        let text = """
        `! first`

        ```bash
        ! second
        ```
        """
        XCTAssertEqual(BangCommandDetector.candidates(in: text), ["first", "second"])
    }

    func testProseBangIsIgnored() {
        XCTAssertNil(BangCommandDetector.command(in: "Done! open the file when ready."))
        XCTAssertNil(BangCommandDetector.command(in: "! open this is plain prose, not code"))
    }

    func testBangWithoutSpaceIsIgnored() {
        XCTAssertNil(BangCommandDetector.command(in: "use `!important` here"))
        XCTAssertNil(BangCommandDetector.command(in: "compare with `!=`"))
        XCTAssertNil(BangCommandDetector.command(in: "`!flag`"))
    }

    func testDoubleBangAndEmptyAreIgnored() {
        XCTAssertNil(BangCommandDetector.command(in: "`! !ls`"))
        XCTAssertNil(BangCommandDetector.command(in: "`!  `"))
    }

    func testFencedNonBangLinesIgnored() {
        let text = """
        ```swift
        if !ready { return }
        let x = a != b
        ```
        """
        XCTAssertNil(BangCommandDetector.command(in: text))
    }

    func testOverlongCommandIgnored() {
        let long = String(repeating: "a", count: BangCommandDetector.maxCommandLength + 1)
        XCTAssertNil(BangCommandDetector.command(in: "`! \(long)`"))
    }

    // MARK: - Transcript tail

    func testFinalAssistantTextFromTail() {
        let tail = [
            #"{"type":"user","uuid":"u1","message":{"role":"user","content":"hi"}}"#,
            #"{"type":"assistant","uuid":"a1","message":{"role":"assistant","content":[{"type":"text","text":"Run `! open x.html`"}]}}"#,
            #"{"type":"system","uuid":"s1"}"#,
        ].joined(separator: "\n")
        XCTAssertEqual(
            BangCommandDetector.finalAssistantMessage(inTranscriptTail: tail),
            .init(id: "a1", text: "Run `! open x.html`")
        )
    }

    func testPartialFirstLineIsSkipped() {
        let tail = #"t":"half a line"}"# + "\n" +
            #"{"type":"assistant","uuid":"a2","message":{"content":[{"type":"text","text":"ok"}]}}"#
        XCTAssertEqual(BangCommandDetector.finalAssistantMessage(inTranscriptTail: tail)?.id, "a2")
    }

    func testNewerUserPromptMeansNoFinalAssistant() {
        let tail = [
            #"{"type":"assistant","uuid":"a1","message":{"content":[{"type":"text","text":"`! ls`"}]}}"#,
            #"{"type":"user","uuid":"u2","message":{"content":"next"}}"#,
        ].joined(separator: "\n")
        XCTAssertNil(BangCommandDetector.finalAssistantMessage(inTranscriptTail: tail))
    }

    func testTurnEndingOnToolUseHasNoFinalAssistant() {
        let tail = [
            #"{"type":"assistant","uuid":"a1","message":{"content":[{"type":"text","text":"`! ls`"}]}}"#,
            #"{"type":"assistant","uuid":"a2","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{}}]}}"#,
        ].joined(separator: "\n")
        XCTAssertNil(BangCommandDetector.finalAssistantMessage(inTranscriptTail: tail))
    }

    // MARK: - Review regressions

    /// B2: the transcript text (not the newline-collapsed chat copy) keeps a
    /// two-line fenced block as two commands → the picker, never one joined command.
    func testFencedTwoLinesFromTranscriptAreTwoCommands() throws {
        let text = "Run these:\n\n```bash\n! rm -rf build\n! make\n```"
        let line = try JSONSerialization.data(withJSONObject: [
            "type": "assistant", "uuid": "a1",
            "message": ["content": [["type": "text", "text": text]]],
        ])
        let tail = String(decoding: line, as: UTF8.self)
        let message = try XCTUnwrap(BangCommandDetector.finalAssistantMessage(inTranscriptTail: tail))
        XCTAssertEqual(BangCommandDetector.distinctCommands(in: message.text), ["rm -rf build", "make"])
    }

    /// B6: a backtick inside a double-backtick span stays part of the command.
    func testDoubleBacktickSpanKeepsInnerBacktick() {
        let text = "Run ``! rm -rf ~/proj/`basename $PWD` `` now"
        XCTAssertEqual(BangCommandDetector.command(in: text), "rm -rf ~/proj/`basename $PWD`")
    }

    /// B6: an unmatched backtick makes inline spans ambiguous → nothing detected.
    func testStrayBacktickDisablesInlineDetection() {
        let text = "Press the ` key. Use `ls` ! rm -rf tmp `-la`"
        XCTAssertNil(BangCommandDetector.command(in: text))
    }

    func testFencedStillWorksWithStrayInlineBacktick() {
        let text = "Press the ` key.\n\n```\n! make\n```"
        XCTAssertEqual(BangCommandDetector.command(in: text), "make")
    }

    // MARK: - Typer helpers

    func testValidTTY() {
        XCTAssertEqual(BangCommandTyper.validTTY("/dev/ttys004"), "ttys004")
        XCTAssertEqual(BangCommandTyper.validTTY("ttys012"), "ttys012")
        XCTAssertNil(BangCommandTyper.validTTY("x\" & (do shell script \"id\") & \""))
        XCTAssertNil(BangCommandTyper.validTTY("ttys004; rm -rf ~"))
        XCTAssertNil(BangCommandTyper.validTTY(nil))
    }

    func testValidTmuxPane() {
        XCTAssertEqual(BangCommandTyper.validTmuxPane("%12"), "%12")
        XCTAssertNil(BangCommandTyper.validTmuxPane("work:0.1"))
        XCTAssertNil(BangCommandTyper.validTmuxPane("%1; kill-server"))
    }

    /// B7: tmux reads a trailing ";" as a command separator.
    func testTmuxLiteralEscapesTrailingSemicolon() {
        XCTAssertEqual(BangCommandTyper.tmuxLiteral("find . -exec rm {} ;"), "find . -exec rm {} \\;")
        XCTAssertEqual(BangCommandTyper.tmuxLiteral("echo a; echo b"), "echo a; echo b")
    }

    func testClaudeForegroundDetection() {
        XCTAssertTrue(BangCommandTyper.claudeIsForeground(psOutput: "Ss   -zsh\nS+   claude\n"))
        XCTAssertTrue(BangCommandTyper.claudeIsForeground(psOutput: "S+   /Users/x/.local/bin/claude\n"))
        // Claude exited: only the shell is left in the foreground.
        XCTAssertFalse(BangCommandTyper.claudeIsForeground(psOutput: "Ss+  -zsh\n"))
        // Claude backgrounded (no '+').
        XCTAssertFalse(BangCommandTyper.claudeIsForeground(psOutput: "Ss+  -zsh\nT    claude\n"))
        XCTAssertFalse(BangCommandTyper.claudeIsForeground(psOutput: ""))
    }

    func testForegroundClaudePID() {
        XCTAssertEqual(BangCommandTyper.foregroundClaudePID(psOutput: "43033 Ss   -zsh\n 4881 S+   claude\n"), 4881)
        XCTAssertEqual(BangCommandTyper.foregroundClaudePID(psOutput: "12 S+   /Users/x/.local/bin/claude\n"), 12)
        // Claude exited or backgrounded.
        XCTAssertNil(BangCommandTyper.foregroundClaudePID(psOutput: "43033 Ss+  -zsh\n"))
        XCTAssertNil(BangCommandTyper.foregroundClaudePID(psOutput: "43033 Ss+  -zsh\n4881 T    claude\n"))
        // Two foreground claudes: ambiguous.
        XCTAssertNil(BangCommandTyper.foregroundClaudePID(psOutput: "1 S+ claude\n2 S+ claude\n"))
        XCTAssertNil(BangCommandTyper.foregroundClaudePID(psOutput: ""))
    }

    func testCwdFromLsof() {
        XCTAssertEqual(BangCommandTyper.cwdFromLsof("p4881\nfcwd\nn/Users/x/my repo\n"), "/Users/x/my repo")
        XCTAssertNil(BangCommandTyper.cwdFromLsof("p4881\nfcwd\n"))
        XCTAssertNil(BangCommandTyper.cwdFromLsof(""))
    }

    func testGhosttyMatchDirectoriesPreferLaunchFolder() {
        XCTAssertEqual(
            BangCommandTyper.ghosttyMatchDirectories(launchDir: "/Users/x/repo", sessionCwd: "/Users/x/repo/wt"),
            ["/Users/x/repo", "/Users/x/repo/wt"]
        )
        // Same folder after standardizing: tried once.
        XCTAssertEqual(
            BangCommandTyper.ghosttyMatchDirectories(launchDir: "/Users/x/repo/", sessionCwd: "/Users/x/repo"),
            ["/Users/x/repo"]
        )
        // Launch folder unknown: session cwd only.
        XCTAssertEqual(
            BangCommandTyper.ghosttyMatchDirectories(launchDir: nil, sessionCwd: "/Users/x/repo/wt"),
            ["/Users/x/repo/wt"]
        )
        XCTAssertEqual(BangCommandTyper.ghosttyMatchDirectories(launchDir: "relative", sessionCwd: ""), [])
    }

    func testAppleScriptLiteralIsInert() {
        XCTAssertEqual(BangCommandTyper.appleScriptLiteral("a\"b\\c"), "\"a\\\"b\\\\c\"")
        XCTAssertEqual(BangCommandTyper.appleScriptLiteral("x\ny"), "\"xy\"")
    }
}
