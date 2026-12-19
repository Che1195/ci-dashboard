import Foundation

struct CommandResult: Sendable {
    let status: Int32
    let stdout: Data
    let stderr: Data
    let timedOut: Bool
}

protocol CommandRunning: Sendable {
    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) async throws -> CommandResult
}

/// Runs a command with no stdin and collects its output. Always returns within about `timeout + 3` seconds:
/// SIGTERM at the deadline, SIGKILL 2 s later, and a hard stop that gives up on pipes a descendant keeps open.
///
/// Cancelling the Swift task that awaits `run` ends the child the same way, at once: SIGTERM, SIGKILL 2 s later if
/// it is still running, and `run` throws `CancellationError` once the child is gone (within about 3 s). A task
/// cancelled before the child starts launches nothing.
struct ProcessRunner: CommandRunning {
    static let killGrace: TimeInterval = 2
    static let pipeGrace: TimeInterval = 1

    /// GUI apps start with a minimal PATH; gh and ssh helpers live in these.
    static let searchPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    /// What ssh may see of the app's environment: enough to find the user's keys and agent, nothing else, so a
    /// `SendEnv` line in the user's ssh config can't pass a GitHub token or other secret to a runner host.
    static let sshEnvironmentNames: Set<String> = ["HOME", "USER", "LOGNAME", "SSH_AUTH_SOCK", "TMPDIR", "LANG"]

    /// What gh may see of the app's environment: user/config paths, documented GitHub CLI auth/host settings,
    /// locale, and standard proxy/TLS variables. Unrelated secrets in the parent environment are omitted.
    static let ghEnvironmentNames: Set<String> = [
        "HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE",
        "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME",
        "GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN",
        "GH_HOST", "GH_CONFIG_DIR", "GH_DEBUG",
        "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "ALL_PROXY",
        "http_proxy", "https_proxy", "no_proxy", "all_proxy",
        "SSL_CERT_FILE", "SSL_CERT_DIR",
    ]

    static func environment(for executable: String, inherited: [String: String]) -> [String: String] {
        if (executable as NSString).lastPathComponent == "ssh" {
            var env = inherited.filter { sshEnvironmentNames.contains($0.key) }
            env["PATH"] = searchPath
            return env
        }
        var env = inherited.filter { ghEnvironmentNames.contains($0.key) }
        env["PATH"] = searchPath
        env["GH_PROMPT_DISABLED"] = "1"
        env["NO_COLOR"] = "1"
        // Never page output through a helper, never pretend to be a terminal, and send no usage telemetry.
        env["GH_PAGER"] = "cat"
        env["PAGER"] = "cat"
        env["GH_FORCE_TTY"] = nil
        env["GH_TELEMETRY"] = "false"
        env["GH_NO_UPDATE_NOTIFIER"] = "1"
        return env
    }

    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) async throws -> CommandResult {
        try Task.checkCancellation()
        let state = RunState()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Cancelled before the child started: `begin` has thrown for us, and nothing is launched.
                guard state.begin(continuation) else { return }
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                process.environment = Self.environment(for: executable, inherited: ProcessInfo.processInfo.environment)
                let out = Pipe(), err = Pipe()
                process.standardOutput = out
                process.standardError = err
                process.standardInput = FileHandle.nullDevice
                state.handles = [out.fileHandleForReading, err.fileHandleForReading]

                out.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    if data.isEmpty { handle.readabilityHandler = nil; state.streamEnded(stdout: true) }
                    else { state.append(data, stdout: true) }
                }
                err.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    if data.isEmpty { handle.readabilityHandler = nil; state.streamEnded(stdout: false) }
                    else { state.append(data, stdout: false) }
                }
                // Strong captures below keep `state` alive until it resumes the continuation; it then drops its
                // handles and buffers, so a late timer only holds an empty object.
                process.terminationHandler = { p in
                    state.exited(p.terminationStatus)
                    // A descendant may keep a pipe open after the child exits; don't wait for it forever.
                    DispatchQueue.global().asyncAfter(deadline: .now() + Self.pipeGrace) { state.finish() }
                }

                do {
                    try process.run()
                } catch {
                    state.fail(error)
                    return
                }
                let pid = process.processIdentifier
                // From here a cancellation signals the child; one that arrived while it was starting does so now.
                state.started(pid)
                // Signals go to our child only until its termination handler has run (checked under the lock that
                // handler takes). Foundation reaps the child just before calling the handler, so the window in which
                // a signal could reach a recycled PID is microseconds, and PID reuse inside it is not realistic.
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    guard !state.isFinished else { return }
                    state.markTimedOut()
                    state.signalIfRunning(pid, SIGTERM)
                    DispatchQueue.global().asyncAfter(deadline: .now() + Self.killGrace) {
                        state.signalIfRunning(pid, SIGKILL)
                    }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout + Self.killGrace + Self.pipeGrace) {
                    state.finish()
                }
            }
        } onCancel: {
            state.cancel()
        }
    }
}

