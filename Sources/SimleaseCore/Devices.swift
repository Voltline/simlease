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
    public func devices(_ q: DevicesQuery = DevicesQuery()) throws -> DevicesReport {
        let config = try loadConfig()
        let budget = Budget.compute(config: config, resources: resources)
        var physicalError: String?
        var physicalDevices: [PhysicalDevice] = []
        if q.includePhysical {
            do { physicalDevices = try physical.listDevices() } catch { physicalError = "\(error)" }
        }
        let model = q.model.map(normalize)
        let runtime = q.runtime.map(normalizeRuntime)

        return try store.withLock { state in
            reap(&state)
            let sims = try sim.listDevices()
            forgetVanished(&state, sims)
            refreshSlim(&state, sims)
            let leases = Dictionary(state.leases.map { ($0.udid, $0) }, uniquingKeysWith: { a, _ in a })
            let excluded = Set((config.exclude ?? []).map { $0.lowercased() })
            let templateUDID = (try? resolveTemplate(config, sims))??.udid
            let clones = Set(state.clones)
            let shutdownAt = shutdownTimes(state, timeout: idleTimeout())
            let criteria = Criteria(model: model, runtime: runtime)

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
            }
            // Simulators by runtime then name, booted ones first within a runtime; physical devices last.
            rows.sort { a, b in
                if a.kind != b.kind { return a.kind == .sim }
                if a.runtime != b.runtime { return a.runtime.compare(b.runtime, options: .numeric) == .orderedDescending }
                if (a.state == "Booted") != (b.state == "Booted") { return a.state == "Booted" }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            return DevicesReport(devices: rows, physicalError: physicalError)
        }
    }
}
