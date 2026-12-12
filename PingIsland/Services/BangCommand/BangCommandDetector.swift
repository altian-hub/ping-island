//
//  BangCommandDetector.swift
//  PingIsland
//
//  Pure parsing for the "auto-run `! command`" feature: find the Claude Code
//  shell-escape command (`! <cmd>`) that an assistant message asks the user to
//  run, and read the final assistant message out of a Claude transcript tail.
//
//  Kept free of SwiftUI/AppKit so it can be unit tested (see BangCommandDetectorTests).
//

import Foundation

enum BangCommandDetector {
    /// Longest command we will auto-type. Anything longer is almost certainly
    /// not a one-liner meant for the `!` prompt.
    static let maxCommandLength = 500

    /// The distinct `! <cmd>` commands in the message, in order of first
    /// appearance. More than one means the runner must not guess: "either A or
    /// B" and "first A, then B" read the same to a parser.
    static func distinctCommands(in text: String) -> [String] {
        var seen = Set<String>()
        return candidates(in: text).filter { seen.insert($0).inserted }
    }

    /// The shell command (without the leading `!`) the message asks the user to
    /// run at the Claude Code prompt, or nil.
    ///
    /// Only code is considered, never prose:
    /// - an inline code span whose content is `! <cmd>`
    /// - a line inside a fenced code block that is `! <cmd>`
    ///
    /// A space after `!` is required. That keeps `!important`, `!=`, `!flag` and
    /// other code that merely starts with a bang from being typed into a shell.
    /// When the message names several commands, the last one wins: Claude puts
    /// the "now run this" line at the end of a reply.
    static func command(in text: String) -> String? {
        candidates(in: text).last
    }

    /// Every `! <cmd>` in the message, in text order.
    static func candidates(in text: String) -> [String] {
        let ns = text as NSString
        var found: [(location: Int, command: String)] = []
        var masked = text as NSString

        let fenceRegex = try! NSRegularExpression(
            pattern: #"(?ms)^[ \t]*(```|~~~)[^\n]*\n(.*?)^[ \t]*\1[ \t]*$"#
        )
        let fullRange = NSRange(location: 0, length: ns.length)
        for match in fenceRegex.matches(in: text, range: fullRange) {
            let bodyRange = match.range(at: 2)
            if bodyRange.location != NSNotFound {
                let body = ns.substring(with: bodyRange)
                var offset = bodyRange.location
                for line in body.components(separatedBy: "\n") {
                    if let command = bangCommand(from: line) {
                        found.append((offset, command))
                    }
                    offset += (line as NSString).length + 1
                }
            }
            // Blank the whole block so the inline pass doesn't re-read it.
            let blank = String(repeating: " ", count: match.range.length)
            masked = masked.replacingCharacters(in: match.range, with: blank) as NSString
        }

        // Inline code spans, CommonMark-style: a run of N backticks opens a span
        // that closes at the next run of exactly N. If any run is left
        // unmatched, the message's code spans are ambiguous ("press the ` key")
        // and inline detection is skipped entirely rather than guessed.
        if let spans = inlineCodeSpans(in: masked as String) {
            for span in spans {
                if let command = bangCommand(from: span.content) {
                    found.append((span.location, command))
                }
            }
        }

        return found.sorted { $0.location < $1.location }.map(\.command)
    }

    struct CodeSpan: Equatable {
        /// UTF-16 offset of the opening backticks.
        let location: Int
        let content: String
    }