/// Collects output and resumes the continuation exactly once.
private final class RunState: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<CommandResult, Error>?
    private var out = Data(), err = Data()
    private var outDone = false, errDone = false
    private var status: Int32?
    private var timedOut = false
    /// The awaiting task was cancelled: the child is ended and the run throws instead of returning a result.
    private var cancelled = false
    /// The child, once it has started.
    private var pid: pid_t?
    var handles: [FileHandle] = []

    /// Takes the continuation to resume. False when the task was cancelled first: it has been resumed (throwing)
    /// already, and the caller must not start the child.
    func begin(_ continuation: CheckedContinuation<CommandResult, Error>) -> Bool {
        let go: Bool = lock.withLock {
            if cancelled { return false }
            self.continuation = continuation
            return true
        }
        if !go { continuation.resume(throwing: CancellationError()) }
        return go
    }

    /// Records the running child. If the task was cancelled while the child was starting, ends it now.
    func started(_ pid: pid_t) {
        let endNow: Bool = lock.withLock {
            self.pid = pid
            return cancelled
        }
        if endNow { terminate(pid) }
    }

    /// The awaiting task was cancelled (called from the cancellation handler, on any thread, at most once).
    func cancel() {
        let running: pid_t? = lock.withLock {
            cancelled = true
            return pid
        }
        if let running { terminate(running) }
    }

    /// SIGTERM now, SIGKILL after `killGrace` if the child is still running, and a hard stop for pipes a descendant
    /// keeps open. The continuation resumes on the usual path, once the child is really gone.
    private func terminate(_ pid: pid_t) {
        signalIfRunning(pid, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + ProcessRunner.killGrace) {
            self.signalIfRunning(pid, SIGKILL)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + ProcessRunner.killGrace + ProcessRunner.pipeGrace) {
            self.finish()
        }
    }

    var isFinished: Bool { lock.withLock { continuation == nil } }

    /// Sends `signal` to the child only if it hasn't been reaped yet.
    func signalIfRunning(_ pid: pid_t, _ signal: Int32) {
        lock.withLock { if status == nil { kill(pid, signal) } }
    }

    static let maxBytes = 8 * 1024 * 1024
    private var overflow = false

    /// Keeps at most `maxBytes` per stream; anything beyond marks the result incomplete.
    func append(_ data: Data, stdout: Bool) {
        lock.withLock {
            guard continuation != nil else { return }
            let current = stdout ? out.count : err.count
            let room = max(0, Self.maxBytes - current)
            if data.count > room { overflow = true }
            let kept = data.prefix(room)
            if stdout { out.append(kept) } else { err.append(kept) }
        }
    }
    func markTimedOut() { lock.withLock { timedOut = true } }

    func streamEnded(stdout: Bool) {
        lock.withLock { if stdout { outDone = true } else { errDone = true } }
        finishIfComplete()
    }

    func exited(_ code: Int32) {
        lock.withLock { status = code }
        finishIfComplete()
    }

    private func finishIfComplete() {
        let complete = lock.withLock { status != nil && outDone && errDone }
        if complete { finish() }
    }

    /// Resume with whatever has been collected (a cancelled run throws instead). Safe to call any number of times.
    func finish() {
        let (c, result): (CheckedContinuation<CommandResult, Error>?, Result<CommandResult, Error>) = lock.withLock {
            let c = continuation
            continuation = nil
            if cancelled { return (c, .failure(CancellationError())) }
            // Output cut short (no exit, or a stream still open) is never reported as a clean result.
            let incomplete = status == nil || !outDone || !errDone || overflow
            return (c, .success(CommandResult(status: status ?? -1, stdout: out, stderr: err,
                                              timedOut: timedOut || incomplete)))
        }
        guard let c else { return }
        releaseHandles()
        c.resume(with: result)
    }

    func fail(_ error: Error) {
        let c: CheckedContinuation<CommandResult, Error>? = lock.withLock {
            let c = continuation
            continuation = nil
            return c
        }
        releaseHandles()
        c?.resume(throwing: error)
    }

    private func releaseHandles() {
        let hs: [FileHandle] = lock.withLock {
            let hs = handles
            handles = []
            out = Data()
            err = Data()
            return hs
        }
        // Only stop the handlers. Closing here could race a read callback that's already running (a read on a closed
        // descriptor raises); each handle closes its descriptor when its last reference goes.
        for h in hs { h.readabilityHandler = nil }
    }
}
