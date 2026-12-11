import AppKit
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

/// `--snapshot-to <file.png>`: after the first live refresh, save a picture of the dashboard window (the app's own
/// window, so no screen-recording permission is needed). Used to verify the app with real data.
@MainActor
enum Snapshotter {
    static func runIfRequested(store: DashboardStore) async {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--snapshot-to"), i + 1 < args.count else { return }
        let path = args[i + 1]
        // Wait for the first refresh attempt (failed ones count, so a missing gh still produces a picture).
        while store.refreshAttempts == 0 {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        }
        do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
        guard let window = NSApp.windows.first(where: { $0.identifier?.rawValue.contains("dashboard") == true || $0.title == "CI Dashboard" }),
              let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
