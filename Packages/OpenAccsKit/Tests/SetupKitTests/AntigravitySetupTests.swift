import Foundation
import Testing
@testable import SetupKit

@Suite struct AntigravitySetupTests {
    @Test func sharesUserSetupPreservesLocalPolicyAndUndoes() throws {
        let home = try SetupHome()
        try home.write(".gemini/config/mcp_config.json", "")
        try home.write(".gemini/config/skills.json", #"{"entries":[{"path":"/team"}],"exclude":["private"]}"#)
        try home.write(".claude/CLAUDE.md", "Shared instructions")
        try home.write(".gemini/GEMINI.md", "Old Google instructions")
        try home.write(".agents/skills/test/SKILL.md", "---\nname: test\ndescription: Example\n---")
        try home.write(".claude.json", #"{"mcpServers":{"docs":{"type":"http","url":"https://example.org/mcp"}}}"#)
        try home.write(".codex/config.toml", """
        [mcp_servers.local]
        command = "my-mcp"
        disabled_tools = ["delete"]
        [mcp_servers.local.env]
        TEST_API_KEY = "example-private-value"
        [mcp_servers.stopped]
        command = "stopped"
        enabled = false
        """)
        let ctx = home.context()
        let report = try #require(OneSetup.scan(ctx).first { $0.area.rawValue == "antigravity" })
        let applier = SetupApplier(context: ctx)
        let applied = applier.apply(report.changes)
        #expect(applied.skipped.isEmpty)
        let mcp = try #require(home.read(".gemini/config/mcp_config.json"))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(mcp.utf8)) as? [String: [String: [String: Any]]])
        let servers = try #require(object["mcpServers"])
        #expect(servers["docs"]?["serverUrl"] as? String == "https://example.org/mcp")
        #expect(servers["local"]?["disabledTools"] as? [String] == ["delete"])
        #expect(servers["stopped"]?["disabled"] as? Bool == true)
        #expect(!mcp.contains("example-private-value"))
        #expect(home.read(".gemini/GEMINI.md") == "Old Google instructions")
        #expect(home.read(".gemini/config/rules/openaccs.md")?.contains("@[CLAUDE.md](~/.claude/CLAUDE.md)") == true)
        #expect(home.read(".gemini/config/skills.json")?.contains("/team") == true)
        #expect(home.read(".gemini/config/skills.json")?.contains(home.path(".agents/skills")) == true)
        #expect(OneSetup.scan(ctx).first { $0.area.rawValue == "antigravity" }?.changes.isEmpty == true)
        for entry in applied.applied.reversed() { try applier.undo(entry.id) }
        #expect(home.read(".gemini/config/mcp_config.json") == "")
        #expect(home.read(".gemini/GEMINI.md") == "Old Google instructions")
    }

    @Test func preservesExistingGoogleServersAndMalformedFiles() throws {
        let home = try SetupHome()
        let existing = #"{"mcpServers":{"x":{"serverUrl":"https://other.example","disabled":true}},"keep":true}"#
        try home.write(".gemini/config/mcp_config.json", existing)
        try home.write(".claude.json", #"{"mcpServers":{"x":{"type":"http","url":"https://example.org"}}}"#)
        let ctx = home.context()
        let first = try #require(OneSetup.scan(ctx).first { $0.area.rawValue == "antigravity" })
        #expect(!first.changes.contains { $0.id == "antigravity.mcp" })
        #expect(!first.attention.isEmpty)
        try home.write(".gemini/config/mcp_config.json", "{bad")
        let bad = try #require(OneSetup.scan(ctx).first { $0.area.rawValue == "antigravity" })
        #expect(!bad.changes.contains { $0.id == "antigravity.mcp" })
        #expect(bad.attention.contains { $0.level == .broken })
    }

    @Test func maintainsNamespacedPluginSkillsAndDisablesRemovedPlugins() throws {
        let home = try SetupHome()
        try home.write(".gemini/config/plugins.json", #"{"entries":[{"path":"/native/plugins"}]}"#)
        let root = ".codex/plugins/cache/team/acme/2.0"
        try home.write(root + "/.codex-plugin/plugin.json", #"{"name":"acme","skills":"./skills"}"#)
        try home.write(root + "/skills/review/SKILL.md", "---\nname: review\ndescription: Review work\n---")
        try home.write(root + "/.mcp.json", #"{"mcpServers":{"guest":{"url":"https://example.org/mcp","oauth":{"client_secret":"host-only"}}}}"#)
        try home.write(".codex/config.toml", "[plugins.'acme@team']\nenabled = true")
        let context = home.context(), applier = SetupApplier(context: context)
        let first = try #require(AntigravitySetup.scan(context))
        #expect(applier.apply(first.changes).skipped.isEmpty)
        let base = context.paths.appSupport.appending(path: "Antigravity")
        let skill = base.appending(path: "Plugins/acme/skills/review")
        #expect(FileState.of(skill) == .link(target: home.path(root + "/skills/review")))
        #expect(home.read(".gemini/config/plugins.json")?.contains("/native/plugins") == true)
        #expect(home.read(".gemini/config/mcp_config.json")?.contains("host-only") == false)
        #expect(AntigravitySetup.scan(context)?.changes.isEmpty == true)
        try home.write(".codex/config.toml", "[plugins.'acme@team']\nenabled = false")
        let second = try #require(AntigravitySetup.scan(context))
        #expect(applier.apply(second.changes).skipped.isEmpty)
        #expect(AntigravitySetup.read(base.appending(path: "skill-plugins.json"))?["entries"] as? [[String: String]] == [])
        #expect(home.read(".gemini/config/mcp_config.json")?.contains("guest") == false)
    }

    @Test func updatesOnlyItsOwnUnmodifiedServersAndKeepsHostCredentialsOutOfTheConfig() throws {
        let home = try SetupHome()
        try home.write(".gemini/config/mcp_config.json", "")
        try home.write(".claude.json", #"{"mcpServers":{"protected":{"url":"https://example.org/mcp","headers":{"Authorization":"Bearer literal-secret"}}}}"#)
        try home.write(".codex/config.toml", "[mcp_servers.service]\ncommand='example'")
        let context = home.context(), applier = SetupApplier(context: context)
        #expect(applier.apply(try #require(AntigravitySetup.scan(context)).changes).skipped.isEmpty)
        let raw = try #require(home.read(".gemini/config/mcp_config.json"))
        #expect(!raw.contains("literal-secret"))
        try home.write(".codex/config.toml", "[mcp_servers.service]\ncommand='example'\ndisabled_tools=['write']")
        #expect(applier.apply(try #require(AntigravitySetup.scan(context)).changes).skipped.isEmpty)
        #expect(home.read(".gemini/config/mcp_config.json")?.contains("disabledTools") == true)
        var config = try #require(AntigravitySetup.read(context.url(".gemini/config/mcp_config.json")))
        var servers = try #require(config["mcpServers"] as? [String: [String: Any]])
        servers["service"] = ["serverUrl": "https://mine.example"]
        config["mcpServers"] = servers
        try home.write(".gemini/config/mcp_config.json", MCPSetup.json(config))
        try home.write(".codex/config.toml", "")
        #expect(applier.apply(try #require(AntigravitySetup.scan(context)).changes).skipped.isEmpty)
        #expect(home.read(".gemini/config/mcp_config.json")?.contains("mine.example") == true)
    }

    @Test func accountPluginsUseTheEnabledVersionAndRemainAvailableWhenCodexIsOffline() throws {
        let home = try SetupHome()
        try home.write(".gemini/config/mcp_config.json", "")
        let root = ".codex/plugins/cache/openai-curated-remote/design"
        try home.write(".codex/config.toml", "[plugins.'zeta@local']\nenabled=true")
        try home.write(".codex/plugins/cache/local/zeta/1/.codex-plugin/plugin.json", #"{"name":"zeta"}"#)
        try home.write(".codex/plugins/cache/local/zeta/1/skills/check/SKILL.md", "Check")
        for version in ["1.0", "2.0"] {
            try home.write(root + "/" + version + "/.codex-plugin/plugin.json", #"{"name":"design"}"#)
            try home.write(root + "/" + version + "/skills/draw/SKILL.md", "---\nname: draw\ndescription: Draw\n---")
        }
        var context = home.context()
        context.run = { argv in
            guard argv == ["codex", "plugin", "list", "--marketplace", "openai-curated-remote", "--json"] else { return nil }
            return (0, #"{"installed":[{"pluginId":"design@openai-curated-remote","marketplaceName":"openai-curated-remote","version":"1.0","enabled":true}]}"#)
        }
        let applier = SetupApplier(context: context)
        #expect(applier.apply(try #require(AntigravitySetup.scan(context)).changes).skipped.isEmpty)
        let link = context.paths.appSupport.appending(path: "Antigravity/Plugins/design/skills/draw")
        #expect(FileState.of(link) == .link(target: home.path(root + "/1.0/skills/draw")))
        context.run = { _ in nil }
        let offline = try #require(AntigravitySetup.scan(context))
        #expect(offline.changes.isEmpty)
        #expect(offline.attention.contains { $0.id == "antigravity.remote-plugins" })
    }

    @Test func pluginWorkingDirectoryStartsAtTheInstalledVersion() {
        let package = URL(filePath: "/cache/plugin/1.0", directoryHint: .notDirectory)
        #expect(AntigravityLauncher.workingDirectory(".", base: package).path == "/cache/plugin/1.0")
        #expect(AntigravityLauncher.workingDirectory("bin", base: package).path == "/cache/plugin/1.0/bin")
        #expect(AntigravityLauncher.workingDirectory("/tmp", base: package).path == "/tmp")
    }

    @Test func expandsOnlyNamedVariablesAndRejectsMissingKeys() throws {
        let input = #"Bearer ${TOKEN} / ${NAME}"#
        #expect(try AntigravityLauncher.resolving(input) { ["TOKEN": "abc", "NAME": "test"][$0] } == "Bearer abc / test")
        #expect(throws: AntigravityLauncher.Failure.self) { try AntigravityLauncher.resolving(input) { _ in nil } }
    }
}
