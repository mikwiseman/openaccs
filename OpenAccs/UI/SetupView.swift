import SwiftUI
import SetupKit

/// Shared instructions, skills, tools, permissions, and history on one flat Bauspiel page.
struct SetupView: View {
    let model: SetupModel
    @State private var expanded: Set<SetupArea> = []
    @State private var reviewing: Set<String>?
    @State private var showsHistory = false
    @State private var autonomyPlan: [SetupChange]?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var ready: Bool { model.changes.isEmpty && model.attention.isEmpty }

    var body: some View {
        BlockPage {
            VStack(alignment: .leading, spacing: 6) {
                LabelText("setup", role: Bauspiel.Typography.display)
                    .foregroundStyle(Bauspiel.Palette.ink)
                Text(model.report(.antigravity) == nil
                     ? "Shared instructions, skills, and tools in Claude and Codex."
                     : "Shared instructions, skills, and tools across Claude, Codex, and Antigravity.")
                    .bauspiel(Bauspiel.Typography.note)
                    .foregroundStyle(Bauspiel.Palette.grey)
            }

            if model.isScanning || model.isApplying {
                HStack(spacing: 10) {
                    WorkingDots(size: 16)
                    Text(model.isApplying ? "Applying changes…" : "Checking your setup…")
                        .bauspiel(Bauspiel.Typography.note)
                        .foregroundStyle(Bauspiel.Palette.grey)
                }
                .padding(.horizontal, 4)
            } else if !model.changes.isEmpty {
                let count = model.reports.recommendedChanges.count
                AttentionBanner(
                    heading: count > 0 ? "\(count) \(count == 1 ? "update" : "updates") ready" : "review setup",
                    message: "Choose what to share across your tools. Every change can be undone."
                ) {
                    Button {
                        reviewing = Self.defaultSelection(model)
                    } label: {
                        LabelText("Review")
                    }
                    .buttonStyle(InkButtonStyle())
                }
            }

            if !model.reports.isEmpty {
                BlockSection("Shared") {
                    ForEach(Array(model.reports.enumerated()), id: \.element.area) { index, report in
                        if index > 0 { BlockDivider(inset: 56) }
                        ExpandableAreaRow(
                            report: report,
                            isExpanded: expanded.contains(report.area),
                            onToggle: {
                                withAnimation(reduceMotion ? nil : Bauspiel.Motion.slide) {
                                    if expanded.contains(report.area) {
                                        expanded.remove(report.area)
                                    } else {
                                        expanded.insert(report.area)
                                    }
                                }
                            },
                            onEditInstructions: report.area == .instructions ? { openWindow(id: "instructions") } : nil,
                            onChooseConflict: report.attention.first(where: { $0.fixes.count > 1 }).map { _ in
                                { reviewing = [] }
                            }
                        )
                    }
                }
                .disabled(model.isApplying)
            }

            BlockSection("Controls") {
                BlockRow(title: "Permissions", detail: "Set default autonomy across Claude and Codex.", symbol: "lock.shield") {
                    Menu {
                        ForEach(DefaultsSetup.Autonomy.allCases, id: \.self) { level in
                            Button(level.rawValue.capitalized) {
                                autonomyPlan = model.autonomyChanges(to: level)
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            LabelText("Choose", role: Bauspiel.Typography.smallLabel)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundStyle(Bauspiel.Palette.ink)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: Bauspiel.Radius.block, style: .continuous)
                                .fill(Bauspiel.Palette.page)
                        )
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .fixedSize()
                }
                BlockDivider(inset: 56)
                BlockRow(
                    title: "History",
                    detail: model.history.isEmpty
                        ? "No setup changes applied yet."
                        : "\(model.history.count) \(model.history.count == 1 ? "change" : "changes") saved. Undo anytime.",
                    symbol: "clock.arrow.circlepath"
                ) {
                    Button { showsHistory = true } label: { LabelText("View", role: Bauspiel.Typography.smallLabel) }
                        .buttonStyle(SoftButtonStyle(compact: true))
                        .disabled(model.history.isEmpty)
                }
            }

            if let outcome = model.outcome.first {
                Text(outcome)
                    .bauspiel(Bauspiel.Typography.note)
                    .foregroundStyle(Bauspiel.Palette.grey)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(model.outcome.joined(separator: "\n"))
                    .padding(.horizontal, 4)
            } else if ready && !model.isScanning {
                HStack(spacing: 8) {
                    DoneSign(size: 14)
                    LabelText("everything is in sync", role: Bauspiel.Typography.smallLabel)
                        .foregroundStyle(Bauspiel.Palette.grey)
                }
                .padding(.horizontal, 4)
            }
        }
        .task { await model.refresh() }
        .sheet(isPresented: Binding(get: { reviewing != nil }, set: { if !$0 { reviewing = nil } })) {
            ReviewSheet(model: model, selected: reviewing ?? []) { reviewing = nil }
        }
        .sheet(isPresented: $showsHistory) {
            HistorySheet(model: model) { showsHistory = false }
        }
        .sheet(isPresented: Binding(get: { autonomyPlan != nil }, set: { if !$0 { autonomyPlan = nil } })) {
            ReviewSheet(model: model, selected: Set((autonomyPlan ?? []).map(\.id)), planned: autonomyPlan) { autonomyPlan = nil }
        }
    }

    static func defaultSelection(_ model: SetupModel) -> Set<String> {
        Set(model.reports.recommendedChanges.map(\.id))
    }
}

/// One shared area that expands inline inside the soft block — no secondary Details modal.
private struct ExpandableAreaRow: View {
    let report: AreaReport
    let isExpanded: Bool
    let onToggle: () -> Void
    let onEditInstructions: (() -> Void)?
    let onChooseConflict: (() -> Void)?

