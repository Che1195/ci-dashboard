import Foundation

enum MatchOutcome: Sendable, Equatable {
    case matched
    case notMatched
    case overBudget
}

enum HoldEvaluation: Sendable, Equatable {
    case holding
    case clear
    case unknown
    case overBudget

    var holdingBool: Bool? {
        switch self {
        case .holding: true
        case .clear: false
        case .unknown, .overBudget: nil
        }
    }
}

protocol PatternMatching: Sendable {
    func matches(_ regex: NSRegularExpression, in line: String, deadline: Date) -> MatchOutcome
}

/// Evaluates `NSRegularExpression` with a strict line-length ceiling and ICU `.reportProgress` deadline/step abort,
/// so a pathological pattern or huge line cannot stall log evaluation past its work budget.
struct BoundedRegexMatcher: PatternMatching {
    static let defaultMaxLineUTF16 = 32_768
    /// Safety step ceiling on ICU progress callbacks (ICU reports progress frequently on normal long lines).
    static let defaultMaxProgressChecks = 50_000

    let maxLineUTF16: Int
    let maxProgressChecks: Int

    init(maxLineUTF16: Int = defaultMaxLineUTF16, maxProgressChecks: Int = defaultMaxProgressChecks) {
        self.maxLineUTF16 = maxLineUTF16
        self.maxProgressChecks = maxProgressChecks
    }

    func matches(_ regex: NSRegularExpression, in line: String, deadline: Date) -> MatchOutcome {
        if Date() >= deadline || line.utf16.count > maxLineUTF16 { return .overBudget }
        let range = NSRange(line.startIndex..., in: line)
        var outcome: MatchOutcome = .notMatched
        var checks = 0
        regex.enumerateMatches(in: line, options: [.reportProgress], range: range) { result, flags, stop in
            if flags.contains(.progress) {
                checks += 1
                if checks >= maxProgressChecks || (checks & 0x3F) == 0 && Date() >= deadline {
                    outcome = .overBudget
                    stop.pointee = true
                }
                return
            }
            if result != nil {
                outcome = .matched
                stop.pointee = true
            }
        }
        return outcome
    }
}

/// Resolution of legacy name-only `disabledRunners` and `logSources` against observed runners across watched repos.
struct LegacyMappingResolution: Equatable, Sendable {
    /// Legacy lowercased runner name → unique target repo (lowercased).
    var migratedDisabled: [String: String] = [:]
    /// Legacy lowercased runner name → sorted candidate repos when more than one repo has that runner name.
    var ambiguousDisabled: [String: [String]] = [:]
    /// Legacy unqualified `LogSource.ID` → unique target repo (lowercased).
    var migratedLogSources: [LogSource.ID: String] = [:]
    /// Legacy unqualified `LogSource.ID` → sorted candidate repos when more than one repo has that runner name.
    var ambiguousLogSources: [LogSource.ID: [String]] = [:]

    var hasAmbiguity: Bool { !ambiguousDisabled.isEmpty || !ambiguousLogSources.isEmpty }
}

/// Pure rules: everything here is unit-tested and has no I/O.
enum StatusRules {
    /// Labels every runner carries; they never define a lane.
    static let genericLabels: Set<String> = [
        "self-hosted", "macos", "linux", "windows", "x64", "x86", "arm", "arm64",
    ]

    static let queuedWarnAfter: TimeInterval = 3 * 60
    static let queuedAlarmAfter: TimeInterval = 10 * 60
    static let rememberRunnersFor: TimeInterval = 24 * 60 * 60

    /// Custom labels, lowercased (GitHub matches labels case-insensitively) and sorted.
    static func customLabels(_ labels: [String]) -> [String] {
        Array(Set(labels.map { $0.lowercased() }).subtracting(genericLabels)).sorted()
    }

    static func laneKey(_ labels: [String]) -> String {
        let custom = customLabels(labels)
        return custom.isEmpty ? "self-hosted" : custom.joined(separator: " + ")
    }

