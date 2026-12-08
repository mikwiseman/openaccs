import SwiftUI
import SetupKit

/// Your instructions, and the files other people publish: read them, adopt rules from them, or write yours.
struct InstructionsView: View {
    @State var model: InstructionsModel
    @State private var selection: String? = "yours"
    @State private var writing = false

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section("Yours") {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Your instructions")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Bauspiel.Palette.ink)
                        Text(model.saved.isEmpty ? "None yet" : InstructionsModel.measure(model.saved))
                            .bauspiel(Bauspiel.Typography.meta)
                            .foregroundStyle(Bauspiel.Palette.grey)
                    }
                    .tag("yours")
                }
                Section("Gallery") {
                    if model.feedFailed {
                        Button { Task { await model.loadFeed() } } label: {
                            LabelText("Try again", role: Bauspiel.Typography.smallLabel)
                        }
                        .buttonStyle(SoftButtonStyle(compact: true))
                    }
                    ForEach(model.entries) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.author)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Bauspiel.Palette.ink)
                                .lineLimit(1)
                            Text("\(entry.kind == "personal" ? "Personal" : "Project")  \(entry.license ?? "no license")")
                                .bauspiel(Bauspiel.Typography.meta)
                                .foregroundStyle(Bauspiel.Palette.grey)
                        }
                        .tag(entry.id)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Bauspiel.Palette.page)
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Button { writing = true } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "wand.and.stars")
                                .font(.system(size: 11, weight: .semibold))
                            LabelText("Write mine", role: Bauspiel.Typography.smallLabel)
                        }
                    }
                    .buttonStyle(SoftButtonStyle(compact: true))
                    Spacer()
                }
                .padding(12)
                .background(Bauspiel.Palette.page)
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 230)
        } detail: {
            if selection == "yours" || selection == nil {
                YoursView(model: model)
            } else if let entry = model.entries.first(where: { $0.id == selection }) {
                EntryView(model: model, entry: entry)
            }
        }
        .background(Bauspiel.Palette.page)
        .tint(Bauspiel.Palette.ink)
        .frame(minWidth: 820, minHeight: 560)
        .task {
            model.load()
            await model.loadFeed()
        }
        .sheet(isPresented: $writing) { WizardView(model: model) { writing = false } }
        .sheet(isPresented: Binding(get: { model.proposal != nil }, set: { if !$0 { model.proposal = nil } })) {
            ProposalView(model: model)
        }
    }
}

/// The one file, editable. Saving goes through Setup, so it can be undone from History.
private struct YoursView: View {
    @Bindable var model: InstructionsModel

    var body: some View {
        VStack(spacing: 0) {
            TextEditor(text: $model.draft)
                .font(.system(size: 12.5, design: .monospaced))
                .foregroundStyle(Bauspiel.Palette.ink)
                .scrollContentBackground(.hidden)
                .padding(16)
                .background(Bauspiel.Palette.page)
            Rectangle().fill(Bauspiel.Palette.soft).frame(height: 1.5)
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    if let message = model.message {
                        HStack(spacing: 6) {
                            NeedSign(size: 12)
                            Text(message).foregroundStyle(Bauspiel.Palette.ink)
                        }
                    }
                    Text("\(InstructionsModel.measure(model.draft))  Claude and Codex read this")
                        .foregroundStyle(Bauspiel.Palette.grey)
                    let one = InstructionsModel.oneProductLines(model.draft)
                    if one > 0 {
                        HStack(spacing: 6) {
                            NeedSign(size: 11)
                            Text("\(one) line\(one == 1 ? "" : "s") name only Claude or only Codex.")
                                .foregroundStyle(Bauspiel.Palette.ink)
                        }
                    }
                }
                .bauspiel(Bauspiel.Typography.meta)
                Spacer()
                Button { model.load() } label: { LabelText("Revert") }
                    .buttonStyle(SoftButtonStyle())
                    .disabled(!model.isEdited && model.message == nil)
                Button { model.save(model.draft) } label: { LabelText("Save") }
                    .buttonStyle(InkButtonStyle())
                    .keyboardShortcut("s")
                    .disabled(!model.isEdited)
            }
            .padding(14)
            .background(Bauspiel.Palette.page)
        }
        .navigationTitle("Your instructions")
    }
}

