import Foundation

public enum DeviceKind: String, Codable, Sendable, CaseIterable {
    case sim
    case device
}

/// One active reservation of a simulator or physical device.
public struct Lease: Codable, Equatable, Sendable {
    public var udid: String
    public var kind: DeviceKind
    public var name: String
    public var agent: String
    /// Owner process. When it exits, the lease is reclaimed.
    public var pid: Int32?
    /// Start time of `pid`, used to detect pid reuse.
    public var pidStartedAt: Double?
    public var startedAt: Date
    public var expiresAt: Date
    /// TTL in seconds; `renew` without `--ttl` reuses it.
    public var ttl: TimeInterval
    /// simlease booted this device for the lease and it is not a warm simlease clone:
    /// shut it down again when the lease ends (template, user-made simulators).
    public var restoreShutdown: Bool?
    /// Report-only (never stored): the simulator no longer exists. `simlease gc` reclaims such leases.
    public var deviceMissing: Bool?
    /// What the lease is for, e.g. "eval smoke run-12"; shown next to the agent.
    public var purpose: String?

    public init(udid: String, kind: DeviceKind, name: String, agent: String,
                pid: Int32?, pidStartedAt: Double?, startedAt: Date, expiresAt: Date, ttl: TimeInterval) {
        self.udid = udid
        self.kind = kind
        self.name = name
        self.agent = agent
        self.pid = pid
        self.pidStartedAt = pidStartedAt
        self.startedAt = startedAt
        self.expiresAt = expiresAt
        self.ttl = ttl
    }
}

/// Contents of leases.json.
public struct LeaseState: Codable, Equatable, Sendable {
    public var version: Int = 1
    public var leases: [Lease] = []
    /// UDIDs of simulators simlease cloned. Only these may be deleted by `gc --prune-clones`.
    public var clones: [String] = []
    /// FIFO queue of processes waiting for a free simulator slot (oldest first).
    public var waiters: [Waiter] = []
    /// Last observed simslim state per simulator (true = slim). simslim can only read it while booted.
    public var slim: [String: Bool] = [:]
    /// When `slim` was last refreshed from `simslim list`.
    public var slimScannedAt: Date?
    /// Booted, unleased simlease clones -> when they became idle (for `idleShutdown`).
    public var idleSince: [String: Date] = [:]
    /// The background `simlease _idle-reaper` process, if one is running.
    public var idleReaper: ProcessRef?
    /// Devices resting after a lease released with `--cooldown`: not handed out before this time.
    public var cooldownUntil: [String: Date] = [:]

    public init(leases: [Lease] = [], clones: [String] = [], waiters: [Waiter] = []) {
        self.leases = leases
        self.clones = clones
        self.waiters = waiters
    }

    enum CodingKeys: String, CodingKey {
        case version, leases, clones, waiters, slim, slimScannedAt, idleSince, idleReaper, cooldownUntil
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        leases = try c.decodeIfPresent([Lease].self, forKey: .leases) ?? []
        clones = try c.decodeIfPresent([String].self, forKey: .clones) ?? []
        waiters = try c.decodeIfPresent([Waiter].self, forKey: .waiters) ?? []
        slim = try c.decodeIfPresent([String: Bool].self, forKey: .slim) ?? [:]
        slimScannedAt = try c.decodeIfPresent(Date.self, forKey: .slimScannedAt)
        idleSince = try c.decodeIfPresent([String: Date].self, forKey: .idleSince) ?? [:]
        idleReaper = try c.decodeIfPresent(ProcessRef.self, forKey: .idleReaper)
        cooldownUntil = try c.decodeIfPresent([String: Date].self, forKey: .cooldownUntil) ?? [:]
    }
}

/// A process identified by pid + start time (so a reused pid is not mistaken for it).
public struct ProcessRef: Codable, Equatable, Sendable {
    public var pid: Int32
    public var pidStartedAt: Double?

    public init(pid: Int32, pidStartedAt: Double?) {
        self.pid = pid
        self.pidStartedAt = pidStartedAt
    }
}

/// A process blocked in `acquire` because the simulator limit is reached.
public struct Waiter: Codable, Equatable, Sendable {
    public var id: String
    public var agent: String
    public var pid: Int32
    public var pidStartedAt: Double?
    public var since: Date
    /// Heartbeat; refreshed on every poll. Stale waiters are dropped.
    public var lastSeen: Date

