import Darwin
import Foundation

// MARK: - Host settings

/// One Mac in the CI fleet. Runners whose names start with one of `runnerPrefixes` belong to it.
struct HostConfig: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var name = ""
    /// Empty = this Mac; otherwise an SSH target: `user@host`, a hostname or an address (never a ~/.ssh/config
    /// alias: telemetry runs ssh with `-F /dev/null`).
    var host = ""
    var runnerPrefixes: [String] = []
    /// Free space on `/` under this many GB (10^9 bytes) raises an alert.
    var diskFloorGB = 0
    /// What the Mac does, for people: "Primary CI".
    var role = ""

    init(id: UUID = UUID(), name: String, host: String, runnerPrefixes: [String], diskFloorGB: Int, role: String) {
        self.id = id
        self.name = name
        self.host = host
        self.runnerPrefixes = runnerPrefixes
        self.diskFloorGB = diskFloorGB
        self.role = role
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        runnerPrefixes = try c.decodeIfPresent([String].self, forKey: .runnerPrefixes) ?? []
        diskFloorGB = try c.decodeIfPresent(Int.self, forKey: .diskFloorGB) ?? 0
        role = try c.decodeIfPresent(String.self, forKey: .role) ?? ""
    }

    var isLocal: Bool { host.trimmingCharacters(in: .whitespaces).isEmpty }

    /// The fleet as first set up: seeded into settings saved before hosts existed.
    static let defaults: [HostConfig] = [
        HostConfig(id: UUID(uuidString: "6F0C2A43-5D1B-4C8E-9A71-0E5B1D2C3A01")!, name: "M5 Ultra", host: "10.10.10.2",
                   runnerPrefixes: ["studio-ultra-"], diskFloorGB: 150, role: "Primary CI"),
        HostConfig(id: UUID(uuidString: "6F0C2A43-5D1B-4C8E-9A71-0E5B1D2C3A02")!, name: "M5 Max", host: "",
                   runnerPrefixes: ["studio-max-", "studio-"], diskFloorGB: 120, role: "Workstation · Burst Web"),
        HostConfig(id: UUID(uuidString: "6F0C2A43-5D1B-4C8E-9A71-0E5B1D2C3A03")!, name: "Mac Mini",
                   host: "ches-mac-mini.local", runnerPrefixes: ["mini-"], diskFloorGB: 30, role: "PR iOS Appliance"),
    ]

    /// Trimmed, with empty prefixes dropped: what Save stores.
    /// The prefixes typed into Settings: comma-separated, trimmed, blanks dropped. The text field keeps what was typed.
    static func prefixes(from text: String) -> [String] {
        text.split(separator: ",", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    static func prefixesText(_ prefixes: [String]) -> String { prefixes.joined(separator: ", ") }

    /// Whether the Settings editor holds something Save or Revert would change: a draft that differs from the
    /// saved host, or prefix text that isn't how the saved prefixes are written. The text counts on its own
    /// because a trailing comma changes what is typed but not the list ("a," is still ["a"]).
    static func isEdited(draft: HostConfig, saved: HostConfig, prefixesText text: String) -> Bool {
        draft != saved || text != prefixesText(saved.runnerPrefixes)
    }

    func cleaned() -> HostConfig {
        var c = self
        c.name = name.trimmingCharacters(in: .whitespaces)
        c.host = host.trimmingCharacters(in: .whitespaces)
        c.role = role.trimmingCharacters(in: .whitespaces)
        c.runnerPrefixes = runnerPrefixes.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return c
    }

    /// Why this host can't be saved as it stands, or nil.
    var saveProblem: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "Give the Mac a name." }
        if !isLocal && !TelemetryReader.isSafeHost(host.trimmingCharacters(in: .whitespaces)) {
            return "SSH target may only use letters, digits and . _ - @ :"
        }
        if diskFloorGB < 0 { return "Disk floor can't be negative." }
        return nil
    }
}

// MARK: - Telemetry

enum ThermalLevel: String, Sendable, Equatable, Comparable {
    case nominal, fair, serious, critical

    var label: String { rawValue.capitalized }

    private var rank: Int { [.nominal, .fair, .serious, .critical].firstIndex(of: self)! }
    static func < (a: Self, b: Self) -> Bool { a.rank < b.rank }

    init(_ state: ProcessInfo.ThermalState) {
        switch state {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .serious
        }
    }

