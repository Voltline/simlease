import Foundation

/// Hardware numbers used for the default budget. Tests inject a fake.
public protocol ResourceProvider: Sendable {
    var physicalMemoryBytes: UInt64 { get }
    var performanceCores: Int { get }
}

public struct SystemResources: ResourceProvider {
    public init() {}

    public var physicalMemoryBytes: UInt64 { ProcessInfo.processInfo.physicalMemory }

    public var performanceCores: Int {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &value, &size, nil, 0) == 0, value > 0 {
            return Int(value)
        }
        return max(1, ProcessInfo.processInfo.activeProcessorCount / 2)
    }
}

/// Estimated cost of one booted simulator.
public struct Cost: Codable, Sendable, Equatable {
    public var gb: Double
    public var cpu: Double

    public static let zero = Cost(gb: 0, cpu: 0)
    public static func + (a: Cost, b: Cost) -> Cost { Cost(gb: a.gb + b.gb, cpu: a.cpu + b.cpu) }
    public static func * (a: Cost, n: Int) -> Cost { Cost(gb: a.gb * Double(n), cpu: a.cpu * Double(n)) }
}

/// How much simulator load this Mac may carry.
///
/// Admission rule: sum of the estimated costs of all booted simulators (slim ones are cheaper)
/// must stay within the memory and CPU budget, and the count within `maxBooted` if set.
public struct Budget: Sendable, Equatable {
    public static let defaultSlim = Cost(gb: 1.2, cpu: 0.4)
    public static let defaultFull = Cost(gb: 3.0, cpu: 1.0)

    public var memoryGB: Double
    public var cpu: Double
    public var maxBooted: Int?
    public var slimCost: Cost
    public var fullCost: Cost
    /// Human-readable derivation, one item per line.
    public var explanation: [String]

    public func cost(slim: Bool) -> Cost { slim ? slimCost : fullCost }

    /// Whether `used` (from `count` booted simulators) plus `extra` (from `extraCount` more) fits.
    /// An idle machine always admits one simulator, however small the budget.
    public func fits(used: Cost, count: Int, adding extra: Cost, extraCount: Int = 1) -> Bool {
        if count == 0 && extraCount <= 1 { return true }
        if let maxBooted, count + extraCount > maxBooted { return false }
        let eps = 1e-9
        return used.gb + extra.gb <= memoryGB + eps && used.cpu + extra.cpu <= cpu + eps
    }

    public static func compute(config: Config, resources: ResourceProvider) -> Budget {
        let ramGB = Double(resources.physicalMemoryBytes) / 1_073_741_824
        var lines: [String] = []

        let reserved = config.reservedGB ?? max(8, ramGB * 0.25)
        let memory = max(0, ramGB - reserved)
        lines.append(String(format: "memory: %.0f GB RAM − %.1f GB reserved%@ = %.1f GB",
                            ramGB, reserved, config.reservedGB == nil ? " (max(8 GB, 25%))" : " (reservedGB)", memory))

        let cores = resources.performanceCores
        let cpu = config.cpuBudget ?? max(1, Double(cores) / 2)
        lines.append(config.cpuBudget != nil
                     ? String(format: "cpu: %.2f units (cpuBudget)", cpu)
                     : String(format: "cpu: %d performance cores ÷ 2 = %.1f units", cores, cpu))

        let c = config.cost ?? CostConfig()
        let slim = Cost(gb: c.slimGB ?? defaultSlim.gb, cpu: c.slimCPU ?? defaultSlim.cpu)
        let full = Cost(gb: c.fullGB ?? defaultFull.gb, cpu: c.fullCPU ?? defaultFull.cpu)
        lines.append(String(format: "cost per simulator: slim %.1f GB / %.2f cpu, full %.1f GB / %.2f cpu%@",
                            slim.gb, slim.cpu, full.gb, full.cpu, config.cost == nil ? " (defaults)" : " (config cost)"))

        let maxSlim = Int(min(memory / slim.gb, cpu / slim.cpu).rounded(.down))
        let maxFull = Int(min(memory / full.gb, cpu / full.cpu).rounded(.down))
        var tail = "fits about \(maxSlim) slim or \(maxFull) full simulators"
        if let m = config.maxBooted { tail += "; hard cap maxBooted=\(m)" }
        lines.append(tail)

        return Budget(memoryGB: memory, cpu: cpu, maxBooted: config.maxBooted,
                      slimCost: slim, fullCost: full, explanation: lines)
    }
}

/// One booted (or booting / leased-and-about-to-boot) simulator, for reporting.
public struct BootedSimulator: Codable, Sendable, Equatable {
    public var udid: String
    public var name: String
    /// Agent holding the lease, nil if not leased.
    public var leasedBy: String?
    /// True if simlease cloned it.
    public var isClone: Bool
    /// simslim state: true slim, false stock, nil unknown (counted as full).
    public var slim: Bool?
    /// Estimated cost used for admission.
    public var cost: Cost
    /// Measured RSS sum of the simulator's process tree, if available (overcounts shared pages).
    public var measuredMB: Int?
    /// When this idle clone will be shut down by `idleShutdown` (status only).
    public var shutdownAt: Date?
}

/// Point-in-time view of simulator capacity.
public struct CapacitySnapshot: Codable, Sendable, Equatable {
    public var memoryBudgetGB: Double
    public var cpuBudget: Double
    public var maxBooted: Int?
    public var explanation: [String]
    public var booted: [BootedSimulator]
    /// Total processes currently waiting.
    public var waiting: Int
    /// Waiters queued before this caller (nil when not relevant).
    public var ahead: Int?
    /// Whether simslim was found.
    public var simslim: Bool
    /// Effective idle-shutdown delay in seconds; nil = never (status only).
    public var idleShutdown: TimeInterval?

    public var used: Cost { booted.reduce(Cost.zero) { $0 + $1.cost } }

    public var usageLine: String {
        var s = String(format: "%d booted, est. %.1f/%.1f GB, cpu %.2f/%.2f",
                       booted.count, used.gb, memoryBudgetGB, used.cpu, cpuBudget)
        if let maxBooted { s += ", max \(maxBooted)" }
        return s
    }

    public func describe() -> String {
        var parts = [usageLine]
        let list = booted.map { b -> String in
            let owner = b.leasedBy.map { "leased by '\($0)'" } ?? (b.isClone ? "idle simlease clone" : "not leased")
            return "\(b.name) [\(b.udid.prefix(8))] \(slimLabel(b.slim)) \(owner)"
        }
        if !list.isEmpty { parts.append(list.joined(separator: "; ")) }
        if let ahead, ahead > 0 { parts.append("\(ahead) waiting ahead") }
        else if ahead == 0, waiting > 0 { parts.append("next in line") }
        else if waiting > 0 { parts.append("\(waiting) waiting") }
        return parts.joined(separator: " — ")
    }
}

public func slimLabel(_ slim: Bool?) -> String {
    switch slim {
    case true?: return "slim"
    case false?: return "stock"
    case nil: return "unknown"
    }
}

/// `simlease status` output.
public struct StatusReport: Codable, Sendable {
    public var capacity: CapacitySnapshot
    public var leases: [Lease]
    public var waiters: [Waiter]
}