    public init(id: String, agent: String, pid: Int32, pidStartedAt: Double?, since: Date, lastSeen: Date) {
        self.id = id
        self.agent = agent
        self.pid = pid
        self.pidStartedAt = pidStartedAt
        self.since = since
        self.lastSeen = lastSeen
    }
}

/// Contents of config.json.
public struct Config: Codable, Equatable, Sendable {
    /// Template simulator to clone from: UDID or exact name.
    public var template: String?
    /// UDIDs or names that are never handed out automatically (still reachable with --udid).
    public var exclude: [String]?
    /// Optional hard cap on the number of booted simulators (all simulators count, not only simlease ones).
    /// The main limit is the memory/CPU budget below.
    public var maxBooted: Int?
    /// Estimated cost per booted simulator; any field may be omitted.
    public var cost: CostConfig?
    /// Memory kept free for macOS, Xcode, builds. Default: max(8 GB, 25% of RAM).
    public var reservedGB: Double?
    /// CPU budget in "full simulator" units. Default: performance cores ÷ 2.
    public var cpuBudget: Double?
    /// Run `simslim on` for new / stock simlease clones when simslim is installed. Default true.
    public var slimClones: Bool?
    /// How long a released simlease clone stays booted before it is shut down: "3m", "90s", …;
    /// "0" / "never" / JSON null = never. Absent = 3 minutes. `$SIMLEASE_IDLE_SHUTDOWN` overrides it.
    public var idleShutdown: String?
    /// Labels per device (UDID or exact name), e.g. {"<UDID>": ["long-eval"]}; `acquire --tag` picks by them.
    public var tags: [String: [String]]?

    public static let defaultIdleShutdown: TimeInterval = 180

    public init(template: String? = nil, exclude: [String]? = nil, maxBooted: Int? = nil,
                cost: CostConfig? = nil, reservedGB: Double? = nil, cpuBudget: Double? = nil, slimClones: Bool? = nil,
                idleShutdown: String? = nil, tags: [String: [String]]? = nil) {
        self.idleShutdown = idleShutdown
        self.tags = tags
        self.template = template
        self.exclude = exclude
        self.maxBooted = maxBooted
        self.cost = cost
        self.reservedGB = reservedGB
        self.cpuBudget = cpuBudget
        self.slimClones = slimClones
    }

    enum CodingKeys: String, CodingKey {
        case template, exclude, maxBooted, cost, reservedGB, cpuBudget, slimClones, idleShutdown, tags
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        template = try c.decodeIfPresent(String.self, forKey: .template)
        exclude = try c.decodeIfPresent([String].self, forKey: .exclude)
        maxBooted = try c.decodeIfPresent(Int.self, forKey: .maxBooted)
        cost = try c.decodeIfPresent(CostConfig.self, forKey: .cost)
        reservedGB = try c.decodeIfPresent(Double.self, forKey: .reservedGB)
        cpuBudget = try c.decodeIfPresent(Double.self, forKey: .cpuBudget)
        slimClones = try c.decodeIfPresent(Bool.self, forKey: .slimClones)
        tags = try c.decodeIfPresent([String: [String]].self, forKey: .tags)
        // Explicit null means "never"; a bare number means seconds.
        if c.contains(.idleShutdown) {
            if try c.decodeNil(forKey: .idleShutdown) {
                idleShutdown = "never"
            } else if let n = try? c.decode(Double.self, forKey: .idleShutdown) {
                idleShutdown = n <= 0 ? "never" : String(n)
            } else {
                idleShutdown = try c.decode(String.self, forKey: .idleShutdown)
            }
        }
    }

