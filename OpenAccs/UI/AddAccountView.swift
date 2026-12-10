import SwiftUI
import OpenAccsCore

/// Adds one account inside the popover, in Bauspiel style.
struct AddAccountView: View {
    let provider: Provider
    let model: any PanelModel
    let done: () -> Void

    @State private var label = ""
    @State private var key = ""
    @State private var region = "global"
    @State private var task: Task<Void, Never>?
    @State private var waiting: String?
    @State private var failure: String?
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            add
            if let failure {
                HStack(alignment: .top, spacing: 8) {
                    NeedSign(size: 14).padding(.top, 1)
                    Text(failure)
                        .bauspiel(Bauspiel.Typography.note)
                        .foregroundStyle(Bauspiel.Palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .padding(.bottom, 18)
        .background(Bauspiel.Palette.page)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button {
                task?.cancel()
                done()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .bold))
            }
            .buttonStyle(IconBlockButtonStyle(size: 26))
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Back")
            LabelText("Add \(provider.displayName)", role: Bauspiel.Typography.heading)
                .foregroundStyle(Bauspiel.Palette.ink)
        }
    }

    @ViewBuilder private var add: some View {
        switch provider {
        case .claude:
            VStack(alignment: .leading, spacing: 8) {
                Text("Already signed in to Claude?")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Bauspiel.Palette.ink)
                Text("Add your Personal and Team memberships with their own limits.")
                    .bauspiel(Bauspiel.Typography.note)
                    .foregroundStyle(Bauspiel.Palette.grey)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    start("Reading memberships…") { try await model.importClaudeMemberships(nil) }
                } label: {
                    LabelText("Discover memberships", role: Bauspiel.Typography.smallLabel)
                }
                .buttonStyle(SoftButtonStyle(compact: true))
                .disabled(waiting != nil)
            }
            Rectangle().fill(Bauspiel.Palette.soft).frame(height: 1.5)
            BauspielField(title: "Name", text: $label, prompt: "Work", focused: $fieldFocused)
                .disabled(waiting != nil)
                .onAppear { fieldFocused = true }
            hints {
                Hint("envelope", "In the new Claude window choose **Continue with email** and type the code.")
                Hint("exclamationmark.triangle", "Avoid Google sign-in while another Claude is open.")
                Hint("externaldrive", "Each Claude profile also downloads ~12 GB for Cowork.")
            }
            action("Open Claude", disabled: label.trimmingCharacters(in: .whitespaces).isEmpty, waiting: "Opening Claude…") {
                try await model.addClaude(label: label.trimmingCharacters(in: .whitespaces))
            }
        case .codex:
            hints {
                Hint("safari", "Sign in in the browser that opens.")
                Hint("person.crop.circle", "Pick the account you want.")
                Hint("macwindow.on.rectangle", "Each account opens in its own window.")
            }
            action("Sign in with ChatGPT", waiting: "Waiting for the browser…") { try await model.addCodex() }
        case .antigravity:
            hints {
                Hint("person.crop.circle", "Open Antigravity and sign in with the Google account you want to add.")
                Hint("gauge.with.dots.needle.50percent", "Gemini 4 Neon shares the five-hour and weekly Gemini limits.")
            }
            action("Add signed-in account", waiting: "Reading Antigravity…") { try await model.addAntigravity() }
        case .grok:
            grok
        case .kimi:
            keyForm(
                hint: region == "china"
                    ? "Create a Kimi Code key at [kimi.com/code/console](https://www.kimi.com/code/console)."
                    : "Create a Kimi Code key at [kimi.ai/code/console](https://www.kimi.ai/code/console)."
            ) { try await model.addKimi(key: $0, region: $1) }
        case .zai:
            keyForm(
                hint: region == "china"
                    ? "Create a key at [open.bigmodel.cn](https://open.bigmodel.cn)."
                    : "Create a key at [z.ai/manage-apikey](https://z.ai/manage-apikey/apikey-list)."
            ) { try await model.addZai(key: $0, region: $1) }
        }
    }

    private var grok: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                LabelText("Grok Bot app", role: Bauspiel.Typography.smallLabel)
                    .foregroundStyle(Bauspiel.Palette.grey)
                Text("Reads the weekly usage Grok Bot keeps on this Mac. No sign-in.")
                    .bauspiel(Bauspiel.Typography.note)
                    .foregroundStyle(Bauspiel.Palette.grey)
                    .fixedSize(horizontal: false, vertical: true)
                if model.grokBotAccounts.isEmpty {
                    Text("Open Grok Bot and sign in first.")
                        .bauspiel(Bauspiel.Typography.note)
                        .foregroundStyle(Bauspiel.Palette.grey)
                } else {
                    ForEach(model.grokBotAccounts, id: \.self) { account in
                        HStack {
                            Text(account)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(Bauspiel.Palette.ink)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button { start(nil) { try await model.addGrokBot(account: account) } } label: {
                                LabelText("Add", role: Bauspiel.Typography.smallLabel)
                            }
                            .buttonStyle(SoftButtonStyle(compact: true))
                            .disabled(waiting != nil)
                        }
                    }
                }
            }
            Rectangle().fill(Bauspiel.Palette.soft).frame(height: 1.5)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    LabelText("Grok CLI", role: Bauspiel.Typography.smallLabel)
                        .foregroundStyle(Bauspiel.Palette.grey)
                    BlockChip(text: "Experimental")
                }
                Text("SuperGrok and Grok Build usage through the official grok CLI. Sign in in the browser that opens.")
                    .bauspiel(Bauspiel.Typography.note)
                    .foregroundStyle(Bauspiel.Palette.grey)
                    .fixedSize(horizontal: false, vertical: true)
                action("Sign in", waiting: "Waiting for the browser…") { try await model.addGrokCLI() }
            }
        }
    }

    private func keyForm(hint: LocalizedStringKey, add: @escaping @MainActor (String, String) async throws -> Void) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                BauspielField(title: "API key", text: $key, prompt: "Paste your key", secure: true, focused: $fieldFocused)
                    .disabled(waiting != nil)
                    .onAppear { fieldFocused = true }
                BlockSwitcher(options: ["global", "china"], selection: $region) { $0 == "global" ? "Global" : "China" }
            }
            hints { Hint("key", hint) }
            let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
            action("Add", disabled: trimmed.isEmpty, waiting: "Checking the key…") { try await add(trimmed, region) }
        }
    }

    private func hints(@ViewBuilder _ lines: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) { lines() }
    }

    @ViewBuilder
    private func action(_ title: String, disabled: Bool = false, waiting text: String,
                        _ work: @escaping @MainActor () async throws -> Void) -> some View {
        HStack(spacing: 10) {
            if let waiting {
                WorkingDots(size: 16)
                Text(waiting)
                    .bauspiel(Bauspiel.Typography.note)
                    .foregroundStyle(Bauspiel.Palette.grey)
                Spacer()
                Button {
                    task?.cancel()
                    self.waiting = nil
                } label: {
                    LabelText("Cancel", role: Bauspiel.Typography.smallLabel)
                }
                .buttonStyle(BauspielQuietButtonStyle())
            } else {
                Spacer()
                Button { start(text, work) } label: { LabelText(title) }
                    .buttonStyle(InkButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(disabled)
            }
        }
    }

    private func start(_ text: String?, _ work: @escaping @MainActor () async throws -> Void) {
        failure = nil
        waiting = text
        task = Task {
            do {
                try await work()
                done()
            } catch {
                if !Task.isCancelled, !(error is CancellationError) { failure = error.localizedDescription }
            }
            if !Task.isCancelled { waiting = nil }
        }
    }
}

private struct Hint: View {
    let symbol: String
    let text: Text

    init(_ symbol: String, _ text: LocalizedStringKey) {
        self.symbol = symbol
        self.text = Text(text)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Bauspiel.Palette.grey)
                .frame(width: 16)
            text
                .bauspiel(Bauspiel.Typography.note)
                .foregroundStyle(Bauspiel.Palette.ink)
                .tint(Bauspiel.Palette.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
