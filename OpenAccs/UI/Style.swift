import SwiftUI
import AppKit
import OpenAccsCore

/// The colors an account can wear, tuned for Bauspiel's warm paper and ink.
enum AccountColor {
    static let all: [(name: String, color: Color)] = [
        ("Orange", Color(nsColor: swatch(0xD95F24, dark: 0xEE7A3E))),
        ("Blue", Bauspiel.Palette.blue),
        ("Green", Bauspiel.Palette.green),
        ("Purple", Color(nsColor: swatch(0x6E44B8, dark: 0x9B74E6))),
        ("Red", Bauspiel.Palette.red),
        ("Teal", Color(nsColor: swatch(0x1E8285, dark: 0x39A8AB))),
        ("Yellow", Bauspiel.Palette.yellow),
        ("Graphite", Bauspiel.Palette.grey),
    ]

    static func color(_ index: Int) -> Color {
        all[((index % all.count) + all.count) % all.count].color
    }

    /// A colored dot for menus, which otherwise draw SwiftUI images as monochrome templates.
    static func swatch(_ index: Int) -> NSImage {
        let fill = NSColor(color(index))
        let image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            fill.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
        image.isTemplate = false
        return image
    }

    private static func swatch(_ light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let hex = isDark ? dark : light
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1
            )
        }
    }
}

extension UsageWindow {
    var meterTitle: String {
        let duration = switch kind {
        case .fiveHour: "5h"
        case .weekly: "7d"
        case .monthly: "mo"
        case .other: ""
        }
        guard !duration.isEmpty else { return label ?? "·" }
        return label.map { "\($0) \(duration)" } ?? duration
    }
}

/// Usage as people choose accounts: by what's left, never by what's used.
enum UsageText {
    static func spokenWindow(_ w: UsageWindow) -> String {
        let period = switch w.kind {
        case .fiveHour: "5-hour limit"
        case .weekly: "7-day limit"
        case .monthly: "monthly limit"
        case .other: "limit"
        }
        return w.label.map { "\($0) \(period)" } ?? period
    }

    /// Percent of the window still available, 0...100.
    static func left(_ w: UsageWindow) -> Double { max(0, 100 - w.usedPercent) }

    static func isEmpty(_ w: UsageWindow) -> Bool { w.usedPercent >= 100 }

    /// "62%", "<1%". Rounds down so it never promises more than there is.
    static func percentLeft(_ w: UsageWindow) -> String {
        let left = left(w)
        return left > 0 && left < 1 ? "<1%" : "\(Int(left))%"
    }

    static func spokenLeft(_ w: UsageWindow) -> String {
        isEmpty(w) ? "empty" : "\(percentLeft(w).replacingOccurrences(of: "%", with: "")) percent left"
    }

    /// Calm ink while plenty remains, yellow at 20% left or less, red only when empty.
    static func barColor(left: Double) -> Color {
        left <= 0 ? Bauspiel.Palette.red : left < 21 ? Bauspiel.Palette.yellow : Bauspiel.Palette.ink
    }

    /// When an empty window refills: "back in 42m", "back in 1h 12m", "back Thu".
    static func back(_ date: Date?, now: Date) -> String? {
        guard let date, let short = reset(date, now: now) else { return nil }
        if short == "now" { return "back any minute" }
        return date.timeIntervalSince(now) < 24 * 3600 ? "back in \(short)" : "back \(short)"
    }

