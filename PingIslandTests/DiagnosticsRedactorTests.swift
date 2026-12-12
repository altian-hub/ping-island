import Foundation
import XCTest
@testable import Ping_Island

final class DiagnosticsRedactorTests: XCTestCase {
    private func redactedJSON(_ text: String) throws -> [String: Any] {
        let data = DiagnosticsRedactor.redact(Data(text.utf8), format: .json)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testClaudeSettingsRedactsEnvAndTokensButKeepsHooks() throws {
        let json = try redactedJSON("""
        {
          "env": {"ANTHROPIC_API_KEY": "sk-ant-abcdefghijklmnop", "DEBUG": "1"},
          "apiKeyHelper": "/usr/local/bin/get-key",
          "model": "opus",
          "hooks": {
            "PreToolUse": [
              {"matcher": "*", "hooks": [{"type": "command", "command": "/Applications/Ping Island.app/Contents/Helpers/PingIslandBridge --source claude"}]}
            ]
          },
          "mcpServers": {
            "github": {
              "command": "npx",
              "args": ["server", "--token=ghp_abcdefghijklmnopqrstuvwxyz", "--verbose"],
              "headers": {"Authorization": "Bearer abcdefghijklmnop"},
              "env": {"GITHUB_TOKEN": "ghp_abcdefghijklmnopqrstuvwxyz"}
            }
          }
        }
        """)

        let env = try XCTUnwrap(json["env"] as? [String: Any])
        XCTAssertEqual(env["ANTHROPIC_API_KEY"] as? String, DiagnosticsRedactor.placeholder)
        XCTAssertEqual(env["DEBUG"] as? String, DiagnosticsRedactor.placeholder)
        XCTAssertEqual(json["apiKeyHelper"] as? String, DiagnosticsRedactor.placeholder)
        XCTAssertEqual(json["model"] as? String, "opus")

        let hooks = try XCTUnwrap(json["hooks"] as? [String: Any])
        let preToolUse = try XCTUnwrap(hooks["PreToolUse"] as? [[String: Any]])
        let command = try XCTUnwrap((preToolUse.first?["hooks"] as? [[String: Any]])?.first?["command"] as? String)
        XCTAssertTrue(command.contains("PingIslandBridge --source claude"))

        let github = try XCTUnwrap((json["mcpServers"] as? [String: Any])?["github"] as? [String: Any])
        XCTAssertEqual(github["command"] as? String, "npx")
        let args = try XCTUnwrap(github["args"] as? [String])
        XCTAssertEqual(args[0], "server")
        XCTAssertFalse(args[1].contains("ghp_"))
        XCTAssertEqual(args[2], "--verbose")
        let headers = try XCTUnwrap(github["headers"] as? [String: Any])
        XCTAssertEqual(headers["Authorization"] as? String, DiagnosticsRedactor.placeholder)
        let serverEnv = try XCTUnwrap(github["env"] as? [String: Any])
        XCTAssertEqual(serverEnv["GITHUB_TOKEN"] as? String, DiagnosticsRedactor.placeholder)

        let raw = String(decoding: DiagnosticsRedactor.redact(Data("""
        {"env": {"K": "sk-ant-abcdefghijklmnop"}, "args": ["ghp_abcdefghijklmnopqrstuvwxyz"]}
        """.utf8), format: .json), as: UTF8.self)
        XCTAssertFalse(raw.contains("sk-ant-"))
        XCTAssertFalse(raw.contains("ghp_"))
    }

    func testCodexConfigTomlRedactsSecretsButKeepsStructure() {
        let toml = """
        model = "gpt-5"
        approval_policy = "on-request"

        [mcp_servers.github]
        command = "npx"
        args = ["server", "--api-key=abcdef123456"]
        bearer_token_env_var = "GITHUB_PAT"

        [mcp_servers.github.env]
        GITHUB_TOKEN = "ghp_abcdefghijklmnopqrstuvwxyz"
        PLAIN = "value"

        [mcp_servers.other]
        env = { OPENAI_API_KEY = "sk-abcdefghijklmnop" }
        url = "https://example.com"
        http_headers = { Authorization = "Bearer abcdefghijklmnop" }

        [model_providers.azure]
        api_key = "secret-value"
        """

        let output = String(decoding: DiagnosticsRedactor.redact(Data(toml.utf8), format: .toml), as: UTF8.self)

        XCTAssertTrue(output.contains(#"model = "gpt-5""#))
        XCTAssertTrue(output.contains(#"approval_policy = "on-request""#))
        XCTAssertTrue(output.contains("[mcp_servers.github.env]"))
        XCTAssertTrue(output.contains(#"command = "npx""#))
        XCTAssertTrue(output.contains(#"url = "https://example.com""#))
        XCTAssertFalse(output.contains("ghp_"))
        XCTAssertFalse(output.contains("sk-abcdefghijklmnop"))
        XCTAssertFalse(output.contains("abcdef123456"))
        XCTAssertFalse(output.contains("Bearer abcdefghijklmnop"))
        XCTAssertFalse(output.contains("secret-value"))
        XCTAssertFalse(output.contains(#""value""#))
        XCTAssertFalse(output.contains("GITHUB_PAT"))
    }

    func testSensitiveKeyClassification() {
        XCTAssertTrue(DiagnosticsRedactor.isSensitiveKey("api_key"))
        XCTAssertTrue(DiagnosticsRedactor.isSensitiveKey("OPENAI_API_KEY"))
        XCTAssertTrue(DiagnosticsRedactor.isSensitiveKey("Authorization"))
        XCTAssertTrue(DiagnosticsRedactor.isSensitiveKey("clientSecret"))
        XCTAssertTrue(DiagnosticsRedactor.isSensitiveKey("password"))
        XCTAssertTrue(DiagnosticsRedactor.isSensitiveKey("accessToken"))
        XCTAssertFalse(DiagnosticsRedactor.isSensitiveKey("keybindings"))
        XCTAssertFalse(DiagnosticsRedactor.isSensitiveKey("hooks"))
        XCTAssertFalse(DiagnosticsRedactor.isSensitiveKey("model"))
        XCTAssertFalse(DiagnosticsRedactor.isSensitiveKey("matcher"))
    }

    func testInvalidJSONFallsBackToLineScrubber() {
        let output = String(
            decoding: DiagnosticsRedactor.redact(Data(#"{ "token": "abc123xyz", broken"#.utf8), format: .json),
            as: UTF8.self
        )
        XCTAssertFalse(output.contains("abc123xyz"))
    }
}
