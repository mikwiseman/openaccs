import Foundation
import OpenAccsCore

/// Plans unified routing of all remote HTTP MCP servers across Claude, Codex, and Antigravity
/// through OpenAccs's local loopback gateway (`http://127.0.0.1:<port>/mcp/<name>`).
public enum MCPGatewaySetup {
    public struct SecretHeaderImport: Sendable, Equatable {
        public var server: String
        public var header: String
        public var value: String

        public init(server: String, header: String, value: String) {
            self.server = server
            self.header = header
            self.value = value
        }
    }

    public struct Plan: Sendable {
        public var servers: [String: GatewayServer]
        public var secretHeaders: [SecretHeaderImport]
        public var routedNames: Set<String>
        public var changes: [SetupChange]
        public var items: [SetupItem]
    }

    /// Scans Claude, Codex, and the existing OpenAccs gateway registry to build a unified routing plan.
    /// Read-only: never writes files or Keychain entries.
    static func plan(
        _ context: SetupContext,
        state: MCPGatewayState,
        claude: MCPSetup.ClaudeConfig,
        codexFile: URL,
        codex: TOMLFile
    ) -> Plan {
        let existingRegistry = MCPGatewayRegistry.load(paths: context.paths)
        let codexServers = codex.mcpServers
        let helperCmd = MCPGatewayRegistry.authHelperCommand(paths: context.paths)

        var merged = existingRegistry
        var secretImports: [SecretHeaderImport] = []
        var routedNames = Set(existingRegistry.keys)

        let candidateNames = Set(claude.servers.keys)
            .union(codexServers.keys)
            .union(existingRegistry.keys)
            .sorted()

        for name in candidateNames {
            guard MCPGatewayState.isValidServerName(name) else { continue }
            let claudeRaw = claude.servers[name] as? [String: Any]
            let codexRaw = codexServers[name]?.table

            // Stdio servers stay direct stdio and are handled by MCPSetup.
            if claudeRaw?["command"] != nil || codexRaw?["command"] != nil {
                routedNames.remove(name)
                continue
            }

            let claudeURL = claudeRaw?["url"] as? String
            let codexURL = codexRaw?["url"]?.string
            let claudeIsGateway = claudeURL.flatMap(MCPGatewayState.gatewayServerName) == name
            let codexIsGateway = codexURL.flatMap(MCPGatewayState.gatewayServerName) == name

            if let existing = existingRegistry[name] {
                var updated = existing
                // Keep Codex tool policies/timeout synced into the gateway definition.
                if let codexRaw { mergePolicy(from: codexRaw, into: &updated) }
                // If user changed a direct upstream URL on one side while the other was already routed, ignore gateway URLs.
                if !claudeIsGateway, let claudeRaw, let parsed = extractFromClaude(name: name, entry: claudeRaw) {
                    if parsed.server.url != existing.url && !codexIsGateway {
                        // Both sides changed or unrouted; handled below.
                    } else if parsed.server.usesExplicitAuth && !existing.usesExplicitAuth && sameHost(parsed.server.url, existing.url) {
                        updated = combine(primary: parsed.server, policyFrom: updated)
                        secretImports += parsed.secrets
                    }
                }
                merged[name] = updated
                routedNames.insert(name)
                continue
            }

            // Not yet in gateway registry: extract from Claude and/or Codex direct HTTP entries.
            let claudeCand = claudeRaw.flatMap { claudeIsGateway ? nil : extractFromClaude(name: name, entry: $0) }
            let codexCand = codexRaw.flatMap { codexIsGateway ? nil : extractFromCodex(name: name, table: $0) }

            switch (claudeCand, codexCand) {
            case (let c?, let x?):
                // Skip if both are disabled.
                if c.server.disabled && x.server.disabled { continue }
                if c.server.url == x.server.url || sameHost(c.server.url, x.server.url) {
                    // Prefer explicit auth (e.g. API key header or headersHelper) over bare OAuth URL on same host.
                    let chosen: GatewayServer
                    if c.server.usesExplicitAuth && !x.server.usesExplicitAuth {
                        chosen = combine(primary: c.server, policyFrom: x.server)
                        secretImports += c.secrets
                    } else if x.server.usesExplicitAuth && !c.server.usesExplicitAuth {
                        chosen = combine(primary: x.server, policyFrom: c.server)
                        secretImports += x.secrets
                    } else {
                        chosen = combine(primary: x.server, policyFrom: c.server)
                        secretImports += x.secrets
                    }
                    var enabledCopy = chosen
                    enabledCopy.disabled = c.server.disabled && x.server.disabled
                    merged[name] = enabledCopy
                    routedNames.insert(name)
                }
                // Different hosts on Claude vs Codex -> let MCPSetup's conflict picker handle it first.

            case (let c?, nil):
                guard !c.server.disabled else { continue }
                merged[name] = c.server
                secretImports += c.secrets
                routedNames.insert(name)

            case (nil, let x?):
                guard !x.server.disabled else { continue }
                // Respect Claude project-only servers: only skip if Codex didn't have a valid HTTP server? No, Codex has it user-wide!
                merged[name] = x.server
                secretImports += x.secrets
                routedNames.insert(name)

            case (nil, nil):
                continue
            }
        }

        var changes: [SetupChange] = []
        var items: [SetupItem] = []

        // 1. Update mcp-gateway.json if anything changed.
        let registryFile = MCPGatewayRegistry.file(paths: context.paths)
        var registryChangeID: String?
        if merged != existingRegistry, let encoded = try? MCPGatewayRegistry.encoded(merged) {
            let added = Set(merged.keys).subtracting(existingRegistry.keys).sorted()
            let detail = added.isEmpty
                ? "Updates OpenAccs's shared MCP server list."
                : "Adds to OpenAccs MCP gateway: " + added.joined(separator: ", ")
            let change = SetupChange(
                id: "mcp.gateway.registry",
                area: .mcp,
                title: added.isEmpty ? "Update OpenAccs MCP gateway registry"
                    : (added.count == 1 ? "Register \(added[0]) in OpenAccs MCP gateway" : "Register \(added.count) remote servers in OpenAccs MCP gateway"),
                detail: detail,
                operations: [.write(path: registryFile.path, contents: encoded, permissions: 0o600, expected: FileState.of(registryFile))]
            )
            changes.append(change)
            registryChangeID = change.id
        }

        // 2. Plan Claude and Codex routing updates for all active routed servers.
        let activeServers = merged.values.filter { !$0.disabled }.sorted { $0.name < $1.name }
        var claudeOps: [FileOperation] = []
        var claudeNames: [String] = []
        var codexOps: [FileOperation] = []
        var codexNames: [String] = []

        let waitsCodex = context.isRunning(.chatGPT)

        for server in activeServers {
            let name = server.name
            let targetURL = state.mcpURL(for: name)

            // Claude target entry
            let oldClaude = claude.servers[name] as? [String: Any]
            let desiredClaude = claudeGatewayEntry(for: server, url: targetURL, helper: helperCmd, keeping: oldClaude ?? [:])
            let claudeMatches = oldClaude.map { MCPSetup.json($0) == MCPSetup.json(desiredClaude) } ?? false
            if !claudeMatches {
                claudeOps.append(.claudeMCP(
                    name: name,
                    value: MCPSetup.json(desiredClaude),
                    expected: oldClaude.map { MCPSetup.json($0) }
                ))
                claudeNames.append(name)
            }

            // Codex target table
            let oldCodex = codexServers[name]
            let desiredCodexTable = codexGatewayTable(for: server, url: targetURL, helper: helperCmd, keeping: oldCodex?.table ?? [:])
            let desiredCodexVal = TOMLValue.table(desiredCodexTable)
            let codexMatches = oldCodex == desiredCodexVal
            if !codexMatches {
                var probe = codex
                if probe.setServer(name, desiredCodexVal) {
                    codexOps.append(.toml(
                        path: codexFile.path,
                        table: ["mcp_servers"],
                        key: name,
                        value: desiredCodexVal,
                        expected: oldCodex
                    ))
                    codexNames.append(name)
                }
            }

            let claudePresence: SetupItem.Presence = claudeMatches ? .same : (oldClaude == nil ? .missing : .differs)
            let codexPresence: SetupItem.Presence = codexMatches ? .same : (waitsCodex ? .waiting : (oldCodex == nil ? .missing : .differs))
            let note = (claudeMatches && codexMatches)
                ? "Shared via OpenAccs"
                : "Will route through OpenAccs"
            items.append(SetupItem(id: "gw.\(name)", name: name, claude: claudePresence, codex: codexPresence, note: note))
        }

        let requires = registryChangeID.map { [$0] } ?? []

        if !claudeOps.isEmpty {
            changes.append(SetupChange(
                id: "mcp.gateway.claude",
                area: .mcp,
                title: claudeNames.count == 1
                    ? "Route \(claudeNames[0]) through OpenAccs in Claude"
                    : "Route \(claudeNames.count) remote servers through OpenAccs in Claude",
                detail: "Points Claude Code user-scope MCP entries at \(state.baseURL)/mcp/<name> using openaccs mcp-auth: " + claudeNames.joined(separator: ", "),
                operations: claudeOps,
                requires: requires
            ))
        }

        if !codexOps.isEmpty {
            changes.append(SetupChange(
                id: "mcp.gateway.codex",
                area: .mcp,
                title: codexNames.count == 1
                    ? "Route \(codexNames[0]) through OpenAccs in Codex"
                    : "Route \(codexNames.count) remote servers through OpenAccs in Codex",
                detail: "Points ~/.codex/config.toml entries at \(state.baseURL)/mcp/<name> using openaccs mcp-auth: " + codexNames.joined(separator: ", "),
                operations: codexOps,
                waitsFor: .chatGPT,
                requires: requires
            ))
        }

        return Plan(
            servers: merged,
            secretHeaders: secretImports,
            routedNames: routedNames,
            changes: changes,
            items: items
        )
    }

