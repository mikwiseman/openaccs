import SwiftUI
import ClaudeKit

/// Native OAuth remains an explicit user action; a cached identity never means ready.
struct ClaudeCLIConnectionView: View {
    let plan: ClaudeCLIConnectionPlan
    let membershipName: String
    @Environment(\.dismiss) private var dismiss
    @State private var copied: String?
    @State private var showVerify = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                LabelText("Connect Claude Code", role: Bauspiel.Typography.title)
                    .foregroundStyle(Bauspiel.Palette.ink)
                Text(plan.email.map { "\(membershipName)  \($0)" } ?? membershipName)
                    .bauspiel(Bauspiel.Typography.note)
                    .foregroundStyle(Bauspiel.Palette.grey)
            }

            if plan.hasWrongMembership {
                HStack(spacing: 10) {
                    NeedSign(size: 16)
                    Text("Wrong CLI membership. Finish its work before reconnecting.")
                        .bauspiel(Bauspiel.Typography.note)
                        .foregroundStyle(Bauspiel.Palette.ink)
                }
                .contentBlock(padding: 12)
            } else if plan.cachedIdentity != nil {
                Text("A saved CLI identity exists. Its sign-in and limits still need verification.")
                    .bauspiel(Bauspiel.Typography.note)
                    .foregroundStyle(Bauspiel.Palette.grey)
            }

            Text("Run the login command in Terminal, then choose this membership in your browser. Desktop sign-in and remote-host sign-in are separate.")
                .bauspiel(Bauspiel.Typography.body)
                .foregroundStyle(Bauspiel.Palette.ink)
                .fixedSize(horizontal: false, vertical: true)

            Button { showVerify.toggle() } label: {
                LabelText(showVerify ? "Hide verification details" : "Verify after sign-in", role: Bauspiel.Typography.smallLabel)
                    .foregroundStyle(Bauspiel.Palette.grey)
            }
            .buttonStyle(.plain)

            if showVerify {
                VStack(alignment: .leading, spacing: 8) {
                    Text("\(plan.organization)\nOrganization: \(plan.organizationUuid)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Bauspiel.Palette.ink)
                        .textSelection(.enabled)
                    Button { copy(plan.verificationCommand, label: "Status command copied") } label: {
                        LabelText("Copy status command", role: Bauspiel.Typography.smallLabel)
                    }
                    .buttonStyle(SoftButtonStyle(compact: true))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentBlock(padding: 12)
            }

            HStack {
                if let copied {
                    HStack(spacing: 6) {
                        DoneSign(size: 12)
                        Text(copied)
                            .bauspiel(Bauspiel.Typography.meta)
                            .foregroundStyle(Bauspiel.Palette.grey)
                    }
                }
                Spacer()
                Button { dismiss() } label: { LabelText("Done") }
                    .buttonStyle(BauspielQuietButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button { copy(plan.command, label: "Login command copied") } label: {
                    LabelText("Copy login command")
                }
                .buttonStyle(InkButtonStyle())
                .keyboardShortcut(.defaultAction)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24)
        .frame(width: 440)
        .background(Bauspiel.Palette.page)
    }

    private func copy(_ command: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        copied = label
    }
}
