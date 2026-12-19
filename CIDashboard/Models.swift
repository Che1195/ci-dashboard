import Foundation

// MARK: - GitHub API shapes (only the fields we read)

struct APIRunner: Decodable, Sendable, Equatable {
    struct Label: Decodable, Sendable, Equatable { let name: String }
    let id: Int
    let name: String
    let os: String?
    let status: String   // "online" | "offline"
    let busy: Bool
    let labels: [Label]
}

struct APIRunnerList: Decodable, Sendable {
    let total_count: Int
    let runners: [APIRunner]
}

struct APIRun: Decodable, Sendable, Equatable {
    let id: Int
    let name: String?
    let display_title: String?
    let head_branch: String?
    let status: String?
    let event: String?
    let created_at: Date
    let run_started_at: Date?
    let html_url: String?
    /// Only on finished runs (Recent runs); absent from the in-flight lists.
    var conclusion: String? = nil
    var updated_at: Date? = nil
}

struct APIRunList: Decodable, Sendable {
    let total_count: Int?
    let workflow_runs: [APIRun]
}

struct APIStep: Decodable, Sendable, Equatable {
    let name: String
    let status: String
    let number: Int
}

struct APIJob: Decodable, Sendable, Equatable {
    let id: Int
    let run_id: Int
    let name: String
    let status: String   // queued | in_progress | completed | waiting | pending | requested
    let created_at: Date
    let started_at: Date?
    let runner_name: String?
    let labels: [String]
    let steps: [APIStep]?
    let html_url: String?
}

struct APIJobList: Decodable, Sendable {
    let total_count: Int?
    let jobs: [APIJob]
}

struct APIRepo: Decodable, Sendable {
    let full_name: String
    let archived: Bool?
}

struct APIRateLimit: Decodable, Sendable, Equatable {
    struct Resources: Decodable, Sendable, Equatable { let core: Core }
    struct Core: Decodable, Sendable, Equatable { let limit: Int; let remaining: Int; let reset: Int }
    let resources: Resources
}

// MARK: - What the app shows

struct RateLimitNotice: Sendable, Equatable {
    let retryAfter: TimeInterval?
    let message: String
}

/// One repo's raw state at a refresh.
struct RepoSnapshot: Sendable {
    var repo: String
    var runners: [APIRunner] = []
    /// Runs that are queued, waiting or in progress, with their jobs (nil when the jobs couldn't be read).
    var runs: [(run: APIRun, jobs: [APIJob]?)] = []
    var error: String?
    /// Non-nil when any request for this repo hit a GitHub primary or secondary rate limit.
    var rateLimited: RateLimitNotice?
    /// The runner list was read. Without it, remembered runners and new sightings are left alone.
    var runnersOK = true
    /// Every registered runner is in `runners` (not cut off by paging), so a missing one really is missing.
    var runnersComplete = true

    /// A repo nothing could be read from (no `gh`, or not read yet): nothing is judged absent or stranded.
    static func unread(_ repo: String) -> RepoSnapshot {
        var snap = RepoSnapshot(repo: repo)
        snap.runnersOK = false
        snap.runnersComplete = false
        return snap
    }
}

struct JobInfo: Identifiable, Sendable, Equatable {
    let id: Int
    let repo: String
    let workflow: String
    let branch: String
    let name: String
    let runnerName: String?
    let labels: [String]
    let createdAt: Date
    let startedAt: Date?
    let currentStep: String?
    let stepNumber: Int?
    let stepCount: Int?
    let url: String?
    /// Asks for `self-hosted`, or for labels a known self-hosted runner in the repo carries.
    var isSelfHosted: Bool
    /// Self-hosted, and no online runner in the repo has every label it asks for.
    var stranded = false
}

enum RunnerState: String, Sendable, Equatable {
    case holding, busy, idle, offline, disabled, notRegistered

    var label: String {
        switch self {
        case .holding: "Holding"
        case .busy: "Busy"
        case .idle: "Idle"
        case .offline: "Offline"
        case .disabled: "Disabled"
        case .notRegistered: "Not registered"
        }
    }
}

struct LogStatus: Sendable, Equatable {
    /// nil = the log had no line matching either pattern.
    var holding: Bool?
    var lastLine: String?
    var error: String?
    /// The runner's own latest "Listening for Jobs", "Running job" or "completed" line, when the log has one.
    var activity: LogActivity? = nil
}

