//
//  BangCommandTyper.swift
//  PingIsland
//
//  Types `!` + cmd + Enter into the Claude Code prompt of one session — only
//  when the target is proven to be that session, never "whatever is in front".
//
//  Gate (checked right before typing): Claude is the foreground process of the
//  session's tty (`ps -t <tty>`: stat has `+`, comm basename is `claude`). That
//  separates "turn finished" from "Claude exited and a shell owns the tty now".
//
//  Targets, in order:
//  - tmux pane id from the bridge (`TMUX_PANE`): `tmux [-S socket] send-keys`.
//  - Ghostty: the single terminal whose working directory is the folder the
//    foreground `claude` was started in (its process cwd, via `lsof`), else the
//    session cwd (which moves when the Bash tool `cd`s). Typed via Ghostty's
//    AppleScript `input text` / `send key "enter"`. No focus change.
//    (`send key` carries no text, so Shift+digit1 inserts nothing; `!` must go
//    through `input text`.)
//    Ghostty does not expose a terminal's tty, so >1 match → refuse.
//  - iTerm2: the session whose `tty` is the session tty, `write text`. No focus change.
//  - Terminal.app: the tab whose `tty` matches is selected and brought front,
//    the front tab's tty is re-checked, then key events are posted
//    (Accessibility), and the previous app is re-activated.
//  - Anything else: refused; the panel offers to copy the command instead.
//
//  `!` is sent as its own keystroke first, then a pause: Claude Code switches
//  the prompt into bash mode when `!` is *typed* into an empty input.
//

import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os.log

enum BangCommandTypeError: Error, Equatable {
    case remoteSession
    case claudeNotInForeground
    case tmuxFailed
    case ghosttyTerminalNotUnique(Int)
    case terminalSessionNotFound
    case accessibilityNotGranted
    case frontTabMismatch
    case unsupportedTerminal(String?)
    case scriptFailed

    var message: String {
        switch self {
        case .remoteSession:
            return "Remote sessions are not supported"
        case .claudeNotInForeground:
            return "Claude is not running in that terminal any more"
        case .tmuxFailed:
            return "tmux send-keys failed"
        case .ghosttyTerminalNotUnique(let count):
            return count == 0
                ? "Could not find the Ghostty terminal for this session"
                : "\(count) Ghostty terminals share this folder; not sure which one"
        case .terminalSessionNotFound:
            return "Could not find the terminal tab for this session"
        case .accessibilityNotGranted:
            return "Grant Accessibility permission to PingIsland"
        case .frontTabMismatch:
            return "The session's tab did not come to front"
        case .unsupportedTerminal(let bundle):
            return "Typing into \(bundle ?? "this terminal") is not supported"
        case .scriptFailed:
            return "The terminal's AppleScript call failed"
        }
    }

    /// Failures where copying the command is the useful fallback.
    var offersCopy: Bool {
        switch self {
        case .claudeNotInForeground, .remoteSession:
            return false
        default:
            return true
        }
    }
}

/// Where the command will be typed, resolved and validated up front.
enum BangCommandTarget: Equatable {
    case tmux(pane: String, socket: String?)
    case ghostty
    case iTerm
    case terminalApp
    case unsupported(String?)

    static let ghosttyBundle = "com.mitchellh.ghostty"
    static let iTermBundle = "com.googlecode.iterm2"
    static let terminalBundle = "com.apple.Terminal"

    static func resolve(for session: SessionState) -> BangCommandTarget {
        if let pane = BangCommandTyper.validTmuxPane(session.clientInfo.tmuxPaneIdentifier) {
            return .tmux(pane: pane, socket: BangCommandTyper.tmuxSocket(from: session.clientInfo.tmuxSessionIdentifier))
        }
        switch session.clientInfo.terminalBundleIdentifier {
        case ghosttyBundle: return .ghostty
        case iTermBundle: return .iTerm
        case terminalBundle: return .terminalApp
        case let other: return .unsupported(other)
        }
    }
}

@MainActor
enum BangCommandTyper {
    private static let logger = Logger(subsystem: "com.wudanwu.pingisland", category: "BangCommand")

    private static let bangPause: Duration = .milliseconds(200)
    private static let enterPause: Duration = .milliseconds(150)
    private static let focusSettlePause: Duration = .milliseconds(350)

