import SwiftUI

/// Settings window: Connections, Setup, and General on one warm Bauspiel canvas.
struct SettingsWindow: View {
    let model: any PanelModel
    let updater: AppUpdater
    let setup: SetupModel
    let gateway: MCPGatewayController
    @AppStorage("settingsTab") private var storedTab = Pane.connections.rawValue

    enum Pane: String, CaseIterable, Identifiable {
        case connections, setup, general
        var id: Self { self }

        var title: String {
            switch self {
            case .connections: "Connections"
            case .setup: "Setup"
            case .general: "General"
            }
        }
    }

    private var pane: Binding<Pane> {
        Binding(
            get: { Pane(rawValue: storedTab) ?? .connections },
            set: { storedTab = $0.rawValue }
        )
    }

    var body: some View {
        Group {
            switch pane.wrappedValue {
            case .connections:
                ConnectionsView(gateway: gateway, setup: setup)
            case .setup:
                SetupView(model: setup)
            case .general:
                SettingsView(model: model, updater: updater)
            }
        }
        .frame(minWidth: 560, idealWidth: 600, minHeight: 480, idealHeight: 540)
        .background(Bauspiel.Palette.page)
        .tint(Bauspiel.Palette.ink)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Settings", selection: pane) {
                    ForEach(Pane.allCases) { candidate in
                        Text(candidate.title).tag(candidate)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("Settings")
            }
        }
        .navigationTitle("Settings")
        .modifier(WithoutToolbarTitle())
    }
}

/// Compact General preferences: one flat block, zero filler.
struct SettingsView: View {
    let model: any PanelModel
    let updater: AppUpdater

    var body: some View {
        BlockPage {
            LabelText("general", role: Bauspiel.Typography.display)
                .foregroundStyle(Bauspiel.Palette.ink)

            BlockSection("OpenAccs") {
                BlockRow(title: "Launch at login", symbol: "power") {
                    Toggle("Launch at login", isOn: Binding(get: { model.launchAtLogin }, set: { model.launchAtLogin = $0 }))
                        .labelsHidden()
                        .toggleStyle(BlockSwitchStyle())
                }
                BlockDivider(inset: 56)
                BlockRow(
                    title: "Sync pinned Claude chats",
                    detail: "Other windows keep the same pinned chats.",
                    symbol: "pin"
                ) {
                    Toggle("Sync pinned Claude chats", isOn: Binding(get: { model.syncPins }, set: { model.syncPins = $0 }))
                        .labelsHidden()
                        .toggleStyle(BlockSwitchStyle())
                }
                BlockDivider(inset: 56)
                BlockRow(
                    title: "Check for updates automatically",
                    detail: updater.unavailable,
                    symbol: "arrow.triangle.2.circlepath"
                ) {
                    Toggle("Check for updates automatically", isOn: Binding(get: { updater.automaticallyChecks }, set: { updater.automaticallyChecks = $0 }))
                        .labelsHidden()
                        .toggleStyle(BlockSwitchStyle())
                        .disabled(updater.unavailable != nil)
                }
                BlockDivider(inset: 56)
                BlockRow(
                    title: "Version \(AppUpdater.version)",
                    symbol: "shippingbox"
                ) {
                    Button { updater.checkForUpdates() } label: { LabelText("Check now") }
                        .buttonStyle(SoftButtonStyle())
                        .disabled(!updater.canCheckForUpdates)
                }
            }
        }
    }
}