    /// `notifyutil -g com.apple.system.thermalpressurelevel`: 0 nominal, 1 moderate, 2 heavy, 3 trapping. Anything
    /// else is not a reading this app understands, so it is nil (never a made-up Critical).
    init?(pressureLevel: Int) {
        switch pressureLevel {
        case 0: self = .nominal
        case 1: self = .fair
        case 2: self = .serious
        case 3: self = .critical
        default: return nil
        }
    }

    static let pressureKey = "com.apple.system.thermalpressurelevel"

    /// Exactly `com.apple.system.thermalpressurelevel N` with N in 0...3; nil for an error message or anything else.
    init?(notifyutilLine line: String) {
        let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard fields.count == 2, fields[0] == Self.pressureKey, let n = Int(fields[1]) else { return nil }
        self.init(pressureLevel: n)
    }
}

/// One reading of a Mac's health. Every field is optional: a Mac that hides one still shows the rest.
struct HostTelemetry: Sendable, Equatable {
    var at: Date
    var cores: Int?
    var cpuPercent: Double?
    var load1: Double?
    var memTotalBytes: UInt64?
    var memUsedBytes: UInt64?
    /// kern.memorystatus_level: what `memory_pressure` calls "System-wide memory free percentage".
    var memFreePercent: Int?
    var diskFreeBytes: UInt64?
    var diskTotalBytes: UInt64?
    var thermal: ThermalLevel?
    var dieAvgC: Double?
    var diePeakC: Double?
    var dieSensorCount: Int?

    init(at: Date, cores: Int? = nil, cpuPercent: Double? = nil, load1: Double? = nil, memTotalBytes: UInt64? = nil,
         memUsedBytes: UInt64? = nil, memFreePercent: Int? = nil, diskFreeBytes: UInt64? = nil,
         diskTotalBytes: UInt64? = nil, thermal: ThermalLevel? = nil, dieAvgC: Double? = nil, diePeakC: Double? = nil, dieSensorCount: Int? = nil) {
        self.at = at
        self.cores = cores
        self.cpuPercent = cpuPercent
        self.load1 = load1
        self.memTotalBytes = memTotalBytes
        self.memUsedBytes = memUsedBytes
        self.memFreePercent = memFreePercent
        self.diskFreeBytes = diskFreeBytes
        self.diskTotalBytes = diskTotalBytes
        self.thermal = thermal
        self.dieAvgC = dieAvgC
        self.diePeakC = diePeakC
        self.dieSensorCount = dieSensorCount
    }

    var diskFreeGB: Double? { diskFreeBytes.map { Double($0) / 1e9 } }

    /// Activity Monitor's "Memory Used": app memory (anonymous minus purgeable) + wired + compressed. nil when the
    /// page counts are too large to add up (damaged output), instead of trapping.
    static func memoryUsed(anonymous: UInt64, purgeable: UInt64, wired: UInt64, compressor: UInt64, pageSize: UInt64)
        -> UInt64? {
        let (withWired, o1) = anonymous.subtractingClamped(purgeable).addingReportingOverflow(wired)
        let (pages, o2) = withWired.addingReportingOverflow(compressor)
        let (bytes, o3) = pages.multipliedReportingOverflow(by: pageSize)
        return o1 || o2 || o3 ? nil : bytes
    }

    /// `df -k` kilobytes as bytes; nil when that would overflow.
    static func kilobytes(_ kb: UInt64) -> UInt64? {
        let (bytes, overflow) = kb.multipliedReportingOverflow(by: 1024)
        return overflow ? nil : bytes
    }
}

private extension UInt64 {
    func subtractingClamped(_ other: UInt64) -> UInt64 { self > other ? self - other : 0 }
}

/// What the dashboard knows about one Mac now.
struct HostStatus: Sendable, Equatable, Identifiable {
    var id: UUID { config.id }
    var config: HostConfig
    /// The latest reading that worked (kept while the Mac is unreachable, for context).
    var telemetry: HostTelemetry?
    /// Why the latest attempt failed (SSH unreachable, timed out); nil when it worked.
    var error: String?
    var lastAttempt: Date?

    /// The latest attempt worked, so disk and thermal readings are current.
    var isCurrent: Bool { error == nil && telemetry != nil }
}

