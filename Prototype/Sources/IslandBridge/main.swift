import Foundation
import IslandShared
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

#if canImport(Darwin)
private let islandStreamSocketType: Int32 = SOCK_STREAM
private let islandShutdownWrite: Int32 = SHUT_WR
#elseif canImport(Glibc)
private let islandStreamSocketType: Int32 = Int32(SOCK_STREAM.rawValue)
private let islandShutdownWrite: Int32 = Int32(SHUT_WR)
#endif

@main
struct IslandBridgeMain {
    /// How long to wait for the *first* stdin byte. Agent CLIs write the hook
    /// payload immediately; a pipe that stays silent this long has no payload.
    private static let stdinInitialPollTimeoutMs = 1_000
    /// Overall cap on reading stdin once data has started arriving. The reader
    /// returns as soon as it has a complete JSON object or sees EOF; the deadline
    /// only guards against a writer that stalls without closing the pipe.
    /// (The old 10ms follow-up gap returned partial JSON for slow writers.)
    private static let stdinOverallDeadlineMs = 5_000

    static func main() async {
        Self.configureProcessSignalHandling()
        do {
            switch try parseMode(arguments: CommandLine.arguments) {
            case .hook:
                let source = try parseSource(arguments: CommandLine.arguments)
                let stdinData = readStandardInputPayload()
                var environment = ProcessInfo.processInfo.environment
                if environment["TTY"]?.isEmpty != false, let tty = detectTTY(parentPID: getppid()) {
                    environment["TTY"] = tty
                }
                let envelope = HookPayloadMapper.makeEnvelope(
                    source: source,
                    arguments: CommandLine.arguments,
                    environment: environment,
                    stdinData: stdinData
                )
                try? BridgeDebugLogger.logIfNeeded(
                    envelope: envelope,
                    arguments: CommandLine.arguments,
                    environment: environment,
                    stdinData: stdinData
                )

                let response = try sendEnvelopeIfPossible(
                    envelope: envelope,
                    socketPath: environment["ISLAND_SOCKET_PATH"] ?? "/tmp/island.sock"
                )

                if let response, response.decision != nil {
                    let payload = HookPayloadMapper.stdoutPayload(
                        for: source,
                        response: response,
                        eventType: envelope.eventType,
                        metadata: envelope.metadata
                    )
                    FileHandle.standardOutput.write(Data(payload.utf8))
                }
            case .remoteAgentService:
                let hookSocket = try requiredArgument("--hook-socket", arguments: CommandLine.arguments)
                let controlSocket = try requiredArgument("--control-socket", arguments: CommandLine.arguments)
                let service = try RemoteAgentService(hookSocketPath: hookSocket, controlSocketPath: controlSocket)
                service.run()
            case .remoteAgentAttach:
                let controlSocket = try requiredArgument("--control-socket", arguments: CommandLine.arguments)
                try RemoteAgentAttach.run(controlSocketPath: controlSocket)
            }
        } catch {
            FileHandle.standardError.write(Data("PingIslandBridge error: \(error.localizedDescription)\n".utf8))
            Foundation.exit(1)
        }
    }

    private static func configureProcessSignalHandling() {
        #if canImport(Glibc) || canImport(Musl)
        _ = signal(SIGPIPE, SIG_IGN)
        #endif
    }

    private static func parseMode(arguments: [String]) throws -> BridgeRuntimeMode {
        guard let index = arguments.firstIndex(of: "--mode"), arguments.indices.contains(index + 1) else {
            return .hook
        }
        guard let mode = BridgeRuntimeMode(rawValue: arguments[index + 1]) else {
            throw BridgeError.invalidArguments
        }
        return mode
    }

    private static func parseSource(arguments: [String]) throws -> AgentProvider {
        guard let index = arguments.firstIndex(of: "--source"), arguments.indices.contains(index + 1) else {
            throw BridgeError.invalidArguments
        }
        guard let source = AgentProvider(rawValue: arguments[index + 1]) else {
            throw BridgeError.invalidArguments
        }
        return source
    }

    private static func detectTTY(parentPID: pid_t) -> String? {
        if let tty = ttyName(from: STDIN_FILENO) ?? ttyName(from: STDOUT_FILENO) {
            return tty
        }

        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-p", String(parentPID), "-o", "tty="]
        process.standardOutput = output
        process.standardError = Pipe()

        do {
            try process.run()
            process.waitUntilExit()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            guard let tty = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !tty.isEmpty,
                tty != "??",
                tty != "-"
            else {
                return nil
            }
            return tty.hasPrefix("/dev/") ? tty : "/dev/\(tty)"
        } catch {
            return nil
        }
    }