    static func type(command: String, into session: SessionState) async -> Result<Void, BangCommandTypeError> {
        guard !session.isRemoteSession else { return .failure(.remoteSession) }
        guard let tty = validTTY(session.tty),
              await isClaudeForeground(onTTY: tty)
        else {
            return .failure(.claudeNotInForeground)
        }

        switch BangCommandTarget.resolve(for: session) {
        case .tmux(let pane, let socket):
            return await typeViaTmux(command: command, pane: pane, socket: socket)
        case .ghostty:
            return await typeViaGhostty(command: command, cwd: session.cwd, tty: tty)
        case .iTerm:
            return await typeViaITerm(command: command, tty: tty)
        case .terminalApp:
            return await typeViaTerminalApp(command: command, tty: tty)
        case .unsupported(let bundle):
            return .failure(.unsupportedTerminal(bundle))
        }
    }

    // MARK: - Validation

    /// `ttys004` or `/dev/ttys004` → `ttys004`; anything else → nil.
    nonisolated static func validTTY(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let short = raw.hasPrefix("/dev/") ? String(raw.dropFirst(5)) : raw
        guard short.range(of: #"^ttys?[0-9]{1,4}$"#, options: .regularExpression) != nil else { return nil }
        return short
    }

    /// tmux pane ids look like `%12`.
    nonisolated static func validTmuxPane(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces),
              raw.range(of: #"^%[0-9]{1,6}$"#, options: .regularExpression) != nil
        else {
            return nil
        }
        return raw
    }

    /// `$TMUX` is `<socket path>,<server pid>,<session index>`.
    nonisolated static func tmuxSocket(from tmuxEnv: String?) -> String? {
        guard let first = tmuxEnv?.split(separator: ",").first else { return nil }
        let path = String(first)
        guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) else { return nil }
        return path
    }

    /// True when a process named `claude` is in the foreground process group of
    /// the tty — i.e. keystrokes on that tty go to Claude Code, not a shell.
    nonisolated static func isClaudeForeground(onTTY tty: String) async -> Bool {
        guard let output = try? await ProcessExecutor.shared.run("/bin/ps", arguments: ["-t", tty, "-o", "stat=,comm="]) else {
            return false
        }
        return claudeIsForeground(psOutput: output)
    }

    nonisolated static func claudeIsForeground(psOutput: String) -> Bool {
        psOutput.split(separator: "\n").contains { line in
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2, parts[0].contains("+") else { return false }
            let comm = parts[1].trimmingCharacters(in: .whitespaces)
            return (comm as NSString).lastPathComponent == "claude"
        }
    }

    // MARK: - tmux

    /// tmux parses an argument ending in `;` as a command separator even after
    /// `--`; a backslash keeps it literal.
    nonisolated static func tmuxLiteral(_ text: String) -> String {
        text.hasSuffix(";") ? String(text.dropLast()) + "\\;" : text
    }

    private static func typeViaTmux(command: String, pane: String, socket: String?) async -> Result<Void, BangCommandTypeError> {
        guard let tmuxPath = await TmuxPathFinder.shared.getTmuxPath() else {
            return .failure(.tmuxFailed)
        }
        let base = (socket.map { ["-S", $0] } ?? []) + ["send-keys", "-t", pane]

        do {
            _ = try await ProcessExecutor.shared.run(tmuxPath, arguments: base + ["-l", "--", "!"])
            try await Task.sleep(for: bangPause)
            _ = try await ProcessExecutor.shared.run(tmuxPath, arguments: base + ["-l", "--", tmuxLiteral(command)])
            try await Task.sleep(for: enterPause)
            _ = try await ProcessExecutor.shared.run(tmuxPath, arguments: base + ["Enter"])
            return .success(())
        } catch {
            logger.error("tmux send-keys failed: \(error.localizedDescription, privacy: .public)")
            return .failure(.tmuxFailed)
        }
    }

    // MARK: - Ghostty

    /// Directories to look for, in order: the folder `claude` was started in
    /// (Ghostty's working directory for that terminal stays there while Claude
    /// runs), then the session cwd (which moves when the Bash tool `cd`s).
    nonisolated static func ghosttyMatchDirectories(launchDir: String?, sessionCwd: String) -> [String] {
        var dirs: [String] = []
        for raw in [launchDir, sessionCwd] {
            guard let raw, raw.hasPrefix("/") else { continue }
            let dir = (raw as NSString).standardizingPath
            if !dirs.contains(dir) { dirs.append(dir) }
        }
        return dirs
    }

