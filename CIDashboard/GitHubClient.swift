import Foundation

enum GitHubError: Error, LocalizedError, Equatable {
    case ghNotFound
    case failed(String)
    case timedOut(String)
    case rateLimited(retryAfter: TimeInterval?, message: String)

    var errorDescription: String? {
        switch self {
        case .ghNotFound: "GitHub CLI (gh) not found. Install it or set its path in Settings."
        case .failed(let message): message
        case .timedOut(let path): "GitHub request timed out: \(path)"
        case .rateLimited(_, let message): message
        }
    }
}

enum GHLocator {
    static let candidates = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"]

    static func find(custom: String,
                     isExecutable: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)) -> String? {
        let trimmed = custom.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { return isExecutable(trimmed) ? trimmed : nil }
        return candidates.first { isExecutable($0) }
    }
}

/// Read-only GitHub access through the user's signed-in `gh` CLI. Every call is `gh api <path>`, which is a GET;
/// the app holds no token and never passes -X, -f, -F, --method or --input.
struct GitHubClient: Sendable {
    let ghPath: String
    let runner: CommandRunning

    /// The only argument list this client ever builds. Tested to stay a plain GET.
    static func arguments(for path: String) -> [String] { ["api", path] }

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    static let timeout: TimeInterval = 25
    /// History is extra: it gets less time, so a slow repo can't hold a refresh's end for long.
    static let recentTimeout: TimeInterval = 15

