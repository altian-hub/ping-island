//
//  BangCommandRunner.swift
//  PingIsland
//
//  Auto-runs the `! <cmd>` a Claude Code reply ends with.
//
//    session goes working → turn end (.ended from Stop, or .waitingForInput)
//      → read the RAW transcript tail (the chat items are display-sanitized:
//        newlines collapsed, so fenced blocks can't be parsed from them)
//      → reply written after the session was seen working?  `! cmd` in code?
//      → Claude still the foreground process on the session tty?
//      → 1 distinct command: countdown (AppSettings.autoRunBangCommandDelay)
//        2+: the user picks; nothing runs by itself
//        target terminal can't be proven: offer "Copy" instead
//      → serial typing queue → BangCommandTyper (re-checks the tty gate)
//
//  A countdown is cancelled when the session starts working again, when the
//  user types in a terminal app during the countdown, or on "Cancel".
//
//  Subscribes to SessionStore directly, so it behaves the same on the notch,
//  Floating Buddy and Mini surfaces.
//

import AppKit
import Combine
import CoreGraphics
import Foundation
import os.log

@MainActor
final class BangCommandRunner: ObservableObject {
    static let shared = BangCommandRunner()

    struct Pending: Identifiable, Equatable {
        let id: String
        let sessionId: String
        /// Distinct commands, in text order. One → countdown; more → user picks.
        let commands: [String]
        let sessionTitle: String
        /// nil when the user must pick, or when typing is not possible.
        let fireAt: Date?
        /// When the entry was queued; with `fireAt` it sizes the countdown bar.
        let queuedAt: Date
        /// False when the session's terminal can't be typed into safely; the
        /// panel offers to copy the command instead.
        let canType: Bool
    }

    struct Notice: Identifiable, Equatable {
        let id = UUID()
        let command: String?
        let message: String
        /// Show a "Copy" button for `command`.
        let offersCopy: Bool
    }

    @Published private(set) var pending: [Pending] = []
    @Published private(set) var notice: Notice?

    private static let logger = Logger(subsystem: "com.wudanwu.pingisland", category: "BangCommand")
    private static let transcriptTailBytes = 256 * 1024
    /// The transcript can trail the Stop hook slightly; re-read a few times.
    private static let tailReadDelays: [Duration] = [.milliseconds(150), .milliseconds(800), .milliseconds(2000)]
    private static let armSlack: TimeInterval = 5
    private static let terminalBundles: Set<String> = [
        BangCommandTarget.ghosttyBundle, BangCommandTarget.iTermBundle, BangCommandTarget.terminalBundle,
    ]

    private var cancellables = Set<AnyCancellable>()
    private var started = false
    private var latestSessions: [String: SessionState] = [:]
    private var previousPhases: [String: SessionPhase] = [:]
    /// When each session was last seen entering a working phase.
    private var armedAt: [String: Date] = [:]
    /// Transcript entries already handled (queued, run, cancelled or skipped).
    private var handledMessageKeys: Set<String> = []
    private var countdownTask: Task<Void, Never>?
    private var typingWatchTask: Task<Void, Never>?
    private var noticeDismissTask: Task<Void, Never>?
    /// One typing operation at a time: concurrent runs would interleave focus
    /// changes and keystrokes.
    private var typingChain: Task<Void, Never>?
    private var lastOwnTypingAt: Date = .distantPast
    private var panelController: BangCommandPanelController?

    private init() {}

