import AppKit
import SwiftUI

/// Bauspiel: the shared Bauhaus visual language across OpenRamble and OpenAccs.
///
/// - **Blocks on a page.** Ink on warm paper; soft blocks hold groups and secondary actions.
///   No cards, no shadows, no gradients. Increase Contrast adds a 1 pt edge to every soft block.
/// - **Four meaning colors, only on signs.** Red, blue (working), green (done/connected),
///   yellow (needs you, on an ink edge in light mode). Everything else is ink on the page.
/// - **Two faces.** Short app labels are set lowercase in Geologica Bauspiel Bold (ExtraBold
///   for Bold Text), preserving proper names; sentences, hostnames, and tabular metrics use
///   the system face.
enum Bauspiel {
    /// Every edge sits on a 4 pt grid.
    static let grid: CGFloat = 4

    enum Palette {
        static let page = Color(nsColor: NSPalette.page)
        static let ink = Color(nsColor: NSPalette.ink)
        static let ink2 = Color(nsColor: NSPalette.ink2)
        static let ink3 = Color(nsColor: NSPalette.ink3)
        static let grey = Color(nsColor: NSPalette.grey)
        static let soft = Color(nsColor: NSPalette.soft)
        static let soft2 = Color(nsColor: NSPalette.soft2)
        static let soft3 = Color(nsColor: NSPalette.soft3)
        static let edge = Color(nsColor: NSPalette.edge)
        static let onInk = Color(nsColor: NSPalette.onInk)
        static let red = Color(nsColor: NSPalette.red)
        static let blue = Color(nsColor: NSPalette.blue)
        static let green = Color(nsColor: NSPalette.green)
        static let yellow = Color(nsColor: NSPalette.yellow)
        static let yellowEdge = Color(nsColor: NSPalette.yellowEdge)
        static let onYellow = Color(nsColor: NSPalette.onYellow)
    }

    enum NSPalette {
        static var page: NSColor { swatch(0xFBFAF6, dark: 0x161616) }
        static var ink: NSColor { swatch(0x161616, dark: 0xFBFAF6) }
        static var ink2: NSColor { swatch(0x33322F, dark: 0xEDEAE2) }
        static var ink3: NSColor { swatch(0x45433E, dark: 0xD9D5CB) }
        static var grey: NSColor { swatch(0x615F59, dark: 0xA5A29A, lightContrast: 0x45433E, darkContrast: 0xC9C6BE) }
        static var soft: NSColor { swatch(0xE9E5DA, dark: 0x302F2B) }
        static var soft2: NSColor { swatch(0xDDD8CB, dark: 0x3B3A36) }
        static var soft3: NSColor { swatch(0xD0CABC, dark: 0x474641) }
        static var edge: NSColor { swatch(0x85817A, dark: 0x7F7C75, lightContrast: 0x6B6962, darkContrast: 0xA5A29A) }
        static var onInk: NSColor { swatch(0xFBFAF6, dark: 0x161616) }
        static var red: NSColor { swatch(0xE03A26, dark: 0xF0503A, lightContrast: 0xB82A19, darkContrast: 0xFF6B57) }
        static var blue: NSColor { swatch(0x2456C8, dark: 0x4C7BEA, lightContrast: 0x1B46A8, darkContrast: 0x7FA2F2) }
        static var green: NSColor { swatch(0x2F8F5B, dark: 0x45AE74, lightContrast: 0x1F6B41, darkContrast: 0x5FC78D) }
        static var yellow: NSColor { swatch(0xF4C21C, dark: 0xF7CD3A) }
        static var yellowEdge: NSColor { swatch(0x161616, dark: 0xF7CD3A) }
        static var onYellow: NSColor { swatch(0x161616, dark: 0x161616) }

        private static func swatch(
            _ light: UInt32, dark: UInt32, lightContrast: UInt32? = nil, darkContrast: UInt32? = nil
        ) -> NSColor {
            NSColor(name: nil) { appearance in
                let names: [NSAppearance.Name] = [
                    .aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
                ]
                switch appearance.bestMatch(from: names) {
                case .darkAqua?: return rgb(dark)
                case .accessibilityHighContrastAqua?: return rgb(lightContrast ?? light)
                case .accessibilityHighContrastDarkAqua?: return rgb(darkContrast ?? dark)
                default: return rgb(light)
                }
            }
        }

