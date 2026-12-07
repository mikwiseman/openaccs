import Foundation
import OpenAccsCore

/// Antigravity's desktop app and CLI use the same personal discovery manifests.
enum AntigravitySetup {
    typealias Object = [String: Any]

    static func scan(_ context: SetupContext) -> AreaReport? {
        guard FileManager.default.fileExists(atPath: context.url(".gemini/config").path)
                || FileManager.default.fileExists(atPath: context.url(".gemini/antigravity").path)
                || FileManager.default.fileExists(atPath: context.url(".gemini/antigravity-cli").path) else { return nil }
        var report = AreaReport(area: .antigravity, summary: "")
        instructions(context, &report)
        let roots = [".agents/skills", ".claude/skills", ".codex/skills"].filter {
            FileManager.default.fileExists(atPath: context.url($0).path)
        }
        let entries: [Object] = roots.map { root in
            var entry: Object = ["path": context.url(root).path]
            if root == ".claude/skills" { entry["exclude"] = [SkillsSetup.reserved] }
            if root == ".codex/skills" { entry["exclude"] = [".system"] }
            return entry
        }
        addManifest("skills", entries: entries, context: context, report: &report)
        guard let source = AntigravitySources(context: context) else {
            report.attention.append(.init(id: "antigravity.sources", text: "OpenAccs couldn't read the Claude or Codex configuration.", level: .broken))
            report.summary = "Check the source configuration"
            return report
        }
        let remote = source.remoteVersions
        if remote == nil {
            report.attention.append(.init(id: "antigravity.remote-plugins", text: "Codex couldn't list its account plugins. Try Setup again."))
        }
        let plugins = source.plugins(remote: remote ?? [:])
        let pluginCount = sharePlugins(plugins, complete: remote != nil, context: context, report: &report)
        let count = AntigravityMCP.scan(source, plugins: plugins, complete: remote != nil, context: context, report: &report)
        report.summary = "\(count) MCP servers · \(roots.count) skill folders · \(pluginCount) skill plugins"
        return report
    }

    static func instructions(_ context: SetupContext, _ report: inout AreaReport) {
        let claude = context.url(".claude/CLAUDE.md"), codex = context.url(".codex/AGENTS.md")
        let override = context.url(".codex/AGENTS.override.md")
        let effectiveCodex = InstructionsSetup.hasText(InstructionsSetup.text(override)) ? override : codex
        let sources = [claude, effectiveCodex].filter { InstructionsSetup.hasText(InstructionsSetup.text($0)) }
        guard let primary = sources.first else { return }
        let google = context.url(".gemini/GEMINI.md"), state = FileState.of(google)
        var additional = sources
        if InstructionsSetup.realPath(primary) == InstructionsSetup.realPath(google) {
            additional.removeFirst()
        } else if state == .absent || InstructionsSetup.text(google) == InstructionsSetup.text(primary) {
            report.changes.append(.init(id: "antigravity.instructions", area: .antigravity,
                title: "Use \(primary.lastPathComponent) for Antigravity's global instructions",
                operations: [.link(path: google.path, target: primary.path, expected: state)]))
            additional.removeFirst()
        }
        // A distinct Google rule stays at its original path. Other clients' effective global rules load alongside it.
        var seen = Set<String>()
        if let existing = InstructionsSetup.text(google) { seen.insert(existing) }
        if additional.count < sources.count, let text = InstructionsSetup.text(primary) { seen.insert(text) }
        additional = additional.filter { url in InstructionsSetup.text(url).map { seen.insert($0).inserted } ?? false }
        let rule = context.url(".gemini/config/rules/openaccs.md"), ruleState = FileState.of(rule)
        let header = "---\ntrigger: always_on\ndescription: Global instructions shared by OpenAccs\n---\n"
        let contents = header + additional.map { url in
            let path = String(url.path.dropFirst(context.home.path.count + 1))
            return "@[\(url.lastPathComponent)](~/\(path))\n"
        }.joined()
        let existing = InstructionsSetup.text(rule)
        if ruleState != .absent && existing?.hasPrefix(header) != true {
            report.attention.append(.init(id: "antigravity.rules", text: "Antigravity already has a different openaccs.md rule."))
        } else if !additional.isEmpty && contents != existing {
            report.changes.append(.init(id: "antigravity.rules", area: .antigravity, title: "Share global rules with Antigravity",
                operations: [.write(path: rule.path, contents: Data(contents.utf8), expected: ruleState)]))
        } else if additional.isEmpty && ruleState != .absent {
            report.changes.append(.init(id: "antigravity.rules", area: .antigravity, title: "Remove the duplicate shared rule",
                operations: [.remove(path: rule.path, expected: ruleState)]))
        }
    }

