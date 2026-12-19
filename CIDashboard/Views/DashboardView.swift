import AppKit
import SwiftUI

/// The dashboard window: jobs first, then each Mac with its health and runners, then recent runs.
struct DashboardView: View {
    let store: DashboardStore

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            content(now: context.date)
        }
        .toolbar {
            ToolbarItem(placement: .status) {
                if store.isRefreshing || store.isReadingTelemetry {
                    ProgressView().controlSize(.small)
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await store.refreshAll() }
                } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .keyboardShortcut("r")
                .help("Refresh now (⌘R)")
            }
            ToolbarItem(placement: .primaryAction) {
                SettingsLink { Label("Settings", systemImage: "gearshape") }
                    .help("Settings (⌘,)")
            }
        }
    }

    private func content(now: Date) -> some View {
        let overall = store.overall(at: now)
        let multiRepo = store.settings.repos.count > 1
        let grouped = FleetRules.group(store.dashboard, hosts: store.settings.hosts)
        return ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                FleetBanner(store: store, overall: overall, compact: false)
                if let snapshotError = store.snapshotError {
                    Label(snapshotError, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                if store.settings.repos.isEmpty { EmptyReposView() }
                JobsSection(dashboard: store.dashboard, now: now, showRepo: multiRepo,
                            allowedHosts: store.allowedLinkHosts)
                VStack(alignment: .leading, spacing: 10) {
                    SectionHeader(title: "Macs", count: store.hostStatuses.count,
                                  trailing: store.windowVisible ? "Health every 10 s" : nil)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 300, maximum: 520), spacing: 14, alignment: .top)],
                              alignment: .leading, spacing: 14) {
                        ForEach(store.hostStatuses) { status in
                            HostCard(status: status,
                                     history: store.histories[status.id] ?? MetricHistory(),
                                     runners: grouped.hosts.first { $0.id == status.id }?.runners ?? [],
                                     now: now, showRepo: multiRepo, store: store)
                        }
                    }
                }
                if !grouped.unassigned.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        SectionHeader(title: "Other runners", count: grouped.unassigned.count,
                                      trailing: "No Mac's runner prefix matches these")
                        RunnerList(runners: grouped.unassigned, now: now, showRepo: multiRepo, store: store)
                            .padding(.vertical, 4)
                            .card()
                    }
                }
                RecentRunsSection(runs: store.recentRuns, error: store.recentRunsError, now: now,
                                  showRepo: multiRepo, allowedHosts: store.allowedLinkHosts)
                footer
            }
            .padding(20)
            .frame(maxWidth: 1240, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let rate = store.rateLimit {
                Text("GitHub API: \(rate.remaining.formatted()) of \(rate.limit.formatted()) calls left this hour")
            } else {
                Text("GitHub API: unknown")
            }
            Spacer()
            ReadOnlyBadge()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

// MARK: - Jobs

struct JobsSection: View {
    let dashboard: Dashboard
    let now: Date
    let showRepo: Bool
    var allowedHosts: Set<String> = GitHubLink.allowedHosts()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "Active & Queued Jobs", count: dashboard.running.count + dashboard.queued.count)
            VStack(spacing: 0) {
                if dashboard.running.isEmpty && dashboard.queued.isEmpty {
                    Label("Nothing running or waiting.", systemImage: "checkmark.circle")
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                ForEach(dashboard.running) { job in
                    JobRow(job: job, now: now, running: true, showRepo: showRepo, allowedHosts: allowedHosts)
                    if job.id != dashboard.running.last?.id || !dashboard.queued.isEmpty {
                        Divider().padding(.leading, 40)
                    }
                }
                ForEach(dashboard.queued) { job in
                    JobRow(job: job, now: now, running: false, showRepo: showRepo, allowedHosts: allowedHosts)
                    if job.id != dashboard.queued.last?.id { Divider().padding(.leading, 40) }
                }
            }
            .card()
        }
    }
}