        private static func rgb(_ hex: UInt32) -> NSColor {
            NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1
            )
        }
    }

    enum Radius {
        static let small: CGFloat = 1.5
        static let block: CGFloat = 3
        static let large: CGFloat = 6
        static let pane: CGFloat = 12
    }

    enum Line {
        static let field: CGFloat = 1.5
        static let fieldFocus: CGFloat = 3
        static let contrastEdge: CGFloat = 1
        static let segmentEdge: CGFloat = 1
        static let quietUnderline: CGFloat = 2
    }

    enum Size {
        static let control: CGFloat = 28
        static let buttonMinWidth: CGFloat = 56
        static let buttonPadding: CGFloat = 12
        static let quietPadding: CGFloat = 4
        static let iconBlock: CGFloat = 28
        static let icon: CGFloat = 15
        static let switchWidth: CGFloat = 40
        static let switchHeight: CGFloat = 24
        static let switchInset: CGFloat = 3
        static let segment: CGFloat = 24
        static let segmentPadding: CGFloat = 10
        static let trayInset: CGFloat = 2
    }

    enum Typography {
        static let labelFace = "GeologicaBauspiel-Bold"
        static let labelFaceBoldText = "GeologicaBauspiel-ExtraBold"

        struct Role: Sendable {
            enum Face: Sendable { case label, text }

            let face: Face
            let size: CGFloat
            let lineHeight: CGFloat
            let tracking: CGFloat
            let tabular: Bool

            func font(boldText: Bool = false) -> Font {
                let font: Font = switch face {
                case .label: .custom(boldText ? Typography.labelFaceBoldText : Typography.labelFace, size: size)
                case .text: .system(size: size)
                }
                return tabular ? font.monospacedDigit() : font
            }
        }

        static let display = Role(face: .label, size: 26, lineHeight: 30, tracking: -0.02, tabular: false)
        static let title = Role(face: .label, size: 20, lineHeight: 24, tracking: 0, tabular: false)
        static let heading = Role(face: .label, size: 15, lineHeight: 20, tracking: 0, tabular: false)
        static let label = Role(face: .label, size: 13, lineHeight: 16, tracking: 0.02, tabular: false)
        static let smallLabel = Role(face: .label, size: 11, lineHeight: 14, tracking: 0.02, tabular: false)
        static let body = Role(face: .text, size: 13, lineHeight: 17, tracking: 0, tabular: false)
        static let note = Role(face: .text, size: 12, lineHeight: 16, tracking: 0, tabular: false)
        static let meta = Role(face: .text, size: 11, lineHeight: 14, tracking: 0, tabular: true)
    }

    enum Motion {
        static let press = Animation.timingCurve(0.2, 0, 0, 1, duration: 0.09)
        static let release = Animation.timingCurve(0.34, 1.4, 0.64, 1, duration: 0.15)
        static let quick = Animation.timingCurve(0.25, 0.1, 0.25, 1, duration: 0.14)
        static let slide = Animation.timingCurve(0.2, 0.8, 0.2, 1, duration: 0.15)
        static let flatTravel: CGFloat = 1
    }
}

// MARK: - Typography & LabelCase

extension View {
    func bauspiel(_ role: Bauspiel.Typography.Role) -> some View {
        modifier(BauspielRoleModifier(role: role))
    }

    func contentBlock(padding: CGFloat = 4 * Bauspiel.grid) -> some View {
        modifier(SoftBlockModifier(radius: Bauspiel.Radius.large, padding: padding))
    }

    func groupedCardSurface() -> some View {
        modifier(SoftBlockModifier(radius: Bauspiel.Radius.large, padding: 0))
    }
}

private struct BauspielRoleModifier: ViewModifier {
    let role: Bauspiel.Typography.Role
    @Environment(\.legibilityWeight) private var weight

    func body(content: Content) -> some View {
        content
            .font(role.font(boldText: weight == .bold))
            .tracking(role.size * role.tracking)
            .lineSpacing(max(0, role.lineHeight - role.size * 1.2))
    }
}

