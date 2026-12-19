import AppKit
import Darwin
import SwiftUI

@main
struct CIDashboardApp: App {
    @State private var store = DashboardStore()

    var body: some Scene {
        MenuBarExtra {
            PopoverView(store: store)
        } label: {
            MenuBarLabel(store: store)
        }
        .menuBarExtraStyle(.window)

        Window("CI Dashboard", id: "dashboard") {
            DashboardView(store: store)
                .frame(minWidth: 560, minHeight: 480)
                // A Dock icon while the window is open, so Cmd-Tab reaches it; menu-bar only otherwise.
                // While it's open, Mac health is read every 10 s for the sparklines.
                .onAppear {
                    NSApp.setActivationPolicy(.regular)
                    store.windowVisible = true
                }
                .onDisappear {
                    NSApp.setActivationPolicy(.accessory)
                    store.windowVisible = false
                }
                .task { await Snapshotter.runIfRequested(store: store) }
        }
        .defaultSize(width: 1080, height: 860)

        Settings {
            SettingsView(store: store)
        }
    }
}

struct MenuBarLabel: View {
    let store: DashboardStore
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // `store.clock` ticks every few seconds so queue-age thresholds change the colour between refreshes.
        // (A TimelineView here sends the menu-bar host into an update loop.)
        let level = store.overall(at: store.clock).level
        // Before the first refresh the dot is grey, unless there is already something to say (a hold saved by the
        // last run): that shows at once.
        let loading = store.lastRefresh == nil && level == .green
        let running = store.dashboard.running.count
        Image(nsImage: StatusIcon.image(level, refreshing: loading, running: running))
            .accessibilityLabel("CI status: \(loading ? "loading" : StatusIcon.word(level))"
                                + (running > 0 ? ", \(running) running" : ""))
            .task {
                // `--open-window` opens the dashboard window at launch (handy for screenshots and for a
                // login item that should show the window).
                if CommandLine.arguments.contains("--open-window") {
                    openWindow(id: "dashboard")
                    NSApp.activate()
                }
            }
    }
}

enum StatusIcon {
    static func color(_ level: OverallLevel) -> NSColor {
        switch level {
        case .green: .systemGreen
        case .blue: .systemBlue
        case .orange: .systemOrange
        case .red: .systemRed
        }
    }

    static func word(_ level: OverallLevel) -> String {
        switch level {
        case .green: "all clear"
        case .blue: "running"
        case .orange: "needs a look"
        case .red: "problem"
        }
    }

    /// The count beside the dot: nothing when idle, capped so the menu-bar item stays narrow.
    static func badge(_ running: Int) -> String? {
        running <= 0 ? nil : (running > 99 ? "99+" : "\(running)")
    }

    /// A small gauge glyph: a ring, filled with the status colour, and the number of running jobs beside it.
    /// Not a template image, so the colour shows.
    static func image(_ level: OverallLevel, refreshing: Bool, running: Int = 0) -> NSImage {
        let text = badge(running).map {
            NSAttributedString(string: $0, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: NSColor.labelColor,
            ])
        }
        let textWidth = text.map { ceil($0.size().width) + 3 } ?? 0
        let size = NSSize(width: 18 + textWidth, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            let rect = NSRect(x: 0, y: 0, width: 18, height: 18)
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 2.5, dy: 2.5))
            ring.lineWidth = 1.5
            NSColor.labelColor.withAlphaComponent(0.85).setStroke()
            ring.stroke()
            let dot = NSBezierPath(ovalIn: rect.insetBy(dx: 5.5, dy: 5.5))
            (refreshing ? NSColor.tertiaryLabelColor : color(level)).setFill()
            dot.fill()
            if let text {
                let h = text.size().height
                text.draw(at: NSPoint(x: 20, y: (18 - h) / 2))
            }
            return true
        }
        image.isTemplate = false
        return image
    }
}

