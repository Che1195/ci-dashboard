import XCTest
@testable import CI_Dashboard

/// Regression tests for the Pass-1 review fixes: each fails on the code before the fix.
final class ReviewFixTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: H1 — checked arithmetic in remote parsing

    func testOverflowingValuesDropOnlyThatMetric() throws {
        let text = """
        cores=10
        disk=/dev/disk3s1s1 18446744073709551615 1 18446744073709551615 1% 1 1 0% /
        Mach Virtual Memory Statistics: (page size of 16384 bytes)
        Anonymous pages:                         18446744073709551615.
        Pages purgeable:                          0.
        Pages wired down:                        200000.
        Pages occupied by compressor:             50000.
        cpu=12.5
        """
        let t = try XCTUnwrap(TelemetryParser.parseRemote(text, at: now))
        XCTAssertEqual(t.cores, 10)
        XCTAssertEqual(t.cpuPercent, 12.5)
        XCTAssertNil(t.diskFreeBytes, "kilobytes × 1024 overflows")
        XCTAssertNil(t.diskTotalBytes)
        XCTAssertNil(t.memUsedBytes, "page sum × page size overflows")
    }

    func testMemoryUsedReportsOverflowAsNil() {
        XCTAssertEqual(HostTelemetry.memoryUsed(anonymous: 10, purgeable: 2, wired: 1, compressor: 1, pageSize: 4), 40)
        XCTAssertNil(HostTelemetry.memoryUsed(anonymous: .max, purgeable: 0, wired: 1, compressor: 0, pageSize: 1))
        XCTAssertNil(HostTelemetry.memoryUsed(anonymous: .max / 2, purgeable: 0, wired: 0, compressor: 0, pageSize: 16384))
        XCTAssertNil(HostTelemetry.kilobytes(.max))
        XCTAssertEqual(HostTelemetry.kilobytes(2), 2048)
    }

    // MARK: M8 — strict notifyutil parsing

    func testThermalPressureLineIsParsedStrictly() throws {
        XCTAssertEqual(ThermalLevel(notifyutilLine: "com.apple.system.thermalpressurelevel 2"), .serious)
        XCTAssertEqual(ThermalLevel(notifyutilLine: "com.apple.system.thermalpressurelevel 3"), .critical)
        XCTAssertNil(ThermalLevel(notifyutilLine: "com.apple.system.thermalpressurelevel 4"))
        XCTAssertNil(ThermalLevel(notifyutilLine: "notifyutil: error 1000000"))
        XCTAssertNil(ThermalLevel(notifyutilLine: "com.example.other 1"))
        XCTAssertNil(ThermalLevel(notifyutilLine: "com.apple.system.thermalpressurelevel 1 extra"))
        XCTAssertNil(ThermalLevel(pressureLevel: 4))
        let t = try XCTUnwrap(TelemetryParser.parseRemote("cores=4\ntherm=notifyutil: error 7\n", at: now))
        XCTAssertNil(t.thermal)
    }

    // MARK: L18 — 32-bit tick wraparound

    func testCPUPercentSurvivesThirtyTwoBitWraparound() {
        // user wrapped from 2^32 − 10 to 20: 30 ticks busy, 70 idle.
        let before: [UInt64] = [UInt64(UInt32.max) - 9, 0, 0, 0]
        let after: [UInt64] = [20, 0, 70, 0]
        XCTAssertEqual(TelemetryParser.cpuPercent(before, after), 30)
    }

    // MARK: L18 — SSH stderr is sanitized and bounded

    func testSSHErrorIsSanitizedAndBounded() {
        let nasty = Data("debug1: hello\n\u{1B}[31mHost key \u{202E}verification\u{200B} failed.\r\n\n".utf8)
        let message = TelemetryReader.sshError(nasty)
        XCTAssertFalse(message.unicodeScalars.contains { $0 == "\u{1B}" || $0 == "\u{202E}" || $0 == "\u{200B}" || $0 == "\r" })
        XCTAssertTrue(message.contains("Host key"))
        XCTAssertTrue(message.contains("failed."))
        XCTAssertFalse(message.contains("debug1"), "only the last line")
        let long = TelemetryReader.sshError(Data(String(repeating: "a", count: 5000).utf8))
        XCTAssertLessThanOrEqual(long.count, TelemetryReader.errorLimit + 1)
        XCTAssertTrue(long.hasSuffix("…"))
        XCTAssertEqual(TelemetryReader.sshError(Data("\n  \n".utf8)), "ssh failed")
    }

    // MARK: M6 — a Mac still being read is not read twice

    func testSecondReadOfABusyMacIsRefused() async {
        let mini = HostConfig(name: "Mini", host: "mini.local", runnerPrefixes: [], diskFloorGB: 1, role: "")
        let inFlight = InFlightSet()
        XCTAssertTrue(inFlight.insert(TelemetryReader.inFlightKey(mini)))
        let runner = RecordingRunner { _ in "cores=4\n" }
        let results = await TelemetryReader.readAll([mini], runner: runner, inFlight: inFlight)
        XCTAssertEqual(results[mini.id], .failure(.unreachable("previous read still running")))
        XCTAssertTrue(runner.calls.isEmpty)
        inFlight.remove(TelemetryReader.inFlightKey(mini))
        let again = await TelemetryReader.readAll([mini], runner: runner, inFlight: inFlight)
        guard case .success = again[mini.id] else { return XCTFail("expected a read once the first finished") }
    }

    // MARK: H4 — a changed SSH target drops old readings

    @MainActor
    func testChangingAMacsTargetClearsItsHistoryAndDropsStaleReadings() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "review-\(UUID().uuidString)"))
        let store = DashboardStore(commandRunner: RecordingRunner { _ in nil }, defaults: defaults)
        let ids = store.hostStatuses.map(\.id)
        let before = store.hostRevisions
        store.applyTelemetry([ids[1]: .success(HostTelemetry(at: now, cpuPercent: 50))], at: now)
        XCTAssertEqual(store.histories[ids[1]]?.samples.count, 1)

        store.settings.hosts[1].host = "other-mac.local"
        XCTAssertNil(store.histories[ids[1]], "old history belonged to the old target")
        XCTAssertNil(store.hostStatuses[1].telemetry)

        // A reading taken from the old target, arriving after the change, is ignored.
        store.applyTelemetry([ids[1]: .success(HostTelemetry(at: now.addingTimeInterval(5), cpuPercent: 99))],
                             at: now.addingTimeInterval(5), revisions: before)
        XCTAssertNil(store.hostStatuses[1].telemetry)
        XCTAssertNil(store.histories[ids[1]])
        // One from the current target is kept.
        store.applyTelemetry([ids[1]: .success(HostTelemetry(at: now.addingTimeInterval(6), cpuPercent: 10))],
                             at: now.addingTimeInterval(6), revisions: store.hostRevisions)
        XCTAssertEqual(store.hostStatuses[1].telemetry?.cpuPercent, 10)
    }

    // MARK: M13 — red reasons come first

    func testRedHostReasonSortsBeforeOrangeGitHubReason() {
        let hot = HostStatus(config: HostConfig.defaults[0], telemetry: HostTelemetry(at: now, thermal: .critical),
                             error: nil, lastAttempt: now)
        let merged = FleetRules.merge(OverallStatus(level: .orange, reasons: ["job queued 7m"]), hosts: [hot])
        XCTAssertEqual(merged.level, .red)
        XCTAssertEqual(merged.reasons, ["M5 Ultra thermal state is Critical", "job queued 7m"])

        var status = OverallStatus(level: .green, reasons: [])
        status.add("a", .orange)
        status.add("b", .red)
        status.add("c", .orange)
        status.add("d", .red)
        XCTAssertEqual(status.reasons, ["b", "d", "a", "c"])
    }

    // MARK: L16 — old readings are not highlighted

    func testLowDiskNeedsACurrentReading() {
        let max = HostConfig.defaults[1]
        let low = HostTelemetry(at: now, diskFreeBytes: 10_000_000_000)
        XCTAssertTrue(FleetRules.isLowDisk(HostStatus(config: max, telemetry: low, error: nil, lastAttempt: now)))
        XCTAssertFalse(FleetRules.isLowDisk(HostStatus(config: max, telemetry: low, error: "unreachable", lastAttempt: now)))
    }

    // MARK: M11 — die temperature warnings

    func testDieTemperatureWarnings() {
        func status(_ t: HostTelemetry, error: String? = nil) -> HostStatus {
            HostStatus(config: HostConfig.defaults[0], telemetry: t, error: error, lastAttempt: now)
        }
        XCTAssertNil(HostText.thermalWarning(status(HostTelemetry(at: now, thermal: .nominal, diePeakC: 70))))
        let warm = HostText.thermalWarning(status(HostTelemetry(at: now, thermal: .nominal, diePeakC: 86)))
        XCTAssertEqual(warm?.text, "86 °C")
        XCTAssertEqual(warm?.color, .orange)
        let hot = HostText.thermalWarning(status(HostTelemetry(at: now, thermal: .serious, diePeakC: 96.4)))
        XCTAssertEqual(hot?.text, "96 °C", "a red die beats an orange state")
        XCTAssertEqual(hot?.color, .red)
        XCTAssertEqual(HostText.thermalWarning(status(HostTelemetry(at: now, thermal: .serious)))?.text, "Serious")
        XCTAssertNil(HostText.thermalWarning(status(HostTelemetry(at: now, diePeakC: 99), error: "unreachable")))
        let warnings = HostText.warnings(status(HostTelemetry(at: now, diskFreeBytes: 10_000_000_000, diePeakC: 97)))
        XCTAssertEqual(warnings.map(\.text), ["97 °C", "10 GB free"], "red first")
    }

    // MARK: M7 — runs without real timestamps; every repo's recent runs

    func testRecentRunWithoutTimesHasNoDuration() throws {
        let list = try GitHubClient.decoder.decode(APIRunList.self, from: Data(FleetTests.recentJSON.utf8))
        let runs = FleetRules.recent([(repo: "o/r", runs: list.workflow_runs)])
        XCTAssertNil(runs.first { $0.id == 3 }?.duration)
    }

    func testRecentRunsCoverEveryRepo() async {
        let runner = RecordingRunner { _ in #"{"workflow_runs":[]}"# }
        let client = GitHubClient(ghPath: "/bin/echo", runner: runner)
        let repos = (1...14).map { "o/r\($0)" }
        let result = await DashboardStore.recentRuns(repos, client: client)
        XCTAssertNil(result.error)
        let asked = Set(runner.calls.compactMap { $0.arguments.last?.split(separator: "/").dropFirst(2).first.map(String.init) })
        XCTAssertEqual(asked, Set((1...14).map { "r\($0)" }))
    }

    // MARK: H3 — the prefixes field keeps what you type

    func testPrefixesParseWithoutLosingTypedCommas() {
        XCTAssertEqual(HostConfig.prefixes(from: "studio-ultra-, "), ["studio-ultra-"])
        XCTAssertEqual(HostConfig.prefixes(from: "a, b,,  c "), ["a", "b", "c"])
        XCTAssertEqual(HostConfig.prefixes(from: ""), [])
        XCTAssertEqual(HostConfig.prefixesText(["a", "b"]), "a, b")
        // Why the field keeps its own text: rebuilding it from the list would eat the comma just typed.
        XCTAssertNotEqual(HostConfig.prefixesText(HostConfig.prefixes(from: "a,")), "a,")
    }

    // MARK: L18 — sparklines on a 15-minute clock

    func testSparklineDropsExpiredSamplesAndSummarises() {
        let points: [(at: Date, value: Double)] = [
            (now.addingTimeInterval(-20 * 60), 5),
            (now.addingTimeInterval(-10 * 60), 20),
            (now.addingTimeInterval(-60), 60),
        ]
        let shown = Sparkline.visible(points, now: now, window: MetricHistory.window)
        XCTAssertEqual(shown.map(\.value), [20, 60])
        XCTAssertEqual(Sparkline.summary(shown, label: "CPU", unit: "%"),
                       "CPU over 15 minutes, rising: now 60%, low 20%, high 60%")
        XCTAssertEqual(Sparkline.summary([], label: "CPU", unit: "%"), "CPU: not enough readings yet")
        XCTAssertTrue(Sparkline.visible(points, now: now.addingTimeInterval(3600), window: MetricHistory.window).isEmpty)
    }
}
