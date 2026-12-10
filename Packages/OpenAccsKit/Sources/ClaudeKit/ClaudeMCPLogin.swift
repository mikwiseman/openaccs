import Foundation
import OpenAccsCore

extension ClaudeCodeCLI {
    /// Desktop's Code tab uses the shared CLI configuration. The CLI opens a browser with a
    /// loopback callback, so neither the frontmost Claude window nor a custom URL handler is involved.
    public func connectMCP(_ name: String, host: String) async throws {
        guard let claude = executable() else { throw ProcessError.notFound("claude") }
        let directory = try neutralDirectory()
        let environment = ProcessRunner.cleanEnvironment(adding: ["NO_COLOR": "1"])
        let command = ["--setting-sources", "user", "mcp"]

        func connected() async throws -> Bool {
            let result = try await ProcessRunner.run(claude, command + ["get", "--", name],
                environment: environment, currentDirectory: directory)
            let lines = result.stdoutString.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            guard result.status == 0, lines.first == name + ":",
                  lines.contains(where: { $0.hasPrefix("Scope: User config") }),
                  let endpoint = lines.first(where: { $0.hasPrefix("URL: ") }),
                  let url = URL(string: String(endpoint.dropFirst(5))), url.scheme == "https", url.host == host,
                  let status = lines.first(where: { $0.hasPrefix("Status: ") }) else {
                throw UsageError.unexpected("Couldn’t verify the Claude Code server. Refresh Setup and try again.")
            }
            if status == "Status: ✔ Connected" { return true }
            if status == "Status: ! Needs authentication" { return false }
            throw UsageError.unexpected("Claude Code couldn’t reach \(name). Check the server and try again.")
        }

        // Login revokes existing grants. Never start it after a network error or for a working connection.
        if try await connected() { return }
        try Task.checkCancellation()
        let login = Process()
        login.executableURL = claude
        login.arguments = command + ["login", "--", name]
        login.environment = environment
        login.currentDirectoryURL = directory
        guard try await runLogin(login) == 0, try await connected() else {
            throw UsageError.unexpected("Claude Code couldn’t finish signing in to \(name). Try again.")
        }
    }

    /// Claude requires a terminal on stdin to wait for the callback and on stdout to open the browser.
    /// Drain and discard the sign-in URL. Claude owns the entire exchange, including its five-minute timeout.
    private func runLogin(_ process: Process) async throws -> Int32 {
        var master: Int32 = -1, slave: Int32 = -1
        guard openpty(&master, &slave, nil, nil, nil) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let reader = FileHandle(fileDescriptor: master, closeOnDealloc: true)
        let terminal = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
        defer {
            reader.readabilityHandler = nil
            try? terminal.close()
            try? reader.close()
        }
        reader.readabilityHandler = { handle in _ = try? handle.read(upToCount: 8192) }
        process.standardInput = terminal
        process.standardOutput = terminal
        process.standardError = FileHandle.nullDevice
        return try await ProcessRunner.waitForExit(process, timeout: .seconds(330))
    }
}