    /// Ids of Ghostty terminals whose working directory is `dir`; nil if the
    /// AppleScript call failed.
    private static func ghosttyTerminalIDs(workingDirectory dir: String) -> [String]? {
        let script = """
        set out to ""
        tell application id "\(BangCommandTarget.ghosttyBundle)"
            repeat with t in terminals
                try
                    if (working directory of t) is \(appleScriptLiteral(dir)) or (working directory of t) is \(appleScriptLiteral(dir + "/")) then
                        set out to out & (id of t) & linefeed
                    end if
                end try
            end repeat
        end tell
        return out
        """
        guard let output = runAppleScript(script) else { return nil }
        return output.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
    }

    /// The cwd of the foreground `claude` process on the tty. Claude Code keeps
    /// its process cwd at the launch folder; the Bash tool's `cd` does not move it.
    nonisolated static func claudeLaunchDirectory(onTTY tty: String) async -> String? {
        guard let ps = try? await ProcessExecutor.shared.run("/bin/ps", arguments: ["-t", tty, "-o", "pid=,stat=,comm="]),
              let pid = foregroundClaudePID(psOutput: ps),
              let lsof = try? await ProcessExecutor.shared.run("/usr/sbin/lsof", arguments: ["-a", "-p", String(pid), "-d", "cwd", "-Fn"])
        else {
            return nil
        }
        return cwdFromLsof(lsof)
    }

