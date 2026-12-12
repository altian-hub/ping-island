//
//  SessionMonitor.swift
//  PingIsland
//
//  MainActor wrapper around SessionStore for UI binding.
//  Publishes SessionState arrays for SwiftUI observation.
//

import AppKit
import Combine
import Foundation

@MainActor
class SessionMonitor: ObservableObject {
    @Published var instances: [SessionState] = []
    @Published var pendingInstances: [SessionState] = []
    @Published private(set) var claudeUsageSnapshot: ClaudeUsageSnapshot?
    @Published private(set) var codexUsageSnapshot: CodexUsageSnapshot?

    private var cancellables = Set<AnyCancellable>()
    private var hasStarted = false
    private var allSessions: [SessionState] = []
    private var usageRefreshTask: Task<Void, Never>?

    init() {
        SessionStore.shared.sessionsPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] sessions in
                self?.updateFromSessions(sessions)
            }
            .store(in: &cancellables)

        Timer.publish(every: 60, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                self?.refreshVisibleSessions()
                self?.refreshUsageState()
                Task {
                    await SessionStore.shared.process(
                        .pruneTimedOutExternalContinuations(now: Date())
                    )
                }
            }
            .store(in: &cancellables)

        InterruptWatcherManager.shared.delegate = self

        AppSettings.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshVisibleSessions()
            }
            .store(in: &cancellables)

        refreshUsageState()
    }

    func refreshUsageState() {
        usageRefreshTask?.cancel()

        // The usage loaders walk every transcript under ~/.claude/projects (and the
        // Codex equivalent), which is by far the most expensive recurring work the
        // app does. Mini mode never renders the usage strip, so don't pay for it.
        guard !AppSettings.isLowPowerMode else {
            usageRefreshTask = nil
            claudeUsageSnapshot = nil
            codexUsageSnapshot = nil
            return
        }

        usageRefreshTask = Task { [weak self] in
            guard let self else { return }

            let claudeSnapshot = await Task.detached(priority: .utility) {
                try? ClaudeUsageLoader.load()
            }.value

            let codexSnapshot = await Task.detached(priority: .utility) {
                try? CodexUsageLoader.load()
            }.value

            guard !Task.isCancelled else { return }
            await MainActor.run {
                self.claudeUsageSnapshot = claudeSnapshot
                self.codexUsageSnapshot = codexSnapshot
            }
        }
    }

    // MARK: - Monitoring Lifecycle

    /// Whether process-global ingestion (hook socket, remote connectors, Codex app
    /// server) has been started. Each surface (notch, floating buddy, mini) owns its
    /// own `SessionMonitor`, but they all share one ingestion pipeline. It starts
    /// once for the app's lifetime and is never stopped by a surface switch, because
    /// stopping `HookSocketServer` closes every held permission socket without an
    /// answer and the pending prompts are lost.
    private(set) static var isGlobalIngestionRunning = false

    func startMonitoring() {
        guard !hasStarted else { return }
        hasStarted = true

        guard !Self.isGlobalIngestionRunning else { return }
        Self.isGlobalIngestionRunning = true

        let handleHookEvent: @Sendable (HookEvent) -> Void = { event in
            Task {
                let autoApprovalSource = await Self.autoApprovalSource(for: event)

                if autoApprovalSource == nil {
                    await MainActor.run {
                        SoundManager.shared.handleEvent(event.event)
                    }
                }

                await SessionStore.shared.process(.hookReceived(event))

                if let autoApprovalSource,
                   let approvedToolUseId = await Self.resolvePendingApprovalToolUseId(for: event.sessionId, preferred: event.toolUseId) {
                    if event.ingress == .remoteBridge {
                        await MainActor.run {
                            RemoteConnectorManager.shared.respondToPermission(
                                toolUseId: approvedToolUseId,
                                decision: "approveForSession"
                            )
                        }
                    } else {
                        await MainActor.run {
                            HookSocketServer.shared.respondToPermission(
                                toolUseId: approvedToolUseId,
                                decision: "approveForSession"
                            )
                        }
                    }
                    await SessionStore.shared.process(
                        .permissionApproved(sessionId: event.sessionId, toolUseId: approvedToolUseId)
                    )
                    await AutoApprovalLog.shared.record(
                        event: event,
                        toolUseId: approvedToolUseId,
                        source: autoApprovalSource
                    )
                    return
                }

                if let autoAnswer = await MainActor.run(body: { Self.defaultQoderAutoAnswer(for: event) }) {
                    await MainActor.run {
                        if event.ingress == .remoteBridge {
                            RemoteConnectorManager.shared.respondToIntervention(
                                toolUseId: autoAnswer.toolUseId,
                                decision: "answer",
                                updatedInput: autoAnswer.updatedInput
                            )
                        } else {
                            HookSocketServer.shared.respondToIntervention(
                                toolUseId: autoAnswer.toolUseId,
                                decision: "answer",
                                updatedInput: autoAnswer.updatedInput
                            )
                        }
                    }
                    await SessionStore.shared.process(
                        .interventionResolved(
                            sessionId: event.sessionId,
                            nextPhase: .processing,
                            submittedAnswers: autoAnswer.answers
                        )
                    )
                }

                if event.event == "PostToolUse",
                   let toolUseId = event.toolUseId,
                   let session = await SessionStore.shared.session(for: event.sessionId),
                   session.activePermission?.toolUseId != toolUseId {
                    await MainActor.run {
                        if event.ingress == .remoteBridge {
                            RemoteConnectorManager.shared.respondToPermission(
                                toolUseId: toolUseId,
                                decision: "cancel"
                            )
                        } else {
                            HookSocketServer.shared.cancelPendingPermission(toolUseId: toolUseId)
                        }
                    }
                }
            }

            let sessionPhase = event.sessionPhase
            if Self.shouldWatchTranscript(for: event, phase: sessionPhase) {
                Task {
                    let session = await SessionStore.shared.session(for: event.sessionId)
                    await MainActor.run {
                        InterruptWatcherManager.shared.startWatching(
                            sessionId: event.sessionId,
                            cwd: event.cwd,
                            explicitFilePath: session?.clientInfo.sessionFilePath
                        )
                    }
                }
            }

            if Self.shouldStopWatchingTranscript(for: event) {
                Task { @MainActor in
                    InterruptWatcherManager.shared.stopWatching(sessionId: event.sessionId)
                }
            }

            if event.event == "Stop", event.ingress != .remoteBridge {
                Task { @MainActor in
                    HookSocketServer.shared.cancelPendingPermissions(sessionId: event.sessionId)
                }
            }
        }

        HookSocketServer.shared.start(
            onEvent: handleHookEvent,
            onPermissionFailure: { sessionId, toolUseId in
                Task {
                    await SessionStore.shared.process(
                        .permissionSocketFailed(sessionId: sessionId, toolUseId: toolUseId)
                    )
                }
            }
        )

        Task {
            await CodexAppServerMonitor.shared.start()
        }
        RemoteConnectorManager.shared.start(
            onEvent: handleHookEvent,
            onPermissionFailure: { sessionId, toolUseId in
                Task {
                    await SessionStore.shared.process(
                        .permissionSocketFailed(sessionId: sessionId, toolUseId: toolUseId)
                    )
                }
            }
        )
    }

    /// Releases this monitor's own work (usage refresh). It does NOT stop the
    /// process-global ingestion pipeline: other surfaces still depend on it, and
    /// stopping the hook socket would drop held permission requests unanswered.
    func stopMonitoring() {
        hasStarted = false
        usageRefreshTask?.cancel()
        usageRefreshTask = nil
    }

    // MARK: - Permission Handling

    /// Resolves which permission a UI click should answer.
    ///
    /// - When `requestedToolUseId` is nil (legacy callers), the session's current
    ///   `activePermission` is used.
    /// - When it is set, only that exact permission is answered: either it is still
    ///   the active one, or its tool row is still `.waitingForApproval`. Otherwise the
    ///   click was aimed at a prompt that is no longer pending (for example a newer
    ///   PermissionRequest from a parallel subagent in the same session replaced it),
    ///   so it returns nil and the click is dropped instead of answering another prompt.
    nonisolated static func resolvePermissionTarget(
        in session: SessionState,
        requestedToolUseId: String?
    ) -> String? {
        guard let requestedToolUseId, !requestedToolUseId.isEmpty else {
            guard let active = session.activePermission?.toolUseId, !active.isEmpty else { return nil }
            return active
        }

        if session.activePermission?.toolUseId == requestedToolUseId {
            return requestedToolUseId
        }

        let stillWaiting = session.chatItems.contains { item in
            guard item.id == requestedToolUseId,
                  case .toolCall(let tool) = item.type else { return false }
            return tool.status == .waitingForApproval
        }
        return stillWaiting ? requestedToolUseId : nil
    }

    /// - Parameter toolUseId: the toolUseId of the permission the user saw when they
    ///   clicked. Pass it from every UI caller; a stale click is then dropped rather than
    ///   answering a newer permission. Nil keeps the legacy "answer whatever is active".
    func approvePermission(sessionId: String, toolUseId: String? = nil, forSession: Bool = false) {
        Task {
            guard let session = await SessionStore.shared.session(for: sessionId) else {
                return
            }

            if session.ingress == .codexAppServer {
                let resolvedSessionId = await SessionStore.shared.resolvedCodexSessionId(for: sessionId)
                await CodexAppServerMonitor.shared.approve(threadId: resolvedSessionId, forSession: forSession)
                return
            }

            guard let targetToolUseId = Self.resolvePermissionTarget(
                in: session,
                requestedToolUseId: toolUseId
            ) else { return }

            if forSession, session.scopedApprovalAction == .autoApprove {
                await SessionStore.shared.process(
                    .permissionAutoApprovalChanged(sessionId: sessionId, isEnabled: true)
                )
                if session.ingress == .remoteBridge {
                    RemoteConnectorManager.shared.respondToPermission(
                        toolUseId: targetToolUseId,
                        decision: "approveForSession"
                    )
                } else {
                    HookSocketServer.shared.respondToPermission(
                        toolUseId: targetToolUseId,
                        decision: "approveForSession"
                    )
                }
                await SessionStore.shared.process(
                    .permissionApproved(sessionId: sessionId, toolUseId: targetToolUseId)
                )
                return
            }

            if session.ingress == .remoteBridge {
                RemoteConnectorManager.shared.respondToPermission(
                    toolUseId: targetToolUseId,
                    decision: "allow"
                )
            } else {
                HookSocketServer.shared.respondToPermission(
                    toolUseId: targetToolUseId,
                    decision: "allow"
                )
            }

            await SessionStore.shared.process(
                .permissionApproved(sessionId: sessionId, toolUseId: targetToolUseId)
            )
        }
    }

    func denyPermission(sessionId: String, toolUseId: String? = nil, reason: String?) {
        Task {
            guard let session = await SessionStore.shared.session(for: sessionId) else {
                return
            }

            if session.ingress == .codexAppServer {
                let resolvedSessionId = await SessionStore.shared.resolvedCodexSessionId(for: sessionId)
                await CodexAppServerMonitor.shared.deny(threadId: resolvedSessionId)
                return
            }

            guard let targetToolUseId = Self.resolvePermissionTarget(
                in: session,
                requestedToolUseId: toolUseId
            ) else { return }

            if session.ingress == .remoteBridge {
                RemoteConnectorManager.shared.respondToPermission(
                    toolUseId: targetToolUseId,
                    decision: "deny",
                    reason: reason
                )
            } else {
                HookSocketServer.shared.respondToPermission(
                    toolUseId: targetToolUseId,
                    decision: "deny",
                    reason: reason
                )
            }

            await SessionStore.shared.process(
                .permissionDenied(sessionId: sessionId, toolUseId: targetToolUseId, reason: reason)
            )
        }
    }

    func answerIntervention(sessionId: String, answers: [String: [String]]) {
        Task {
            guard let session = await SessionStore.shared.session(for: sessionId) else {
                return
            }

            if session.ingress == .codexAppServer {
                let resolvedSessionId = await SessionStore.shared.resolvedCodexSessionId(for: sessionId)
                await CodexAppServerMonitor.shared.answer(threadId: resolvedSessionId, answers: answers)
                return
            }

            guard let intervention = session.intervention,
                  intervention.kind == .question,
                  let updatedInput = updatedHookToolInput(
                    for: intervention,
                    answers: answers,
                    clientInfo: session.clientInfo
                  )
            else {
                return
            }

            // 使用正确的 toolUseId：优先使用 metadata 中保存的原始值
            let toolUseId = intervention.metadata["originalToolUseId"] ?? intervention.id
            if session.ingress == .remoteBridge {
                RemoteConnectorManager.shared.respondToIntervention(
                    toolUseId: toolUseId,
                    decision: "answer",
                    updatedInput: updatedInput
                )
            } else {
                HookSocketServer.shared.respondToIntervention(
                    toolUseId: toolUseId,
                    decision: "answer",
                    updatedInput: updatedInput
                )
            }

            await SessionStore.shared.process(
                .interventionResolved(
                    sessionId: sessionId,
                    nextPhase: .processing,
                    submittedAnswers: answers
                )
            )
        }
    }

    func loadCodexThread(sessionId: String) async throws -> CodexThreadSnapshot {
        let session = await SessionStore.shared.session(for: sessionId)
        let resolvedSessionId = await SessionStore.shared.resolvedCodexSessionId(for: sessionId)

        do {
            let snapshot = try await CodexAppServerMonitor.shared.readThread(
                threadId: resolvedSessionId,
                includeTurns: true
            )
            if !snapshot.historyItems.isEmpty || session?.clientInfo.sessionFilePath == nil {
                return snapshot
            }
        } catch {
            if let fallback = await loadCodexRolloutFallback(sessionId: sessionId, session: session) {
                return fallback
            }
            throw error
        }

        if let fallback = await loadCodexRolloutFallback(sessionId: sessionId, session: session) {
            return fallback
        }

        throw NSError(
            domain: "PingIsland.Codex",
            code: 404,
            userInfo: [NSLocalizedDescriptionKey: "No Codex thread details available yet."]
        )
    }

    func continueCodexThread(sessionId: String, expectedTurnId: String, text: String) async throws {
        let resolvedSessionId = await SessionStore.shared.resolvedCodexSessionId(for: sessionId)
        try await CodexAppServerMonitor.shared.continueThread(
            threadId: resolvedSessionId,
            expectedTurnId: expectedTurnId,
            text: text
        )
    }

    /// Archive (remove) a session from the instances list
    func archiveSession(sessionId: String) {
        Task {
            await SessionStore.shared.process(.sessionArchived(sessionId: sessionId))
        }
    }

    func cleanDeadSessions() {
        Task {
            await SessionStore.shared.process(.cleanDeadSessions)
        }
    }

    // MARK: - State Update

    private func updateFromSessions(_ sessions: [SessionState]) {
        allSessions = sessions
        refreshVisibleSessions()
    }

    private func refreshVisibleSessions() {
        let visibleSessions = filteredVisibleSessions(from: allSessions)
        if SwarmDiagnostics.isEnabled {
            SwarmDiagnostics.log("PUBLISH", SwarmDiagnostics.summarize(visibleSessions))
        }
        instances = visibleSessions
        pendingInstances = visibleSessions.filter { $0.needsAttention }
    }

    private func filteredVisibleSessions(from sessions: [SessionState]) -> [SessionState] {
        let visibilityMode = AppSettings.subagentVisibilityMode
        let primaryVisibleSessions = sessions.filter {
            !$0.shouldHideFromPrimaryUI && $0.shouldDisplaySubagent(in: visibilityMode)
        }
        return primaryVisibleSessions.filter { candidate in
            !primaryVisibleSessions.contains { other in
                candidate.shouldHideAsDuplicateCodexPlaceholder(comparedTo: other)
                    || candidate.shouldHideAsDuplicateOpenCodeChildSession(comparedTo: other)
            }
        }
    }

    // MARK: - History Loading (for UI)

    /// Request history load for a session
    func loadHistory(sessionId: String, cwd: String) {
        Task {
            await SessionStore.shared.process(.loadHistory(sessionId: sessionId, cwd: cwd))
        }
    }

    private enum HookAnswerEncodingStrategy {
        case lookupAliases
        case questionText
    }

    private nonisolated static func answerEncodingStrategy(for clientInfo: SessionClientInfo?) -> HookAnswerEncodingStrategy {
        let profileID = clientInfo?.profileID?.lowercased()
        let bundleIdentifier = clientInfo?.bundleIdentifier?.lowercased()

        if profileID == "qoder"
            || profileID == "qoderwork"
            || bundleIdentifier == "com.qoder.ide"
            || bundleIdentifier == "com.qoder.work" {
            return .lookupAliases
        }

        return .questionText
    }

    nonisolated static func updatedHookToolInput(
        rawJSON: String,
        answers: [String: [String]],
        clientInfo: SessionClientInfo? = nil
    ) -> [String: Any]? {
        guard let data = rawJSON.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }

        var updated = payload
        let questions = payload["questions"] as? [[String: Any]] ?? []
        var encodedAnswers: [String: Any] = [:]

        let encodingStrategy = answerEncodingStrategy(for: clientInfo)

        for (index, question) in questions.enumerated() {
            let lookupKeys = [
                question["id"] as? String,
                question["question"] as? String,
                "\(index)"
            ].compactMap { value -> String? in
                guard let value, !value.isEmpty else { return nil }
                return value
            }
            guard let values = lookupKeys.compactMap({ answers[$0] }).first, !values.isEmpty else { continue }
            let encodedValue: Any = values.count == 1 ? values[0] : values
            switch encodingStrategy {
            case .lookupAliases:
                for key in lookupKeys {
                    encodedAnswers[key] = encodedValue
                }
            case .questionText:
                let outputKey = (question["question"] as? String)
                    ?? (question["prompt"] as? String)
                    ?? (question["id"] as? String)
                    ?? "\(index)"
                guard !outputKey.isEmpty else { continue }
                encodedAnswers[outputKey] = encodedValue
            }
        }

        updated["answers"] = encodedAnswers
        return updated
    }

    private func updatedHookToolInput(
        for intervention: SessionIntervention,
        answers: [String: [String]],
        clientInfo: SessionClientInfo
    ) -> [String: Any]? {
        guard let rawJSON = intervention.metadata["toolInputJSON"] else {
            return nil
        }

        return Self.updatedHookToolInput(rawJSON: rawJSON, answers: answers, clientInfo: clientInfo)
    }

    nonisolated static func defaultAnswers(for intervention: SessionIntervention) -> [String: [String]] {
        intervention.questions.reduce(into: [String: [String]]()) { partial, question in
            guard let firstOption = question.options.first?.title, !firstOption.isEmpty else { return }
            partial[question.id] = [firstOption]
        }
    }

    nonisolated static func defaultQoderAutoAnswer(
        for event: HookEvent
    ) -> (toolUseId: String, answers: [String: [String]], updatedInput: [String: Any])? {
        let isManagedQuestion =
            event.clientInfo.profileID == "qoder"
            || event.clientInfo.profileID == "qoderwork"
            || event.clientInfo.profileID == "codebuddy"
            || event.clientInfo.profileID == "workbuddy"
            || event.clientInfo.bundleIdentifier == "com.qoder.ide"
            || event.clientInfo.bundleIdentifier == "com.qoder.work"
            || event.clientInfo.bundleIdentifier == "com.tencent.codebuddy"
            || event.clientInfo.bundleIdentifier == "com.codebuddy.app"
            || event.clientInfo.bundleIdentifier == "com.workbuddy.workbuddy"

        guard isManagedQuestion,
              let toolUseId = event.toolUseId,
              let intervention = event.intervention,
              intervention.kind == .question,
              let rawJSON = intervention.metadata["toolInputJSON"]
        else {
            return nil
        }

        let answers = defaultAnswers(for: intervention)
        guard !answers.isEmpty,
              let updatedInput = updatedHookToolInput(
                rawJSON: rawJSON,
                answers: answers,
                clientInfo: event.clientInfo
              )
        else {
            return nil
        }

        return (toolUseId, answers, updatedInput)
    }

    /// Why this event should be approved without the user, or nil when it must be shown.
    private nonisolated static func autoApprovalSource(for event: HookEvent) async -> AutoApprovalSource? {
        guard event.provider == .claude,
              event.event == "PermissionRequest",
              event.status == "waiting_for_approval",
              // Never auto-approve a question. AskUserQuestion isn't a tool to permit; a blanket
              // "allow" here returns a permission decision ("Allowed by PermissionRequest hook")
              // that suppresses the native picker, so the user never gets to answer. Let it
              // surface like default mode does even while auto-approve is on for real tools.
              !event.targetsQuestionTool
        else {
            return nil
        }

        let globalAutoApprove = AppSettings.isAutoApproveAllClaudePermissionsEnabled

        guard let session = await SessionStore.shared.session(for: event.sessionId) else {
            // First event Island has seen for this session, e.g. a session that was
            // already running when the app relaunched. Only the global setting can
            // apply, since no per-session "Always Allow" can exist yet.
            return globalAutoApprove && event.clientInfo.kind == .claudeCode ? .global : nil
        }

        guard session.provider == .claude, session.clientInfo.kind == .claudeCode else {
            return nil
        }
        if session.autoApprovePermissions {
            return .session
        }
        return session.autoApprovesPermissions(globalAutoApprove: globalAutoApprove) ? .global : nil
    }

    /// The tool_use_id to answer for an auto-approved PermissionRequest.
    ///
    /// Prefer the event's own id: HookSocketServer keys the held bridge socket by it.
    /// The session's `activePermission` is only a fallback. One session can hold
    /// several permission requests at once (parallel tool calls, or workflow
    /// subagents that share the parent's sessionId), and `activePermission` names
    /// just one of them. Answering that id instead leaves this request's socket
    /// unanswered, so Claude Code shows its native prompt even with auto-approve on.
    private nonisolated static func resolvePendingApprovalToolUseId(
        for sessionId: String,
        preferred: String?
    ) async -> String? {
        if let preferred, !preferred.isEmpty {
            return preferred
        }
        if let toolUseId = await SessionStore.shared.session(for: sessionId)?.activePermission?.toolUseId,
           !toolUseId.isEmpty {
            return toolUseId
        }
        return nil
    }

    private func loadCodexRolloutFallback(
        sessionId: String,
        session: SessionState?
    ) async -> CodexThreadSnapshot? {
        guard let session else { return nil }

        let snapshot = await CodexRolloutParser.shared.parseThread(
            threadId: sessionId,
            fallbackCwd: session.cwd,
            clientInfo: session.clientInfo
        )

        if let snapshot {
            await SessionStore.shared.syncCodexThreadSnapshot(snapshot, ingress: .hookBridge)
        }

        return snapshot
    }

    /// - Parameter isLowPowerMode: injected so tests don't depend on the host app's
    ///   real `surfaceMode` default, which is process-wide and leaks between cases.
    nonisolated static func shouldWatchTranscript(
        for event: HookEvent,
        phase: SessionPhase,
        isLowPowerMode: Bool = AppSettings.isLowPowerModeEnabled
    ) -> Bool {
        // Mini mode surfaces decision prompts only, and those arrive over the hook
        // socket. Watching the JSONL means a DispatchSource per live session plus an
        // incremental ConversationParser pass on every append — pure waste here.
        guard !isLowPowerMode else { return false }
        guard event.ingress != .remoteBridge else { return false }
        switch event.provider {
        case .claude:
            guard !event.clientInfo.isOpenClawGatewayClient else { return false }
            return phase == .processing
        case .codex:
            guard event.ingress == .hookBridge else { return false }
            switch event.event {
            case "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse":
                return event.status != "ended"
            default:
                return phase == .processing || phase == .waitingForInput || phase.isWaitingForApproval
            }
        default:
            return false
        }
    }

    nonisolated static func shouldStopWatchingTranscript(for event: HookEvent) -> Bool {
        guard event.ingress != .remoteBridge else { return true }
        switch event.provider {
        case .claude:
            return event.status == "ended"
        case .codex:
            return event.status == "ended" || event.event == "Stop"
        default:
            return false
        }
    }
}

// MARK: - Interrupt Watcher Delegate

extension SessionMonitor: JSONLInterruptWatcherDelegate {
    nonisolated func didDetectInterrupt(sessionId: String) {
        Task {
            await SessionStore.shared.process(.interruptDetected(sessionId: sessionId))
        }

        Task { @MainActor in
            InterruptWatcherManager.shared.stopWatching(sessionId: sessionId)
        }
    }

    nonisolated func didObserveFileChange(sessionId: String) {
        Task {
            await SessionStore.shared.requestFileSync(for: sessionId)
        }
    }
}