    private static func ttyName(from fd: Int32) -> String? {
        guard isatty(fd) == 1, let name = ttyname(fd) else {
            return nil
        }
        return String(cString: name)
    }

    private static func readStandardInputPayload() -> Data {
        let stdinFD = FileHandle.standardInput.fileDescriptor
        guard isatty(stdinFD) == 0 else {
            return Data()
        }

        var fileStatus = stat()
        if fstat(stdinFD, &fileStatus) == 0, (fileStatus.st_mode & S_IFMT) == S_IFREG {
            return FileHandle.standardInput.readDataToEndOfFile()
        }

        let originalFlags = fcntl(stdinFD, F_GETFL)
        if originalFlags >= 0 {
            _ = fcntl(stdinFD, F_SETFL, originalFlags | O_NONBLOCK)
        }
        defer {
            if originalFlags >= 0 {
                _ = fcntl(stdinFD, F_SETFL, originalFlags)
            }
        }

        var data = Data()
        var sawFirstChunk = false
        var completionState = JSONStreamCompletionState()
        let startedAt = DispatchTime.now().uptimeNanoseconds
        let overallDeadline = startedAt + UInt64(stdinOverallDeadlineMs) * 1_000_000
        let firstChunkDeadline = startedAt + UInt64(stdinInitialPollTimeoutMs) * 1_000_000

        while true {
            if completionState.isCompleteTopLevelObject,
               BridgeCodec.readJSONObject(from: data) != nil {
                return data
            }

            let now = DispatchTime.now().uptimeNanoseconds
            let deadline = sawFirstChunk ? overallDeadline : firstChunkDeadline
            guard now < deadline else {
                return data
            }
            var descriptor = pollfd(fd: stdinFD, events: Int16(POLLIN | POLLHUP), revents: 0)
            let timeout = Int32(max(1, (deadline - now) / 1_000_000))
            let pollResult = poll(&descriptor, 1, timeout)

            if pollResult == 0 {
                return data
            }

            if pollResult < 0 {
                if errno == EINTR {
                    continue
                }
                return data
            }

            switch drainAvailableStandardInput(from: stdinFD, into: &data) {
            case .readBytes:
                sawFirstChunk = true
                completionState.consume(data)
            case .reachedEOF:
                return data
            case .wouldBlock:
                if descriptor.revents & Int16(POLLHUP) != 0 {
                    return data
                }
            case .failed:
                return data
            }
        }
    }

    private static func drainAvailableStandardInput(from fd: Int32, into data: inout Data) -> StdinDrainResult {
        var didReadAnyBytes = false
        var buffer = [UInt8](repeating: 0, count: 4096)

        while true {
            let byteCount = read(fd, &buffer, buffer.count)
            if byteCount > 0 {
                didReadAnyBytes = true
                data.append(buffer, count: byteCount)
                continue
            }

            if byteCount == 0 {
                return .reachedEOF
            }

            if errno == EINTR {
                continue
            }

            if errno == EAGAIN || errno == EWOULDBLOCK {
                return didReadAnyBytes ? .readBytes : .wouldBlock
            }

            return .failed
        }
    }

    private static func sendEnvelopeIfPossible(
        envelope: BridgeEnvelope,
        socketPath: String
    ) throws -> BridgeResponse? {
        do {
            return try SocketClient.send(envelope: envelope, socketPath: socketPath)
        } catch BridgeError.connectionFailed where !envelope.expectsResponse {
            // State-only hooks should not fail the calling CLI when Island is unavailable.
            return nil
        }
    }

    private static func requiredArgument(_ name: String, arguments: [String]) throws -> String {
        guard let index = arguments.firstIndex(of: name), arguments.indices.contains(index + 1) else {
            throw BridgeError.invalidArguments
        }
        return arguments[index + 1]
    }
}

private enum StdinDrainResult {
    case readBytes
    case reachedEOF
    case wouldBlock
    case failed
}

private struct JSONStreamCompletionState {
    private(set) var isCompleteTopLevelObject = false
    private var consumedByteCount = 0
    private var objectDepth = 0
    private var sawObjectStart = false
    private var isInsideString = false
    private var isEscaping = false