    /// Effective idle-shutdown delay; nil = never shut idle clones down.
    public func idleShutdownInterval(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> TimeInterval? {
        let raw = environment["SIMLEASE_IDLE_SHUTDOWN"] ?? idleShutdown
        guard let raw else { return Self.defaultIdleShutdown }
        let text = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if ["0", "0s", "never", "off", "none", "false", "null", ""].contains(text) { return nil }
        guard let t = TimeSpan.parse(text) else {
            throw SimleaseError.usage("bad idleShutdown '\(raw)' (use 3m, 90s, 1h, or never)")
        }
        return t
    }

    /// The tags of a device, matched by UDID or exact name (case-insensitive).
    public func tags(udid: String, name: String) -> Set<String> {
        var out: Set<String> = []
        for (key, values) in tags ?? [:]
        where key.caseInsensitiveCompare(udid) == .orderedSame || key.caseInsensitiveCompare(name) == .orderedSame {
            out.formUnion(values.map { $0.lowercased() })
        }
        return out
    }

    public static func load(from url: URL) throws -> Config {
        guard FileManager.default.fileExists(atPath: url.path) else { return Config() }
        let data = try Data(contentsOf: url)
        if data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x09 || $0 == 0x0D }) { return Config() }
        do {
            return try JSONDecoder().decode(Config.self, from: data)
        } catch {
            throw SimleaseError.corruptFile(url.path, "\(error)")
        }
    }
}

public struct CostConfig: Codable, Equatable, Sendable {
    public var slimGB: Double?
    public var fullGB: Double?
    public var slimCPU: Double?
    public var fullCPU: Double?

    public init(slimGB: Double? = nil, fullGB: Double? = nil, slimCPU: Double? = nil, fullCPU: Double? = nil) {
        self.slimGB = slimGB
        self.fullGB = fullGB
        self.slimCPU = slimCPU
        self.fullCPU = fullCPU
    }
}

public struct SimDevice: Equatable, Sendable {
    public var udid: String
    public var name: String
    public var state: String
    public var isAvailable: Bool
    public var deviceTypeIdentifier: String
    public var runtimeIdentifier: String

    public var isBooted: Bool { state == "Booted" }

    public init(udid: String, name: String, state: String, isAvailable: Bool,
                deviceTypeIdentifier: String, runtimeIdentifier: String) {
        self.udid = udid
        self.name = name
        self.state = state
        self.isAvailable = isAvailable
        self.deviceTypeIdentifier = deviceTypeIdentifier
        self.runtimeIdentifier = runtimeIdentifier
    }
}

public struct PhysicalDevice: Equatable, Sendable {
    public var udid: String
    public var name: String
    /// Marketing name, e.g. "iPhone 16 Pro Max".
    public var model: String
    /// e.g. "iOS"
    public var platform: String
    /// e.g. "27.3"
    public var osVersion: String
    /// devicectl `connectionProperties.tunnelState`: "connected", "connecting", "disconnected", "unavailable".
    /// A paired device on Wi-Fi without an active tunnel is "disconnected" but still usable:
    /// Xcode and devicectl open the tunnel on demand.
    public var tunnelState: String
    /// devicectl `connectionProperties.pairingState`: "paired", "unpaired", …
    public var pairingState: String
    /// devicectl `deviceProperties.ddiServicesAvailable`; usually true only while the tunnel is up.
    public var ddiServicesAvailable: Bool?

    public init(udid: String, name: String, model: String, platform: String, osVersion: String,
                tunnelState: String, pairingState: String = "paired", ddiServicesAvailable: Bool? = nil) {
        self.udid = udid
        self.name = name
        self.model = model
        self.platform = platform
        self.osVersion = osVersion
        self.tunnelState = tunnelState
        self.pairingState = pairingState
        self.ddiServicesAvailable = ddiServicesAvailable
    }

    var isPaired: Bool { pairingState.lowercased() == "paired" }

    /// The tunnel is up (USB or network).
    public var isConnected: Bool { tunnelState.lowercased() == "connected" }

    /// Paired and reachable, whether or not a tunnel is open right now.
    public var isAvailable: Bool {
        guard isPaired else { return false }
        return ["connected", "connecting", "disconnected"].contains(tunnelState.lowercased())
    }

    /// The state as `devicectl list devices` prints it: "connected", "available (paired)", "unavailable", …
    public var displayState: String {
        switch tunnelState.lowercased() {
        case "connected", "connecting": return tunnelState.lowercased()
        case "disconnected": return isPaired ? "available (paired)" : "available (\(pairingState.isEmpty ? "unpaired" : pairingState))"
        case "": return "unknown"
        default: return tunnelState
        }
    }
}