    /// Saves any literal secret headers extracted from Claude/Codex configs into macOS Keychain
    /// before `SetupApplier.apply` rewrites the client files to point at the gateway.
    public static func importSecretHeaders(_ imports: [SecretHeaderImport], into secrets: SecretStore) {
        for item in imports where !item.value.isEmpty {
            let key = MCPGatewayRegistry.secretHeaderKey(server: item.server, header: item.header)
            try? secrets.write(Data(item.value.utf8), for: key)
        }
    }

    /// Collects secret headers for any pending gateway migration on `context` and stores them in `secrets`.
    public static func importPendingSecretHeaders(context: SetupContext, secrets: SecretStore) {
        guard let state = MCPGatewayState.load(paths: context.paths),
              let claude = MCPSetup.readClaude(context) else { return }
        var configFile = context.url(".codex/config.toml")
        if case .link = FileState.of(configFile) { configFile = configFile.resolvingSymlinksInPath() }
        let data = try? Data(contentsOf: configFile)
        guard let codex = TOMLFile(text: data.map { String(decoding: $0, as: UTF8.self) } ?? "") else { return }
        let planned = plan(context, state: state, claude: claude, codexFile: configFile, codex: codex)
        importSecretHeaders(planned.secretHeaders, into: secrets)
    }

