import XCTest
@testable import Ping_Island

/// Hook payload values (tty, terminal ids, paths, titles) are untrusted. These tests
/// check that they cannot break out of AppleScript string literals, and that the
/// generated IDE extension no longer writes files named in a URI.
final class AppleScriptInjectionTests: XCTestCase {
    private let injection = "x\" & (do shell script \"touch /tmp/pwned\") & \""

    // MARK: - String literal escaper

    func testStringLiteralEscapesQuotesAndBackslashes() {
        XCTAssertEqual(TerminalSessionFocuser.appleScriptStringLiteral("plain"), "\"plain\"")
        XCTAssertEqual(TerminalSessionFocuser.appleScriptStringLiteral("a\"b"), "\"a\\\"b\"")
        XCTAssertEqual(TerminalSessionFocuser.appleScriptStringLiteral("a\\b"), "\"a\\\\b\"")
        XCTAssertEqual(TerminalSessionFocuser.appleScriptStringLiteral("a\\\"b"), "\"a\\\\\\\"b\"")
    }

    func testStringLiteralDropsControlCharactersAndLineBreaks() {
        let literal = TerminalSessionFocuser.appleScriptStringLiteral(
            "a\nb\rc\td\u{0}e\u{7F}f\u{85}g\u{2028}h\u{2029}i"
        )
        XCTAssertEqual(literal, "\"abcdefghi\"")
    }

    func testStringLiteralKeepsInjectionInertInsideOneLiteral() {
        let literal = TerminalSessionFocuser.appleScriptStringLiteral(injection)
        XCTAssertTrue(Self.isSingleInertLiteral(literal), literal)
        XCTAssertEqual(Self.unescapeLiteral(literal), injection)
    }

    func testStringLiteralHandlesTrailingBackslashAttack() {
        // A trailing backslash must not escape the closing quote.
        let literal = TerminalSessionFocuser.appleScriptStringLiteral("abc\\")
        XCTAssertEqual(literal, "\"abc\\\\\"")
        XCTAssertTrue(Self.isSingleInertLiteral(literal), literal)
    }

    func testStringLiteralKeepsNonASCIIText() {
        XCTAssertEqual(
            TerminalSessionFocuser.appleScriptStringLiteral("/Users/示例/项目 é"),
            "\"/Users/示例/项目 é\""
        )
    }

    // MARK: - TTY validation

    func testValidatedTTYNameAcceptsRealTTYNames() {
        XCTAssertEqual(TerminalSessionFocuser.validatedTTYName("ttys012"), "ttys012")
        XCTAssertEqual(TerminalSessionFocuser.validatedTTYName("/dev/ttys012"), "ttys012")
        XCTAssertEqual(TerminalSessionFocuser.validatedTTYName("  /dev/ttys194\n"), "ttys194")
        XCTAssertEqual(TerminalSessionFocuser.validatedTTYName("tty1"), "tty1")
        XCTAssertEqual(TerminalSessionFocuser.validatedTTYName("pts/3"), "pts/3")
        // Surrounding whitespace is trimmed; interior line breaks are rejected below.
        XCTAssertEqual(TerminalSessionFocuser.validatedTTYName("ttys012\n"), "ttys012")
    }

    func testValidatedTTYNameRejectsMalformedValues() {
        let rejected: [String?] = [
            nil,
            "",
            "   ",
            injection,
            "ttys012\"",
            "ttys012\ndo shell script \"id\"",
            "ttys012\nttys013",
            "/dev/ttys012 & x",
            "../ttys012",
            "/dev//dev/ttys012",
            "ttys",
            "console",
            "?",
            "pts/../1",
            "ttys0123456789"
        ]
        for value in rejected {
            XCTAssertNil(
                TerminalSessionFocuser.validatedTTYName(value),
                "expected rejection for \(String(describing: value))"
            )
        }
    }

    // MARK: - Generated scripts

    func testTerminalScriptQuotesValidatedTTY() {
        let script = TerminalSessionFocuser.terminalScriptLines(forValidatedTTY: "ttys012")
            .joined(separator: "\n")
        XCTAssertTrue(script.contains("set shortTTY to \"ttys012\""))
        XCTAssertTrue(script.contains("set fullTTY to \"/dev/ttys012\""))
    }

    func testITermScriptIgnoresInjectedTTYAndEscapesSessionIdentifier() {
        let lines = TerminalSessionFocuser.iTermSelectionScriptLinesForTesting(
            tty: injection,
            sessionIdentifier: "w0t0p0:\(injection)"
        )
        let script = lines.joined(separator: "\n")

        // The malformed tty is dropped, so the session id selector is used instead.
        XCTAssertFalse(script.contains("set sessionTTY to tty of theSession"))
        XCTAssertFalse(script.contains("do shell script \""))
        Self.assertEveryLiteralIsInert(lines)
    }