struct JobRow: View {
    let job: JobInfo
    let now: Date
    let running: Bool
    let showRepo: Bool
    var allowedHosts: Set<String> = GitHubLink.allowedHosts()

    var body: some View {
        let age = now.timeIntervalSince(running ? (job.startedAt ?? job.createdAt) : job.createdAt)
        let validatedURL = GitHubLink.validatedURL(job.url, allowedHosts: allowedHosts)
        let row = HStack(alignment: .center, spacing: 12) {
            Group {
                if running {
                    Image(systemName: "circle.dotted").symbolEffect(.rotate, options: .repeating).foregroundStyle(.blue)
                } else {
                    Image(systemName: job.stranded ? "exclamationmark.circle.fill" : "hourglass")
                        .foregroundStyle(JobText.queueColor(job, waited: age))
                }
            }
            .font(.body)
            .frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(job.name).font(.body.weight(.medium)).lineLimit(1)
                Text(JobText.context(job, showRepo: showRepo)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 12)
            if running {
                if let step = JobText.step(job) {
                    Text(step).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .help(job.currentStep ?? "")
                }
                Pill(text: job.runnerName ?? "assigning…", color: .blue, systemImage: "cpu")
                Text(Format.duration(age))
                    .font(.callout.monospacedDigit())
                    .frame(minWidth: 64, alignment: .trailing)
            } else {
                if job.stranded {
                    Pill(text: "Stranded", color: .red, systemImage: "exclamationmark.triangle.fill")
                        .help("No online runner carries every label this job asks for: \(StatusRules.requirement(job.labels))")
                } else if job.isSelfHosted {
                    Text(StatusRules.requirement(job.labels)).font(.caption.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text("waiting \(Format.duration(age))")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(JobText.queueColor(job, waited: age))
                    .frame(minWidth: 64, alignment: .trailing)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .contentShape(Rectangle())

        if validatedURL != nil {
            Button { openURL(job.url, allowedHosts: allowedHosts) } label: { row }
                .buttonStyle(.plain)
                .help("Open this job on GitHub")
        } else {
            row
        }
    }
}

// MARK: - Mac cards

struct HostCard: View {
    let status: HostStatus
    let history: MetricHistory
    let runners: [RunnerRow]
    let now: Date
    let showRepo: Bool
    let store: DashboardStore

    var body: some View {
        let t = status.telemetry
        let level = FleetRules.level(status)
        VStack(alignment: .leading, spacing: 12) {
            header(t, level: level)
            if let error = status.error {
                Label("\(status.config.name) \(error)",
                      systemImage: status.config.isLocal ? "exclamationmark.triangle" : "wifi.slash")
                    .font(.caption).foregroundStyle(.orange)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Grid(horizontalSpacing: 14, verticalSpacing: 12) {
                GridRow {
                    MetricTile(title: "CPU", value: HostText.cpu(t), detail: HostText.load(t)) {
                        Sparkline(points: history.samples.compactMap { s in s.cpu.map { (s.at, $0) } }, now: now,
                                  color: .blue, range: 0...100, label: "CPU", unit: "%")
                    }
                    MetricTile(title: "Memory", value: HostText.memoryUsed(t),
                               detail: t?.memFreePercent.map { "\($0)% free" }) {
                        if let used = t?.memUsedBytes, let total = t?.memTotalBytes, total > 0 {
                            CapacityBar(fraction: Double(used) / Double(total), color: .purple)
                        }
                    }
                }
                GridRow {
                    let floor = status.config.diskFloorGB
                    let lowDisk = FleetRules.isLowDisk(status)
                    MetricTile(title: "Free SSD", value: t?.diskFreeBytes.map(FleetRules.bytes) ?? "—",
                               detail: floor > 0 ? "floor \(floor) GB" : nil,
                               warning: lowDisk) {
                        if let free = t?.diskFreeBytes, let total = t?.diskTotalBytes, total > 0 {
                            CapacityBar(fraction: 1 - Double(free) / Double(total),
                                        marker: floor > 0 ? 1 - Double(floor) * 1e9 / Double(total) : nil,
                                        color: lowDisk ? .orange : .teal)
                        }
                    }
                    MetricTile(title: "Thermal", value: t?.thermal?.label ?? "—", detail: HostText.temp(t),
                               valueColor: HostText.thermalWarning(status)?.color ?? .primary) {
                        Sparkline(points: history.samples.compactMap { s in s.temp.map { (s.at, $0) } }, now: now,
                                  color: .orange, label: "Die temperature", unit: " °C")
                    }
                }
            }
            Divider()
            if runners.isEmpty {
                Text("No runners on this Mac.").font(.caption).foregroundStyle(.secondary)
            } else {
                RunnerList(runners: runners, now: now, showRepo: showRepo, store: store, inset: false)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .card(tint: level.flatMap { $0 >= .orange ? $0.color : nil })
    }

    private func header(_ t: HostTelemetry?, level: OverallLevel?) -> some View {
        HStack(alignment: .top, spacing: 8) {
            HealthDot(level: level, size: 10).padding(.top, 6)
            VStack(alignment: .leading, spacing: 2) {
                Text(status.config.name).font(.title3.weight(.semibold))
                Text(HostText.role(status.config, t)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 4) {
                ForEach(HostText.warnings(status), id: \.text) { w in
                    Pill(text: w.text, color: w.color, systemImage: w.icon, spoken: w.spoken)
                }
                if let at = t?.at, status.error == nil {
                    Text(FleetRules.relative(at, now: now)).font(.caption2).foregroundStyle(.tertiary)
                }
            }
        }
    }
}

struct MetricTile<Graphic: View>: View {
    let title: String
    let value: String
    var detail: String?
    var warning = false
    var valueColor: Color = .primary
    @ViewBuilder var graphic: () -> Graphic

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                if warning { Image(systemName: "exclamationmark.triangle.fill").font(.caption2).foregroundStyle(.orange) }
            }
            Text(value)
                .font(.title3.weight(.semibold).monospacedDigit())
                .foregroundStyle(warning ? .orange : valueColor)
                .lineLimit(1).minimumScaleFactor(0.8)
            graphic().frame(height: 22)
            Text(detail ?? " ").font(.caption2.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Runners

struct RunnerList: View {
    let runners: [RunnerRow]
    let now: Date
    let showRepo: Bool
    let store: DashboardStore
    var inset = true

    var body: some View {
        VStack(spacing: 0) {
            ForEach(runners) { runner in
                RunnerRowView(runner: runner, now: now, showRepo: showRepo)
                    .padding(.horizontal, inset ? 12 : 0)
                    .contextMenu {
                        // A local display setting only: nothing on GitHub or the runner changes.
                        if store.isDisabled(repo: runner.repo, name: runner.name) {
                            Button("Show \(runner.name) as offline again") {
                                store.setDisabled(repo: runner.repo, name: runner.name, false)
                            }
                        } else {
                            Button("Mark \(runner.name) as disabled on purpose") {
                                store.setDisabled(repo: runner.repo, name: runner.name, true)
                            }
                        }
                    }
                if runner.id != runners.last?.id { Divider().padding(.leading, inset ? 32 : 20) }
            }
        }
    }
}

struct RunnerRowView: View {
    let runner: RunnerRow
    let now: Date
    var showRepo = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            StateDot(state: runner.state).alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(runner.name).font(.callout.weight(.medium)).lineLimit(1)
                    if showRepo { Text(runner.repo).font(.caption2).foregroundStyle(.tertiary).lineLimit(1) }
                }
                if let job = runner.currentJob {
                    Text([job.name, job.currentStep].compactMap { $0 }.joined(separator: " → "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else if !labels.isEmpty {
                    Text(labels).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                }
                if let note { Text(note).font(.caption2).foregroundStyle(noteColor).lineLimit(1).truncationMode(.middle) }
            }
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 2) {
                Pill(text: runner.state.label, color: StateDot.color(runner.state))
                if let job = runner.currentJob, let started = job.startedAt {
                    Text(Format.duration(now.timeIntervalSince(started)))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    private var labels: String { StatusRules.customLabels(runner.labels).joined(separator: " · ") }

    private var note: String? {
        if runner.state == .disabled { return "Parked on purpose · right-click to change" }
        if runner.state == .notRegistered, let seen = runner.lastSeen {
            return "Between jobs or removed · last seen \(Format.duration(now.timeIntervalSince(seen))) ago"
        }
        if let error = runner.log?.error { return "Log unreadable: \(error)" }
        if let at = runner.log?.activity?.at { return "Log \(FleetRules.relative(at, now: now))" }
        return nil
    }

    private var noteColor: Color { runner.log?.error != nil && runner.state != .disabled ? .orange : .secondary }
}

// MARK: - Recent runs

struct RecentRunsSection: View {
    let runs: [CompletedRun]
    let error: String?
    let now: Date
    let showRepo: Bool
    var allowedHosts: Set<String> = GitHubLink.allowedHosts()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "Recent runs", count: runs.count)
                .help("The \(FleetRules.recentLimit) most recently created finished runs across the watched repos, newest first.")
            VStack(spacing: 0) {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                }
                if runs.isEmpty && error == nil {
                    Text("No finished runs yet.").font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                }
                ForEach(runs) { run in
                    RecentRunRow(run: run, now: now, showRepo: showRepo, allowedHosts: allowedHosts)
                    if run.id != runs.last?.id { Divider().padding(.leading, 40) }
                }
            }
            .card()
        }
    }
}

struct RecentRunRow: View {
    let run: CompletedRun
    let now: Date
    let showRepo: Bool
    var allowedHosts: Set<String> = GitHubLink.allowedHosts()

    var body: some View {
        let validatedURL = GitHubLink.validatedURL(run.url, allowedHosts: allowedHosts)
        let row = HStack(spacing: 12) {
            Image(systemName: Self.icon(run.conclusion)).foregroundStyle(Self.color(run.conclusion))
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(run.title.isEmpty ? run.workflow : run.title).font(.callout.weight(.medium)).lineLimit(1)
                Text([showRepo ? run.repo : nil, run.workflow, run.branch.isEmpty ? nil : run.branch]
                        .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 12)
            Pill(text: Self.label(run.conclusion), color: Self.color(run.conclusion))
            Text(run.duration.map(Format.duration) ?? "—")
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                .frame(minWidth: 64, alignment: .trailing)
            Text(FleetRules.relative(run.finishedAt, now: now))
                .font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                .frame(minWidth: 56, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .contentShape(Rectangle())

        if validatedURL != nil {
            Button { openURL(run.url, allowedHosts: allowedHosts) } label: { row }
                .buttonStyle(.plain)
                .help("Open this run on GitHub")
        } else {
            row
        }
    }

    static func label(_ c: String) -> String {
        switch c {
        case "success": "Success"
        case "failure": "Failed"
        case "cancelled": "Cancelled"
        case "skipped": "Skipped"
        case "timed_out": "Timed out"
        case "action_required": "Action required"
        case "startup_failure": "Startup failure"
        default: c.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    static func color(_ c: String) -> Color {
        switch c {
        case "success": .green
        case "failure", "timed_out", "startup_failure": .red
        case "action_required": .orange
        default: .secondary
        }
    }

    static func icon(_ c: String) -> String {
        switch c {
        case "success": "checkmark.circle.fill"
        case "failure", "timed_out", "startup_failure": "xmark.circle.fill"
        case "cancelled": "slash.circle"
        case "action_required": "exclamationmark.circle.fill"
        default: "minus.circle"
        }
    }
}