    // MARK: Target Client Entries

    static func claudeGatewayEntry(for server: GatewayServer, url: String, helper: String, keeping old: [String: Any]) -> [String: Any] {
        // Keep unrelated Claude fields (e.g. alwaysLoad), drop upstream headers/oauth fields now owned by gateway.
        let drop: Set<String> = MCPSetup.claudeFields.union(MCPSetup.claudeHTTPOnly)
        var entry = old.filter { !drop.contains($0.key) }
        entry["type"] = "http"
        entry["url"] = url
        entry["headersHelper"] = helper
        if let timeout = server.timeoutMs { entry["timeout"] = timeout }
        return entry
    }

    static func codexGatewayTable(for server: GatewayServer, url: String, helper: String, keeping old: [String: TOMLValue]) -> [String: TOMLValue] {
        let drop: Set<String> = MCPSetup.codexFields.union(MCPSetup.codexStdioOnly).union(MCPSetup.codexHTTPOnly)
        var table = old.filter { !drop.contains($0.key) }
        table["url"] = .string(url)
        table["http_headers_helper"] = .string(helper)
        if let timeout = server.timeoutMs {
            table["tool_timeout_sec"] = timeout % 1000 == 0 ? .integer(timeout / 1000) : .float(Double(timeout) / 1000)
        }
        return table
    }

    /// Native Antigravity entry for a gateway-routed server (zero `npx mcp-remote`!).
    static func antigravityGatewayEntry(for server: GatewayServer, state: MCPGatewayState) -> [String: Any] {
        var entry: [String: Any] = [
            "serverUrl": state.mcpURL(for: server.name),
            "headers": [MCPGatewayState.tokenHeader: state.token],
        ]
        if server.disabled { entry["disabled"] = true }
        if let enabled = server.enabledTools, !enabled.isEmpty { entry["enabledTools"] = enabled.sorted() }
        if !server.disabledTools.isEmpty { entry["disabledTools"] = server.disabledTools.sorted() }
        if let ms = server.timeoutMs { entry["timeoutSeconds"] = Int(ceil(Double(ms) / 1000.0)) }
        return entry
    }

    // MARK: Extraction & Merging