/// Lowercases short UI labels while keeping product names and acronyms intact.
enum LabelCase {
    static let names: Set<String> = [
        "OpenAccs", "Claude", "Codex", "Antigravity", "ChatGPT", "Grok", "Kimi", "ZAI",
        "Google", "Mac", "Finder", "GitHub", "Terminal", "Sparkle", "MCP", "CLI", "API",
        "AI", "URL", "HTTP", "HTTPS", "OAuth", "Stripe", "Linear", "Sentry", "Notion",
        "Canva", "Figma", "Vercel", "Slack", "Zoom", "Gemini", "China", "Global",
    ]

    static let phrases = ["Claude Code", "Grok Bot", "Grok CLI", "System Settings"]

    static func text(_ label: String) -> String {
        var trimmed = Substring(label)
        while true {
            if trimmed.hasSuffix("…") {
                trimmed = trimmed.dropLast()
            } else if trimmed.hasSuffix("...") {
                trimmed = trimmed.dropLast(3)
            } else {
                break
            }
        }
        trimmed = trimmed.drop(while: { $0 == " " })
        while trimmed.last == " " { trimmed = trimmed.dropLast() }

        var marked = String(trimmed)
        var kept: [String] = []
        for phrase in phrases where marked.contains(phrase) {
            marked = marked.replacingOccurrences(of: phrase, with: "\u{E000}\(kept.count)\u{E001}")
            kept.append(phrase)
        }

        var result = ""
        var word = ""
        func flush() {
            guard !word.isEmpty else { return }
            result += keepsCapitals(word) ? word : word.lowercased()
            word = ""
        }
        for ch in marked {
            if ch.isLetter || ch.isNumber {
                word.append(ch)
            } else {
                flush()
                result.append(ch)
            }
        }
        flush()
        for (index, phrase) in kept.enumerated() {
            result = result.replacingOccurrences(of: "\u{E000}\(index)\u{E001}", with: phrase)
        }
        return result
    }

    private static func keepsCapitals(_ word: String) -> Bool {
        if names.contains(word) { return true }
        if word.dropFirst().contains(where: \.isUppercase) { return true }
        return false
    }
}

/// Short label set in Geologica Bauspiel, lowercase with proper names preserved.
struct LabelText: View {
    let text: String
    var role: Bauspiel.Typography.Role

    init(_ text: String, role: Bauspiel.Typography.Role = Bauspiel.Typography.label) {
        self.text = text
        self.role = role
    }

    var body: some View {
        Text(LabelCase.text(text))
            .textCase(nil)
            .bauspiel(role)
    }
}

// MARK: - Surfaces

extension EnvironmentValues {
    /// Inside a soft block a soft control steps back onto the page so it stays visible.
    @Entry var isOnSoftBlock = false
}

private struct SoftBlockModifier: ViewModifier {
    let radius: CGFloat
    let padding: CGFloat

    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .environment(\.isOnSoftBlock, true)
            .padding(padding)
            .background(Bauspiel.Palette.soft, in: shape)
            .overlay {
                if contrast == .increased {
                    shape.strokeBorder(Bauspiel.Palette.edge, lineWidth: Bauspiel.Line.contrastEdge)
                }
            }
    }
}

// MARK: - Geometric Signs

/// Green circle with a geometric Bauhaus tick punch-out: connected, synced, done.
struct DoneSign: View {
    var size: CGFloat = 16
    var color: Color = Bauspiel.Palette.green

    var body: some View {
        DoneSignShape()
            .fill(color, style: FillStyle(eoFill: true))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

private struct DoneSignShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 16
        let sy = rect.height / 16
        var path = Path()
        path.addEllipse(in: CGRect(x: 2 * sx, y: 2 * sy, width: 12 * sx, height: 12 * sy))
        var tick = Path()
        tick.move(to: CGPoint(x: 4 * sx, y: 6.5 * sy))
        tick.addLine(to: CGPoint(x: 7 * sx, y: 9.5 * sy))
        tick.addLine(to: CGPoint(x: 12 * sx, y: 4.5 * sy))
        tick.addLine(to: CGPoint(x: 12 * sx, y: 7.2 * sy))
        tick.addLine(to: CGPoint(x: 7 * sx, y: 12.2 * sy))
        tick.addLine(to: CGPoint(x: 4 * sx, y: 9.2 * sy))
        tick.closeSubpath()
        path.addPath(tick)
        return path
    }
}