    func testITermTitleHintScriptEscapesInjection() {
        let lines = TerminalSessionFocuser.iTermSelectionScriptLinesForTesting(
            tty: nil,
            sessionIdentifier: nil,
            titleHint: injection
        )
        XCTAssertFalse(lines.isEmpty)
        XCTAssertFalse(lines.joined(separator: "\n").contains("do shell script \""))
        Self.assertEveryLiteralIsInert(lines)
    }

    func testGhosttyScriptEscapesWorkspacePathNameAndTitleHint() {
        let lines = TerminalSessionFocuser.ghosttySelectionScriptLines(
            terminalSessionIdentifier: injection,
            workspacePath: "/tmp/\(injection)\nactivate",
            titleHint: "host\(injection)"
        )
        let script = lines.joined(separator: "\n")

        // Non-UUID terminal ids are dropped.
        XCTAssertFalse(script.contains("set targetTerminalID"))
        XCTAssertFalse(script.contains("do shell script \""))
        Self.assertEveryLiteralIsInert(lines)
    }

    // MARK: - IDE extension

    @MainActor
    func testGeneratedIDEExtensionHasNoProbeFileWrite() {
        XCTAssertFalse(ClientProfileRegistry.ideExtensionProfiles.isEmpty)
        for profile in ClientProfileRegistry.ideExtensionProfiles {
            let script = IDEExtensionInstaller.generatedExtensionScriptForTesting(profile)
            XCTAssertFalse(script.contains("probe"), profile.id)
            XCTAssertFalse(script.contains("writeFileSync"), profile.id)
            XCTAssertFalse(script.contains("require('fs')"), profile.id)
            XCTAssertTrue(script.contains("handleSetupURI"), profile.id)
        }
    }

    // MARK: - Launch URLs

    func testSafeLaunchURLRejectsFileAndSchemelessURLs() {
        XCTAssertNil(SessionLauncher.safeLaunchURL(nil))
        XCTAssertNil(SessionLauncher.safeLaunchURL(""))
        XCTAssertNil(SessionLauncher.safeLaunchURL("file:///Applications/Calculator.app"))
        XCTAssertNil(SessionLauncher.safeLaunchURL("FILE:///tmp/x.command"))
        XCTAssertNil(SessionLauncher.safeLaunchURL("/tmp/x.command"))
        XCTAssertNotNil(SessionLauncher.safeLaunchURL("codex://threads/abc"))
        XCTAssertNotNil(SessionLauncher.safeLaunchURL("vscode://file/Users/me/proj"))
        XCTAssertNotNil(SessionLauncher.safeLaunchURL("Cursor://file/Users/me/proj"))
        XCTAssertNotNil(SessionLauncher.safeLaunchURL("https://example.com/x"))
        XCTAssertNil(SessionLauncher.safeLaunchURL("x-apple.systempreferences:com.apple.preference.security"))
        XCTAssertNil(SessionLauncher.safeLaunchURL("smb://evil.example/share"))
        XCTAssertNil(SessionLauncher.safeLaunchURL("javascript:alert(1)"))
        XCTAssertNotNil(SessionLauncher.safeLaunchURL("cursor://file/Users/me/project"))
    }

    // MARK: - Helpers

    /// Lexes AppleScript source the way the compiler does for string literals and
    /// returns the literals plus the code outside them.
    private static func lex(_ line: String) -> (literals: [String], code: String, unterminated: Bool) {
        var literals: [String] = []
        var code = ""
        var current = ""
        var inString = false
        var escaping = false
        for character in line {
            if inString {
                if escaping {
                    current.append(character)
                    escaping = false
                } else if character == "\\" {
                    current.append(character)
                    escaping = true
                } else if character == "\"" {
                    literals.append(current)
                    current = ""
                    inString = false
                } else {
                    current.append(character)
                }
            } else if character == "\"" {
                inString = true
            } else {
                code.append(character)
            }
        }
        return (literals, code, inString)
    }

    private static func isSingleInertLiteral(_ literal: String) -> Bool {
        let result = lex(literal)
        return !result.unterminated && result.literals.count == 1 && result.code.isEmpty
            && !literal.contains("\n") && !literal.contains("\r")
    }

    private static func unescapeLiteral(_ literal: String) -> String {
        var output = ""
        var escaping = false
        for character in literal.dropFirst().dropLast() {
            if escaping {
                output.append(character)
                escaping = false
            } else if character == "\\" {
                escaping = true
            } else {
                output.append(character)
            }
        }
        return output
    }

    /// Fails if any script line has code outside literals that mentions
    /// `do shell script`, or an unterminated literal, or a raw line break.
    private static func assertEveryLiteralIsInert(
        _ lines: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for scriptLine in lines {
            XCTAssertFalse(scriptLine.contains("\n"), scriptLine, file: file, line: line)
            XCTAssertFalse(scriptLine.contains("\r"), scriptLine, file: file, line: line)
            let result = lex(scriptLine)
            XCTAssertFalse(result.unterminated, scriptLine, file: file, line: line)
            XCTAssertFalse(result.code.contains("do shell script"), scriptLine, file: file, line: line)
        }
    }
}
