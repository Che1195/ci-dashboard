import Foundation
import XCTest
@testable import CI_Dashboard

/// Regression tests for all 10 findings in SAFETY-SECURITY-RELIABILITY-2026-11-29.md.
final class AuditFixTests: XCTestCase {
    private func freshDefaults(_ prefix: String = "audit") throws -> UserDefaults {
        let suite = "io.github.che1195.CIDashboard.\(prefix).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ci-dashboard-audit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func source(_ runner: String, repo: String = "", host: String = "h", path: String = "/var/log/r.log",
                        hold: String = LogSource.defaultHold, clear: String = LogSource.defaultClear) -> LogSource {
        var s = LogSource()
        s.repo = repo
        s.runnerName = runner
        s.host = host
        s.path = path
        s.holdPattern = hold
        s.clearPattern = clear
        return s
    }

    private func apiRunner(_ name: String, status: String = "online", busy: Bool = false,
                           labels: [String] = ["self-hosted", "macos"]) -> APIRunner {
        APIRunner(id: abs(name.hashValue) + 1, name: name, os: "macOS", status: status, busy: busy,
                  labels: labels.map(APIRunner.Label.init(name:)))
    }

    private func queuedRun(_ id: Int, at date: Date) -> (run: APIRun, jobs: [APIJob]?) {
        let run = APIRun(id: id, name: "CI", display_title: nil, head_branch: "main", status: "queued",
                         event: "push", created_at: date, run_started_at: nil, html_url: nil)
        let job = APIJob(id: id * 10, run_id: id, name: "build", status: "queued", created_at: date,
                         started_at: nil, runner_name: nil, labels: ["self-hosted", "macos"],
                         steps: nil, html_url: nil)
        return (run, [job])
    }

    @MainActor
    private func sent(_ notifier: SilentNotifier) -> [String] {
        notifier.posted.map { "\($0.alert.key) \($0.cleared ? "cleared" : "opened")" }
    }

    // MARK: Finding 1 — Slow GitHub polling must not delay confirmed runner holds

