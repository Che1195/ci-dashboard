import AppKit
import SwiftUI

/// Opening a page in the browser is read-only; only HTTPS URLs on approved GitHub hosts are passed to macOS.
@discardableResult
func openURL(_ string: String?, allowedHosts: Set<String> = GitHubLink.allowedHosts(),
             opener: (URL) -> Bool = { NSWorkspace.shared.open($0) }) -> Bool {
    GitHubLink.open(string, allowedHosts: allowedHosts, opener: opener)
}

extension OverallLevel {
    var color: Color { Color(nsColor: StatusIcon.color(self)) }
}

extension ThermalLevel {
    var color: Color {
        switch self {
        case .nominal: .green
        case .fair: .yellow
        case .serious: .orange
        case .critical: .red
        }
    }
}

/// A small tinted capsule: a state, a conclusion, a warning.
struct Pill: View {
    let text: String
    var color: Color = .secondary
    var systemImage: String?
    /// What VoiceOver says, when the visible text is abbreviated.
    var spoken: String?

    var body: some View {
        HStack(spacing: 3) {
            if let systemImage { Image(systemName: systemImage).imageScale(.small) }
            Text(text)
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(color)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(color.opacity(0.14), in: Capsule())
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken ?? text)
    }
}

struct Chip: View {
    let text: String
    let systemImage: String

    var body: some View {
        Label(text, systemImage: systemImage)
            .font(.caption)
            .labelStyle(.titleAndIcon)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.quaternary.opacity(0.7), in: Capsule())
            .lineLimit(1)
    }
}

struct StateDot: View {
    let state: RunnerState

    static func color(_ state: RunnerState) -> Color {
        switch state {
        case .busy: .blue
        case .idle: .green
        case .offline: .orange
        case .disabled: .secondary
        case .holding: .red
        case .notRegistered: .secondary
        }
    }

    var body: some View {
        Group {
            if state == .notRegistered || state == .offline || state == .disabled {
                Circle().strokeBorder(Self.color(state), lineWidth: 1.5)
            } else {
                Circle().fill(Self.color(state))
            }
        }
        .frame(width: 8, height: 8)
        .frame(width: 10)
        .accessibilityLabel(state.label)
    }
}

/// A host's overall health: filled in its worst alert colour; hollow before the first reading.
struct HealthDot: View {
    let level: OverallLevel?
    var size: CGFloat = 8

