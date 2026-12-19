import Foundation
import Observation

@MainActor
@Observable
final class DashboardStore {
    var settings: AppSettings {
        didSet {
            let sourcesChanged = !settings.logSources.readLike(oldValue.logSources)
            guard settings != oldValue || sourcesChanged else { return }
            SettingsStore.save(settings, defaults)
            guard !isMigratingSettings else { return }
            if settings.repos != oldValue.repos || sourcesChanged
                || settings.ghPath != oldValue.ghPath || settings.disabledRunners != oldValue.disabledRunners {
                settingsGeneration += 1
                Task { await refresh() }
            }
            if settings.notify && !oldValue.notify { askPermission() }
            if !settings.notify && oldValue.notify {
                // Openings waiting for macOS are dropped for good, so switching back on can't replay them.
                pendingOpenings = []
                saveAlerts()
            }
            if settings.repos != oldValue.repos {
                forgetUnwatchedRepos()
                dropUnwatchedRecentRuns()
            }
            if settings.refreshSeconds != oldValue.refreshSeconds {
                startRefreshLoop()
                if !Self.underTests { startTelemetryLoop() }
            }
            if settings.hourlyDiscovery != oldValue.hourlyDiscovery {
                if !settings.hourlyDiscovery {
                    cancelAutomaticDiscovery()
                } else if !Self.underTests {
                    startDiscoveryLoop()
                }
            }
            if settings.hosts != oldValue.hosts {
                syncHostStatuses()
                Task { await refreshTelemetry() }
            }
        }
    }
    private(set) var dashboard = Dashboard()
    private(set) var lastRefresh: Date?
    /// Separate timestamp for GitHub snapshots so slow or deferred GitHub polling ages independently of logs.
    private(set) var lastGitHubRefresh: Date?
    /// Separate timestamp for the latest runner-log read.
    private(set) var lastLogRefresh: Date?
    private(set) var isRefreshing = false
    private(set) var globalError: String?
    private(set) var rateLimit: APIRateLimit.Core?
    /// Shared GitHub request budget coordinated across polling, recent runs, and repo discovery.
    private(set) var budget = GitHubBudget()
    /// Visible outcome error if `--snapshot-to` failed on this launch.
    var snapshotError: String?
    /// Legacy name-only disabled marks that match runners in more than one watched repo and need explicit mapping.
    private(set) var ambiguousDisabledRunners: [String: [String]] = [:]
    /// Legacy unqualified log sources that match runners in more than one watched repo and need explicit mapping.
    private(set) var ambiguousLogSources: [LogSource.ID: [String]] = [:]
    /// Finished refresh attempts, failed ones included.
    private(set) var refreshAttempts = 0
    private var settingsGeneration = 0
    private var refreshAgain = false
    private var isMigratingSettings = false
    private var lastGitHubSnapshots: [RepoSnapshot] = []
    private var lastLogStatuses: [String: LogStatus] = [:]

    // Fleet
    /// One per configured Mac, in settings order.
    private(set) var hostStatuses: [HostStatus] = []
    /// 15 minutes of CPU and die temperature per Mac, in memory only.
    private(set) var histories: [UUID: MetricHistory] = [:]
    private(set) var isReadingTelemetry = false
    /// A telemetry read was asked for while one ran (hosts edited, manual refresh): read again when it ends.
    private var refreshTelemetryAgain = false
    /// SSH targets whose read is still running past its deadline, so a slow Mac never gets a second ssh stacked on.
    private let telemetryInFlight = InFlightSet()
    /// The dashboard window is on screen: telemetry is read every 10 s instead of every refresh interval.
    var windowVisible = false {
        didSet { if windowVisible != oldValue && !Self.underTests { startTelemetryLoop() } }
    }
    private var telemetryLoop: Task<Void, Never>?
    static let visibleTelemetrySeconds = 10

    /// The latest finished runs across the watched repos.
    private(set) var recentRuns: [CompletedRun] = []
    private(set) var recentRunsError: String?
    /// The Recent runs fetch, owned apart from `refresh()`: a slow history read never holds up live status (or the
    /// next refresh). At most one runs at a time; a settings change replaces it.
    private var recentRunsTask: Task<Void, Never>?
    /// The settings generation `recentRunsTask` was started for.
    private var recentRunsGeneration: Int?
    /// Per host, bumped whenever its SSH target changes or it is removed: a reading taken at an older revision is
    /// someone else's, even when the target has since been changed back (A → B → A).
    private(set) var hostRevisions: [UUID: Int] = [:]

    // Discovery
    private(set) var discovered: [String] = []
    private(set) var isDiscovering = false
    private(set) var discoveryError: String?
    private(set) var lastDiscovery: Date?

    private var seen: [SeenRunner]
    /// Runner name → when its log last showed a hold; kept until a clear line (see StatusRules.stickyHolds).
    private var confirmedHolds: [String: Date]
    /// Advances every 5 s; views that show age-based status read it so they re-evaluate between refreshes.
    private(set) var clock = Date()
    private var clockLoop: Task<Void, Never>?
    private var refreshLoop: Task<Void, Never>?
    private var discoveryLoop: Task<Void, Never>?
    /// Active automatic hourly-discovery scan (cancelled immediately when `hourlyDiscovery` is disabled).
    private var autoDiscoveryTask: Task<Void, Never>?
    private let commandRunner: CommandRunning
    private let clockNow: @Sendable () -> Date
    private let ghFinder: @Sendable (String) -> String?
    private let patternMatcher: PatternMatching
    private let matchBudget: TimeInterval
    /// Where settings, remembered runners and holds are kept (a test passes its own, never the app's).
    private let defaults: UserDefaults

