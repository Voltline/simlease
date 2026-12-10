import Foundation

/// What simlease thinks a simulator is for.
public enum DeviceRole: String, Codable, Sendable {
    /// The clone template from config: never handed out automatically.
    case template
    /// Listed in config `exclude`: never handed out automatically.
    case excluded
    /// Cloned by simlease (may be deleted by `gc --prune-clones`, shut down when idle).
    case clone
    /// Any other simulator: may be handed out, never deleted.
    case normal
}

/// One row of `simlease devices`.
public struct DeviceInfo: Codable, Sendable, Equatable {
    public var kind: DeviceKind
    public var udid: String
    public var name: String
    /// "iPhone 18 Pro"
    public var model: String
    /// "iOS 27.3"
    public var runtime: String
    /// Simulators: "Booted", "Shutdown", …; devices: devicectl connection state ("connected", …).
    public var state: String
    public var isAvailable: Bool
    /// Simulators only. true slim, false stock, nil unknown (simslim only reads booted devices).
    public var slim: Bool?
    /// Simulators only: estimated cost while booted (unknown counts as full).
    public var cost: Cost?
    public var role: DeviceRole
    public var leasedBy: String?
    public var leaseExpiresAt: Date?
    /// The lease's purpose, if it gave one.
    public var leasePurpose: String?
    /// Resting after `release --cooldown` until then; not handed out before.
    public var cooldownUntil: Date?
    /// Labels from config `tags`.
    public var tags: [String]?
    /// Idle simlease clones: when `idleShutdown` will shut it down.
    public var shutdownAt: Date?
}

public struct DevicesQuery: Sendable {
    public var model: String?
    public var runtime: String?
    /// Include simulators simctl marks unavailable (missing runtime etc.).
    public var includeUnavailable = false
    public var includePhysical = true

    public init(model: String? = nil, runtime: String? = nil, includeUnavailable: Bool = false, includePhysical: Bool = true) {
        self.model = model
        self.runtime = runtime
        self.includeUnavailable = includeUnavailable
        self.includePhysical = includePhysical
    }
}

extension DeviceInfo {
    /// `state` of a leased simulator that no longer exists.
    public static let deletedState = "Deleted"
}

public struct DevicesReport: Codable, Sendable {
    public var devices: [DeviceInfo]
    /// Error from devicectl, if physical devices could not be listed.
    public var physicalError: String?
}

/// "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro" -> "iPhone 18 Pro"
func modelName(_ deviceTypeIdentifier: String) -> String {
    deviceTypeName(deviceTypeIdentifier).replacingOccurrences(of: "-", with: " ")
}

/// "com.apple.CoreSimulator.SimRuntime.iOS-27-3" -> "iOS 27.3"
func runtimeDisplayName(_ runtimeIdentifier: String) -> String {
    let parts = runtimeName(runtimeIdentifier).split(separator: "-")
    guard let first = parts.first else { return runtimeIdentifier }
    let version = parts.dropFirst()
    return version.isEmpty ? String(first) : "\(first) \(version.joined(separator: "."))"
}

extension Simlease {
    /// Every simulator (and connected physical device) with its role, slim state, lease and idle countdown.
    /// `physicalDevices` replaces the devicectl call (the TUI refreshes physical devices less often).
    public func devices(_ q: DevicesQuery = DevicesQuery(),
                        physicalDevices: PhysicalListing? = nil) throws -> DevicesReport {
        let config = try loadConfig()
        let budget = Budget.compute(config: config, resources: resources)
        let listing = q.includePhysical ? (physicalDevices ?? listPhysical()) : PhysicalListing(devices: [], error: nil)
        return try store.withLock { state in
            reap(&state)
            let sims = try sim.listDevices()
            forgetVanished(&state, sims)
            refreshSlim(&state, sims)
            let rows = deviceRows(state, sims: sims, physical: listing.devices, q, config: config, budget: budget)
            return DevicesReport(devices: rows, physicalError: listing.error)
        }
    }

    /// Lists physical devices; a devicectl failure is returned, not thrown.
    public func listPhysical() -> PhysicalListing {
        do { return PhysicalListing(devices: try physical.listDevices(), error: nil) }
        catch { return PhysicalListing(devices: [], error: "\(error)") }
    }

