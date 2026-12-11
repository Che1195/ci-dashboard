import AppKit
import SwiftUI
import XCTest
@testable import CI_Dashboard

/// Renders the popover and the window with fixture data, in Light and Dark, to PNGs for a visual check.
/// Runs only when asked: `TEST_RUNNER_SNAPSHOT_DIR=/tmp xcodebuild test …`.
@MainActor
final class SnapshotTests: XCTestCase {
    func testRenderPreviews() throws {
        guard let dir = ProcessInfo.processInfo.environment["SNAPSHOT_DIR"], !dir.isEmpty else {
            throw XCTSkip("set TEST_RUNNER_SNAPSHOT_DIR to render previews")
        }
        let store = try Self.fixtureStore()
        // Warm-up: the first window's toolbar symbols arrive late, so render once and throw it away.
        try render(PopoverView(store: store), size: NSSize(width: 400, height: 760), appearance: .aqua,
                   to: "\(dir)/ci-dashboard-preview-warmup.png")
        try? FileManager.default.removeItem(atPath: "\(dir)/ci-dashboard-preview-warmup.png")
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try render(PopoverView(store: store), size: NSSize(width: 400, height: 760), appearance: appearance,
                       to: "\(dir)/ci-dashboard-preview-popover-\(name).png")
            try render(DashboardView(store: store), size: NSSize(width: 1180, height: 1640), appearance: appearance,
                       to: "\(dir)/ci-dashboard-preview-window-\(name).png")
        }
    }

    private func render<V: View>(_ view: V, size: NSSize, appearance: NSAppearance.Name, to path: String) throws {
        let host = NSHostingView(rootView: view.frame(width: size.width).fixedSize(horizontal: false, vertical: true))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        let fitted = host.fittingSize
        let height = min(max(fitted.height, 200), size.height)
        window.setContentSize(NSSize(width: size.width, height: height))
        host.frame = NSRect(x: 0, y: 0, width: size.width, height: height)
        host.layoutSubtreeIfNeeded()
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        window.makeKey()
        defer { window.orderOut(nil) }
        // Two passes: symbol images inside glass buttons arrive a frame late.
        for _ in 0..<2 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            host.layoutSubtreeIfNeeded()
            host.display()
        }
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
    }

    static func fixtureStore() throws -> DashboardStore {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "snapshot-\(UUID().uuidString)"))
        var s = AppSettings()
        s.repos = ["Che1195/trainer-track-v2", "Che1195/ci-dashboard"]
        SettingsStore.save(s, defaults)
        let store = DashboardStore(commandRunner: ScriptedRunner(CommandResult(status: 1, stdout: Data(), stderr: Data(),
                                                                              timedOut: false)),
                                   defaults: defaults)
        let now = Date()
        let repo = "Che1195/trainer-track-v2"
        func job(_ id: Int, _ wf: String, _ name: String, runner: String?, branch: String, minutes: Double,
                 step: (String, Int, Int)?, labels: [String], stranded: Bool = false) -> JobInfo {
            var j = JobInfo(id: id, repo: repo, workflow: wf, branch: branch, name: name, runnerName: runner,
                            labels: labels, createdAt: now.addingTimeInterval(-minutes * 60 - 20),
                            startedAt: runner == nil ? nil : now.addingTimeInterval(-minutes * 60),
                            currentStep: step?.0, stepNumber: step?.1, stepCount: step?.2,
                            url: "https://github.com/\(repo)/actions/runs/\(id)", isSelfHosted: true)
            j.stranded = stranded
            return j
        }
        let ios = job(11, "iOS CI", "Build & test (iPhone 17)", runner: "studio-ultra-ios-2", branch: "feat/workout-sync",
                      minutes: 6.4, step: ("Run tests", 7, 12), labels: ["self-hosted", "macos", "ios"])
        let web = job(12, "Web CI", "Playwright e2e", runner: "studio-max-web-1", branch: "main",
                      minutes: 2.1, step: ("Install dependencies", 3, 9), labels: ["self-hosted", "macos", "web"])
        let pr = job(13, "iOS PR", "Unit tests", runner: "mini-gha-ios", branch: "che/onboarding-copy",
                     minutes: 11.7, step: ("Run tests", 5, 8), labels: ["self-hosted", "macos", "ios-pr"])
        let q1 = job(14, "iOS CI", "UI tests (iPad)", runner: nil, branch: "feat/workout-sync", minutes: 1.5,
                     step: nil, labels: ["self-hosted", "macos", "ios"])
        let q2 = job(15, "Release", "Archive & upload", runner: nil, branch: "release/3.4", minutes: 14,
                     step: nil, labels: ["self-hosted", "macos", "release"], stranded: true)
        func row(_ name: String, _ state: RunnerState, _ labels: [String], job: JobInfo? = nil,
                 logAgo: Double? = nil) -> RunnerRow {
            let log = logAgo.map { LogStatus(holding: false, lastLine: nil, error: nil,
                                             activity: LogActivity(at: now.addingTimeInterval(-$0), busy: job != nil)) }
            return RunnerRow(repo: repo, name: name, os: "macOS", labels: ["self-hosted", "macOS", "ARM64"] + labels,
                             state: state, currentJob: job, log: log, lastSeen: now)
        }
        var d = Dashboard()
        d.lanes = [
            Lane(repo: repo, key: "ios", runners: [
                row("studio-ultra-ios-1", .idle, ["ios"], logAgo: 40),
                row("studio-ultra-ios-2", .busy, ["ios"], job: ios, logAgo: 8),
                row("studio-ultra-vm-1", .offline, ["ios", "vm"]),
            ], queued: [q1]),
            Lane(repo: repo, key: "web", runners: [
                row("studio-max-web-1", .busy, ["web"], job: web, logAgo: 5),
                row("studio-max-web-2", .idle, ["web"], logAgo: 120),
            ], queued: []),
            Lane(repo: repo, key: "ios-pr", runners: [row("mini-gha-ios", .busy, ["ios-pr"], job: pr, logAgo: 12)],
                 queued: []),
            Lane(repo: repo, key: "linux", runners: [row("hetzner-linux-1", .idle, ["linux"])], queued: []),
        ]
        d.running = [ios, web, pr]
        d.queued = [q1, q2]
        d.stranded = ["self-hosted + macos + release": 1]
        d.overall = StatusRules.overall(d, now: now)

        func completed(_ id: Int, _ wf: String, _ title: String, _ branch: String, _ conclusion: String,
                       agoMinutes: Double, seconds: Double, repo r: String = repo) -> CompletedRun {
            let finished = now.addingTimeInterval(-agoMinutes * 60)
            return CompletedRun(id: id, repo: r, workflow: wf, title: title, branch: branch, conclusion: conclusion,
                                createdAt: finished.addingTimeInterval(-seconds - 5),
                                startedAt: finished.addingTimeInterval(-seconds), finishedAt: finished,
                                url: "https://github.com/\(r)/actions/runs/\(id)")
        }
        let recent = [
            completed(1, "iOS CI", "Sync workouts offline", "feat/workout-sync", "success", agoMinutes: 4, seconds: 742),
            completed(2, "Web CI", "Bump next to 16.3", "deps/next", "failure", agoMinutes: 19, seconds: 311),
            completed(3, "iOS PR", "Onboarding copy pass", "che/onboarding-copy", "success", agoMinutes: 33, seconds: 528),
            completed(4, "CI", "Fleet telemetry", "main", "success", agoMinutes: 58, seconds: 96, repo: "Che1195/ci-dashboard"),
            completed(5, "Release", "3.4 build 212", "release/3.4", "cancelled", agoMinutes: 95, seconds: 1460),
            completed(6, "Web CI", "Fix tab bar", "main", "success", agoMinutes: 150, seconds: 288),
        ]

        let ids = store.hostStatuses.map(\.id)
        var histories: [UUID: MetricHistory] = [:]
        let profiles: [(cpu: Double, temp: Double)] = [(48, 62), (22, 47), (71, 58)]
        for (i, id) in ids.enumerated() {
            var h = MetricHistory()
            for k in 0..<90 {
                let t = now.addingTimeInterval(Double(k - 90) * 10)
                let wave = sin(Double(k) / 7 + Double(i)) * 12 + cos(Double(k) / 3) * 5
                h.append(HostTelemetry(at: t, cpuPercent: max(2, min(98, profiles[i].cpu + wave)),
                                       diePeakC: profiles[i].temp + wave / 2))
            }
            histories[id] = h
        }
        store.applyTelemetry([
            ids[0]: .success(HostTelemetry(at: now, cores: 36, cpuPercent: 48.2, load1: 14.6,
                                           memTotalBytes: 103_079_215_104, memUsedBytes: 61_000_000_000,
                                           memFreePercent: 41, diskFreeBytes: 1_660_000_000_000,
                                           diskTotalBytes: 4_000_000_000_000, thermal: .nominal,
                                           dieAvgC: 55.8, diePeakC: 62.4, dieSensorCount: 56)),
            ids[1]: .success(HostTelemetry(at: now, cores: 18, cpuPercent: 22.5, load1: 4.1,
                                           memTotalBytes: 68_719_476_736, memUsedBytes: 39_000_000_000,
                                           memFreePercent: 38, diskFreeBytes: 101_400_000_000,
                                           diskTotalBytes: 2_000_000_000_000, thermal: .fair,
                                           dieAvgC: 44.1, diePeakC: 47.3, dieSensorCount: 42)),
            ids[2]: .success(HostTelemetry(at: now, cores: 10, cpuPercent: 71.0, load1: 7.9,
                                           memTotalBytes: 17_179_869_184, memUsedBytes: 13_900_000_000,
                                           memFreePercent: 14, diskFreeBytes: 106_000_000_000,
                                           diskTotalBytes: 494_000_000_000, thermal: .nominal,
                                           dieAvgC: 52.0, diePeakC: 58.1, dieSensorCount: 24)),
        ], at: now)
        store.loadPreview(dashboard: d, recent: recent, histories: histories, at: now)
        return store
    }
}
