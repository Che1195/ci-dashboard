import AppKit
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @Bindable var store: DashboardStore

    var body: some View {
        TabView {
            ReposSettings(store: store).tabItem { Label("Repos", systemImage: "folder") }
            HostSettings(store: store).tabItem { Label("Macs", systemImage: "desktopcomputer") }
            LogSettings(store: store).tabItem { Label("Runner logs", systemImage: "doc.text.magnifyingglass") }
            GeneralSettings(store: store).tabItem { Label("General", systemImage: "gearshape") }
        }
        .frame(width: 600, height: 480)
        // Opened from the menu-bar popover, an accessory app's window would otherwise stay behind the frontmost app.
        .onAppear { NSApp.activate() }
    }
}

private struct ReposSettings: View {
    @Bindable var store: DashboardStore
    @State private var newRepo = ""
    @State private var invalid = false

    var body: some View {
        Form {
            Section("Watched repos") {
                if store.settings.repos.isEmpty {
                    Text("None yet. Add one below or use Find repos.").foregroundStyle(.secondary)
                }
                ForEach(store.settings.repos, id: \.self) { repo in
                    HStack {
                        Text(repo).font(.body.monospaced())
                        Spacer()
                        Button(role: .destructive) {
                            store.settings.repos.removeAll { $0 == repo }
                        } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .help("Stop watching \(repo)")
                    }
                }
                HStack {
                    TextField("owner/repo", text: $newRepo)
                        .onSubmit(add)
                    Button("Add", action: add).disabled(newRepo.isEmpty)
                }
                if invalid { Text("Use the form owner/repo.").font(.caption).foregroundStyle(.red) }
            }

            Section {
                HStack {
                    Button(store.isDiscovering ? "Searching…" : "Find repos") {
                        Task { await store.discover() }
                    }
                    .disabled(store.isDiscovering)
                    Toggle("Check hourly", isOn: $store.settings.hourlyDiscovery)
                    Spacer()
                    if let last = store.lastDiscovery {
                        Text("Last checked \(last.formatted(date: .omitted, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let error = store.discoveryError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
                if store.lastDiscovery != nil && store.newDiscoveries.isEmpty && store.discoveryError == nil {
                    Text("No other repos you own have self-hosted runners.").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(store.newDiscoveries, id: \.self) { repo in
                    HStack {
                        Text(repo).font(.body.monospaced())
                        Spacer()
                        Button("Add") { store.addRepo(repo) }
                    }
                }
            } header: {
                Text("Discover")
            } footer: {
                Text("Looks through the 100 repos you own that were pushed most recently, and suggests the ones with self-hosted runners. It never adds a repo by itself.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func add() {
        guard let repo = AppSettings.normalizeRepo(newRepo) else { invalid = true; return }
        invalid = false
        store.addRepo(repo)
        newRepo = ""
    }
}

private struct LogSettings: View {
    @Bindable var store: DashboardStore
    @State private var selection: LogSource.ID?
    /// Unsaved edits by row, kept while you switch rows; Save or Revert ends one.
    @State private var drafts: [LogSource.ID: LogSource] = [:]

    private func saved(_ id: LogSource.ID) -> LogSource? { store.settings.logSources.first { $0.id == id } }
    private func hasDraft(_ source: LogSource) -> Bool { drafts[source.id].map { !$0.readsLike(source) } ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Optional. A log lets the dashboard spot a runner that is holding: online but not taking jobs after a failed cleanup. Logs are only read: a file on this Mac, or `ssh -F /dev/null <host> tail` on another machine.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HSplitView {
                List(selection: $selection) {
                    ForEach(store.settings.logSources) { source in
                        VStack(alignment: .leading) {
                            Text(source.runnerName.isEmpty ? "New runner log" : source.runnerName)
                            let ambiguous = store.ambiguousLogSources[source.id] != nil
                            let flag = hasDraft(source) ? " · not saved"
                                : (ambiguous ? " · pick repo" : (source.saveProblem != nil ? " · needs a fix" : ""))
                            let target = [source.repo.isEmpty ? nil : source.repo,
                                          source.host.isEmpty ? "This Mac" : source.host]
                                .compactMap { $0 }.joined(separator: " · ")
                            Text(target + flag)
                                .font(.caption).foregroundStyle(flag.isEmpty ? Color.secondary : Color.orange)
                        }
                        .tag(source.id)
                    }
                }
                .frame(minWidth: 160, maxWidth: 200)
                Group {
                    if let id = selection, let source = saved(id) {
                        LogSourceEditor(
                            source: source,
                            draft: Binding(get: { drafts[id] ?? saved(id) ?? source }, set: { drafts[id] = $0 }),
                            ambiguousRepos: store.ambiguousLogSources[id] ?? [],
                            save: {
                                if let draft = drafts[id], let i = store.settings.logSources.firstIndex(where: { $0.id == id }) {
                                    store.settings.logSources[i] = draft
                                }
                                drafts[id] = nil
                            },
                            revert: { drafts[id] = nil })
                        // A fresh editor per row, so no text field's in-progress edit can carry over to another row.
                        .id(id)
                    } else {
                        Text("Select or add a runner log.").foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(minWidth: 320)
            }
            HStack {
                Button {
                    let source = LogSource()
                    store.settings.logSources.append(source)
                    selection = source.id
                } label: { Image(systemName: "plus") }
                .accessibilityLabel("Add runner log")
                .help("Add runner log")
                Button {
                    if let id = selection { drafts[id] = nil }
                    store.settings.logSources.removeAll { $0.id == selection }
                    selection = nil
                } label: { Image(systemName: "minus") }
                .accessibilityLabel("Remove selected runner log")
                .help("Remove selected runner log")
                .disabled(selection == nil)
            }
            .buttonStyle(.borderless)
        }
        .padding()
    }
}

private struct HostSettings: View {
    @Bindable var store: DashboardStore
    @State private var selection: HostConfig.ID?
    /// Unsaved edits by row, kept while you switch rows; Save or Revert ends one.
    @State private var drafts: [HostConfig.ID: HostConfig] = [:]

    private func saved(_ id: HostConfig.ID) -> HostConfig? { store.settings.hosts.first { $0.id == id } }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("The Macs your runners live on. Health is read over SSH with read-only commands (no sudo, nothing installed); a runner belongs to the Mac whose prefix matches the longest part of its name.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HSplitView {
                List(selection: $selection) {
                    ForEach(store.settings.hosts) { host in
                        VStack(alignment: .leading) {
                            Text(host.name.isEmpty ? "New Mac" : host.name)
                            let unsaved = drafts[host.id].map { $0 != host } ?? false
                            Text((host.isLocal ? "This Mac" : host.host) + (unsaved ? " · not saved" : ""))
                                .font(.caption).foregroundStyle(unsaved ? Color.orange : Color.secondary)
                        }
                        .tag(host.id)
                    }
                }
                .frame(minWidth: 160, maxWidth: 200)
                Group {
                    if let id = selection, let host = saved(id) {
                        HostEditor(
                            host: host,
                            draft: Binding(get: { drafts[id] ?? saved(id) ?? host }, set: { drafts[id] = $0 }),
                            save: {
                                if let draft = drafts[id], let i = store.settings.hosts.firstIndex(where: { $0.id == id }) {
                                    store.settings.hosts[i] = draft.cleaned()
                                }
                                drafts[id] = nil
                            },
                            revert: { drafts[id] = nil })
                        .id(id)
                    } else {
                        Text("Select or add a Mac.").foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(minWidth: 320)
            }
            HStack {
                Button {
                    let host = HostConfig(name: "New Mac", host: "", runnerPrefixes: [], diskFloorGB: 50, role: "")
                    store.settings.hosts.append(host)
                    selection = host.id
                } label: { Image(systemName: "plus") }
                .accessibilityLabel("Add Mac")
                .help("Add Mac")
                Button {
                    if let id = selection { drafts[id] = nil }
                    store.settings.hosts.removeAll { $0.id == selection }
                    selection = nil
                } label: { Image(systemName: "minus") }
                .accessibilityLabel("Remove selected Mac")
                .help("Remove selected Mac")
                .disabled(selection == nil)
                Spacer()
                Button("Restore defaults") {
                    drafts = [:]
                    selection = nil
                    store.settings.hosts = HostConfig.defaults
                }
            }
            .buttonStyle(.borderless)
        }
        .padding()
    }
}

private struct HostEditor: View {
    let host: HostConfig
    @Binding var draft: HostConfig
    let save: () -> Void
    let revert: () -> Void
    /// What you typed, kept as typed: turning it into a list and back on every keystroke would eat a trailing
    /// comma before the next prefix could be typed.
    @State private var prefixesText = ""

    var body: some View {
        let problem = draft.saveProblem
        // The typed prefix text counts too, so an edit that is only a trailing comma can be saved or reverted.
        let changed = HostConfig.isEdited(draft: draft, saved: host, prefixesText: prefixesText)
        Form {
            TextField("Name", text: $draft.name, prompt: Text("M5 Ultra"))
            TextField("Role", text: $draft.role, prompt: Text("Primary CI"))
            TextField("SSH target", text: $draft.host, prompt: Text("empty = this Mac"))
            TextField("Runner prefixes", text: Binding(
                get: { prefixesText },
                set: { prefixesText = $0; draft.runnerPrefixes = HostConfig.prefixes(from: $0) }),
                      prompt: Text("studio-ultra-, ultra-"))
            TextField("Disk floor (GB)", value: $draft.diskFloorGB, format: .number)
            Text("SSH uses your keys and known_hosts only (batch mode, strict host keys). Free space under the floor turns the dashboard orange. Changes apply when you click Save.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if let problem {
                    Text(problem).font(.caption).foregroundStyle(.red)
                } else if changed {
                    Text("Not saved").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Revert") {
                    revert()
                    prefixesText = HostConfig.prefixesText(host.runnerPrefixes)
                }
                .disabled(!changed)
                Button("Save") {
                    // Show what is stored ("a, b" for "a, b,"), even when the saved host comes out equal to the
                    // old one and so `onChange(of: host)` never fires.
                    let stored = draft.cleaned().runnerPrefixes
                    save()
                    prefixesText = HostConfig.prefixesText(stored)
                }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!changed || problem != nil)
            }
        }
        .formStyle(.grouped)
        .onAppear { prefixesText = HostConfig.prefixesText(draft.runnerPrefixes) }
        // The saved host changed underneath (Save, or Restore defaults): show its prefixes.
        .onChange(of: host) { prefixesText = HostConfig.prefixesText(draft.runnerPrefixes) }
    }
}

/// Edits a copy; nothing reaches the settings (or the next log read) until Save. A half-typed path or pattern is
/// never used to judge whether a runner is holding.
private struct LogSourceEditor: View {
    let source: LogSource
    @Binding var draft: LogSource
    var ambiguousRepos: [String] = []
    let save: () -> Void
    let revert: () -> Void

    var body: some View {
        let problem = draft.saveProblem
        let changed = !draft.readsLike(source)
        Form {
            TextField("Runner name", text: $draft.runnerName, prompt: Text("exactly as GitHub shows it"))
            TextField("Repo (optional)", text: $draft.repo, prompt: Text("owner/repo — needed if shared across repos"))
            if !ambiguousRepos.isEmpty && draft.normalizedRepo.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Multiple repos have a runner named \(draft.runnerName). Choose which repo this log belongs to:")
                        .font(.caption).foregroundStyle(.orange)
                    HStack(spacing: 6) {
                        ForEach(ambiguousRepos, id: \.self) { repo in
                            Button(repo) { draft.repo = repo }.controlSize(.small)
                        }
                    }
                }
            }
            TextField("SSH host", text: $draft.host, prompt: Text("empty = this Mac, or user@host / hostname / IP"))
            Text("SSH reads no ~/.ssh/config and connects on default port 22: enter user@host, a hostname, or an IP directly, using a default key or ssh-agent and an already-trusted host key (e.g. ~/.ssh/known_hosts).")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Log path", text: $draft.path, prompt: Text("/path/to/runner.log"))
            TextField("Holding when", text: $draft.holdPattern)
            TextField("Cleared when", text: $draft.clearPattern)
            Text("Patterns are case-insensitive regular expressions. The runner is holding when the latest line that matches either pattern matches “Holding when”. Changes apply when you click Save.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if let problem {
                    Text(problem).font(.caption).foregroundStyle(.red)
                } else if changed {
                    Text("Not saved").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Revert", action: revert)
                    .disabled(!changed)
                Button("Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!changed || problem != nil)
            }
        }
        .formStyle(.grouped)
    }
}

private struct GeneralSettings: View {
    @Bindable var store: DashboardStore
    /// The system's login-item state is the truth; this mirrors it.
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var loginError: String?
    /// Staged `gh` path edits: typing never activates or persists an executable until Save.
    @State private var ghPathDraft = GHPathDraft(saved: "")

    var body: some View {
        let ghProblem = ghPathDraft.saveProblem()
        Form {
            Toggle("Launch at login", isOn: Binding(
                get: { loginStatus == .enabled || loginStatus == .requiresApproval },
                set: { on in
                    do {
                        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                        loginError = nil
                    } catch {
                        loginError = error.localizedDescription
                    }
                    loginStatus = SMAppService.mainApp.status
                }))
            if loginStatus == .requiresApproval {
                HStack {
                    Text("Allow it in System Settings → General → Login Items.").font(.caption).foregroundStyle(.orange)
                    Button("Open") { SMAppService.openSystemSettingsLoginItems() }
                }
            }
            if loginStatus == .notFound {
                Text("macOS can't find this app as a login item. Move it to Applications and try again.")
                    .font(.caption).foregroundStyle(.red)
            }
            if let loginError { Text(loginError).font(.caption).foregroundStyle(.red) }
            Toggle("Notify when something goes red", isOn: $store.settings.notify)
            Text("A runner holding, jobs no runner can take, or a job queued over 10 minutes. Each notifies once; a holding runner notifies again when its log shows it cleared.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Picker("Refresh every", selection: $store.settings.refreshSeconds) {
                ForEach(AppSettings.refreshChoices, id: \.self) { Text("\($0) seconds").tag($0) }
            }
            TextField("gh path", text: $ghPathDraft.draft, prompt: Text("found automatically"))
            LabeledContent("gh in use", value: ghPathDraft.effectiveExecutable() ?? "not found")
            HStack {
                if let ghProblem {
                    Text(ghProblem).font(.caption).foregroundStyle(.red)
                } else if ghPathDraft.isChanged {
                    Text("Not saved").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Revert") { ghPathDraft.revert() }
                    .disabled(!ghPathDraft.isChanged)
                Button("Save") {
                    if let committed = ghPathDraft.commit() {
                        store.settings.ghPath = committed
                    }
                }
                .disabled(!ghPathDraft.isChanged || ghProblem != nil)
            }
            if !store.ambiguousDisabledRunners.isEmpty {
                Section("Disabled runners needing a repo") {
                    ForEach(store.ambiguousDisabledRunners.keys.sorted(), id: \.self) { name in
                        let repos = store.ambiguousDisabledRunners[name] ?? []
                        HStack {
                            Text(name).font(.callout.monospaced())
                            Spacer()
                            ForEach(repos, id: \.self) { repo in
                                Button("Use \(repo)") { store.assignDisabledRunner(name, toRepo: repo) }
                                    .controlSize(.small)
                            }
                        }
                    }
                }
            }
            Section {
                Text("CI Dashboard only reads. It never cancels or re-runs jobs, and never changes runners or repo settings. It uses your signed-in GitHub CLI, so it holds no token of its own.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            loginStatus = SMAppService.mainApp.status
            ghPathDraft.sync(saved: store.settings.ghPath)
        }
        .onChange(of: store.settings.ghPath) { _, newValue in
            ghPathDraft.sync(saved: newValue)
        }
        // Approving or removing the login item happens in System Settings: re-read it when you come back.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginStatus = SMAppService.mainApp.status
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            loginStatus = SMAppService.mainApp.status
        }
    }
}