    mutating func consume(_ data: Data) {
        guard isCompleteTopLevelObject == false, consumedByteCount < data.count else {
            consumedByteCount = max(consumedByteCount, data.count)
            return
        }

        for byte in data[consumedByteCount...] {
            consumedByteCount += 1

            if isInsideString {
                if isEscaping {
                    isEscaping = false
                    continue
                }

                if byte == 0x5C {
                    isEscaping = true
                } else if byte == 0x22 {
                    isInsideString = false
                }
                continue
            }

            if Self.isWhitespace(byte) {
                continue
            }

            if byte == 0x22 {
                isInsideString = true
                continue
            }

            if byte == 0x7B {
                sawObjectStart = true
                objectDepth += 1
                continue
            }

            if byte == 0x7D, sawObjectStart {
                objectDepth -= 1
                if objectDepth == 0 {
                    isCompleteTopLevelObject = true
                    return
                }
                continue
            }
        }
    }

    private static func isWhitespace(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x09, 0x0A, 0x0D, 0x20:
            return true
        default:
            return false
        }
    }

}

private enum BridgeDebugLogger {
    private static let interestingEnvironmentKeys: Set<String> = [
        "PWD",
        "TERM",
        "TERM_PROGRAM",
        "TERM_PROGRAM_VERSION",
        "TERM_SESSION_ID",
        "ITERM_SESSION_ID",
        "TMUX",
        "TMUX_PANE",
        "TTY",
        "__CFBundleIdentifier",
        "CLAUDE_SESSION_ID",
        "CODEX_THREAD_ID",
        "CODEBUDDY_SESSION_ID",
    ]

    static func logIfNeeded(
        envelope: BridgeEnvelope,
        arguments: [String],
        environment: [String: String],
        stdinData: Data
    ) throws {
        guard let target = debugTarget(for: envelope) else { return }

        // Raw hook payloads can hold prompts, file contents and command lines.
        // Only log them when the user opted in (see `resolvedPolicy`).
        let policy = resolvedPolicy(for: target, environment: environment)
        guard policy.isEnabled else { return }

        let fileManager = FileManager.default
        let directory = debugDirectory(for: target, environment: environment)
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let record = BridgeDebugRecord(
            id: UUID(),
            timestamp: Date(),
            provider: envelope.provider.rawValue,
            clientKind: envelope.metadata["client_kind"],
            eventType: envelope.eventType,
            sessionKey: envelope.sessionKey,
            expectsResponse: envelope.expectsResponse,
            statusKind: envelope.status?.kind.rawValue,
            title: envelope.title,
            preview: envelope.preview,
            arguments: Array(arguments.dropFirst()),
            environment: filteredEnvironment(environment),
            metadata: envelope.metadata,
            stdinRaw: String(data: stdinData, encoding: .utf8),
            envelopeJSON: BridgeCodec.jsonString(for: envelope)
        )

        let fileURL = directory.appendingPathComponent(dayStamp(for: record.timestamp) + ".jsonl")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(record)

        if !fileManager.fileExists(atPath: fileURL.path) {
            // First write to today's dated file (day roll). Bound the debug directory
            // here rather than on every append, so append-only hook traffic doesn't
            // re-walk the whole tree per event. Prune the bounding root (recursive
            // across per-target subdirs); today's active file is counted toward the
            // size cap but never deleted.
            let pruneRoot = debugRootDirectory(for: target, environment: environment)
            try? BridgeDebugLogPruner.prune(
                directory: pruneRoot,
                policy: policy,
                excludingFileNames: [fileURL.lastPathComponent]
            )
            fileManager.createFile(
                atPath: fileURL.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            )
        }

        let handle = try FileHandle(forWritingTo: fileURL)
        defer { handle.closeFile() }
        handle.seekToEndOfFile()
        handle.write(data)
        handle.write(Data("\n".utf8))
    }

    /// Debug logging is OFF unless the user opts in, by either:
    /// - `PING_ISLAND_BRIDGE_DEBUG_LOG=1` (or `PING_ISLAND_CODEX_HOOK_DEBUG_DIR`
    ///   for the Codex target) in the hook's environment, or
    /// - a `~/.ping-island-debug/bridge-debug-policy.json` file holding a
    ///   `BridgeDebugLogPolicy` JSON object (`debugLoggingEnabled`, retention,
    ///   size cap).
    static func resolvedPolicy(for target: String, environment: [String: String]) -> BridgeDebugLogPolicy {
        let policyURL = defaultDebugRoot().appendingPathComponent("bridge-debug-policy.json")
        if let data = try? Data(contentsOf: policyURL),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return BridgeDebugLogPolicy(jsonObject: object)
        }