/// Yellow triangle on an ink edge (light mode) with ink mark: needs sign-in or review.
struct NeedSign: View {
    var size: CGFloat = 16

    var body: some View {
        Canvas { context, canvasSize in
            let s = min(canvasSize.width, canvasSize.height) / 16
            let ox = (canvasSize.width - 16 * s) / 2
            let oy = (canvasSize.height - 16 * s) / 2

            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: ox + x * s, y: oy + y * s)
            }

            var tri = Path()
            tri.move(to: pt(8, 2.0))
            tri.addLine(to: pt(14.5, 13.6))
            tri.addLine(to: pt(1.5, 13.6))
            tri.closeSubpath()

            context.fill(tri, with: .color(Bauspiel.Palette.yellow))
            context.stroke(
                tri,
                with: .color(Bauspiel.Palette.yellowEdge),
                style: StrokeStyle(lineWidth: max(1, 1.15 * s), lineJoin: .round)
            )

            let bar = Path(
                roundedRect: CGRect(x: ox + 7.15 * s, y: oy + 5.7 * s, width: 1.7 * s, height: 3.9 * s),
                cornerRadius: 0.4 * s
            )
            let dot = Path(
                roundedRect: CGRect(x: ox + 7.15 * s, y: oy + 10.6 * s, width: 1.7 * s, height: 1.7 * s),
                cornerRadius: 0.4 * s
            )
            context.fill(bar, with: .color(Bauspiel.Palette.onYellow))
            context.fill(dot, with: .color(Bauspiel.Palette.onYellow))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Three blue discs: working, signing in, scanning.
struct WorkingDots: View {
    var size: CGFloat = 16
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase = 0

    var body: some View {
        let dot = max(3, size * 0.24)
        let gap = max(2, size * 0.13)
        HStack(spacing: gap) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(Bauspiel.Palette.blue)
                    .frame(width: dot, height: dot)
                    .opacity(reduceMotion ? 1 : (phase == index ? 1 : 0.35))
            }
        }
        .frame(width: size, height: size)
        .task(id: reduceMotion) {
            guard !reduceMotion else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(260))
                phase = (phase + 1) % 3
            }
        }
        .accessibilityHidden(true)
    }
}

/// Neutral soft square icon block (not pushable).
struct RowIconBadge: View {
    let symbol: String
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isOnSoftBlock) private var isOnSoftBlock

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Bauspiel.Radius.block, style: .continuous)
        Image(systemName: symbol)
            .font(.system(size: Bauspiel.Size.icon, weight: .semibold))
            .foregroundStyle(Bauspiel.Palette.ink)
            .frame(width: Bauspiel.Size.iconBlock, height: Bauspiel.Size.iconBlock)
            .background(isOnSoftBlock ? Bauspiel.Palette.page : Bauspiel.Palette.soft, in: shape)
            .overlay {
                if contrast == .increased {
                    shape.strokeBorder(Bauspiel.Palette.edge, lineWidth: Bauspiel.Line.contrastEdge)
                }
            }
            .accessibilityHidden(true)
    }
}

/// Compact geometric tag on a soft block: plan name, "experimental", counts.
struct BlockChip: View {
    let text: String
    @Environment(\.isOnSoftBlock) private var isOnSoftBlock

    var body: some View {
        LabelText(text, role: Bauspiel.Typography.smallLabel)
            .foregroundStyle(Bauspiel.Palette.grey)
            .padding(.horizontal, 6)
            .frame(height: 18)
            .background(
                RoundedRectangle(cornerRadius: Bauspiel.Radius.block, style: .continuous)
                    .fill(isOnSoftBlock ? Bauspiel.Palette.page : Bauspiel.Palette.soft)
            )
            .fixedSize()
    }
}

// MARK: - Buttons

