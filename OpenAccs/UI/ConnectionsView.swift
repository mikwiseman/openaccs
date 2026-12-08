import SwiftUI
import SetupKit

/// One place to sign in once and share remote MCP servers across Claude, Codex, and Antigravity.
struct ConnectionsView: View {
    let gateway: MCPGatewayController
    let setup: SetupModel
    @State private var showingAdd = false

    private var needsSignIn: [MCPGatewayController.Row] {
        gateway.rows.filter { !$0.server.disabled && $0.status == .needsSignIn }
    }

    private var ready: [MCPGatewayController.Row] {
        gateway.rows.filter { !$0.server.disabled && $0.status != .needsSignIn }
    }

    /// Pending Setup changes that wire remote MCP servers through OpenAccs.
    private var pendingRouting: [SetupChange] {
        setup.changes.filter { $0.id.hasPrefix("mcp.gateway.") || $0.id == "antigravity.mcp" }
    }

    var body: some View {
        VStack(spacing: 0) {
            BlockPage {
                VStack(alignment: .leading, spacing: 6) {
                    LabelText("connections", role: Bauspiel.Typography.display)
                        .foregroundStyle(Bauspiel.Palette.ink)
                    Text("Sign in once here or inside Claude, Codex, or Antigravity.")
                        .bauspiel(Bauspiel.Typography.note)
                        .foregroundStyle(Bauspiel.Palette.grey)
                }

                if !pendingRouting.isEmpty {
                    let count = pendingRouting.count
                    AttentionBanner(
                        heading: count == 1 ? "route 1 update" : "route \(count) updates",
                        message: "Point Claude, Codex, and Antigravity at OpenAccs so they share one sign-in."
                    ) {
                        if setup.isApplying {
                            WorkingDots(size: 18)
                        } else {
                            Button {
                                Task { await setup.applyChanges(pendingRouting) }
                            } label: {
                                LabelText("Apply")
                            }
                            .buttonStyle(InkButtonStyle())
                        }
                    }
                }

                if gateway.rows.isEmpty {
                    BlockSection {
                        HStack(spacing: 14) {
                            RowIconBadge(symbol: "link")
                            VStack(alignment: .leading, spacing: 3) {
                                Text("No remote MCP servers yet")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(Bauspiel.Palette.ink)
                                Text("Add a remote server to share one sign-in across Claude, Codex, and Antigravity.")
                                    .bauspiel(Bauspiel.Typography.note)
                                    .foregroundStyle(Bauspiel.Palette.grey)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 12)
                            Button { showingAdd = true } label: { LabelText("Add server") }
                                .buttonStyle(InkButtonStyle())
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 16)
                    }
                } else {
                    if !needsSignIn.isEmpty {
                        BlockSection("Needs sign-in") {
                            ForEach(Array(needsSignIn.enumerated()), id: \.element.id) { index, row in
                                if index > 0 { BlockDivider(inset: 56) }
                                ConnectionRowView(row: row, gateway: gateway, setup: setup)
                            }
                        }
                    }

                    if !ready.isEmpty {
                        BlockSection("Connected") {
                            ForEach(Array(ready.enumerated()), id: \.element.id) { index, row in
                                if index > 0 { BlockDivider(inset: 56) }
                                ConnectionRowView(row: row, gateway: gateway, setup: setup)
                            }
                        }
                    }
                }

                if let message = gateway.outcome ?? setup.outcome.first {
                    Text(message)
                        .bauspiel(Bauspiel.Typography.note)
                        .foregroundStyle(Bauspiel.Palette.grey)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                }
            }

            Rectangle()
                .fill(Bauspiel.Palette.soft)
                .frame(height: 1.5)
                .accessibilityHidden(true)

            HStack(spacing: 12) {
                Button { showingAdd = true } label: { LabelText("Add server") }
                    .buttonStyle(SoftButtonStyle())
                Spacer()
                gatewayStatus
            }
            .padding(.horizontal, 7 * Bauspiel.grid)
            .padding(.vertical, 14)
            .background(Bauspiel.Palette.page)
        }
        .background(Bauspiel.Palette.page)
        .task {
            await gateway.refresh()
            await setup.refresh()
        }
        .sheet(isPresented: $showingAdd) {
            AddConnectionSheet(gateway: gateway, setup: setup) { showingAdd = false }
        }
    }

    private var gatewayStatus: some View {
        HStack(spacing: 6) {
            if gateway.isRunning {
                DoneSign(size: 12)
                Text("127.0.0.1:\(String(gateway.port))")
                    .bauspiel(Bauspiel.Typography.meta)
                    .foregroundStyle(Bauspiel.Palette.grey)
            } else if let error = gateway.startError {
                NeedSign(size: 12)
                Text(error)
                    .bauspiel(Bauspiel.Typography.meta)
                    .foregroundStyle(Bauspiel.Palette.grey)
                    .lineLimit(1)
            } else {
                WorkingDots(size: 14)
                Text("starting")
                    .bauspiel(Bauspiel.Typography.meta)
                    .foregroundStyle(Bauspiel.Palette.grey)
            }
        }
    }
}