        let flag = environment["PING_ISLAND_BRIDGE_DEBUG_LOG"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if let flag, ["1", "true", "yes", "on"].contains(flag) {
            return BridgeDebugLogPolicy(isEnabled: true)
        }
        if customCodexDebugDirectory(for: target, environment: environment) != nil {
            return BridgeDebugLogPolicy(isEnabled: true)
        }
        return BridgeDebugLogPolicy(isEnabled: false)
    }

    private static func debugTarget(for envelope: BridgeEnvelope) -> String? {
        let clientKind = envelope.metadata["client_kind"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        switch clientKind {
        case "codebuddy":
            return "codebuddy-hooks"
        case "openclaw":
            return "openclaw-hooks"
        case "qoder", "qoderwork":
            return "qoder-hooks"
        default:
            break
        }

        if envelope.provider == .codex {
            return "codex-hooks"
        }

        let normalizedEvent = envelope.eventType.lowercased()
        if envelope.expectsResponse
            || normalizedEvent.contains("permission")
            || normalizedEvent.contains("question")
            || normalizedEvent.contains("tool") {
            return "claude-hooks"
        }

        return nil
    }

    private static func debugDirectory(for target: String, environment: [String: String]) -> URL {
        if let customDir = customCodexDebugDirectory(for: target, environment: environment) {
            return customDir
        }
        return defaultDebugRoot().appendingPathComponent(target, isDirectory: true)
    }

    /// The directory to bound when pruning: a custom Codex debug dir holds its own
    /// files directly, while the default layout nests per-target subdirs under
    /// ~/.ping-island-debug, so prune that shared root to cap the whole tree.
    private static func debugRootDirectory(for target: String, environment: [String: String]) -> URL {
        customCodexDebugDirectory(for: target, environment: environment) ?? defaultDebugRoot()
    }

    /// A user-overridden Codex hook debug directory (holds its files directly, with no
    /// per-target nesting), or nil when unset or the target isn't Codex.
    private static func customCodexDebugDirectory(for target: String, environment: [String: String]) -> URL? {
        guard target == "codex-hooks",
              let customPath = environment["PING_ISLAND_CODEX_HOOK_DEBUG_DIR"],
              !customPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return URL(fileURLWithPath: NSString(string: customPath).expandingTildeInPath, isDirectory: true)
    }

    private static func defaultDebugRoot() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ping-island-debug", isDirectory: true)
    }

    private static func filteredEnvironment(_ environment: [String: String]) -> [String: String] {
        environment.reduce(into: [:]) { partial, pair in
            if interestingEnvironmentKeys.contains(pair.key) || pair.key.hasPrefix("CODEBUDDY_") || pair.key.hasPrefix("CODEX_") {
                partial[pair.key] = pair.value
            }
        }
    }

    private static func dayStamp(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd"
        return formatter.string(from: date)
    }
}

private struct BridgeDebugRecord: Codable, Sendable {
    let id: UUID
    let timestamp: Date
    let provider: String
    let clientKind: String?
    let eventType: String
    let sessionKey: String
    let expectsResponse: Bool
    let statusKind: String?
    let title: String?
    let preview: String?
    let arguments: [String]
    let environment: [String: String]
    let metadata: [String: String]
    let stdinRaw: String?
    let envelopeJSON: String?
}

private enum BridgeError: Error {
    case invalidArguments
    case connectionFailed
}

private enum BridgeRuntimeMode: String {
    case hook
    case remoteAgentService = "remote-agent-service"
    case remoteAgentAttach = "remote-agent-attach"
}

