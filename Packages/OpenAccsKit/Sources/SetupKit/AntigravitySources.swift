import Foundation

/// Only user-scoped configurations and enabled, installed plugins belong in Google's global configuration.
struct AntigravitySources {
    typealias Object = AntigravitySetup.Object
    let context: SetupContext
    let claude: MCPSetup.ClaudeConfig
    let codex: TOMLFile

    init?(context: SetupContext) {
        guard let claude = MCPSetup.readClaude(context) else { return nil }
        let url = context.url(".codex/config.toml")
        guard let text = FileState.of(url) == .absent ? "" : try? String(contentsOf: url, encoding: .utf8),
              let codex = TOMLFile(text: text),
              codex.value("mcp_servers", in: []) == nil || codex.value("mcp_servers", in: [])?.table != nil,
              codex.mcpServers.values.allSatisfy({ $0.table != nil }) else { return nil }
        self.context = context
        self.claude = claude
        self.codex = codex
    }

    struct Plugin {
        let name: String
        let root: URL
        let manifest: Object
        let codex: Bool
        var claudeCompanion: URL?

        var skillFolders: [URL] {
            var paths = manifest["skills"] as? [String] ?? [manifest["skills"] as? String ?? "skills"]
            // Codex's importer also exposes migrated Claude commands as skills.
            if codex { paths.append(".codex-plugin/migrated-command-skills") }
            return paths.compactMap(child).filter { FileManager.default.fileExists(atPath: $0.path) }
        }

        func child(_ relative: String) -> URL? {
            guard !relative.hasPrefix("/"), !relative.split(separator: "/").contains("..") else { return nil }
            return root.appending(path: relative).standardizedFileURL
        }

        var servers: [String: Object] {
            var result = Self.servers(in: root, manifest: manifest)
            if let claudeCompanion,
               let other = AntigravitySetup.read(claudeCompanion.appending(path: ".claude-plugin/plugin.json")) {
                result.merge(Self.servers(in: claudeCompanion, manifest: other)) { first, _ in first }
            }
            return result
        }

        private static func servers(in root: URL, manifest: Object) -> [String: Object] {
            if let direct = manifest["mcpServers"] as? [String: Object] { return direct }
            let paths = manifest["mcpServers"] as? [String] ?? [manifest["mcpServers"] as? String ?? ".mcp.json"]
            var result: [String: Object] = [:]
            for path in paths where !path.hasPrefix("/") && !path.split(separator: "/").contains("..") {
                guard let object = AntigravitySetup.read(root.appending(path: path)) else { continue }
                result.merge((object["mcpServers"] ?? object) as? [String: Object] ?? [:]) { first, _ in first }
            }
            return result
        }
    }

    /// Account-managed Codex plugins are enabled outside config.toml. Ask Codex for its exact installed versions.
    var remoteVersions: [String: String]? {
        let marketplace = "openai-curated-remote"
        guard FileManager.default.fileExists(atPath: context.url(".codex/plugins/cache/" + marketplace).path) else { return [:] }
        guard let reply = context.run(["codex", "plugin", "list", "--marketplace", marketplace, "--json"]), reply.status == 0,
              let object = try? JSONSerialization.jsonObject(with: Data(reply.output.utf8)) as? Object,
              let installed = object["installed"] as? [Object] else { return nil }
        var versions: [String: String] = [:]
        for item in installed where item["enabled"] as? Bool == true && item["marketplaceName"] as? String == marketplace {
            if let id = item["pluginId"] as? String, let version = item["version"] as? String, Self.component(version) {
                versions[id] = version
            }
        }
        return versions
    }

    func plugins(remote: [String: String]) -> [Plugin] {
        let flags = codex.value("plugins", in: [])?.table ?? [:]
        let cache = context.url(".codex/plugins/cache")
        let installed = AntigravitySetup.read(context.url(".claude/plugins/installed_plugins.json"))?["plugins"] as? [String: [Object]] ?? [:]
        var result: [String: Plugin] = [:]
        let codexIDs = flags.filter { $0.value.table?["enabled"] == .bool(true) }.keys.sorted()
        for id in codexIDs + claude.plugins + remote.keys.sorted() {
            let parts = id.split(separator: "@").map(String.init)
            guard parts.count == 2, parts.allSatisfy(Self.component), result[id] == nil else { continue }
            let name = parts[0], registry = parts[1]
            var candidates: [(URL, Bool)] = []
            if let version = remote[id] {
                candidates.append((cache.appending(path: registry + "/" + name + "/" + version), true))
            } else if codexIDs.contains(id) {
                for market in [registry, registry + "-remote"] {
                    let versions = AntigravitySetup.children(cache.appending(path: market + "/" + name)).sorted {
                        $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedDescending
                    }
                    candidates += versions.map { ($0, true) }
                }
            }
            if claude.plugins.contains(id) {
                candidates += (installed[id] ?? []).compactMap {
                    guard $0["scope"] as? String == "user", let path = $0["installPath"] as? String else { return nil }
                    return (URL(filePath: path), false)
                }
            }
            for (root, isCodex) in candidates {
                let native = isCodex ? ".codex-plugin/plugin.json" : ".claude-plugin/plugin.json"
                let urls = [root.appending(path: native), root.appending(path: ".claude-plugin/plugin.json")]
                guard let manifest = urls.compactMap({ AntigravitySetup.read($0) }).first(where: { !$0.isEmpty }) else { continue }
                result[id] = Plugin(name: name, root: root, manifest: manifest, codex: isCodex,
                    claudeCompanion: isCodex ? candidates.first(where: { !$0.1 })?.0 : nil)
                break
            }
        }
        return result.keys.sorted().compactMap { result[$0] }
    }

    static func component(_ name: String) -> Bool { !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0") }
}

extension TOMLValue {
    var jsonValue: Any {
        switch self {
        case .string(let x): x
        case .integer(let x): x
        case .float(let x): x
        case .bool(let x): x
        case .array(let xs): xs.map(\.jsonValue)
        case .table(let xs): xs.mapValues(\.jsonValue)
        }
    }
}
