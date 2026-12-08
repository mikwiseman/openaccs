import SwiftUI
import OpenAccsCore

/// One limit window: name, geometric Bauspiel bar, remaining %, and reset time.
struct Meter: View {
    let window: UsageWindow
    let now: Date
    let showsResetColumn: Bool

    static let nameWidth: CGFloat = 22
    static let leftWidth: CGFloat = 62
    static let resetWidth: CGFloat = 56

    var body: some View {
        GridRow {
            Text(window.meterTitle)
                .bauspiel(Bauspiel.Typography.meta)
                .foregroundStyle(Bauspiel.Palette.grey)
                .lineLimit(1)
                .padding(.trailing, 6)
                .frame(minWidth: Self.nameWidth, alignment: .leading)
            if UsageText.isEmpty(window) {
                empty
            } else {
                gauge
            }
        }
        .frame(height: 15)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(UsageText.spokenWindow(window))
        .accessibilityValue(UsageText.spoken(window, now: now))
    }

    private var gauge: some View {
        let left = UsageText.left(window)
        let fill = UsageText.barColor(left: left)
        return HStack(spacing: 0) {
            Bar(fraction: left / 100, fill: fill, low: left < 21)
            HStack(spacing: 3) {
                Text(UsageText.percentLeft(window))
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Bauspiel.Palette.ink)
                Text("left")
                    .bauspiel(Bauspiel.Typography.meta)
                    .foregroundStyle(Bauspiel.Palette.grey)
            }
            .frame(width: Self.leftWidth, alignment: .trailing)
            if showsResetColumn {
                Text(UsageText.reset(window.resetsAt, now: now) ?? "")
                    .bauspiel(Bauspiel.Typography.meta)
                    .foregroundStyle(Bauspiel.Palette.grey)
                    .frame(width: Self.resetWidth, alignment: .trailing)
            }
        }
    }

    private var empty: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(Bauspiel.Palette.red)
                .frame(width: 6, height: 6)
            LabelText("Empty", role: Bauspiel.Typography.smallLabel)
                .foregroundStyle(Bauspiel.Palette.ink)
            if let back = UsageText.back(window.resetsAt, now: now) {
                Text(back)
                    .bauspiel(Bauspiel.Typography.meta)
                    .foregroundStyle(Bauspiel.Palette.grey)
            }
            Spacer(minLength: 0)
        }
        .lineLimit(1)
    }
}

/// Flat geometric bar (4 pt tall, 1.5 pt radius) on soft3 track.
private struct Bar: View {
    let fraction: Double
    let fill: Color
    let low: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Bauspiel.Radius.small, style: .continuous)
        shape
            .fill(Bauspiel.Palette.soft3)
            .overlay(alignment: .leading) {
                GeometryReader { g in
                    shape
                        .fill(fill)
                        .overlay {
                            if low {
                                shape.strokeBorder(Bauspiel.Palette.yellowEdge.opacity(0.6), lineWidth: 0.75)
                            }
                        }
                        .frame(width: max(g.size.height, g.size.width * min(fraction, 1)))
                }
            }
            .frame(height: 5)
            .animation(.smooth(duration: 0.4), value: fraction)
    }
}

/// Filled = running or active, ring = idle. Breathes while an action runs and sends out a ripple on success.
struct AccountDot: View {
    let color: Color
    let filled: Bool
    var working = false
    var pulse = 0

    var body: some View {
        ZStack {
            if filled {
                Circle().fill(color)
            } else {
                Circle().strokeBorder(color, lineWidth: 1.5)
            }
        }
        .frame(width: 8, height: 8)
        .phaseAnimator(working ? [1.0, 0.25] : [1.0]) { dot, opacity in
            dot.opacity(opacity)
        } animation: { _ in .easeInOut(duration: 0.6) }
        .background {
            Circle()
                .stroke(color, lineWidth: 1.5)
                .frame(width: 8, height: 8)
                .keyframeAnimator(initialValue: Ripple(), trigger: pulse) { ring, v in
                    ring.scaleEffect(v.scale).opacity(v.opacity)
                } keyframes: { _ in
                    KeyframeTrack(\.scale) {
                        LinearKeyframe(1, duration: 0)
                        CubicKeyframe(3.4, duration: 0.8)
                    }
                    KeyframeTrack(\.opacity) {
                        LinearKeyframe(0.9, duration: 0)
                        CubicKeyframe(0, duration: 0.8)
                    }
                }
        }
        .accessibilityHidden(true)
    }

    private struct Ripple {
        var scale = 1.0
        var opacity = 0.0
    }
}