private enum SocketClient {
    static func send(envelope: BridgeEnvelope, socketPath: String) throws -> BridgeResponse {
        let fd = socket(AF_UNIX, islandStreamSocketType, 0)
        guard fd >= 0 else {
            throw BridgeError.connectionFailed
        }
        defer { close(fd) }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let utf8 = socketPath.utf8CString.map(UInt8.init(bitPattern:))
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: utf8)
        }

        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            throw BridgeError.connectionFailed
        }

        let data = try BridgeCodec.encodeEnvelope(envelope)
        // write(2) on a stream socket may accept fewer bytes than asked; loop.
        let didWriteAll = data.withUnsafeBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress else { return true }
            var written = 0
            while written < rawBuffer.count {
                let result = write(fd, base.advanced(by: written), rawBuffer.count - written)
                if result > 0 {
                    written += result
                } else if result < 0, errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        guard didWriteAll else {
            throw BridgeError.connectionFailed
        }
        shutdown(fd, islandShutdownWrite)

        // Read the whole response until the app closes its end. A single
        // 4096-byte read truncated larger responses (e.g. long updatedInput /
        // answers), which then failed to decode.
        var responseData = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                responseData.append(buffer, count: count)
                continue
            }
            if count < 0, errno == EINTR {
                continue
            }
            break
        }
        guard !responseData.isEmpty else {
            return BridgeResponse(requestID: envelope.id)
        }
        return try BridgeCodec.decodeResponse(responseData)
    }
}

private final class RemoteAgentService: @unchecked Sendable {
    private let hookSocketPath: String
    private let controlSocketPath: String
    private let queue = DispatchQueue(label: "com.wudanwu.pingisland.remote-agent", qos: .userInitiated)

    private var hookServerSocket: Int32 = -1
    private var controlServerSocket: Int32 = -1
    private var hookAcceptSource: DispatchSourceRead?
    private var controlAcceptSource: DispatchSourceRead?
    private var controlClientSocket: Int32 = -1
    private var controlClientReadSource: DispatchSourceRead?
    private var controlReadBuffer = Data()
    private var pendingRequests: [UUID: PendingRemoteBridgeRequest] = [:]
    private var queuedMessages: [Data] = []
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(hookSocketPath: String, controlSocketPath: String) throws {
        self.hookSocketPath = hookSocketPath
        self.controlSocketPath = controlSocketPath
    }

    func run() {
        do {
            try startServers()
            dispatchMain()
        } catch {
            FileHandle.standardError.write(Data("Remote agent failed: \(error.localizedDescription)\n".utf8))
            Foundation.exit(1)
        }
    }

    private func startServers() throws {
        hookServerSocket = try makeListeningSocket(path: hookSocketPath)
        controlServerSocket = try makeListeningSocket(path: controlSocketPath)

        hookAcceptSource = DispatchSource.makeReadSource(fileDescriptor: hookServerSocket, queue: queue)
        hookAcceptSource?.setEventHandler { [weak self] in
            self?.acceptHookConnection()
        }
        hookAcceptSource?.resume()

        controlAcceptSource = DispatchSource.makeReadSource(fileDescriptor: controlServerSocket, queue: queue)
        controlAcceptSource?.setEventHandler { [weak self] in
            self?.acceptControlConnection()
        }
        controlAcceptSource?.resume()
    }

