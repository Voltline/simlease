import Foundation

/// simslim's view of one simulator.
public struct SlimInfo: Equatable, Sendable {
    public var udid: String
    /// Disabled / total managed launchd labels; only known while booted.
    public var disabled: Int?
    public var total: Int?

    public init(udid: String, disabled: Int?, total: Int?) {
        self.udid = udid
        self.disabled = disabled
        self.total = total
    }

    /// true = slim (at least half the managed daemons disabled), false = stock, nil = unknown.
    public var isSlim: Bool? {
        guard let disabled, let total, total > 0 else { return nil }
        return disabled * 2 >= total
    }
}

/// The `simslim` CLI. Tests inject a fake.
public protocol SlimControl: Sendable {
    var isAvailable: Bool { get }
    func list() throws -> [SlimInfo]
    /// `simslim on`: persist the slim profile and reboot the simulator (boots it if shut down).
    func slim(_ udid: String, preserveBootState: Bool) throws
}

public struct SimslimClient: SlimControl {
    public let path: String?

    public init(path: String? = SimslimClient.locate()) {
        self.path = path
    }

    /// `$SIMLEASE_SIMSLIM`, then `$PATH`, then the usual Homebrew locations
    /// (agents often run with a minimal PATH).
    public static func locate() -> String? {
        let env = ProcessInfo.processInfo.environment
        if let p = env["SIMLEASE_SIMSLIM"] {
            return p.isEmpty ? nil : p  // empty disables simslim support
        }
        let dirs = (env["PATH"] ?? "").split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]
        for d in dirs {
            let candidate = (d as NSString).appendingPathComponent("simslim")
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    public var isAvailable: Bool { path != nil }

    public func list() throws -> [SlimInfo] {
        guard let path else { return [] }
        return try Self.parse(Shell.run(path, ["list", "--json"]))
    }

    public func slim(_ udid: String, preserveBootState: Bool) throws {
        guard let path else { throw SimleaseError.commandFailed("simslim not installed") }
        var args = ["on", udid]
        if preserveBootState { args.append("--preserve-boot-state") }
        _ = try Shell.run(path, args)
    }

    public static func parse(_ data: Data) throws -> [SlimInfo] {
        guard let items = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw SimleaseError.commandFailed("unexpected `simslim list --json` output")
        }
        return items.compactMap { d in
            guard let udid = d["udid"] as? String else { return nil }
            return SlimInfo(udid: udid, disabled: d["managedDisabled"] as? Int, total: d["managedTotal"] as? Int)
        }
    }
}

/// Measures each simulator's memory as the RSS sum of its launchd_sim process tree.
public protocol MemoryProbe: Sendable {
    /// UDID -> bytes, for booted simulators that could be measured.
    func measure() -> [String: UInt64]
}

public struct ProcessTreeProbe: MemoryProbe {
    public init() {}

    public func measure() -> [String: UInt64] {
        guard let out = try? Shell.run("/bin/ps", ["-axo", "pid=,ppid=,rss=,command="]) else { return [:] }
        return Self.parse(String(decoding: out, as: UTF8.self))
    }

    /// Parses `ps -axo pid=,ppid=,rss=,command=` (rss in KiB).
    public static func parse(_ text: String) -> [String: UInt64] {
        var children: [Int: [Int]] = [:]
        var rss: [Int: UInt64] = [:]
        var roots: [String: Int] = [:]
        for line in text.split(separator: "\n") {
            let f = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard f.count == 4, let pid = Int(f[0]), let ppid = Int(f[1]), let kb = UInt64(f[2]) else { continue }
            children[ppid, default: []].append(pid)
            rss[pid] = kb * 1024
            let cmd = f[3]
            if cmd.hasPrefix("launchd_sim "), let r = cmd.range(of: "/Devices/") {
                let udid = cmd[r.upperBound...].prefix(36)
                if udid.count == 36 { roots[String(udid)] = pid }
            }
        }
        var result: [String: UInt64] = [:]
        for (udid, root) in roots {
            var total: UInt64 = 0
            var stack = [root]
            var seen = Set<Int>()
            while let p = stack.popLast() {
                guard seen.insert(p).inserted else { continue }
                total += rss[p] ?? 0
                stack.append(contentsOf: children[p] ?? [])
            }
            result[udid] = total
        }
        return result
    }
}
