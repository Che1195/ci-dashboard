import Darwin
import Foundation

// MARK: - Host settings

/// One Mac in the CI fleet. Runners whose names start with one of `runnerPrefixes` belong to it.
struct HostConfig: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var name = ""
    /// Empty = this Mac; otherwise an SSH host (as in ~/.ssh/config, or user@host).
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

    /// `notifyutil -g com.apple.system.thermalpressurelevel`: 0 nominal, 1 moderate, 2 heavy, 3 trapping, 4 sleeping.
    init?(pressureLevel: Int) {
        switch pressureLevel {
        case 0: self = .nominal
        case 1: self = .fair
        case 2: self = .serious
        case 3...: self = .critical
        default: return nil
        }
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

    /// Activity Monitor's "Memory Used": app memory (anonymous minus purgeable) + wired + compressed.
    static func memoryUsed(anonymous: UInt64, purgeable: UInt64, wired: UInt64, compressor: UInt64, pageSize: UInt64)
        -> UInt64 {
        (anonymous.subtractingClamped(purgeable) + wired + compressor) * pageSize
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
                pageSize = size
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
                let nums = value.split(whereSeparator: { $0 == " " || $0 == "{" || $0 == "}" }).compactMap { Double($0) }
                if let first = nums.first, first >= 0 { t.load1 = first; recognised = true }
            case "therm":
                // `com.apple.system.thermalpressurelevel 0`
                if let n = value.split(separator: " ").last.flatMap({ Int($0) }), let level = ThermalLevel(pressureLevel: n) {
                    t.thermal = level
                    recognised = true
                }
            case "disk":
                // A `df -k /` row: filesystem, 1K-blocks, used, available, …
                let fields = value.split(whereSeparator: { $0 == " " || $0 == "\t" })
                if fields.count >= 4, let kb = UInt64(fields[3]) {
                    t.diskFreeBytes = kb * 1024
                    if let total = UInt64(fields[1]), total >= kb { t.diskTotalBytes = total * 1024 }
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
           let compressor = vm["Pages occupied by compressor"] {
            t.memUsedBytes = HostTelemetry.memoryUsed(anonymous: anon, purgeable: vm["Pages purgeable"] ?? 0,
                                                      wired: wired, compressor: compressor, pageSize: pageSize)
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

    /// CPU busy % between two `HOST_CPU_LOAD_INFO` tick samples (user, system, idle, nice).
    static func cpuPercent(_ a: [UInt64], _ b: [UInt64]) -> Double? {
        guard a.count == 4, b.count == 4 else { return nil }
        let d = zip(a, b).map { $1 >= $0 ? $1 - $0 : 0 }
        let total = d.reduce(0, +)
        guard total > 0 else { return nil }
        return 100 * Double(total - d[2]) / Double(total)
    }
}

// MARK: - Reading (I/O)

enum TelemetryReader {
    static let sshTimeout: TimeInterval = 5
    /// Every host read returns within this, whatever ssh does.
    static let deadline: TimeInterval = 7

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
def ticks():
    b=(C.c_uint*4)();n=C.c_uint(4)
    if lc.host_statistics(lc.mach_host_self(),3,b,C.byref(n)):return None
    return list(b)
a=ticks();time.sleep(0.2);b=ticks()
if a and b:
    d=[y-x for x,y in zip(a,b)];t=sum(d)
    if t>0:print("cpu=%.1f"%(100.0*(t-d[2])/t))
V=C.c_void_p
for f,r,g in [("CFStringCreateWithCString",V,[V,C.c_char_p,C.c_uint]),("CFNumberCreate",V,[V,C.c_int,V]),("CFDictionaryCreate",V,[V,V,V,C.c_long,V,V]),("CFArrayGetCount",C.c_long,[V]),("CFArrayGetValueAtIndex",V,[V,C.c_long]),("CFStringGetCString",C.c_bool,[V,C.c_char_p,C.c_long,C.c_uint]),("CFRelease",None,[V])]:
    h=getattr(cf,f);h.restype=r;h.argtypes=g
for f,r,g in [("IOHIDEventSystemClientCreate",V,[V]),("IOHIDEventSystemClientSetMatching",C.c_int,[V,V]),("IOHIDEventSystemClientCopyServices",V,[V]),("IOHIDServiceClientCopyProperty",V,[V,V]),("IOHIDServiceClientCopyEvent",V,[V,C.c_int64,C.c_int32,C.c_int64]),("IOHIDEventGetFloatValue",C.c_double,[V,C.c_int32])]:
    h=getattr(io,f);h.restype=r;h.argtypes=g
s=lambda x:cf.CFStringCreateWithCString(None,x,0x08000100)
def num(v):
    i=C.c_int(v);return cf.CFNumberCreate(None,9,C.byref(i))
k=(V*2)(s(b"PrimaryUsagePage"),s(b"PrimaryUsage"));v=(V*2)(num(0xff00),num(5))
d=cf.CFDictionaryCreate(None,k,v,2,C.addressof(V.in_dll(cf,"kCFTypeDictionaryKeyCallBacks")),C.addressof(V.in_dll(cf,"kCFTypeDictionaryValueCallBacks")))
cl=io.IOHIDEventSystemClientCreate(None)
io.IOHIDEventSystemClientSetMatching(cl,d)
sv=io.IOHIDEventSystemClientCopyServices(cl)
ts=[];P=s(b"Product");buf=C.create_string_buffer(256)
if sv:
    for i in range(cf.CFArrayGetCount(sv)):
        x=cf.CFArrayGetValueAtIndex(sv,i);p=io.IOHIDServiceClientCopyProperty(x,P)
        if not p:continue
        ok=cf.CFStringGetCString(p,buf,256,0x08000100);cf.CFRelease(p)
        if not ok or b"tdie" not in buf.value.lower():continue
        e=io.IOHIDServiceClientCopyEvent(x,15,0,0)
        if not e:continue
        t=io.IOHIDEventGetFloatValue(e,15<<16);cf.CFRelease(e)
        if 5<t<125:ts.append(t)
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
        "/usr/bin/xcode-select -p >/dev/null 2>&1 && /usr/bin/python3 -I -c '\(pythonProbe)'",
        "exit 0",
    ].joined(separator: "\n")

    /// The exact ssh arguments: batch mode, a connect timeout, only already-trusted host keys, no forwarding, and
    /// `--` before the host. The same hardening as `LogReader.sshArguments`.
    static func sshArguments(host: String) -> [String] {
        ["-o", "BatchMode=yes", "-o", "ConnectTimeout=4", "-o", "ClearAllForwardings=yes",
         "-o", "PermitLocalCommand=no", "-o", "ForwardAgent=no", "-o", "ForwardX11=no",
         "-o", "GSSAPIDelegateCredentials=no",
         "-o", "UpdateHostKeys=no", "-o", "StrictHostKeyChecking=yes",
         "-o", "ForkAfterAuthentication=no", "-o", "ControlMaster=no", "-o", "ControlPath=none",
         "-T", "--", host, remoteScript]
    }

    /// Reads every host at once; each returns within `deadline`, so one slow Mac never holds up the others.
    static func readAll(_ hosts: [HostConfig], runner: CommandRunning) async -> [UUID: Result<HostTelemetry, TelemetryError>] {
        await withTaskGroup(of: (UUID, Result<HostTelemetry, TelemetryError>).self) { group in
            for host in hosts {
                group.addTask { (host.id, await readWithDeadline(host, runner: runner)) }
            }
            var out: [UUID: Result<HostTelemetry, TelemetryError>] = [:]
            for await (id, result) in group { out[id] = result }
            return out
        }
    }

    static func readWithDeadline(_ host: HostConfig, runner: CommandRunning) async -> Result<HostTelemetry, TelemetryError> {
        await withCheckedContinuation { continuation in
            let once = OnceBox(continuation)
            Task.detached {
                once.resume(await read(host, runner: runner))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + deadline) {
                once.resume(.failure(.unreachable("timed out")))
            }
        }
    }

    static func read(_ host: HostConfig, runner: CommandRunning) async -> Result<HostTelemetry, TelemetryError> {
        if host.isLocal { return .success(await LocalTelemetry.read()) }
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
        if result.status == 255 {
            let msg = String(decoding: result.stderr, as: UTF8.self)
                .split(separator: "\n").last.map(String.init) ?? "ssh failed"
            return .failure(.unreachable(msg))
        }
        guard let t = TelemetryParser.parseRemote(String(decoding: result.stdout, as: UTF8.self), at: Date()) else {
            return .failure(.unreadable)
        }
        return .success(t)
    }
}

enum TelemetryError: Error, Equatable, Sendable {
    case unreachable(String)
    case invalidHost
    case unreadable

    var message: String {
        switch self {
        case .unreachable(let why): "unreachable over SSH (\(why))"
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
    static func read() async -> HostTelemetry {
        let first = cpuTicks()
        try? await Task.sleep(for: .milliseconds(200))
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
            t.diskFreeBytes = UInt64(fs.f_bavail) * UInt64(fs.f_bsize)
            t.diskTotalBytes = UInt64(fs.f_blocks) * UInt64(fs.f_bsize)
        }
        if let die = TelemetryParser.dieSummary(DieTemperature.read()) {
            t.dieAvgC = die.avg
            t.diePeakC = die.peak
            t.dieSensorCount = die.count
        }
        return t
    }

    static func cpuTicks() -> [UInt64]? {
        var load = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &load) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        let t = load.cpu_ticks
        return [UInt64(t.0), UInt64(t.1), UInt64(t.2), UInt64(t.3)]
    }

    static func memoryUsed() -> UInt64? {
        var vm = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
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
    private typealias SetMatching = @convention(c) (UnsafeMutableRawPointer, CFDictionary) -> Int32
    private typealias CopyServices = @convention(c) (UnsafeMutableRawPointer) -> Unmanaged<CFArray>?
    private typealias CopyProperty = @convention(c) (UnsafeRawPointer, CFString) -> Unmanaged<CFTypeRef>?
    private typealias CopyEvent = @convention(c) (UnsafeRawPointer, Int64, Int32, Int64) -> UnsafeMutableRawPointer?
    private typealias GetFloat = @convention(c) (UnsafeMutableRawPointer, Int32) -> Double

    static let temperatureEvent: Int64 = 15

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
        _ = setMatching(client, matching)
        guard let services = copyServices(client)?.takeRetainedValue() else { return [] }
        var out: [Double] = []
        for i in 0..<CFArrayGetCount(services) {
            guard let service = CFArrayGetValueAtIndex(services, i),
                  let product = copyProperty(service, "Product" as CFString)?.takeRetainedValue() as? String,
                  product.lowercased().contains("tdie"),
                  let event = copyEvent(service, temperatureEvent, 0, 0) else { continue }
            let value = getFloat(event, Int32(temperatureEvent << 16))
            Unmanaged<AnyObject>.fromOpaque(event).release()
            if TelemetryParser.validDie(value) { out.append(value) }
        }
        return out
    }
}