    private func makeListeningSocket(path: String) throws -> Int32 {
        unlink(path)
        let fd = socket(AF_UNIX, islandStreamSocketType, 0)
        guard fd >= 0 else {
            throw BridgeError.connectionFailed
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        path.withCString { ptr in
            withUnsafeMutablePointer(to: &addr.sun_path) { pathPtr in
                let pathBufferPtr = UnsafeMutableRawPointer(pathPtr)
                    .assumingMemoryBound(to: CChar.self)
                strcpy(pathBufferPtr, ptr)
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                bind(fd, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            close(fd)
            throw BridgeError.connectionFailed
        }

        chmod(path, 0o700)
        guard listen(fd, 10) == 0 else {
            close(fd)
            throw BridgeError.connectionFailed
        }
        return fd
    }

    private func acceptHookConnection() {
        let clientSocket = accept(hookServerSocket, nil, nil)
        guard clientSocket >= 0 else { return }

        queue.async { [weak self] in
            self?.handleHookClient(clientSocket)
        }
    }

    private func handleHookClient(_ clientSocket: Int32) {
        defer {
            if pendingRequests.values.contains(where: { $0.clientSocket == clientSocket }) == false {
                close(clientSocket)
            }
        }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(clientSocket, &buffer, buffer.count)
            if count > 0 {
                data.append(buffer, count: count)
                continue
            }
            break
        }

        guard let envelope = try? BridgeCodec.decodeEnvelope(data) else {
            return
        }
        let payload = RemoteBridgeMessageBuilder.payload(from: envelope)
        let message = RemoteHookEventMessage(type: "hook_event", payload: payload)

        if payload.expectsResponse {
            guard controlClientSocket >= 0 else {
                close(clientSocket)
                return
            }
            pendingRequests[payload.requestID] = PendingRemoteBridgeRequest(
                requestID: payload.requestID,
                sessionID: payload.sessionID,
                toolUseID: payload.toolUseID,
                clientSocket: clientSocket
            )
        }

        enqueue(message)

        if payload.expectsResponse == false {
            close(clientSocket)
        }
    }

    private func acceptControlConnection() {
        let clientSocket = accept(controlServerSocket, nil, nil)
        guard clientSocket >= 0 else { return }

        if controlClientSocket >= 0 {
            close(controlClientSocket)
            controlClientReadSource?.cancel()
            controlClientReadSource = nil
        }

        controlClientSocket = clientSocket
        sendHello()
        flushQueuedMessages()

        controlClientReadSource = DispatchSource.makeReadSource(fileDescriptor: clientSocket, queue: queue)
        controlClientReadSource?.setEventHandler { [weak self] in
            self?.readControlMessages()
        }
        controlClientReadSource?.setCancelHandler { [weak self] in
            if let socket = self?.controlClientSocket, socket >= 0 {
                close(socket)
                self?.controlClientSocket = -1
            }
            self?.failOpenPendingRequests()
        }
        controlClientReadSource?.resume()
    }

    private func readControlMessages() {
        guard controlClientSocket >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = read(controlClientSocket, &buffer, buffer.count)
        guard count > 0 else {
            controlClientReadSource?.cancel()
            controlClientReadSource = nil
            controlReadBuffer.removeAll()
            return
        }

        controlReadBuffer.append(buffer, count: count)
        while let newlineRange = controlReadBuffer.firstRange(of: Data([0x0A])) {
            let lineData = controlReadBuffer.subdata(in: 0..<newlineRange.lowerBound)
            controlReadBuffer.removeSubrange(0...newlineRange.lowerBound)
            guard !lineData.isEmpty,
                  let message = try? decoder.decode(RemoteDecisionEnvelope.self, from: lineData) else {
                continue
            }
            handleDecision(message)
        }
    }

    private func handleDecision(_ decision: RemoteDecisionEnvelope) {
        guard let pending = pendingRequests.removeValue(forKey: decision.requestID) else {
            return
        }

        let bridgeResponse = BridgeResponse(
            requestID: pending.requestID,
            decision: RemoteBridgeMessageBuilder.bridgeDecision(
                for: decision.decision,
                updatedInput: decision.updatedInput
            ),
            reason: decision.reason,
            updatedInput: decision.updatedInput,
            errorMessage: nil
        )

        guard let data = try? BridgeCodec.encodeResponse(bridgeResponse) else {
            close(pending.clientSocket)
            return
        }

        _ = data.withUnsafeBytes { buffer in
            write(pending.clientSocket, buffer.baseAddress, buffer.count)
        }
        close(pending.clientSocket)
    }

    private func failOpenPendingRequests() {
        let pendingSockets = pendingRequests.values.map(\.clientSocket)
        pendingRequests.removeAll()
        for socket in pendingSockets {
            close(socket)
        }
    }

    private func sendHello() {
        // Report the compiled-in build tag, not Bundle version: the bridge is a bare
        // binary with no Info.plist, so the Bundle lookup always yielded "dev" and
        // the app could never tell a stale deployed agent from a current one.
        let hello = RemoteDaemonHello(
            type: "hello",
            version: BridgeBuildInfo.buildTag,
            hostname: ProcessInfo.processInfo.hostName
        )
        enqueue(hello, flushImmediately: true)
    }

    private func enqueue<T: Encodable>(_ message: T, flushImmediately: Bool = false) {
        guard let data = try? encoder.encode(message) + Data("\n".utf8) else {
            return
        }
        queuedMessages.append(data)
        if queuedMessages.count > 128 {
            queuedMessages.removeFirst(queuedMessages.count - 128)
        }

        if flushImmediately {
            flushQueuedMessages()
        } else if controlClientSocket >= 0 {
            flushQueuedMessages()
        }
    }

    private func flushQueuedMessages() {
        guard controlClientSocket >= 0 else { return }
        while let message = queuedMessages.first {
            _ = message.withUnsafeBytes { buffer in
                write(controlClientSocket, buffer.baseAddress, buffer.count)
            }
            queuedMessages.removeFirst()
        }
    }
}

private enum RemoteAgentAttach {
    static func run(controlSocketPath: String) throws {
        let fd = socket(AF_UNIX, islandStreamSocketType, 0)
        guard fd >= 0 else {
            throw BridgeError.connectionFailed
        }
        defer { close(fd) }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let utf8 = controlSocketPath.utf8CString.map(UInt8.init(bitPattern:))
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: utf8)
        }

        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            throw BridgeError.connectionFailed
        }

        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            relay(from: FileHandle.standardInput.fileDescriptor, to: fd)
            shutdown(fd, islandShutdownWrite)
            group.leave()
        }

        relay(from: fd, to: FileHandle.standardOutput.fileDescriptor)
        group.wait()
    }

    private static func relay(from inputFD: Int32, to outputFD: Int32) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(inputFD, &buffer, buffer.count)
            guard count > 0 else { break }
            _ = buffer.withUnsafeBytes { rawBuffer in
                write(outputFD, rawBuffer.baseAddress, count)
            }
        }
    }
}

