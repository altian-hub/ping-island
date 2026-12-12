import Foundation

struct CodexUsageWindow: Equatable, Codable, Sendable, Identifiable {
    let key: String
    let label: String
    let usedPercentage: Double
    let leftPercentage: Double
    let windowMinutes: Int
    let resetsAt: Date?

    var id: String { key }

    var roundedUsedPercentage: Int {
        Int(usedPercentage.rounded())
    }
}

struct CodexUsageSnapshot: Equatable, Codable, Sendable {
    let sourceFilePath: String
    let capturedAt: Date?
    let planType: String?
    let limitID: String?
    let windows: [CodexUsageWindow]

    nonisolated var threadID: String? {
        let stem = URL(fileURLWithPath: sourceFilePath).deletingPathExtension().lastPathComponent
        guard stem.count >= 36 else { return nil }

        let candidate = String(stem.suffix(36)).lowercased()
        return UUID(uuidString: candidate) == nil ? nil : candidate
    }

    nonisolated
    var isEmpty: Bool {
        windows.isEmpty
    }
}

enum CodexUsageLoader {
    nonisolated static let defaultRootURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".codex/sessions", isDirectory: true)

    private struct Candidate {
        let fileURL: URL
        let modifiedAt: Date
    }

    /// Bytes read per backward step when scanning a rollout file from its end.
    nonisolated static let tailChunkSize = 256 * 1024
    /// Most bytes scanned per file. Rate-limit events repeat after every turn,
    /// so a file that has none in its last few MB is treated as having none.
    nonisolated static let maxBytesScannedPerFile = 8 * 1024 * 1024
    /// Most files opened per load when the newest ones carry no rate limits.
    nonisolated static let maxFilesScanned = 64
    /// A load that finished this recently is reused instead of scanning again.
    nonisolated static let resultReuseInterval: TimeInterval = 5

    private struct CachedResult {
        let finishedAt: Date
        let snapshot: CodexUsageSnapshot?
    }

    /// Serializes loads so refreshes that pile up (60 s timer + notch open;
    /// `Task.detached` is not cancelled with its parent) wait for the running
    /// scan and then reuse its result instead of stacking new scans.
    private nonisolated static let loadLock = NSLock()
    private nonisolated(unsafe) static var cachedResults: [String: CachedResult] = [:]

    nonisolated static func load(
        fromRootURL rootURL: URL = defaultRootURL,
        fileManager: FileManager = .default
    ) throws -> CodexUsageSnapshot? {
        loadLock.lock()
        defer { loadLock.unlock() }

        let cacheKey = rootURL.standardizedFileURL.path
        if let cached = cachedResults[cacheKey],
           Date().timeIntervalSince(cached.finishedAt) < resultReuseInterval {
            return cached.snapshot
        }

        let snapshot = scan(rootURL: rootURL, fileManager: fileManager)
        if !Task.isCancelled {
            cachedResults[cacheKey] = CachedResult(finishedAt: Date(), snapshot: snapshot)
        }
        return snapshot
    }

    private nonisolated static func scan(rootURL: URL, fileManager: FileManager) -> CodexUsageSnapshot? {
        guard fileManager.fileExists(atPath: rootURL.path),
              let enumerator = fileManager.enumerator(
                at: rootURL,
                includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
              ) else {
            return nil
        }

        var candidates: [Candidate] = []
        for case let fileURL as URL in enumerator {
            guard fileURL.lastPathComponent.hasPrefix("rollout-"),
                  fileURL.pathExtension == "jsonl",
                  let resourceValues = try? fileURL.resourceValues(
                    forKeys: [.contentModificationDateKey, .isRegularFileKey]
                  ),
                  resourceValues.isRegularFile == true else {
                continue
            }

            candidates.append(
                Candidate(
                    fileURL: fileURL,
                    modifiedAt: resourceValues.contentModificationDate ?? .distantPast
                )
            )
        }

        let sortedCandidates = candidates.sorted { lhs, rhs in
            if lhs.modifiedAt == rhs.modifiedAt {
                return lhs.fileURL.path.localizedStandardCompare(rhs.fileURL.path) == .orderedDescending
            }
            return lhs.modifiedAt > rhs.modifiedAt
        }

        var bestSnapshot: CodexUsageSnapshot?
        var bestCapturedAt: Date = .distantPast

        // Newest first. An event is written no later than its file's mtime, so
        // once the best capture is at least as new as the next file's mtime, no
        // older file can beat it.
        for candidate in sortedCandidates.prefix(maxFilesScanned) {
            if Task.isCancelled { break }
            if bestSnapshot != nil, candidate.modifiedAt <= bestCapturedAt {
                break
            }
            guard let snapshot = loadLatestSnapshot(from: candidate.fileURL, modifiedAt: candidate.modifiedAt) else {
                continue
            }
            let capturedAt = snapshot.capturedAt ?? candidate.modifiedAt
            if capturedAt > bestCapturedAt {
                bestSnapshot = snapshot
                bestCapturedAt = capturedAt
            }
        }

        return bestSnapshot
    }

    /// Reads the file backwards in chunks and returns the last rate-limit
    /// snapshot it holds. Only the tail is read in the common case.
    nonisolated static func loadLatestSnapshot(from fileURL: URL, modifiedAt: Date) -> CodexUsageSnapshot? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return nil
        }
        defer { try? handle.close() }

        guard let fileSize = try? handle.seekToEnd(), fileSize > 0 else {
            return nil
        }

        let scanFloor = fileSize > UInt64(maxBytesScannedPerFile)
            ? fileSize - UInt64(maxBytesScannedPerFile)
            : 0
        var position = fileSize
        // Bytes after `position` that do not yet form a complete line.
        var carry = Data()

        while position > scanFloor {
            let readStart = position > scanFloor + UInt64(tailChunkSize)
                ? position - UInt64(tailChunkSize)
                : scanFloor
            let length = Int(position - readStart)
            guard (try? handle.seek(toOffset: readStart)) != nil,
                  let chunk = try? handle.read(upToCount: length) else {
                return nil
            }
            position = readStart

            var buffer = chunk
            buffer.append(carry)

            // Lines fully inside `buffer`: everything after its first newline,
            // unless we have reached the start of the scanned region.
            let reachedStart = position == scanFloor && scanFloor == 0
            var lineEnd = buffer.endIndex
            var searchEnd = buffer.endIndex
            while let newline = buffer[buffer.startIndex..<searchEnd].lastIndex(of: 0x0A) {
                let line = buffer[buffer.index(after: newline)..<lineEnd]
                if let snapshot = snapshot(fromLineData: line, filePath: fileURL.path, fallbackTimestamp: modifiedAt) {
                    return snapshot
                }
                lineEnd = newline
                searchEnd = newline
            }
            let head = buffer[buffer.startIndex..<lineEnd]
            if reachedStart {
                return snapshot(fromLineData: head, filePath: fileURL.path, fallbackTimestamp: modifiedAt)
            }
            carry = Data(head)
        }

        return nil
    }

    private nonisolated static func snapshot(
        fromLineData line: Data,
        filePath: String,
        fallbackTimestamp: Date
    ) -> CodexUsageSnapshot? {
        // Cheap pre-filter: skip JSON decoding for lines that cannot match.
        guard !line.isEmpty,
              line.range(of: tokenCountMarker) != nil else {
            return nil
        }
        return snapshot(
            from: String(decoding: line, as: UTF8.self),
            filePath: filePath,
            fallbackTimestamp: fallbackTimestamp
        )
    }

    private nonisolated static let tokenCountMarker = Data("token_count".utf8)

    private nonisolated static func snapshot(from line: String, filePath: String, fallbackTimestamp: Date) -> CodexUsageSnapshot? {
        guard let object = jsonObject(for: line),
              object["type"] as? String == "event_msg" else {
            return nil
        }

        let payload = object["payload"] as? [String: Any] ?? [:]
        guard payload["type"] as? String == "token_count",
              let rateLimits = payload["rate_limits"] as? [String: Any] else {
            return nil
        }

        let windows = ["primary", "secondary"].compactMap { key in
            usageWindow(for: key, in: rateLimits)
        }
        guard !windows.isEmpty else {
            return nil
        }

        return CodexUsageSnapshot(
            sourceFilePath: filePath,
            capturedAt: timestamp(from: object["timestamp"]) ?? fallbackTimestamp,
            planType: string(from: rateLimits["plan_type"]),
            limitID: string(from: rateLimits["limit_id"]),
            windows: windows
        )
    }

    private nonisolated static func usageWindow(for key: String, in rateLimits: [String: Any]) -> CodexUsageWindow? {
        guard let payload = rateLimits[key] as? [String: Any],
              let usedPercentage = number(from: payload["used_percent"]),
              let windowMinutes = integer(from: payload["window_minutes"]) else {
            return nil
        }

        return CodexUsageWindow(
            key: key,
            label: windowLabel(forMinutes: windowMinutes),
            usedPercentage: usedPercentage,
            leftPercentage: max(0, 100 - usedPercentage),
            windowMinutes: windowMinutes,
            resetsAt: date(from: payload["resets_at"])
        )
    }

    private nonisolated static func windowLabel(forMinutes minutes: Int) -> String {
        let days = minutes / 1_440
        let remainingMinutesAfterDays = minutes % 1_440
        let hours = remainingMinutesAfterDays / 60
        let remainingMinutes = remainingMinutesAfterDays % 60

        if days > 0, hours == 0, remainingMinutes == 0 {
            return "\(days)d"
        }
        if days > 0, hours > 0 {
            return "\(days)d \(hours)h"
        }
        if hours > 0, remainingMinutes == 0 {
            return "\(hours)h"
        }
        if hours > 0 {
            return "\(hours)h \(remainingMinutes)m"
        }
        return "\(minutes)m"
    }

    private nonisolated static func jsonObject(for line: String) -> [String: Any]? {
        guard !line.isEmpty else {
            return nil
        }

        let data = Data(line.utf8)
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any] else {
            return nil
        }
        return dictionary
    }

    private nonisolated static func timestamp(from value: Any?) -> Date? {
        guard let string = value as? String else {
            return nil
        }

        return isoFormatter.date(from: string)
    }

    // ISO8601DateFormatter is thread-safe for parsing.
    private nonisolated(unsafe) static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private nonisolated static func number(from value: Any?) -> Double? {
        switch value {
        case let number as NSNumber:
            return number.doubleValue
        case let string as String:
            return Double(string)
        default:
            return nil
        }
    }

    private nonisolated static func integer(from value: Any?) -> Int? {
        switch value {
        case let number as NSNumber:
            return number.intValue
        case let string as String:
            return Int(string)
        default:
            return nil
        }
    }

    private nonisolated static func date(from value: Any?) -> Date? {
        switch value {
        case let number as NSNumber:
            return Date(timeIntervalSince1970: number.doubleValue)
        case let string as String:
            guard let seconds = Double(string) else {
                return nil
            }
            return Date(timeIntervalSince1970: seconds)
        default:
            return nil
        }
    }

    private nonisolated static func string(from value: Any?) -> String? {
        switch value {
        case let string as String:
            return string.isEmpty ? nil : string
        case let number as NSNumber:
            return number.stringValue
        default:
            return nil
        }
    }
}