/// Someone else's file as rules to tick, with what its license allows.
private struct EntryView: View {
    let model: InstructionsModel
    let entry: InstructionsModel.Entry
    @State private var picked: Set<Int> = []

    var body: some View {
        let text = model.texts[entry.id]
        let rules = text.map(InstructionsModel.rules) ?? []
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                LabelText(entry.title, role: Bauspiel.Typography.heading)
                    .foregroundStyle(Bauspiel.Palette.ink)
                Text(entry.note)
                    .bauspiel(Bauspiel.Typography.note)
                    .foregroundStyle(Bauspiel.Palette.grey)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Text(entry.author)
                    Text(entry.license ?? "No license given")
                    if let text { Text(InstructionsModel.measure(text)) }
                    Spacer()
                    Link("Open on GitHub", destination: entry.source)
                        .foregroundStyle(Bauspiel.Palette.ink)
                }
                .bauspiel(Bauspiel.Typography.meta)
                .foregroundStyle(Bauspiel.Palette.grey)
            }
            .padding(18)
            .background(Bauspiel.Palette.page)

            Rectangle().fill(Bauspiel.Palette.soft).frame(height: 1.5)

            if text == nil {
                WorkingDots(size: 20).frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Bauspiel.Palette.page)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(rules.indices, id: \.self) { i in
                            if entry.adopt == .read {
                                Text(rules[i])
                                    .bauspiel(Bauspiel.Typography.body)
                                    .foregroundStyle(Bauspiel.Palette.ink)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentBlock(padding: 12)
                            } else {
                                Toggle(isOn: Binding(get: { picked.contains(i) }, set: { on in if on { picked.insert(i) } else { picked.remove(i) } })) {
                                    Text(rules[i])
                                        .bauspiel(Bauspiel.Typography.body)
                                        .foregroundStyle(Bauspiel.Palette.ink)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .toggleStyle(BlockCheckboxStyle())
                                .contentBlock(padding: 12)
                            }
                        }
                    }
                    .padding(18)
                }
                .background(Bauspiel.Palette.page)
            }

            Rectangle().fill(Bauspiel.Palette.soft).frame(height: 1.5)

            HStack(spacing: 10) {
                if let message = model.message {
                    HStack(spacing: 6) {
                        NeedSign(size: 12)
                        Text(message).bauspiel(Bauspiel.Typography.meta).foregroundStyle(Bauspiel.Palette.ink)
                    }
                } else {
                    switch entry.adopt {
                    case .read:
                        Text("No license given: read only.").bauspiel(Bauspiel.Typography.meta).foregroundStyle(Bauspiel.Palette.grey)
                    case .use, .rules:
                        Text("Adopt merges the rules into your file with your Claude Code, in your words.")
                            .bauspiel(Bauspiel.Typography.meta).foregroundStyle(Bauspiel.Palette.grey)
                    }
                }
                Spacer()
                if model.merging { WorkingDots(size: 16) }
                if entry.adopt == .use, let text {
                    Button { model.proposal = text } label: { LabelText("Use this file") }
                        .buttonStyle(SoftButtonStyle())
                }
                if entry.adopt != .read {
                    Button {
                        let chosen = picked.sorted().map { rules[$0] }
                        Task { await model.adopt(chosen, from: entry.author) }
                    } label: {
                        LabelText(picked.isEmpty ? "Adopt" : "Adopt \(picked.count) rule\(picked.count == 1 ? "" : "s")")
                    }
                    .buttonStyle(InkButtonStyle())
                    .disabled(picked.isEmpty || model.merging)
                }
            }
            .padding(14)
            .background(Bauspiel.Palette.page)
        }
        .task(id: entry.id) {
            picked = []
            await model.text(of: entry)
        }
        .navigationTitle(entry.author)
    }
}