    /// "now", "42m", "1h 12m", "Thu", "Oct 30".
    static func reset(_ date: Date?, now: Date) -> String? {
        guard let date else { return nil }
        let minutes = Int(date.timeIntervalSince(now) / 60)
        if minutes < 1 { return "now" }
        if minutes < 60 { return "\(minutes)m" }
        if minutes < 24 * 60 { return minutes % 60 == 0 ? "\(minutes / 60)h" : "\(minutes / 60)h \(minutes % 60)m" }
        if minutes < 7 * 24 * 60 - 60 { return date.formatted(.dateTime.weekday(.abbreviated)) }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    /// Spoken form of `reset` ("resets in 2 hours, 10 minutes") or, for an empty window, of `back`.
    static func spokenReset(_ date: Date?, now: Date, empty: Bool = false) -> String? {
        guard let date else { return nil }
        let verb = empty ? "back" : "resets"
        let seconds = date.timeIntervalSince(now)
        if seconds < 60 { return empty ? "back any minute" : "resets now" }
        if seconds < 24 * 3600 {
            return "\(verb) in " + Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes], width: .wide))
        }
        return "\(verb) " + date.formatted(.dateTime.weekday(.wide).month(.wide).day())
    }

    /// "62 percent left, resets in 2 hours", read after the window name ("5-hour limit").
    static func spoken(_ w: UsageWindow, now: Date) -> String {
        [spokenLeft(w), spokenReset(w.resetsAt, now: now, empty: isEmpty(w))].compactMap { $0 }.joined(separator: ", ")
    }

    /// Live limits are asked every 5 minutes, up to a minute late: older than two rounds means they stopped coming.
    static let liveFor: TimeInterval = 10 * 60

    /// "updated 2h ago" once numbers are older than 30 minutes (the slowest source asks every 15).
    static func stale(_ asOf: Date, now: Date) -> String? {
        guard now.timeIntervalSince(asOf) >= 30 * 60 else { return nil }
        return updated(asOf, now: now)
    }

    /// Always shown for measurements saved by another app, even when recent.
    static func updated(_ asOf: Date, now: Date) -> String {
        let minutes = Int(now.timeIntervalSince(asOf) / 60)
        if minutes < 1 { return "just updated" }
        if minutes < 60 { return "updated \(minutes)m ago" }
        if minutes < 24 * 60 { return "updated \(minutes / 60)h ago" }
        return "updated " + asOf.formatted(.dateTime.month(.abbreviated).day())
    }

    /// "$12 balance", "$4.20 extra usage", "120 credits".
    static func credits(_ c: Credits) -> String {
        let isCurrency = c.currency.count == 3 && c.currency == c.currency.uppercased()
        if isCurrency {
            let cents = c.amount.rounded() == c.amount ? 0 : 2
            return c.amount.formatted(.currency(code: c.currency).precision(.fractionLength(cents))) + " " + c.label
        }
        return "\(c.amount.formatted(.number.precision(.fractionLength(0...2)))) \(c.currency)"
    }

    static func resets(_ n: Int) -> String { n == 1 ? "1 reset left" : "\(n) resets left" }

    /// Main windows, shortest first, followed by any Fable limits Claude reports.
    static func meters(_ usage: UsageSnapshot?, for provider: Provider) -> [UsageWindow] {
        guard let usage else { return [] }
        let order: [UsageWindow.Kind] = [.fiveHour, .weekly, .monthly]
        let main = order.compactMap { usage.window($0) }
        if provider == .antigravity {
            return main.map { window in
                var gemini = window
                gemini.label = "Gemini"
                return gemini
            } + usage.windows.filter { $0.label != nil }
        }
        guard provider == .claude else { return main }
        return main + usage.windows.filter {
            $0.label?.range(of: #"\bfable\b"#, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }
}

/// Copies a sign-in link to open in another browser window; reads "copied" for a moment after.
struct CopyLinkButton: View {
    let link: URL
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(link.absoluteString, forType: .string)
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(2))
                copied = false
            }
        } label: {
            LabelText(copied ? "Copied" : "Copy link", role: Bauspiel.Typography.smallLabel)
        }
        .buttonStyle(BauspielQuietButtonStyle())
    }
}

/// Window names as a person says them: "Claude", "Claude and ai44", "A, B and C".
func windowList(_ labels: [String]) -> String {
    guard let last = labels.last else { return "" }
    return labels.count == 1 ? last : labels.dropLast().joined(separator: ", ") + " and " + last
}