    /// Inline code spans of a single paragraph-ish text, or nil when a backtick
    /// run has no matching closing run (ambiguous markup). Spans never cross a
    /// newline here: Claude does not wrap `! cmd` spans across lines, and a span
    /// that would is far more likely to be a stray backtick.
    static func inlineCodeSpans(in text: String) -> [CodeSpan]? {
        let units = Array(text.utf16)
        let backtick: UInt16 = 0x60
        let newline: UInt16 = 0x0A
        var spans: [CodeSpan] = []
        var index = 0

        func runLength(at start: Int) -> Int {
            var end = start
            while end < units.count, units[end] == backtick { end += 1 }
            return end - start
        }

        while index < units.count {
            guard units[index] == backtick else {
                index += 1
                continue
            }
            let openLength = runLength(at: index)
            let contentStart = index + openLength
            var cursor = contentStart
            var closeStart: Int?
            while cursor < units.count, units[cursor] != newline {
                if units[cursor] == backtick {
                    let length = runLength(at: cursor)
                    if length == openLength {
                        closeStart = cursor
                        break
                    }
                    cursor += length
                } else {
                    cursor += 1
                }
            }
            guard let closeStart else { return nil }

            var content = String(utf16CodeUnits: Array(units[contentStart..<closeStart]), count: closeStart - contentStart)
            // CommonMark strips one leading and trailing space when both exist.
            if content.count >= 2, content.hasPrefix(" "), content.hasSuffix(" "),
               content.contains(where: { $0 != " " }) {
                content = String(content.dropFirst().dropLast())
            }
            spans.append(CodeSpan(location: index, content: content))
            index = closeStart + openLength
        }
        return spans
    }

    /// `! <cmd>` → `<cmd>`; anything else → nil.
    static func bangCommand(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("! ") else { return nil }

        let command = trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)
        guard !command.isEmpty,
              command.count <= maxCommandLength,
              !command.contains(where: \.isNewline),
              !command.hasPrefix("!")
        else {
            return nil
        }
        return command
    }

    // MARK: - Transcript tail

    struct AssistantMessage: Equatable {
        /// Transcript entry uuid; identifies the message across re-reads.
        let id: String
        let text: String
        /// When the message was written, if known. The runner only acts on
        /// messages written after it saw the session working.
        var timestamp: Date? = nil
    }

    /// The assistant text that ends the transcript, or nil when the transcript
    /// ends with anything that isn't a finished assistant turn (a newer user
    /// prompt, a tool result still being worked on, …).
    ///
    /// `tail` is the end of a JSONL file and may start mid-line; the first,
    /// possibly partial line is simply ignored when it fails to parse.
    static func finalAssistantMessage(inTranscriptTail tail: String) -> AssistantMessage? {
        for line in tail.split(separator: "\n").reversed() {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = object["type"] as? String
            else {
                continue
            }

            switch type {
            case "assistant":
                guard let message = object["message"] as? [String: Any] else { continue }
                let text = assistantText(from: message["content"])
                // Tool-use-only / thinking-only entries: keep walking back to the
                // text block of the same turn.
                guard let text, !text.isEmpty else {
                    if containsToolUse(message["content"]) { return nil }
                    continue
                }
                let id = (object["uuid"] as? String) ?? (message["id"] as? String) ?? String(text.hashValue)
                let timestamp = (object["timestamp"] as? String).flatMap(parseTimestamp)
                return AssistantMessage(id: id, text: text, timestamp: timestamp)
            case "user":
                // A user entry after the last assistant text means the turn is
                // not finished on assistant text (new prompt or pending tool result).
                return nil
            default:
                // system / attachment / summary / permission-mode … entries.
                continue
            }
        }
        return nil
    }

    private static func parseTimestamp(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }

    private static func assistantText(from content: Any?) -> String? {
        if let string = content as? String { return string }
        guard let blocks = content as? [[String: Any]] else { return nil }
        let texts = blocks.compactMap { block -> String? in
            guard block["type"] as? String == "text" else { return nil }
            return block["text"] as? String
        }
        return texts.isEmpty ? nil : texts.joined(separator: "\n")
    }

    private static func containsToolUse(_ content: Any?) -> Bool {
        guard let blocks = content as? [[String: Any]] else { return false }
        return blocks.contains { $0["type"] as? String == "tool_use" }
    }
}