    var body: some View {
        Group {
            if let level {
                Circle().fill(level == .green ? Color.green : level.color)
            } else {
                Circle().strokeBorder(Color(nsColor: .tertiaryLabelColor), lineWidth: 1.5)
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(level.map { $0 == .green ? "healthy" : StatusIcon.word($0) } ?? "not read yet")
    }
}

/// A 15-minute line with a soft fill, on a true time axis: the right edge is now, the left edge 15 minutes ago, and a
/// sample older than that drops off even if no newer one arrives. `range` fixes the scale (CPU is 0–100); otherwise
/// it fits the data. VoiceOver reads a short summary instead of the drawing.
struct Sparkline: View {
    let points: [(at: Date, value: Double)]
    let now: Date
    var window: TimeInterval = MetricHistory.window
    var color: Color = .accentColor
    var range: ClosedRange<Double>?
    /// What the values are, for VoiceOver: "CPU", "Die temperature".
    var label = "Trend"
    var unit = ""

    /// Samples inside the window, oldest first.
    static func visible(_ points: [(at: Date, value: Double)], now: Date, window: TimeInterval) -> [(at: Date, value: Double)] {
        points.filter { now.timeIntervalSince($0.at) <= window && $0.at <= now }
    }

    /// "rising", "falling" or "steady" by more than 10 % of the range shown, from the first to the last sample.
    static func summary(_ points: [(at: Date, value: Double)], label: String, unit: String) -> String {
        guard let first = points.first?.value, let last = points.last?.value, points.count >= 2 else {
            return "\(label): not enough readings yet"
        }
        let values = points.map(\.value)
        let lo = values.min() ?? last, hi = values.max() ?? last
        let delta = last - first
        let threshold = max((hi - lo) * 0.1, 1)
        let trend = delta > threshold ? "rising" : (delta < -threshold ? "falling" : "steady")
        func f(_ v: Double) -> String { "\(Int(v.rounded()))\(unit)" }
        return "\(label) over 15 minutes, \(trend): now \(f(last)), low \(f(lo)), high \(f(hi))"
    }

    var body: some View {
        let shown = Self.visible(points, now: now, window: window)
        Canvas { context, size in
            guard shown.count >= 2 else {
                var base = Path()
                base.move(to: CGPoint(x: 0, y: size.height - 0.5))
                base.addLine(to: CGPoint(x: size.width, y: size.height - 0.5))
                context.stroke(base, with: .color(.secondary.opacity(0.25)), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                return
            }
            let values = shown.map(\.value)
            let lo = range?.lowerBound ?? max(0, (values.min() ?? 0) - 3)
            let hi = range?.upperBound ?? ((values.max() ?? 1) + 3)
            let span = max(hi - lo, 0.001)
            let points = shown.map { p in
                CGPoint(x: size.width * CGFloat(1 - now.timeIntervalSince(p.at) / window),
                        y: size.height - CGFloat((min(max(p.value, lo), hi) - lo) / span) * (size.height - 2) - 1)
            }
            var line = Path()
            line.addLines(points)
            var fill = line
            fill.addLine(to: CGPoint(x: points.last?.x ?? size.width, y: size.height))
            fill.addLine(to: CGPoint(x: points.first?.x ?? 0, y: size.height))
            fill.closeSubpath()
            context.fill(fill, with: .linearGradient(
                Gradient(colors: [color.opacity(0.28), color.opacity(0.02)]),
                startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
            context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
        .accessibilityElement()
        .accessibilityLabel(Self.summary(shown, label: label, unit: unit))
    }
}

/// A thin capacity bar with an optional marker (the disk floor).
struct CapacityBar: View {
    /// 0…1 used.
    let fraction: Double
    var marker: Double?
    var color: Color = .accentColor

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(color).frame(width: max(4, geo.size.width * min(max(fraction, 0), 1)))
                if let marker {
                    Rectangle().fill(Color.primary.opacity(0.55))
                        .frame(width: 1.5, height: geo.size.height + 4)
                        .offset(x: geo.size.width * min(max(marker, 0), 1) - 0.75)
                }
            }
        }
        .frame(height: 5)
        .accessibilityHidden(true)
    }
}

/// The card surface used in the window: a quiet fill and hairline, not glass (glass is for controls).
struct CardBackground: ViewModifier {
    var tint: Color?

    func body(content: Content) -> some View {
        content
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(tint.map { $0.opacity(0.55) } ?? Color(nsColor: .separatorColor).opacity(0.7),
                                  lineWidth: tint == nil ? 0.5 : 1)
            }
    }
}

extension View {
    func card(tint: Color? = nil) -> some View { modifier(CardBackground(tint: tint)) }

    /// Liquid Glass buttons on macOS 26 and later when built with Swift 6.2 (Xcode 26) or newer; a visible bordered
    /// button otherwise, so the controls never fade into the background.
    @ViewBuilder func glassButton() -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            buttonStyle(.glass)
        } else {
            buttonStyle(.bordered)
        }
        #else
        buttonStyle(.bordered)
        #endif
    }
}

/// Groups glass controls so they blend and morph together (macOS 26, Swift 6.2); a plain stack before.
struct GlassGroup<Content: View>: View {
    var spacing: CGFloat = 6
    @ViewBuilder var content: () -> Content

    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: spacing) { HStack(spacing: spacing, content: content) }
        } else {
            HStack(spacing: spacing, content: content)
        }
        #else
        HStack(spacing: spacing, content: content)
        #endif
    }
}