    @MainActor
    func testConfirmedHoldAndNotificationAppearBeforeSlowGitHubFinishes() async throws {
        let defaults = try freshDefaults("f1")
        let clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
        var settings = AppSettings()
        settings.repos = ["o/a"]
        settings.logSources = [source("mac", repo: "o/a", host: "h")]
        settings.ghPath = "/usr/bin/true"
        settings.hosts = []
        SettingsStore.save(settings, defaults)

        let runner = GatedGitHubRunner(logBody: "cleanup failed\n")
        let notifier = SilentNotifier()
        let store = DashboardStore(
            commandRunner: runner, defaults: defaults, notifier: notifier,
            now: { clock.now }, ghFinder: { $0.isEmpty ? nil : $0 })

        // First refresh: let GitHub complete at T=0 with no hold so we establish an earlier GitHub timestamp.
        runner.setLog("cleanup succeeded\n")
        runner.openGitHub()
        await store.refresh()
        XCTAssertEqual(store.lastGitHubRefresh, clock.now)
        XCTAssertEqual(store.overall.level, .green)
        let initialGitHubTime = try XCTUnwrap(store.lastGitHubRefresh)

        // Second refresh at T+60: gate GitHub responses while returning a hold immediately from logs.
        clock.advance(by: 60)
        runner.closeGitHub()
        runner.setLog("cleanup failed\n")
        let refreshTask = Task { await store.refresh() }

        // Wait until the hold & opening notification appear while GitHub is STILL gated.
        let deadline = Date().addingTimeInterval(5)
        while sent(notifier).isEmpty {
            guard Date() < deadline else {
                runner.openGitHub()
                await refreshTask.value
                return XCTFail("Hold notification waited on gated GitHub responses")
            }
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(store.overall.level, .red, "Hold must surface immediately before GitHub answers")
        XCTAssertEqual(sent(notifier), ["hold:o/a/mac opened"])
        XCTAssertEqual(store.lastLogRefresh, clock.now, "Log timestamp updated immediately")
        XCTAssertEqual(store.lastGitHubRefresh, initialGitHubTime,
                       "GitHub snapshot timestamp must age independently while GitHub is in flight")

        // Now release GitHub at T+120 and confirm GitHub timestamp updates independently without duplicate alerts.
        clock.advance(by: 60)
        runner.openGitHub()
        await refreshTask.value
        XCTAssertEqual(store.lastGitHubRefresh, clock.now)
        XCTAssertEqual(sent(notifier), ["hold:o/a/mac opened"], "No duplicate opening once GitHub finishes")
    }

    // MARK: Finding 2 — Polling and discovery back off against the GitHub API budget

    @MainActor
    func testLowBudgetAndThrottlingDeferGitHubWhileLogsContinueUntilDeadline() async throws {
        let defaults = try freshDefaults("f2-budget")
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let resetAt = t0.addingTimeInterval(1800)
        let clock = TestClock(t0)

        var settings = AppSettings()
        settings.repos = ["o/a"]
        settings.logSources = [source("mac", repo: "o/a", host: "h")]
        settings.ghPath = "/usr/bin/true"
        settings.hosts = []
        SettingsStore.save(settings, defaults)

        let fake = BudgetAwareRunner(
            remaining: 40, reset: Int(resetAt.timeIntervalSince1970), logBody: "cleanup succeeded\n")
        let store = DashboardStore(
            commandRunner: fake, defaults: defaults, notifier: SilentNotifier(),
            now: { clock.now }, ghFinder: { $0.isEmpty ? nil : $0 })

        // First refresh discovers remaining=40 (below pollingReserve), recording deferral until resetAt.
        await store.refresh(fromTimer: true)
        let ghAfterFirst = fake.ghCallCount
        XCTAssertGreaterThan(ghAfterFirst, 0)
        XCTAssertEqual(store.lastGitHubRefresh, t0)
        XCTAssertEqual(store.budget.deferredUntil, resetAt)

        // Advance 30s (still before resetAt): timer refresh and discovery MUST defer (0 new gh calls),
        // while log reads MUST continue and detect a new hold!
        clock.advance(by: 30)
        fake.setLog("cleanup failed\n")
        let sshBeforeDefer = fake.sshCallCount
        await store.refresh(fromTimer: true)
        await store.discover()

        XCTAssertEqual(fake.ghCallCount, ghAfterFirst, "Neither timer refresh nor discovery may call gh while deferred")
        XCTAssertGreaterThan(fake.sshCallCount, sshBeforeDefer, "Log monitoring must stay active during GitHub backoff")
        XCTAssertEqual(store.overall.level, .red, "Hold detected from logs during GitHub backoff")
        XCTAssertEqual(store.lastGitHubRefresh, t0, "Stale GitHub timestamp does not advance while deferred")
        XCTAssertNotNil(store.discoveryError)

        // Advance past resetAt and restore remaining budget: both polling and discovery resume.
        clock.set(resetAt.addingTimeInterval(5))
        fake.setRate(remaining: 4500, reset: Int(resetAt.addingTimeInterval(3600).timeIntervalSince1970))
        await store.refresh(fromTimer: true)
        XCTAssertGreaterThan(fake.ghCallCount, ghAfterFirst, "GitHub polling resumes after reset deadline")
        XCTAssertEqual(store.lastGitHubRefresh, clock.now)

        let ghBeforeDiscovery = fake.ghCallCount
        await store.discover()
        XCTAssertGreaterThan(fake.ghCallCount, ghBeforeDiscovery, "Discovery resumes after reset deadline")
        XCTAssertNil(store.discoveryError)
    }

    @MainActor
    func testThrottleResponseWithRetryAfterDefersUntilDeadline() async throws {
        let defaults = try freshDefaults("f2-throttle")
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = TestClock(t0)

        var settings = AppSettings()
        settings.repos = ["o/a"]
        settings.logSources = [source("mac", repo: "o/a", host: "h")]
        settings.ghPath = "/usr/bin/true"
        settings.hosts = []
        SettingsStore.save(settings, defaults)

        let fake = BudgetAwareRunner(remaining: 4500, reset: 0, logBody: "cleanup succeeded\n")
        fake.setThrottle(retryAfter: 120)
        let store = DashboardStore(
            commandRunner: fake, defaults: defaults, notifier: SilentNotifier(),
            now: { clock.now }, ghFinder: { $0.isEmpty ? nil : $0 })

        await store.refresh(fromTimer: true)
        let ghAfterThrottle = fake.ghCallCount
        XCTAssertEqual(store.budget.deferredUntil, t0.addingTimeInterval(120))

        // 60s later: still inside Retry-After window -> no gh calls, logs still read.
        clock.advance(by: 60)
        let sshBefore = fake.sshCallCount
        await store.refresh(fromTimer: true)
        await store.discover()
        XCTAssertEqual(fake.ghCallCount, ghAfterThrottle)
        XCTAssertGreaterThan(fake.sshCallCount, sshBefore)

        // 121s after throttle: deadline passed -> gh resumes.
        clock.set(t0.addingTimeInterval(121))
        fake.clearThrottle()
        await store.refresh(fromTimer: true)
        XCTAssertGreaterThan(fake.ghCallCount, ghAfterThrottle)
    }

    // MARK: Finding 3 — An incomplete repo must not suppress repeat alerts in another repo

    @MainActor
    func testUnrelatedIncompleteRepoDoesNotSuppressRepeatAlertInHealthyRepo() async throws {
        let defaults = try freshDefaults("f3")
        var settings = AppSettings()
        settings.repos = ["o/a", "o/b"]
        settings.ghPath = "/usr/bin/true"
        settings.hosts = []
        SettingsStore.save(settings, defaults)

        let ci = FakeCI(stuck: ["o/a"])
        let notifier = SilentNotifier()
        let store = DashboardStore(
            commandRunner: ci, defaults: defaults, notifier: notifier, ghFinder: { $0.isEmpty ? nil : $0 })

        // Episode 1 in o/a: opens alert scoped to ["o/a"].
        await store.refresh()
        XCTAssertEqual(sent(notifier), ["stranded:macos opened"])
        XCTAssertEqual(SettingsStore.loadAlerts(defaults).active.map(\.scope), [.repos(["o/a"])])

        // Leave o/b unreadable while o/a drains completely: o/a's alert MUST clear.
        ci.failing = ["o/b"]
        ci.stuck = []
        await store.refresh()
        XCTAssertTrue(SettingsStore.loadAlerts(defaults).active.isEmpty,
                      "o/a was read completely and drained; unreadable o/b must not preserve o/a's alert")

        // Episode 2 in o/a (with o/b still unreadable): MUST send a new opening!
        ci.stuck = ["o/a"]
        await store.refresh()
        XCTAssertEqual(sent(notifier), ["stranded:macos opened", "stranded:macos opened"])

        // Now make o/a itself unreadable: o/a's alert MUST be preserved (and stay announced).
        ci.failing = ["o/a"]
        ci.stuck = []
        await store.refresh()
        XCTAssertEqual(SettingsStore.loadAlerts(defaults).active.map(\.key), ["stranded:macos"])
        XCTAssertEqual(SettingsStore.loadAlerts(defaults).announced, ["stranded:macos"])

        // When o/a becomes readable again and is still stuck, no duplicate opening is sent.
        ci.failing = []
        ci.stuck = ["o/a"]
        await store.refresh()
        XCTAssertEqual(sent(notifier), ["stranded:macos opened", "stranded:macos opened"])

        // Legacy record with unknown scope (`scope == nil`) is handled conservatively: retained if any repo failed,
        // cleared only when all repos read completely.
        let legacy = Alert(key: "stranded:macos", title: "t", body: "b", clearedTitle: nil, scope: nil)
        let partialStep = AlertRules.step(
            previous: [legacy.key: legacy], announced: [legacy.key], pending: [], found: [],
            completeRepos: ["o/a"], allReposComplete: false,
            repos: ["o/a", "o/b"], sources: [], notify: true)
        XCTAssertNotNil(partialStep.active[legacy.key], "Unknown-scope legacy alert stays active while any repo failed")
        let fullStep = AlertRules.step(
            previous: partialStep.active, announced: partialStep.announced, pending: partialStep.pending, found: [],
            completeRepos: ["o/a", "o/b"], allReposComplete: true,
            repos: ["o/a", "o/b"], sources: [], notify: true)
        XCTAssertTrue(fullStep.active.isEmpty, "Unknown-scope legacy alert clears once all repos read completely")
    }

    // MARK: Finding 4 — Same-name runners across repos stay isolated for holds, eligibility, and disabled state

    func testSameNameRunnersAcrossReposIsolateHoldsEligibilityAndDisabledState() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        var snapA = RepoSnapshot(repo: "o/a")
        snapA.runners = [apiRunner("mac", status: "online", busy: false)]
        snapA.runs = [queuedRun(1, at: now.addingTimeInterval(-30))]

        var snapB = RepoSnapshot(repo: "o/b")
        snapB.runners = [apiRunner("mac", status: "online", busy: false)]
        snapB.runs = [queuedRun(2, at: now.addingTimeInterval(-30))]

        // Holding log for o/a/mac ONLY must affect o/a's runner and job eligibility, leaving o/b idle and unstranded.
        let logs = [
            RunnerKey.logKey(repo: "o/a", name: "mac"): LogStatus(holding: true, lastLine: "cleanup failed", error: nil),
        ]
        let dash = StatusRules.build(snapshots: [snapA, snapB], logs: logs, seen: [], now: now)
        let rowA = dash.lanes.flatMap(\.runners).first { $0.repo == "o/a" && $0.name == "mac" }
        let rowB = dash.lanes.flatMap(\.runners).first { $0.repo == "o/b" && $0.name == "mac" }
        XCTAssertEqual(rowA?.state, .holding)
        XCTAssertEqual(rowB?.state, .idle)
        let jobA = dash.queued.first { $0.repo == "o/a" }
        let jobB = dash.queued.first { $0.repo == "o/b" }
        XCTAssertEqual(jobA?.stranded, true)
        XCTAssertEqual(jobB?.stranded, false, "o/b's mac is idle and must remain eligible")

        // Offline same-name runners: disabling o/a/mac must leave o/b/mac offline without a disabled mark.
        var offA = RepoSnapshot(repo: "o/a")
        offA.runners = [apiRunner("mac", status: "offline", busy: false)]
        var offB = RepoSnapshot(repo: "o/b")
        offB.runners = [apiRunner("mac", status: "offline", busy: false)]
        let disabledDash = StatusRules.build(
            snapshots: [offA, offB], logs: [:], seen: [], now: now,
            disabled: [RunnerKey.disabledKey(repo: "o/a", name: "mac")])
        let offRowA = disabledDash.lanes.flatMap(\.runners).first { $0.repo == "o/a" }
        let offRowB = disabledDash.lanes.flatMap(\.runners).first { $0.repo == "o/b" }
        XCTAssertEqual(offRowA?.state, .disabled)
        XCTAssertEqual(offRowB?.state, .offline)

        // Legacy unqualified disabled mark for a shared runner name must NOT blindly disable either runner.
        let ambiguousDash = StatusRules.build(
            snapshots: [offA, offB], logs: [:], seen: [], now: now, disabled: ["mac"])
        XCTAssertEqual(ambiguousDash.lanes.flatMap(\.runners).map(\.state), [.offline, .offline])
    }