    /// `ps -o pid=,stat=,comm=` → pid of the single foreground `claude`, else nil.
    nonisolated static func foregroundClaudePID(psOutput: String) -> Int32? {
        let pids: [Int32] = psOutput.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count == 3, parts[1].contains("+"),
                  (parts[2].trimmingCharacters(in: .whitespaces) as NSString).lastPathComponent == "claude"
            else { return nil }
            return Int32(parts[0])
        }
        return pids.count == 1 ? pids[0] : nil
    }

    /// `lsof -Fn` output → the `n<path>` field, if it is an absolute path.
    nonisolated static func cwdFromLsof(_ output: String) -> String? {
        output.split(separator: "\n")
            .first { $0.hasPrefix("n/") }
            .map { String($0.dropFirst()) }
    }

    private static func typeViaGhostty(command: String, cwd: String, tty: String) async -> Result<Void, BangCommandTypeError> {
        let launchDir = await claudeLaunchDirectory(onTTY: tty)
        var id: String?
        for dir in ghosttyMatchDirectories(launchDir: launchDir, sessionCwd: cwd) {
            guard let ids = ghosttyTerminalIDs(workingDirectory: dir) else { return .failure(.scriptFailed) }
            if ids.count == 1 { id = ids[0]; break }
            if ids.count > 1 { return .failure(.ghosttyTerminalNotUnique(ids.count)) }
        }
        guard let id else { return .failure(.ghosttyTerminalNotUnique(0)) }

        let target = "(first terminal whose id is \(appleScriptLiteral(id)))"
        let bang = """
        tell application id "\(BangCommandTarget.ghosttyBundle)" to input text "!" to \(target)
        return "ok"
        """
        guard runAppleScript(bang) == "ok" else { return .failure(.scriptFailed) }
        try? await Task.sleep(for: bangPause)

        let rest = """
        tell application id "\(BangCommandTarget.ghosttyBundle)"
            input text \(appleScriptLiteral(command)) to \(target)
        end tell
        return "ok"
        """
        guard runAppleScript(rest) == "ok" else { return .failure(.scriptFailed) }
        try? await Task.sleep(for: enterPause)

        let enter = """
        tell application id "\(BangCommandTarget.ghosttyBundle)" to send key "enter" to \(target)
        return "ok"
        """
        guard runAppleScript(enter) == "ok" else { return .failure(.scriptFailed) }
        return .success(())
    }

    // MARK: - iTerm2

    private static func typeViaITerm(command: String, tty: String) async -> Result<Void, BangCommandTypeError> {
        func script(_ payload: String) -> String {
            """
            tell application id "\(BangCommandTarget.iTermBundle)"
                repeat with w in windows
                    repeat with t in tabs of w
                        repeat with s in sessions of t
                            if (tty of s) is \(appleScriptLiteral("/dev/" + tty)) then
                                tell s to write text \(payload) newline NO
                                return "ok"
                            end if
                        end repeat
                    end repeat
                end repeat
            end tell
            return "missing"
            """
        }
        switch runAppleScript(script(appleScriptLiteral("!"))) {
        case "ok": break
        case "missing": return .failure(.terminalSessionNotFound)
        default: return .failure(.scriptFailed)
        }
        try? await Task.sleep(for: bangPause)
        guard runAppleScript(script(appleScriptLiteral(command))) == "ok" else { return .failure(.scriptFailed) }
        try? await Task.sleep(for: enterPause)
        guard runAppleScript(script("(ASCII character 13)")) == "ok" else { return .failure(.scriptFailed) }
        return .success(())
    }

    // MARK: - Terminal.app

    private static func typeViaTerminalApp(command: String, tty: String) async -> Result<Void, BangCommandTypeError> {
        guard AXIsProcessTrusted() else {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            return .failure(.accessibilityNotGranted)
        }
        let fullTTY = appleScriptLiteral("/dev/" + tty)
        let selectScript = """
        tell application id "\(BangCommandTarget.terminalBundle)"
            repeat with w in windows
                repeat with t in tabs of w
                    if (tty of t) is \(fullTTY) then
                        set selected of t to true
                        set index of w to 1
                        activate
                        return "ok"
                    end if
                end repeat
            end repeat
        end tell
        return "missing"
        """
        let checkScript = """
        tell application id "\(BangCommandTarget.terminalBundle)"
            if (tty of selected tab of front window) is \(fullTTY) then return "ok"
        end tell
        return "mismatch"
        """

        let previousApp = NSWorkspace.shared.frontmostApplication
        switch runAppleScript(selectScript) {
        case "ok": break
        case "missing": return .failure(.terminalSessionNotFound)
        default: return .failure(.scriptFailed)
        }
        try? await Task.sleep(for: focusSettlePause)

        func frontIsTarget() -> Bool {
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier == BangCommandTarget.terminalBundle
                && runAppleScript(checkScript) == "ok"
        }

        guard frontIsTarget() else { return .failure(.frontTabMismatch) }
        postText("!")
        try? await Task.sleep(for: bangPause)
        guard frontIsTarget() else { return .failure(.frontTabMismatch) }
        postText(command)
        try? await Task.sleep(for: enterPause)
        guard frontIsTarget() else { return .failure(.frontTabMismatch) }
        postReturn()

        if let previousApp,
           previousApp.bundleIdentifier != BangCommandTarget.terminalBundle,
           previousApp.bundleIdentifier != Bundle.main.bundleIdentifier {
            try? await Task.sleep(for: .milliseconds(150))
            previousApp.activate()
        }
        return .success(())
    }

    /// Unicode key events in chunks (CGEventKeyboardSetUnicodeString takes ~20 UTF-16 units).
    private static func postText(_ text: String) {
        let source = CGEventSource(stateID: .hidSystemState)
        let units = Array(text.utf16)
        var index = 0
        while index < units.count {
            let chunk = Array(units[index..<min(index + 16, units.count)])
            index += chunk.count
            for keyDown in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown) else { continue }
                event.flags = []
                chunk.withUnsafeBufferPointer { buffer in
                    event.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
                }
                event.post(tap: .cghidEventTap)
            }
        }
    }

    private static func postReturn() {
        let source = CGEventSource(stateID: .hidSystemState)
        for keyDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: keyDown) else { continue }
            event.flags = []
            event.post(tap: .cghidEventTap)
        }
    }

    // MARK: - AppleScript

    /// A quoted AppleScript string literal. Control characters (incl. newlines)
    /// are dropped: none belong in a one-line command, tty or path.
    nonisolated static func appleScriptLiteral(_ value: String) -> String {
        let cleaned = value.unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) }
            .map(String.init)
            .joined()
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(cleaned)\""
    }

    private static func runAppleScript(_ source: String) -> String? {
        var errorInfo: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return nil }
        let result = script.executeAndReturnError(&errorInfo)
        if let errorInfo {
            logger.error("AppleScript failed: \(String(describing: errorInfo), privacy: .public)")
            return nil
        }
        return result.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}