    func start() {
        guard !started else { return }
        started = true

        panelController = BangCommandPanelController(runner: self)

        SessionStore.shared.sessionsPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] sessions in
                self?.evaluate(sessions)
            }
            .store(in: &cancellables)

        AppSettings.shared.$autoRunBangCommands
            .removeDuplicates()
            .sink { [weak self] enabled in
                if !enabled { self?.cancelAll() }
            }
            .store(in: &cancellables)
    }

    // MARK: - User actions

    /// Run one of the entry's commands now (the only one, or the one picked).
    func run(_ id: String, command: String) {
        guard let entry = pending.first(where: { $0.id == id }),
              entry.commands.contains(command),
              entry.canType
        else {
            return
        }
        remove(id)
        enqueueTyping(sessionId: entry.sessionId, command: command)
    }

    func cancel(_ id: String) {
        remove(id)
    }

    func copy(_ command: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("!" + command, forType: .string)
        showNotice(Notice(command: nil, message: "Copied. Paste it at the Claude prompt.", offersCopy: false))
    }

    /// Copy from a pending entry, then drop it.
    func copy(_ id: String, command: String) {
        copy(command)
        remove(id)
    }

    func dismissNotice() {
        notice = nil
    }

    private func remove(_ id: String) {
        pending.removeAll { $0.id == id }
        pendingChanged()
    }

    private func cancelAll() {
        pending.removeAll()
        pendingChanged()
    }

    private func pendingChanged() {
        rescheduleCountdown()
        updateTypingWatch()
    }

    // MARK: - Detection

    private func evaluate(_ sessions: [SessionState]) {
        latestSessions = Dictionary(sessions.map { ($0.sessionId, $0) }, uniquingKeysWith: { _, new in new })

        // Drop entries whose session went back to work or disappeared.
        let before = pending.count
        pending.removeAll { entry in
            guard let session = latestSessions[entry.sessionId] else { return true }
            return Self.isWorking(session.phase)
        }
        if pending.count != before { pendingChanged() }

        for session in sessions {
            let previousPhase = previousPhases[session.sessionId]
            previousPhases[session.sessionId] = session.phase

            let wasWorking = previousPhase.map(Self.isWorking) ?? false
            if Self.isWorking(session.phase), !wasWorking {
                armedAt[session.sessionId] = Date()
            }

            // Turn end: working → finished. Read the transcript tail.
            if wasWorking, Self.isTurnEnd(session.phase), Self.isEligible(session),
               let path = session.clientInfo.sessionFilePath, !path.isEmpty {
                scheduleTailReads(sessionId: session.sessionId, path: path)
            }
        }

        let liveIds = Set(latestSessions.keys)
        previousPhases = previousPhases.filter { liveIds.contains($0.key) }
        armedAt = armedAt.filter { liveIds.contains($0.key) }
    }

    private func scheduleTailReads(sessionId: String, path: String) {
        Task { [weak self] in
            for delay in Self.tailReadDelays {
                try? await Task.sleep(for: delay)
                let message = await Task.detached(priority: .userInitiated) {
                    Self.finalAssistantMessage(transcriptPath: path)
                }.value
                guard let self else { return }
                if let message, await self.consider(message: message, sessionId: sessionId) {
                    return
                }
            }
        }
    }

    /// Returns true when this message settled the turn (queued or deliberately
    /// skipped), false to keep re-reading the tail.
    private func consider(message: BangCommandDetector.AssistantMessage, sessionId: String) async -> Bool {
        guard let session = latestSessions[sessionId],
              Self.isTurnEnd(session.phase),
              Self.isEligible(session),
              let armed = armedAt[sessionId]
        else {
            return true
        }

        // An older reply (this turn's text not flushed yet): try again later.
        if let written = message.timestamp, written < armed.addingTimeInterval(-Self.armSlack) {
            return false
        }

        let key = "\(sessionId)|\(message.id)"
        guard !handledMessageKeys.contains(key) else { return true }
        handledMessageKeys.insert(key)

        let commands = BangCommandDetector.distinctCommands(in: message.text)
        guard AppSettings.shared.autoRunBangCommands, !commands.isEmpty else { return true }

        // Only when keystrokes on that tty would reach Claude Code.
        guard let tty = BangCommandTyper.validTTY(session.tty),
              await BangCommandTyper.isClaudeForeground(onTTY: tty)
        else {
            Self.logger.info("Skipped ! command(s) for \(sessionId, privacy: .public): Claude not in foreground")
            return true
        }

        let canType: Bool
        if case .unsupported = BangCommandTarget.resolve(for: session) {
            canType = false
        } else {
            canType = true
        }

        let now = Date()
        let entry = Pending(
            id: key,
            sessionId: sessionId,
            commands: commands,
            sessionTitle: session.displayTitle,
            fireAt: (canType && commands.count == 1)
                ? now.addingTimeInterval(AppSettings.shared.autoRunBangCommandDelay)
                : nil,
            queuedAt: now,
            canType: canType
        )
        Self.logger.info("Queued \(commands.count) ! command(s) for \(sessionId, privacy: .public) canType=\(canType)")
        pending.append(entry)
        pendingChanged()
        return true
    }

    private static func isWorking(_ phase: SessionPhase) -> Bool {
        switch phase {
        case .processing, .waitingForApproval, .compacting:
            return true
        case .idle, .waitingForInput, .ended:
            return false
        }
    }

    /// Claude Code's Stop puts the session in `.ended` (status "ended"); some
    /// paths use `.waitingForInput`. A real exit also lands in `.ended` — the
    /// foreground-Claude tty check tells the two apart.
    private static func isTurnEnd(_ phase: SessionPhase) -> Bool {
        phase == .waitingForInput || phase == .ended
    }

    /// Only local Claude Code CLI sessions with a terminal to type into.
    private static func isEligible(_ session: SessionState) -> Bool {
        session.provider == .claude
            && session.clientInfo.kind == .claudeCode
            && !session.isRemoteSession
            && BangCommandTyper.validTTY(session.tty) != nil
    }

    nonisolated private static func finalAssistantMessage(transcriptPath: String) -> BangCommandDetector.AssistantMessage? {
        guard let handle = FileHandle(forReadingAtPath: transcriptPath) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let start = size > UInt64(transcriptTailBytes) ? size - UInt64(transcriptTailBytes) : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd() else { return nil }
        let tail = String(decoding: data, as: UTF8.self)
        return BangCommandDetector.finalAssistantMessage(inTranscriptTail: tail)
    }

    // MARK: - Countdown

    private func rescheduleCountdown() {
        countdownTask?.cancel()
        guard let nextFireAt = pending.compactMap(\.fireAt).min() else {
            countdownTask = nil
            return
        }
        let delay = max(0, nextFireAt.timeIntervalSinceNow)
        countdownTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.fireDue()
        }
    }

    private func fireDue() {
        let now = Date()
        let isDue: (Pending) -> Bool = { entry in
            guard let fireAt = entry.fireAt, entry.canType, entry.commands.count == 1 else { return false }
            return fireAt <= now
        }
        let due = pending.filter(isDue)
        pending.removeAll(where: isDue)
        for entry in due {
            enqueueTyping(sessionId: entry.sessionId, command: entry.commands[0])
        }
        pendingChanged()
    }

    /// While a countdown runs, a keystroke in a terminal app means the user is
    /// typing at a prompt — maybe this one. Typing `!cmd` on top of a draft
    /// would submit the draft, so cancel instead.
    private func updateTypingWatch() {
        let hasCountdown = pending.contains { $0.fireAt != nil }
        guard hasCountdown else {
            typingWatchTask?.cancel()
            typingWatchTask = nil
            return
        }
        guard typingWatchTask == nil else { return }
        typingWatchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                guard let self, !Task.isCancelled else { return }
                self.checkUserTyping()
            }
        }
    }

    private func checkUserTyping() {
        let sinceKey = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
        guard sinceKey < 0.5,
              Date().timeIntervalSince(lastOwnTypingAt) > 2,
              let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        else {
            return
        }
        let sessionTerminals = Set(pending.compactMap { latestSessions[$0.sessionId]?.clientInfo.terminalBundleIdentifier })
        guard Self.terminalBundles.contains(front) || sessionTerminals.contains(front) else { return }

        let cancelled = pending.filter { $0.fireAt != nil }
        guard !cancelled.isEmpty else { return }
        pending.removeAll { $0.fireAt != nil }
        pendingChanged()
        showNotice(Notice(
            command: cancelled.count == 1 ? cancelled[0].commands.first : nil,
            message: "Cancelled: you started typing in a terminal",
            offersCopy: cancelled.count == 1
        ))
    }

    // MARK: - Typing

    private func enqueueTyping(sessionId: String, command: String) {
        let previous = typingChain
        typingChain = Task { [weak self] in
            await previous?.value
            await self?.type(sessionId: sessionId, command: command)
        }
    }

    private func type(sessionId: String, command: String) async {
        guard let session = latestSessions[sessionId] else { return }
        if Self.isWorking(session.phase) { return }

        lastOwnTypingAt = Date()
        let result = await BangCommandTyper.type(command: command, into: session)
        lastOwnTypingAt = Date()

        await BangCommandLog.shared.record(
            sessionId: session.sessionId,
            cwd: session.cwd,
            command: command,
            outcome: {
                switch result {
                case .success: return "typed"
                case .failure(let error): return "failed: \(error.message)"
                }
            }()
        )
        if case .failure(let error) = result {
            Self.logger.error("Typing `! \(command, privacy: .public)` failed: \(error.message, privacy: .public)")
            showNotice(Notice(command: command, message: error.message, offersCopy: error.offersCopy))
        }
    }

    private func showNotice(_ notice: Notice) {
        self.notice = notice
        noticeDismissTask?.cancel()
        noticeDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, self?.notice?.id == notice.id else { return }
            self?.notice = nil
        }
    }
}

/// Append-only JSONL record of every `! <cmd>` Island typed (or tried to type)
/// on the user's behalf: ~/Library/Logs/PingIsland/bang-commands.jsonl.
actor BangCommandLog {
    static let shared = BangCommandLog()

    nonisolated static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/PingIsland", isDirectory: true)
            .appendingPathComponent("bang-commands.jsonl")
    }

    private let timestampFormatter = ISO8601DateFormatter()

    private init() {}

    func record(sessionId: String, cwd: String, command: String, outcome: String) {
        let entry: [String: String] = [
            "time": timestampFormatter.string(from: Date()),
            "sessionId": sessionId,
            "cwd": cwd,
            "command": command,
            "outcome": outcome,
        ]
        guard var line = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return
        }
        line.append(0x0A)

        let url = Self.fileURL
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fileManager.fileExists(atPath: url.path) {
                try line.write(to: url, options: .atomic)
                return
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
        } catch {
            // Logging must never affect the typing itself.
        }
    }
}
