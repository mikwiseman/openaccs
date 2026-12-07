import SwiftUI
import OpenAccsCore
import ClaudeKit

/// One account: who, how much is left, when it comes back. Click opens or switches.
struct AccountRow: View {
    let row: PanelRow
    let model: any PanelModel
    let now: Date
    /// Scrolls the list so this whole row shows, with the question it just opened.
    let reveal: () -> Void
    /// Reopen sign-in for an expired account or API key.
    let signIn: (PanelRow) -> Void

    @State private var hovering = false
    @State private var confirm: Confirm?
    @State private var renaming = false
    @State private var draft = ""
    @State private var busy = false
    @State private var working: String?
    @State private var task: Task<Void, Never>?
    @State private var failure: String?
    @State private var pulse = 0
    @State private var cliConnection: ClaudeCLIConnectionPlan?
    @FocusState private var nameFocused: Bool

    enum Confirm { case restartClaude, remove }

    private var color: Color { AccountColor.color(row.color) }
    private var meters: [UsageWindow] { UsageText.meters(row.usage, for: row.provider) }
    private var staleNote: String? {
        guard let usage = row.usage else { return nil }
        if row.provider == .claude, now.timeIntervalSince(usage.asOf) > 300 { return "Usage is stale" }
        return UsageText.stale(usage.asOf, now: now)
    }
    private var usageIsUncertain: Bool {
        staleNote != nil || (row.provider == .claude &&
            (row.membership?.verified == false || now.timeIntervalSince(row.usage?.asOf ?? .distantPast) > 300))
    }

