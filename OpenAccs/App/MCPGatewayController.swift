import AppKit
import Foundation
import Observation
import OpenAccsCore
import SetupKit

/// Owns the running loopback MCP gateway server and exposes live connection state to SwiftUI and the CLI.
@MainActor @Observable
final class MCPGatewayController {
    struct Row: Identifiable, Equatable {
        var id: String { server.name }
        var server: GatewayServer
        var status: GatewayAuthStatus
    }

    static let shared = MCPGatewayController()

    private(set) var rows: [Row] = []
    private(set) var isRunning = false
    private(set) var port: UInt16 = MCPGatewayState.defaultPort
    private(set) var signingIn: Set<String> = []
    private(set) var outcome: String?
    private(set) var startError: String?

    @ObservationIgnored private let paths: Paths
    @ObservationIgnored private let secrets: SecretStore
    @ObservationIgnored private let auth: MCPGatewayAuth
    @ObservationIgnored private var server: MCPGatewayServer?
    @ObservationIgnored private var signInTasks: [String: (state: String, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private let isDemo: Bool

    init(paths: Paths = .current, secrets: SecretStore? = nil) {
        self.paths = paths
        let store = secrets ?? KeychainSecretStore(service: Paths.isOverridden ? "is.wai.openaccs.test" : "is.wai.openaccs")
        self.secrets = store
        self.auth = MCPGatewayAuth(secrets: store, paths: paths)
        self.isDemo = false
    }

    /// Demo initializer for snapshot verification (starts no listener, reads no files).
    init(demo rows: [Row], port: UInt16 = MCPGatewayState.defaultPort) {
        self.paths = Paths(home: URL(filePath: "/nonexistent"))
        self.secrets = MemorySecretStore()
        self.auth = MCPGatewayAuth(secrets: self.secrets, paths: self.paths)
        self.rows = rows
        self.isRunning = true
        self.port = port
        self.isDemo = true
    }

    var gatewayURL: String { "http://127.0.0.1:\(port)" }

    func startIfNeeded() {
        guard !isDemo, server == nil else { return }
        do {
            let state = try MCPGatewayState.loadOrCreate(paths: paths)
            port = state.port
            let gw = MCPGatewayServer(state: state, auth: auth, paths: paths)
            self.server = gw
            Task { [weak self] in
                guard let self else { return }
                await self.auth.setOnAuthChange { [weak self] name in
                    Task { @MainActor [weak self] in
                        await self?.refresh()
                        if let row = self?.rows.first(where: { $0.server.name == name }), case .connected = row.status {
                            self?.outcome = "\(name) connected across Claude, Codex, and Antigravity."
                        }
                    }
                }
                do {
                    let bound = try await gw.start(persistPort: true)
                    self.port = bound
                    self.isRunning = true
                    self.startError = nil
                    await self.refresh()
                } catch {
                    self.isRunning = false
                    self.startError = error.localizedDescription
                    NSLog("OpenAccs: MCP gateway couldn't start: %@", error.localizedDescription)
                }
            }
        } catch {
            startError = error.localizedDescription
            NSLog("OpenAccs: MCP gateway state error: %@", error.localizedDescription)
        }
    }

    func refresh() async {
        guard !isDemo else { return }
        let loaded = MCPGatewayRegistry.load(paths: paths)
        var built: [Row] = []
        for name in loaded.keys.sorted() {
            guard let server = loaded[name] else { continue }
            let st = await auth.status(for: server)
            built.append(Row(server: server, status: st))
        }
        rows = built
    }

    func controlServers() async -> [ControlMCPServer] {
        await refresh()
        let base = gatewayURL
        return rows.map { row in
            let status: ControlMCPServer.Status = switch row.status {
            case .connected: .connected
            case .needsSignIn: .needsSignIn
            case .headerAuth: .headerAuth
            case .publicServer: .publicServer
            }
            return ControlMCPServer(
                name: row.server.name,
                url: row.server.url,
                gatewayURL: "\(base)/mcp/\(row.server.name)",
                status: status,
                disabled: row.server.disabled
            )
        }
    }

    /// Starts an upstream OAuth sign-in in the user's browser and waits until the callback completes.
    func signIn(_ name: String) {
        guard !isDemo, !signingIn.contains(name) else { return }
        outcome = "Opening \(name) sign-in in your browser…"
        signingIn.insert(name)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.signingIn.remove(name)
                self.signInTasks.removeValue(forKey: name)
            }
            do {
                try await self.performSignIn(name)
                self.outcome = "\(name) connected across Claude, Codex, and Antigravity."
                await self.refresh()
            } catch is CancellationError {
                self.outcome = nil
            } catch {
                self.outcome = error.localizedDescription
            }
        }
        signInTasks[name] = ("", task)
    }

