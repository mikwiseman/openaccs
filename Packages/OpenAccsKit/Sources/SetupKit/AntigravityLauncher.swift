import Darwin
import Foundation

/// Stdio entry point for connections whose process settings or HTTP credentials belong to the source client.
public enum AntigravityLauncher {
    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    public static func launch(name: String, policyID: String, context: SetupContext) throws {
        guard let source = AntigravitySources(context: context) else { throw Failure("Couldn't read the source MCP configuration.") }
        // User-scope definitions take precedence. Most launches never need to inspect the plugin cache.
        let user = AntigravityMCP.inventory(source, plugins: [])[name]
        guard let server = user ?? AntigravityMCP.inventory(source, plugins: source.plugins(remote: source.remoteVersions ?? [:]))[name],
              server.issue == nil, !server.disabled, server.usesLauncher, server.policyID == policyID else {
            throw Failure("This MCP connection changed or is disabled. Review Antigravity in OpenAccs Setup.")
        }
        let config = server.config
        var env = ProcessInfo.processInfo.environment
        let paths = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        env["PATH"] = (paths + ["/opt/homebrew/bin", "/usr/local/bin", context.url(".local/bin").path,
                                "/usr/bin", "/bin"].filter { !paths.contains($0) }).joined(separator: ":")
        var variables = env
        if let root = server.plugin?.root.path {
            variables["CLAUDE_PLUGIN_ROOT"] = root
            variables["CODEX_PLUGIN_ROOT"] = root
        }
        func expand(_ value: String) throws -> String {
            try resolving(value) { key in
                if let cached = variables[key] { return cached }
                if let value = lookup(key, env: env) { variables[key] = value; return value }
                return nil
            }
        }
        let cwd = try (config["cwd"] as? String).map(expand)
        let base = server.plugin?.root ?? context.home
        let directory = workingDirectory(cwd, base: base)
        var argv: [String]
        if server.remote != nil {
            throw Failure("Remote HTTP MCP servers now route through OpenAccs's local gateway. Review Antigravity in OpenAccs Setup.")
        } else {
            guard let command = config["command"] as? String else { throw Failure("Missing MCP command.") }
            argv = try ([command] + (config["args"] as? [String] ?? [])).map(expand)
            for (key, value) in config["env"] as? [String: String] ?? [:] { env[key] = try expand(value) }
            for key in config["env_vars"] as? [String] ?? [] {
                if let value = variables[key] ?? lookup(key, env: env) { env[key] = value }
            }
        }
        guard chdir(directory.path) == 0 else { throw Failure("The original MCP working directory is unavailable.") }
        for (key, value) in env { setenv(key, value, 1) }
        let arguments = argv.map { strdup($0) } + [nil]
        defer { arguments.forEach { free($0) } }
        _ = arguments.withUnsafeBufferPointer { execvp(argv[0], $0.baseAddress!) }
        throw Failure("Couldn't start the MCP executable.")
    }

    static func workingDirectory(_ path: String?, base: URL) -> URL {
        let folder = URL(filePath: base.path, directoryHint: .isDirectory)
        return path.map { URL(filePath: $0, directoryHint: .isDirectory, relativeTo: folder).standardizedFileURL } ?? folder
    }

    static func resolving(_ text: String, lookup: (String) -> String?) throws -> String {
        let pattern = /\$\{([A-Za-z_][A-Za-z0-9_]*)\}/
        var result = "", offset = text.startIndex
        for match in text.matches(of: pattern) {
            let key = String(match.output.1)
            guard let value = lookup(key) else { throw Failure("Missing MCP environment variable \(key).") }
            result += text[offset..<match.range.lowerBound] + value
            offset = match.range.upperBound
        }
        return result + text[offset...]
    }

    private static func lookup(_ key: String, env: [String: String]) -> String? {
        guard key.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil else { return nil }
        // A GUI process can predate launchctl exports. Shell-only exports stay in the login shell and are read by name.
        let shell = env["SHELL"] ?? "/bin/zsh"
        for (exe, args) in [("/bin/launchctl", ["getenv", key]), (shell, ["-lic", #"printenv "$1""#, "openaccs", key])] {
            guard let data = output(exe, args, env: env, directory: nil), let raw = String(data: data, encoding: .utf8) else { continue }
            let value = raw.trimmingCharacters(in: .newlines)
            if !value.isEmpty { return value }
        }
        return nil
    }

    private static func output(_ path: String, _ args: [String], env: [String: String], directory: URL?) -> Data? {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(filePath: path)
        process.arguments = args
        process.currentDirectoryURL = directory
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = pipe
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data : nil
    }
}