    /// Meters and captions start under the label, not under the dot.
    static let indent: CGFloat = 18

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            if !meters.isEmpty {
                let showsResetColumn = meters.contains { $0.resetsAt != nil }
                Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 5) {
                    ForEach(meters, id: \.meterTitle) { Meter(window: $0, now: now, showsResetColumn: showsResetColumn) }
                }
                .padding(.leading, Self.indent)
                // Old numbers fade, so nobody picks an account on a guess.
                .opacity(usageIsUncertain ? 0.5 : 1)
                .allowsHitTesting(false)
            }
            caption.padding(.leading, Self.indent)
            if let confirm {
                confirmation(confirm)
                    .padding(.leading, Self.indent)
                    .padding(.top, 2)
                    .transition(.opacity.combined(with: .offset(y: -4)))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        // The row is a button underneath its content; text lets clicks through, links keep theirs.
        .background {
            Button(action: tap) { Color.clear }
                .buttonStyle(RowButtonStyle(hovering: hovering && confirm == nil && !renaming))
                .accessibilityHidden(true)
        }
        .onHover { hovering = $0 }
        .contextMenu { menu }
        .sheet(item: $cliConnection) { plan in
            ClaudeCLIConnectionView(plan: plan, membershipName: row.label)
        }
        .onChange(of: row.state) { old, new in if old == .idle && new != .idle { pulse += 1 } }
        .onChange(of: row.usage?.asOf) { _, _ in pulse += 1 }
        .onChange(of: confirm) { _, new in if new != nil { reveal() } }
        .animation(.snappy(duration: 0.22), value: confirm)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(spokenSummary)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, tap)
    }

    // MARK: Parts

    private var header: some View {
        HStack(spacing: 0) {
            AccountDot(color: color, filled: row.state != .idle, working: working != nil, pulse: pulse)
                .frame(width: Self.indent, alignment: .leading)
                .allowsHitTesting(false)
            if renaming {
                TextField("Name", text: $draft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, weight: .semibold))
                    .focused($nameFocused)
                    .onSubmit(commitRename)
                    .onExitCommand { renaming = false }
                    .onAppear { nameFocused = true }
                    .padding(.horizontal, 6)
                    .frame(height: 22)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.primary.opacity(0.07)))
                    .padding(.horizontal, -6)
            } else {
                HStack(spacing: 5) {
                    Text(row.label)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(1)
                    if namesProvider {
                        Text(row.provider.displayName)
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: row.provider == .antigravity, vertical: false)
                    }
                }
                .allowsHitTesting(false)
                if row.isBest {
                    Text("✦")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(color)
                        .padding(.horizontal, 5)
                        .contentShape(.rect)
                        .help("Most left")
                        .onTapGesture(perform: tap)
                        .accessibilityLabel("most left")
                }
            }
            Spacer(minLength: 10)
            if let status {
                Text(status)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .padding(.trailing, 6)
                    .allowsHitTesting(false)
            }
            if let plan = row.plan {
                let chip = row.provider == .antigravity && plan.hasPrefix("Google AI ") ? String(plan.dropFirst("Google AI ".count)) : plan
                Chip(text: chip).allowsHitTesting(false)
            }
            Menu { menu } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 24, height: 22)
                    .contentShape(.rect)
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .disabled(busy || renaming)
            .accessibilityLabel("Actions for \(row.label)")
            .help("Actions for \(row.label)")
        }
        .frame(height: 18)
    }

    private var status: String? {
        switch row.provider {
        case .claude:
            if row.membership?.selected == false { "Other membership" }
            else { row.state == .running ? "Open" : "Closed" }
        case .codex: row.state == .idle ? "Closed" : "Open"
        case .antigravity, .grok, .kimi, .zai: nil
        }
    }

    @ViewBuilder private var caption: some View {
        if let failure {
            Label(failure, systemImage: "exclamationmark.circle")
                .foregroundStyle(.red)
                .captionStyle(lines: 2)
                .allowsHitTesting(false)
        } else if let working {
            HStack(spacing: 8) {
                Text(working).foregroundStyle(.secondary).allowsHitTesting(false)
                Button("Cancel") { task?.cancel() }.buttonStyle(.inlineLink)
            }
            .captionStyle()
        } else if row.needsSignIn && row.provider != .claude {
            HStack(spacing: 0) {
                Text(signedOutNote).foregroundStyle(.orange).allowsHitTesting(false)
                separator
                Button(usesKey ? "Replace key" : "Sign in") {
                    if row.provider == .codex || row.provider == .antigravity { tap() } else { signIn(row) }
                }
                    .buttonStyle(.inlineLink)
            }
            .captionStyle()
        } else {
            let notes = notes
            let error = row.error
            if !notes.isEmpty || error != nil {
                HStack(spacing: 0) {
                    if let error {
                        Text(error).foregroundStyle(.secondary).allowsHitTesting(false)
                        if !notes.isEmpty { separator }
                    }
                    Text(notes).foregroundStyle(.secondary).allowsHitTesting(false)
                }
                .captionStyle(lines: 2)
            }
        }
    }

    private var usesKey: Bool { row.provider == .kimi || row.provider == .zai }

    /// Says what stopped working, so the link next to it reads as the fix. Claude rows say it in their limits line.
    private var signedOutNote: String {
        switch row.provider {
        case .kimi, .zai: row.error ?? "Key no longer works"
        case .claude, .codex, .antigravity, .grok: "Signed out"
        }
    }

    private var separator: some View {
        Text("  ·  ").foregroundStyle(.tertiary).allowsHitTesting(false)
    }

    /// Limits rows don't sit under a product heading, so a custom label also names the provider.
    private var namesProvider: Bool {
        row.provider != .claude && row.provider != .codex
            && !row.label.localizedCaseInsensitiveContains(row.provider.displayName)
    }

    /// Banked resets, credits and staleness, quiet.
    private var notes: String {
        guard let usage = row.usage else { return "" }
        var parts: [String] = []
        if let n = usage.resetsAvailable, n > 0 { parts.append(UsageText.resets(n)) }
        if let c = usage.credits { parts.append(UsageText.credits(c)) }
        if usage.source == "Claude app" {
            parts.append(UsageText.updated(usage.asOf, now: now))
        }
        if let staleNote, row.error?.hasPrefix(staleNote) != true { parts.append(staleNote) }
        return parts.joined(separator: "  ·  ")
    }

    /// What Remove really does, per provider.
    private var removalNote: String {
        switch row.provider {
        case .claude: "OpenAccs forgets it. The Claude profile and its history stay on disk."
        case .codex: "OpenAccs forgets it. Its Codex profile and history stay on disk."
        case .antigravity: "OpenAccs stops tracking this Google account."
        case .grok, .kimi, .zai: "OpenAccs forgets this account and its saved key."
        }
    }

    private func confirmation(_ kind: Confirm) -> some View {
        let title = switch kind {
        case .restartClaude: "Restart \(row.label)?"
        case .remove: "Remove \(row.label) from OpenAccs?"
        }
        let note = switch kind {
        case .restartClaude: "This closes its window and running tasks. Finish any work there first."
        case .remove: removalNote
        }
        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(note)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                Spacer()
                Button("Cancel") { confirm = nil }
                    .buttonStyle(.pill)
                    .keyboardShortcut(.cancelAction)
                Button(kind == .remove ? "Remove" : "Restart") {
                    confirm = nil
                    if kind == .restartClaude {
                        restart()
                    } else {
                        model.remove(row.id)
                    }
                }
                .buttonStyle(PillButtonStyle(prominent: true, tint: kind == .remove ? .red : .accentColor))
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(.primary.opacity(0.05)))
        .contentShape(.rect)
    }

    @ViewBuilder private var menu: some View {
        let openTitle = switch row.provider {
        case .claude: row.state == .running ? "Show window" : "Open Claude"
        case .codex, .antigravity: "Open \(row.provider.displayName)"
        default: "View usage"
        }
        Button(openTitle, action: tap)
        if row.provider == .claude {
            Button("Discover memberships") {
                run("Reading memberships…") { try await model.importClaudeMemberships(row.id) }
            }
            Button("Connect CLI…") {
                do { cliConnection = try model.claudeCLIConnection(row.id) }
                catch { failure = error.localizedDescription }
            }
        }
        if row.provider == .claude && row.state == .running {
            if let waiting = ControlAccount.pendingText(new: row.pendingSessions, changed: row.pendingChanges) {
                Text("\(waiting) waiting for restart")
            }
            Button("Restart Claude…") { confirm = .restartClaude }
        }
        Divider()
        Button("Rename") {
            draft = row.label
            renaming = true
        }
        Picker("Color", selection: Binding(get: { row.color }, set: { model.setColor(row.id, to: $0) })) {
            ForEach(AccountColor.all.indices, id: \.self) { i in
                Label { Text(AccountColor.all[i].name) } icon: { Image(nsImage: AccountColor.swatch(i)) }
                    .tag(i)
            }
        }
        .pickerStyle(.menu)
        if row.hasFolder {
            Button("Show Data Folder") { model.revealFolder(row.id) }
        }
        Divider()
        Button("Remove \(row.label)…", role: .destructive) { confirm = .remove }
    }

    // MARK: Actions

    private func tap() {
        guard confirm == nil, !renaming, !busy else { return }
        failure = nil
        switch row.provider {
        case .claude:
            run(row.state == .running ? "Showing Claude…" : "Opening Claude…") {
                do {
                    try await model.open(row.id)
                } catch AppError.selectMembership(_) {
                    // The window opened. Its current membership is already shown in the row;
                    // choosing another membership is a native Claude action, not an open failure.
                    // CLI callers still receive the error and cannot mistake this for a switch.
                }
            }
        default:
            run("Opening…") { try await model.open(row.id) }
        }
    }

    private func restart() {
        run("Restarting Claude…") { try await model.restart(row.id) }
    }

    private func commitRename() {
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty, name != row.label { model.rename(row.id, to: name) }
        renaming = false
    }

    /// Runs an action; shows `caption` only if it takes long enough to notice, pulses on success.
    private func run(_ caption: String, _ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        failure = nil
        busy = true
        task = Task {
            let reveal = Task {
                try await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }   // finished just as the delay ran out
                working = caption
            }
            do {
                try await action()
                pulse += 1
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
            reveal.cancel()
            working = nil
            busy = false
        }
    }

    private var spokenSummary: String {
        var parts = [row.label, row.provider.displayName]
        if let plan = row.plan { parts.append(plan) }
        parts.append(row.state == .running ? "open" : row.state == .active ? "active" : "not open")
        if row.isBest { parts.append("most left") }
        for w in meters { parts.append("\(UsageText.spokenWindow(w)), \(UsageText.spoken(w, now: now))") }
        if row.provider == .claude, let error = row.error { parts.append(error) }
        else if row.needsSignIn { parts.append(signedOutNote + (usesKey ? "" : ", sign in again")) }
        else if let error = row.error { parts.append(error) }
        if let waiting = ControlAccount.pendingText(new: row.pendingSessions, changed: row.pendingChanges) { parts.append(waiting) }
        if !notes.isEmpty { parts.append(notes.replacingOccurrences(of: "  ·  ", with: ", ")) }
        return parts.joined(separator: ", ")
    }
}

/// The row's own surface: a soft fill on hover, a firmer one while pressed.
private struct RowButtonStyle: ButtonStyle {
    let hovering: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(.primary.opacity(configuration.isPressed ? 0.1 : hovering ? 0.055 : 0))
            )
            .contentShape(.rect)
    }
}

private extension View {
    func captionStyle(lines: Int = 1) -> some View {
        font(.system(size: 11)).lineLimit(lines).fixedSize(horizontal: false, vertical: true)
    }
}