    @MainActor
    func testLegacySettingsMigrateWhenUniqueAndRequestMappingWhenAmbiguous() async throws {
        // Unique mapping: name-only disabled runner & unqualified log source migrate automatically.
        let defaultsUnique = try freshDefaults("f4-unique")
        var sUnique = AppSettings()
        sUnique.repos = ["o/a"]
        sUnique.ghPath = "/usr/bin/true"
        sUnique.hosts = []
        sUnique.disabledRunners = ["mac"]
        sUnique.logSources = [source("mac", repo: "", host: "h")]
        SettingsStore.save(sUnique, defaultsUnique)

        let ciUnique = FakeCI(stuck: [])
        let storeUnique = DashboardStore(
            commandRunner: ciUnique, defaults: defaultsUnique, notifier: SilentNotifier(),
            ghFinder: { $0.isEmpty ? nil : $0 })
        await storeUnique.refresh()
        XCTAssertEqual(storeUnique.settings.disabledRunners, ["o/a/mac"])
        XCTAssertEqual(storeUnique.settings.logSources.first?.normalizedRepo, "o/a")
        XCTAssertTrue(storeUnique.ambiguousDisabledRunners.isEmpty)
        XCTAssertTrue(storeUnique.ambiguousLogSources.isEmpty)

        // Ambiguous mapping: both o/a and o/b have runner "mac" -> kept unmigrated and flagged for explicit choice.
        let defaultsAmb = try freshDefaults("f4-ambiguous")
        var sAmb = AppSettings()
        sAmb.repos = ["o/a", "o/b"]
        sAmb.ghPath = "/usr/bin/true"
        sAmb.hosts = []
        sAmb.disabledRunners = ["mac"]
        let legacyLog = source("mac", repo: "", host: "h")
        sAmb.logSources = [legacyLog]
        SettingsStore.save(sAmb, defaultsAmb)

        let ciAmb = FakeCI(stuck: [])
        let storeAmb = DashboardStore(
            commandRunner: ciAmb, defaults: defaultsAmb, notifier: SilentNotifier(),
            ghFinder: { $0.isEmpty ? nil : $0 })
        await storeAmb.refresh()
        XCTAssertEqual(storeAmb.settings.disabledRunners, ["mac"], "Ambiguous entry must not be auto-migrated")
        XCTAssertEqual(storeAmb.ambiguousDisabledRunners["mac"], ["o/a", "o/b"])
        XCTAssertEqual(storeAmb.ambiguousLogSources[legacyLog.id], ["o/a", "o/b"])
        XCTAssertFalse(storeAmb.isDisabled(repo: "o/a", name: "mac"))
        XCTAssertFalse(storeAmb.isDisabled(repo: "o/b", name: "mac"))

        // Explicit mapping resolves ambiguity for only the chosen repo.
        storeAmb.assignDisabledRunner("mac", toRepo: "o/a")
        storeAmb.assignLogSource(legacyLog.id, toRepo: "o/a")
        XCTAssertTrue(storeAmb.isDisabled(repo: "o/a", name: "mac"))
        XCTAssertFalse(storeAmb.isDisabled(repo: "o/b", name: "mac"))
        XCTAssertEqual(storeAmb.settings.logSources.first?.normalizedRepo, "o/a")
    }