public struct AcquireRequest: Sendable {
    public var agent: String
    public var model: String?
    public var runtime: String?
    public var kind: DeviceKind
    public var udid: String?
    public var ttl: TimeInterval
    public var pid: Int32?
    /// What to do when the simulator limit is reached.
    public var wait: WaitPolicy
    /// Allow `udid` to name the clone template or an excluded device.
    public var force: Bool
    /// Stored on the lease and in history.
    public var purpose: String?
    /// Only devices carrying this tag in config `tags`. Ignored with `udid`.
    public var tag: String?
    /// Physical devices: skip (or, with `udid`, refuse) a device whose screen is locked.
    public var requireUnlocked: Bool

    public init(agent: String, model: String? = nil, runtime: String? = nil, kind: DeviceKind = .sim,
                udid: String? = nil, ttl: TimeInterval = 2 * 3600, pid: Int32? = nil,
                wait: WaitPolicy = .wait(timeout: nil), force: Bool = false,
                purpose: String? = nil, tag: String? = nil, requireUnlocked: Bool = false) {
        self.purpose = purpose
        self.tag = tag
        self.requireUnlocked = requireUnlocked
        self.wait = wait
        self.force = force
        self.agent = agent
        self.model = model
        self.runtime = runtime
        self.kind = kind
        self.udid = udid
        self.ttl = ttl
        self.pid = pid
    }
}

public enum WaitPolicy: Sendable, Equatable {
    /// Fail immediately (exit 4) when the limit is reached.
    case noWait
    /// Queue and wait; nil timeout waits forever.
    case wait(timeout: TimeInterval?)
}

public enum SimleaseError: Error, CustomStringConvertible, Equatable {
    case usage(String)
    case noDeviceAvailable(String)
    case noTemplate(configPath: String)
    case templateNotFound(String)
    case templateAmbiguous(String)
    case templateMismatch(String)
    case templateBooted(String)
    case deviceNotFound(String)
    case alreadyLeased(udid: String, agent: String)
    case notLeased(String)
    case pidNotRunning(Int32)
    case commandFailed(String)
    case corruptFile(String, String)
    case io(String)
    case atCapacity(String)
    case capacityTimeout(String)
    case protectedDevice(String)
    case deviceLocked(String)
    case coolingDown(String)

    public var description: String {
        switch self {
        case .usage(let m): return m
        case .noDeviceAvailable(let m): return "no free device: \(m)"
        case .noTemplate(let path):
            return """
            all matching simulators are leased and no clone template is configured.
            Set one (UDID or exact simulator name) in \(path), e.g.:
              echo '{"template": "<UDID>"}' > "\(path)"
            """
        case .templateNotFound(let t): return "template simulator '\(t)' from config.json not found (simctl list)"
        case .templateAmbiguous(let t): return "template name '\(t)' matches several simulators; use its UDID in config.json"
        case .templateMismatch(let m): return m
        case .templateBooted(let t):
            return "template simulator \(t) is booted; simctl can only clone a shut-down device. Shut it down or free another simulator."
        case .deviceNotFound(let u): return "device \(u) not found"
        case .alreadyLeased(let u, let a): return "device \(u) is already leased by '\(a)'"
        case .notLeased(let u): return "\(u) is not leased"
        case .pidNotRunning(let p): return "pid \(p) is not running"
        case .commandFailed(let m): return m
        case .corruptFile(let p, let e): return "cannot parse \(p): \(e)"
        case .io(let m): return m
        case .atCapacity(let m): return "simulator limit reached: \(m)"
        case .capacityTimeout(let m): return "gave up waiting for a simulator slot: \(m)"
        case .protectedDevice(let m): return m
        case .deviceLocked(let m): return m
        case .coolingDown(let m): return m
        }
    }

    /// Process exit code for the CLI.
    public var exitCode: Int32 {
        switch self {
        case .usage: return 2
        case .noDeviceAvailable, .noTemplate, .deviceNotFound, .alreadyLeased, .templateBooted, .coolingDown: return 3
        case .atCapacity, .capacityTimeout: return 4
        case .protectedDevice: return 5
        case .deviceLocked: return 6
        default: return 1
        }
    }
}