private struct PendingRemoteBridgeRequest {
    let requestID: UUID
    let sessionID: String
    let toolUseID: String?
    let clientSocket: Int32
}

private struct RemoteHookClientInfoPayload: Codable {
    let kind: String
    let profileID: String?
    let name: String?
    let bundleIdentifier: String?
    let launchURL: String?
    let origin: String?
    let originator: String?
    let threadSource: String?
    let transport: String?
    let remoteHost: String?
    let sessionFilePath: String?
    let terminalBundleIdentifier: String?
    let terminalProgram: String?
    let terminalSessionIdentifier: String?
    let iTermSessionIdentifier: String?
    let tmuxSessionIdentifier: String?
    let tmuxPaneIdentifier: String?
    let processName: String?
}

private struct RemoteHookEventPayload: Codable {
    let requestID: UUID
    let sessionID: String
    let cwd: String
    let event: String
    let status: String
    let provider: String
    let pid: Int?
    let tty: String?
    let tool: String?
    let toolInput: [String: JSONValue]?
    let toolUseID: String?
    let notificationType: String?
    let message: String?
    let expectsResponse: Bool
    let clientInfo: RemoteHookClientInfoPayload
}

private struct RemoteHookEventMessage: Codable {
    let type: String
    let payload: RemoteHookEventPayload
}

private struct RemoteDaemonHello: Codable {
    let type: String
    let version: String
    let hostname: String
}

private struct RemoteDecisionEnvelope: Codable {
    let type: String
    let requestID: UUID
    let decision: String
    let reason: String?
    let updatedInput: [String: JSONValue]?
}

private enum RemoteBridgeMessageBuilder {
    static func payload(from envelope: BridgeEnvelope) -> RemoteHookEventPayload {
        let metadata = envelope.metadata
        let toolInput = decodeToolInput(from: metadata["tool_input_json"])
        let terminalContext = envelope.terminalContext
        let sessionID = resolvedSessionID(for: envelope)
        let remoteHost = firstNonEmpty(metadata["remote_host"], terminalContext.remoteHost)
        let transport = firstNonEmpty(metadata["connection_transport"], terminalContext.transport)
        let toolUseID = metadata["tool_use_id"]

        return RemoteHookEventPayload(
            requestID: envelope.id,
            sessionID: sessionID,
            cwd: envelope.cwd ?? terminalContext.currentDirectory ?? metadata["cwd"] ?? "",
            event: envelope.eventType,
            status: mapStatus(eventType: envelope.eventType, status: envelope.status?.kind, notificationType: metadata["notification_type"]),
            provider: envelope.provider.rawValue,
            pid: Int(metadata["pid"] ?? ""),
            tty: terminalContext.tty,
            tool: normalizedToolName(metadata["tool_name"] ?? envelope.title),
            toolInput: toolInput,
            toolUseID: toolUseID,
            notificationType: metadata["notification_type"],
            message: metadata["message"] ?? envelope.preview,
            expectsResponse: envelope.expectsResponse,
            clientInfo: RemoteHookClientInfoPayload(
                kind: clientKind(for: envelope),
                profileID: metadata["client_kind"],
                name: firstNonEmpty(metadata["client_name"], metadata["client_title"], metadata["client"]),
                bundleIdentifier: firstNonEmpty(metadata["client_bundle_id"], metadata["source_bundle_id"]),
                launchURL: firstNonEmpty(metadata["launch_url"], metadata["deeplink"], metadata["deep_link"]),
                origin: metadata["client_origin"],
                originator: firstNonEmpty(metadata["client_originator"], metadata["originator"], metadata["source_title"], terminalContext.ideName),
                threadSource: firstNonEmpty(metadata["thread_source"], metadata["session_start_source"], metadata["codex_session_start_source"]),
                transport: transport,
                remoteHost: remoteHost,
                sessionFilePath: firstNonEmpty(metadata["session_file_path"], metadata["rollout_path"], metadata["transcript_path"]),
                terminalBundleIdentifier: firstNonEmpty(terminalContext.ideBundleID, terminalContext.terminalBundleID),
                terminalProgram: terminalContext.terminalProgram,
                terminalSessionIdentifier: terminalContext.terminalSessionID,
                iTermSessionIdentifier: terminalContext.iTermSessionID,
                tmuxSessionIdentifier: terminalContext.tmuxSession,
                tmuxPaneIdentifier: terminalContext.tmuxPane,
                processName: firstNonEmpty(metadata["source_process_name"], metadata["process_name"])
            )
        )
    }