    private var isSynced: Bool { report.changes.isEmpty && report.attention.isEmpty }
    private var title: String { report.area == .mcp ? "Tools" : report.area.title }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Button(action: { if !report.items.isEmpty { onToggle() } }) {
                    HStack(spacing: 12) {
                        Group {
                            if isSynced {
                                DoneSign(size: 18)
                            } else {
                                NeedSign(size: 18)
                            }
                        }
                        .frame(width: Bauspiel.Size.iconBlock, height: Bauspiel.Size.iconBlock)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(title)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Bauspiel.Palette.ink)
                            Text(report.summary)
                                .bauspiel(Bauspiel.Typography.note)
                                .foregroundStyle(Bauspiel.Palette.grey)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let onEditInstructions {
                    Button(action: onEditInstructions) {
                        LabelText("Edit", role: Bauspiel.Typography.smallLabel)
                    }
                    .buttonStyle(SoftButtonStyle(compact: true))
                } else if let onChooseConflict {
                    Button(action: onChooseConflict) {
                        LabelText("Choose", role: Bauspiel.Typography.smallLabel)
                    }
                    .buttonStyle(SoftButtonStyle(compact: true))
                }

                if !report.items.isEmpty {
                    Button(action: onToggle) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Bauspiel.Palette.grey)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isExpanded ? "Collapse \(title)" : "Expand \(title)")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(minHeight: 50)

            if isExpanded && !report.items.isEmpty {
                VStack(spacing: 0) {
                    ForEach(report.items) { item in
                        HStack(spacing: 8) {
                            Text(item.name)
                                .bauspiel(Bauspiel.Typography.note)
                                .foregroundStyle(Bauspiel.Palette.ink)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 8)
                            if let note = item.note {
                                Text(note)
                                    .bauspiel(Bauspiel.Typography.meta)
                                    .foregroundStyle(Bauspiel.Palette.grey)
                                    .lineLimit(1)
                            }
                            PresenceMark(presence: item.claude, product: "Claude")
                            PresenceMark(presence: item.codex, product: "Codex")
                            if let google = item.antigravity {
                                PresenceMark(presence: google, product: "Antigravity")
                            }
                        }
                        .padding(.leading, 56)
                        .padding(.trailing, 18)
                        .padding(.vertical, 5)
                    }
                }
                .padding(.bottom, 8)
            }
        }
    }
}

/// Geometric presence indicator per tool: filled dot = same, yellow triangle = differs/waiting, hollow = missing.
private struct PresenceMark: View {
    let presence: SetupItem.Presence
    let product: String

    var body: some View {
        Group {
            switch presence {
            case .same:
                Circle().fill(Bauspiel.Palette.green).frame(width: 7, height: 7)
            case .waiting, .differs:
                NeedSign(size: 11)
            case .missing:
                Circle().strokeBorder(Bauspiel.Palette.edge, lineWidth: 1.2).frame(width: 7, height: 7)
            case .notShared:
                Rectangle().fill(Bauspiel.Palette.edge).frame(width: 6, height: 1.5)
            }
        }
        .frame(width: 14, height: 14)
        .help("\(product): \(spoken)")
        .accessibilityLabel("\(product): \(spoken)")
    }

    private var spoken: String {
        switch presence {
        case .same: "same"
        case .waiting: "waiting"
        case .differs: "differs"
        case .missing: "missing"
        case .notShared: "not shared"
        }
    }
}

/// Review and apply selected setup changes, in Bauspiel style.
struct ReviewSheet: View {
    let model: SetupModel
    @State var selected: Set<String>
    var planned: [SetupChange]? = nil
    let close: () -> Void