private struct ConnectionRowView: View {
    let row: MCPGatewayController.Row
    let gateway: MCPGatewayController
    let setup: SetupModel

    private var isSigningIn: Bool { gateway.signingIn.contains(row.server.name) }

    var body: some View {
        HStack(spacing: 12) {
            leadingSign
                .frame(width: Bauspiel.Size.iconBlock, height: Bauspiel.Size.iconBlock)

            VStack(alignment: .leading, spacing: 2) {
                Text(row.server.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Bauspiel.Palette.ink)
                    .lineLimit(1)
                Text(row.server.host)
                    .bauspiel(Bauspiel.Typography.meta)
                    .foregroundStyle(Bauspiel.Palette.grey)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            if isSigningIn {
                WorkingDots(size: 16)
                Button { gateway.cancelSignIn(row.server.name) } label: { LabelText("Cancel") }
                    .buttonStyle(BauspielQuietButtonStyle())
            } else if row.status == .needsSignIn {
                Button { gateway.signIn(row.server.name) } label: { LabelText("Sign in", role: Bauspiel.Typography.smallLabel) }
                    .buttonStyle(InkButtonStyle(compact: true))
                rowMenu
            } else {
                Text(statusLabel)
                    .bauspiel(Bauspiel.Typography.meta)
                    .foregroundStyle(Bauspiel.Palette.grey)
                rowMenu
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: 48)
    }

    @ViewBuilder
    private var leadingSign: some View {
        if isSigningIn {
            WorkingDots(size: 18)
        } else {
            switch row.status {
            case .connected:
                DoneSign(size: 18)
            case .needsSignIn:
                NeedSign(size: 18)
            case .headerAuth:
                RowIconBadge(symbol: "key.fill")
            case .publicServer:
                RowIconBadge(symbol: "globe")
            }
        }
    }

    private var rowMenu: some View {
        Menu {
            if case .connected = row.status {
                Button("Reconnect") { gateway.signIn(row.server.name) }
                Button("Sign out") { Task { await gateway.signOut(row.server.name) } }
                Divider()
            } else if row.status == .needsSignIn {
                Button("Sign in") { gateway.signIn(row.server.name) }
                Divider()
            }
            Button("Remove", role: .destructive) {
                Task {
                    try? await gateway.removeServer(row.server.name)
                    await setup.refresh()
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Bauspiel.Palette.ink)
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: Bauspiel.Radius.block, style: .continuous)
                        .fill(Bauspiel.Palette.page)
                )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Actions for \(row.server.name)")
    }

    private var statusLabel: String {
        switch row.status {
        case .connected: "connected"
        case .headerAuth: "key"
        case .publicServer: "public"
        case .needsSignIn: "sign in"
        }
    }
}

private struct AddConnectionSheet: View {
    let gateway: MCPGatewayController
    let setup: SetupModel
    let close: () -> Void
    @State private var name = ""
    @State private var url = ""
    @State private var error: String?
    @FocusState private var nameFocused: Bool

    private var canAdd: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty && !url.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                LabelText("add remote server", role: Bauspiel.Typography.title)
                    .foregroundStyle(Bauspiel.Palette.ink)
                Text("Shared across Claude, Codex, and Antigravity behind one sign-in.")
                    .bauspiel(Bauspiel.Typography.note)
                    .foregroundStyle(Bauspiel.Palette.grey)
            }

            VStack(spacing: 14) {
                BauspielField(title: "Name", text: $name, prompt: "stripe", focused: $nameFocused)
                BauspielField(title: "URL", text: $url, prompt: "https://mcp.stripe.com")
            }

            if let error {
                HStack(spacing: 8) {
                    NeedSign(size: 14)
                    Text(error)
                        .bauspiel(Bauspiel.Typography.note)
                        .foregroundStyle(Bauspiel.Palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Button { close() } label: { LabelText("Cancel") }
                    .buttonStyle(BauspielQuietButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button {
                    Task {
                        do {
                            try await gateway.addServer(name: name, url: url)
                            await setup.refresh()
                            close()
                        } catch {
                            self.error = error.localizedDescription
                        }
                    }
                } label: {
                    LabelText("Add")
                }
                .buttonStyle(InkButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(!canAdd)
            }
        }
        .padding(24)
        .frame(width: 420)
        .background(Bauspiel.Palette.page)
        .onAppear { nameFocused = true }
    }
}
