import AppKit
import SwiftUI
import XCTest
@testable import CI_Dashboard

/// Regression tests for the Pass-2 review fixes. Each fails on the code before the fix.
final class Pass2FixTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: 1 — no command from ssh_config runs on a poll, and known_hosts is never written

    func testTelemetrySSHDisablesConfigCommandsAndHostIPChecks() {
        let args = TelemetryReader.sshArguments(host: "mini.local")
        let options = Set(stride(from: 0, to: args.count - 1, by: 1).compactMap { i in
            args[i] == "-o" ? args[i + 1] : nil
        })
        for required in ["CheckHostIP=no", "KnownHostsCommand=none", "ProxyCommand=none", "LocalCommand=none",
                         "PermitLocalCommand=no", "UpdateHostKeys=no", "StrictHostKeyChecking=yes", "BatchMode=yes"] {
            XCTAssertTrue(options.contains(required), "missing -o \(required)")
        }
        XCTAssertEqual(Array(args.prefix(2)), ["-F", "/dev/null"], "no ssh config file is read at all")
        XCTAssertEqual(Array(args.suffix(4)), ["-T", "--", "mini.local", TelemetryReader.remoteScript])
    }

    // MARK: 2 — hosts sharing a target are read once, and this Mac never says "SSH"

    func testHostsSharingAnSSHTargetShareOneRead() async {
        let a = HostConfig(name: "A", host: "mini.local", runnerPrefixes: [], diskFloorGB: 1, role: "")
        let b = HostConfig(name: "B", host: " mini.local ", runnerPrefixes: [], diskFloorGB: 1, role: "")
        let runner = RecordingRunner { _ in "cores=4\n" }
        let results = await TelemetryReader.readAll([a, b], runner: runner)
        XCTAssertEqual(runner.calls.count, 1, "one ssh for one target")
        guard case .success(let ta) = results[a.id], case .success(let tb) = results[b.id] else {
            return XCTFail("both entries get the shared reading: \(results)")
        }
        XCTAssertEqual(ta.cores, 4)
        XCTAssertEqual(tb.cores, 4)
    }

    func testTwoEntriesForThisMacBothRead() async {
        let a = HostConfig(name: "Here", host: "", runnerPrefixes: [], diskFloorGB: 1, role: "")
        let b = HostConfig(name: "Also here", host: "  ", runnerPrefixes: [], diskFloorGB: 1, role: "")
        let results = await TelemetryReader.readAll([a, b], runner: RecordingRunner { _ in nil })
        for id in [a.id, b.id] {
            guard case .success = results[id] else { return XCTFail("\(id): \(String(describing: results[id]))") }
        }
    }

    func testThisMacStillBeingReadIsNotCalledUnreachableOverSSH() async {
        let here = HostConfig(name: "Here", host: "", runnerPrefixes: [], diskFloorGB: 1, role: "")
        let inFlight = InFlightSet()
        XCTAssertTrue(inFlight.insert(TelemetryReader.inFlightKey(here)))
        let results = await TelemetryReader.readAll([here], runner: RecordingRunner { _ in nil }, inFlight: inFlight)
        guard case .failure(let error) = results[here.id] else { return XCTFail("expected a refusal") }
        XCTAssertEqual(error, .localUnavailable("previous read still running"))
        XCTAssertFalse(error.message.contains("SSH"), error.message)
    }

    // MARK: 3 — a stalled Recent Runs fetch never holds up the live refresh

    @MainActor
    func testLiveRefreshCompletesWhileRecentRunsIsStalled() async throws {
        let runner = HistoryGateRunner()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "pass2-\(UUID().uuidString)"))
        var s = AppSettings()
        s.repos = ["o/r"]
        s.hosts = []
        s.ghPath = "/bin/echo"
        SettingsStore.save(s, defaults)
        let store = DashboardStore(commandRunner: runner, defaults: defaults)

        let done = expectation(description: "two live refreshes finish with history stalled")
        Task { @MainActor in
            await store.refresh()
            await store.refresh()
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(runner.historyCalls, 1, "a running history fetch for the same settings is not started again")
        XCTAssertTrue(store.recentRuns.isEmpty, "nothing shown until the fetch answers")

        runner.open()
        await store.recentRunsSettled()
        XCTAssertEqual(store.recentRuns.map(\.id), [2, 1, 3])
    }

    @MainActor
    func testChangedSettingsDropAStalledRecentRunsAnswer() async throws {
        let runner = HistoryGateRunner()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "pass2-\(UUID().uuidString)"))
        var s = AppSettings()
        s.repos = ["o/r"]
        s.hosts = []
        s.ghPath = "/bin/echo"
        SettingsStore.save(s, defaults)
        let store = DashboardStore(commandRunner: runner, defaults: defaults)
        await store.refresh()
        XCTAssertEqual(runner.historyCalls, 1)

        store.settings.repos = []      // the stalled fetch is for repos no longer watched
        runner.open()
        await store.refresh()
        await store.recentRunsSettled()
        XCTAssertTrue(store.recentRuns.isEmpty, "an answer for old settings is never shown")
    }

    // MARK: 4 — a reading from before an A→B→A target change, or a remove and re-add, is dropped

    @MainActor
    func testReadingFromBeforeATargetRoundTripIsDropped() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "pass2-\(UUID().uuidString)"))
        let store = DashboardStore(commandRunner: RecordingRunner { _ in nil }, defaults: defaults)
        let id = store.hostStatuses[1].id
        let original = store.settings.hosts[1].host
        let sampled = store.hostRevisions

        store.settings.hosts[1].host = "other-mac.local"
        store.settings.hosts[1].host = original      // same target as when the read started, but a new revision
        store.applyTelemetry([id: .success(HostTelemetry(at: now, cpuPercent: 99))], at: now, revisions: sampled)
        XCTAssertNil(store.hostStatuses[1].telemetry, "taken before the round trip")
        XCTAssertNil(store.histories[id])

        store.applyTelemetry([id: .success(HostTelemetry(at: now, cpuPercent: 10))], at: now,
                             revisions: store.hostRevisions)
        XCTAssertEqual(store.hostStatuses[1].telemetry?.cpuPercent, 10)
    }

    @MainActor
    func testReadingFromBeforeARemoveAndReAddIsDropped() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "pass2-\(UUID().uuidString)"))
        let store = DashboardStore(commandRunner: RecordingRunner { _ in nil }, defaults: defaults)
        let host = store.settings.hosts[1]
        let sampled = store.hostRevisions

        store.settings.hosts.remove(at: 1)
        store.settings.hosts.insert(host, at: 1)
        store.applyTelemetry([host.id: .success(HostTelemetry(at: now, cpuPercent: 99))], at: now, revisions: sampled)
        XCTAssertNil(store.hostStatuses[1].telemetry)
    }

    // MARK: 5 — Recent runs follow GitHub's created_at order

    func testRecentRunsSortByCreationNotFinish() throws {
        // Run 1 was created first but ran long and finished last; run 2 was created later and finished early.
        let json = """
        {"workflow_runs":[
          {"id":2,"name":"Quick","status":"completed","conclusion":"success","created_at":"2027-01-15T09:00:00Z",
           "run_started_at":"2027-01-15T09:00:00Z","updated_at":"2027-01-15T09:01:00Z"},
          {"id":1,"name":"Long","status":"completed","conclusion":"success","created_at":"2027-01-15T08:00:00Z",
           "run_started_at":"2027-01-15T08:00:00Z","updated_at":"2027-01-15T11:00:00Z"}
        ]}
        """
        let list = try GitHubClient.decoder.decode(APIRunList.self, from: Data(json.utf8))
        let runs = FleetRules.recent([(repo: "o/r", runs: list.workflow_runs)])
        XCTAssertEqual(runs.map(\.id), [2, 1])
    }

    // MARK: 8 — parseRemote rejects a non-finite load and a zero page size

    func testInfiniteOrNaNLoadIsNotAReading() {
        XCTAssertNil(TelemetryParser.parseRemote("load={ inf 1.0 2.0 }\n", at: now))
        XCTAssertNil(TelemetryParser.parseRemote("load={ nan 1.0 2.0 }\n", at: now))
        XCTAssertEqual(TelemetryParser.parseRemote("load={ 1.5 1.0 2.0 }\n", at: now)?.load1, 1.5)
    }

    func testZeroPageSizeKeepsTheDefault() {
        let vm = """
        Pages wired down: 100.
        Anonymous pages: 300.
        Pages occupied by compressor: 50.
        Pages purgeable: 10.
        """
        let zero = TelemetryParser.parseRemote("Mach Virtual Memory Statistics: (page size of 0 bytes)\n" + vm, at: now)
        let normal = TelemetryParser.parseRemote("Mach Virtual Memory Statistics: (page size of 16384 bytes)\n" + vm,
                                                 at: now)
        XCTAssertNotNil(normal?.memUsedBytes)
        XCTAssertGreaterThan(zero?.memUsedBytes ?? 0, 0)
        XCTAssertEqual(zero?.memUsedBytes, normal?.memUsedBytes)
    }

    // MARK: 9 — the Python probe checks its CF objects and frees the host port

    func testProbeGuardsCFObjectsAndFreesTheHostPort() {
        let probe = TelemetryReader.pythonProbe
        XCTAssertTrue(probe.contains("if k0 and k1 and v0 and v1:"))
        XCTAssertTrue(probe.contains("mach_port_deallocate"))
        XCTAssertFalse(probe.contains("'"), "the probe is wrapped in single quotes")
    }
}