    // MARK: Finding 5 — Replacing a log source during permission check must not attribute opening to obsolete source

    @MainActor
    func testReplacingLogSourceDuringAuthorizationReevaluatesAndDeliversRecoveryOnce() async throws {
        let defaults = try freshDefaults("f5")
        let sourceA = source("mac", host: "h", path: "/var/log/a.log")
        var sourceB = sourceA
        sourceB.path = "/var/log/b.log"

        var settings = AppSettings()
        settings.logSources = [sourceA]
        settings.hosts = []
        SettingsStore.save(settings, defaults)

        let logByPath = PathMappedLogRunner(["/var/log/a.log": "cleanup failed\n", "/var/log/b.log": "cleanup failed\n"])
        let notifier = SilentNotifier()
        let store = DashboardStore(commandRunner: logByPath, defaults: defaults, notifier: notifier)

        // Replace source A with B mid-authorization inside notifier.post.
        var swapped = false
        notifier.whileAsked = {
            guard !swapped else { return }
            swapped = true
            store.settings.logSources[0].path = sourceB.path
        }

        await store.refresh()
        while store.isRefreshing { try await Task.sleep(for: .milliseconds(5)) }

        // Opening must have been rejected for obsolete sourceA and delivered attributed to sourceB.
        XCTAssertEqual(sent(notifier), ["hold:mac opened"])
        guard case .source(let openedSource)? = notifier.posted.first?.alert.scope else {
            return XCTFail("Expected hold opening to carry a log source scope")
        }
        XCTAssertTrue(openedSource.readsLike(sourceB), "Opening must be attributed to replacement source B")

        // Now source B clears -> recovery must be delivered exactly once.
        logByPath.set("/var/log/b.log", "cleanup succeeded\n")
        await store.refresh()
        XCTAssertEqual(sent(notifier), ["hold:mac opened", "hold:mac cleared"])
    }

    // MARK: Finding 6 — Disabling hourly discovery stops active scan and discards cancelled results