/// What saving would change, before it does.
private struct ProposalView: View {
    @Bindable var model: InstructionsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            LabelText("your instructions after this", role: Bauspiel.Typography.title)
                .foregroundStyle(Bauspiel.Palette.ink)
            if let proposal = model.proposal {
                Text(InstructionsModel.measure(proposal))
                    .bauspiel(Bauspiel.Typography.meta)
                    .foregroundStyle(Bauspiel.Palette.grey)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(InstructionsSetup.lineDiff(model.draft, proposal, context: 2, limit: 400)
                            .split(separator: "\n", omittingEmptySubsequences: false).enumerated()), id: \.offset) { _, line in
                            Text(line.isEmpty ? " " : String(line))
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(line.hasPrefix("+ ") ? Bauspiel.Palette.green : line.hasPrefix("- ") ? Bauspiel.Palette.red : Bauspiel.Palette.ink)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .textSelection(.enabled)
                    .padding(12)
                }
                .contentBlock(padding: 0)
            }
            HStack {
                Button { model.proposal = nil } label: { LabelText("Cancel") }
                    .buttonStyle(BauspielQuietButtonStyle())
                    .keyboardShortcut(.cancelAction)
                if let message = model.message {
                    Text(message).bauspiel(Bauspiel.Typography.meta).foregroundStyle(Bauspiel.Palette.ink)
                }
                Spacer()
                Button { if let p = model.proposal { model.save(p) } } label: { LabelText("Save") }
                    .buttonStyle(InkButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 640, height: 560)
        .background(Bauspiel.Palette.page)
    }
}

/// Six questions, each answer a fixed sentence: a short file, instantly, with no model in the loop.
struct WizardView: View {
    let model: InstructionsModel
    let close: () -> Void
    @State private var name = NSFullUserName().split(separator: " ").first.map(String.init) ?? ""
    @State private var builds: Set<String> = []
    @State private var stack = ""
    @State private var talk: Set<String> = ["short"]
    @State private var language = ""
    @State private var work: Set<String> = ["smallest", "simplest"]
    @State private var proof: Set<String> = ["run"]
    @State private var never: Set<String> = ["git", "invent"]

    static let buildChoices = [("mac", "Mac and iPhone apps"), ("web", "web apps"), ("backend", "backend services"),
                               ("data", "data and ML"), ("tools", "scripts and tools")]
    static let talkChoices = [("short", "Short, answer first"), ("thorough", "Thorough")]
    static let workChoices = [("smallest", "Smallest change"), ("simplest", "Simplest thing first"),
                              ("pushback", "Push back once"), ("ask", "Ask before big changes")]
    static let proofChoices = [("tests", "Tests"), ("run", "Run it and look"), ("screenshot", "Screenshot the UI")]
    static let neverChoices = [("git", "Destructive git"), ("commit", "Commit unless asked"), ("deps", "New dependencies"),
                               ("shims", "Compatibility shims"), ("invent", "Invented facts"), ("dashes", "Em dashes")]