    static func bridgeDecision(for value: String, updatedInput: [String: JSONValue]?) -> InterventionDecision? {
        switch value {
        case "allow", "approve":
            return .approve
        case "approveForSession":
            return .approveForSession
        case "deny":
            return .deny
        case "cancel":
            return .cancel
        case "answer":
            return .answer(BridgeAnswerPayload.extractAnswers(from: updatedInput))
        default:
            return nil
        }
    }

    private static func resolvedSessionID(for envelope: BridgeEnvelope) -> String {
        let sessionId = envelope.metadata["session_id"]
            ?? envelope.metadata["thread_id"]
            ?? envelope.metadata["threadId"]
            ?? envelope.sessionKey.components(separatedBy: ":").dropFirst().joined(separator: ":")
        return sessionId.isEmpty ? envelope.sessionKey : sessionId
    }

    private static func decodeToolInput(from json: String?) -> [String: JSONValue]? {
        guard let json, let data = json.data(using: .utf8) else {
            return nil
        }
        return try? JSONDecoder().decode([String: JSONValue].self, from: data)
    }

    private static func normalizedToolName(_ rawToolName: String?) -> String? {
        guard let rawToolName else { return nil }
        switch rawToolName.lowercased() {
        case "ask_user_question", "askuserquestion":
            return "AskUserQuestion"
        default:
            return rawToolName
        }
    }

    private static func mapStatus(
        eventType: String,
        status: SessionStatusKind?,
        notificationType: String?
    ) -> String {
        if eventType == "Notification", notificationType == "idle_prompt" {
            return "waiting_for_input"
        }

        // SubagentStop is non-terminal for the parent session. Older bridges map
        // it to `.completed` (any event containing "stop"); never let that end
        // the running parent.
        if eventType.caseInsensitiveCompare("SubagentStop") == .orderedSame {
            return "processing"
        }

        switch status {
        case .waitingForApproval:
            return "waiting_for_approval"
        case .waitingForInput:
            return "waiting_for_input"
        case .runningTool:
            return "running_tool"
        case .compacting:
            return "compacting"
        case .completed:
            return "ended"
        case .notification:
            return "notification"
        case .interrupted:
            return "waiting_for_input"
        case .idle:
            return "idle"
        case .thinking, .active, .error, .none:
            break
        }

        switch eventType {
        case "SessionEnd":
            return "ended"
        case "SessionStart", "Stop":
            return "waiting_for_input"
        case "UserPromptSubmit", "PostToolUse":
            return "processing"
        case "PreToolUse":
            return "running_tool"
        case "PreCompact":
            return "compacting"
        case "Notification":
            return "notification"
        default:
            return "processing"
        }
    }

    private static func clientKind(for envelope: BridgeEnvelope) -> String {
        let metadata = envelope.metadata
        let explicitKind = (
            metadata["client_kind"]
                ?? metadata["client_type"]
                ?? metadata["client"]
        )?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        switch envelope.provider {
        case .claude:
            return "claudeCode"
        case .codex:
            if explicitKind?.contains("cli") == true
                || envelope.terminalContext.tty != nil
                || envelope.terminalContext.terminalProgram != nil
                || envelope.terminalContext.terminalBundleID != nil {
                return "codexCLI"
            }
            return "codexApp"
        case .copilot:
            return "custom"
        }
    }

    private static func firstNonEmpty(_ values: String?...) -> String? {
        values.compactMap { value -> String? in
            guard let value else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }.first
    }
}