    @MainActor
    func testDisablingHourlyDiscoveryStopsSchedulingDiscardsResultsAndKeepsManualDiscoveryWorking() async throws {
        let defaults = try freshDefaults("f6")
        var settings = AppSettings()
        settings.ghPath = "/usr/bin/true"
        settings.hourlyDiscovery = true
        settings.hosts = []
        SettingsStore.save(settings, defaults)

        let repos = (1...12).map { "o/r\($0)" }
        let runner = GatedDiscoveryRunner(repos: repos)
        let store = DashboardStore(
            commandRunner: runner, defaults: defaults, notifier: SilentNotifier(),
            ghFinder: { $0.isEmpty ? nil : $0 })

        // Start automatic hourly discovery; wait until wave 1 (6 repos) is in flight.
        let autoTask = Task { await store.discover(automatic: true) }
        let deadline = Date().addingTimeInterval(5)
        while runner.checkedRepos.count < 6 {
            guard Date() < deadline else {
                runner.openGate()
                await autoTask.value
                return XCTFail("First discovery wave never started")
            }
            try await Task.sleep(for: .milliseconds(5))
        }

        // Disable hourly discovery while wave 1 is gated, then release the gate.
        store.settings.hourlyDiscovery = false
        runner.openGate()
        await autoTask.value

        XCTAssertEqual(runner.checkedRepos.count, 6, "No further repos beyond the gated wave may start")
        XCTAssertTrue(store.discovered.isEmpty, "Cancelled automatic scan results must be discarded")
        XCTAssertNil(store.lastDiscovery, "Cancelled automatic scan must not publish lastDiscovery")
        XCTAssertNil(store.discoveryError)

        // Manual discovery must still work independently afterward.
        await store.discover()
        XCTAssertEqual(store.discovered.count, 12)
        XCTAssertNotNil(store.lastDiscovery)
    }

    // MARK: Finding 7 — Staging gh path edits & minimal gh subprocess environment

    @MainActor
    func testGHPathDraftStagesEditsUntilSaveAndOmitUnrelatedEnvVars() async throws {
        let executablePaths: Set<String> = ["/opt/homebrew/bin/gh", "/tmp/intermediate", "/tmp/chosen-gh"]
        let isExec: @Sendable (String) -> Bool = { executablePaths.contains($0) }

        var draft = GHPathDraft(saved: "")
        XCTAssertEqual(draft.effectiveExecutable(isExecutable: isExec), "/opt/homebrew/bin/gh")

        let defaults = try freshDefaults("f7")
        var settings = AppSettings()
        settings.hosts = []
        SettingsStore.save(settings, defaults)
        let runner = RecordingRunner { _ in #"{"resources":{"core":{"limit":5000,"remaining":4999,"reset":0}}}"# }
        let store = DashboardStore(
            commandRunner: runner, defaults: defaults, notifier: SilentNotifier(),
            ghFinder: { GHLocator.find(custom: $0, isExecutable: isExec) })

        // Typing an intermediate executable path into the draft must NOT change saved settings or invoke it.
        draft.draft = "/tmp/intermediate"
        XCTAssertTrue(draft.isChanged)
        XCTAssertEqual(draft.effectiveExecutable(isExecutable: isExec), "/opt/homebrew/bin/gh")
        XCTAssertTrue(runner.calls.isEmpty, "Typing into the draft must not launch any executable")

        // Typing a non-executable path blocks Save.
        draft.draft = "/tmp/not-executable"
        XCTAssertNotNil(draft.saveProblem(isExecutable: isExec))
        XCTAssertNil(draft.commit(isExecutable: isExec))

        // Explicitly saving the chosen executable activates ONLY that path.
        draft.draft = "/tmp/chosen-gh"
        XCTAssertNil(draft.saveProblem(isExecutable: isExec))
        let committed = try XCTUnwrap(draft.commit(isExecutable: isExec))
        XCTAssertEqual(committed, "/tmp/chosen-gh")
        store.settings.ghPath = committed
        while store.isRefreshing { try await Task.sleep(for: .milliseconds(5)) }
        await store.refresh()
        XCTAssertFalse(runner.calls.isEmpty)
        XCTAssertTrue(runner.calls.allSatisfy { $0.executable == "/tmp/chosen-gh" },
                      "Only the saved executable path may run")

        // Minimal environment for gh preserves supported auth/config/proxy vars and omits unrelated secrets.
        let env = ProcessRunner.environment(
            for: "/tmp/chosen-gh",
            inherited: [
                "HOME": "/Users/che",
                "GH_TOKEN": "ghp_test",
                "GH_HOST": "ghe.example.com",
                "GH_CONFIG_DIR": "/Users/che/.config/gh",
                "XDG_CONFIG_HOME": "/Users/che/.config",
                "HTTPS_PROXY": "https://proxy.example:8443",
                "AWS_SECRET_ACCESS_KEY": "aws-secret",
                "OPENAI_API_KEY": "sk-secret",
                "UNRELATED_SECRET": "top-secret",
            ])
        XCTAssertEqual(env["HOME"], "/Users/che")
        XCTAssertEqual(env["GH_TOKEN"], "ghp_test")
        XCTAssertEqual(env["GH_HOST"], "ghe.example.com")
        XCTAssertEqual(env["GH_CONFIG_DIR"], "/Users/che/.config/gh")
        XCTAssertEqual(env["XDG_CONFIG_HOME"], "/Users/che/.config")
        XCTAssertEqual(env["HTTPS_PROXY"], "https://proxy.example:8443")
        XCTAssertEqual(env["GH_PROMPT_DISABLED"], "1")
        XCTAssertNil(env["AWS_SECRET_ACCESS_KEY"])
        XCTAssertNil(env["OPENAI_API_KEY"])
        XCTAssertNil(env["UNRELATED_SECRET"])
    }

    // MARK: Finding 8 — Bounded regex matching, sticky-hold retention on over-budget, and recovery on pattern edit

    func testOverBudgetPatternPreservesHoldAndCorrectedPatternRecoversImmediately() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let badPattern = "(a+)+b"
        let goodPattern = "cleanup failed"

        // Stub matcher simulates exceeding work budget for the bad pattern and normal matching for corrected pattern.
        let stub = StubPatternMatcher(overBudgetPattern: badPattern)
        let runner = RecordingRunner { _ in "cleanup succeeded\n" }
        let badSource = source("mac-\(UUID().uuidString)", host: "h", hold: badPattern, clear: "cleanup succeeded")
        let goodSource = source(badSource.runnerName, host: "h", hold: goodPattern, clear: "cleanup succeeded")

        // Over-budget evaluation must return unknown (`holding == nil`) with an error note, retaining prior hold.
        let overBudgetStatus = await LogReader.read(badSource, runner: runner, matcher: stub)
        XCTAssertNil(overBudgetStatus.holding)
        XCTAssertEqual(overBudgetStatus.error, "log pattern matching exceeded its work budget")

        let sticky = StatusRules.stickyHolds(
            [badSource.runnerKey: overBudgetStatus], configured: [badSource.runnerKey],
            previous: [badSource.runnerKey: now.addingTimeInterval(-120)], now: now)
        XCTAssertEqual(sticky.holds[badSource.runnerKey], now.addingTimeInterval(-120),
                       "Over-budget read must never clear an existing confirmed hold")
        XCTAssertEqual(sticky.logs[badSource.runnerKey]?.holding, true)

        // Slot key distinguishes pattern edits, so a still-running read for badSource never blocks goodSource.
        XCTAssertNotEqual(LogReader.inFlightKey(badSource), LogReader.inFlightKey(goodSource))
        XCTAssertTrue(LogReader.inFlight.insert(LogReader.inFlightKey(badSource)))
        defer { LogReader.inFlight.remove(LogReader.inFlightKey(badSource)) }

        let recovered = await LogReader.readWithDeadline(goodSource, runner: runner, matcher: stub)
        XCTAssertEqual(recovered.holding, false, "Corrected pattern must recover immediately without waiting on old slot")
        XCTAssertNil(recovered.error)

        // Real BoundedRegexMatcher aborts catastrophic backtracking promptly within budget.
        let pathologicalLine = String(repeating: "a", count: 35) + "c"
        let start = Date()
        let realEval = StatusRules.evaluateHolding(
            lines: [pathologicalLine], holdPattern: "(a+)+b", clearPattern: "never", budget: 0.05)
        XCTAssertEqual(realEval, .overBudget)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
    }

