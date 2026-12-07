import Foundation
import OpenAccsCore
import Testing
@testable import ClaudeKit

@Suite struct ClaudeMCPLoginTests {
    /// The real CLI requires a terminal on both streams, even when the browser returns automatically.
    private func cli(_ home: TempHome, before: String, after: String = "✔ Connected",
                     scope: String = "User config", host: String = "mcp.stripe.com", wait: Bool = false) throws -> ClaudeCodeCLI {
        let file = try home.write(".local/bin/claude", """
        #!/bin/sh
        set -eu
        test -z "${CLAUDE_CONFIG_DIR+x}"
        case "$*" in
          "--setting-sources user mcp get -- stripe")
            echo "stripe:"
            echo "  Scope: \(scope) (available in all your projects)"
            if test -e '\(home.url.path)/login'; then
              echo "  Status: \(after)"
            else
              echo "  Status: \(before)"
            fi
            echo "  Type: http"
            echo "  URL: https://\(host)"
            ;;
          "--setting-sources user mcp login -- stripe")
            test -t 0 && test -t 1 || exit 7
            echo "https://example.org/authorize?state=private"
            echo $$ > '\(home.url.path)/login'
            \(wait ? "exec /bin/sleep 15" : "")
            ;;
          *) exit 2 ;;
        esac
        """)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return ClaudeCodeCLI(paths: home.paths)
    }

    @Test func onlyStartsLoginWhenNeededAndChecksAgain() async throws {
        let home = try TempHome()
        let client = try cli(home, before: "! Needs authentication")
        try await client.connectMCP("stripe", host: "mcp.stripe.com")
        #expect(home.exists("login"))
        let connected = try TempHome()
        try await cli(connected, before: "✔ Connected").connectMCP("stripe", host: "mcp.stripe.com")
        #expect(!connected.exists("login"))
    }

    @Test func loginExitZeroAloneDoesNotProveAConnection() async throws {
        let home = try TempHome()
        let client = try cli(home, before: "! Needs authentication", after: "! Needs authentication")
        await #expect(throws: UsageError.self) { try await client.connectMCP("stripe", host: "mcp.stripe.com") }
        #expect(home.exists("login"))
    }

    @Test func cancellingStopsTheWaitingLogin() async throws {
        let home = try TempHome()
        let client = try cli(home, before: "! Needs authentication", wait: true)
        let job = Task { try await client.connectMCP("stripe", host: "mcp.stripe.com") }
        for _ in 0..<100 {
            if home.exists("login") { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        job.cancel()
        await #expect(throws: CancellationError.self) { try await job.value }
        let pid = try String(contentsOf: home.url.appending(path: "login"), encoding: .utf8)
        let child = try #require(Int32(pid.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(kill(child, 0) == -1 && errno == ESRCH)
    }

    @Test func neverReauthorizesAChangedTargetOrAnUncertainStatus() async throws {
        for (status, scope, host) in [("✗ Failed to connect", "User config", "mcp.stripe.com"),
                                     ("! Needs authentication", "Project config", "mcp.stripe.com"),
                                     ("! Needs authentication", "User config", "other.example.org")] {
            let home = try TempHome()
            let client = try cli(home, before: status, scope: scope, host: host)
            await #expect(throws: UsageError.self) { try await client.connectMCP("stripe", host: "mcp.stripe.com") }
            #expect(!home.exists("login"))
        }
    }
}
