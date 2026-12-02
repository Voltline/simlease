import Foundation

/// Why a lease is (or is not) worth cleaning up.
public enum LeaseHealth: String, Codable, Sendable {
    case ok
    case expired
    case processExited = "process exited"
    case deviceDeleted = "device deleted"
}

/// A lease plus what the TUI shows about it.
public struct LeaseDetail: Sendable, Equatable {
    public var lease: Lease
    /// nil when the lease has no owner pid.
    public var pidAlive: Bool?
    public var health: LeaseHealth
}

/// Everything the TUI draws, read under one lock.
public struct Overview: Sendable {
    public var devices: [DeviceInfo]
    public var physicalError: String?
    public var leases: [LeaseDetail]
    public var capacity: CapacitySnapshot
    public var waiters: [Waiter]
    public var time: Date
}

extension Simlease {
    /// Agent name of the TUI's short hold on a simulator it is booting; never shown in history.
    public static let tuiAgent = "simlease-tui"

    /// Leases held by simlease itself (gc slimming, TUI boot), not by an agent.
    public static func isInternal(_ agent: String) -> Bool { agent == gcAgent || agent == tuiAgent }

    func health(_ l: Lease, now: Date, live: Set<String>?) -> (LeaseHealth, Bool?) {
        let alive = l.pid.map { processes.isAlive($0, startedAt: l.pidStartedAt) }
        if l.kind == .sim, let live, !live.contains(l.udid) { return (.deviceDeleted, alive) }
        if l.expiresAt <= now { return (.expired, alive) }
        if alive == false { return (.processExited, alive) }
        return (.ok, alive)
    }

    /// Devices, leases, capacity and queue in one consistent read (reaps like every other command).
    /// `physical` replaces the devicectl call.
    public func overview(physical: PhysicalListing?) throws -> Overview {
        let config = try loadConfig()
        let budget = Budget.compute(config: config, resources: resources)
        let listing = physical ?? listPhysical()
        return try store.withLock { state in
            reap(&state)
            let sims = try sim.listDevices()
            forgetVanished(&state, sims)
            refreshSlim(&state, sims)
            let rows = deviceRows(state, sims: sims, physical: listing.devices, DevicesQuery(), config: config, budget: budget)
            let leasedBy = Dictionary(state.leases.map { ($0.udid, $0.agent) }, uniquingKeysWith: { a, _ in a })
            var snap = makeSnapshot(budget: budget, booted: bootedOrPending(sims, state), state: state,
                                    leasedBy: leasedBy, clones: Set(state.clones), ahead: nil, measured: [:])
            let timeout = idleTimeout()
            let times = shutdownTimes(state, timeout: timeout)
            for i in snap.booted.indices { snap.booted[i].shutdownAt = times[snap.booted[i].udid] }
            snap.idleShutdown = timeout
            let now = clock()
            let live = Set(sims.map(\.udid))
            let details = state.leases.map { l -> LeaseDetail in
                let (h, alive) = health(l, now: now, live: live)
                var l = l
                if h == .deviceDeleted { l.deviceMissing = true }
                return LeaseDetail(lease: l, pidAlive: alive, health: h)
            }
            return Overview(devices: rows, physicalError: listing.error, leases: details, capacity: snap,
                            waiters: state.waiters, time: now)
        }
    }

    /// Releases `udid` on behalf of someone other than its holder (recorded as force-released).
    /// Returns nil if it was not leased.
    @discardableResult
    public func forceRelease(udid: String, by: String) throws -> Lease? {
        try store.withLock { state in
            reap(&state)
            guard let idx = state.leases.firstIndex(where: { $0.udid.caseInsensitiveCompare(udid) == .orderedSame }) else {
                return nil
            }
            let lease = state.leases.remove(at: idx)
            record(.forceReleased, [lease], detail: "by \(by)")
            afterRelease([lease], shutdown: false, &state)
            return lease
        }
    }

