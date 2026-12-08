import SwiftUI
import SetupKit

/// One place to see and sign in to every remote MCP connection shared across Claude, Codex, and Antigravity.
struct ConnectionsView: View {
    let gateway: MCPGatewayController
    let onOpenSetup: () -> Void
    @State private var showingAdd = false

    private var needsSignIn: [MCPGatewayController.Row] {
        gateway.rows.filter { !$0.server.disabled && $0.status == .needsSignIn }
    }

    private var ready: [MCPGatewayController.Row] {
        gateway.rows.filter { !$0.server.disabled && $0.status != .needsSignIn }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("One sign-in, every app.")
                        .font(.system(size: 24, weight: .semibold, design: .rounded))
                    Text("Sign in once here or inside Claude, Codex, or Antigravity.")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                statusBadge
            }

            if gateway.rows.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Spacer(minLength: 8)
                    Text("No remote MCP servers routed yet.")
                        .font(.system(size: 14, weight: .medium))
                    Text("Open Setup to import your remote MCP servers from Claude and Codex, or add a server below.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Open Setup") { onOpenSetup() }
                        .buttonStyle(.glassProminent)
                        .padding(.top, 4)
                    Spacer(minLength: 8)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if !needsSignIn.isEmpty {
                            section("Needs sign-in", rows: needsSignIn)
                        }
                        if !ready.isEmpty {
                            section("Connected", rows: ready)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            if let outcome = gateway.outcome {
                Text(outcome)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 10) {
                    Button("Add server…") { showingAdd = true }
                        .buttonStyle(.glass)
                    Spacer()
                    Button("Refresh") {
                        Task { await gateway.refresh() }
                    }
                    .buttonStyle(.glass)
                }
                .controlSize(.large)
            }
        }
        .padding(24)
        .task { await gateway.refresh() }
        .sheet(isPresented: $showingAdd) {
            AddConnectionSheet(gateway: gateway) { showingAdd = false }
        }
    }

    private var statusBadge: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(gateway.isRunning ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
            Text(gateway.isRunning ? "127.0.0.1:\(String(gateway.port))" : "Starting")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.quaternary.opacity(0.6), in: Capsule())
    }

    private func section(_ title: String, rows: [MCPGatewayController.Row]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            VStack(spacing: 0) {
                ForEach(rows) { row in
                    ConnectionRowView(row: row, gateway: gateway)
                    if row.id != rows.last?.id { Divider().padding(.leading, 22) }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}

private struct ConnectionRowView: View {
    let row: MCPGatewayController.Row
    let gateway: MCPGatewayController

    private var isSigningIn: Bool { gateway.signingIn.contains(row.server.name) }

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(dotColor)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.server.name)
                    .font(.system(size: 13, weight: .medium))
                Text(row.server.host)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if isSigningIn {
                ProgressView().controlSize(.small)
                Button("Cancel") { gateway.cancelSignIn(row.server.name) }
                    .buttonStyle(.borderless)
                    .font(.system(size: 12))
            } else if row.status == .needsSignIn {
                Button("Sign in") { gateway.signIn(row.server.name) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            } else {
                Text(statusLabel)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Menu {
                    if case .connected = row.status {
                        Button("Reconnect") { gateway.signIn(row.server.name) }
                        Button("Sign out") { Task { await gateway.signOut(row.server.name) } }
                        Divider()
                    }
                    Button("Remove", role: .destructive) {
                        Task { try? await gateway.removeServer(row.server.name) }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
        }
        .padding(.vertical, 8)
    }

    private var dotColor: Color {
        switch row.status {
        case .connected: .green
        case .headerAuth, .publicServer: .secondary
        case .needsSignIn: .orange
        }
    }

    private var statusLabel: String {
        switch row.status {
        case .connected: "Connected"
        case .headerAuth: "Header auth"
        case .publicServer: "Public"
        case .needsSignIn: "Sign in"
        }
    }
}

private struct AddConnectionSheet: View {
    let gateway: MCPGatewayController
    let close: () -> Void
    @State private var name = ""
    @State private var url = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add remote MCP server")
                .font(.system(size: 15, weight: .semibold))
            Text("OpenAccs routes this server to Claude, Codex, and Antigravity behind one shared sign-in.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Form {
                TextField("Name", text: $name, prompt: Text("stripe"))
                TextField("URL", text: $url, prompt: Text("https://mcp.stripe.com"))
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            if let error {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
            }
            HStack {
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Spacer()
                Button("Add") {
                    Task {
                        do {
                            try await gateway.addServer(name: name, url: url)
                            close()
                        } catch {
                            self.error = error.localizedDescription
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || url.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