    // MARK: Finding 9 — Snapshot export is one-shot, exclusive-create by default, and reports errors visibly

    @MainActor
    func testSnapshotExportIsOneShotExclusiveByDefaultAndReportsErrors() async throws {
        let dir = try tempDir()
        let defaults = try freshDefaults("f9")
        let store = DashboardStore(commandRunner: RecordingRunner { _ in nil }, defaults: defaults)
        await store.refresh() // refreshAttempts == 1

        // 1) Existing file survives when --snapshot-overwrite is NOT passed, and produces a visible error.
        let existing = dir.appendingPathComponent("existing.png")
        let originalBytes = Data("original-content".utf8)
        try originalBytes.write(to: existing)

        let exporter1 = SnapshotExporter()
        var reportedErrors: [String] = []
        let existingOutcome = await exporter1.runIfRequested(
            store: store,
            arguments: ["CI Dashboard", "--snapshot-to", existing.path],
            settleDelay: .zero,
            capture: { Data("new-png-bytes".utf8) },
            reportError: { reportedErrors.append($0) })
        XCTAssertEqual(existingOutcome, .failure(.alreadyExists(existing.path)))
        XCTAssertEqual(try Data(contentsOf: existing), originalBytes, "Existing file must survive")
        XCTAssertEqual(reportedErrors.count, 1)
        XCTAssertNotNil(store.snapshotError)

        // Explicit --snapshot-overwrite replaces the file when requested.
        let exporterOverwrite = SnapshotExporter()
        let overwriteOutcome = await exporterOverwrite.runIfRequested(
            store: store,
            arguments: ["CI Dashboard", "--snapshot-to", existing.path, "--snapshot-overwrite"],
            settleDelay: .zero,
            capture: { Data("replaced-bytes".utf8) },
            reportError: { _ in })
        XCTAssertEqual(overwriteOutcome, .success(existing.path))
        XCTAssertEqual(try Data(contentsOf: existing), Data("replaced-bytes".utf8))
        XCTAssertNil(store.snapshotError)

        // 2) New destination is created exactly once across repeated window task starts.
        let fresh = dir.appendingPathComponent("fresh.png")
        let exporter2 = SnapshotExporter()
        var captures = 0
        let first = await exporter2.runIfRequested(
            store: store,
            arguments: ["CI Dashboard", "--snapshot-to", fresh.path],
            settleDelay: .zero,
            capture: { captures += 1; return Data("shot-\(captures)".utf8) },
            reportError: { _ in })
        let second = await exporter2.runIfRequested(
            store: store,
            arguments: ["CI Dashboard", "--snapshot-to", fresh.path],
            settleDelay: .zero,
            capture: { captures += 1; return Data("shot-\(captures)".utf8) },
            reportError: { _ in })
        XCTAssertEqual(first, .success(fresh.path))
        XCTAssertEqual(second, .success(fresh.path))
        XCTAssertEqual(captures, 1, "Export must be one-shot per launch")
        XCTAssertEqual(try Data(contentsOf: fresh), Data("shot-1".utf8))

        // 3) Failed write (missing parent directory) reports a visible error.
        let unwritable = dir.appendingPathComponent("no-such-dir/out.png")
        let exporter3 = SnapshotExporter()
        var writeErrors: [String] = []
        let failed = await exporter3.runIfRequested(
            store: store,
            arguments: ["CI Dashboard", "--snapshot-to", unwritable.path],
            settleDelay: .zero,
            capture: { Data("png".utf8) },
            reportError: { writeErrors.append($0) })
        if case .failure(.writeFailed(let path, _))? = failed {
            XCTAssertEqual(path, unwritable.path)
        } else {
            XCTFail("Expected writeFailed error, got \(String(describing: failed))")
        }
        XCTAssertEqual(writeErrors.count, 1)
        XCTAssertNotNil(store.snapshotError)
    }

