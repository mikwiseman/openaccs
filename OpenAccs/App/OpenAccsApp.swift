import SwiftUI
import OpenAccsCore
import SetupKit

@main
@MainActor
enum Main {
    static func main() {
        // Apps and CLIs we launch inherit our environment; never pass another profile's config folder on.
        ProcessRunner.scrubOwnEnvironment()
        // `openaccs …` asks the running app and exits; it never creates the app's UI.
        if CLI.isRequested(CommandLine.arguments) { exit(CLI.run(CommandLine.arguments)) }
        OpenAccsApp.main()
    }
}

struct OpenAccsApp: App {
    @State private var model: any PanelModel
    @State private var gateway = MCPGatewayController.shared
    @State private var setup = SetupModel(
        context: { SetupService.context() },
        scan: OneSetup.scan,
        onApplied: { await MCPGatewayController.shared.refresh() }
    )

    init() {
        Snapshot.runIfRequested(live: { AppModel(readOnly: $0) })
        _model = State(initialValue: Self.makeModel())
    }

    @MainActor static func makeModel() -> any PanelModel {
        let model = AppModel()
        MCPGatewayController.shared.startIfNeeded()
        ControlHandler.start(model: model, gateway: MCPGatewayController.shared)
        _ = AppUpdater.shared   // starts the daily update check
        return model
    }

    var body: some Scene {
        MenuBarExtra {
            PanelView(model: model)
        } label: {
            MenuBarIcon(usage: model.menuBarUsage)
        }
        .menuBarExtraStyle(.window)
        Settings {
            SettingsWindow(model: model, updater: AppUpdater.shared, setup: setup, gateway: gateway)
        }
        Window("Instructions", id: "instructions") {
            InstructionsView(model: InstructionsModel(context: { SetupService.context() }))
        }
        .defaultSize(width: 900, height: 620)
    }
}
