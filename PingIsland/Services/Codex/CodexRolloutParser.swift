import Foundation

actor CodexRolloutParser {
    static let shared = CodexRolloutParser()

    private struct ParsedSubagentMetadata {
        let parentThreadId: String?
        let depth: Int?
        let nickname: String?
        let role: String?
    }

    /// Everything `parseRollout` accumulates while it walks the rollout lines.
    /// Kept per file so an append only has to parse the new lines.
    private struct RolloutState {
        var resolvedThreadId: String
        var resolvedCwd: String
        var createdAt: Date?
        var updatedAt: Date?
        var latestTurnId: String?
        var historyItems: [ChatHistoryItem] = []
        var toolIndexes: [String: Int] = [:]
        var firstUserMessage: String?
        var lastMessage: String?
        var lastMessageRole: String?
        var lastUserMessageDate: Date?
        var latestUserText: String?
        var latestAgentText: String?
        var latestAgentPhase: String?
        var latestFinalText: String?
        var latestFinalPhase: String?
        var phase: SessionPhase = .idle
        var intervention: SessionIntervention?
        var sessionName: String?
        var origin: String?
        var originator: String?
        var threadSource: String?
        var subagentMetadata = ParsedSubagentMetadata(
            parentThreadId: nil,
            depth: nil,
            nickname: nil,
            role: nil
        )
        /// Number of non-empty lines ingested. Used for stable history item ids.
        var lineCount = 0

        init(fallbackThreadId: String, fallbackCwd: String) {
            resolvedThreadId = fallbackThreadId
            resolvedCwd = fallbackCwd.nonEmpty ?? "/"
        }
    }

    /// Per-file parse cache. `offset` is the byte offset just past the last
    /// complete (newline-terminated) line folded into `state`.
    private struct CacheEntry {
        let fallbackThreadId: String
        let fallbackCwd: String
        var fileNumber: Int?
        var offset: UInt64
        var state: RolloutState
        var modificationDate: Date
        var fileSize: UInt64
        var snapshot: CodexThreadSnapshot?
        var lastAccess: UInt64
    }

    struct CacheStats: Equatable, Sendable {
        var fullParses = 0
        var incrementalParses = 0
        var cacheHits = 0
    }

    /// Upper bound on cached files. Oldest entries are dropped first.
    static let maxCachedFiles = 64

    private var cache: [String: CacheEntry] = [:]
    private var accessClock: UInt64 = 0
    private(set) var stats = CacheStats()

    init() {}

    /// Drops the cached parse state for one rollout file. Call on session archive.
    func evict(path: String) {
        cache.removeValue(forKey: path)
    }

    /// Drops the cached parse state for every rollout file of `threadId`.
    func evict(threadId: String) {
        cache = cache.filter { _, entry in
            entry.snapshot?.threadId != threadId
                && entry.fallbackThreadId != threadId
        }
    }

    func evictAll() {
        cache.removeAll()
    }

    var cachedPathCount: Int { cache.count }

    func parseThread(
        threadId: String,
        fallbackCwd: String,
        clientInfo: SessionClientInfo?
    ) -> CodexThreadSnapshot? {
        guard let fileURL = resolveRolloutURL(threadId: threadId, clientInfo: clientInfo) else {
            return nil
        }
        return parseFile(
            fileURL,
            threadId: threadId,
            fallbackCwd: fallbackCwd,
            clientInfo: clientInfo
        )
    }

    private func parseFile(
        _ fileURL: URL,
        threadId: String,
        fallbackCwd: String,
        clientInfo: SessionClientInfo?
    ) -> CodexThreadSnapshot? {
        let path = fileURL.path
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let modificationDate = attributes[.modificationDate] as? Date else {
            cache.removeValue(forKey: path)
            return nil
        }
        let fileSize = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.intValue
        accessClock += 1

        var entry: CacheEntry
        if var existing = cache[path],
           existing.fallbackThreadId == threadId,
           existing.fallbackCwd == fallbackCwd,
           existing.fileNumber == fileNumber,
           fileSize >= existing.offset {
            if existing.modificationDate == modificationDate, existing.fileSize == fileSize {
                existing.lastAccess = accessClock
                cache[path] = existing
                stats.cacheHits += 1
                return existing.snapshot
            }
            entry = existing
            stats.incrementalParses += 1
        } else {
            // New file, replaced file, or truncated file: start over.
            entry = CacheEntry(
                fallbackThreadId: threadId,
                fallbackCwd: fallbackCwd,
                fileNumber: fileNumber,
                offset: 0,
                state: RolloutState(fallbackThreadId: threadId, fallbackCwd: fallbackCwd),
                modificationDate: modificationDate,
                fileSize: fileSize,
                snapshot: nil,
                lastAccess: accessClock
            )
            stats.fullParses += 1
        }

        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            cache.removeValue(forKey: path)
            return nil
        }
        defer { try? handle.close() }

        let tail: Data
        do {
            try handle.seek(toOffset: entry.offset)
            tail = try handle.readToEnd() ?? Data()
        } catch {
            cache.removeValue(forKey: path)
            return nil
        }

        // Fold every complete line into the persistent state. A trailing
        // line without a newline may still be mid-write: parse it into a
        // throwaway copy only, and read it again next time.
        var lineStart = tail.startIndex
        var consumedEnd = tail.startIndex
        while let newline = tail[lineStart...].firstIndex(of: 0x0A) {
            ingestLine(tail[lineStart..<newline], into: &entry.state)
            lineStart = tail.index(after: newline)
            consumedEnd = lineStart
        }
        entry.offset += UInt64(tail.distance(from: tail.startIndex, to: consumedEnd))

        var finalState = entry.state
        if lineStart < tail.endIndex {
            ingestLine(tail[lineStart..<tail.endIndex], into: &finalState)
        }

        entry.modificationDate = modificationDate
        entry.fileSize = fileSize
        entry.lastAccess = accessClock
        entry.snapshot = finalState.lineCount == 0
            ? nil
            : makeSnapshot(from: finalState, fileURL: fileURL, clientInfo: clientInfo)
        cache[path] = entry
        trimCacheIfNeeded()
        return entry.snapshot
    }

    private func trimCacheIfNeeded() {
        let overflow = cache.count - Self.maxCachedFiles
        guard overflow > 0 else { return }
        let oldest = cache
            .sorted { $0.value.lastAccess < $1.value.lastAccess }
            .prefix(overflow)
            .map(\.key)
        for key in oldest {
            cache.removeValue(forKey: key)
        }
    }

    private func ingestLine(_ line: Data, into state: inout RolloutState) {
        // `split(separator:)` in the old full-file parser skipped empty
        // lines, so keep line indexes counting only non-empty lines.
        guard line.contains(where: { $0 != 0x0A && $0 != 0x0D && $0 != 0x20 && $0 != 0x09 }) else {
            return
        }
        let index = state.lineCount
        state.lineCount += 1

        guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            return
        }

        let timestamp = parseISO8601(json["timestamp"] as? String) ?? Date()
        state.createdAt = state.createdAt ?? timestamp
        state.updatedAt = timestamp

        switch json["type"] as? String {
        case "session_meta":
            let payload = json["payload"] as? [String: Any] ?? [:]
            state.resolvedThreadId = stringValue(payload["id"]) ?? state.resolvedThreadId
            state.resolvedCwd = stringValue(payload["cwd"]) ?? state.resolvedCwd
            state.sessionName = stringValue(payload["title"]) ?? state.sessionName
            let sourceValue = payload["source"]
            let source = stringValue(sourceValue)
            state.origin = stringValue(payload["origin"]) ?? (source == "cli" ? "cli" : state.origin)
            state.originator = stringValue(payload["originator"]) ?? state.originator
            state.threadSource = source ?? state.threadSource
            if let parsedSubagentMetadata = parseSubagentMetadata(
                payload: payload,
                sourceValue: sourceValue
            ) {
                state.subagentMetadata = parsedSubagentMetadata
                state.threadSource = state.threadSource ?? "subagent"
            }

        case "turn_context":
            let payload = json["payload"] as? [String: Any] ?? [:]
            state.latestTurnId = stringValue(payload["turn_id"]) ?? state.latestTurnId
            state.resolvedCwd = stringValue(payload["cwd"]) ?? state.resolvedCwd

        case "event_msg":
            let payload = json["payload"] as? [String: Any] ?? [:]
            switch payload["type"] as? String {
            case "user_message":
                guard let text = normalizedText(payload["message"]) else { return }
                if state.firstUserMessage == nil {
                    state.firstUserMessage = text
                }
                state.latestUserText = text
                state.lastMessage = text
                state.lastMessageRole = "user"
                state.lastUserMessageDate = timestamp
                state.historyItems.append(ChatHistoryItem(
                    id: "codex-user-\(index)",
                    type: .user(text),
                    timestamp: timestamp
                ))
                state.phase = .processing

            case "agent_message":
                guard let text = normalizedText(payload["message"]) else { return }
                let messagePhase = stringValue(payload["phase"]) ?? "assistant"
                state.latestAgentText = text
                state.latestAgentPhase = messagePhase
                state.lastMessage = text
                state.lastMessageRole = "assistant"

                let itemType: ChatHistoryItemType
                if messagePhase == "commentary" {
                    itemType = .thinking(text)
                } else {
                    itemType = .assistant(text)
                    state.latestFinalText = text
                    state.latestFinalPhase = messagePhase
                }

                state.historyItems.append(ChatHistoryItem(
                    id: "codex-agent-\(index)",
                    type: itemType,
                    timestamp: timestamp
                ))

            case "task_started":
                state.phase = .processing

            case "task_complete":
                if !state.historyItems.contains(where: Self.isRunningToolItem(_:)) {
                    state.phase = .idle
                }

            case "context_compacted":
                state.phase = .compacting

            default:
                return
            }

        case "response_item":
            let payload = json["payload"] as? [String: Any] ?? [:]
            let payloadType = payload["type"] as? String

            switch payloadType {
            case "function_call":
                guard let callId = stringValue(payload["call_id"]),
                      let name = stringValue(payload["name"]) else { return }
                let inputObject = parseJSONStringObject(payload["arguments"])
                let input = parseJSONStringDictionary(inputObject ?? payload["arguments"])
                let item = ChatHistoryItem(
                    id: callId,
                    type: .toolCall(ToolCallItem(
                        name: name,
                        input: input,
                        status: .running,
                        result: nil,
                        structuredResult: nil,
                        subagentTools: []
                    )),
                    timestamp: timestamp
                )
                state.toolIndexes[callId] = state.historyItems.count
                state.historyItems.append(item)
                if let questionIntervention = codexUserInputIntervention(
                    callId: callId,
                    toolName: name,
                    input: inputObject
                ) {
                    state.intervention = questionIntervention
                    state.phase = .waitingForInput
                } else {
                    state.phase = .processing
                }

            case "custom_tool_call":
                guard let callId = stringValue(payload["call_id"]),
                      let name = stringValue(payload["name"]) else { return }
                let input = customToolInput(from: payload["input"])
                let status = stringValue(payload["status"]) == "completed" ? ToolStatus.success : .running
                let item = ChatHistoryItem(
                    id: callId,
                    type: .toolCall(ToolCallItem(
                        name: name,
                        input: input,
                        status: status,
                        result: nil,
                        structuredResult: nil,
                        subagentTools: []
                    )),
                    timestamp: timestamp
                )
                state.toolIndexes[callId] = state.historyItems.count
                state.historyItems.append(item)
                if status == .running {
                    state.phase = .processing
                }

            case "web_search_call":
                guard let callId = stringValue(payload["call_id"]) else { return }
                let query = stringValue(payload["query"]) ?? stringValue(payload["input"]) ?? ""
                let item = ChatHistoryItem(
                    id: callId,
                    type: .toolCall(ToolCallItem(
                        name: "web_search",
                        input: query.isEmpty ? [:] : ["query": query],
                        status: .running,
                        result: nil,
                        structuredResult: nil,
                        subagentTools: []
                    )),
                    timestamp: timestamp
                )
                state.toolIndexes[callId] = state.historyItems.count
                state.historyItems.append(item)
                state.phase = .processing

            case "function_call_output":
                guard let callId = stringValue(payload["call_id"]),
                      let toolIndex = state.toolIndexes[callId],
                      case .toolCall(var tool) = state.historyItems[toolIndex].type else { return }
                let output = normalizedText(payload["output"])
                tool.status = inferredToolStatus(fromOutput: output) ?? .success
                tool.result = output
                state.historyItems[toolIndex] = ChatHistoryItem(
                    id: callId,
                    type: .toolCall(tool),
                    timestamp: state.historyItems[toolIndex].timestamp
                )
                if state.intervention?.metadata["toolUseId"] == callId
                    || state.intervention?.id == callId {
                    state.intervention = nil
                    state.phase = .processing
                }

            case "custom_tool_call_output":
                guard let callId = stringValue(payload["call_id"]),
                      let toolIndex = state.toolIndexes[callId],
                      case .toolCall(var tool) = state.historyItems[toolIndex].type else { return }
                let nested = parseJSONStringObject(payload["output"])
                let output = normalizedText(nested?["output"] ?? payload["output"])
                let exitCode = nested?["metadata"].flatMap { metadata -> Int? in
                    guard let metadata = metadata as? [String: Any] else { return nil }
                    return intValue(metadata["exit_code"])
                }
                tool.status = (exitCode == nil || exitCode == 0) ? .success : .error
                tool.result = output
                state.historyItems[toolIndex] = ChatHistoryItem(
                    id: callId,
                    type: .toolCall(tool),
                    timestamp: state.historyItems[toolIndex].timestamp
                )

            default:
                return
            }

        default:
            return
        }
    }

    private func makeSnapshot(
        from parsedState: RolloutState,
        fileURL: URL,
        clientInfo: SessionClientInfo?
    ) -> CodexThreadSnapshot {
        var state = parsedState
        if state.intervention?.kind == .question {
            state.phase = .waitingForInput
        } else if state.historyItems.contains(where: Self.isRunningToolItem(_:)) {
            state.phase = .processing
        } else if state.phase == .processing, state.latestFinalText != nil {
            state.phase = .idle
        }

        let preview = state.latestFinalText ?? state.latestAgentText ?? state.latestUserText ?? state.firstUserMessage
        let conversationInfo = ConversationInfo(
            summary: state.sessionName ?? state.firstUserMessage,
            lastMessage: state.lastMessage,
            lastMessageRole: state.lastMessageRole,
            lastToolName: nil,
            firstUserMessage: state.firstUserMessage,
            lastUserMessageDate: state.lastUserMessageDate
        )

        let prefersCLIContext = clientInfo?.kind == .codexCLI
            || state.origin == "cli"
            || state.threadSource == "cli"
            || (clientInfo?.terminalBundleIdentifier?.isEmpty == false
                && clientInfo?.terminalBundleIdentifier != "com.openai.codex")
            || clientInfo?.terminalSessionIdentifier?.isEmpty == false
            || clientInfo?.iTermSessionIdentifier?.isEmpty == false

        if prefersCLIContext,
           let inferredIntervention = Self.pendingMCPApprovalIntervention(from: state.historyItems) {
            state.intervention = inferredIntervention
            state.phase = .waitingForInput
        }

        let baseClientInfo = prefersCLIContext
            ? SessionClientInfo.codexCLI()
            : SessionClientInfo.codexApp(threadId: state.resolvedThreadId)

        let resolvedClientInfo = baseClientInfo.merged(with: SessionClientInfo(
            kind: prefersCLIContext ? .codexCLI : .codexApp,
            name: state.originator ?? clientInfo?.name,
            bundleIdentifier: prefersCLIContext ? clientInfo?.bundleIdentifier : (clientInfo?.bundleIdentifier ?? "com.openai.codex"),
            launchURL: prefersCLIContext
                ? clientInfo?.launchURL
                : (clientInfo?.launchURL ?? SessionClientInfo.appLaunchURL(
                    bundleIdentifier: clientInfo?.bundleIdentifier ?? "com.openai.codex",
                    sessionId: state.resolvedThreadId,
                    workspacePath: state.resolvedCwd
                )),
            origin: state.origin ?? clientInfo?.origin ?? (prefersCLIContext ? "cli" : "desktop"),
            originator: state.originator ?? clientInfo?.originator,
            threadSource: state.threadSource ?? clientInfo?.threadSource,
            transport: clientInfo?.transport,
            remoteHost: clientInfo?.remoteHost,
            sessionFilePath: fileURL.path,
            terminalBundleIdentifier: clientInfo?.terminalBundleIdentifier,
            terminalProgram: clientInfo?.terminalProgram,
            terminalSessionIdentifier: clientInfo?.terminalSessionIdentifier,
            iTermSessionIdentifier: clientInfo?.iTermSessionIdentifier,
            tmuxSessionIdentifier: clientInfo?.tmuxSessionIdentifier,
            tmuxPaneIdentifier: clientInfo?.tmuxPaneIdentifier,
            processName: clientInfo?.processName
        ))

        return CodexThreadSnapshot(
            threadId: state.resolvedThreadId,
            name: state.sessionName,
            preview: preview,
            cwd: state.resolvedCwd,
            parentThreadId: state.subagentMetadata.parentThreadId,
            subagentDepth: state.subagentMetadata.depth,
            subagentNickname: state.subagentMetadata.nickname,
            subagentRole: state.subagentMetadata.role,
            clientInfo: resolvedClientInfo,
            intervention: state.intervention,
            createdAt: state.createdAt ?? Date(),
            updatedAt: state.updatedAt ?? state.createdAt ?? Date(),
            phase: state.phase,
            historyItems: state.historyItems,
            conversationInfo: conversationInfo,
            latestTurnId: state.latestTurnId,
            latestResponseText: state.latestFinalText ?? state.latestAgentText,
            latestResponsePhase: state.latestFinalPhase ?? state.latestAgentPhase,
            latestUserText: state.latestUserText
        )
    }

    private func resolveRolloutURL(threadId: String, clientInfo: SessionClientInfo?) -> URL? {
        if let sessionFilePath = clientInfo?.sessionFilePath?.nonEmpty,
           FileManager.default.fileExists(atPath: sessionFilePath) {
            return URL(fileURLWithPath: sessionFilePath)
        }

        let sessionsRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex")
            .appendingPathComponent("sessions", isDirectory: true)

        guard let enumerator = FileManager.default.enumerator(
            at: sessionsRoot,
            includingPropertiesForKeys: nil
        ) else {
            return nil
        }

        let suffix = "-\(threadId).jsonl"
        for case let fileURL as URL in enumerator {
            let name = fileURL.lastPathComponent
            guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl"), name.hasSuffix(suffix) else {
                continue
            }
            return fileURL
        }

        return nil
    }

    private func parseSubagentMetadata(
        payload: [String: Any],
        sourceValue: Any?
    ) -> ParsedSubagentMetadata? {
        let topLevelNickname = stringValue(payload["agent_nickname"])
        let topLevelRole = stringValue(payload["agent_role"])
        let forkedFromId = stringValue(payload["forked_from_id"])

        guard let sourceObject = sourceValue as? [String: Any] else {
            if forkedFromId == nil, topLevelNickname == nil, topLevelRole == nil {
                return nil
            }

            return ParsedSubagentMetadata(
                parentThreadId: forkedFromId,
                depth: nil,
                nickname: topLevelNickname,
                role: topLevelRole
            )
        }

        let subagent = sourceObject["subagent"] as? [String: Any]
        let threadSpawn = subagent?["thread_spawn"] as? [String: Any]

        let parentThreadId = stringValue(threadSpawn?["parent_thread_id"]) ?? forkedFromId
        let depth = intValue(threadSpawn?["depth"])
        let nickname = stringValue(threadSpawn?["agent_nickname"]) ?? topLevelNickname
        let role = stringValue(threadSpawn?["agent_role"]) ?? topLevelRole

        guard parentThreadId != nil || depth != nil || nickname != nil || role != nil else {
            return nil
        }

        return ParsedSubagentMetadata(
            parentThreadId: parentThreadId,
            depth: depth,
            nickname: nickname,
            role: role
        )
    }

    private static func isRunningToolItem(_ item: ChatHistoryItem) -> Bool {
        guard case .toolCall(let tool) = item.type else {
            return false
        }
        return tool.status == .running || tool.status == .waitingForApproval
    }

    private static func pendingMCPApprovalIntervention(from historyItems: [ChatHistoryItem]) -> SessionIntervention? {
        for item in historyItems.reversed() {
            guard case .toolCall(let tool) = item.type,
                  tool.status == .running,
                  tool.name.hasPrefix("mcp__") else {
                continue
            }

            let parts = tool.name.split(separator: "__", omittingEmptySubsequences: false)
            guard parts.count >= 3 else { continue }
            let server = String(parts[1])
            let toolName = parts[2...].joined(separator: "__")

            return SessionIntervention(
                id: "mcp-pending-\(server)-\(toolName)",
                kind: .question,
                title: "MCP Tool Approval Needed",
                message: "Allow the \(server) MCP server to run tool \"\(toolName)\"?",
                options: [],
                questions: [],
                supportsSessionScope: false,
                metadata: [
                    "responseMode": "external_only",
                    "source": "rollout_pending_mcp",
                    "server": server,
                    "toolName": toolName
                ]
            )
        }

        return nil
    }

    private func codexUserInputIntervention(
        callId: String,
        toolName: String,
        input: [String: Any]?
    ) -> SessionIntervention? {
        guard normalizedToolName(toolName) == "requestuserinput" else {
            return nil
        }

        let questions = parseInterventionQuestions(input?["questions"] as? [[String: Any]] ?? [])
        guard !questions.isEmpty else {
            return nil
        }

        let prompt = questions.first?.prompt ?? "Codex needs your input."
        var metadata: [String: String] = [
            "source": "codex_rollout_request_user_input",
            "responseMode": "external_only",
            "toolName": toolName,
            "toolUseId": callId
        ]
        if let input,
           JSONSerialization.isValidJSONObject(input),
           let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]),
           let json = String(data: data, encoding: .utf8) {
            metadata["toolInputJSON"] = json
        }

        return SessionIntervention(
            id: callId,
            kind: .question,
            title: "Codex Needs Input",
            message: prompt,
            options: questions.first?.options ?? [],
            questions: questions,
            supportsSessionScope: false,
            metadata: metadata
        )
    }

    private func parseInterventionQuestions(_ rawQuestions: [[String: Any]]) -> [SessionInterventionQuestion] {
        rawQuestions.enumerated().compactMap { index, question in
            let prompt = stringValue(question["question"])
                ?? stringValue(question["prompt"])
                ?? stringValue(question["label"])
            guard let prompt, !prompt.isEmpty else { return nil }

            let objectOptions = (question["options"] as? [[String: Any]] ?? []).enumerated().compactMap { optionIndex, option -> SessionInterventionOption? in
                guard let label = stringValue(option["label"]) ?? stringValue(option["title"]),
                      !label.isEmpty else { return nil }
                return SessionInterventionOption(
                    id: stringValue(option["id"]) ?? label,
                    title: label,
                    detail: stringValue(option["description"])
                )
            }

            let stringOptions = (question["options"] as? [String] ?? []).enumerated().map { optionIndex, label in
                SessionInterventionOption(
                    id: "\(index)-option-\(optionIndex)",
                    title: label,
                    detail: nil
                )
            }

            return SessionInterventionQuestion(
                id: stringValue(question["id"]) ?? prompt,
                header: stringValue(question["header"]) ?? "\(index + 1).",
                prompt: prompt,
                detail: stringValue(question["description"]),
                options: objectOptions.isEmpty ? stringOptions : objectOptions,
                allowsMultiple: boolValue(question["isMultiple"])
                    ?? boolValue(question["allowsMultiple"])
                    ?? boolValue(question["multiSelect"])
                    ?? boolValue(question["multiple"])
                    ?? false,
                allowsOther: true,
                isSecret: boolValue(question["isSecret"])
                    ?? boolValue(question["secret"])
                    ?? false
            )
        }
    }

    private func parseJSONStringDictionary(_ value: Any?) -> [String: String] {
        guard let object = parseJSONStringObject(value) else {
            return [:]
        }

        var result: [String: String] = [:]
        for (key, raw) in object {
            if let string = stringValue(raw) {
                result[key] = string
            } else if JSONSerialization.isValidJSONObject(raw),
                      let data = try? JSONSerialization.data(withJSONObject: raw, options: [.sortedKeys]),
                      let string = String(data: data, encoding: .utf8) {
                result[key] = string
            }
        }
        return result
    }

    private func parseJSONStringObject(_ value: Any?) -> [String: Any]? {
        if let object = value as? [String: Any] {
            return object
        }
        guard let string = value as? String,
              let data = string.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    private func customToolInput(from value: Any?) -> [String: String] {
        if let dictionary = parseJSONStringObject(value), !dictionary.isEmpty {
            return parseJSONStringDictionary(dictionary)
        }
        if let string = stringValue(value) {
            return ["input": string]
        }
        return [:]
    }

    private func inferredToolStatus(fromOutput output: String?) -> ToolStatus? {
        guard let output else { return nil }

        if let range = output.range(of: "Process exited with code ") {
            let suffix = output[range.upperBound...]
            let digits = suffix.prefix { $0.isNumber }
            if let code = Int(digits) {
                return code == 0 ? .success : .error
            }
        }

        return nil
    }

    private func parseISO8601(_ value: String?) -> Date? {
        guard let value = value?.nonEmpty else { return nil }

        return Self.fractionalISO8601Formatter.date(from: value)
            ?? Self.plainISO8601Formatter.date(from: value)
    }

    private static let fractionalISO8601Formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let plainISO8601Formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private func normalizedText(_ value: Any?) -> String? {
        stringValue(value)?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
    }

    private func stringValue(_ value: Any?) -> String? {
        switch value {
        case let string as String:
            return string
        case let number as NSNumber:
            return number.stringValue
        default:
            return nil
        }
    }

    private func intValue(_ value: Any?) -> Int? {
        switch value {
        case let int as Int:
            return int
        case let number as NSNumber:
            return number.intValue
        case let string as String:
            return Int(string)
        default:
            return nil
        }
    }

    private func boolValue(_ value: Any?) -> Bool? {
        switch value {
        case let bool as Bool:
            return bool
        case let number as NSNumber:
            return number.boolValue
        case let string as String:
            let normalized = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if ["true", "yes", "1"].contains(normalized) {
                return true
            }
            if ["false", "no", "0"].contains(normalized) {
                return false
            }
            return nil
        default:
            return nil
        }
    }

    private func normalizedToolName(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
    }
}

private extension String {
    nonisolated var nonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
