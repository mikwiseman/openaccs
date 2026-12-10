import Foundation
import OpenAccsCore

enum AntigravityMCP {
    typealias Object = AntigravitySetup.Object

    struct Server {
        let name: String
        var config: Object
        var policy: Object
        var claude: Bool
        var codex: Bool
        var plugin: AntigravitySources.Plugin?
        var issue: String?

        var disabled: Bool { policy["disabled"] as? Bool == true }
        var policyID: String { Digest.sha256(Data(MCPSetup.json(policy).utf8)) }
        var remote: String? { config["url"] as? String }
        var usesLauncher: Bool {
            if remote == nil { return true }
            return ["headers", "headersHelper", "http_headers", "env_http_headers", "http_headers_helper", "bearer_token_env_var"]
                .contains { config[$0] != nil } || config["type"] as? String == "sse"
        }

        func native(_ context: SetupContext) -> Object {
            var entry = policy
            if let remote, !usesLauncher {
                entry["serverUrl"] = remote
            } else {
                // The original process arguments, env and header helpers stay in the source configuration.
                let executable = Bundle.main.executableURL?.resolvingSymlinksInPath()
                if let executable, executable.path.hasSuffix("/Contents/MacOS/OpenAccs") {
                    entry["command"] = executable.path
                    entry["args"] = ["cli", "antigravity-mcp", name, policyID]
                } else {
                    entry["command"] = context.url(".local/bin/openaccs").path
                    entry["args"] = ["antigravity-mcp", name, policyID]
                }
            }
            return entry
        }
    }

    static func inventory(_ source: AntigravitySources, plugins: [AntigravitySources.Plugin]) -> [String: Server] {
        let codexServers = source.codex.mcpServers
        var names = Set(source.claude.servers.keys).union(codexServers.keys)
        var bundled: [String: (AntigravitySources.Plugin, Object)] = [:]
        for plugin in plugins {
            for (name, config) in plugin.servers where bundled[name] == nil {
                names.insert(name)
                bundled[name] = (plugin, config)
            }
        }
        var result: [String: Server] = [:]
        for name in names {
            let claude = source.claude.servers[name] as? Object
            let codex = codexServers[name]?.table?.mapValues(\.jsonValue)
            let plugin = bundled[name]
            guard var config = codex ?? claude ?? plugin?.1 else { continue }
            // Prefer explicit header references to a plain URL on the same service, while retaining Codex policy.
            if let claude, let url = config["url"] as? String, let other = claude["url"] as? String,
               URL(string: url)?.host == URL(string: other)?.host,
               claude["headers"] != nil, codex?["bearer_token_env_var"] == nil,
               codex?["http_headers"] == nil, codex?["env_http_headers"] == nil, codex?["http_headers_helper"] == nil {
                config = claude
            }
            let origin = codex == nil && claude == nil ? plugin?.0 : nil
            let settings = codex ?? config
            var policy: Object = [:], issue: String?
            if settings["enabled"] as? Bool == false || config["disabled"] as? Bool == true { policy["disabled"] = true }
            var denied = Set(settings["disabled_tools"] as? [String] ?? [])
            if let allowed = settings["enabled_tools"] as? [String] {
                if allowed.isEmpty { policy["disabled"] = true } else { policy["enabledTools"] = allowed.sorted() }
            }
            for (tool, value) in settings["tools"] as? [String: Object] ?? [:] {
                if let mode = value["approval_mode"] as? String, mode != "approve" { denied.insert(tool) }
            }
            if !denied.isEmpty { policy["disabledTools"] = denied.sorted() }
            if let timeout = settings["tool_timeout_sec"] as? NSNumber { policy["timeoutSeconds"] = Int(ceil(timeout.doubleValue)) }
            else if let ms = config["timeout"] as? NSNumber { policy["timeoutSeconds"] = Int(ceil(ms.doubleValue / 1000)) }
            if settings["default_tools_approval_mode"] as? String == "deny" { policy["disabled"] = true }
            let command = config["command"] as? String
            let url = (config["url"] as? String).flatMap { URLComponents(string: $0) }
            if command == nil && (url?.host == nil || !["http","https"].contains(url?.scheme ?? "")) {
                issue = "Unsupported transport"
            } else if let type = config["type"] as? String, !["stdio", "http", "streamable-http", "sse"].contains(type) {
                issue = "Unsupported transport"
            } else if let endpoint = config["url"] as? String, MCPSetup.holdsKey(url: endpoint) {
                issue = "The endpoint includes credentials"
            } else if origin?.root.path.contains("/openai-bundled/") == true
                        || command?.contains("/Contents/Resources/cua_node/") == true
                        || (origin != nil && (config["args"] as? [String])?.contains(where: { $0.contains("CLAUDE_PLUGIN_ROOT") }) == true
                            && origin?.name == "telegram") {
                issue = "Requires its original app session"
            } else if (config["oauth"] != nil && origin == nil) || config["auth"] != nil || config["oauth_resource"] != nil {
                issue = "Requires an Antigravity OAuth client"
            } else if settings["omit_tools_from"] != nil || config["toolPermissions"] != nil ||
                        (settings["default_tools_approval_mode"] as? String).map({ !["approve","deny"].contains($0) }) == true {
                issue = "Has permissions specific to its original app"
            }
            result[name] = Server(name: name, config: config, policy: policy, claude: claude != nil || origin?.codex == false,
                codex: codex != nil || origin?.codex == true, plugin: origin, issue: issue)
        }
        return result
    }