    var body: some View {
        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(spacing: 12) {
                        BauspielField(title: "Your name", text: $name)
                        BauspielField(title: "Reply in", text: $language, prompt: "Any language")
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        LabelText("You build", role: Bauspiel.Typography.smallLabel).foregroundStyle(Bauspiel.Palette.grey)
                        chips(Self.buildChoices, $builds)
                        BauspielField(title: "Your stack", text: $stack, prompt: "Swift, TypeScript, Postgres")
                    }
                    chipGroup("How they talk", Self.talkChoices, $talk)
                    chipGroup("How they work", Self.workChoices, $work)
                    chipGroup("Proof of done", Self.proofChoices, $proof)
                    chipGroup("Never", Self.neverChoices, $never)
                }
                .padding(20)
            }
            .frame(width: 390)

            Rectangle().fill(Bauspiel.Palette.soft).frame(width: 1.5)

            VStack(alignment: .leading, spacing: 12) {
                LabelText("preview", role: Bauspiel.Typography.heading)
                    .foregroundStyle(Bauspiel.Palette.ink)
                ScrollView {
                    Text(result)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(Bauspiel.Palette.ink)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .contentBlock(padding: 0)
                Text("\(InstructionsModel.measure(result)). Short files work better.")
                    .bauspiel(Bauspiel.Typography.meta)
                    .foregroundStyle(Bauspiel.Palette.grey)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button { close() } label: { LabelText("Cancel") }
                        .buttonStyle(BauspielQuietButtonStyle())
                        .keyboardShortcut(.cancelAction)
                    Spacer()
                    Button {
                        if model.saved.isEmpty {
                            model.proposal = result
                        } else {
                            let rules = InstructionsModel.rules(in: result)
                            Task { await model.adopt(rules, from: "the wizard") }
                        }
                        close()
                    } label: {
                        LabelText(model.saved.isEmpty ? "Use this" : "Merge into mine")
                    }
                    .buttonStyle(InkButtonStyle())
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
        }
        .frame(width: 820, height: 600)
        .background(Bauspiel.Palette.page)
    }

    private func chipGroup(_ title: String, _ choices: [(String, String)], _ picked: Binding<Set<String>>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            LabelText(title, role: Bauspiel.Typography.smallLabel).foregroundStyle(Bauspiel.Palette.grey)
            chips(choices, picked)
        }
    }

    private func chips(_ choices: [(String, String)], _ picked: Binding<Set<String>>) -> some View {
        FlowChips(choices: choices, picked: picked)
    }

    var result: String {
        var lines = ["# How I work", ""]
        if !name.isEmpty { lines.append("I'm \(name). Call me \(name).") }
        let built = Self.buildChoices.filter { builds.contains($0.0) }.map(\.1)
        if !built.isEmpty || !stack.isEmpty {
            lines.append("I build \(built.isEmpty ? "software" : built.joined(separator: ", "))\(stack.isEmpty ? "" : " with \(stack)").")
        }
        lines += ["", "## Talking to me"]
        if talk.contains("short") { lines.append("- Lead with the answer. Keep replies short and cut what I wouldn't miss.") }
        if talk.contains("thorough") { lines.append("- Explain your reasoning in full when a decision matters.") }
        if !language.isEmpty { lines.append("- Reply in \(language).") }
        lines += ["", "## Working"]
        if work.contains("smallest") { lines.append("- Make the smallest change that fully solves the task. Touch only what it needs.") }
        if work.contains("simplest") { lines.append("- Start with the simplest solution that works. Add complexity only for a clear, proven benefit.") }
        if work.contains("pushback") { lines.append("- If you disagree, say why once, with evidence. If I still want my way, do it my way.") }
        if work.contains("ask") { lines.append("- Ask before large refactors, new architecture or anything hard to undo.") }
        if proof.contains("tests") { lines.append("- For a behavior change, write the failing test first, then make it pass.") }
        if proof.contains("run") { lines.append("- Run what you built and check it works before you say it's done.") }
        if proof.contains("screenshot") { lines.append("- For UI, look at a screenshot of the real screen before you say it's done.") }
        let nevers: [String: String] = [
            "git": "Never run destructive git commands (reset --hard, push --force, clean) unless I ask.",
            "commit": "Don't commit or push unless I ask.",
            "deps": "Don't add dependencies without asking.",
            "shims": "No backward-compatibility shims or fallbacks unless I ask.",
            "invent": "Never invent facts, APIs or numbers. Say when you don't know.",
            "dashes": "Don't use em dashes.",
        ]
        let chosen = Self.neverChoices.map(\.0).filter(never.contains).compactMap { nevers[$0] }
        if !chosen.isEmpty { lines += ["", "## Never"] + chosen.map { "- \($0)" } }
        return lines.joined(separator: "\n") + "\n"
    }
}

private struct FlowChips: View {
    let choices: [(String, String)]
    @Binding var picked: Set<String>

    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(choices, id: \.0) { id, label in
                let isOn = picked.contains(id)
                Button {
                    if isOn { picked.remove(id) } else { picked.insert(id) }
                } label: {
                    Text(label)
                        .bauspiel(Bauspiel.Typography.meta)
                        .foregroundStyle(isOn ? Bauspiel.Palette.onInk : Bauspiel.Palette.ink)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: Bauspiel.Radius.block, style: .continuous)
                                .fill(isOn ? Bauspiel.Palette.ink : Bauspiel.Palette.soft)
                        )
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct FlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += row + spacing; row = 0 }
            x += size.width + spacing
            row = max(row, size.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: proposal.width ?? widest, height: y + row)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX { x = bounds.minX; y += row + spacing; row = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: .unspecified)
            x += size.width + spacing
            row = max(row, size.height)
        }
    }
}