/// A rolling 15-minute window of CPU % and die °C, in memory only.
struct MetricHistory: Sendable, Equatable {
    struct Sample: Sendable, Equatable {
        let at: Date
        let cpu: Double?
        let temp: Double?
    }

    static let window: TimeInterval = 15 * 60
    /// Enough for one sample every 5 s over the window; older ones go first.
    static let capacity = 180

    private(set) var samples: [Sample] = []

    mutating func append(_ t: HostTelemetry) {
        // A reading no newer than the last adds nothing.
        if let last = samples.last, t.at <= last.at { return }
        samples.append(Sample(at: t.at, cpu: t.cpuPercent, temp: t.diePeakC ?? t.dieAvgC))
        let cutoff = t.at.addingTimeInterval(-Self.window)
        samples.removeAll { $0.at < cutoff }
        if samples.count > Self.capacity { samples.removeFirst(samples.count - Self.capacity) }
    }
}

// MARK: - Parsing (pure, tested)

enum TelemetryParser {
    /// Parses the remote script's output (see `TelemetryReader.remoteScript`). Lines it doesn't know are skipped, so a
    /// Mac missing one tool still reports the rest. nil when nothing at all was recognised.
    static func parseRemote(_ text: String, at: Date) -> HostTelemetry? {
        var t = HostTelemetry(at: at)
        var recognised = false
        var pageSize: UInt64 = 16384
        var vm: [String: UInt64] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Mach Virtual Memory Statistics"),
               let size = line.split(separator: " ").compactMap({ UInt64($0) }).first {
                // A page size of 0 would make every memory figure 0: keep the default instead.
                if size > 0 { pageSize = size }
                continue
            }
            if let colon = line.firstIndex(of: ":"), !line.contains("=") {
                let key = line[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                let value = line[line.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: ". "))
                if let n = UInt64(value) { vm[key] = n }
                continue
            }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq])
            let value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            switch key {
            case "cores":
                if let n = Int(value), n > 0 { t.cores = n; recognised = true }
            case "memsize":
                if let n = UInt64(value), n > 0 { t.memTotalBytes = n; recognised = true }
            case "memfree":
                if let n = Int(value), (0...100).contains(n) { t.memFreePercent = n; recognised = true }
            case "load":
                // `{ 3.22 4.92 7.83 }`
                // Only the first token is the 1-minute load: an unreadable one is no reading, never the 5-minute
                // value moved up a slot.
                let rest = value.trimmingCharacters(in: CharacterSet(charactersIn: "{} \t"))
                guard let firstToken = rest.split(whereSeparator: \.isWhitespace).first,
                      let first = Double(firstToken), first.isFinite, first >= 0 else { break }
                t.load1 = first
                recognised = true
            case "therm":
                // `com.apple.system.thermalpressurelevel 0`; an error message from notifyutil is not a level.
                if let level = ThermalLevel(notifyutilLine: value) {
                    t.thermal = level
                    recognised = true
                }
            case "disk":
                // A `df -k /` row: filesystem, 1K-blocks, used, available, …
                let fields = value.split(whereSeparator: { $0 == " " || $0 == "\t" })
                if fields.count >= 4, let kb = UInt64(fields[3]), let free = HostTelemetry.kilobytes(kb) {
                    t.diskFreeBytes = free
                    if let total = UInt64(fields[1]), total >= kb, let totalBytes = HostTelemetry.kilobytes(total) {
                        t.diskTotalBytes = totalBytes
                    }
                    recognised = true
                }
            case "cpu":
                if let p = Double(value), p.isFinite, (0...100).contains(p) { t.cpuPercent = p; recognised = true }
            case "tdie":
                // `avg,max,count`
                let parts = value.split(separator: ",").map(String.init)
                if parts.count >= 2, let avg = Double(parts[0]), let peak = Double(parts[1]),
                   validDie(avg), validDie(peak) {
                    t.dieAvgC = avg
                    t.diePeakC = peak
                    t.dieSensorCount = parts.count > 2 ? Int(parts[2]) : nil
                    recognised = true
                }
            default: continue
            }
        }
        if let anon = vm["Anonymous pages"], let wired = vm["Pages wired down"],
           let compressor = vm["Pages occupied by compressor"],
           let used = HostTelemetry.memoryUsed(anonymous: anon, purgeable: vm["Pages purgeable"] ?? 0,
                                               wired: wired, compressor: compressor, pageSize: pageSize) {
            t.memUsedBytes = used
            recognised = true
        }
        return recognised ? t : nil
    }

    /// A die sensor reading worth believing (the same bounds the probe uses).
    static func validDie(_ c: Double) -> Bool { c.isFinite && c > 5 && c < 125 }

    /// Average and peak of the readings worth believing; nil when none are.
    static func dieSummary(_ readings: [Double]) -> (avg: Double, peak: Double, count: Int)? {
        let good = readings.filter(validDie)
        guard let peak = good.max() else { return nil }
        return (good.reduce(0, +) / Double(good.count), peak, good.count)
    }

    /// CPU busy % between two `HOST_CPU_LOAD_INFO` tick samples (user, system, idle, nice). The kernel's counters
    /// are 32-bit, so a later sample below an earlier one has wrapped: the difference is taken modulo 2^32.
    static func cpuPercent(_ a: [UInt64], _ b: [UInt64]) -> Double? {
        guard a.count == 4, b.count == 4 else { return nil }
        let d: [UInt64] = zip(a, b).map { x, y in
            if y >= x { return y - x }
            guard x <= UInt64(UInt32.max), y <= UInt64(UInt32.max) else { return 0 }
            return UInt64(UInt32(truncatingIfNeeded: y) &- UInt32(truncatingIfNeeded: x))
        }
        let total = d.reduce(0, +)
        guard total > 0 else { return nil }
        return 100 * Double(total - d[2]) / Double(total)
    }
}