/// Primary action: solid ink block, onInk Geologica label, 1 pt physical press.
struct InkButtonStyle: ButtonStyle {
    var compact = false
    func makeBody(configuration: Configuration) -> some View {
        BauspielButtonBody(configuration: configuration, kind: .ink, compact: compact)
    }
}

/// Secondary action: soft block on the page (or page block inside a soft block).
struct SoftButtonStyle: ButtonStyle {
    var compact = false
    func makeBody(configuration: Configuration) -> some View {
        BauspielButtonBody(configuration: configuration, kind: .soft, compact: compact)
    }
}

/// Quiet action: bold label on a 2 pt ink slab.
struct BauspielQuietButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        BauspielButtonBody(configuration: configuration, kind: .quiet, compact: false)
    }
}

private struct BauspielButtonBody: View {
    enum Kind { case ink, soft, quiet }

    let configuration: ButtonStyleConfiguration
    let kind: Kind
    let compact: Bool

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.legibilityWeight) private var weight
    @Environment(\.isOnSoftBlock) private var isOnSoftBlock
    @State private var isHovered = false

    var body: some View {
        let pressed = configuration.isPressed && isEnabled
        let shape = RoundedRectangle(cornerRadius: Bauspiel.Radius.block, style: .continuous)
        let role = compact ? Bauspiel.Typography.smallLabel : Bauspiel.Typography.label

        configuration.label
            .font(role.font(boldText: weight == .bold))
            .tracking(role.size * role.tracking)
            .lineLimit(1)
            .foregroundStyle(foreground)
            .overlay(alignment: .bottom) {
                if kind == .quiet, isEnabled {
                    Rectangle()
                        .fill(Bauspiel.Palette.ink)
                        .frame(height: Bauspiel.Line.quietUnderline)
                        .offset(y: 3)
                }
            }
            .padding(.horizontal, kind == .quiet ? Bauspiel.Size.quietPadding : (compact ? 10 : Bauspiel.Size.buttonPadding))
            .padding(.bottom, 1)
            .frame(minWidth: kind == .quiet ? nil : (compact ? 44 : Bauspiel.Size.buttonMinWidth),
                   minHeight: compact ? 24 : Bauspiel.Size.control)
            .background(fill(pressed: pressed), in: shape)
            .overlay {
                if contrast == .increased, kind == .soft, isEnabled {
                    shape.strokeBorder(Bauspiel.Palette.edge, lineWidth: Bauspiel.Line.contrastEdge)
                }
            }
            .offset(y: pressed && !reduceMotion ? Bauspiel.Motion.flatTravel : 0)
            .animation(pressed ? Bauspiel.Motion.press : Bauspiel.Motion.release, value: pressed)
            .animation(Bauspiel.Motion.quick, value: isHovered)
            .contentShape(shape)
            .onHover { isHovered = $0 }
    }

    private var foreground: Color {
        guard isEnabled else { return Bauspiel.Palette.grey }
        return kind == .ink ? Bauspiel.Palette.onInk : Bauspiel.Palette.ink
    }

    private var rest: Color { isOnSoftBlock ? Bauspiel.Palette.page : Bauspiel.Palette.soft }

    private func fill(pressed: Bool) -> Color {
        guard isEnabled else {
            return switch kind {
            case .ink, .soft: rest.opacity(0.65)
            case .quiet: .clear
            }
        }
        switch kind {
        case .ink:
            return pressed ? Bauspiel.Palette.ink3 : (isHovered ? Bauspiel.Palette.ink2 : Bauspiel.Palette.ink)
        case .soft:
            return pressed ? Bauspiel.Palette.soft3 : (isHovered ? Bauspiel.Palette.soft2 : rest)
        case .quiet:
            return pressed ? Bauspiel.Palette.soft2 : (isHovered ? Bauspiel.Palette.soft : .clear)
        }
    }
}

/// Square icon button: 28x28 block (or 24x24 compact).
struct IconBlockButtonStyle: ButtonStyle {
    var size: CGFloat = Bauspiel.Size.iconBlock

    func makeBody(configuration: Configuration) -> some View {
        IconBlockBody(configuration: configuration, size: size)
    }