    /// Merge into the user's manifest. Existing path entries retain their individual include/exclude rules.
    static func addManifest(_ kind: String, entries: [Object], context: SetupContext, report: inout AreaReport) {
        guard !entries.isEmpty else { return }
        let url = context.url(".gemini/config/\(kind).json")
        guard var object = read(url), object["entries"] == nil || object["entries"] is [Object] else {
            malformed(url, &report)
            return
        }
        var current = object["entries"] as? [Object] ?? []
        let paths = Set(current.compactMap { $0["path"] as? String })
        let missing = entries.filter { ($0["path"] as? String).map { !paths.contains($0) } == true }
        guard !missing.isEmpty else { return }
        current += missing
        object["entries"] = current
        report.changes.append(.init(id: "antigravity.\(kind)", area: .antigravity,
            title: "Share \(kind) with Antigravity", operations: [write(object, to: url)]))
    }

    static func sharePlugins(_ plugins: [AntigravitySources.Plugin], complete: Bool, context: SetupContext, report: inout AreaReport) -> Int {
        let base = context.paths.appSupport.appending(path: "Antigravity/Plugins")
        // Use a separate manifest for the generated list; changing source versions or disabling a plugin is reversible.
        let index = context.paths.appSupport.appending(path: "Antigravity/skill-plugins.json")
        let manifest = context.url(".gemini/config/plugins.json")
        guard var native = read(manifest), native["inherits"] == nil || native["inherits"] is [Object] else {
            malformed(manifest, &report)
            return 0
        }
        if !complete, let installed = read(index)?["entries"] as? [Object] {
            return installed.count
        }
        var operations: [FileOperation] = [], entries: [Object] = []
        for (name, group) in Dictionary(grouping: plugins, by: \.name).sorted(by: { $0.key < $1.key }) {
            let folders = group.flatMap(\.skillFolders)
            guard !folders.isEmpty else { continue }
            let root = base.appending(path: name)
            let metadata: Object = ["name": name, "description": "Skills from " + name, "version": "1.0.0"]
            let meta = root.appending(path: "plugin.json")
            if !equal(read(meta) ?? [:], metadata) { operations.append(write(metadata, to: meta)) }
            var kept = Set<String>()
            for folder in folders {
                for (name, entry) in SkillsSetup.entries(in: folder).sorted(by: { $0.key < $1.key })
                    where entry.skill != nil && kept.insert(name).inserted {
                    let link = root.appending(path: "skills/" + name), state = FileState.of(link)
                    let target = folder.appending(path: name).path
                    if state != .link(target: target) {
                        operations.append(.link(path: link.path, target: target, expected: state))
                    }
                }
            }
            guard !kept.isEmpty else { continue }
            let skills = root.appending(path: "skills")
            for old in children(skills) where !kept.contains(old.lastPathComponent) {
                if case .link = FileState.of(old) { operations.append(.remove(path: old.path, expected: FileState.of(old))) }
            }
            entries.append(["path": root.path])
        }
        guard !entries.isEmpty || FileState.of(index) != .absent else { return 0 }
        let listing: Object = ["entries": entries]
        if !equal(read(index) ?? [:], listing) { operations.append(write(listing, to: index)) }
        var inherits = native["inherits"] as? [Object] ?? []
        if !inherits.contains(where: { $0["path"] as? String == index.path }) {
            inherits.append(["path": index.path])
            native["inherits"] = inherits
            operations.append(write(native, to: manifest))
        }
        if !operations.isEmpty {
            report.changes.append(.init(id: "antigravity.plugins", area: .antigravity,
                title: "Share skills from \(entries.count) enabled plugins", operations: operations))
        }
        return entries.count
    }

    static func children(_ url: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
    }

    static func read(_ url: URL) -> Object? {
        if FileState.of(url) == .absent { return [:] }
        guard let data = try? Data(contentsOf: url) else { return nil }
        if data.allSatisfy({ [9, 10, 13, 32].contains($0) }) { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? Object
    }

    static func equal(_ left: Object, _ right: Object) -> Bool { NSDictionary(dictionary: left).isEqual(to: right) }

    static func write(_ object: Object, to url: URL) -> FileOperation {
        .write(path: url.path, contents: Data((MCPSetup.json(object, pretty: true) + "\n").utf8), expected: FileState.of(url))
    }

    static func malformed(_ url: URL, _ report: inout AreaReport) {
        report.attention.append(.init(id: "antigravity.invalid." + url.lastPathComponent,
            text: "Check \(url.lastPathComponent). OpenAccs couldn't read its configuration.", level: .broken))
    }
}