// MARK: - Reading (I/O)

enum TelemetryReader {
    /// ssh's own limit. `ProcessRunner` stops it by `sshTimeout + 3` s at worst (2 s kill grace, 1 s pipe grace).
    static let sshTimeout: TimeInterval = 4
    /// Every host read returns within this, whatever ssh does: past the runner's worst case, so a slow but
    /// finishing ssh reports its own error rather than a bare "timed out".
    static let deadline: TimeInterval = 9
    /// The longest ssh error text shown to people.
    static let errorLimit = 160

    /// Letters, digits and `. _ - @ :` only, not starting with `-`: never an option, never shell syntax.
    static func isSafeHost(_ host: String) -> Bool {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-@:"))
        return !host.isEmpty && !host.hasPrefix("-") && host.count <= 253
            && host.unicodeScalars.allSatisfy { $0.isASCII && allowed.contains($0) }
    }

    /// Reads die temperatures through IOKit's HID event system and CPU ticks through `host_statistics`, with the
    /// macOS-bundled Python 3 (no install, no sudo). Contains no single quote, so it can sit inside one.
    static let pythonProbe = #"""
import ctypes as C, time
L=C.CDLL
cf=L("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
io=L("/System/Library/Frameworks/IOKit.framework/IOKit")
lc=L("/usr/lib/libSystem.B.dylib")
lc.mach_host_self.restype=C.c_uint
H=lc.mach_host_self()
def ticks():
    b=(C.c_uint*4)();n=C.c_uint(4)
    if lc.host_statistics(H,3,b,C.byref(n)):return None
    return list(b)
a=ticks();time.sleep(0.2);b=ticks()
lc.mach_port_deallocate.argtypes=[C.c_uint,C.c_uint]
lc.mach_port_deallocate(C.c_uint.in_dll(lc,"mach_task_self_").value,H)
if a and b:
    d=[(y-x)&0xffffffff for x,y in zip(a,b)];t=sum(d)
    if t>0:print("cpu=%.1f"%(100.0*(t-d[2])/t))
V=C.c_void_p
for f,r,g in [("CFStringCreateWithCString",V,[V,C.c_char_p,C.c_uint]),("CFNumberCreate",V,[V,C.c_int,V]),("CFDictionaryCreate",V,[V,V,V,C.c_long,V,V]),("CFArrayGetCount",C.c_long,[V]),("CFArrayGetValueAtIndex",V,[V,C.c_long]),("CFGetTypeID",C.c_ulong,[V]),("CFStringGetTypeID",C.c_ulong,[]),("CFStringGetCString",C.c_bool,[V,C.c_char_p,C.c_long,C.c_uint]),("CFRelease",None,[V])]:
    h=getattr(cf,f);h.restype=r;h.argtypes=g
for f,r,g in [("IOHIDEventSystemClientCreate",V,[V]),("IOHIDEventSystemClientSetMatching",None,[V,V]),("IOHIDEventSystemClientCopyServices",V,[V]),("IOHIDServiceClientCopyProperty",V,[V,V]),("IOHIDServiceClientCopyEvent",V,[V,C.c_uint32,V,C.c_uint32]),("IOHIDEventGetFloatValue",C.c_double,[V,C.c_int32])]:
    h=getattr(io,f);h.restype=r;h.argtypes=g
R=[]
def own(x):
    if x:R.append(x)
    return x
s=lambda x:own(cf.CFStringCreateWithCString(None,x,0x08000100))
def num(v):
    i=C.c_int(v);return own(cf.CFNumberCreate(None,9,C.byref(i)))
ts=[]
try:
    k0=s(b"PrimaryUsagePage");k1=s(b"PrimaryUsage");v0=num(0xff00);v1=num(5);m=None
    if k0 and k1 and v0 and v1:
        k=(V*2)(k0,k1);v=(V*2)(v0,v1)
        m=own(cf.CFDictionaryCreate(None,k,v,2,C.addressof(V.in_dll(cf,"kCFTypeDictionaryKeyCallBacks")),C.addressof(V.in_dll(cf,"kCFTypeDictionaryValueCallBacks"))))
    cl=own(io.IOHIDEventSystemClientCreate(None))
    P=s(b"Product");ST=cf.CFStringGetTypeID();buf=C.create_string_buffer(256)
    if cl and m and P:
        io.IOHIDEventSystemClientSetMatching(cl,m)
        sv=own(io.IOHIDEventSystemClientCopyServices(cl))
        for i in range(cf.CFArrayGetCount(sv) if sv else 0):
            x=cf.CFArrayGetValueAtIndex(sv,i)
            if not x:continue
            p=io.IOHIDServiceClientCopyProperty(x,P)
            if not p:continue
            try:ok=cf.CFGetTypeID(p)==ST and cf.CFStringGetCString(p,buf,256,0x08000100)
            finally:cf.CFRelease(p)
            if not ok or b"tdie" not in buf.value.lower():continue
            e=io.IOHIDServiceClientCopyEvent(x,15,None,0)
            if not e:continue
            try:t=io.IOHIDEventGetFloatValue(e,15<<16)
            finally:cf.CFRelease(e)
            if 5<t<125:ts.append(t)
finally:
    for o in reversed(R):cf.CFRelease(o)
if ts:print("tdie=%.1f,%.1f,%d"%(sum(ts)/len(ts),max(ts),len(ts)))
"""#

    /// One read-only command per host: `sysctl`, `df`, `vm_stat`, `notifyutil -g` and the Python probe (only when
    /// the developer tools are installed, so a bare Mac never shows an install prompt). Fixed text: nothing from
    /// settings is ever put into it.
    static let remoteScript: String = [
        "echo cores=$(/usr/sbin/sysctl -n hw.ncpu)",
        "echo memsize=$(/usr/sbin/sysctl -n hw.memsize)",
        "echo memfree=$(/usr/sbin/sysctl -n kern.memorystatus_level)",
        "echo load=$(/usr/sbin/sysctl -n vm.loadavg)",
        "echo therm=$(/usr/bin/notifyutil -g com.apple.system.thermalpressurelevel)",
        "echo disk=$(/bin/df -k / | /usr/bin/tail -n 1)",
        "/usr/bin/vm_stat",
        "/usr/bin/xcode-select -p >/dev/null 2>&1 && /usr/bin/python3 -I -B -S -c '\(pythonProbe)'",
        "exit 0",
    ].joined(separator: "\n")

    /// The exact ssh arguments: no config file at all, batch mode, a connect timeout, only already-trusted host
    /// keys, no forwarding, and `--` before the host. `-F /dev/null` comes first: neither `~/.ssh/config` nor the
    /// system-wide ssh_config is read, so nothing in them (a `Match exec` hook above all, which ssh runs while it
    /// parses the file, before any `-o` could stop it) can execute on a poll. The `-o` options stay as a second
    /// layer: the same hardening as `LogReader.sshArguments`, plus known_hosts is never written (`CheckHostIP=no`,
    /// `UpdateHostKeys=no`) and no command option runs (`KnownHostsCommand`, `ProxyCommand`, `LocalCommand`).
    /// So aliases, users and keys named in ~/.ssh/config do not apply: the target is `user@host`, a hostname or an
    /// address, and the key is a default identity file or one already in the ssh agent.
    static func sshArguments(host: String) -> [String] {
        ["-F", "/dev/null",
         "-o", "BatchMode=yes", "-o", "ConnectTimeout=3", "-o", "ClearAllForwardings=yes",
         "-o", "PermitLocalCommand=no", "-o", "LocalCommand=none", "-o", "ProxyCommand=none",
         "-o", "KnownHostsCommand=none", "-o", "CheckHostIP=no",
         "-o", "ForwardAgent=no", "-o", "ForwardX11=no",
         "-o", "GSSAPIDelegateCredentials=no",
         "-o", "UpdateHostKeys=no", "-o", "StrictHostKeyChecking=yes",
         "-o", "ForkAfterAuthentication=no", "-o", "ControlMaster=no", "-o", "ControlPath=none",
         "-T", "--", host, remoteScript]
    }

    /// Reads every host at once; each returns within `deadline`, so one slow Mac never holds up the others. A Mac
    /// whose last read is still running past its deadline is not read again until that read ends (see `inFlight`).
    /// Hosts that name the same target (two entries for this Mac, or for one SSH target) share a single read per
    /// pass, so they never collide with each other in `inFlight`.
    static func readAll(_ hosts: [HostConfig], runner: CommandRunning,
                        inFlight: InFlightSet = InFlightSet()) async -> [UUID: Result<HostTelemetry, TelemetryError>] {
        var groups: [(target: HostConfig, ids: [UUID])] = []
        var index: [String: Int] = [:]
        for host in hosts {
            let key = inFlightKey(host)
            if let i = index[key] {
                groups[i].ids.append(host.id)
            } else {
                index[key] = groups.count
                groups.append((host, [host.id]))
            }
        }
        return await withTaskGroup(of: ([UUID], Result<HostTelemetry, TelemetryError>).self) { group in
            for (target, ids) in groups {
                group.addTask { (ids, await readWithDeadline(target, runner: runner, inFlight: inFlight)) }
            }
            var out: [UUID: Result<HostTelemetry, TelemetryError>] = [:]
            for await (ids, result) in group {
                for id in ids { out[id] = result }
            }
            return out
        }
    }

    /// The key a read is deduplicated on: the SSH target, or this Mac.
    static func inFlightKey(_ host: HostConfig) -> String {
        host.isLocal ? "local" : "ssh:" + host.host.trimmingCharacters(in: .whitespaces)
    }

    static func readWithDeadline(_ host: HostConfig, runner: CommandRunning,
                                 inFlight: InFlightSet = InFlightSet()) async -> Result<HostTelemetry, TelemetryError> {
        let key = inFlightKey(host)
        // A read abandoned at its deadline may still be running: never stack a second ssh on top of it.
        guard inFlight.insert(key) else {
            return .failure(host.isLocal ? .localUnavailable("previous read still running")
                                         : .unreachable("previous read still running"))
        }
        return await withCheckedContinuation { continuation in
            let once = OnceBox(continuation)
            Task.detached {
                let result = await read(host, runner: runner)
                inFlight.remove(key)
                once.resume(result)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + deadline) {
                once.resume(.failure(host.isLocal ? .localUnavailable("timed out") : .unreachable("timed out")))
            }
        }
    }

    static func read(_ host: HostConfig, runner: CommandRunning) async -> Result<HostTelemetry, TelemetryError> {
        if host.isLocal { return .success(await LocalTelemetry.readOffPool()) }
        let target = host.host.trimmingCharacters(in: .whitespaces)
        guard isSafeHost(target) else { return .failure(.invalidHost) }
        let result: CommandResult
        do {
            result = try await runner.run("/usr/bin/ssh", sshArguments(host: target), timeout: sshTimeout)
        } catch {
            return .failure(.unreachable(error.localizedDescription))
        }
        if result.timedOut { return .failure(.unreachable("SSH timed out")) }
        // 255 is ssh's own failure (no route, refused, key not trusted); anything else ran the script.
        if result.status == 255 { return .failure(.unreachable(sshError(result.stderr))) }
        guard let t = TelemetryParser.parseRemote(String(decoding: result.stdout, as: UTF8.self), at: Date()) else {
            return .failure(.unreadable)
        }
        return .success(t)
    }
}

extension TelemetryReader {
    /// ssh's last non-blank stderr line, made safe to show: control and format characters (terminal escapes,
    /// bidi overrides) removed, whitespace collapsed and the length capped. "ssh failed" when nothing is left.
    static func sshError(_ stderr: Data) -> String {
        let text = String(decoding: stderr.suffix(8192), as: UTF8.self)
        let last = text.split(whereSeparator: \.isNewline)
            .last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map(String.init) ?? ""
        let unsafe = CharacterSet.controlCharacters.union(.illegalCharacters)
            .union(CharacterSet(charactersIn: "\u{200B}\u{200E}\u{200F}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}\u{FEFF}"))
        var scalars = String.UnicodeScalarView()
        for scalar in last.unicodeScalars {
            scalars.append(unsafe.contains(scalar) ? " " : scalar)
        }
        let clean = String(scalars).split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        guard !clean.isEmpty else { return "ssh failed" }
        return clean.count > errorLimit ? String(clean.prefix(errorLimit)) + "…" : clean
    }
}

enum TelemetryError: Error, Equatable, Sendable {
    /// An SSH target that couldn't be read.
    case unreachable(String)
    /// This Mac's own read didn't finish (no SSH is involved).
    case localUnavailable(String)
    case invalidHost
    case unreadable

    var message: String {
        switch self {
        case .unreachable(let why): "unreachable over SSH (\(why))"
        case .localUnavailable(let why): "couldn't be read on this Mac (\(why))"
        case .invalidHost: "SSH target isn't valid"
        case .unreadable: "returned no readable telemetry"
        }
    }
}

/// Resumes a continuation once; later calls are ignored.
private final class OnceBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    init(_ continuation: CheckedContinuation<T, Never>) { self.continuation = continuation }
    func resume(_ value: T) {
        let c: CheckedContinuation<T, Never>? = lock.withLock {
            let c = continuation
            continuation = nil
            return c
        }
        c?.resume(returning: value)
    }
}

// MARK: - This Mac (native, no subprocess)

enum LocalTelemetry {
    /// `read()` on a plain global queue: `statfs`, `host_statistics` and the IOKit walk block, and the cooperative
    /// pool must not wait on them.
    static func readOffPool() async -> HostTelemetry {
        let first = await blocking { cpuTicks() }
        try? await Task.sleep(for: .milliseconds(200))
        return await blocking { sample(firstTicks: first) }
    }

    private static func blocking<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(returning: work()) }
        }
    }

    static func read() async -> HostTelemetry {
        let first = cpuTicks()
        try? await Task.sleep(for: .milliseconds(200))
        return sample(firstTicks: first)
    }

    private static func sample(firstTicks first: [UInt64]?) -> HostTelemetry {
        let second = cpuTicks()
        var t = HostTelemetry(at: Date())
        let info = ProcessInfo.processInfo
        t.cores = info.activeProcessorCount
        t.memTotalBytes = info.physicalMemory
        t.thermal = ThermalLevel(info.thermalState)
        if let a = first, let b = second { t.cpuPercent = TelemetryParser.cpuPercent(a, b) }
        var loads = [Double](repeating: 0, count: 3)
        if getloadavg(&loads, 3) == 3 { t.load1 = loads[0] }
        t.memUsedBytes = memoryUsed()
        t.memFreePercent = sysctlInt("kern.memorystatus_level").flatMap { (0...100).contains($0) ? $0 : nil }
        var fs = statfs()
        if statfs("/", &fs) == 0 {
            let free = UInt64(fs.f_bavail).multipliedReportingOverflow(by: UInt64(fs.f_bsize))
            let total = UInt64(fs.f_blocks).multipliedReportingOverflow(by: UInt64(fs.f_bsize))
            if !free.overflow { t.diskFreeBytes = free.partialValue }
            if !total.overflow { t.diskTotalBytes = total.partialValue }
        }
        if let die = TelemetryParser.dieSummary(DieTemperature.read()) {
            t.dieAvgC = die.avg
            t.diePeakC = die.peak
            t.dieSensorCount = die.count
        }
        return t
    }

    /// Calls `body` with a send right to the host port, released afterwards: every `mach_host_self()` call adds a
    /// user reference, which leaks if never deallocated.
    static func withHostPort<T>(_ body: (host_t) -> T?) -> T? {
        let host = mach_host_self()
        guard host != mach_port_t(MACH_PORT_NULL) else { return nil }
        defer { mach_port_deallocate(mach_task_self_, host) }
        return body(host)
    }

    static func cpuTicks() -> [UInt64]? {
        var load = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr: kern_return_t? = withHostPort { host in
            withUnsafeMutablePointer(to: &load) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
                }
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        let t = load.cpu_ticks
        return [UInt64(t.0), UInt64(t.1), UInt64(t.2), UInt64(t.3)]
    }

    static func memoryUsed() -> UInt64? {
        var vm = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr: kern_return_t? = withHostPort { host in
            withUnsafeMutablePointer(to: &vm) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    host_statistics64(host, HOST_VM_INFO64, $0, &count)
                }
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return HostTelemetry.memoryUsed(
            anonymous: UInt64(vm.internal_page_count), purgeable: UInt64(vm.purgeable_count),
            wired: UInt64(vm.wire_count), compressor: UInt64(vm.compressor_page_count),
            pageSize: UInt64(getpagesize()))
    }

    static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return Int(value)
    }
}

/// Die temperatures from IOKit's HID event system, looked up at run time (the functions aren't in the public
/// headers). Read-only, no privileges needed. Returns [] when any piece is missing.
enum DieTemperature {
    private typealias ClientCreate = @convention(c) (CFAllocator?) -> UnsafeMutableRawPointer?
    private typealias SetMatching = @convention(c) (UnsafeMutableRawPointer, CFDictionary) -> Void
    private typealias CopyServices = @convention(c) (UnsafeMutableRawPointer) -> Unmanaged<CFArray>?
    private typealias CopyProperty = @convention(c) (UnsafeRawPointer, CFString) -> Unmanaged<CFTypeRef>?
    /// `IOHIDServiceClientCopyEvent(service, IOHIDEventType type, IOHIDEventRef matching, IOOptionBits options)`.
    private typealias CopyEvent = @convention(c) (UnsafeRawPointer, UInt32, UnsafeRawPointer?, UInt32)
        -> UnsafeMutableRawPointer?
    private typealias GetFloat = @convention(c) (UnsafeMutableRawPointer, Int32) -> Double

    static let temperatureEvent: UInt32 = 15
    /// `IOHIDEventFieldBase(kIOHIDEventTypeTemperature)`: the event's level field.
    static let temperatureField = Int32(bitPattern: temperatureEvent << 16)

    static func read() -> [Double] {
        guard let lib = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else { return [] }
        defer { dlclose(lib) }
        func fn<T>(_ name: String, _: T.Type) -> T? {
            dlsym(lib, name).map { unsafeBitCast($0, to: T.self) }
        }
        guard let create = fn("IOHIDEventSystemClientCreate", ClientCreate.self),
              let setMatching = fn("IOHIDEventSystemClientSetMatching", SetMatching.self),
              let copyServices = fn("IOHIDEventSystemClientCopyServices", CopyServices.self),
              let copyProperty = fn("IOHIDServiceClientCopyProperty", CopyProperty.self),
              let copyEvent = fn("IOHIDServiceClientCopyEvent", CopyEvent.self),
              let getFloat = fn("IOHIDEventGetFloatValue", GetFloat.self),
              let client = create(kCFAllocatorDefault) else { return [] }
        defer { Unmanaged<AnyObject>.fromOpaque(client).release() }
        let matching = ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary
        setMatching(client, matching)
        guard let services = copyServices(client)?.takeRetainedValue() else { return [] }
        // The service pointers below are borrowed from `services`: keep the array alive until the loop ends.
        return withExtendedLifetime(services) {
            var out: [Double] = []
            for i in 0..<CFArrayGetCount(services) {
                guard let service = CFArrayGetValueAtIndex(services, i),
                      let property = copyProperty(service, "Product" as CFString)?.takeRetainedValue(),
                      CFGetTypeID(property) == CFStringGetTypeID(),
                      (property as! CFString as String).lowercased().contains("tdie"),
                      let event = copyEvent(service, temperatureEvent, nil, 0) else { continue }
                let value = getFloat(event, temperatureField)
                Unmanaged<AnyObject>.fromOpaque(event).release()
                if TelemetryParser.validDie(value) { out.append(value) }
            }
            return out
        }
    }
}