    private struct IconBlockBody: View {
        let configuration: ButtonStyleConfiguration
        let size: CGFloat

        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.colorSchemeContrast) private var contrast
        @Environment(\.isOnSoftBlock) private var isOnSoftBlock
        @State private var isHovered = false

        var body: some View {
            let pressed = configuration.isPressed && isEnabled
            let shape = RoundedRectangle(cornerRadius: Bauspiel.Radius.block, style: .continuous)
            configuration.label
                .foregroundStyle(isEnabled ? Bauspiel.Palette.ink : Bauspiel.Palette.grey)
                .frame(width: size, height: size)
                .background(fill(pressed: pressed), in: shape)
                .overlay {
                    if contrast == .increased, isEnabled {
                        shape.strokeBorder(Bauspiel.Palette.edge, lineWidth: Bauspiel.Line.contrastEdge)
                    }
                }
                .offset(y: pressed && !reduceMotion ? Bauspiel.Motion.flatTravel : 0)
                .animation(pressed ? Bauspiel.Motion.press : Bauspiel.Motion.release, value: pressed)
                .animation(Bauspiel.Motion.quick, value: isHovered)
                .contentShape(shape)
                .onHover { isHovered = $0 }
        }

        private func fill(pressed: Bool) -> Color {
            guard isEnabled else { return .clear }
            return pressed ? Bauspiel.Palette.soft3 : (isHovered ? Bauspiel.Palette.soft2 : isOnSoftBlock ? Bauspiel.Palette.page : Bauspiel.Palette.soft)
        }
    }
}

// MARK: - Switch, Checkbox, Switcher, Field

/// Block switch: rectangular thumb sliding in a rectangular slot.
struct BlockSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: { EmptyView() }
            .buttonStyle(BlockSwitchSlot(isOn: configuration.isOn))
            .accessibilityRepresentation {
                Toggle(isOn: configuration.$isOn) { configuration.label }
                    .toggleStyle(.switch)
            }
    }

    private struct BlockSwitchSlot: ButtonStyle {
        let isOn: Bool
        func makeBody(configuration: Configuration) -> some View {
            BlockSwitchBody(isOn: isOn, isPressed: configuration.isPressed)
        }
    }

    private struct BlockSwitchBody: View {
        let isOn: Bool
        let isPressed: Bool

        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.colorSchemeContrast) private var contrast
        @Environment(\.isOnSoftBlock) private var isOnSoftBlock
        @State private var isHovered = false

        var body: some View {
            let width = Bauspiel.Size.switchWidth
            let height = Bauspiel.Size.switchHeight
            let inset = Bauspiel.Size.switchInset
            let side = height - 2 * inset
            let held = isPressed && isEnabled
            let blockWidth = side + (held ? height / 4 : 0)
            let slot = RoundedRectangle(cornerRadius: Bauspiel.Radius.block, style: .continuous)
            ZStack(alignment: .leading) {
                slot.fill(slotFill)
                RoundedRectangle(cornerRadius: Bauspiel.Radius.small, style: .continuous)
                    .fill(isOn ? Bauspiel.Palette.onInk : Bauspiel.Palette.grey)
                    .frame(width: blockWidth, height: side)
                    .offset(x: isOn ? width - inset - blockWidth : inset)
            }
            .frame(width: width, height: height)
            .overlay {
                if contrast == .increased, !isOn {
                    slot.strokeBorder(Bauspiel.Palette.edge, lineWidth: Bauspiel.Line.contrastEdge)
                }
            }
            .opacity(isEnabled ? 1 : 0.35)
            .animation(reduceMotion ? nil : Bauspiel.Motion.slide, value: isOn)
            .animation(reduceMotion ? nil : Bauspiel.Motion.press, value: held)
            .animation(Bauspiel.Motion.quick, value: isHovered)
            .contentShape(slot)
            .onHover { isHovered = $0 }
        }

        private var slotFill: Color {
            let hovered = isHovered && isEnabled
            if isOn { return hovered ? Bauspiel.Palette.ink2 : Bauspiel.Palette.ink }
            if hovered { return Bauspiel.Palette.soft2 }
            return isOnSoftBlock ? Bauspiel.Palette.page : Bauspiel.Palette.soft
        }
    }
}