    static func parseRateLimit(stderr: String) -> RateLimitNotice? {
        let lower = stderr.lowercased()
        let isThrottled = lower.contains("rate limit")
            || lower.contains("http 429")
            || lower.contains("too many requests")
        guard isThrottled else { return nil }
        let firstLine = stderr.split(separator: "\n").first.map(String.init) ?? "GitHub API rate limit exceeded"
        var retryAfter: TimeInterval?
        if let regex = try? NSRegularExpression(pattern: #"retry-after\s*[:=]\s*(\d+)"#, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: stderr, range: NSRange(stderr.startIndex..., in: stderr)),
           let range = Range(match.range(at: 1), in: stderr),
           let seconds = TimeInterval(stderr[range]), seconds > 0 {
            retryAfter = seconds
        }
        return RateLimitNotice(retryAfter: retryAfter, message: firstLine)
    }

    func get<T: Decodable>(_ path: String, as type: T.Type, timeout: TimeInterval = timeout) async throws -> T {
        try Task.checkCancellation()
        let result = try await runner.run(ghPath, Self.arguments(for: path), timeout: timeout)
        if result.timedOut { throw GitHubError.timedOut(path) }
        guard result.status == 0 else {
            let fullStderr = String(decoding: result.stderr, as: UTF8.self)
            if let notice = Self.parseRateLimit(stderr: fullStderr) {
                throw GitHubError.rateLimited(retryAfter: notice.retryAfter, message: notice.message)
            }
            let message = fullStderr
                .split(separator: "\n").first.map(String.init) ?? "gh exited with \(result.status)"
            throw GitHubError.failed(message)
        }
        return try Self.decoder.decode(T.self, from: result.stdout)
    }

    // MARK: Endpoints

    func runners(_ repo: String) async throws -> [APIRunner] {
        try await get("repos/\(repo)/actions/runners?per_page=100", as: APIRunnerList.self).runners
    }

    static let runsPerPage = 50
    static let jobsPerPage = 100

    func runs(_ repo: String, status: String) async throws -> APIRunList {
        try await get("repos/\(repo)/actions/runs?status=\(status)&per_page=\(Self.runsPerPage)", as: APIRunList.self)
    }

    /// Only jobs that haven't finished matter here; `filter=latest` keeps re-run attempts out.
    func jobs(_ repo: String, runID: Int) async throws -> APIJobList {
        try await get("repos/\(repo)/actions/runs/\(runID)/jobs?filter=latest&per_page=\(Self.jobsPerPage)", as: APIJobList.self)
    }

    /// The `recentLimit` most recently created finished runs (GitHub orders this list by `created_at`, newest
    /// first), for "Recent runs".
    func recentCompletedRuns(_ repo: String) async throws -> [APIRun] {
        try await get("repos/\(repo)/actions/runs?per_page=\(FleetRules.recentLimit)&status=completed", as: APIRunList.self,
                      timeout: Self.recentTimeout).workflow_runs
    }

    func rateLimit() async throws -> APIRateLimit.Core {
        try await get("rate_limit", as: APIRateLimit.self).resources.core
    }

    func ownedRepos() async throws -> [APIRepo] {
        try await get("user/repos?affiliation=owner&sort=pushed&per_page=100", as: [APIRepo].self)
    }

    func selfHostedRunnerCount(_ repo: String) async throws -> Int {
        try await get("repos/\(repo)/actions/runners?per_page=1", as: APIRunnerList.self).total_count
    }

    // MARK: Snapshot

    static let jobFetchConcurrency = 6

    private func attempt<T: Sendable>(_ body: @Sendable () async throws -> T) async -> Result<T, Error> {
        do { return .success(try await body()) } catch { return .failure(error) }
    }

    /// One repo's runners plus every queued, waiting or in-progress run with its jobs. Each part fails on its own:
    /// what was read is kept, and `error` names what wasn't.
    func snapshot(_ repo: String) async -> RepoSnapshot {
        var snap = RepoSnapshot(repo: repo)
        var errors: [String] = []

        async let runnerList = attempt { try await self.get("repos/\(repo)/actions/runners?per_page=100", as: APIRunnerList.self) }
        // In progress first, so a run seen in two lists mid-transition counts as started.
        async let inProgress = attempt { try await self.runs(repo, status: "in_progress") }
        async let queued = attempt { try await self.runs(repo, status: "queued") }
        async let waiting = attempt { try await self.runs(repo, status: "waiting") }
        // Pending: held behind a concurrency group. Requested: created, not yet queued.
        async let pending = attempt { try await self.runs(repo, status: "pending") }
        async let requested = attempt { try await self.runs(repo, status: "requested") }

        func noteRateLimit(_ error: Error) {
            if case GitHubError.rateLimited(let retryAfter, let message) = error {
                if snap.rateLimited == nil || (retryAfter ?? 0) > (snap.rateLimited?.retryAfter ?? 0) {
                    snap.rateLimited = RateLimitNotice(retryAfter: retryAfter, message: message)
                }
            }
        }

        switch await runnerList {
        case .success(let list):
            snap.runners = list.runners
            snap.runnersComplete = list.total_count <= list.runners.count
            if !snap.runnersComplete { errors.append("only the first \(list.runners.count) of \(list.total_count) runners are shown") }
        case .failure(let error):
            noteRateLimit(error)
            snap.runnersOK = false
            snap.runnersComplete = false
            errors.append("runners: \(error.localizedDescription)")
        }

        var allRuns: [APIRun] = []
        var seen = Set<Int>()
        for (label, result) in [("in progress", await inProgress), ("queued", await queued), ("waiting", await waiting),
                               ("pending", await pending), ("requested", await requested)] {
            switch result {
            case .success(let list):
                allRuns += list.workflow_runs.filter { seen.insert($0.id).inserted }
                if (list.total_count ?? 0) > list.workflow_runs.count {
                    errors.append("only the first \(Self.runsPerPage) \(label) runs are shown")
                }
            case .failure(let error):
                noteRateLimit(error)
                errors.append("\(label) runs: \(error.localizedDescription)")
            }
        }

        // Jobs for each run, a few at a time; a failed run is left out and counted.
        // If any request already hit a rate limit, don't schedule further job fetches.
        let results: [(Int, APIRun, Result<APIJobList, Error>)]
        if snap.rateLimited != nil {
            results = allRuns.enumerated().map { ($0.offset, $0.element, .failure(GitHubError.rateLimited(
                retryAfter: snap.rateLimited?.retryAfter, message: snap.rateLimited?.message ?? "rate limited"))) }
        } else {
            results = await withTaskGroup(of: (Int, APIRun, Result<APIJobList, Error>).self) { group in
                var iterator = allRuns.enumerated().makeIterator()
                var hitRateLimit = false
                func addNext() -> Bool {
                    guard !Task.isCancelled, !hitRateLimit, let (index, run) = iterator.next() else { return false }
                    group.addTask {
                        do { return (index, run, .success(try await self.jobs(repo, runID: run.id))) }
                        catch { return (index, run, .failure(error)) }
                    }
                    return true
                }
                for _ in 0..<Self.jobFetchConcurrency where addNext() {}
                var out: [(Int, APIRun, Result<APIJobList, Error>)] = []
                for await item in group {
                    if case .failure(let error) = item.2, case GitHubError.rateLimited = error {
                        hitRateLimit = true
                    }
                    out.append(item)
                    _ = addNext()
                }
                // Any unscheduled runs after hitting a rate limit remain as failed placeholders.
                while let (index, run) = iterator.next() {
                    out.append((index, run, .failure(GitHubError.rateLimited(retryAfter: nil, message: "rate limited"))))
                }
                return out.sorted { $0.0 < $1.0 }
            }
        }
        for item in results {
            if case .failure(let error) = item.2 { noteRateLimit(error) }
        }
        let jobLists: [(Int, APIRun, APIJobList?)] = results.map { index, run, result in
            if case .success(let list) = result { return (index, run, list) }
            return (index, run, nil)
        }
        let failedRuns = jobLists.filter { $0.2 == nil }.map { "\($0.1.name ?? "run") #\($0.1.id)" }
        if !failedRuns.isEmpty {
            let named = failedRuns.prefix(3).joined(separator: ", ") + (failedRuns.count > 3 ? " and \(failedRuns.count - 3) more" : "")
            errors.append("jobs couldn't be read for \(named)")
        }
        let cutOff = jobLists.filter { ($0.2?.total_count ?? 0) > ($0.2?.jobs.count ?? 0) }.count
        if cutOff > 0 { errors.append("only the first \(Self.jobsPerPage) jobs of \(cutOff) large run\(cutOff == 1 ? "" : "s") are shown") }
        snap.runs = jobLists.map { (run: $0.1, jobs: $0.2?.jobs) }

        if !errors.isEmpty { snap.error = "\(repo): " + errors.joined(separator: "; ") }
        return snap
    }
}

/// Shared GitHub API request budget coordinated across polling, recent runs, and repo discovery.
struct GitHubBudget: Sendable, Equatable {
    enum RequestKind: Sendable, Equatable {
        case polling
        case recentRuns
        case discovery
    }