/// What the runner's own log last said it was doing, and when (its UTC timestamp).
struct LogActivity: Sendable, Equatable {
    let at: Date
    /// A job started and hasn't logged completing.
    let busy: Bool
    /// The runner logged stopping after this line (an ephemeral runner exits after each job, then starts again).
    var stopped: Bool = false
}

struct RunnerRow: Identifiable, Sendable, Equatable {
    var id: String { "\(repo)/\(name)" }
    let repo: String
    let name: String
    let os: String?
    let labels: [String]
    let state: RunnerState
    let currentJob: JobInfo?
    let log: LogStatus?
    let lastSeen: Date?
    /// The canonical log key (`owner/repo/name` or legacy `name`) that supplied `log`, if any.
    var logKey: String? = nil
}

/// Repo-qualified runner identity helpers so same-name runners in different repos stay distinct.
enum RunnerKey {
    /// Canonical key for logs, confirmed holds, and hold alerts. Repo is lowercased; runner name preserves case.
    static func logKey(repo: String, name: String) -> String {
        let r = repo.trimmingCharacters(in: .whitespaces).lowercased()
        return r.isEmpty ? name : "\(r)/\(name)"
    }

    /// Canonical key for disabled-runner marks (repo and runner name are both lowercased).
    static func disabledKey(repo: String, name: String) -> String {
        let r = repo.trimmingCharacters(in: .whitespaces).lowercased()
        let n = name.lowercased()
        return r.isEmpty ? n : "\(r)/\(n)"
    }

    /// Splits a qualified `owner/repo/name` key into `(repo, name)`, or `(nil, key)` for legacy name-only keys.
    static func parse(_ key: String) -> (repo: String?, name: String) {
        let parts = key.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return (nil, key) }
        let candidateRepo = "\(parts[0])/\(parts[1])"
        guard AppSettings.normalizeRepo(candidateRepo) != nil, !parts[2].isEmpty else { return (nil, key) }
        return (candidateRepo.lowercased(), String(parts[2]))
    }

    /// Human-readable label for a hold key (`mac (o/a)` when repo-qualified, `mac` when unqualified).
    static func displayName(_ key: String) -> String {
        let parsed = parse(key)
        if let repo = parsed.repo { return "\(parsed.name) (\(repo))" }
        return parsed.name
    }
}

struct Lane: Identifiable, Sendable, Equatable {
    var id: String { "\(repo)#\(key)" }
    let repo: String
    /// Custom labels that define the lane, joined with " + ".
    let key: String
    var runners: [RunnerRow]
    var queued: [JobInfo]
    /// False when the repo's runner list failed to load or was cut off, so "no runner" can't be concluded.
    var runnerListComplete = true

    var onlineCount: Int { runners.filter { [.busy, .idle].contains($0.state) }.count }
    var busyCount: Int { runners.filter { $0.state == .busy }.count }
}

enum OverallLevel: Int, Sendable, Comparable {
    case green = 0, blue, orange, red
    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

struct OverallStatus: Sendable, Equatable {
    var level: OverallLevel
    var reasons: [String]
    /// Each reason's own level, parallel to `reasons` when known (empty when not), so reasons can be shown worst
    /// first.
    var levels: [OverallLevel] = []

    /// Adds a reason at its level, keeping the list worst first (stable within a level).
    mutating func add(_ reason: String, _ reasonLevel: OverallLevel) {
        var known = levels.count == reasons.count ? levels : Array(repeating: level, count: reasons.count)
        level = max(level, reasonLevel)
        let at = known.firstIndex { $0 < reasonLevel } ?? known.count
        reasons.insert(reason, at: at)
        known.insert(reasonLevel, at: at)
        levels = known
    }
}

struct Dashboard: Sendable, Equatable {
    var lanes: [Lane] = []
    var running: [JobInfo] = []
    var queued: [JobInfo] = []
    var repoErrors: [String] = []
    /// Queued jobs no online runner can take, counted by the labels they need.
    var stranded: [String: Int] = [:]
    /// Runners whose log says they're holding but that no runner list shows.
    var unplacedHolds: [String] = []
    var overall = OverallStatus(level: .green, reasons: [])
}

/// A runner remembered between refreshes, so ephemeral runners don't vanish between jobs.
struct SeenRunner: Codable, Sendable, Equatable {
    let repo: String
    let name: String
    let labels: [String]
    let os: String?
    let lastSeen: Date
}