    static func scan(_ source: AntigravitySources, plugins: [AntigravitySources.Plugin], complete: Bool, context: SetupContext, report: inout AreaReport) -> Int {
        let file = context.url(".gemini/config/mcp_config.json")
        let record = context.paths.appSupport.appending(path: "Antigravity/shared-mcp.json")
        guard var native = AntigravitySetup.read(file), native["mcpServers"] == nil || native["mcpServers"] is [String: Object] else {
            AntigravitySetup.malformed(file, &report)
            return 0
        }
        guard let previous = AntigravitySetup.read(record) as? [String: String] else {
            AntigravitySetup.malformed(record, &report)
            return 0
        }
        let servers = inventory(source, plugins: plugins)
        let gatewayState = MCPGatewayState.load(paths: context.paths)
        let gatewayPlan = gatewayState.map { state in
            var codexFile = context.url(".codex/config.toml")
            if case .link = FileState.of(codexFile) { codexFile = codexFile.resolvingSymlinksInPath() }
            return MCPGatewaySetup.plan(context, state: state, claude: source.claude, codexFile: codexFile, codex: source.codex)
        }
        let gatewayServers = gatewayPlan?.servers ?? [:]
        var current = native["mcpServers"] as? [String: Object] ?? [:], tracked = previous, changes = 0
        for name in Set(servers.keys).union(gatewayServers.keys).union(previous.keys).sorted() {
            let existing = current[name]
            let hash = existing.map { Digest.sha256(Data(MCPSetup.json($0).utf8)) }
            let gwServer = gatewayServers[name]
            let matchesSameUpstream: Bool = {
                guard let existing, let gwServer else { return false }
                if let url = existing["serverUrl"] as? String, url == gwServer.url, existing["headers"] == nil {
                    return true
                }
                if let cmd = existing["command"] as? String,
                   (cmd.hasSuffix("/Contents/MacOS/OpenAccs") || cmd.hasSuffix("/openaccs")),
                   let args = existing["args"] as? [String], args.contains("antigravity-mcp") {
                    return true
                }
                return false
            }()
            let owned = (hash != nil && hash == previous[name]) || matchesSameUpstream
            let server = servers[name]
            if server == nil && gwServer == nil && !complete { continue }

            let desired: Object?
            var note: String?
            if let state = gatewayState, let gwServer, !gwServer.disabled {
                desired = MCPGatewaySetup.antigravityGatewayEntry(for: gwServer, state: state)
                note = nil
            } else {
                desired = server.flatMap { $0.issue == nil ? $0.native(context) : nil }
                note = server?.issue
            }
            var presence: SetupItem.Presence = .notShared
            if let desired {
                if let existing, AntigravitySetup.equal(existing, desired) {
                    presence = .same
                } else if owned || existing == nil {
                    current[name] = desired
                    tracked[name] = Digest.sha256(Data(MCPSetup.json(desired).utf8))
                    changes += 1
                    presence = .waiting
                } else {
                    note = "Antigravity has its own settings"
                    presence = .differs
                    report.attention.append(.init(id: "antigravity.conflict." + name, text: "\(name) has different settings in Antigravity."))
                }
                if gwServer != nil && gwServer?.disabled != true {
                    if note == nil { note = "Shared via OpenAccs" }
                } else {
                    if server?.disabled == true && note == nil { note = "Disabled" }
                    if server?.plugin != nil && server?.config["oauth"] != nil && note == nil { note = "Sign in with Antigravity" }
                }
            } else {
                if owned { current[name] = nil; changes += 1 }
                tracked[name] = nil
            }
            if server != nil || gwServer != nil {
                report.items.append(.init(id: name, name: name, claude: (server?.claude == true || gwServer != nil) ? .same : .missing,
                    codex: (server?.codex == true || gwServer != nil) ? .same : .missing, note: note, antigravity: presence))
            }
        }
        var operations: [FileOperation] = []
        if changes > 0 {
            native["mcpServers"] = current
            operations.append(AntigravitySetup.write(native, to: file))
        }
        if tracked != previous { operations.append(AntigravitySetup.write(tracked, to: record)) }
        if !operations.isEmpty {
            let needsRegistry = gatewayPlan?.changes.contains { $0.id == "mcp.gateway.registry" } == true
            report.changes.append(.init(id: "antigravity.mcp", area: .antigravity,
                title: "Update \(changes) Antigravity MCP servers", operations: operations,
                requires: needsRegistry ? ["mcp.gateway.registry"] : []))
        }
        return current.count
    }
}