    /// Builds the `devices` rows. Call while holding the lock, after reaping.
    func deviceRows(_ state: LeaseState, sims: [SimDevice], physical physicalDevices: [PhysicalDevice],
                    _ q: DevicesQuery, config: Config, budget: Budget) -> [DeviceInfo] {
        let model = q.model.map(normalize)
        let runtime = q.runtime.map(normalizeRuntime)
        let leases = Dictionary(state.leases.map { ($0.udid, $0) }, uniquingKeysWith: { a, _ in a })
        let excluded = Set((config.exclude ?? []).map { $0.lowercased() })
        let templateUDID = (try? resolveTemplate(config, sims))??.udid
        let clones = Set(state.clones)
        let shutdownAt = shutdownTimes(state, timeout: idleTimeout())
        let criteria = Criteria(model: model, runtime: runtime)
        let now = clock()
        func extras(_ row: inout DeviceInfo) {
            row.leasePurpose = leases[row.udid]?.purpose
            row.cooldownUntil = state.cooldownUntil[row.udid].flatMap { $0 > now ? $0 : nil }
            let t = config.tags(udid: row.udid, name: row.name).sorted()
            row.tags = t.isEmpty ? nil : t
        }

        var rows: [DeviceInfo] = []
        for d in sims where (q.includeUnavailable || d.isAvailable) && criteria.matches(d) {
            let role: DeviceRole
            if d.udid == templateUDID { role = .template }
            else if excluded.contains(d.udid.lowercased()) || excluded.contains(d.name.lowercased()) { role = .excluded }
            else if clones.contains(d.udid) && d.name.hasPrefix(Self.clonePrefix) { role = .clone }
            else { role = .normal }
            let s = slimState(d.udid, state)
            let lease = leases[d.udid]
            rows.append(DeviceInfo(kind: .sim, udid: d.udid, name: d.name,
                                   model: modelName(d.deviceTypeIdentifier),
                                   runtime: runtimeDisplayName(d.runtimeIdentifier), state: d.state,
                                   isAvailable: d.isAvailable, slim: s, cost: budget.cost(slim: s == true),
                                   role: role, leasedBy: lease?.agent, leaseExpiresAt: lease?.expiresAt,
                                   shutdownAt: lease == nil ? shutdownAt[d.udid] : nil))
            extras(&rows[rows.count - 1])
        }
        // Leases on simulators that were deleted behind simlease's back stay visible until reclaimed.
        let live = Set(sims.map(\.udid))
        for l in state.leases where l.kind == .sim && !live.contains(l.udid) {
            if let model, normalize(l.name) != model { continue }
            if runtime != nil { continue }
            rows.append(DeviceInfo(kind: .sim, udid: l.udid, name: l.name, model: "-", runtime: "-",
                                   state: DeviceInfo.deletedState, isAvailable: false, slim: nil, cost: nil,
                                   role: .normal, leasedBy: l.agent, leaseExpiresAt: l.expiresAt, shutdownAt: nil))
        }
        for p in physicalDevices {
            let available = p.isAvailable
            if !q.includeUnavailable && !available { continue }
            if let model, normalize(p.model) != model && normalize(p.name) != model { continue }
            if let runtime, normalize("\(p.platform) \(p.osVersion)") != runtime { continue }
            let lease = leases[p.udid]
            rows.append(DeviceInfo(kind: .device, udid: p.udid, name: p.name, model: p.model,
                                   runtime: "\(p.platform) \(p.osVersion)", state: p.displayState,
                                   isAvailable: available, slim: nil, cost: nil,
                                   role: excluded.contains(p.udid.lowercased()) || excluded.contains(p.name.lowercased())
                                       ? .excluded : .normal,
                                   leasedBy: lease?.agent, leaseExpiresAt: lease?.expiresAt, shutdownAt: nil))
            extras(&rows[rows.count - 1])
        }
        // Simulators by runtime then name, booted ones first within a runtime; physical devices last.
        rows.sort { a, b in
            if a.kind != b.kind { return a.kind == .sim }
            if a.runtime != b.runtime { return a.runtime.compare(b.runtime, options: .numeric) == .orderedDescending }
            if (a.state == "Booted") != (b.state == "Booted") { return a.state == "Booted" }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        return rows
    }
}

/// Physical devices from one devicectl call, or why it failed.
public struct PhysicalListing: Sendable {
    public var devices: [PhysicalDevice]
    public var error: String?

    public init(devices: [PhysicalDevice], error: String?) {
        self.devices = devices
        self.error = error
    }
}