    private static func extractFromClaude(name: String, entry: [String: Any]) -> (server: GatewayServer, secrets: [SecretHeaderImport])? {
        guard entry["command"] == nil,
              let url = entry["url"] as? String,
              MCPDestination.parseCredentialDestination(url) != nil,
              !MCPSetup.holdsKey(url: url) else { return nil }
        let rawType = (entry["type"] as? String) ?? "http"
        guard ["http", "streamable-http", "sse"].contains(rawType) else { return nil }

        var server = GatewayServer(
            name: name,
            url: url,
            transport: rawType == "sse" ? "sse" : "http",
            headersHelper: entry["headersHelper"] as? String,
            timeoutMs: entry["timeout"] as? Int,
            disabled: entry["disabled"] as? Bool == true
        )
        var secrets: [SecretHeaderImport] = []

        if let headers = entry["headers"] as? [String: String] {
            for (header, value) in headers.sorted(by: { $0.key < $1.key }) {
                if header.lowercased() == "authorization", value.hasPrefix("Bearer "),
                   let variable = MCPSetup.reference(String(value.dropFirst(7))) {
                    server.bearerTokenEnvVar = variable
                } else if let variable = MCPSetup.reference(value) {
                    server.envHeaders[header] = variable
                } else if header.lowercased() == "authorization" || MCPSetup.namesAKey(header) || MCPSetup.looksLikeKey(value) {
                    server.secretHeaderNames.append(header)
                    secrets.append(SecretHeaderImport(server: name, header: header, value: value))
                } else {
                    server.staticHeaders[header] = value
                }
            }
        }
        return (server, secrets)
    }

    private static func extractFromCodex(name: String, table: [String: TOMLValue]) -> (server: GatewayServer, secrets: [SecretHeaderImport])? {
        guard table["command"] == nil,
              let url = table["url"]?.string,
              MCPDestination.parseCredentialDestination(url) != nil,
              !MCPSetup.holdsKey(url: url) else { return nil }

        var server = GatewayServer(
            name: name,
            url: url,
            bearerTokenEnvVar: table["bearer_token_env_var"]?.string,
            envHeaders: table["env_http_headers"]?.table?.compactMapValues(\.string) ?? [:],
            headersHelper: table["http_headers_helper"]?.string,
            disabled: table["enabled"] == .bool(false)
        )
        var secrets: [SecretHeaderImport] = []

        if let rawHeaders = table["http_headers"]?.table?.compactMapValues(\.string) {
            for (header, value) in rawHeaders.sorted(by: { $0.key < $1.key }) {
                if header.lowercased() == "authorization" || MCPSetup.namesAKey(header) || MCPSetup.looksLikeKey(value) {
                    server.secretHeaderNames.append(header)
                    secrets.append(SecretHeaderImport(server: name, header: header, value: value))
                } else {
                    server.staticHeaders[header] = value
                }
            }
        }

        mergePolicy(from: table, into: &server)
        return (server, secrets)
    }

    private static func mergePolicy(from table: [String: TOMLValue], into server: inout GatewayServer) {
        if let timeout = table["tool_timeout_sec"] {
            let seconds: Double? = switch timeout {
            case .integer(let v): Double(v)
            case .float(let v): v
            default: nil
            }
            if let seconds, let ms = Int(exactly: (seconds * 1000).rounded()), ms > 0 {
                server.timeoutMs = ms
            }
        }
        if let allowed = table["enabled_tools"]?.array?.compactMap(\.string), !allowed.isEmpty {
            server.enabledTools = allowed.sorted()
        }
        var denied = Set(server.disabledTools)
        for item in table["disabled_tools"]?.array?.compactMap(\.string) ?? [] {
            denied.insert(item)
        }
        if let tools = table["tools"]?.table {
            for (toolName, value) in tools {
                if value.table?["approval_mode"]?.string.map({ $0 != "approve" }) == true {
                    denied.insert(toolName)
                }
            }
        }
        server.disabledTools = denied.sorted()
    }

    private static func combine(primary: GatewayServer, policyFrom other: GatewayServer) -> GatewayServer {
        var out = primary
        if out.timeoutMs == nil { out.timeoutMs = other.timeoutMs }
        if out.enabledTools == nil { out.enabledTools = other.enabledTools }
        if !other.disabledTools.isEmpty {
            out.disabledTools = Array(Set(out.disabledTools).union(other.disabledTools)).sorted()
        }
        return out
    }

    private static func sameHost(_ a: String, _ b: String) -> Bool {
        guard let ha = URL(string: a)?.host?.lowercased(), let hb = URL(string: b)?.host?.lowercased() else { return false }
        return ha == hb
    }
}