    /// Problems red at the last refresh, by key, so each notifies once when it appears and once when it clears.
    /// Each carries what was watched when it was seen (see `AlertRules.step`). Saved with the two lists below.
    private var activeAlerts: [String: Alert]
    /// The active problems whose opening notification macOS accepted; only those say when they clear.
    private var announced: Set<String>
    /// The active problems whose opening is still to be handed to macOS (the permission prompt is unanswered, or
    /// permission is denied), oldest first. Tried again at every refresh, and by the next launch.
    private var pendingOpenings: [String]
    /// The problems the latest refresh saw. An opening is sent only for these: not for one loaded from the last
    /// run, or kept through an incomplete read, that no read since has shown.
    private var sighted: Set<String> = []
    /// The hand-over of due notifications to macOS, while it runs.
    private var delivery: Task<Void, Never>?
    private let notifier: Notifying
    private static var underTests: Bool { ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil }

    init(
        commandRunner: CommandRunning = ProcessRunner(),
        defaults: UserDefaults = .standard,
        notifier: Notifying? = nil,
        now: @escaping @Sendable () -> Date = Date.init,
        ghFinder: @escaping @Sendable (String) -> String? = { GHLocator.find(custom: $0) },
        patternMatcher: PatternMatching = BoundedRegexMatcher(),
        matchBudget: TimeInterval = StatusRules.defaultMatchBudget
    ) {
        self.commandRunner = commandRunner
        self.defaults = defaults
        self.notifier = notifier ?? (Self.underTests ? SilentNotifier() : UserNotifier())
        self.clockNow = now
        self.ghFinder = ghFinder
        self.patternMatcher = patternMatcher
        self.matchBudget = matchBudget
        self.clock = now()
        var loaded = SettingsStore.load(defaults)
        loaded.repos = AppSettings.uniqueRepos(loaded.repos)
        settings = loaded
        seen = SettingsStore.loadSeen(defaults)
        confirmedHolds = SettingsStore.loadHolds(defaults)
        let saved = SettingsStore.loadAlerts(defaults)
        let active = Dictionary(saved.active.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        activeAlerts = active
        announced = Set(saved.announced).intersection(active.keys)
        pendingOpenings = saved.pending.filter { active[$0] != nil && !saved.announced.contains($0) }
        // Holds the last run saved show from the first frame, not only once the first refresh has finished.
        dashboard = StatusRules.restoredDashboard(
            holds: confirmedHolds, sources: loaded.logSources, repos: loaded.repos, seen: seen, now: now())
        syncHostStatuses()
        if settings.notify { askPermission() }
        // The unit-test host launches the app; don't poll GitHub from tests.
        if !Self.underTests { startLoops() }
    }

    /// Asks for permission to notify if macOS hasn't asked yet. Once the prompt is answered, a refresh sends the
    /// openings that waited for it.
    private func askPermission() {
        notifier.prepare { [weak self] in await self?.refresh() }
    }

    /// The status now. Queue-age thresholds are re-checked against the clock, so a job crossing 3 or 10 minutes
    /// changes the colour without waiting for the next GitHub refresh.
    var overall: OverallStatus { overall(at: clockNow()) }

    func overall(at now: Date) -> OverallStatus {
        var status = FleetRules.merge(StatusRules.overall(dashboard, now: now), hosts: hostStatuses)
        guard let globalError else { return status }
        status.add(globalError, .orange)
        return status
    }

    /// Approved HTTPS hosts for opening job/run links, bound to the active `gh` client environment.
    var allowedLinkHosts: Set<String> { GitHubLink.allowedHosts() }

    private func client() -> GitHubClient? {
        guard let gh = ghFinder(settings.ghPath) else { return nil }
        return GitHubClient(ghPath: gh, runner: commandRunner)
    }

    func startLoops() {
        if clockLoop == nil {
            clockLoop = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(5))
                    if let self { self.clock = self.clockNow() }
                }
            }
        }
        startRefreshLoop()
        startTelemetryLoop()
        startDiscoveryLoop()
    }

    private func startRefreshLoop() {
        refreshLoop?.cancel()
        let interval = max(10, settings.refreshSeconds)
        refreshLoop = Task { [weak self] in
            while !Task.isCancelled {
                // In a task of its own: cancelling this loop (a new interval) must not cancel a refresh under way,
                // which would end its gh calls (see `ProcessRunner`) and show them as failures.
                await Task { await self?.refresh(fromTimer: true) }.value
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    private func startDiscoveryLoop() {
        cancelAutomaticDiscovery()
        if settings.hourlyDiscovery {
            discoveryLoop = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.discover(automatic: true)
                    try? await Task.sleep(for: .seconds(3600))
                }
            }
        }
    }

    private func cancelAutomaticDiscovery() {
        discoveryLoop?.cancel()
        discoveryLoop = nil
        autoDiscoveryTask?.cancel()
        autoDiscoveryTask = nil
    }

    /// Refreshes now. A call during a refresh asks for one more pass when it ends, so the latest settings always win.
    /// A timer tick during a refresh is skipped; a manual refresh or settings change asks for one more pass.
    func refresh(fromTimer: Bool = false) async {
        if isRefreshing {
            if !fromTimer { refreshAgain = true }
            return
        }
        isRefreshing = true
        repeat {
            refreshAgain = false
            await refreshOnce()
        } while refreshAgain
        isRefreshing = false
        refreshAttempts += 1
    }

    private static func fetchRateLimit(client: GitHubClient?) async -> Result<APIRateLimit.Core, Error>? {
        guard let client else { return nil }
        do { return .success(try await client.rateLimit()) }
        catch { return .failure(error) }
    }

    private func alignedSnapshots(for repos: [String]) -> [RepoSnapshot] {
        let byRepo = Dictionary(lastGitHubSnapshots.map { ($0.repo.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        return repos.map { byRepo[$0.lowercased()] ?? RepoSnapshot.unread($0) }
    }

    private func holdAlertsAfterLogRead(sourcesRead: [LogSource], settingsCurrent: Bool) -> [Alert] {
        if settingsCurrent {
            return AlertRules.holdAlerts(Array(confirmedHolds.keys), sources: settings.logSources)
        }
        // Only a hold read from a source that is still exactly as it was can be attributed to that source. A
        // hold whose source was edited keeps the alert it already had (if any), untouched.
        let unchanged = Set(sourcesRead.filter { read in settings.logSources.contains { $0.readsLike(read) } }
            .map(\.runnerKey))
        return AlertRules.holdAlerts(confirmedHolds.keys.filter(unchanged.contains), sources: settings.logSources)
            + activeAlerts.values.filter { alert in
                AlertRules.holdRunner(alert.key).map { confirmedHolds[$0] != nil && !unchanged.contains($0) } ?? false
            }.sorted { $0.key < $1.key }
    }

    private func refreshOnce() async {
        let generation = settingsGeneration
        // Without gh, GitHub can't be read, but runner logs still can: holds keep showing through a gh outage.
        let ghClient = client()
        let repos = settings.repos
        let sources = settings.logSources
        let runner = commandRunner
        let matcher = patternMatcher
        let budgetLimit = matchBudget
        let startNow = clockNow()
        let estimatedCalls = max(1, repos.count * 6 + 1)
        let githubAllowed = ghClient != nil && budget.canMakeRequest(.polling, estimatedCalls: estimatedCalls, now: startNow)

        // Start GitHub reads concurrently with log reads only when the shared API budget admits them.
        if githubAllowed {
            startRecentRuns(repos, client: ghClient, generation: generation)
        }
        async let snapsTask: [RepoSnapshot]? = githubAllowed ? Self.snapshots(repos, client: ghClient) : nil
        async let rateTask: Result<APIRateLimit.Core, Error>? = githubAllowed ? Self.fetchRateLimit(client: ghClient) : nil
        async let logsTask = LogReader.readAll(sources, runner: runner, matcher: matcher, matchBudget: budgetLimit)

        // Apply accepted log evidence and reconcile hold alerts immediately, without waiting on slow GitHub polling.
        let logStatus = await logsTask
        let logNow = clockNow()
        let logSettingsCurrent = generation == settingsGeneration
        let hadLogWork = !sources.isEmpty || !confirmedHolds.isEmpty
            || activeAlerts.keys.contains { AlertRules.holdRunner($0) != nil }
        let sticky = StatusRules.holdsAfterRefresh(
            logStatus, read: sources, current: settings.logSources, settingsCurrent: logSettingsCurrent,
            previous: confirmedHolds, now: logNow)
        if sticky.holds != confirmedHolds {
            confirmedHolds = sticky.holds
            SettingsStore.saveHolds(confirmedHolds, defaults)
        }
        lastLogStatuses = sticky.logs
        lastLogRefresh = logNow
        if hadLogWork {
            dashboard = StatusRules.build(
                snapshots: alignedSnapshots(for: settings.repos), logs: sticky.logs, seen: seen, now: logNow,
                disabled: Set(settings.disabledRunners))
            let holdFound = holdAlertsAfterLogRead(sourcesRead: sources, settingsCurrent: logSettingsCurrent)
            await updateAlerts(found: holdFound, completeRepos: [], allComplete: false)
        }

        // Settings changed while logs were being read: drop the GitHub half and fetch again.
        guard logSettingsCurrent else {
            refreshAgain = true
            return
        }

        // If GitHub was deferred due to API budget/throttling, keep stale GitHub snapshots & timestamp untouched.
        if ghClient != nil && !githubAllowed {
            globalError = budget.reasonIfDeferred(.polling, estimatedCalls: estimatedCalls, now: logNow)
                ?? budget.deferReason
            if !hadLogWork {
                dashboard = StatusRules.build(
                    snapshots: alignedSnapshots(for: settings.repos), logs: sticky.logs, seen: seen, now: logNow,
                    disabled: Set(settings.disabledRunners))
            }
            lastRefresh = logNow
            return
        }

        let (fetchedSnapshots, rateResult) = await (snapsTask, rateTask)
        let now = clockNow()
        let settingsCurrent = generation == settingsGeneration
        guard settingsCurrent else {
            refreshAgain = true
            return
        }

        let snapshots = fetchedSnapshots ?? repos.map(RepoSnapshot.unread)
        var rateCore: APIRateLimit.Core?
        var rateThrottle: RateLimitNotice?
        if let rateResult {
            switch rateResult {
            case .success(let core):
                rateCore = core
            case .failure(let error):
                if case GitHubError.rateLimited(let retryAfter, let message) = error {
                    rateThrottle = RateLimitNotice(retryAfter: retryAfter, message: message)
                }
            }
        }
        // Record rate-limit and throttle signals into the shared budget.
        if let rateCore {
            budget.recordRateLimit(rateCore, estimatedPollingCalls: estimatedCalls, now: now)
        }
        if let rateThrottle {
            budget.recordThrottle(retryAfter: rateThrottle.retryAfter, message: rateThrottle.message, now: now)
        }
        for snap in snapshots {
            if let notice = snap.rateLimited {
                budget.recordThrottle(retryAfter: notice.retryAfter, message: notice.message, now: now)
            }
        }

        let nothingLoaded = snapshots.allSatisfy { !$0.runnersOK && $0.runs.isEmpty }
        if ghClient == nil {
            globalError = GitHubError.ghNotFound.localizedDescription
        } else if let deferUntil = budget.deferredUntil, deferUntil > now, let deferReason = budget.deferReason {
            globalError = deferReason
        } else if rateCore == nil && nothingLoaded {
            // Nothing loaded at all (gh signed out, network down): say it once.
            globalError = "Can't reach GitHub through gh. Check `gh auth status` and the network."
        } else if rateCore == nil {
            globalError = "Couldn't read the GitHub API rate limit."
        } else {
            globalError = nil
        }

        updateSeen(snapshots, now: now)
        reconcileLegacyMappings(snapshots: snapshots, now: now)
        lastGitHubSnapshots = snapshots
        dashboard = StatusRules.build(snapshots: snapshots, logs: lastLogStatuses, seen: seen, now: now,
                                      disabled: Set(settings.disabledRunners))
        // Each GitHub-based alert is reconciled against completeness in its own recorded repo scope.
        let completeRepos: Set<String> = ghClient == nil ? [] : Set(
            snapshots.filter { $0.error == nil && $0.runnersOK && $0.runnersComplete }
                .map { $0.repo.lowercased() }
        )
        let allComplete = ghClient != nil && snapshots.allSatisfy { $0.error == nil && $0.runnersOK && $0.runnersComplete }
        rateLimit = rateCore ?? rateLimit
        if ghClient != nil { lastGitHubRefresh = now }
        lastRefresh = now
        await updateAlerts(found: AlertRules.alerts(dashboard, sources: settings.logSources, now: now),
                           completeRepos: completeRepos, allComplete: allComplete)
    }

    /// At the moment the watched repos change: stops showing runs of repos no longer watched, and an error that
    /// may name one, without waiting for the replacement fetch (which a stalled refresh can hold back).
    private func dropUnwatchedRecentRuns() {
        let watched = Set(settings.repos.map { $0.lowercased() })
        recentRuns.removeAll { !watched.contains($0.repo.lowercased()) }
        recentRunsError = nil
    }

    /// Starts fetching Recent runs unless a fetch for these settings is already under way. A fetch for older
    /// settings is cancelled, which also ends its gh calls (see `ProcessRunner`), and its result is never shown.
    private func startRecentRuns(_ repos: [String], client: GitHubClient?, generation: Int) {
        if recentRunsTask != nil, recentRunsGeneration == generation { return }
        recentRunsTask?.cancel()
        recentRunsGeneration = generation
        recentRunsTask = Task { [weak self] in
            let result = await Self.recentRunsWithNotices(repos, client: client)
            guard let self, !Task.isCancelled else { return }
            if let notice = result.rateLimited {
                self.budget.recordThrottle(retryAfter: notice.retryAfter, message: notice.message, now: self.clockNow())
            }
            if generation == self.settingsGeneration {
                self.recentRuns = result.runs
                self.recentRunsError = result.error
            }
            self.recentRunsTask = nil
            self.recentRunsGeneration = nil
        }
    }

    /// Waits for the Recent runs fetch under way, if any (tests).
    func recentRunsSettled() async {
        while let task = recentRunsTask { await task.value; if recentRunsTask == task { break } }
    }

    /// Each repo's snapshot, a few repos at a time (bounding gh processes and their pipes). Without gh, every repo
    /// comes back unreadable, so nothing is judged absent or stranded.
    static func snapshots(_ repos: [String], client: GitHubClient?) async -> [RepoSnapshot] {
        guard let client else { return repos.map(RepoSnapshot.unread) }
        return await withTaskGroup(of: (Int, RepoSnapshot).self) { group in
            var iterator = repos.enumerated().makeIterator()
            func addNext() -> Bool {
                guard !Task.isCancelled, let (i, repo) = iterator.next() else { return false }
                group.addTask { (i, await client.snapshot(repo)) }
                return true
            }
            for _ in 0..<3 where addNext() {}
            var out: [(Int, RepoSnapshot)] = []
            for await item in group {
                out.append(item)
                _ = addNext()
            }
            return out.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    /// The newest finished runs across every watched repo, a few repos at a time (like `snapshots`). Repos that
    /// fail are named in `error`; the rest still show.
    static func recentRuns(_ repos: [String], client: GitHubClient?) async -> (runs: [CompletedRun], error: String?) {
        let r = await recentRunsWithNotices(repos, client: client)
        return (r.runs, r.error)
    }

    private static func recentRunsWithNotices(_ repos: [String], client: GitHubClient?) async
        -> (runs: [CompletedRun], error: String?, rateLimited: RateLimitNotice?) {
        guard let client, !repos.isEmpty else { return ([], nil, nil) }
        let results = await withTaskGroup(of: (String, Result<[APIRun], Error>).self) { group in
            var iterator = repos.makeIterator()
            var throttled = false
            func addNext() -> Bool {
                // A replaced or throttled fetch starts no more gh calls.
                guard !Task.isCancelled, !throttled, let repo = iterator.next() else { return false }
                group.addTask {
                    do { return (repo, .success(try await client.recentCompletedRuns(repo))) } catch { return (repo, .failure(error)) }
                }
                return true
            }
            for _ in 0..<recentRunsConcurrency where addNext() {}
            var out: [(String, Result<[APIRun], Error>)] = []
            for await item in group {
                if case .failure(let error) = item.1, case GitHubError.rateLimited = error {
                    throttled = true
                    group.cancelAll()
                }
                out.append(item)
                _ = addNext()
            }
            return out
        }
        var ok: [(repo: String, runs: [APIRun])] = []
        var failed: [String] = []
        var rateLimited: RateLimitNotice?
        for (repo, result) in results {
            switch result {
            case .success(let runs): ok.append((repo, runs))
            case .failure(let error):
                if case GitHubError.rateLimited(let retryAfter, let message) = error, rateLimited == nil {
                    rateLimited = RateLimitNotice(retryAfter: retryAfter, message: message)
                }
                failed.append(repo)
            }
        }
        return (FleetRules.recent(ok),
                failed.isEmpty ? nil : "Recent runs couldn't be read for \(failed.sorted().joined(separator: ", ")).",
                rateLimited)
    }

    /// How many repos' recent runs are fetched at once.
    static let recentRunsConcurrency = 3

    // MARK: Fleet telemetry

    /// One status per configured host, keeping what is known about hosts that stay.
    private func syncHostStatuses() {
        let old = Dictionary(hostStatuses.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let kept = Set(settings.hosts.map(\.id))
        // A removed host's readings in flight are dropped, even if a host with its id comes back (Restore defaults).
        for id in old.keys where !kept.contains(id) { hostRevisions[id, default: 0] += 1 }
        hostStatuses = settings.hosts.map { config in
            var status = old[config.id] ?? HostStatus(config: config)
            // A changed SSH target makes old readings (and their history) someone else's.
            if status.config.host != config.host {
                status = HostStatus(config: config)
                histories[config.id] = nil
                hostRevisions[config.id, default: 0] += 1
            }
            status.config = config
            return status
        }
        histories = histories.filter { id, _ in kept.contains(id) }
    }

    private func startTelemetryLoop() {
        telemetryLoop?.cancel()
        telemetryLoop = Task { [weak self] in
            // Ticks are planned on a monotonic clock from the previous tick, so a slow read or a wall-clock change
            // doesn't drift the cadence; a tick that fell behind runs now instead of bursting to catch up.
            let ticker = ContinuousClock()
            var next = ticker.now
            while !Task.isCancelled {
                await self?.refreshTelemetry()
                guard let self else { return }
                let seconds = self.windowVisible ? Self.visibleTelemetrySeconds : max(10, self.settings.refreshSeconds)
                next = max(next.advanced(by: .seconds(seconds)), ticker.now)
                try? await Task.sleep(until: next, clock: ticker)
            }
        }
    }

    /// Reads every Mac at once. Separate from the GitHub refresh, so a slow Mac never holds it up. A call during a
    /// read asks for one more read when it ends, so a host edited meanwhile is read again straight away.
    /// ⌘R: GitHub and the Macs' health at the same time, so a slow Mac never holds up the jobs list (or the reverse).
    func refreshAll() async {
        async let github: Void = refresh()
        async let health: Void = refreshTelemetry()
        _ = await (github, health)
    }

    func refreshTelemetry() async {
        if isReadingTelemetry {
            refreshTelemetryAgain = true
            return
        }
        isReadingTelemetry = true
        defer { isReadingTelemetry = false }
        repeat {
            refreshTelemetryAgain = false
            let hosts = settings.hosts
            let revisions = hostRevisions
            let results = await TelemetryReader.readAll(hosts, runner: commandRunner, inFlight: telemetryInFlight)
            applyTelemetry(results, at: Date(), revisions: revisions)
        } while refreshTelemetryAgain
    }

    /// Records one round of readings (also how tests and previews feed the store). `revisions` is `hostRevisions`
    /// as it was when the readings were taken: a reading of a Mac whose target has changed since (even if changed
    /// back) or that was removed meanwhile is someone else's, so it is dropped (and that Mac is read again).
    func applyTelemetry(_ results: [UUID: Result<HostTelemetry, TelemetryError>], at now: Date,
                        revisions: [UUID: Int]? = nil) {
        for i in hostStatuses.indices {
            let id = hostStatuses[i].id
            guard let result = results[id] else { continue }
            if let revisions, revisions[id, default: 0] != hostRevisions[id, default: 0] {
                refreshTelemetryAgain = true
                continue
            }
            hostStatuses[i].lastAttempt = now
            switch result {
            case .success(let t):
                hostStatuses[i].telemetry = t
                hostStatuses[i].error = nil
                histories[hostStatuses[i].id, default: MetricHistory()].append(t)
            case .failure(let error):
                hostStatuses[i].error = error.message
            }
        }
    }

    #if DEBUG
    /// Screenshots and previews only: shows the given state without reading anything.
    func loadPreview(dashboard: Dashboard, recent: [CompletedRun], histories: [UUID: MetricHistory], at now: Date) {
        self.dashboard = dashboard
        self.recentRuns = recent
        self.histories = histories
        self.lastRefresh = now
        self.lastGitHubRefresh = now
        self.rateLimit = APIRateLimit.Core(limit: 5000, remaining: 4812, reset: 0)
    }
    #endif

    /// Brings the alert bookkeeping up to date with what a refresh found (see `AlertRules.step`), then hands
    /// macOS the notifications that are due. Runs only inside a refresh, one at a time, and never while an
    /// earlier hand-over is unfinished, so nothing changes the bookkeeping while macOS is being asked.
    private func updateAlerts(found: [Alert], completeRepos: Set<String>, allComplete: Bool) async {
        // macOS answers in milliseconds. If it still hasn't answered for the last notifications, it is stuck: the
        // bookkeeping waits (the next refresh that finds it free catches up) and the dashboard carries on.
        guard delivery == nil else { return }
        let step = AlertRules.step(
            previous: activeAlerts, announced: announced, pending: pendingOpenings, found: found,
            completeRepos: completeRepos, allReposComplete: allComplete,
            repos: settings.repos, sources: settings.logSources, notify: settings.notify)
        activeAlerts = step.active
        announced = step.announced
        pendingOpenings = step.pending
        sighted = Set(found.map(\.key))
        // Saved before anything is sent: an opening still waiting when the app quits is sent by the next launch.
        saveAlerts()
        let task = Task {
            await self.deliver(cleared: step.cleared)
            self.delivery = nil
        }
        delivery = task
        await Self.wait(for: task, atMost: .seconds(2))
    }

    private func deliver(cleared: [Alert]) async {
        // An opening counts as announced only once macOS has accepted it. The switch is read again each time: it
        // can be turned off while macOS is being asked.
        // Each item is checked again just before it is sent (and inside `post`, after macOS answers about
        // permission), carrying the exact captured alert (including its exact LogSource) through submission and
        // acceptance so an edit mid-authorization cannot attribute an opening to an obsolete source.
        for key in pendingOpenings where sighted.contains(key) {
            guard let alert = activeAlerts[key], stillWanted(alert, cleared: false) else { continue }
            let sent = await notifier.post(alert, cleared: false) { [weak self] in
                self?.stillWanted(alert, cleared: false) ?? false
            }
            // Revalidate exact waiting alert and source before recording acceptance.
            guard sent, stillWanted(alert, cleared: false) else { continue }
            pendingOpenings.removeAll { $0 == key }
            announced.insert(key)
            saveAlerts()
        }
        // Each of these had its opening accepted in an earlier refresh, so an opening always comes first.
        for alert in cleared where stillWanted(alert, cleared: true) {
            _ = await notifier.post(alert, cleared: true) { [weak self] in
                self?.stillWanted(alert, cleared: true) ?? false
            }
        }
    }

    /// Returns when `task` ends or `limit` has passed, whichever comes first.
    private static func wait(for task: Task<Void, Never>, atMost limit: Duration) async {
        let (ended, end) = AsyncStream<Void>.makeStream()
        Task { await task.value; end.finish() }
        let timer = Task { try? await Task.sleep(for: limit); end.finish() }
        for await _ in ended {}
        timer.cancel()
    }

    /// Narrows each GitHub-based problem to the repos still watched, at the moment of the edit, and forgets one
    /// left with none, so neither a refresh in flight nor re-adding the repo later revives it (or its "announced").
    private func forgetUnwatchedRepos() {
        let watched = Set(settings.repos.map { $0.lowercased() })
        for (key, alert) in activeAlerts {
            guard case .repos(let list)? = alert.scope else { continue }
            let kept = list.filter(watched.contains)
            if kept.isEmpty {
                activeAlerts[key] = nil
                announced.remove(key)
                pendingOpenings.removeAll { $0 == key }
            } else if kept != list {
                activeAlerts[key]?.scope = .repos(kept)
            }
        }
        saveAlerts()
    }

    /// Whether a notification about `alert` still makes sense right now: notifications on, the problem still being
    /// tracked and watched with the exact same source (for holds), and (for an opening) still red on the dashboard;
    /// (for a clear) not red again.
    private func stillWanted(_ alert: Alert, cleared: Bool) -> Bool {
        guard settings.notify else { return false }
        let key = alert.key
        // A hold is judged by the latest accepted log evidence (confirmedHolds), which a refresh whose GitHub half
        // was dropped still updates; the dashboard may still show the hold such a refresh saw end.
        let hold = AlertRules.holdRunner(key)
        let redNow = hold.map { confirmedHolds[$0] != nil } ?? currentAlertKeys().contains(key)
        if cleared { return !redNow }
        guard pendingOpenings.contains(key), let current = activeAlerts[key], redNow else { return false }
        let readable = LogReader.uniqueSources(settings.logSources)
        if let hold {
            if case .source(let captured)? = alert.scope {
                // Exact source revalidation: both the live configuration and active alert must still match `captured`.
                guard case .source(let activeSource)? = current.scope, activeSource.readsLike(captured) else {
                    return false
                }
                return readable.first { $0.runnerKey == captured.runnerKey }?.readsLike(captured) == true
            }
            return readable.contains { $0.runnerKey == hold }
        }
        guard alert.scope != nil else { return true }
        return AlertRules.watchedScope(alert, repos: Set(settings.repos.map { $0.lowercased() }),
                                       readable: readable) != nil
    }

    /// What is red on the dashboard now, holds included (also ones a stale refresh kept but didn't show).
    private func currentAlertKeys() -> Set<String> {
        Set(AlertRules.alerts(dashboard, sources: settings.logSources, now: clockNow()).map(\.key))
            .union(confirmedHolds.keys.map { "hold:\($0)" })
    }

    private func saveAlerts() {
        let save = SettingsStore.SavedAlerts(active: activeAlerts.values.sorted { $0.key < $1.key },
                                             announced: announced.sorted(), pending: pendingOpenings)
        if save != SettingsStore.loadAlerts(defaults) { SettingsStore.saveAlerts(save, defaults) }
    }

    /// Marks a runner as parked on purpose, or not (legacy name-only overload).
    func setDisabled(_ name: String, _ on: Bool) {
        let key = name.lowercased()
        var list = settings.disabledRunners.filter { $0 != key }
        if on { list.append(key); list.sort() }
        settings.disabledRunners = list
    }

    func isDisabled(_ name: String) -> Bool { settings.disabledRunners.contains(name.lowercased()) }

    /// Marks a specific repo's runner as parked on purpose, or not, without affecting same-name runners in other repos.
    func setDisabled(repo: String, name: String, _ on: Bool) {
        let key = RunnerKey.disabledKey(repo: repo, name: name)
        let legacyKey = name.lowercased()
        var list = settings.disabledRunners.filter { $0 != key }
        if !on && ambiguousDisabledRunners[legacyKey] == nil {
            list.removeAll { $0 == legacyKey }
        }
        if on { list.append(key); list.sort() }
        settings.disabledRunners = list
    }

    func isDisabled(repo: String, name: String) -> Bool {
        let key = RunnerKey.disabledKey(repo: repo, name: name)
        if settings.disabledRunners.contains(key) { return true }
        let legacyKey = name.lowercased()
        guard ambiguousDisabledRunners[legacyKey] == nil else { return false }
        return settings.disabledRunners.contains(legacyKey)
    }

    /// Explicitly resolves an ambiguous legacy disabled-runner entry to a single repo.
    func assignDisabledRunner(_ legacyName: String, toRepo repo: String) {
        let legacyKey = legacyName.lowercased()
        let qualified = RunnerKey.disabledKey(repo: repo, name: legacyName)
        var list = settings.disabledRunners.filter { $0 != legacyKey && $0 != qualified }
        list.append(qualified)
        list.sort()
        ambiguousDisabledRunners[legacyKey] = nil
        settings.disabledRunners = list
    }

    /// Explicitly resolves an ambiguous legacy log source to a single repo.
    func assignLogSource(_ id: LogSource.ID, toRepo repo: String) {
        guard let i = settings.logSources.firstIndex(where: { $0.id == id }) else { return }
        ambiguousLogSources[id] = nil
        settings.logSources[i].repo = repo.lowercased()
    }

    /// Migrates legacy name-only disabled marks and log sources when observed runners map them uniquely to one repo,
    /// and records any ambiguous mappings so the user can assign them explicitly.
    private func reconcileLegacyMappings(snapshots: [RepoSnapshot], now: Date) {
        let resolution = StatusRules.resolveLegacyMappings(
            repos: settings.repos, snapshots: snapshots, seen: seen,
            logSources: settings.logSources, disabledRunners: settings.disabledRunners, now: now)
        ambiguousDisabledRunners = resolution.ambiguousDisabled
        ambiguousLogSources = resolution.ambiguousLogSources
        guard !resolution.migratedDisabled.isEmpty || !resolution.migratedLogSources.isEmpty else { return }

        var updated = settings
        if !resolution.migratedDisabled.isEmpty {
            var next = Set<String>()
            for entry in updated.disabledRunners {
                if let repo = resolution.migratedDisabled[entry] {
                    next.insert(RunnerKey.disabledKey(repo: repo, name: entry))
                } else {
                    next.insert(entry)
                }
            }
            updated.disabledRunners = next.sorted()
        }

        var holdsChanged = false
        var alertsChanged = false
        if !resolution.migratedLogSources.isEmpty {
            for i in updated.logSources.indices {
                let id = updated.logSources[i].id
                guard let repo = resolution.migratedLogSources[id] else { continue }
                let oldKey = updated.logSources[i].runnerKey
                updated.logSources[i].repo = repo
                let newKey = updated.logSources[i].runnerKey
                guard oldKey != newKey else { continue }

                if let since = confirmedHolds.removeValue(forKey: oldKey) {
                    confirmedHolds[newKey] = confirmedHolds[newKey] ?? since
                    holdsChanged = true
                }
                if let log = lastLogStatuses.removeValue(forKey: oldKey) {
                    lastLogStatuses[newKey] = lastLogStatuses[newKey] ?? log
                }
                let oldAlertKey = "hold:\(oldKey)"
                let newAlertKey = "hold:\(newKey)"
                if var alert = activeAlerts.removeValue(forKey: oldAlertKey) {
                    let display = RunnerKey.displayName(newKey)
                    alert = Alert(
                        key: newAlertKey,
                        title: "\(display) is holding",
                        body: alert.body,
                        clearedTitle: "\(display) is no longer holding",
                        scope: .source(updated.logSources[i]))
                    activeAlerts[newAlertKey] = alert
                    if announced.remove(oldAlertKey) != nil { announced.insert(newAlertKey) }
                    pendingOpenings = pendingOpenings.map { $0 == oldAlertKey ? newAlertKey : $0 }
                    if sighted.remove(oldAlertKey) != nil { sighted.insert(newAlertKey) }
                    alertsChanged = true
                }
            }
        }

        isMigratingSettings = true
        settings = updated
        isMigratingSettings = false
        if holdsChanged { SettingsStore.saveHolds(confirmedHolds, defaults) }
        if alertsChanged { saveAlerts() }
    }

    private func updateSeen(_ snapshots: [RepoSnapshot], now: Date) {
        // Keyed case-insensitively by repo (GitHub names are); the newest sighting wins.
        func key(_ repo: String, _ name: String) -> String { "\(repo.lowercased())/\(name)" }
        var byKey = Dictionary(seen.map { (key($0.repo, $0.name), $0) },
                               uniquingKeysWith: { a, b in a.lastSeen >= b.lastSeen ? a : b })
        for snap in snapshots where snap.runnersOK {
            for r in snap.runners {
                byKey[key(snap.repo, r.name)] = SeenRunner(
                    repo: snap.repo, name: r.name, labels: r.labels.map(\.name), os: r.os, lastSeen: now)
            }
        }
        let repos = Set(settings.repos.map { $0.lowercased() })
        seen = byKey.values
            .filter { repos.contains($0.repo.lowercased()) && now.timeIntervalSince($0.lastSeen) < StatusRules.rememberRunnersFor }
            .sorted { $0.name < $1.name }
        SettingsStore.saveSeen(seen, defaults)
    }

    /// Suggests owned repos with at least one self-hosted runner. Never adds them by itself.
    /// When `automatic` is true, disabling `settings.hourlyDiscovery` cancels the active scan, stops scheduling
    /// further repo checks, and discards partial results. Manual discovery (`automatic: false`) stays independent.
    func discover(automatic: Bool = false) async {
        if automatic {
            guard settings.hourlyDiscovery, !isDiscovering else { return }
            let task: Task<Void, Never> = Task { [weak self] in
                guard let self else { return }
                await self.performDiscovery(automatic: true)
            }
            autoDiscoveryTask = task
            await task.value
            if autoDiscoveryTask == task { autoDiscoveryTask = nil }
            return
        }
        // If an automatic scan was just cancelled, let it unwind before starting a manual scan.
        if let pendingAuto = autoDiscoveryTask, pendingAuto.isCancelled {
            await pendingAuto.value
        }
        await performDiscovery(automatic: false)
    }

    private func performDiscovery(automatic: Bool) async {
        enum RepoCheckResult: Sendable {
            case found(Bool)
            case failed
            case rateLimited(RateLimitNotice)
            case cancelled
        }
        guard !isDiscovering else { return }
        guard !Task.isCancelled, (!automatic || settings.hourlyDiscovery) else { return }
        guard let client = client() else {
            discoveryError = GitHubError.ghNotFound.localizedDescription
            return
        }
        let startNow = clockNow()
        guard budget.canMakeRequest(.discovery, estimatedCalls: 101, now: startNow) else {
            discoveryError = budget.reasonIfDeferred(.discovery, estimatedCalls: 101, now: startNow)
                ?? "GitHub API budget is low; discovery deferred until reset."
            return
        }
        isDiscovering = true
        defer { isDiscovering = false }
        do {
            try Task.checkCancellation()
            let owned = try await client.ownedRepos().filter { $0.archived != true }.map(\.full_name)
            guard !Task.isCancelled, (!automatic || settings.hourlyDiscovery) else { return }
            var rateNotice: RateLimitNotice?
            // Each result: (repo, RepoCheckResult). Stops scheduling immediately on cancellation or rate limit.
            let results: [(String, RepoCheckResult)] = await withTaskGroup(of: (String, RepoCheckResult).self) { group in
                var iterator = owned.makeIterator()
                var active = 0
                var throttled = false
                func addNext() -> Bool {
                    guard !Task.isCancelled, !throttled, let repo = iterator.next() else { return false }
                    group.addTask {
                        guard !Task.isCancelled else { return (repo, .cancelled) }
                        do {
                            let count = try await client.selfHostedRunnerCount(repo)
                            return (repo, .found(count > 0))
                        } catch is CancellationError {
                            return (repo, .cancelled)
                        } catch GitHubError.rateLimited(let retryAfter, let message) {
                            return (repo, .rateLimited(RateLimitNotice(retryAfter: retryAfter, message: message)))
                        } catch {
                            return (repo, .failed)
                        }
                    }
                    return true
                }
                while active < 6, addNext() { active += 1 }
                var out: [(String, RepoCheckResult)] = []
                for await result in group {
                    if case .rateLimited(let notice) = result.1 {
                        throttled = true
                        if rateNotice == nil { rateNotice = notice }
                        group.cancelAll()
                    }
                    out.append(result)
                    if Task.isCancelled {
                        group.cancelAll()
                    } else {
                        _ = addNext()
                    }
                }
                return out
            }
            guard !Task.isCancelled, (!automatic || settings.hourlyDiscovery) else { return }
            if let rateNotice {
                budget.recordThrottle(retryAfter: rateNotice.retryAfter, message: rateNotice.message, now: clockNow())
                discoveryError = budget.deferReason ?? rateNotice.message
                return
            }
            discovered = results.compactMap { repo, outcome in
                if case .found(true) = outcome { return repo }
                return nil
            }.sorted()
            let failed = results.filter {
                if case .failed = $0.1 { return true }
                return false
            }.count
            discoveryError = failed > 0 ? "\(failed) repo\(failed == 1 ? "" : "s") couldn't be checked." : nil
            lastDiscovery = clockNow()
        } catch is CancellationError {
            return
        } catch GitHubError.rateLimited(let retryAfter, let message) {
            guard !Task.isCancelled, (!automatic || settings.hourlyDiscovery) else { return }
            budget.recordThrottle(retryAfter: retryAfter, message: message, now: clockNow())
            discoveryError = budget.deferReason ?? message
        } catch {
            guard !Task.isCancelled, (!automatic || settings.hourlyDiscovery) else { return }
            discoveryError = error.localizedDescription
        }
    }

    var newDiscoveries: [String] {
        let watched = Set(settings.repos.map { $0.lowercased() })
        return discovered.filter { !watched.contains($0.lowercased()) }
    }

    /// Adds a repo unless it's already watched (GitHub names are case-insensitive).
    func addRepo(_ repo: String) {
        settings.repos = AppSettings.uniqueRepos(settings.repos + [repo])
    }
}