// MARK: 6 — every popover strip is exactly one width

@MainActor
final class HostStripWidthTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func status(_ t: HostTelemetry?, error: String? = nil, host: String = "studio.local") -> HostStatus {
        let config = HostConfig(name: "Studio Ultra", host: host, runnerPrefixes: [], diskFloorGB: 150, role: "")
        return HostStatus(config: config, telemetry: t, error: error, lastAttempt: now)
    }

    private var states: [(String, HostStatus)] {
        let full = HostTelemetry(at: now, cores: 32, cpuPercent: 100, load1: 40, memTotalBytes: 512_000_000_000,
                                 memUsedBytes: 511_000_000_000, diskFreeBytes: 500_000_000_000,
                                 diskTotalBytes: 8_000_000_000_000, thermal: .nominal, dieAvgC: 58, diePeakC: 62)
        var disk = full
        disk.diskFreeBytes = 101_000_000_000
        var hot = full
        hot.diePeakC = 109
        var both = disk
        both.diePeakC = 109
        var critical = disk
        critical.thermal = .critical
        var noDie = full
        noDie.dieAvgC = nil
        noDie.diePeakC = nil
        return [("healthy", status(full)), ("disk only", status(disk)), ("thermal only", status(hot)),
                ("100% CPU + disk + °C", status(both)), ("100% CPU + disk + critical", status(critical)),
                ("no die temp", status(noDie)), ("unreachable", status(nil, error: "unreachable over SSH (x)")),
                ("this Mac, no reading", status(nil, error: "couldn't be read on this Mac (x)", host: ""))]
    }

    private func width(of view: some View) -> CGFloat {
        let host = NSHostingView(rootView: view.fixedSize())
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.width
    }

    /// The fixture must show what its names say: "healthy" with no pill and the temperature column, "disk only"
    /// with the disk pill next to the temperature column (the widest row of metrics plus a pill).
    func testFixtureStatesAreWhatTheirNamesSay() throws {
        let byName = Dictionary(uniqueKeysWithValues: states)
        let healthy = try XCTUnwrap(byName["healthy"]), disk = try XCTUnwrap(byName["disk only"])
        XCTAssertLessThan(try XCTUnwrap(healthy.telemetry?.diePeakC), FleetRules.thermalWarnC)
        XCTAssertTrue(HostText.warnings(healthy).isEmpty)
        XCTAssertTrue(HostText.warnings(healthy, compact: true).isEmpty)
        XCTAssertNil(HostText.thermalWarning(healthy))
        XCTAssertEqual(HostText.warnings(disk, compact: true).map(\.text), ["101 GB"])
        XCTAssertNil(HostText.thermalWarning(disk), "the temperature column shows beside the disk pill")
        XCTAssertNotNil(HostText.thermalWarning(try XCTUnwrap(byName["thermal only"])))
    }

    func testHostStripsFitInEveryState() {
        let room = PopoverView.stripWidth - 2 * HostStrip.padding
        for (name, s) in states {
            let natural = width(of: HostStrip(status: s).content)
            XCTAssertLessThanOrEqual(natural, room, "\(name) needs \(natural)pt of \(room)pt")
        }
    }

    func testHostStripsAreAllExactlyOneWidth() {
        let widths = states.map { width(of: HostStrip(status: $0.1, width: PopoverView.stripWidth)) }
        XCTAssertEqual(Set(widths), [PopoverView.stripWidth], "\(zip(states.map(\.0), widths).map { "\($0): \($1)" })")
    }

    func testCompactDiskPillDropsFreeButSaysItAloud() {
        var t = HostTelemetry(at: now, diskFreeBytes: 101_000_000_000)
        t.cpuPercent = 1
        let w = HostText.warnings(status(t), compact: true)
        XCTAssertEqual(w.map(\.text), ["101 GB"])
        XCTAssertEqual(w.map(\.spoken), ["Low disk: 101 GB free"])
        XCTAssertEqual(HostText.warnings(status(t)).map(\.text), ["101 GB free"])
    }
}

/// Answers `gh` like a quiet repo, but holds the Recent Runs request until `open()`; ssh fails at once.
final class HistoryGateRunner: CommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var _historyCalls = 0
    var historyCalls: Int { lock.withLock { _historyCalls } }
    func open() { lock.withLock { isOpen = true } }

    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) async throws -> CommandResult {
        func ok(_ body: String) -> CommandResult {
            CommandResult(status: 0, stdout: Data(body.utf8), stderr: Data(), timedOut: false)
        }
        let path = arguments.last ?? ""
        if path == "rate_limit" { return ok(#"{"resources":{"core":{"limit":5000,"remaining":4999,"reset":0}}}"#) }
        if path.contains("status=completed") {
            lock.withLock { _historyCalls += 1 }
            while !lock.withLock({ isOpen }) { try await Task.sleep(for: .milliseconds(5)) }
            return ok(FleetTests.recentJSON)
        }
        if path.contains("/actions/runners") { return ok(#"{"total_count":0,"runners":[]}"#) }
        if path.contains("status=") { return ok(#"{"workflow_runs":[]}"#) }
        return CommandResult(status: 1, stdout: Data(), stderr: Data("HTTP 502".utf8), timedOut: false)
    }
}