    private var changes: [SetupChange] { planned ?? model.changes }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                LabelText("review changes", role: Bauspiel.Typography.title)
                    .foregroundStyle(Bauspiel.Palette.ink)
                Text("Choose what to share. Every change can be undone in History.")
                    .bauspiel(Bauspiel.Typography.note)
                    .foregroundStyle(Bauspiel.Palette.grey)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(SetupArea.allCases, id: \.self) { area in
                        let areaChanges = self.changes.filter { $0.area == area }
                        if !areaChanges.isEmpty {
                            BlockSection(area == .mcp ? "Tools" : area.title) {
                                ForEach(Array(areaChanges.enumerated()), id: \.element.id) { index, change in
                                    if index > 0 { BlockDivider(inset: 44) }
                                    ChangeRow(change: change, isOn: binding(change))
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 10)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(minHeight: 260)

            HStack {
                Button { close() } label: { LabelText("Cancel") }
                    .buttonStyle(BauspielQuietButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button {
                    let chosen = changes.filter { selected.contains($0.id) }
                    close()
                    Task { await model.applyChanges(chosen) }
                } label: {
                    LabelText(selected.isEmpty ? "Apply" : "Apply \(selected.count)")
                }
                .buttonStyle(InkButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(selected.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 560, height: 520)
        .background(Bauspiel.Palette.page)
    }

    private func binding(_ change: SetupChange) -> Binding<Bool> {
        Binding(get: { selected.contains(change.id) }, set: { on in
            if on {
                for entry in model.attention where entry.item.fixes.contains(change.id) { selected.subtract(entry.item.fixes) }
                selected.insert(change.id)
                selected = changes.includingRequirements(selected)
            } else {
                selected.remove(change.id)
                while let other = changes.first(where: { selected.contains($0.id) && !$0.requires.allSatisfy(selected.contains) }) {
                    selected.remove(other.id)
                }
            }
        })
    }
}

private struct ChangeRow: View {
    let change: SetupChange
    @Binding var isOn: Bool
    @State private var showDetail = false

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 4) {
                Text(change.title)
                    .bauspiel(Bauspiel.Typography.body)
                    .foregroundStyle(Bauspiel.Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if change.waitsFor == .chatGPT {
                    Text("Skipped while ChatGPT is open. Close it, then apply.")
                        .bauspiel(Bauspiel.Typography.meta)
                        .foregroundStyle(Bauspiel.Palette.grey)
                } else if change.waitsFor != nil {
                    Text("Skipped while that Claude window is open. Close it, then apply.")
                        .bauspiel(Bauspiel.Typography.meta)
                        .foregroundStyle(Bauspiel.Palette.grey)
                }
                if let detail = change.detail, !detail.isEmpty {
                    Button { showDetail.toggle() } label: {
                        LabelText(showDetail ? "Hide details" : "Show details", role: Bauspiel.Typography.smallLabel)
                            .foregroundStyle(Bauspiel.Palette.grey)
                    }
                    .buttonStyle(.plain)
                    if showDetail {
                        ScrollView(.horizontal) {
                            Text(detail)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Bauspiel.Palette.ink)
                                .textSelection(.enabled)
                                .fixedSize()
                                .padding(8)
                        }
                        .frame(maxHeight: 180)
                        .background(
                            RoundedRectangle(cornerRadius: Bauspiel.Radius.block, style: .continuous)
                                .fill(Bauspiel.Palette.page)
                        )
                    }
                }
            }
        }
        .toggleStyle(BlockCheckboxStyle())
    }
}

/// Applied changes, newest first, each with Undo.
private struct HistorySheet: View {
    let model: SetupModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            LabelText("history", role: Bauspiel.Typography.title)
                .foregroundStyle(Bauspiel.Palette.ink)

            ScrollView {
                BlockSection {
                    ForEach(Array(model.history.reversed().enumerated()), id: \.element.id) { index, entry in
                        if index > 0 { BlockDivider(inset: 16) }
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.title)
                                    .bauspiel(Bauspiel.Typography.body)
                                    .foregroundStyle(Bauspiel.Palette.ink)
                                Text("\(entry.date.formatted(date: .abbreviated, time: .shortened))  \(entry.area == .mcp ? "Tools" : entry.area.title)")
                                    .bauspiel(Bauspiel.Typography.meta)
                                    .foregroundStyle(Bauspiel.Palette.grey)
                                if let failed = model.failedUndo, failed.id == entry.id {
                                    HStack(spacing: 6) {
                                        NeedSign(size: 12)
                                        Text(failed.reason)
                                            .bauspiel(Bauspiel.Typography.meta)
                                            .foregroundStyle(Bauspiel.Palette.ink)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    .padding(.top, 2)
                                }
                            }
                            Spacer(minLength: 12)
                            if entry.undoneAt != nil {
                                Text("undone")
                                    .bauspiel(Bauspiel.Typography.meta)
                                    .foregroundStyle(Bauspiel.Palette.grey)
                            } else {
                                Button { Task { await model.undo(entry.id) } } label: {
                                    LabelText("Undo", role: Bauspiel.Typography.smallLabel)
                                }
                                .buttonStyle(SoftButtonStyle(compact: true))
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    }
                }
            }
            .frame(minHeight: 240)

            HStack {
                Text("Kept 90 days. Previous files stay in Backups.")
                    .bauspiel(Bauspiel.Typography.meta)
                    .foregroundStyle(Bauspiel.Palette.grey)
                Spacer()
                Button { close() } label: { LabelText("Done") }
                    .buttonStyle(InkButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 520, height: 420)
        .background(Bauspiel.Palette.page)
    }
}
