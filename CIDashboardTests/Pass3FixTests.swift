import Foundation
import XCTest
@testable import CI_Dashboard

/// Regression tests for the Pass-3 review fixes. Each fails on the code before the fix.
final class Pass3FixTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: 1 — telemetry ssh reads no config file, so a `Match exec` hook in ~/.ssh/config never runs

    func testTelemetrySSHReadsNoConfigFile() {
        let args = TelemetryReader.sshArguments(host: "che@10.10.10.2")
        // `-F /dev/null` must come before everything else, and exactly once.
        XCTAssertEqual(Array(args.prefix(2)), ["-F", "/dev/null"])
        XCTAssertEqual(args.filter { $0 == "-F" }.count, 1)
        // Every option that was there before is still there, as a second layer.
        let options = zip(args, args.dropFirst()).filter { $0.0 == "-o" }.map(\.1)
        XCTAssertEqual(Set(options), [
            "BatchMode=yes", "ConnectTimeout=3", "ClearAllForwardings=yes", "PermitLocalCommand=no",
            "LocalCommand=none", "ForwardAgent=no", "ForwardX11=no", "GSSAPIDelegateCredentials=no",
            "UpdateHostKeys=no", "StrictHostKeyChecking=yes", "CheckHostIP=no", "KnownHostsCommand=none",
            "ProxyCommand=none", "ForkAfterAuthentication=no", "ControlMaster=no", "ControlPath=none",
        ])
        XCTAssertEqual(options.count, 16, "no option twice")
        XCTAssertEqual(Array(args.suffix(4)), ["-T", "--", "che@10.10.10.2", TelemetryReader.remoteScript])
        XCTAssertEqual(args.count, 2 + 2 * 16 + 4, "nothing else is passed")
    }

    // MARK: 3 — removing a repo drops its Recent runs, and the error, at the moment of the edit

    @MainActor
    func testRemovingARepoDropsItsRecentRunsAndTheErrorAtOnce() async throws {
        let runner = RecordingRunner { args in
            let path = args.last ?? ""
            if path == "rate_limit" { return #"{"resources":{"core":{"limit":5000,"remaining":4999,"reset":0}}}"# }
            // o/c's history can't be read; the other repos answer.
            if path.contains("status=completed") { return path.contains("repos/o/c/") ? nil : FleetTests.recentJSON }
            if path.contains("/actions/runners") { return #"{"total_count":0,"runners":[]}"# }
            if path.contains("status=") { return #"{"workflow_runs":[]}"# }
            return nil
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "pass3-\(UUID().uuidString)"))
        var s = AppSettings()
        s.repos = ["o/a", "o/b", "o/c"]
        s.hosts = []
        s.ghPath = "/bin/echo"   // any executable; the fake runner answers
        SettingsStore.save(s, defaults)
        let store = DashboardStore(commandRunner: runner, defaults: defaults)
        await store.refresh()
        await store.recentRunsSettled()
        XCTAssertEqual(Set(store.recentRuns.map(\.repo)), ["o/a", "o/b"])
        XCTAssertEqual(store.recentRuns.count, 6)
        XCTAssertEqual(store.recentRunsError, "Recent runs couldn't be read for o/c.")

        store.settings.repos = ["o/a"]
        // Nothing was awaited since the edit, so no replacement fetch can have answered yet.
        XCTAssertEqual(store.recentRuns.map(\.repo), ["o/a", "o/a", "o/a"], "o/b's runs are gone with the edit")
        XCTAssertNil(store.recentRunsError, "the error named a repo that is no longer watched")

        await store.refresh()
        await store.recentRunsSettled()
        XCTAssertEqual(store.recentRuns.map(\.repo), ["o/a", "o/a", "o/a"])
        XCTAssertNil(store.recentRunsError)
    }

    // MARK: 5 — an unreadable 1-minute load is no reading, never the 5-minute value

    func testMalformedFirstLoadNeverTakesTheFiveMinuteValue() {
        // A decimal comma, a word, a negative number: the first token is not a load.
        for line in ["load={ 3,22 4.92 7.83 }", "load={ n/a 4.92 7.83 }", "load={ -1 4.92 7.83 }", "load={ }", "load="] {
            XCTAssertNil(TelemetryParser.parseRemote(line + "\n", at: now), line)
        }
        // The rest of the reading is kept; only the load is missing.
        let t = TelemetryParser.parseRemote("cores=8\nload={ 3,22 4.92 7.83 }\n", at: now)
        XCTAssertEqual(t?.cores, 8)
        XCTAssertNil(t?.load1)
        XCTAssertEqual(TelemetryParser.parseRemote("load={ 3.22 4.92 7.83 }\n", at: now)?.load1, 3.22)
        XCTAssertEqual(TelemetryParser.parseRemote("load={3.22 4.92 7.83}\n", at: now)?.load1, 3.22)
        XCTAssertEqual(TelemetryParser.parseRemote("load={ 0.00 4.92 7.83 }\n", at: now)?.load1, 0)
    }

    // MARK: 5 — a trailing comma alone is an edit the Macs editor can save or revert

    func testATrailingCommaAloneCountsAsAnEdit() {
        let saved = HostConfig(name: "A", host: "a.local", runnerPrefixes: ["a-", "b-"], diskFloorGB: 1, role: "")
        var draft = saved
        draft.runnerPrefixes = HostConfig.prefixes(from: "a-, b-,")
        XCTAssertEqual(draft, saved, "the list itself is unchanged by a trailing comma")
        XCTAssertTrue(HostConfig.isEdited(draft: draft, saved: saved, prefixesText: "a-, b-,"))
        XCTAssertFalse(HostConfig.isEdited(draft: draft, saved: saved, prefixesText: "a-, b-"))
        draft.name = "B"
        XCTAssertTrue(HostConfig.isEdited(draft: draft, saved: saved, prefixesText: "a-, b-"))
    }
}

// MARK: 2 — cancelling the Swift task ends the subprocess it owns

/// These run real processes (`/bin/sh`, `/bin/sleep`) through `ProcessRunner`.
final class ProcessCancellationTests: XCTestCase {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ci-dashboard-pass3-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private struct NoPID: Error { let wanted: Int, found: Int, path: String }

    /// The PIDs a script has appended to `file`, once there are `count` of them.
    private static func pids(in file: URL, count: Int, within limit: TimeInterval = 10) async throws -> [pid_t] {
        let deadline = Date().addingTimeInterval(limit)
        while true {
            let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            // Only whole lines: the last one may still be being written.
            let found = LogReader.wholeLines(Data(text.utf8)).compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
            if found.count >= count { return found }
            if Date() > deadline { throw NoPID(wanted: count, found: found.count, path: file.path) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    /// How long until `pid` is gone, or nil if it outlives `limit`.
    private static func timeUntilGone(_ pid: pid_t, within limit: TimeInterval) async throws -> TimeInterval? {
        let start = Date()
        while isAlive(pid) {
            if Date().timeIntervalSince(start) > limit { return nil }
            try await Task.sleep(for: .milliseconds(10))
        }
        return Date().timeIntervalSince(start)
    }

    private func assertCancelled(_ result: Result<CommandResult, Error>, file: StaticString = #filePath, line: UInt = #line) {
        switch result {
        case .success(let r): XCTFail("a cancelled run has no result, got status \(r.status)", file: file, line: line)
        case .failure(let error): XCTAssertTrue(error is CancellationError, "\(error)", file: file, line: line)
        }
    }

    func testCancellingARunEndsItsSubprocessAtOnce() async throws {
        let pidFile = try tempDir().appendingPathComponent("pid")
        let task = Task {
            try await ProcessRunner().run("/bin/sh", ["-c", #"echo $$ >> "$0"; exec /bin/sleep 30"#, pidFile.path],
                                          timeout: 60)
        }
        let pid = try await Self.pids(in: pidFile, count: 1)[0]
        XCTAssertTrue(Self.isAlive(pid))

        let cancelledAt = Date()
        task.cancel()
        let result = await task.result
        let took = Date().timeIntervalSince(cancelledAt)
        assertCancelled(result)
        // SIGTERM ends `sleep` at once: far below the 30 s it had left, and below the SIGKILL grace too.
        XCTAssertLessThan(took, ProcessRunner.killGrace, "the run returned \(took)s after the cancel")
        XCTAssertFalse(Self.isAlive(pid), "the subprocess is gone when the run returns")
    }

    func testACancelledRunKillsAChildThatIgnoresSIGTERM() async throws {
        let pidFile = try tempDir().appendingPathComponent("pid")
        // The trap is set before the PID is written, so SIGTERM is already ignored when the test cancels.
        let script = #"trap '' TERM; echo $$ >> "$0"; while :; do /bin/sleep 1; done"#
        let task = Task { try await ProcessRunner().run("/bin/sh", ["-c", script, pidFile.path], timeout: 60) }
        let pid = try await Self.pids(in: pidFile, count: 1)[0]

        let cancelledAt = Date()
        task.cancel()
        let result = await task.result
        let took = Date().timeIntervalSince(cancelledAt)
        assertCancelled(result)
        XCTAssertGreaterThan(took, ProcessRunner.killGrace - 0.5, "SIGTERM was ignored, so it took the SIGKILL")
        XCTAssertLessThan(took, ProcessRunner.killGrace + ProcessRunner.pipeGrace + 2)
        XCTAssertFalse(Self.isAlive(pid))
    }

    func testATaskCancelledBeforeTheRunLaunchesNothing() async throws {
        let marker = try tempDir().appendingPathComponent("ran")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ProcessRunner().run("/usr/bin/touch", [marker.path], timeout: 10)
        }
        assertCancelled(await task.result)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "the command never ran")
    }

    /// Cancels land before, during and after short runs. A continuation resumed twice traps, and one never resumed
    /// hangs this test: every run must end exactly once, with a result or a cancellation.
    func testCancelsRacingShortRunsResumeExactlyOnce() async throws {
        let outcomes = await withTaskGroup(of: Result<CommandResult, Error>.self) { group in
            for i in 0..<40 {
                group.addTask {
                    let run = Task { try await ProcessRunner().run("/bin/sleep", ["0.05"], timeout: 10) }
                    try? await Task.sleep(for: .milliseconds(i * 3))
                    run.cancel()
                    return await run.result
                }
            }
            var out: [Result<CommandResult, Error>] = []
            for await outcome in group { out.append(outcome) }
            return out
        }
        XCTAssertEqual(outcomes.count, 40)
        for outcome in outcomes {
            switch outcome {
            case .success(let r): XCTAssertEqual(r.status, 0)
            case .failure(let error): XCTAssertTrue(error is CancellationError, "\(error)")
            }
        }
        XCTAssertTrue(outcomes.contains { if case .failure = $0 { true } else { false } }, "some runs were cancelled")
    }

    /// The store's own path: a Recent runs fetch stalled in `gh` is replaced when the watched repos change, and the
    /// replaced fetch's `gh` process is ended, not left to run out its timeout.
    @MainActor
    func testReplacingAStalledRecentRunsFetchEndsItsGhProcess() async throws {
        let dir = try tempDir()
        let pidFile = dir.appendingPathComponent("pids")
        let gh = dir.appendingPathComponent("gh")
        // A stand-in for gh: quiet answers for the live refresh, and a history request that never answers.
        let script = """
        #!/bin/sh
        case "$2" in
          rate_limit) echo '{"resources":{"core":{"limit":5000,"remaining":4999,"reset":0}}}' ;;
          *status=completed*) echo $$ >> '\(pidFile.path)'; exec /bin/sleep 30 ;;
          */actions/runners*) echo '{"total_count":0,"runners":[]}' ;;
          *status=*) echo '{"workflow_runs":[]}' ;;
          *) exit 1 ;;
        esac
        """
        try script.write(to: gh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh.path)

        let defaults = try XCTUnwrap(UserDefaults(suiteName: "pass3-\(UUID().uuidString)"))
        var s = AppSettings()
        s.repos = ["o/r"]
        s.hosts = []
        s.ghPath = gh.path
        SettingsStore.save(s, defaults)
        let store = DashboardStore(commandRunner: ProcessRunner(), defaults: defaults)

        await store.refresh()
        let first = try await Self.pids(in: pidFile, count: 1)[0]
        XCTAssertTrue(Self.isAlive(first), "the history request is stalled in its gh process")
        XCTAssertNotNil(store.lastRefresh, "the live refresh finished without it")

        store.settings.repos = ["o/other"]
        await store.refresh()
        let gone = try await Self.timeUntilGone(first, within: 5)
        XCTAssertNotNil(gone, "the replaced fetch's gh process is still running")
        XCTAssertLessThan(gone ?? 0, ProcessRunner.killGrace, "ended by the cancel, not by a timeout")

        // The replacement is stalled too; watching nothing replaces it with a fetch that starts no gh at all.
        let second = try await Self.pids(in: pidFile, count: 2)[1]
        store.settings.repos = []
        await store.refresh()
        let secondGone = try await Self.timeUntilGone(second, within: 5)
        XCTAssertNotNil(secondGone, "the second stalled gh process is still running")
        await store.recentRunsSettled()
        XCTAssertTrue(store.recentRuns.isEmpty)
    }
}