    /// Minimum remaining calls before live polling backs off until reset.
    static let pollingReserve = 100
    /// Minimum remaining calls before repo discovery runs (discovery can issue up to 101 calls).
    static let discoveryReserve = 250
    /// Default throttle cooldown when a response provides neither Retry-After nor a future reset timestamp.
    static let defaultThrottleCooldown: TimeInterval = 60

    private(set) var deferredUntil: Date?
    private(set) var deferReason: String?
    private(set) var lastRateLimit: APIRateLimit.Core?

    /// Returns true if a request of `kind` is admitted at `now`, updating deferral state as needed.
    mutating func canMakeRequest(_ kind: RequestKind, estimatedCalls: Int = 0, now: Date) -> Bool {
        if let until = deferredUntil {
            if now < until { return false }
            deferredUntil = nil
            deferReason = nil
            // Allow a fresh probe after the deadline passes.
            lastRateLimit = nil
            return true
        }
        guard let rate = lastRateLimit else { return true }
        let resetDate = Self.resetDate(for: rate)
        if let resetDate, now >= resetDate {
            lastRateLimit = nil
            return true
        }
        let reserve = Self.reserve(for: kind, estimatedCalls: estimatedCalls)
        if rate.remaining <= reserve {
            let until = resetDate ?? now.addingTimeInterval(Self.defaultThrottleCooldown)
            if kind != .discovery {
                deferredUntil = until
                deferReason = Self.budgetReason(remaining: rate.remaining, until: until)
            }
            return false
        }
        return true
    }

    func reasonIfDeferred(_ kind: RequestKind, estimatedCalls: Int = 0, now: Date) -> String? {
        if let until = deferredUntil, now < until {
            return deferReason ?? Self.throttleReason(until: until)
        }
        guard let rate = lastRateLimit else { return nil }
        let resetDate = Self.resetDate(for: rate)
        if let resetDate, now >= resetDate { return nil }
        let reserve = Self.reserve(for: kind, estimatedCalls: estimatedCalls)
        if rate.remaining <= reserve {
            let until = resetDate ?? now.addingTimeInterval(Self.defaultThrottleCooldown)
            return Self.budgetReason(remaining: rate.remaining, until: until)
        }
        return nil
    }

