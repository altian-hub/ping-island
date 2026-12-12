import XCTest
@testable import Ping_Island

/// Guards against hook installs destroying user config:
/// - unreadable / unparseable files are never rewritten
/// - writes are atomic, change-only, and keep a one-time backup
/// - only Island's own nested hooks are removed from a matcher group
/// - remote installs no longer delete user hooks by command prefix
final class HookConfigSafetyTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("HookConfigSafetyTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory {
            _ = try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: directory.path
            )
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private let islandCommand = "/Users/test/.ping-island/bin/ping-island-bridge --source claude"

    private func addMarker(_ json: [String: Any]) -> [String: Any] {
        var updated = json
        updated["island"] = true
        return updated
    }

    private func backupURL(for url: URL) -> URL {
        URL(fileURLWithPath: url.path + HookInstaller.configurationBackupSuffix)
    }

    // MARK: - Finding 1: never overwrite a file we cannot read or parse

    func testInvalidJSONFileIsLeftUntouched() throws {
        let url = directory.appendingPathComponent("settings.json")
        let original = Data("{ \"permissions\": { \"allow\": [\"Bash\"] }, oops }".utf8)
        try original.write(to: url)

        let outcome = HookInstaller.updateConfigurationFile(at: url, transform: addMarker)

        XCTAssertEqual(outcome, .skippedInvalidJSON)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupURL(for: url).path))
    }

    func testUnreadableFileIsLeftUntouched() throws {
        let url = directory.appendingPathComponent("settings.json")
        let original = Data("{\"env\": {\"A\": \"1\"}}".utf8)
        try original.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        }

        let outcome = HookInstaller.updateConfigurationFile(at: url, transform: addMarker)

        XCTAssertEqual(outcome, .skippedUnreadable)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testWriteKeepsOneTimeBackupOfOriginalContent() throws {
        let url = directory.appendingPathComponent("settings.json")
        let original = Data("{\"permissions\": {\"allow\": [\"Bash\"]}}".utf8)
        try original.write(to: url)

        XCTAssertEqual(HookInstaller.updateConfigurationFile(at: url, transform: addMarker), .written)

        let written = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        )
        XCTAssertEqual(written["island"] as? Bool, true)
        XCTAssertNotNil(written["permissions"])
        XCTAssertEqual(try Data(contentsOf: backupURL(for: url)), original)

        // A second change must not replace the first backup.
        let outcome = HookInstaller.updateConfigurationFile(at: url) { json in
            var updated = json
            updated["second"] = 2
            return updated
        }
        XCTAssertEqual(outcome, .written)
        XCTAssertEqual(try Data(contentsOf: backupURL(for: url)), original)

        // No temp files are left behind.
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.contains("ping-island-tmp") }
        XCTAssertEqual(leftovers, [])
    }

    func testUnchangedContentIsNotRewritten() throws {
        let url = directory.appendingPathComponent("settings.json")
        // Unusual formatting: a rewrite would change these bytes.
        let original = Data("{\"island\":true,   \"b\":[1,2]}".utf8)
        try original.write(to: url)

        let outcome = HookInstaller.updateConfigurationFile(at: url, transform: addMarker)

        XCTAssertEqual(outcome, .unchanged)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupURL(for: url).path))
    }

    func testMissingFileIsCreatedWithoutBackup() throws {
        let url = directory.appendingPathComponent("nested/settings.json")

        XCTAssertEqual(HookInstaller.updateConfigurationFile(at: url, transform: addMarker), .written)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupURL(for: url).path))
    }

    func testMissingFileIsNotCreatedWhenCreateIfMissingIsFalse() {
        let url = directory.appendingPathComponent("settings.json")

        let outcome = HookInstaller.updateConfigurationFile(at: url, createIfMissing: false, transform: addMarker)

        XCTAssertEqual(outcome, .unchanged)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testSymlinkedConfigIsUpdatedThroughTheLink() throws {
        let target = directory.appendingPathComponent("dotfiles-settings.json")
        try Data("{\"env\": {}}".utf8).write(to: target)
        let link = directory.appendingPathComponent("settings.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        XCTAssertEqual(HookInstaller.updateConfigurationFile(at: link, transform: addMarker), .written)

        let attributes = try FileManager.default.attributesOfItem(atPath: link.path)
        XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeSymbolicLink)
        let written = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: target)) as? [String: Any]
        )
        XCTAssertEqual(written["island"] as? Bool, true)
    }

    func testParseClassifiesBlankValidAndInvalidContent() {
        XCTAssertFalse(HookInstaller.isUnmodifiableConfiguration(nil))
        XCTAssertFalse(HookInstaller.isUnmodifiableConfiguration(Data()))
        XCTAssertFalse(HookInstaller.isUnmodifiableConfiguration(Data(" \n\t".utf8)))
        XCTAssertFalse(HookInstaller.isUnmodifiableConfiguration(Data("{\"a\": 1, // c\n}".utf8)))
        XCTAssertTrue(HookInstaller.isUnmodifiableConfiguration(Data("{\"a\": ".utf8)))
        XCTAssertTrue(HookInstaller.isUnmodifiableConfiguration(Data("[1, 2]".utf8)))
    }

    func testUpdatedConfigurationDataReturnsInvalidInputUnchanged() throws {
        let profile = try XCTUnwrap(ClientProfileRegistry.managedHookProfile(id: "claude-hooks"))
        let invalid = Data("{ \"permissions\": ".utf8)

        let data = HookInstaller.updatedConfigurationData(
            existingData: invalid,
            profile: profile,
            customCommand: islandCommand,
            installing: true
        )
        XCTAssertEqual(data, invalid)

        let activation = HookInstaller.updatedInternalHookConfigurationData(
            existingData: invalid,
            entryName: "ping-island-openclaw",
            installing: true
        )
        XCTAssertEqual(activation, invalid)
    }

    func testConfigurationEquivalenceIgnoresFormatting() {
        let compact = Data("{\"a\":1,\"b\":{\"c\":true}}".utf8)
        let pretty = Data("{\n  \"b\" : { \"c\" : true },\n  \"a\" : 1\n}".utf8)
        XCTAssertTrue(HookInstaller.configurationContentsEquivalent(compact, pretty))
        XCTAssertFalse(HookInstaller.configurationContentsEquivalent(compact, Data("{\"a\":2}".utf8)))
        XCTAssertFalse(HookInstaller.configurationContentsEquivalent(nil, compact))
    }

    // MARK: - Finding 2: only Island's nested hooks leave a matcher group

    func testRemovingIslandEntriesKeepsUserHooksInSharedGroup() throws {
        let entries: [[String: Any]] = [
            [
                "matcher": "Bash",
                "hooks": [
                    ["type": "command", "command": "/usr/local/bin/user-audit.sh"],
                    ["type": "command", "command": islandCommand]
                ]
            ],
            [
                "matcher": "*",
                "hooks": [
                    ["type": "command", "command": islandCommand]
                ]
            ],
            [
                "hooks": [
                    ["type": "command", "command": "/usr/bin/echo keep"]
                ]
            ]
        ]

        let filtered = HookInstaller.removingIslandManagedHookEntries(entries)

        XCTAssertEqual(filtered.count, 2)
        let shared = try XCTUnwrap(filtered.first)
        XCTAssertEqual(shared["matcher"] as? String, "Bash")
        let sharedCommands = (shared["hooks"] as? [[String: Any]])?.compactMap { $0["command"] as? String }
        XCTAssertEqual(sharedCommands, ["/usr/local/bin/user-audit.sh"])
        let untouchedCommands = (filtered[1]["hooks"] as? [[String: Any]])?.compactMap { $0["command"] as? String }
        XCTAssertEqual(untouchedCommands, ["/usr/bin/echo keep"])
    }

    func testRemovingIslandEntriesHandlesFlatCopilotEntries() {
        let entries: [[String: Any]] = [
            ["type": "command", "bash": islandCommand + " --event preToolUse"],
            ["type": "command", "bash": "/usr/bin/echo user"]
        ]

        let filtered = HookInstaller.removingIslandManagedHookEntries(entries)

        XCTAssertEqual(filtered.count, 1)
        XCTAssertEqual(filtered.first?["bash"] as? String, "/usr/bin/echo user")
    }

    func testUninstallKeepsUserHookThatSharedAGroupWithIsland() throws {
        let existingJSON = """
        {
          "permissions": { "allow": ["Bash(ls:*)"] },
          "hooks": {
            "PreToolUse": [
              {
                "matcher": "*",
                "hooks": [
                  { "type": "command", "command": "/Users/me/bin/guard.sh" },
                  { "type": "command", "command": "\(islandCommand)" }
                ]
              }
            ],
            "Stop": [
              { "hooks": [ { "type": "command", "command": "\(islandCommand)" } ] }
            ]
          }
        }
        """
        let profile = try XCTUnwrap(ClientProfileRegistry.managedHookProfile(id: "claude-hooks"))

        let data = HookInstaller.updatedConfigurationData(
            existingData: Data(existingJSON.utf8),
            profile: profile,
            customCommand: "",
            installing: false
        )

        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNotNil(object["permissions"])
        let hooks = try XCTUnwrap(object["hooks"] as? [String: Any])
        XCTAssertNil(hooks["Stop"])
        let preToolUse = try XCTUnwrap(hooks["PreToolUse"] as? [[String: Any]])
        XCTAssertEqual(preToolUse.count, 1)
        let commands = (preToolUse[0]["hooks"] as? [[String: Any]])?.compactMap { $0["command"] as? String }
        XCTAssertEqual(commands, ["/Users/me/bin/guard.sh"])
    }

    func testReinstallIsIdempotentWithSharedGroup() throws {
        let profile = try XCTUnwrap(ClientProfileRegistry.managedHookProfile(id: "claude-hooks"))
        let existingJSON = """
        {
          "hooks": {
            "PreToolUse": [
              {
                "matcher": "*",
                "hooks": [
                  { "type": "command", "command": "/Users/me/bin/guard.sh" },
                  { "type": "command", "command": "\(islandCommand)" }
                ]
              }
            ]
          }
        }
        """

        let first = HookInstaller.updatedConfigurationData(
            existingData: Data(existingJSON.utf8),
            profile: profile,
            customCommand: islandCommand,
            installing: true
        )
        let second = HookInstaller.updatedConfigurationData(
            existingData: first,
            profile: profile,
            customCommand: islandCommand,
            installing: true
        )

        XCTAssertTrue(HookInstaller.configurationContentsEquivalent(first, second))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: second) as? [String: Any])
        let hooks = try XCTUnwrap(object["hooks"] as? [String: Any])
        let commands = (hooks["PreToolUse"] as? [[String: Any]] ?? [])
            .compactMap { $0["hooks"] as? [[String: Any]] }
            .flatMap { $0 }
            .compactMap { $0["command"] as? String }
        XCTAssertTrue(commands.contains("/Users/me/bin/guard.sh"))
    }

    // MARK: - Finding 3: remote install keeps the user's /Users/ hooks

    func testRemoteStyleInstallKeepsUserHooksUnderUsers() throws {
        let profile = try XCTUnwrap(ClientProfileRegistry.managedHookProfile(id: "claude-hooks"))
        let existingJSON = """
        {
          "hooks": {
            "UserPromptSubmit": [
              { "hooks": [ { "type": "command", "command": "/Users/me/.claude/hooks/notify.sh" } ] },
              { "hooks": [ { "type": "command", "command": "ISLAND_SOCKET_PATH='/Users/me/.ping-island/run/agent-hook.sock' '/Users/me/.ping-island/bin/ping-island-bridge' --source claude" } ] }
            ]
          }
        }
        """
        let remoteCommand = HookInstaller.managedBridgeCommand(
            source: profile.bridgeSource,
            extraArguments: profile.bridgeExtraArguments,
            launcherPath: "/Users/me/.ping-island/bin/ping-island-bridge",
            socketPath: "/Users/me/.ping-island/run/agent-hook.sock"
        )

        // Same call shape RemoteConnectorManager now uses: no prefix removal.
        let data = HookInstaller.updatedConfigurationData(
            existingData: Data(existingJSON.utf8),
            profile: profile,
            customCommand: remoteCommand,
            installing: true
        )

        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let hooks = try XCTUnwrap(object["hooks"] as? [String: Any])
        let commands = (hooks["UserPromptSubmit"] as? [[String: Any]] ?? [])
            .compactMap { $0["hooks"] as? [[String: Any]] }
            .flatMap { $0 }
            .compactMap { $0["command"] as? String }

        XCTAssertTrue(commands.contains("/Users/me/.claude/hooks/notify.sh"))
        XCTAssertEqual(commands.filter { $0.contains("ping-island-bridge") }.count, 1)
        XCTAssertTrue(commands.contains(remoteCommand))
    }

    // MARK: - Remote helpers (findings 4 and 6)

    func testRemoteReplaceFileCommandStagesBacksUpAndMoves() {
        let command = RemoteConnectorManager.remoteReplaceFileCommand(
            stagedPath: "/home/u/.claude/settings.json.ping-island-tmp-1",
            destinationPath: "/home/u/.claude/settings.json"
        )

        XCTAssertTrue(command.contains("staged='/home/u/.claude/settings.json.ping-island-tmp-1'"))
        XCTAssertTrue(command.contains("dest='/home/u/.claude/settings.json'"))
        XCTAssertTrue(command.contains("[ ! -e \"$dest.ping-island.bak\" ]"))
        XCTAssertTrue(command.contains("cp -p \"$dest\" \"$dest.ping-island.bak\""))
        XCTAssertTrue(command.contains("mv -f \"$staged\" \"$dest\""))
    }

    func testOnlySSHAuthenticationErrorsCountAsAuthFailures() {
        XCTAssertTrue(RemoteConnectorManager.isAuthenticationFailure(
            errorDescription: "me@host: Permission denied (publickey,password)."
        ))
        XCTAssertTrue(RemoteConnectorManager.isAuthenticationFailure(
            errorDescription: "Permission denied, please try again."
        ))
        XCTAssertFalse(RemoteConnectorManager.isAuthenticationFailure(
            errorDescription: "ssh: connect to host h port 22: Connection timed out"
        ))
        XCTAssertFalse(RemoteConnectorManager.isAuthenticationFailure(
            errorDescription: "scp: /home/u/.claude/settings.json: Permission denied"
        ))
        XCTAssertFalse(RemoteConnectorManager.isAuthenticationFailure(
            errorDescription: "Remote config /home/u/.claude/settings.json is not valid JSON."
        ))
    }
}
