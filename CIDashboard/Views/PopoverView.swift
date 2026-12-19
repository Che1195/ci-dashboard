import AppKit
import SwiftUI

/// The menu-bar popover: the fleet at a glance, then what's running and waiting.
struct PopoverView: View {
    let store: DashboardStore
    @Environment(\.openWindow) private var openWindow

    static let width: CGFloat = 400
    /// Every host strip is exactly this wide, whatever it shows: the popover's content width.
    static let stripWidth: CGFloat = width - 24
    /// A concrete label colour, not the hierarchical `.primary`: inside glass that resolves through vibrancy and can
    /// wash out on a light background.
    static let footerInk = Color(nsColor: .labelColor)

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            content(now: context.date)
        }
        .frame(width: Self.width)
    }

    private func content(now: Date) -> some View {
        let overall = store.overall(at: now)
        let multiRepo = store.settings.repos.count > 1
        return VStack(spacing: 0) {
            FleetBanner(store: store, overall: overall, compact: true)
                .padding(12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if store.settings.repos.isEmpty {
                        EmptyReposView()
                    }
                    VStack(spacing: 2) {
                        ForEach(store.hostStatuses) { status in
                            HostStrip(status: status, width: Self.stripWidth)
                        }
                    }
                    jobs(now: now, multiRepo: multiRepo)
                }
                .frame(width: Self.width - 24, alignment: .leading)
                .padding(12)
            }
            .frame(maxHeight: 460)
            .fixedSize(horizontal: false, vertical: true)
            Divider()
            footer
        }
        .background(.background)
    }

    @ViewBuilder
    private func jobs(now: Date, multiRepo: Bool) -> some View {
        let d = store.dashboard
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(title: "Running now", count: d.running.count)
            if d.running.isEmpty {
                Text("Nothing running.").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(d.running.prefix(6)) { job in
                CompactJobRow(job: job, now: now, running: true, showRepo: multiRepo, allowedHosts: store.allowedLinkHosts)
            }
            if d.running.count > 6 { more(d.running.count - 6) }
        }
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(title: "Queued", count: d.queued.count)
            if d.queued.isEmpty {
                Text("Nothing waiting.").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(d.queued.prefix(6)) { job in
                CompactJobRow(job: job, now: now, running: false, showRepo: multiRepo, allowedHosts: store.allowedLinkHosts)
            }
            if d.queued.count > 6 { more(d.queued.count - 6) }
        }
    }

    private func more(_ n: Int) -> some View {
        Button("\(n) more in the window…", action: showWindow)
            .buttonStyle(.link).font(.caption)
    }

    private func showWindow() {
        openWindow(id: "dashboard")
        NSApp.activate()
    }

    private var footer: some View {
        HStack(spacing: 6) {
            GlassGroup {
                Button(action: showWindow) { Label("Open Window", systemImage: "macwindow").foregroundStyle(Self.footerInk) }
                    .keyboardShortcut("o")
                    .help("Open the dashboard window (⌘O)")
                Button {
                    Task { await store.refreshAll() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise").foregroundStyle(Self.footerInk)
                }
                .keyboardShortcut("r")
                .help("Refresh now (⌘R)")
                SettingsLink { Label("Settings", systemImage: "gearshape").foregroundStyle(Self.footerInk) }
                    .help("Settings (⌘,)")
            }
            .labelStyle(.iconOnly)
            .glassButton()
            Spacer()
            ReadOnlyBadge()
            Button { NSApp.terminate(nil) } label: { Text("Quit").foregroundStyle(Color(nsColor: .secondaryLabelColor)) }
                .buttonStyle(.plain)
                .help("Quit CI Dashboard")
        }
        .controlSize(.regular)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

struct ReadOnlyBadge: View {
    var body: some View {
        Label("Read-only", systemImage: "lock.fill")
            .labelStyle(.titleAndIcon)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(.quaternary.opacity(0.6), in: Capsule())
            .help("CI Dashboard only reads: it never cancels, re-runs or changes anything.")
    }
}

struct EmptyReposView: View {
    var body: some View {
        VStack(spacing: 6) {
            Text("No repos yet").font(.headline)
            Text("Add the repos whose CI runs on your Macs.").font(.callout).foregroundStyle(.secondary)
            SettingsLink { Text("Open Settings") }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }
}

/// Overall level, counts and the reasons behind anything not green.
struct FleetBanner: View {
    let store: DashboardStore
    let overall: OverallStatus
    let compact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                HealthDot(level: loading ? nil : overall.level, size: compact ? 10 : 12)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(compact ? .headline : .title3.weight(.semibold))
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer(minLength: 8)
                if store.isRefreshing || store.isReadingTelemetry {
                    ProgressView().controlSize(.small)
                }
            }
            if !overall.reasons.isEmpty {
                let shown = compact ? Array(overall.reasons.prefix(4)) : overall.reasons
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(shown.enumerated()), id: \.offset) { _, reason in
                        Label(reason, systemImage: icon)
                            .font(.callout)
                            .foregroundStyle(tone)
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .help(reason)
                    }
                    if overall.reasons.count > shown.count {
                        Text("+\(overall.reasons.count - shown.count) more").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(tone.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }

    private var loading: Bool { store.lastRefresh == nil && overall.level == .green }
    private var tone: Color { overall.level == .red ? .red : .orange }
    private var icon: String { overall.level == .red ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill" }

    private var title: String {
        if loading { return "Loading…" }
        switch overall.level {
        case .green: return "All clear"
        case .blue: return "CI is running"
        case .orange: return "Needs a look"
        case .red: return "Problem"
        }
    }

    private var subtitle: String {
        let d = store.dashboard
        let online = d.lanes.flatMap(\.runners).filter { [.busy, .idle].contains($0.state) }.count
        var parts = ["\(d.running.count) running", "\(d.queued.count) queued", "\(online) online"]
        if let gh = store.lastGitHubRefresh {
            if let log = store.lastLogRefresh, abs(log.timeIntervalSince(gh)) >= 10 {
                parts.append("GitHub \(gh.formatted(date: .omitted, time: .shortened))")
                parts.append("logs \(log.formatted(date: .omitted, time: .shortened))")
            } else {
                parts.append("updated \(gh.formatted(date: .omitted, time: .shortened))")
            }
        } else if let last = store.lastRefresh {
            parts.append("updated \(last.formatted(date: .omitted, time: .shortened))")
        } else if let log = store.lastLogRefresh {
            parts.append("logs \(log.formatted(date: .omitted, time: .shortened))")
            if !store.settings.repos.isEmpty { parts.append("GitHub pending") }
        }
        return parts.joined(separator: " · ")
    }
}

/// One line per Mac: name, health, CPU, memory, die temperature, and any warning. Laid out to fit
/// `width - 2 × padding` in every state (see `HostStripWidthTests.testHostStripsFitInEveryState`); the frame then
/// pins the strip to exactly `width`, so strips always line up edge to edge.
struct HostStrip: View {
    let status: HostStatus
    /// The strip's outer width; nil sizes to the content (measurement in tests).
    var width: CGFloat?

    static let padding: CGFloat = 8

    var body: some View {
        content
            .frame(width: width.map { $0 - 2 * Self.padding }, alignment: .leading)
            .padding(.horizontal, Self.padding)
            .padding(.vertical, 5)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .help(status.error.map { "\(status.config.name) \($0)" } ?? HostText.role(status.config, status.telemetry))
            .accessibilityElement(children: .combine)
    }

    /// The row itself, at its natural width.
    var content: some View {
        let t = status.telemetry
        return HStack(spacing: 6) {
            HealthDot(level: FleetRules.level(status))
            Text(status.config.name).font(.callout.weight(.medium)).lineLimit(1)
                .frame(width: 72, alignment: .leading)
            let warnings = HostText.warnings(status, compact: true)
            if status.error == nil {
                metric("cpu", HostText.cpu(t), label: "CPU", width: 46)
                metric("memorychip", HostText.memoryUsed(t), label: "Memory used", width: 58)
                // A thermal warning pill already says how hot it is; the plain reading would repeat it.
                if HostText.thermalWarning(status) == nil {
                    metric("thermometer.medium", HostText.tempShort(t), label: "Temperature", width: 62)
                }
            }
            Spacer(minLength: 4)
            ForEach(Array(warnings.enumerated()), id: \.offset) { _, w in
                Pill(text: w.text, color: w.color, systemImage: w.icon, spoken: w.spoken)
            }
        }
    }

    private func metric(_ icon: String, _ value: String, label: String, width: CGFloat) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon).imageScale(.small).foregroundStyle(.tertiary)
            Text(value).font(.callout.monospacedDigit()).foregroundStyle(.primary)
                .lineLimit(1).minimumScaleFactor(0.85)
        }
        .frame(width: width, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) \(value)")
    }
}

struct CompactJobRow: View {
    let job: JobInfo
    let now: Date
    let running: Bool
    let showRepo: Bool
    var allowedHosts: Set<String> = GitHubLink.allowedHosts()

    var body: some View {
        let validatedURL = GitHubLink.validatedURL(job.url, allowedHosts: allowedHosts)
        let row = HStack(spacing: 8) {
            if running {
                Image(systemName: "circle.dotted").symbolEffect(.rotate, options: .repeating)
                    .foregroundStyle(.blue).frame(width: 14)
            } else {
                Image(systemName: job.stranded ? "exclamationmark.circle" : "hourglass")
                    .foregroundStyle(JobText.queueColor(job, waited: waited)).frame(width: 14)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(job.name).font(.callout.weight(.medium)).lineLimit(1)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            Text(Format.duration(waited))
                .font(.callout.monospacedDigit())
                .foregroundStyle(running ? Color.primary : JobText.queueColor(job, waited: waited))
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())

        if validatedURL != nil {
            Button { openURL(job.url, allowedHosts: allowedHosts) } label: { row }
                .buttonStyle(.plain)
                .help("Open this job on GitHub")
        } else {
            row
        }
    }

    private var waited: TimeInterval { now.timeIntervalSince(running ? (job.startedAt ?? job.createdAt) : job.createdAt) }

    private var detail: String {
        var parts = [JobText.context(job, showRepo: showRepo)]
        if running {
            if let runner = job.runnerName { parts.append(runner) }
            if let step = JobText.step(job) { parts.append(step) }
        } else if job.stranded {
            parts.append("no runner can take it")
        }
        return parts.joined(separator: " · ")
    }
}