    // MARK: Finding 10 — Job/run links hand off only HTTPS URLs on approved GitHub hosts

    func testJobLinksOnlyHandOffApprovedHTTPSGitHubHosts() {
        var opened: [URL] = []
        let stubOpener: (URL) -> Bool = { url in opened.append(url); return true }

        let defaultHosts = GitHubLink.allowedHosts(environment: [:])
        XCTAssertEqual(defaultHosts, ["github.com"])

        // Approved github.com HTTPS link opens.
        XCTAssertTrue(openURL("https://github.com/Che1195/ci-dashboard/actions/runs/42",
                              allowedHosts: defaultHosts, opener: stubOpener))
        // Unrelated host, lookalike hosts, userinfo, and non-HTTPS schemes are rejected.
        for rejected in [
            "http://github.com/Che1195/ci-dashboard/actions/runs/42",
            "https://evil.example/Che1195/ci-dashboard/actions/runs/42",
            "https://github.com.evil.example/Che1195/ci-dashboard/actions/runs/42",
            "https://evil-github.com/Che1195/ci-dashboard/actions/runs/42",
            "https://user:pass@github.com/Che1195/ci-dashboard/actions/runs/42",
            "https://ghe.corp.example/o/r/actions/runs/1",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "ssh://github.com/o/r",
            nil,
        ] {
            XCTAssertFalse(openURL(rejected, allowedHosts: defaultHosts, opener: stubOpener),
                           "Must reject \(String(describing: rejected))")
        }
        XCTAssertEqual(opened.map(\.absoluteString), ["https://github.com/Che1195/ci-dashboard/actions/runs/42"])

        // Enterprise host bound via GH_HOST is allowed when configured.
        let enterpriseHosts = GitHubLink.allowedHosts(environment: ["GH_HOST": "ghe.corp.example"])
        XCTAssertTrue(openURL("https://ghe.corp.example/o/r/actions/runs/9",
                              allowedHosts: enterpriseHosts, opener: stubOpener))
        XCTAssertFalse(openURL("http://ghe.corp.example/o/r/actions/runs/9",
                               allowedHosts: enterpriseHosts, opener: stubOpener))
        XCTAssertEqual(opened.count, 2)
    }
}