/// Section heading with a count, in the system's grouped style.
struct SectionHeader: View {
    let title: String
    var count: Int?
    var trailing: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).font(.headline)
            if let count { Text("\(count)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary) }
            Spacer()
            if let trailing { Text(trailing).font(.caption).foregroundStyle(.secondary) }
        }
        .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - Shared text

enum JobText {
    static func context(_ job: JobInfo, showRepo: Bool) -> String {
        var parts: [String] = []
        if showRepo { parts.append(job.repo) }
        parts.append(job.workflow)
        if !job.branch.isEmpty { parts.append(job.branch) }
        return parts.joined(separator: " · ")
    }

    static func step(_ job: JobInfo) -> String? {
        if let n = job.stepNumber, let total = job.stepCount { return "step \(n) of \(total)" }
        return nil
    }

    static func queueColor(_ job: JobInfo, waited: TimeInterval) -> Color {
        if job.stranded { return .red }
        switch StatusRules.queueColorLevel(waited: waited) {
        case .red: return .red
        case .orange: return .orange
        default: return .secondary
        }
    }
}

enum HostText {
    static func cpu(_ t: HostTelemetry?) -> String {
        t?.cpuPercent.map { String(format: "%.0f%%", $0) } ?? "—"
    }

    static func load(_ t: HostTelemetry?) -> String? {
        guard let load = t?.load1 else { return nil }
        if let cores = t?.cores { return String(format: "load %.1f / %d cores", load, cores) }
        return String(format: "load %.1f", load)
    }

    static func memoryUsed(_ t: HostTelemetry?) -> String {
        guard let used = t?.memUsedBytes else { return "—" }
        return FleetRules.memoryGB(used)
    }

    static func temp(_ t: HostTelemetry?) -> String? {
        guard let avg = t?.dieAvgC, let peak = t?.diePeakC else { return nil }
        return String(format: "%.0f° avg · %.0f° peak", avg, peak)
    }

    /// Die °C when the sensors answered, else the thermal state.
    static func tempShort(_ t: HostTelemetry?) -> String {
        if let peak = t?.diePeakC { return String(format: "%.0f °C", peak) }
        return t?.thermal?.label ?? "—"
    }

    static func role(_ config: HostConfig, _ t: HostTelemetry?) -> String {
        var parts = [config.role].filter { !$0.isEmpty }
        if let cores = t?.cores { parts.append("\(cores) cores") }
        if let mem = t?.memTotalBytes { parts.append(FleetRules.memoryGB(mem)) }
        return parts.joined(separator: " · ")
    }

    /// The thermal warning, judged like `FleetRules.alerts`: the thermal state when it is Serious or worse, else a
    /// hot die (85 °C orange, 95 °C red), the worse of the two winning. nil when fine or not current.
    static func thermalWarning(_ status: HostStatus) -> (text: String, color: Color)? {
        guard status.isCurrent, let t = status.telemetry else { return nil }
        let peak = t.diePeakC
        if t.thermal == .critical { return (ThermalLevel.critical.label, .red) }
        if let peak, peak >= FleetRules.thermalAlarmC { return ("\(Int(peak.rounded())) °C", .red) }
        if t.thermal == .serious { return (ThermalLevel.serious.label, .orange) }
        if let peak, peak >= FleetRules.thermalWarnC { return ("\(Int(peak.rounded())) °C", .orange) }
        return nil
    }

    /// Short warnings for a host strip or card header, worst first. `compact` (the popover strip) drops "free"
    /// from the disk pill; the drive icon and the spoken label still say what it is.
    static func warnings(_ status: HostStatus, compact: Bool = false)
        -> [(text: String, color: Color, icon: String, spoken: String)] {
        if status.error != nil {
            return status.config.isLocal
                ? [("No reading", .orange, "exclamationmark.triangle", "No reading")]
                : [("Unreachable", .orange, "wifi.slash", "Unreachable")]
        }
        var out: [(String, Color, String, String)] = []
        if let thermal = thermalWarning(status) {
            out.append((thermal.text, thermal.color, "thermometer.high", "Hot: \(thermal.text)"))
        }
        if FleetRules.isLowDisk(status), let gb = status.telemetry?.diskFreeGB {
            let free = "\(Int(gb)) GB free"
            out.append((compact ? "\(Int(gb)) GB" : free, .orange, "internaldrive", "Low disk: \(free)"))
        }
        return out
    }
}