    mutating func recordRateLimit(_ core: APIRateLimit.Core, estimatedPollingCalls: Int = 0, now: Date) {
        lastRateLimit = core
        let reserve = Self.reserve(for: .polling, estimatedCalls: estimatedPollingCalls)
        let resetDate = Self.resetDate(for: core)
        if core.remaining <= reserve {
            let until: Date
            if let resetDate, resetDate > now {
                until = resetDate
            } else {
                until = now.addingTimeInterval(Self.defaultThrottleCooldown)
            }
            if let existing = deferredUntil, existing > until { return }
            deferredUntil = until
            deferReason = Self.budgetReason(remaining: core.remaining, until: until)
        }
    }

    mutating func recordThrottle(retryAfter: TimeInterval?, message: String, now: Date) {
        let until: Date
        if let retryAfter, retryAfter > 0 {
            until = now.addingTimeInterval(retryAfter)
        } else if let rate = lastRateLimit, let reset = Self.resetDate(for: rate), reset > now,
                  rate.remaining <= Self.pollingReserve {
            until = reset
        } else {
            until = now.addingTimeInterval(Self.defaultThrottleCooldown)
        }
        if let existing = deferredUntil, existing > until { return }
        deferredUntil = until
        deferReason = Self.throttleReason(until: until)
    }

    static func resetDate(for core: APIRateLimit.Core) -> Date? {
        guard core.reset > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(core.reset))
    }

    private static func reserve(for kind: RequestKind, estimatedCalls: Int) -> Int {
        switch kind {
        case .polling, .recentRuns: max(Self.pollingReserve, estimatedCalls)
        case .discovery: max(Self.discoveryReserve, estimatedCalls)
        }
    }

    private static func budgetReason(remaining: Int, until: Date) -> String {
        "GitHub API budget low (\(remaining) left); paused until \(until.formatted(date: .omitted, time: .shortened))."
    }

    private static func throttleReason(until: Date) -> String {
        "GitHub API rate-limited; paused until \(until.formatted(date: .omitted, time: .shortened))."
    }
}

/// Validates external job/run URLs before handing them off to macOS.
/// Only HTTPS URLs on `github.com` or the configured GitHub Enterprise host (`GH_HOST`) are enabled.
enum GitHubLink {
    static let defaultHost = "github.com"

    static func normalizedHost(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let host: String
        if trimmed.contains("://") {
            guard let comps = URLComponents(string: trimmed), let h = comps.host else { return nil }
            host = h
        } else {
            guard let comps = URLComponents(string: "https://\(trimmed)"),
                  let h = comps.host, comps.path.isEmpty, comps.query == nil,
                  comps.fragment == nil, comps.user == nil, comps.password == nil else { return nil }
            host = h
        }
        let lower = host.lowercased()
        return lower.isEmpty ? nil : lower
    }

    static func allowedHosts(ghHost: String? = nil,
                             environment: [String: String] = ProcessInfo.processInfo.environment) -> Set<String> {
        var hosts: Set<String> = [defaultHost]
        let configured = ghHost ?? ProcessRunner.environment(for: "gh", inherited: environment)["GH_HOST"]
        if let configured, let host = normalizedHost(configured) {
            hosts.insert(host)
        }
        return hosts
    }

    static func validatedURL(_ string: String?, allowedHosts: Set<String> = Self.allowedHosts()) -> URL? {
        guard let string else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "https",
              comps.user == nil, comps.password == nil,
              let host = comps.host?.lowercased(), !host.isEmpty,
              allowedHosts.contains(host) else {
            return nil
        }
        return comps.url
    }

    @discardableResult
    static func open(_ string: String?, allowedHosts: Set<String> = Self.allowedHosts(),
                     opener: (URL) -> Bool) -> Bool {
        guard let url = validatedURL(string, allowedHosts: allowedHosts) else { return false }
        return opener(url)
    }
}