    /// How recent the runner's own log line must be to count as online. GitHub reports a newly registered runner
    /// `offline` for about 5 minutes, and ephemeral runners re-register after every job, so for them GitHub's
    /// `status` is usually stale; a log line this fresh is better evidence. Past this, GitHub's status has caught up.
    static let logActivityWindow: TimeInterval = 6 * 60
    /// After the runner logs stopping, how long its last activity still counts: long enough for an ephemeral runner
    /// to register again (about 25 s on the Studio VMs), short enough that a runner that stays stopped shows Offline.
    static let restartGrace: TimeInterval = 90
    /// A log written on another machine may run a little ahead of this Mac's clock.
    static let clockSkewAllowance: TimeInterval = 60

    /// `disabled`: the user parked this runner on purpose, so being offline is expected. An online one still shows
    /// what it is doing, and a hold still wins. `activity`: the runner's own log; a fresh line there counts as online
    /// even while GitHub still says offline.
    static func runnerState(status: String, busy: Bool, holding: Bool?, disabled: Bool = false,
                            activity: LogActivity? = nil, now: Date = Date()) -> RunnerState {
        if holding == true { return .holding }
        if status == "online" { return busy ? .busy : .idle }
        if let activity, isFresh(activity, now: now) { return activity.busy ? .busy : .idle }
        return disabled ? .disabled : .offline
    }

    /// Fresh = within the window (the restart grace once the runner logged stopping), allowing for clock skew.
    static func isFresh(_ activity: LogActivity, now: Date) -> Bool {
        let age = now.timeIntervalSince(activity.at)
        return age < (activity.stopped ? restartGrace : logActivityWindow) && age > -clockSkewAllowance
    }