    /// Pushes a lease's expiry back by `by` (from its current expiry, or from now if already past),
    /// keeping its TTL for later `renew` calls.
    @discardableResult
    public func extend(udid: String, by: TimeInterval) throws -> Lease {
        guard by > 0 else { throw SimleaseError.usage("extension must be positive") }
        return try store.withLock { state in
            reap(&state)
            guard let idx = state.leases.firstIndex(where: { $0.udid.caseInsensitiveCompare(udid) == .orderedSame }) else {
                throw SimleaseError.notLeased(udid)
            }
            state.leases[idx].expiresAt = max(clock(), state.leases[idx].expiresAt).addingTimeInterval(by)
            record(.renewed, [state.leases[idx]], detail: "+\(TimeSpan.format(by))")
            return state.leases[idx]
        }
    }

    /// Boots an unleased simulator by hand. Refuses leased devices, the clone template, excluded devices
    /// unless `allowExcluded`, and anything that does not fit the budget (counting queued agents first).
    /// While booting, the device is held by a short internal lease so no agent grabs it half-booted.
    public func bootUnleased(udid: String, allowExcluded: Bool = false) throws {
        let config = try loadConfig()
        let budget = Budget.compute(config: config, resources: resources)
        let target: SimDevice? = try store.withLock { state in
            reap(&state)
            let devices = try sim.listDevices()
            forgetVanished(&state, devices)
            guard let d = devices.first(where: { $0.udid.caseInsensitiveCompare(udid) == .orderedSame }) else {
                throw SimleaseError.deviceNotFound(udid)
            }
            if let l = state.leases.first(where: { $0.udid == d.udid }) {
                throw SimleaseError.alreadyLeased(udid: d.udid, agent: l.agent)
            }
            if d.isBooted || d.state == "Booting" { return nil }
            if (try? resolveTemplate(config, devices))??.udid == d.udid {
                throw SimleaseError.protectedDevice("\(d.name) is the clone template; simlease cannot clone it while it is booted")
            }
            let excluded = Set((config.exclude ?? []).map { $0.lowercased() })
            if !allowExcluded && (excluded.contains(d.udid.lowercased()) || excluded.contains(d.name.lowercased())) {
                throw SimleaseError.protectedDevice("\(d.name) is in the exclude list")
            }
            refreshSlim(&state, devices)
            let booted = bootedOrPending(devices, state)
            let used = booted.reduce(Cost.zero) { $0 + budget.cost(slim: slimState($1.udid, state) == true) }
            let cost = budget.cost(slim: slimState(d.udid, state) == true)
            let ahead = state.waiters.count
            guard budget.fits(used: used, count: booted.count, adding: cost * (ahead + 1), extraCount: ahead + 1) else {
                let snap = makeSnapshot(budget: budget, booted: booted, state: state, leasedBy: [:],
                                        clones: Set(state.clones), ahead: ahead, measured: [:])
                throw SimleaseError.atCapacity(snap.describe())
            }
            let now = clock()
            state.leases.append(Lease(udid: d.udid, kind: .sim, name: d.name, agent: Self.tuiAgent, pid: selfPID,
                                      pidStartedAt: processes.startTime(of: selfPID), startedAt: now,
                                      expiresAt: now.addingTimeInterval(600), ttl: 600))
            return d
        }
        guard let d = target else { return }
        defer {
            _ = try? store.withLock { state in
                state.leases.removeAll { $0.udid == d.udid && $0.agent == Self.tuiAgent }
            }
        }
        try sim.boot(d.udid)
    }

    /// Shuts down an unleased simulator by hand (under the lock, so nobody leases it meanwhile).
    public func shutdownUnleased(udid: String) throws {
        try store.withLock { state in
            reap(&state)
            let devices = try sim.listDevices()
            guard let d = devices.first(where: { $0.udid.caseInsensitiveCompare(udid) == .orderedSame }) else {
                throw SimleaseError.deviceNotFound(udid)
            }
            if let l = state.leases.first(where: { $0.udid == d.udid }) {
                throw SimleaseError.alreadyLeased(udid: d.udid, agent: l.agent)
            }
            guard d.isBooted || d.state == "Booting" else { return }
            try sim.shutdown(d.udid)
            state.idleSince[d.udid] = nil
        }
    }
}