/// Square ink checkbox matching Bauspiel geometry.
struct BlockCheckboxStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Button { configuration.isOn.toggle() } label: {
                let shape = RoundedRectangle(cornerRadius: Bauspiel.Radius.block, style: .continuous)
                ZStack {
                    shape.fill(configuration.isOn ? Bauspiel.Palette.ink : Bauspiel.Palette.page)
                    if !configuration.isOn {
                        shape.strokeBorder(Bauspiel.Palette.edge, lineWidth: 1.5)
                    } else {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Bauspiel.Palette.onInk)
                    }
                }
                .frame(width: 18, height: 18)
                .padding(.top, 1)
            }
            .buttonStyle(.plain)

            configuration.label
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
    }
}

/// Segmented tray: soft block tray with a page block sliding under the active option.
struct BlockSwitcher<Option: Hashable>: View {
    let options: [Option]
    @Binding var selection: Option
    let title: (Option) -> String

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var chosenBlock

    var body: some View {
        let tray = RoundedRectangle(cornerRadius: Bauspiel.Radius.block, style: .continuous)
        let part = RoundedRectangle(cornerRadius: Bauspiel.Radius.small, style: .continuous)
        HStack(spacing: 0) {
            ForEach(options, id: \.self) { option in
                let chosen = option == selection
                Button {
                    withAnimation(reduceMotion ? nil : Bauspiel.Motion.slide) { selection = option }
                } label: {
                    LabelText(title(option))
                        .foregroundStyle(chosen ? Bauspiel.Palette.ink : Bauspiel.Palette.grey)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, Bauspiel.Size.segmentPadding)
                        .frame(height: Bauspiel.Size.segment)
                        .background {
                            if chosen {
                                part.fill(Bauspiel.Palette.page)
                                    .overlay {
                                        part.strokeBorder(Bauspiel.Palette.edge, lineWidth: Bauspiel.Line.segmentEdge)
                                    }
                                    .matchedGeometryEffect(id: "chosen", in: chosenBlock)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .padding(Bauspiel.Size.trayInset)
        .background(Bauspiel.Palette.soft, in: tray)
        .overlay {
            if contrast == .increased {
                tray.strokeBorder(Bauspiel.Palette.edge, lineWidth: Bauspiel.Line.contrastEdge)
            }
        }
        .fixedSize()
    }
}

/// Flat Bauspiel text field with a bottom writing line (1.5 pt grey -> 3 pt ink when focused).
struct BauspielField: View {
    let title: String
    @Binding var text: String
    var prompt: String = ""
    var secure: Bool = false
    var focused: FocusState<Bool>.Binding? = nil
    @FocusState private var internalFocus: Bool
    @Environment(\.isOnSoftBlock) private var isOnSoftBlock

    private var isFocused: Bool { focused?.wrappedValue ?? internalFocus }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabelText(title, role: Bauspiel.Typography.smallLabel)
                .foregroundStyle(Bauspiel.Palette.grey)
            Group {
                if secure {
                    SecureField(title, text: $text, prompt: Text(prompt).foregroundStyle(Bauspiel.Palette.grey.opacity(0.65)))
                } else {
                    TextField(title, text: $text, prompt: Text(prompt).foregroundStyle(Bauspiel.Palette.grey.opacity(0.65)))
                }
            }
            .textFieldStyle(.plain)
            .bauspiel(Bauspiel.Typography.body)
            .foregroundStyle(Bauspiel.Palette.ink)
            .labelsHidden()
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(
                RoundedRectangle(cornerRadius: Bauspiel.Radius.block, style: .continuous)
                    .fill(isOnSoftBlock ? Bauspiel.Palette.page : Bauspiel.Palette.soft)
            )
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(isFocused ? Bauspiel.Palette.ink : Bauspiel.Palette.edge)
                    .frame(height: isFocused ? Bauspiel.Line.fieldFocus : Bauspiel.Line.field)
            }
            .clipShape(RoundedRectangle(cornerRadius: Bauspiel.Radius.block, style: .continuous))
            .modifier(OptionalFocus(external: focused, internal: $internalFocus))
        }
    }
}

private struct OptionalFocus: ViewModifier {
    let external: FocusState<Bool>.Binding?
    let `internal`: FocusState<Bool>.Binding

