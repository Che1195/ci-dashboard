import Foundation

/// One Mac with the runners that live on it.
struct HostGroup: Identifiable, Sendable, Equatable {
    var id: UUID { host.id }
    let host: HostConfig
    var runners: [RunnerRow]
}

/// A finished workflow run, for "Recent runs".
struct CompletedRun: Identifiable, Sendable, Equatable {
    let id: Int
    let repo: String
    let workflow: String
    let title: String
    let branch: String
    /// success | failure | cancelled | skipped | timed_out | action_required | neutral | stale | startup_failure
    let conclusion: String
    /// When the run was created (queued): GitHub lists runs newest-created first, and so does Recent runs.
    let createdAt: Date
    let startedAt: Date?
    let finishedAt: Date
    let url: String?

    var duration: TimeInterval? {
        guard let startedAt else { return nil }
        let d = finishedAt.timeIntervalSince(startedAt)
        return d >= 0 ? d : nil
    }
}

/// Pure rules for the fleet view: which runner lives on which Mac, and which host readings need a look.
enum FleetRules {
    // MARK: Grouping

    /// The host whose longest matching prefix (case-insensitive) is longest across every host, or nil.
    /// `studio-max-vm-1` goes to the host with `studio-max-`, not the one with `studio-`.
    static func host(for runner: String, in hosts: [HostConfig]) -> HostConfig? {
        let name = runner.lowercased()
        var best: (host: HostConfig, length: Int)?
        for host in hosts {
            for raw in host.runnerPrefixes {
                let prefix = raw.trimmingCharacters(in: .whitespaces).lowercased()
                guard !prefix.isEmpty, name.hasPrefix(prefix) else { continue }
                if prefix.count > (best?.length ?? 0) { best = (host, prefix.count) }
            }
        }
        return best?.host
    }

    /// Every runner on the dashboard, placed on its Mac; the ones no prefix matches go to `unassigned`, so no
    /// runner ever disappears. A runner in two repos shows once per repo (each row is its own registration).
    static func group(_ dash: Dashboard, hosts: [HostConfig]) -> (hosts: [HostGroup], unassigned: [RunnerRow]) {
        var groups = hosts.map { HostGroup(host: $0, runners: []) }
        var unassigned: [RunnerRow] = []
        var seen = Set<String>()
        for runner in dash.lanes.flatMap(\.runners) where seen.insert(runner.id).inserted {
            if let host = host(for: runner.name, in: hosts), let i = groups.firstIndex(where: { $0.host.id == host.id }) {
                groups[i].runners.append(runner)
            } else {
                unassigned.append(runner)
            }
        }
        for i in groups.indices { groups[i].runners.sort(by: runnerOrder) }
        return (groups, unassigned.sorted(by: runnerOrder))
    }

    /// Problems first, then busy, then by name.
    static func runnerOrder(_ a: RunnerRow, _ b: RunnerRow) -> Bool {
        func rank(_ s: RunnerState) -> Int {
            switch s {
            case .holding: 0
            case .busy: 1
            case .idle: 2
            case .offline: 3
            case .notRegistered: 4
            case .disabled: 5
            }
        }
        if rank(a.state) != rank(b.state) { return rank(a.state) < rank(b.state) }
        let byName = a.name.localizedStandardCompare(b.name)
        if byName != .orderedSame { return byName == .orderedAscending }
        return a.repo.localizedStandardCompare(b.repo) == .orderedAscending
    }

    // MARK: Host alerts

    static let thermalWarnC = 85.0
    static let thermalAlarmC = 95.0

    /// A Mac's problems, worst first. Disk and thermal are judged only from a current reading: a Mac that stopped
    /// answering says so instead of repeating old numbers.
    static func alerts(_ status: HostStatus) -> [(level: OverallLevel, reason: String)] {
        let name = status.config.name
        if let error = status.error {
            return [(.orange, "\(name) \(error)")]
        }
        guard let t = status.telemetry else { return [] }
        var out: [(OverallLevel, String)] = []
        if t.thermal == .critical {
            out.append((.red, "\(name) thermal state is Critical"))
        } else if let peak = t.diePeakC, peak >= thermalAlarmC {
            out.append((.red, "\(name) die at \(Int(peak.rounded())) °C"))
        } else if t.thermal == .serious {
            out.append((.orange, "\(name) thermal state is Serious"))
        } else if let peak = t.diePeakC, peak >= thermalWarnC {
            out.append((.orange, "\(name) die at \(Int(peak.rounded())) °C"))
        }
        if let gb = t.diskFreeGB, status.config.diskFloorGB > 0, gb < Double(status.config.diskFloorGB) {
            out.append((.orange,
                        "\(name) free disk \(Int(gb)) GB (under \(status.config.diskFloorGB) GB CI floor)"))
        }
        return out
    }

