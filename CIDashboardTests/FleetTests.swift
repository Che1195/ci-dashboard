import XCTest
@testable import CI_Dashboard

final class FleetTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: Remote telemetry parsing

    /// Real output shape from an M5 Ultra (trimmed vm_stat).
    static let ultraOutput = """
    cores=36
    memsize=103079215104
    memfree=88
    load={ 3.22 4.92 7.83 }
    therm=com.apple.system.thermalpressurelevel 0
    disk=/dev/disk3s1s1 3907000000 1980000000 1660000000 55% 453k 4.3G 0% /
    Mach Virtual Memory Statistics: (page size of 16384 bytes)
    Pages free:                              123456.
    Pages active:                            400000.
    Pages wired down:                        200000.
    Pages purgeable:                          10000.
    "Translation faults":                  99999999.
    Anonymous pages:                         500000.
    Pages occupied by compressor:             50000.
    File-backed pages:                       300000.
    cpu=36.4
    tdie=35.8,36.8,56
    """

    func testParsesFullRemoteOutput() throws {
        let t = try XCTUnwrap(TelemetryParser.parseRemote(Self.ultraOutput, at: now))
        XCTAssertEqual(t.cores, 36)
        XCTAssertEqual(t.memTotalBytes, 103_079_215_104)
        XCTAssertEqual(t.memFreePercent, 88)
        XCTAssertEqual(t.load1, 3.22)
        XCTAssertEqual(t.thermal, .nominal)
        XCTAssertEqual(t.diskFreeBytes, 1_660_000_000 * 1024)
        XCTAssertEqual(t.diskTotalBytes, 3_907_000_000 * 1024)
        XCTAssertEqual(t.cpuPercent, 36.4)
        XCTAssertEqual(t.dieAvgC, 35.8)
        XCTAssertEqual(t.diePeakC, 36.8)
        XCTAssertEqual(t.dieSensorCount, 56)
        // (anonymous − purgeable + wired + compressor) × page size
        XCTAssertEqual(t.memUsedBytes, (500_000 - 10_000 + 200_000 + 50_000) * 16384)
        XCTAssertEqual(t.at, now)
    }

    func testMissingSensorsStillReportTheRest() throws {
        // No developer tools: no python, so no cpu= or tdie= lines.
        let text = Self.ultraOutput.split(separator: "\n").filter { !$0.hasPrefix("cpu=") && !$0.hasPrefix("tdie=") }
            .joined(separator: "\n")
        let t = try XCTUnwrap(TelemetryParser.parseRemote(text, at: now))
        XCTAssertNil(t.cpuPercent)
        XCTAssertNil(t.dieAvgC)
        XCTAssertNil(t.diePeakC)
        XCTAssertEqual(t.thermal, .nominal)
        XCTAssertEqual(t.cores, 36)
    }

    func testMalformedValuesAreIgnored() throws {
        let text = """
        cores=abc
        memsize=-5
        memfree=140
        load=
        therm=com.apple.system.thermalpressurelevel 9x
        disk=/dev/disk3 12
        cpu=250
        tdie=900,950,3
        disk=garbage
        """
        XCTAssertNil(TelemetryParser.parseRemote(text, at: now), "nothing believable was in it")
        XCTAssertNil(TelemetryParser.parseRemote("", at: now))
        XCTAssertNil(TelemetryParser.parseRemote("zsh: command not found: sysctl\n", at: now))
        let partial = try XCTUnwrap(TelemetryParser.parseRemote("cores=10\ntdie=nan,nan,0\ncpu=NaN\n", at: now))
        XCTAssertEqual(partial.cores, 10)
        XCTAssertNil(partial.dieAvgC)
        XCTAssertNil(partial.cpuPercent)
    }

    func testThermalPressureLevels() {
        XCTAssertEqual(ThermalLevel(pressureLevel: 0), .nominal)
        XCTAssertEqual(ThermalLevel(pressureLevel: 1), .fair)
        XCTAssertEqual(ThermalLevel(pressureLevel: 2), .serious)
        XCTAssertEqual(ThermalLevel(pressureLevel: 3), .critical)
        XCTAssertNil(ThermalLevel(pressureLevel: 4))
        XCTAssertNil(ThermalLevel(pressureLevel: -1))
        XCTAssertEqual(ThermalLevel(.serious), .serious)
        XCTAssertTrue(ThermalLevel.critical > .serious && ThermalLevel.fair > .nominal)
    }

    func testDieSummaryAndCPUPercent() throws {
        let s = try XCTUnwrap(TelemetryParser.dieSummary([30, 40, 0, 200, .nan, 50]))
        XCTAssertEqual(s.avg, 40)
        XCTAssertEqual(s.peak, 50)
        XCTAssertEqual(s.count, 3)
        XCTAssertNil(TelemetryParser.dieSummary([]))
        XCTAssertNil(TelemetryParser.dieSummary([-1, 130]))
        // user, system, idle, nice: 30 busy of 100.
        XCTAssertEqual(TelemetryParser.cpuPercent([100, 50, 1000, 0], [120, 60, 1070, 0]), 30)
        XCTAssertNil(TelemetryParser.cpuPercent([1, 1, 1, 1], [1, 1, 1, 1]))
        XCTAssertNil(TelemetryParser.cpuPercent([1, 2], [3, 4]))
    }

    // MARK: Local telemetry (this Mac, native)

    func testLocalTelemetryReadsThisMac() async {
        let t = await LocalTelemetry.read()
        XCTAssertGreaterThan(t.cores ?? 0, 0)
        XCTAssertGreaterThan(t.memTotalBytes ?? 0, 0)
        XCTAssertNotNil(t.thermal)
        XCTAssertGreaterThan(t.diskFreeBytes ?? 0, 0)
        XCTAssertLessThanOrEqual(t.diskFreeBytes ?? 0, t.diskTotalBytes ?? 0)
        if let cpu = t.cpuPercent { XCTAssertTrue((0...100).contains(cpu)) }
        if let used = t.memUsedBytes { XCTAssertLessThanOrEqual(used, t.memTotalBytes ?? 0) }
        // Die sensors are optional (a VM has none), but any reading must be believable.
        if let peak = t.diePeakC, let avg = t.dieAvgC {
            XCTAssertTrue(TelemetryParser.validDie(peak) && avg <= peak)
        }
    }

    /// Reads the real fleet through the app's own code path. Runs only when asked:
    /// `TEST_RUNNER_LIVE_TELEMETRY=1 xcodebuild test … -only-testing:CIDashboardTests/FleetTests/testLiveFleetProbe`.
    func testLiveFleetProbe() async throws {
        guard ProcessInfo.processInfo.environment["LIVE_TELEMETRY"] == "1" else {
            throw XCTSkip("set TEST_RUNNER_LIVE_TELEMETRY=1 to read the real Macs")
        }
        let start = Date()
        let results = await TelemetryReader.readAll(HostConfig.defaults, runner: ProcessRunner())
        let elapsed = Date().timeIntervalSince(start)
        for host in HostConfig.defaults {
            switch results[host.id] {
            case .success(let t):
                print("LIVE \(host.name): cores=\(t.cores ?? -1) cpu=\(HostText.cpu(t)) load=\(t.load1 ?? -1) "
                      + "mem=\(HostText.memoryUsed(t)) of \(t.memTotalBytes.map(FleetRules.memoryGB) ?? "?") "
                      + "free=\(t.memFreePercent ?? -1)% disk=\(t.diskFreeBytes.map(FleetRules.bytes) ?? "?") "
                      + "thermal=\(t.thermal?.label ?? "?") die=\(t.dieAvgC ?? -1)/\(t.diePeakC ?? -1) "
                      + "sensors=\(t.dieSensorCount ?? 0) alerts=\(FleetRules.alerts(HostStatus(config: host, telemetry: t, error: nil, lastAttempt: t.at)).map(\.reason))")
            case .failure(let e): print("LIVE \(host.name): \(e.message)")
            case nil: print("LIVE \(host.name): no result")
            }
        }
        print(String(format: "LIVE all hosts in %.2fs", elapsed))
    }

    // MARK: SSH safety

    func testTelemetrySSHIsHardenedAndFixed() {
        let args = TelemetryReader.sshArguments(host: "ches-mac-mini.local")
        // No config file first, so a `Match exec` in ~/.ssh/config never runs.
        XCTAssertEqual(Array(args.prefix(2)), ["-F", "/dev/null"])
        for option in ["BatchMode=yes", "ConnectTimeout=3", "StrictHostKeyChecking=yes", "ClearAllForwardings=yes",
                       "PermitLocalCommand=no", "ForwardAgent=no", "ControlMaster=no"] {
            XCTAssertTrue(args.contains(option), option)
        }
        XCTAssertFalse(args.contains { $0.contains("StrictHostKeyChecking=no") })
        XCTAssertEqual(args[args.count - 3], "--")
        XCTAssertEqual(args[args.count - 2], "ches-mac-mini.local")
        XCTAssertEqual(args.last, TelemetryReader.remoteScript)
        // The embedded Python sits inside single quotes, so it must contain none.
        XCTAssertFalse(TelemetryReader.pythonProbe.contains("'"))
        // Read-only tools only, at absolute paths; never sudo or an install.
        for word in ["sudo", "brew", "pip", "rm ", "kill", "launchctl", "softwareupdate", "xcode-select --install"] {
            XCTAssertFalse(TelemetryReader.remoteScript.contains(word), word)
        }
        XCTAssertTrue(TelemetryReader.remoteScript.contains("/usr/bin/xcode-select -p >/dev/null 2>&1 && /usr/bin/python3"))
    }

    func testUnsafeHostsAreRefused() {
        for good in ["10.10.10.2", "ches-mac-mini.local", "che@studio", "fe80::1"] {
            XCTAssertTrue(TelemetryReader.isSafeHost(good), good)
        }
        for bad in ["", "-oProxyCommand=evil", "a b", "a;rm -rf", "$(id)", "a`b`", "host\nx", "é.local", "a|b"] {
            XCTAssertFalse(TelemetryReader.isSafeHost(bad), bad)
        }
        var host = HostConfig(name: "X", host: "-oProxyCommand=x", runnerPrefixes: [], diskFloorGB: 1, role: "")
        XCTAssertNotNil(host.saveProblem)
        host.host = "mini.local"
        XCTAssertNil(host.saveProblem)
    }

    func testRemoteReadNeverRunsWithAnUnsafeHost() async {
        let runner = RecordingRunner { _ in "cores=4\n" }
        let host = HostConfig(name: "X", host: "a;b", runnerPrefixes: [], diskFloorGB: 1, role: "")
        let result = await TelemetryReader.read(host, runner: runner)
        XCTAssertEqual(result, .failure(.invalidHost))
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testUnreachableAndTimedOutHosts() async {
        let refused = ScriptedRunner(CommandResult(status: 255, stdout: Data(),
                                                   stderr: Data("ssh: connect to host x port 22: No route to host\n".utf8),
                                                   timedOut: false))
        let host = HostConfig(name: "Mini", host: "mini.local", runnerPrefixes: [], diskFloorGB: 1, role: "")
        guard case .failure(.unreachable(let why)) = await TelemetryReader.read(host, runner: refused) else {
            return XCTFail("expected unreachable")
        }
        XCTAssertTrue(why.contains("No route to host"))
        let slow = ScriptedRunner(CommandResult(status: 0, stdout: Data(), stderr: Data(), timedOut: true))
        guard case .failure(.unreachable) = await TelemetryReader.read(host, runner: slow) else {
            return XCTFail("expected unreachable")
        }
        let ok = ScriptedRunner(CommandResult(status: 0, stdout: Data(Self.ultraOutput.utf8), stderr: Data(), timedOut: false))
        guard case .success(let t) = await TelemetryReader.read(host, runner: ok) else { return XCTFail("expected success") }
        XCTAssertEqual(t.cores, 36)
    }

    func testOneHangingMacDoesNotHoldUpTheOthers() async {
        let mini = HostConfig(name: "Mini", host: "mini.local", runnerPrefixes: [], diskFloorGB: 1, role: "")
        let start = Date()
        let results = await TelemetryReader.readAll([mini], runner: HangingRunner())
        XCTAssertLessThan(Date().timeIntervalSince(start), TelemetryReader.deadline + 2)
        XCTAssertEqual(results[mini.id], .failure(.unreachable("timed out")))
    }

    // MARK: Grouping runners by Mac

    func row(_ name: String, _ state: RunnerState = .idle, repo: String = "o/r") -> RunnerRow {
        RunnerRow(repo: repo, name: name, os: "macOS", labels: ["self-hosted", "macos"], state: state,
                  currentJob: nil, log: nil, lastSeen: nil)
    }

    func dashboard(_ rows: [RunnerRow]) -> Dashboard {
        var d = Dashboard()
        d.lanes = [Lane(repo: "o/r", key: "macos", runners: rows, queued: [])]
        return d
    }

    func testRunnersGoToTheLongestMatchingPrefix() {
        let hosts = HostConfig.defaults
        let d = dashboard([row("studio-ultra-vm-1"), row("studio-max-vm-2"), row("studio-ios-1"),
                           row("Mini-GHA-iOS"), row("mini-gha-web1"), row("linux-box"), row("studio-ultra-ios-1", .busy)])
        let g = FleetRules.group(d, hosts: hosts)
        let names = Dictionary(uniqueKeysWithValues: g.hosts.map { ($0.host.name, $0.runners.map(\.name)) })
        XCTAssertEqual(names["M5 Ultra"], ["studio-ultra-ios-1", "studio-ultra-vm-1"], "busy first, then by name")
        XCTAssertEqual(names["M5 Max"], ["studio-ios-1", "studio-max-vm-2"], "studio-ultra- beats studio-")
        XCTAssertEqual(names["Mac Mini"], ["Mini-GHA-iOS", "mini-gha-web1"], "case-insensitive")
        XCTAssertEqual(g.unassigned.map(\.name), ["linux-box"], "an unmatched runner never disappears")
        XCTAssertEqual(g.hosts.map(\.host.name), ["M5 Ultra", "M5 Max", "Mac Mini"], "settings order")
    }

    func testNoHostsPutsEveryRunnerInOther() {
        let d = dashboard([row("a"), row("b")])
        let g = FleetRules.group(d, hosts: [])
        XCTAssertTrue(g.hosts.isEmpty)
        XCTAssertEqual(g.unassigned.count, 2)
        // A blank prefix matches nothing.
        let blank = HostConfig(name: "B", host: "", runnerPrefixes: ["", "  "], diskFloorGB: 1, role: "")
        XCTAssertEqual(FleetRules.group(d, hosts: [blank]).unassigned.count, 2)
    }

    func testSameRunnerInTwoReposShowsOncePerRepo() {
        var d = dashboard([row("mini-1")])
        d.lanes.append(Lane(repo: "o/other", key: "macos", runners: [row("mini-1", repo: "o/other")], queued: []))
        d.lanes.append(Lane(repo: "o/r", key: "ios", runners: [row("mini-1")], queued: []))
        let g = FleetRules.group(d, hosts: HostConfig.defaults)
        XCTAssertEqual(g.hosts.first { $0.host.name == "Mac Mini" }?.runners.map(\.repo), ["o/other", "o/r"])
    }

    // MARK: Host alerts

    func status(_ host: HostConfig, _ t: HostTelemetry?, error: String? = nil) -> HostStatus {
        HostStatus(config: host, telemetry: t, error: error, lastAttempt: now)
    }

    var max: HostConfig { HostConfig.defaults[1] }

    func testLowDiskIsOrangeWithTheExactReason() {
        let s = status(max, HostTelemetry(at: now, diskFreeBytes: 101_400_000_000, thermal: .nominal))
        let alerts = FleetRules.alerts(s)
        XCTAssertEqual(alerts.map(\.level), [.orange])
        XCTAssertEqual(alerts.first?.reason, "M5 Max free disk 101 GB (under 120 GB CI floor)")
        XCTAssertTrue(FleetRules.isLowDisk(s))
        XCTAssertTrue(FleetRules.alerts(status(max, HostTelemetry(at: now, diskFreeBytes: 120_000_000_000))).isEmpty)
        var noFloor = max
        noFloor.diskFloorGB = 0
        XCTAssertTrue(FleetRules.alerts(status(noFloor, HostTelemetry(at: now, diskFreeBytes: 1))).isEmpty)
    }

    func testThermalAlerts() {
        func level(_ thermal: ThermalLevel?, peak: Double?) -> OverallLevel? {
            FleetRules.alerts(status(max, HostTelemetry(at: now, thermal: thermal, diePeakC: peak))).map(\.level).max()
        }
        XCTAssertNil(level(.nominal, peak: 60))
        XCTAssertNil(level(.fair, peak: 84.9))
        XCTAssertEqual(level(.serious, peak: 50), .orange)
        XCTAssertEqual(level(.nominal, peak: 85), .orange)
        XCTAssertEqual(level(.critical, peak: 50), .red)
        XCTAssertEqual(level(.serious, peak: 95), .red)
        XCTAssertEqual(level(nil, peak: 97), .red)
        // One thermal reason, the worst.
        XCTAssertEqual(FleetRules.alerts(status(max, HostTelemetry(at: now, thermal: .critical, diePeakC: 99))).count, 1)
    }

    func testUnreachableIsOrangeAndHidesStaleReadings() {
        let stale = HostTelemetry(at: now.addingTimeInterval(-600), diskFreeBytes: 1, thermal: .critical)
        let s = status(HostConfig.defaults[2], stale, error: TelemetryError.unreachable("No route to host").message)
        let alerts = FleetRules.alerts(s)
        XCTAssertEqual(alerts.map(\.level), [.orange])
        XCTAssertEqual(alerts.first?.reason, "Mac Mini unreachable over SSH (No route to host)")
        XCTAssertEqual(FleetRules.level(s), .orange)
        XCTAssertNil(FleetRules.level(status(max, nil)), "not read yet")
        XCTAssertEqual(FleetRules.level(status(max, HostTelemetry(at: now))), .green)
    }

    func testHostAlertsMergeIntoOverallWithoutLowering() {
        let low = status(max, HostTelemetry(at: now, diskFreeBytes: 90_000_000_000))
        let hot = status(HostConfig.defaults[0], HostTelemetry(at: now, thermal: .critical))
        let green = FleetRules.merge(OverallStatus(level: .green, reasons: []), hosts: [low])
        XCTAssertEqual(green.level, .orange)
        XCTAssertEqual(green.reasons, ["M5 Max free disk 90 GB (under 120 GB CI floor)"])
        let red = FleetRules.merge(OverallStatus(level: .red, reasons: ["x is holding"]), hosts: [low])
        XCTAssertEqual(red.level, .red)
        XCTAssertEqual(red.reasons.first, "x is holding")
        XCTAssertEqual(FleetRules.merge(OverallStatus(level: .blue, reasons: []), hosts: [hot]).level, .red)
        XCTAssertEqual(FleetRules.merge(OverallStatus(level: .blue, reasons: []), hosts: []).level, .blue)
    }

    @MainActor
    func testStoreOverallAndMenuBarIncludeHostAlerts() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "fleet-\(UUID().uuidString)"))
        let store = DashboardStore(commandRunner: RecordingRunner { _ in nil }, defaults: defaults)
        XCTAssertEqual(store.hostStatuses.map(\.config.name), ["M5 Ultra", "M5 Max", "Mac Mini"])
        let ids = store.hostStatuses.map(\.id)
        store.applyTelemetry([
            ids[0]: .success(HostTelemetry(at: now, cpuPercent: 20, thermal: .nominal, diePeakC: 40)),
            ids[1]: .success(HostTelemetry(at: now, diskFreeBytes: 91_000_000_000, thermal: .nominal)),
            ids[2]: .failure(.unreachable("timed out")),
        ], at: now)
        let overall = store.overall(at: now)
        XCTAssertEqual(overall.level, .orange)
        XCTAssertTrue(overall.reasons.contains("M5 Max free disk 91 GB (under 120 GB CI floor)"))
        XCTAssertTrue(overall.reasons.contains("Mac Mini unreachable over SSH (timed out)"))
        XCTAssertEqual(store.histories[ids[0]]?.samples.count, 1)
        // A failed read keeps the last good reading but marks the Mac unreachable.
        store.applyTelemetry([ids[0]: .failure(.unreachable("timed out"))], at: now.addingTimeInterval(30))
        XCTAssertNotNil(store.hostStatuses[0].telemetry)
        XCTAssertFalse(store.hostStatuses[0].isCurrent)
        // Removing a Mac in settings drops its status and history.
        store.settings.hosts.removeFirst()
        XCTAssertEqual(store.hostStatuses.count, 2)
        XCTAssertNil(store.histories[ids[0]])
    }

    func testMenuBarBadge() {
        XCTAssertNil(StatusIcon.badge(0))
        XCTAssertEqual(StatusIcon.badge(3), "3")
        XCTAssertEqual(StatusIcon.badge(150), "99+")
        let idle = StatusIcon.image(.green, refreshing: false, running: 0)
        let busy = StatusIcon.image(.blue, refreshing: false, running: 4)
        XCTAssertEqual(idle.size.width, 18)
        XCTAssertGreaterThan(busy.size.width, 18)
    }

    // MARK: History

    func testHistoryKeepsFifteenMinutes() {
        var h = MetricHistory()
        for i in 0..<200 {
            h.append(HostTelemetry(at: now.addingTimeInterval(Double(i) * 10), cpuPercent: Double(i), diePeakC: 40))
        }
        let last = now.addingTimeInterval(1990)
        XCTAssertTrue(h.samples.allSatisfy { last.timeIntervalSince($0.at) <= MetricHistory.window })
        XCTAssertEqual(h.samples.last?.cpu, 199)
        XCTAssertEqual(h.samples.count, 91)
        // Older or repeated readings add nothing.
        h.append(HostTelemetry(at: now, cpuPercent: 1))
        XCTAssertEqual(h.samples.count, 91)
        var dense = MetricHistory()
        for i in 0..<500 { dense.append(HostTelemetry(at: now.addingTimeInterval(Double(i)), cpuPercent: 1)) }
        XCTAssertEqual(dense.samples.count, MetricHistory.capacity)
    }

    // MARK: Recent runs

    static let recentJSON = """
    {"total_count":2,"workflow_runs":[
      {"id":1,"name":"CI","display_title":"Fix login","head_branch":"main","status":"completed","conclusion":"success",
       "event":"push","created_at":"2027-01-15T08:00:00Z","run_started_at":"2027-01-15T08:00:05Z",
       "updated_at":"2027-01-15T08:04:10Z","html_url":"https://github.com/o/r/actions/runs/1"},
      {"id":2,"name":"iOS","display_title":"Bump","head_branch":"dep","status":"completed","conclusion":"failure",
       "event":"pull_request","created_at":"2027-01-15T09:00:00Z","run_started_at":"2027-01-15T09:00:00Z",
       "updated_at":"2027-01-15T10:02:00Z","html_url":"https://github.com/o/r/actions/runs/2"},
      {"id":3,"name":"Odd","head_branch":null,"status":"completed","conclusion":null,
       "created_at":"2027-01-15T07:00:00Z"}
    ]}
    """

    func testRecentRunsParseAndSortNewestFirst() throws {
        let list = try GitHubClient.decoder.decode(APIRunList.self, from: Data(Self.recentJSON.utf8))
        XCTAssertEqual(list.workflow_runs.first?.conclusion, "success")
        let runs = FleetRules.recent([(repo: "o/r", runs: list.workflow_runs)])
        XCTAssertEqual(runs.map(\.id), [2, 1, 3])
        XCTAssertEqual(runs[0].conclusion, "failure")
        XCTAssertEqual(runs[0].duration, 3720)
        XCTAssertEqual(Format.duration(runs[0].duration ?? 0), "1h 02m")
        XCTAssertEqual(runs[1].duration, 245)
        XCTAssertEqual(Format.duration(runs[1].duration ?? 0), "4m 05s")
        XCTAssertEqual(runs[1].title, "Fix login")
        XCTAssertEqual(runs[2].conclusion, "unknown")
        XCTAssertNil(runs[2].duration)
        XCTAssertEqual(runs[2].branch, "")
    }

    func testRecentRunsMergeAcrossReposAndCap() {
        func run(_ id: Int, _ minutes: Double) -> APIRun {
            let created = now.addingTimeInterval(minutes * 60)
            var r = APIRun(id: id, name: "CI", display_title: "t", head_branch: "main", status: "completed",
                           event: "push", created_at: created, run_started_at: created, html_url: nil)
            r.conclusion = "success"
            r.updated_at = created.addingTimeInterval(60)
            return r
        }
        let a = (0..<8).map { run($0, Double($0)) }
        let b = (100..<108).map { run($0, Double($0 - 100) + 0.5) }
        let merged = FleetRules.recent([(repo: "o/a", runs: a), (repo: "o/b", runs: b)])
        XCTAssertEqual(merged.count, 10)
        XCTAssertEqual(merged.first?.id, 107)
        XCTAssertEqual(merged.first?.repo, "o/b")
        XCTAssertTrue(zip(merged, merged.dropFirst()).allSatisfy { $0.createdAt >= $1.createdAt })
        // An in-progress run that slipped into the list is left out; a negative duration shows as unknown.
        var live = run(9, 1)
        live = APIRun(id: 9, name: nil, display_title: nil, head_branch: nil, status: "in_progress", event: nil,
                      created_at: now, run_started_at: now, html_url: nil)
        XCTAssertNil(FleetRules.completed(live, repo: "o/a"))
        var backwards = run(10, -5)
        backwards.updated_at = now.addingTimeInterval(-10 * 60)   // before it started
        backwards.conclusion = "cancelled"
        XCTAssertNil(FleetRules.completed(backwards, repo: "o/a")?.duration)
    }

    func testRecentRunsPathIsAPlainGet() {
        let args = GitHubClient.arguments(for: "repos/o/r/actions/runs?per_page=10&status=completed")
        XCTAssertEqual(args, ["api", "repos/o/r/actions/runs?per_page=10&status=completed"])
    }

    func testStoreFetchesRecentRunsWithoutTouchingAlerts() async throws {
        let runner = RecordingRunner { args in
            let path = args.last ?? ""
            if path == "rate_limit" { return #"{"resources":{"core":{"limit":5000,"remaining":4999,"reset":0}}}"# }
            if path.contains("status=completed") { return FleetTests.recentJSON }
            if path.contains("/actions/runners") { return #"{"total_count":0,"runners":[]}"# }
            if path.contains("status=") { return #"{"workflow_runs":[]}"# }
            return nil
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "fleet-\(UUID().uuidString)"))
        var s = AppSettings()
        s.repos = ["o/r"]
        s.ghPath = "/bin/echo"   // any executable; the fake runner answers
        SettingsStore.save(s, defaults)
        let store = await DashboardStore(commandRunner: runner, defaults: defaults)
        await store.refresh()
        await store.recentRunsSettled()   // Recent runs load on their own, after the live refresh
        let recent = await store.recentRuns
        XCTAssertEqual(recent.map(\.id), [2, 1, 3])
        XCTAssertTrue(runner.calls.contains { $0.arguments == ["api", "repos/o/r/actions/runs?per_page=10&status=completed"] })
        let level = await store.overall(at: Date()).level
        XCTAssertEqual(level, .green, "a failed run in history is not a live problem")
    }

    // MARK: Settings migration

    func testOldSettingsGetDefaultHostsAndKeepEverythingElse() throws {
        // settings.v1 as saved before hosts existed.
        let old = """
        {"repos":["Che1195/trainer-track-v2"],"refreshSeconds":15,"ghPath":"/opt/homebrew/bin/gh",
         "logSources":[{"id":"6F0C2A43-5D1B-4C8E-9A71-0E5B1D2C3AFF","runnerName":"studio-max-vm-1","host":"",
           "path":"/tmp/r.log","holdPattern":"cleanup failed","clearPattern":"Listening for Jobs"}],
         "hourlyDiscovery":true,"disabledRunners":["mini-gha-web1"],"notify":false}
        """
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "fleet-\(UUID().uuidString)"))
        defaults.set(old, forKey: SettingsStore.settingsKey)
        let s = SettingsStore.load(defaults)
        XCTAssertEqual(s.repos, ["Che1195/trainer-track-v2"])
        XCTAssertEqual(s.refreshSeconds, 15)
        XCTAssertEqual(s.ghPath, "/opt/homebrew/bin/gh")
        XCTAssertEqual(s.logSources.map(\.runnerName), ["studio-max-vm-1"])
        XCTAssertEqual(s.logSources.first?.clearPattern, "Listening for Jobs")
        XCTAssertTrue(s.hourlyDiscovery)
        XCTAssertEqual(s.disabledRunners, ["mini-gha-web1"])
        XCTAssertFalse(s.notify)
        XCTAssertEqual(s.hosts, HostConfig.defaults)
        XCTAssertEqual(s.hosts.map(\.host), ["10.10.10.2", "", "ches-mac-mini.local"])
        XCTAssertEqual(s.hosts.map(\.diskFloorGB), [150, 120, 30])
        XCTAssertEqual(s.hosts[1].runnerPrefixes, ["studio-max-", "studio-"])
        XCTAssertEqual(s.hosts.map(\.role), ["Primary CI", "Workstation · Burst Web", "PR iOS Appliance"])

        // Edited hosts round-trip, and an empty list stays empty (not re-seeded).
        var edited = s
        edited.hosts[2].diskFloorGB = 40
        SettingsStore.save(edited, defaults)
        XCTAssertEqual(SettingsStore.load(defaults).hosts[2].diskFloorGB, 40)
        edited.hosts = []
        SettingsStore.save(edited, defaults)
        XCTAssertEqual(SettingsStore.load(defaults).hosts, [])
    }

    func testPartialHostEntriesDecode() throws {
        let json = #"{"hosts":[{"name":"Lab","host":"lab.local"}]}"#
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        XCTAssertEqual(s.hosts.count, 1)
        XCTAssertEqual(s.hosts[0].name, "Lab")
        XCTAssertEqual(s.hosts[0].runnerPrefixes, [])
        XCTAssertEqual(s.hosts[0].diskFloorGB, 0)
        let cleaned = HostConfig(name: " Lab ", host: " lab.local ", runnerPrefixes: [" lab- ", ""], diskFloorGB: 5,
                                 role: " CI ").cleaned()
        XCTAssertEqual(cleaned.runnerPrefixes, ["lab-"])
        XCTAssertEqual(cleaned.host, "lab.local")
    }

    // MARK: Formatting

    func testFormatting() {
        XCTAssertEqual(Format.duration(45), "45s")
        XCTAssertEqual(Format.duration(245), "4m 05s")
        XCTAssertEqual(FleetRules.bytes(91_400_000_000), "91.4 GB")
        XCTAssertEqual(FleetRules.bytes(150_000_000_000), "150 GB")
        XCTAssertEqual(FleetRules.bytes(1_660_000_000_000), "1.66 TB")
        XCTAssertEqual(FleetRules.memoryGB(103_079_215_104), "96 GB")
        XCTAssertEqual(FleetRules.relative(now.addingTimeInterval(-30), now: now), "just now")
        XCTAssertEqual(FleetRules.relative(now.addingTimeInterval(-300), now: now), "5m ago")
        XCTAssertEqual(FleetRules.relative(now.addingTimeInterval(-7200), now: now), "2h ago")
        XCTAssertEqual(HostText.role(HostConfig.defaults[0], HostTelemetry(at: now, cores: 36, memTotalBytes: 103_079_215_104)),
                       "Primary CI · 36 cores · 96 GB")
    }
}

/// Returns the same result for every command.
final class ScriptedRunner: CommandRunning {
    let result: CommandResult
    init(_ result: CommandResult) { self.result = result }
    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) async throws -> CommandResult { result }
}
