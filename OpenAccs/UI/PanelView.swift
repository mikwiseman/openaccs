import SwiftUI
import OpenAccsCore

/// The menu bar popover: accounts grouped by product on the warm Bauspiel page, then a flat footer.
struct PanelView: View {
    let model: any PanelModel
    @State private var adding: Provider?
    @State private var arranging = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openSettings) private var openSettings
    @AppStorage("settingsTab") private var settingsTab = SettingsWindow.Pane.connections.rawValue
    @State private var listHeight: CGFloat = 0

    init(model: any PanelModel, adding: Provider? = nil, arranging: Bool = false) {
        self.model = model
        _adding = State(initialValue: adding)
        _arranging = State(initialValue: arranging)
    }

    static let width: CGFloat = 340
    /// The account list scrolls past this, so a long list never outgrows a laptop screen.
    static let maxListHeight: CGFloat = 680

    var body: some View {
        Group {
            if arranging {
                ArrangeAccountsView(model: model) { arranging = false }
                    .transition(.opacity)
            } else if let provider = adding {
                AddAccountView(provider: provider, model: model) { adding = nil }
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                list.transition(.move(edge: .leading).combined(with: .opacity))
            }
        }
        .frame(width: Self.width)
        .background(Bauspiel.Palette.page)
        .tint(Bauspiel.Palette.ink)
        .animation(reduceMotion ? nil : Bauspiel.Motion.slide, value: adding)
        .animation(reduceMotion ? nil : Bauspiel.Motion.quick, value: arranging)
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        accounts(now: context.date, proxy: proxy)
                    }
                    .padding(10)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .frame(height: min(listHeight, Self.maxListHeight))

            Rectangle()
                .fill(Bauspiel.Palette.soft)
                .frame(height: 1.5)
                .accessibilityHidden(true)

            footer
        }
    }

    private func accounts(now: Date, proxy: ScrollViewProxy) -> some View {
        let sections = model.panelOrder.groups(model.rows, provider: \.provider)
        return VStack(alignment: .leading, spacing: 2) {
            if let notice = model.notice {
                HStack(alignment: .top, spacing: 8) {
                    NeedSign(size: 14).padding(.top, 1)
                    Text(notice)
                        .bauspiel(Bauspiel.Typography.meta)
                        .foregroundStyle(Bauspiel.Palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentBlock(padding: 0)
                .padding(.bottom, 6)
            }
            ForEach(sections, id: \.0) { section, rows in
                LabelText(section.title, role: Bauspiel.Typography.smallLabel)
                    .foregroundStyle(Bauspiel.Palette.grey)
                    .padding(.horizontal, 10)
                    .padding(.top, section == sections.first?.0 ? 4 : 14)
                    .padding(.bottom, 4)
                    .accessibilityAddTraits(.isHeader)
                ForEach(rows) { row in
                    AccountRow(row: row, model: model, now: now) {
                        Task { withAnimation(reduceMotion ? nil : Bauspiel.Motion.slide) { proxy.scrollTo("reveal \(row.id)") } }
                    } signIn: { row in
                        adding = row.provider
                    }
                    .background { Color.clear.id("reveal \(row.id)").padding(.bottom, -24) }
                }
            }
            if sections.isEmpty { empty }
        }
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                LabelText("add your first account", role: Bauspiel.Typography.heading)
                    .foregroundStyle(Bauspiel.Palette.ink)
                Text("Switch Claude and Codex accounts, or track usage limits.")
                    .bauspiel(Bauspiel.Typography.note)
                    .foregroundStyle(Bauspiel.Palette.grey)
                    .fixedSize(horizontal: false, vertical: true)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 3), spacing: 6) {
                ForEach(Provider.allCases, id: \.self) { provider in
                    Button { adding = provider } label: {
                        LabelText(provider.displayName, role: Bauspiel.Typography.smallLabel)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SoftButtonStyle(compact: true))
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Menu {
                ForEach(Provider.allCases, id: \.self) { provider in
                    Button(provider.displayName) { adding = provider }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .bold))
                    LabelText("Add account", role: Bauspiel.Typography.smallLabel)
                }
                .foregroundStyle(Bauspiel.Palette.ink)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: Bauspiel.Radius.block, style: .continuous)
                        .fill(Bauspiel.Palette.soft)
                )
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()

            Spacer()

            if model.rows.count > 1 {
                Button { arranging = true } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(IconBlockButtonStyle(size: 26))
                .help("Reorder accounts and sections")
                .accessibilityLabel("Arrange")
            }

            Button { model.refresh() } label: {
                if model.isRefreshing {
                    WorkingDots(size: 14)
                } else {
                    Image(systemName: "arrow.trianglehead.2.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                }
            }
            .buttonStyle(IconBlockButtonStyle(size: 26))
            .disabled(model.isRefreshing)
            .help("Refresh limits")
            .accessibilityLabel(model.isRefreshing ? "Refreshing" : "Refresh limits")
            .keyboardShortcut("r")

            Menu {
                Button("Connections…") { showSettings(.connections) }
                Button("Setup…") { showSettings(.setup) }
                Button("General…") { showSettings(.general) }
                    .keyboardShortcut(",")
                Divider()
                Button("Quit OpenAccs") { model.quit() }
                    .keyboardShortcut("q")
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Bauspiel.Palette.ink)
                    .frame(width: 26, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: Bauspiel.Radius.block, style: .continuous)
                            .fill(Bauspiel.Palette.soft)
                    )
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("OpenAccs settings and more")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    /// A menu-bar app isn't frontmost: bring it forward, or the window opens behind others.
    private func showSettings(_ pane: SettingsWindow.Pane) {
        settingsTab = pane.rawValue
        NSApp.activate()
        openSettings()
    }
}