    func body(content: Content) -> some View {
        if let external {
            content.focused(external)
        } else {
            content.focused(`internal`)
        }
    }
}

// MARK: - Page & Section Layout

/// Reading column on the warm Bauspiel page.
struct BlockPage<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6 * Bauspiel.grid) {
                content()
            }
            .frame(maxWidth: 560, alignment: .leading)
            .padding(.horizontal, 7 * Bauspiel.grid)
            .padding(.vertical, 6 * Bauspiel.grid)
            .frame(maxWidth: .infinity)
        }
        .background(Bauspiel.Palette.page)
    }
}

/// Named group of rows in a single flat soft block.
struct BlockSection<Content: View, Accessory: View>: View {
    let title: String?
    let footer: String?
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var content: () -> Content

    init(
        _ title: String? = nil,
        footer: String? = nil,
        @ViewBuilder content: @escaping () -> Content,
        @ViewBuilder accessory: @escaping () -> Accessory
    ) {
        self.title = title
        self.footer = footer
        self.content = content
        self.accessory = accessory
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if title != nil || Accessory.self != EmptyView.self {
                HStack(alignment: .firstTextBaseline) {
                    if let title {
                        LabelText(title, role: Bauspiel.Typography.smallLabel)
                            .foregroundStyle(Bauspiel.Palette.grey)
                            .accessibilityAddTraits(.isHeader)
                    }
                    Spacer(minLength: 8)
                    accessory()
                }
                .padding(.horizontal, 4)
                .padding(.bottom, 8)
            }

            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .groupedCardSurface()

            if let footer {
                Text(footer)
                    .bauspiel(Bauspiel.Typography.note)
                    .foregroundStyle(Bauspiel.Palette.grey)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
                    .padding(.top, 8)
            }
        }
    }
}

extension BlockSection where Accessory == EmptyView {
    init(
        _ title: String? = nil,
        footer: String? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.init(title, footer: footer, content: content, accessory: { EmptyView() })
    }
}

/// One row inside a soft block.
struct BlockRow<Control: View>: View {
    let title: String
    var detail: String? = nil
    var symbol: String? = nil
    @ViewBuilder var control: () -> Control

    var body: some View {
        HStack(spacing: 12) {
            if let symbol {
                RowIconBadge(symbol: symbol)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Bauspiel.Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(detail)
                        .bauspiel(Bauspiel.Typography.note)
                        .foregroundStyle(Bauspiel.Palette.grey)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            control()
                .fixedSize()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: 48)
    }
}

/// Rule between rows inside a soft block (uses page color to cut clean horizontal seams).
struct BlockDivider: View {
    var inset: CGFloat = 16
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Rectangle()
            .fill(contrast == .increased ? Bauspiel.Palette.edge : Bauspiel.Palette.page)
            .frame(height: contrast == .increased ? 1 : Bauspiel.Line.field)
            .padding(.leading, inset)
            .accessibilityHidden(true)
    }
}

/// Inline attention block (matches OpenRamble's SetupBlock): yellow NeedSign + ink action.
struct AttentionBanner<Action: View>: View {
    let heading: String
    let message: String
    @ViewBuilder var action: () -> Action

    var body: some View {
        HStack(spacing: 14) {
            NeedSign(size: 20)
                .frame(width: Bauspiel.Size.iconBlock, height: Bauspiel.Size.iconBlock)
            VStack(alignment: .leading, spacing: 3) {
                LabelText(heading, role: Bauspiel.Typography.heading)
                    .foregroundStyle(Bauspiel.Palette.ink)
                Text(message)
                    .bauspiel(Bauspiel.Typography.note)
                    .foregroundStyle(Bauspiel.Palette.grey)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            action()
                .fixedSize()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentBlock(padding: 16)
    }
}

/// Removes the redundant toolbar title when the segmented switcher identifies the window.
struct WithoutToolbarTitle: ViewModifier {
    func body(content: Content) -> some View {
        content.toolbar(removing: .title)
    }
}