    /// The runner's own lines, as the GitHub Actions runner writes them: `2026-12-02 03:25:18Z: Listening for Jobs`.
    private static let activityRegex = try! NSRegularExpression(
        pattern: #"^(\d{4}-\d{2}-\d{2}) (\d{2}:\d{2}:\d{2})Z: (?:Listening for Jobs\s*$|(Running job): \S|Job .+ completed with result: (?:Succeeded|SucceededWithIssues|Failed|Canceled|Skipped|Abandoned)\s*$)"#)
    /// The runner saying it stopped. These lines carry no timestamp.
    private static let stopRegex = try! NSRegularExpression(
        pattern: #"^\W*(Exiting runner\.\.\.\s*$|Runner listener exit with \d+ return code(?:, stop the service, no retry needed\.|\.)?\s*$|Removed \.runner\s*$)"#)

    /// The latest runner line saying it is listening, running a job or finished one, and whether the runner logged
    /// stopping after it. nil when there is none.
    static func latestActivity(lines: [String]) -> LogActivity? {
        var stopped = false
        for line in lines.reversed() {
            let range = NSRange(line.startIndex..., in: line)
            if stopRegex.firstMatch(in: line, range: range) != nil { stopped = true; continue }
            guard let m = activityRegex.firstMatch(in: line, range: range),
                  let day = Range(m.range(at: 1), in: line), let time = Range(m.range(at: 2), in: line)
            else { continue }
            // Group 3 is only the `Running job` marker, so a job name of any characters can't affect the match.
            let running = m.range(at: 3).location != NSNotFound
            let stamp = "\(line[day])T\(line[time])Z"
            let parser = ISO8601DateFormatter()
            // Strict: a date the formatter would roll over (2026-11-31 to December 1) isn't the runner's.
            guard let at = parser.date(from: stamp), parser.string(from: at) == stamp else { continue }
            return LogActivity(at: at, busy: !stopped && running, stopped: stopped)
        }
        return nil
    }

    static let defaultMatchBudget: TimeInterval = 0.5

    /// Holding = the most recent line matching either pattern matches the hold pattern.
    /// Returns `.unknown` when no line matches either, or `.overBudget` when evaluation exceeds its work budget
    /// (so over-budget input can never clear an existing hold).
    static func evaluateHolding(
        lines: [String],
        holdPattern: String,
        clearPattern: String,
        budget: TimeInterval = defaultMatchBudget,
        matcher: PatternMatching = BoundedRegexMatcher()
    ) -> HoldEvaluation {
        guard let hold = regex(holdPattern) else { return .unknown }
        let clear = regex(clearPattern)
        let deadline = Date().addingTimeInterval(max(0, budget))
        for line in lines.reversed() {
            switch matcher.matches(hold, in: line, deadline: deadline) {
            case .matched: return .holding
            case .overBudget: return .overBudget
            case .notMatched: break
            }
            if let clear {
                switch matcher.matches(clear, in: line, deadline: deadline) {
                case .matched: return .clear
                case .overBudget: return .overBudget
                case .notMatched: break
                }
            }
        }
        return .unknown
    }

    /// Holding = the most recent line matching either pattern matches the hold pattern.
    /// Returns nil when no line matches either (unknown) or matching exceeded its work budget.
    static func isHolding(lines: [String], holdPattern: String, clearPattern: String) -> Bool? {
        evaluateHolding(lines: lines, holdPattern: holdPattern, clearPattern: clearPattern).holdingBool
    }

    /// A confirmed hold stays until the log shows a clear line. A read that fails, times out, or no longer contains
    /// either marker keeps the runner holding, with a note saying when the hold was last confirmed.
    /// `previous` and the returned `holds` map runner names to when each hold was last seen in the log; holds for
    /// runners that are no longer configured are dropped.
    static func stickyHolds(_ logs: [String: LogStatus], configured: [String], previous: [String: Date], now: Date)
        -> (logs: [String: LogStatus], holds: [String: Date]) {
        var out = logs
        var holds: [String: Date] = [:]
        for name in configured {
            let log = logs[name]
            switch log?.holding {
            case true?: holds[name] = now
            case false?: break
            case nil:
                guard let since = previous[name] else { continue }
                holds[name] = since
                out[name] = stillHolding(
                    since: since, now: now, why: log?.error ?? "no hold or clear line in the latest read",
                    lastLine: log?.lastLine)
            }
        }
        return (out, holds)
    }

    private static func stillHolding(since: Date, now: Date, why: String, lastLine: String? = nil) -> LogStatus {
        LogStatus(holding: true, lastLine: lastLine,
                  error: "still holding: last confirmed \(Format.duration(now.timeIntervalSince(since))) ago (\(why))")
    }

    /// Canonical runner keys named in a log source row, whether or not the row can be read yet (no path).
    static func namedRunners(_ sources: [LogSource]) -> Set<String> {
        Set(sources.filter { !$0.runnerName.isEmpty }.map(\.runnerKey))
    }

    /// Applies one refresh's log results to the confirmed holds, trusting only what the current settings back.
    /// `read` are the log sources as they were when the refresh started; `current` are the sources now.
    /// - A runner whose source is the same in both (see `LogSource.readsLike`) follows `stickyHolds`.
    /// - Any other runner keeps its earlier entry untouched: a source edited while the refresh ran (a half-typed
    ///   path or pattern) proves nothing, so it can neither end a hold nor start one. The same goes for a row that
    ///   has a runner name but no path yet.
    /// - A hold is dropped for having no log source only when `settingsCurrent` (no setting changed since the
    ///   refresh started) and no row names its runner.
    static func holdsAfterRefresh(
        _ logs: [String: LogStatus], read: [LogSource], current: [LogSource], settingsCurrent: Bool,
        previous: [String: Date], now: Date
    ) -> (logs: [String: LogStatus], holds: [String: Date]) {
        var wasRead: [String: LogSource] = [:]
        for source in LogReader.uniqueSources(read) { wasRead[source.runnerKey] = source }
        let unchanged = LogReader.uniqueSources(current)
            .filter { wasRead[$0.runnerKey]?.readsLike($0) == true }.map(\.runnerKey)
        let judged = Set(unchanged)
        var result = stickyHolds(logs.filter { judged.contains($0.key) }, configured: unchanged, previous: previous, now: now)
        let named = namedRunners(current)
        for (name, since) in previous where !judged.contains(name) {
            if named.contains(name) {
                result.holds[name] = since
                result.logs[name] = stillHolding(since: since, now: now, why: "its log source changed or has no path")
            } else if !settingsCurrent {
                result.holds[name] = since
            }
        }
        return result
    }

    /// Resolves legacy name-only `disabledRunners` and `logSources` (with empty `repo`) against observed runners
    /// in watched repos. Unique mappings are returned for migration; ambiguous ones are reported so the user can
    /// choose the target repo explicitly.
    static func resolveLegacyMappings(
        repos: [String],
        snapshots: [RepoSnapshot],
        seen: [SeenRunner],
        logSources: [LogSource],
        disabledRunners: [String],
        now: Date
    ) -> LegacyMappingResolution {
        let watched = Set(repos.map { $0.lowercased() }).union(snapshots.map { $0.repo.lowercased() })
        var reposByName: [String: Set<String>] = [:]
        var reposByLowerName: [String: Set<String>] = [:]
        for snap in snapshots {
            let repo = snap.repo.lowercased()
            for r in snap.runners {
                reposByName[r.name, default: []].insert(repo)
                reposByLowerName[r.name.lowercased(), default: []].insert(repo)
            }
        }
        for s in seen where now.timeIntervalSince(s.lastSeen) < rememberRunnersFor && watched.contains(s.repo.lowercased()) {
            let repo = s.repo.lowercased()
            reposByName[s.name, default: []].insert(repo)
            reposByLowerName[s.name.lowercased(), default: []].insert(repo)
        }

        var resolution = LegacyMappingResolution()
        for entry in disabledRunners {
            guard RunnerKey.parse(entry).repo == nil else { continue }
            let candidates = reposByLowerName[entry.lowercased()] ?? []
            if candidates.count == 1, let only = candidates.first {
                resolution.migratedDisabled[entry] = only
            } else if candidates.count > 1 {
                resolution.ambiguousDisabled[entry] = candidates.sorted()
            }
        }
        for source in logSources where source.normalizedRepo.isEmpty && !source.runnerName.isEmpty {
            let candidates = reposByName[source.runnerName] ?? []
            if candidates.count == 1, let only = candidates.first {
                resolution.migratedLogSources[source.id] = only
            } else if candidates.count > 1 {
                resolution.ambiguousLogSources[source.id] = candidates.sorted()
            }
        }
        return resolution
    }

    /// What to show at launch, before anything has been read: the holds the last run saved, for runners a log source
    /// row still names. Without this the app would start green while a runner it knew to be holding still is.
    /// Repos count as not read yet, so only remembered runners with a restored hold get a row.
    static func restoredDashboard(
        holds: [String: Date], sources: [LogSource], repos: [String], seen: [SeenRunner], now: Date
    ) -> Dashboard {
        let named = namedRunners(sources)
        var logs: [String: LogStatus] = [:]
        for (name, since) in holds where named.contains(name) {
            logs[name] = stillHolding(since: since, now: now, why: "log not read yet since launch")
        }
        guard !logs.isEmpty else { return Dashboard() }
        return build(snapshots: repos.map(RepoSnapshot.unread), logs: logs, seen: seen, now: now)
    }

    static func regex(_ pattern: String) -> NSRegularExpression? {
        guard !pattern.isEmpty else { return nil }
        return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    /// Does a runner with `runnerLabels` satisfy a job asking for `jobLabels`?
    static func runner(_ runnerLabels: [String], satisfies jobLabels: [String]) -> Bool {
        guard !jobLabels.isEmpty else { return false }
        let have = Set(runnerLabels.map { $0.lowercased() })
        return jobLabels.allSatisfy { have.contains($0.lowercased()) }
    }

    /// What a job needs, for people: its labels without `self-hosted`, e.g. "macos + arm64 + build".
    static func requirement(_ labels: [String]) -> String {
        let parts = Array(Set(labels.map { $0.lowercased() })).filter { $0 != "self-hosted" }.sorted()
        return parts.isEmpty ? "self-hosted" : parts.joined(separator: " + ")
    }

    static func asksForSelfHosted(_ labels: [String]) -> Bool {
        labels.contains { $0.caseInsensitiveCompare("self-hosted") == .orderedSame }
    }

    static func isTakingJobs(_ state: RunnerState) -> Bool { state == .busy || state == .idle }

    static func jobInfo(repo: String, run: APIRun, job: APIJob) -> JobInfo {
        let steps = job.steps ?? []
        let current = steps.first { $0.status == "in_progress" }
        return JobInfo(
            id: job.id, repo: repo,
            workflow: run.name ?? "Workflow",
            branch: run.head_branch ?? "",
            name: job.name,
            runnerName: (job.runner_name?.isEmpty ?? true) ? nil : job.runner_name,
            labels: job.labels,
            createdAt: job.created_at,
            startedAt: job.status == "in_progress" ? job.started_at : nil,
            currentStep: current?.name,
            stepNumber: current?.number,
            stepCount: steps.isEmpty ? nil : steps.count,
            url: job.html_url ?? run.html_url,
            isSelfHosted: asksForSelfHosted(job.labels))
    }

    /// Builds what the dashboard shows from raw snapshots, log results and remembered runners.
    static func build(
        snapshots: [RepoSnapshot],
        logs: [String: LogStatus],
        seen: [SeenRunner],
        now: Date,
        disabled: Set<String> = []
    ) -> Dashboard {
        var dash = Dashboard()
        dash.repoErrors = snapshots.compactMap(\.error)

        // Runner names that more than one watched repo has, live or remembered (remembered from a watched repo only). Remembered runners count so that a
        // runner between ephemeral registrations, or a repo whose runner list failed to load, can't hide a clash.
        var reposByName: [String: Set<String>] = [:]
        var reposByLowerName: [String: Set<String>] = [:]
        for snap in snapshots {
            let repo = snap.repo.lowercased()
            for r in snap.runners {
                reposByName[r.name, default: []].insert(repo)
                reposByLowerName[r.name.lowercased(), default: []].insert(repo)
            }
        }
        let watched = Set(snapshots.map { $0.repo.lowercased() })
        for s in seen where now.timeIntervalSince(s.lastSeen) < rememberRunnersFor && watched.contains(s.repo.lowercased()) {
            let repo = s.repo.lowercased()
            reposByName[s.name, default: []].insert(repo)
            reposByLowerName[s.name.lowercased(), default: []].insert(repo)
        }
        let sharedNames = Set(reposByName.filter { $0.value.count > 1 }.keys)
        let sharedLowerNames = Set(reposByLowerName.filter { $0.value.count > 1 }.keys)
        let normalizedDisabled = Set(disabled.map { $0.lowercased() })
        var placedLogKeys = Set<String>()

        func resolveLog(repo: String, name: String) -> (key: String?, status: LogStatus?, allowActivity: Bool) {
            let qualified = RunnerKey.logKey(repo: repo, name: name)
            if let status = logs[qualified] {
                placedLogKeys.insert(qualified)
                return (qualified, status, true)
            }
            if !sharedNames.contains(name), let status = logs[name] {
                placedLogKeys.insert(name)
                return (name, status, true)
            }
            return (nil, nil, false)
        }

        func isRunnerDisabled(repo: String, name: String) -> Bool {
            let qualified = RunnerKey.disabledKey(repo: repo, name: name)
            if normalizedDisabled.contains(qualified) { return true }
            let lower = name.lowercased()
            return !sharedLowerNames.contains(lower) && normalizedDisabled.contains(lower)
        }

        for snap in snapshots {
            var running: [JobInfo] = []
            var queued: [JobInfo] = []
            for (run, maybeJobs) in snap.runs {
                guard let jobs = maybeJobs else {
                    // GitHub returned the run but not its jobs: keep it, with what is known (its age and link).
                    let placeholder = JobInfo(
                        id: -run.id, repo: snap.repo, workflow: run.name ?? "Workflow",
                        branch: run.head_branch ?? "", name: "Jobs couldn't be loaded", runnerName: nil,
                        labels: [], createdAt: run.created_at,
                        startedAt: run.status == "in_progress" ? (run.run_started_at ?? run.created_at) : nil,
                        currentStep: nil, stepNumber: nil, stepCount: nil, url: run.html_url, isSelfHosted: false)
                    if run.status == "in_progress" { running.append(placeholder) } else { queued.append(placeholder) }
                    continue
                }
                if jobs.isEmpty, ["queued", "waiting", "pending", "requested"].contains(run.status) {
                    // A run GitHub hasn't created jobs for yet.
                    queued.append(JobInfo(
                        id: -run.id, repo: snap.repo, workflow: run.name ?? "Workflow",
                        branch: run.head_branch ?? "", name: "Waiting to start", runnerName: nil,
                        labels: [], createdAt: run.created_at, startedAt: nil, currentStep: nil,
                        stepNumber: nil, stepCount: nil, url: run.html_url, isSelfHosted: false))
                }
                for job in jobs {
                    switch job.status {
                    case "in_progress": running.append(jobInfo(repo: snap.repo, run: run, job: job))
                    case "queued", "waiting", "pending", "requested": queued.append(jobInfo(repo: snap.repo, run: run, job: job))
                    default: break
                    }
                }
            }

            // Runners: live ones, plus remembered ones that have gone away (ephemeral runners) when the live list
            // is known to be complete.
            var rows: [RunnerRow] = []
            let liveNames = Set(snap.runners.map(\.name))
            for r in snap.runners {
                let resolved = resolveLog(repo: snap.repo, name: r.name)
                rows.append(RunnerRow(
                    repo: snap.repo, name: r.name, os: r.os, labels: r.labels.map(\.name),
                    state: runnerState(status: r.status, busy: r.busy, holding: resolved.status?.holding,
                                       disabled: isRunnerDisabled(repo: snap.repo, name: r.name),
                                       activity: resolved.allowActivity ? resolved.status?.activity : nil, now: now),
                    currentJob: running.first { $0.runnerName == r.name }, log: resolved.status, lastSeen: now,
                    logKey: resolved.key))
            }
            // With an incomplete list, only remembered runners whose own log says they're holding or alive are shown,
            // so a failed or partial GitHub read neither hides them nor shows them as gone.
            let listComplete = snap.runnersOK && snap.runnersComplete
            for s in seen where s.repo.lowercased() == snap.repo.lowercased() && !liveNames.contains(s.name)
                && now.timeIntervalSince(s.lastSeen) < rememberRunnersFor {
                let resolved = resolveLog(repo: snap.repo, name: s.name)
                // An ephemeral runner is missing from the list for a few seconds while it registers again; its fresh
                // log keeps it online meanwhile.
                var state: RunnerState = resolved.status?.holding == true ? .holding : .notRegistered
                if state == .notRegistered, resolved.allowActivity, let activity = resolved.status?.activity,
                   isFresh(activity, now: now) {
                    state = activity.busy ? .busy : .idle
                }
                guard listComplete || state != .notRegistered else { continue }
                rows.append(RunnerRow(
                    repo: snap.repo, name: s.name, os: s.os, labels: s.labels, state: state,
                    // Only a runner its log says is running a job shows GitHub's running job for its name.
                    currentJob: state == .busy ? running.first { $0.runnerName == s.name } : nil,
                    log: resolved.status, lastSeen: s.lastSeen, logKey: resolved.key))
            }

            // A job is self-hosted if it asks for it, or a known self-hosted runner here (live or remembered) has every
            // label it needs.
            let knownLabels = rows.map(\.labels)
                + seen.filter { $0.repo.lowercased() == snap.repo.lowercased() }.map(\.labels)
            func classify(_ job: inout JobInfo) {
                if !job.isSelfHosted { job.isSelfHosted = knownLabels.contains { runner($0, satisfies: job.labels) } }
            }
            // "No runner can take it" needs the complete runner list; a partial one proves nothing.
            let canJudgeStranded = snap.runnersOK && snap.runnersComplete
            for i in running.indices { classify(&running[i]) }
            for i in queued.indices {
                classify(&queued[i])
                let job = queued[i]
                if job.isSelfHosted && canJudgeStranded {
                    queued[i].stranded = !rows.contains { isTakingJobs($0.state) && runner($0.labels, satisfies: job.labels) }
                }
            }

            // Lanes group runners by their custom labels.
            var lanes: [String: Lane] = [:]
            for row in rows {
                let key = laneKey(row.labels)
                lanes[key, default: Lane(repo: snap.repo, key: key, runners: [], queued: [])].runners.append(row)
            }
            // A queued self-hosted job shows under a lane that can take it, preferring one with a runner taking jobs.
            for job in queued where job.isSelfHosted {
                let eligible = lanes.keys.sorted().filter { key in
                    lanes[key]!.runners.contains { runner($0.labels, satisfies: job.labels) }
                }
                let staffed = eligible.first { key in
                    lanes[key]!.runners.contains { isTakingJobs($0.state) && runner($0.labels, satisfies: job.labels) }
                }
                let key = staffed ?? eligible.first ?? laneKey(job.labels)
                lanes[key, default: Lane(repo: snap.repo, key: key, runners: [], queued: [])].queued.append(job)
                if job.stranded { dash.stranded[requirement(job.labels), default: 0] += 1 }
            }

            dash.running += running
            dash.queued += queued
            dash.lanes += lanes.values.sorted { $0.key < $1.key }.map { lane in
                var lane = lane
                lane.runners.sort { $0.name < $1.name }
                lane.runnerListComplete = canJudgeStranded
                return lane
            }
        }

        // A runner whose log says it's holding but that no repo lists (deregistered, ambiguous legacy name, or GitHub unreadable) still alarms.
        dash.unplacedHolds = logs.filter { $0.value.holding == true && !placedLogKeys.contains($0.key) }.keys.sorted()

        dash.running.sort { ($0.startedAt ?? $0.createdAt) < ($1.startedAt ?? $1.createdAt) }
        dash.queued.sort { $0.createdAt < $1.createdAt }
        dash.overall = overall(dash, now: now)
        return dash
    }

    static func overall(_ dash: Dashboard, now: Date) -> OverallStatus {
        var status = OverallStatus(level: .green, reasons: [])
        func raise(_ l: OverallLevel, _ reason: String) { status.add(reason, l) }

        for lane in dash.lanes {
            for r in lane.runners where r.state == .holding {
                let label = r.logKey.map(RunnerKey.displayName) ?? r.name
                raise(.red, "\(label) is holding after a failed cleanup")
            }
        }
        for key in dash.unplacedHolds {
            raise(.red, "\(RunnerKey.displayName(key)) is holding after a failed cleanup (not in any runner list)")
        }
        for (needs, count) in dash.stranded.sorted(by: { $0.key < $1.key }) {
            raise(.red, "\(count) queued for \(needs), no runner online that can take \(count == 1 ? "it" : "them")")
        }
        if let oldest = dash.queued.first {
            let waited = now.timeIntervalSince(oldest.createdAt)
            if waited > queuedAlarmAfter {
                raise(.red, "\(oldest.name) queued \(Format.duration(waited))")
            } else if waited > queuedWarnAfter {
                raise(.orange, "\(oldest.name) queued \(Format.duration(waited))")
            }
        }
        for error in dash.repoErrors { raise(.orange, error) }
        // Green means idle with nothing queued; any work in flight is at least blue.
        let busyRunner = dash.lanes.contains { $0.busyCount > 0 }
        if status.level == .green && (!dash.running.isEmpty || !dash.queued.isEmpty || busyRunner) { status.level = .blue }
        return status
    }

    static func queueColorLevel(waited: TimeInterval) -> OverallLevel {
        if waited > queuedAlarmAfter { return .red }
        if waited > queuedWarnAfter { return .orange }
        return .green
    }
}

enum Format {
    static func duration(_ seconds: TimeInterval) -> String {
        // Clamped before the conversion: Int(_:) traps on NaN, infinity and anything past Int's range, which a
        // damaged saved date can produce.
        let s = seconds.isNaN ? 0 : Int(min(max(0, seconds), 1_000_000_000))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return String(format: "%dm %02ds", s / 60, s % 60) }
        return String(format: "%dh %02dm", s / 3600, (s % 3600) / 60)
    }
}