    /// Synchronous async entry point used by both UI and `openaccs mcp login <name>`.
    func performSignIn(_ name: String) async throws {
        startIfNeeded()
        // Wait briefly if gateway listener is still coming up right after launch.
        for _ in 0..<50 where !isRunning && startError == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard let server, isRunning else {
            throw MCPGatewayAuthError(server: name, detail: startError ?? "OpenAccs MCP gateway isn't running.")
        }
        let (authURL, state) = try await server.startDirectSignIn(server: name)
        if let existing = signInTasks[name] {
            signInTasks[name] = (state, existing.task)
        }
        NSWorkspace.shared.open(authURL)
        try await withTaskCancellationHandler {
            try await auth.waitForSignIn(state: state)
        } onCancel: {
            Task { await self.auth.cancelSignIn(state: state) }
        }
    }

    func cancelSignIn(_ name: String) {
        if let entry = signInTasks.removeValue(forKey: name) {
            if !entry.state.isEmpty {
                Task { await auth.cancelSignIn(state: entry.state) }
            }
            entry.task.cancel()
        }
        signingIn.remove(name)
    }

    func signOut(_ name: String) async {
        guard !isDemo else { return }
        if let srv = MCPGatewayRegistry.load(paths: paths)[name] {
            await auth.signOut(server: srv)
            outcome = "Signed out of \(name) across all apps."
            await refresh()
        }
    }

    func addServer(name rawName: String, url rawURL: String) async throws {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MCPGatewayState.isValidServerName(name) else {
            throw MCPGatewayAuthError(server: name, detail: "Server names may use letters, digits, - and _.")
        }
        guard MCPDestination.parseCredentialDestination(url) != nil else {
            throw MCPGatewayAuthError(server: name, detail: "Use an https:// URL (or http://127.0.0.1 for local servers).")
        }
        var servers = MCPGatewayRegistry.load(paths: paths)
        if let old = servers[name], old.url != url {
            await auth.signOut(server: old)
        }
        servers[name] = GatewayServer(name: name, url: url)
        try MCPGatewayRegistry.save(servers, paths: paths)
        outcome = "Added \(name). Click Apply above to route it across Claude, Codex, and Antigravity."
        await refresh()
    }

    func removeServer(_ name: String) async throws {
        var servers = MCPGatewayRegistry.load(paths: paths)
        guard let removed = servers.removeValue(forKey: name) else { return }
        await auth.signOut(server: removed)
        try MCPGatewayRegistry.save(servers, paths: paths)
        outcome = "Removed \(name) from OpenAccs."
        await refresh()
    }

    static let demoRows: [Row] = [
        Row(server: GatewayServer(name: "stripe", url: "https://mcp.stripe.com"), status: .needsSignIn),
        Row(server: GatewayServer(name: "linear", url: "https://mcp.linear.app/mcp"), status: .connected(expiresAt: Date().addingTimeInterval(3600))),
        Row(server: GatewayServer(name: "sentry", url: "https://mcp.sentry.dev/mcp"), status: .connected(expiresAt: Date().addingTimeInterval(3600))),
        Row(server: GatewayServer(name: "notion", url: "https://mcp.notion.com/mcp"), status: .connected(expiresAt: Date().addingTimeInterval(3600))),
        Row(server: GatewayServer(name: "wai-company", url: "https://waiwai.is/api/mcp/company", headersHelper: "helper"), status: .headerAuth),
        Row(server: GatewayServer(name: "openaiDeveloperDocs", url: "https://developers.openai.com/mcp", authMode: .publicAccess), status: .publicServer),
    ]
}