// MARK: - Test Doubles

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ start: Date) { self.current = start }
    var now: Date { lock.withLock { current } }
    func set(_ date: Date) { lock.withLock { current = date } }
    func advance(by seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

private final class GatedGitHubRunner: CommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var githubOpen = false
    private var logBody: String

    init(logBody: String) { self.logBody = logBody }
    func openGitHub() { lock.withLock { githubOpen = true } }
    func closeGitHub() { lock.withLock { githubOpen = false } }
    func setLog(_ body: String) { lock.withLock { logBody = body } }

    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) async throws -> CommandResult {
        if executable == "/usr/bin/ssh" {
            let body = lock.withLock { logBody }
            return CommandResult(status: 0, stdout: Data(body.utf8), stderr: Data(), timedOut: false)
        }
        while !lock.withLock({ githubOpen }) {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(5))
        }
        let path = arguments.last ?? ""
        if path == "rate_limit" {
            return CommandResult(status: 0, stdout: Data(#"{"resources":{"core":{"limit":5000,"remaining":4999,"reset":0}}}"#.utf8),
                                 stderr: Data(), timedOut: false)
        }
        if path.contains("/actions/runners") {
            return CommandResult(status: 0, stdout: Data(#"{"total_count":1,"runners":[{"id":1,"name":"mac","os":"macOS","status":"online","busy":false,"labels":[{"name":"self-hosted"},{"name":"macos"}]}]}"#.utf8),
                                 stderr: Data(), timedOut: false)
        }
        return CommandResult(status: 0, stdout: Data(#"{"workflow_runs":[]}"#.utf8), stderr: Data(), timedOut: false)
    }
}

private final class BudgetAwareRunner: CommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int
    private var reset: Int
    private var logBody: String
    private var throttleRetryAfter: Int?
    private var _ghCalls = 0
    private var _sshCalls = 0

    init(remaining: Int, reset: Int, logBody: String) {
        self.remaining = remaining
        self.reset = reset
        self.logBody = logBody
    }

    var ghCallCount: Int { lock.withLock { _ghCalls } }
    var sshCallCount: Int { lock.withLock { _sshCalls } }
    func setLog(_ body: String) { lock.withLock { logBody = body } }
    func setRate(remaining: Int, reset: Int) { lock.withLock { self.remaining = remaining; self.reset = reset } }
    func setThrottle(retryAfter: Int) { lock.withLock { throttleRetryAfter = retryAfter } }
    func clearThrottle() { lock.withLock { throttleRetryAfter = nil } }

    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) async throws -> CommandResult {
        if executable == "/usr/bin/ssh" {
            let body: String = lock.withLock { _sshCalls += 1; return logBody }
            return CommandResult(status: 0, stdout: Data(body.utf8), stderr: Data(), timedOut: false)
        }
        let (rem, rst, retry): (Int, Int, Int?) = lock.withLock {
            _ghCalls += 1
            return (remaining, reset, throttleRetryAfter)
        }
        if let retry {
            let err = "gh: You have exceeded a secondary rate limit (HTTP 429)\nRetry-After: \(retry)\n"
            return CommandResult(status: 1, stdout: Data(), stderr: Data(err.utf8), timedOut: false)
        }
        let path = arguments.last ?? ""
        if path == "rate_limit" {
            let body = #"{"resources":{"core":{"limit":5000,"remaining":\#(rem),"reset":\#(rst)}}}"#
            return CommandResult(status: 0, stdout: Data(body.utf8), stderr: Data(), timedOut: false)
        }
        if path.hasPrefix("user/repos") {
            return CommandResult(status: 0, stdout: Data(#"[{"full_name":"o/a","archived":false}]"#.utf8),
                                 stderr: Data(), timedOut: false)
        }
        if path.contains("/actions/runners") {
            return CommandResult(status: 0, stdout: Data(#"{"total_count":1,"runners":[{"id":1,"name":"mac","os":"macOS","status":"online","busy":false,"labels":[{"name":"self-hosted"}]}]}"#.utf8),
                                 stderr: Data(), timedOut: false)
        }
        return CommandResult(status: 0, stdout: Data(#"{"workflow_runs":[]}"#.utf8), stderr: Data(), timedOut: false)
    }
}

private final class PathMappedLogRunner: CommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [String: String]

    init(_ bodies: [String: String]) { self.bodies = bodies }
    func set(_ path: String, _ body: String) { lock.withLock { bodies[path] = body } }

    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) async throws -> CommandResult {
        guard executable == "/usr/bin/ssh" else {
            return CommandResult(status: 1, stdout: Data(), stderr: Data("HTTP 502".utf8), timedOut: false)
        }
        let remoteCmd = arguments.last ?? ""
        let body: String = lock.withLock {
            for (path, text) in bodies where remoteCmd.contains(path) { return text }
            return ""
        }
        return CommandResult(status: 0, stdout: Data(body.utf8), stderr: Data(), timedOut: false)
    }
}

private final class GatedDiscoveryRunner: CommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private let repos: [String]
    private var gateOpen = false
    private var _checked: [String] = []

    init(repos: [String]) { self.repos = repos }
    var checkedRepos: [String] { lock.withLock { _checked } }
    func openGate() { lock.withLock { gateOpen = true } }

    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) async throws -> CommandResult {
        try Task.checkCancellation()
        let path = arguments.last ?? ""
        if path.hasPrefix("user/repos") {
            let items = repos.map { #"{"full_name":"\#($0)","archived":false}"# }.joined(separator: ",")
            return CommandResult(status: 0, stdout: Data("[\(items)]".utf8), stderr: Data(), timedOut: false)
        }
        if path.contains("/actions/runners") {
            let parts = path.split(separator: "/")
            if parts.count >= 3 {
                let repo = "\(parts[1])/\(parts[2])"
                lock.withLock { _checked.append(repo) }
            }
            while !lock.withLock({ gateOpen }) {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(5))
            }
            try Task.checkCancellation()
            return CommandResult(status: 0, stdout: Data(#"{"total_count":1,"runners":[]}"#.utf8),
                                 stderr: Data(), timedOut: false)
        }
        return CommandResult(status: 0, stdout: Data(#"{}"#.utf8), stderr: Data(), timedOut: false)
    }
}

private struct StubPatternMatcher: PatternMatching {
    let overBudgetPattern: String
    private let inner = BoundedRegexMatcher()

    func matches(_ regex: NSRegularExpression, in line: String, deadline: Date) -> MatchOutcome {
        if regex.pattern == overBudgetPattern { return .overBudget }
        return inner.matches(regex, in: line, deadline: deadline)
    }
}