enum SnapshotError: Error, LocalizedError, Equatable {
    case alreadyExists(String)
    case captureFailed
    case writeFailed(path: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .alreadyExists(let path):
            "Snapshot export refused to replace existing file: \(path) (pass --snapshot-overwrite to replace)."
        case .captureFailed:
            "Snapshot export couldn't capture the dashboard window."
        case .writeFailed(let path, let reason):
            "Snapshot export failed for \(path): \(reason)"
        }
    }
}

/// `--snapshot-to <file.png>`: after the first live refresh, save a picture of the dashboard window once per launch
/// (the app's own window, so no screen-recording permission is needed). Uses atomic exclusive creation unless
/// `--snapshot-overwrite` is also passed, and reports any failure visibly.
@MainActor
final class SnapshotExporter {
    struct Request: Equatable, Sendable {
        let path: String
        let overwrite: Bool
    }

    private(set) var hasAttempted = false
    private(set) var lastOutcome: Result<String, SnapshotError>?
    private var inFlight = false

    static func request(from arguments: [String]) -> Request? {
        guard let i = arguments.firstIndex(of: "--snapshot-to"), i + 1 < arguments.count else { return nil }
        let path = arguments[i + 1]
        guard !path.isEmpty else { return nil }
        return Request(path: path, overwrite: arguments.contains("--snapshot-overwrite"))
    }

    static func write(_ data: Data, to path: String, overwrite: Bool = false) throws {
        let flags: Int32 = overwrite
            ? (O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW)
            : (O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW)
        let fd = open(path, flags, 0o644)
        if fd < 0 {
            let err = errno
            if !overwrite && err == EEXIST {
                throw SnapshotError.alreadyExists(path)
            }
            throw SnapshotError.writeFailed(path: path, reason: String(cString: strerror(err)))
        }
        defer { close(fd) }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw SnapshotError.writeFailed(path: path, reason: String(cString: strerror(errno)))
                }
                written += n
            }
        }
    }

    @discardableResult
    func runIfRequested(
        store: DashboardStore,
        arguments: [String] = CommandLine.arguments,
        settleDelay: Duration = .seconds(1.5),
        capture: (() -> Data?)? = nil,
        reportError: (String) -> Void = { message in
            FileHandle.standardError.write(Data((message + "\n").utf8))
        }
    ) async -> Result<String, SnapshotError>? {
        guard let req = Self.request(from: arguments) else { return nil }
        guard !hasAttempted, !inFlight else { return lastOutcome }
        inFlight = true
        defer { inFlight = false }
        // Wait for the first refresh attempt (failed ones count, so a missing gh still produces a picture).
        while store.refreshAttempts == 0 {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return nil }
        }
        if settleDelay > .zero {
            do { try await Task.sleep(for: settleDelay) } catch { return nil }
        }
        hasAttempted = true
        guard let data = (capture ?? Self.captureDashboardWindow)() else {
            let error = SnapshotError.captureFailed
            lastOutcome = .failure(error)
            let message = error.localizedDescription
            store.snapshotError = message
            reportError(message)
            return lastOutcome
        }
        do {
            try Self.write(data, to: req.path, overwrite: req.overwrite)
            store.snapshotError = nil
            lastOutcome = .success(req.path)
            return lastOutcome
        } catch let error as SnapshotError {
            lastOutcome = .failure(error)
            let message = error.localizedDescription
            store.snapshotError = message
            reportError(message)
            return lastOutcome
        } catch {
            let wrapped = SnapshotError.writeFailed(path: req.path, reason: error.localizedDescription)
            lastOutcome = .failure(wrapped)
            let message = wrapped.localizedDescription
            store.snapshotError = message
            reportError(message)
            return lastOutcome
        }
    }

    private static func captureDashboardWindow() -> Data? {
        guard let window = NSApp.windows.first(where: { $0.identifier?.rawValue.contains("dashboard") == true || $0.title == "CI Dashboard" }),
              let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }
}

@MainActor
enum Snapshotter {
    static let shared = SnapshotExporter()

    static func runIfRequested(store: DashboardStore) async {
        _ = await shared.runIfRequested(store: store)
    }
}