    /// The worst host alert level, for a host's dot: green when fine, nil when not read yet.
    static func level(_ status: HostStatus) -> OverallLevel? {
        if status.telemetry == nil && status.error == nil { return nil }
        return alerts(status).map(\.level).max() ?? .green
    }

    /// Judged only from a current reading, like `alerts`: an unreachable Mac's old number isn't highlighted.
    static func isLowDisk(_ status: HostStatus) -> Bool {
        guard status.isCurrent, let gb = status.telemetry?.diskFreeGB, status.config.diskFloorGB > 0 else { return false }
        return gb < Double(status.config.diskFloorGB)
    }

    /// Adds the hosts' problems to the GitHub status, worst first (a red host problem shows above an orange GitHub
    /// one). Host problems never lower a level.
    static func merge(_ status: OverallStatus, hosts: [HostStatus]) -> OverallStatus {
        var out = status
        for host in hosts {
            for alert in alerts(host) { out.add(alert.reason, alert.level) }
        }
        return out
    }

    // MARK: Recent runs

    static let recentLimit = 10

    static func completed(_ run: APIRun, repo: String) -> CompletedRun? {
        guard run.status == nil || run.status == "completed" else { return nil }
        return CompletedRun(
            id: run.id, repo: repo, workflow: run.name ?? "Workflow",
            title: run.display_title ?? "", branch: run.head_branch ?? "",
            conclusion: run.conclusion ?? "unknown",
            createdAt: run.created_at,
            // A duration needs a real start and a real end: `created_at` is when the run was queued, and a run with
            // no `updated_at` has no known end, so either missing shows "—" rather than an invented 0s.
            startedAt: run.updated_at == nil ? nil : run.run_started_at,
            finishedAt: run.updated_at ?? run.run_started_at ?? run.created_at,
            url: run.html_url)
    }

    /// The `limit` most recently created finished runs across repos, newest-created first. Each repo's list is
    /// GitHub's first page of completed runs, which GitHub orders by `created_at` (newest first), so merging those
    /// pages by `created_at` gives the true newest `limit` across repos. It is not a finish-time order: a long run
    /// created earlier sorts below a short one created later, even if it finished last.
    static func recent(_ byRepo: [(repo: String, runs: [APIRun])], limit: Int = recentLimit) -> [CompletedRun] {
        byRepo.flatMap { item in item.runs.compactMap { completed($0, repo: item.repo) } }
            .sorted { $0.createdAt != $1.createdAt ? $0.createdAt > $1.createdAt : $0.id > $1.id }
            .prefix(limit).map { $0 }
    }

    // MARK: Formatting

    static func bytes(_ b: UInt64) -> String {
        let gb = Double(b) / 1e9
        if gb >= 1000 { return String(format: "%.2f TB", gb / 1000) }
        if gb >= 100 { return String(format: "%.0f GB", gb) }
        return String(format: "%.1f GB", gb)
    }

    /// Physical memory in binary GB (a "96 GB" Mac reports 103 079 215 104 bytes).
    static func memoryGB(_ b: UInt64) -> String {
        let gib = Double(b) / 1_073_741_824
        return gib >= 10 ? String(format: "%.0f GB", gib) : String(format: "%.1f GB", gib)
    }

    static func relative(_ date: Date, now: Date) -> String {
        let s = max(0, now.timeIntervalSince(date))
        if s < 60 { return "just now" }
        if s < 3600 { return "\(Int(s / 60))m ago" }
        if s < 86400 { return "\(Int(s / 3600))h ago" }
        return "\(Int(s / 86400))d ago"
    }
}
