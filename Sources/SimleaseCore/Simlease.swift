import Foundation

/// The lease engine. Every public operation first reclaims expired / orphaned leases.
public final class Simlease: @unchecked Sendable {
    public static let clonePrefix = "simlease-"
    /// Agent name of gc's short-lived leases (held while slimming); never shown in history.
    public static let gcAgent = "simlease-gc"

    public let store: LeaseStore
    /// Lease history (history.jsonl next to leases.json).
    public let history: HistoryLog
    let sim: SimulatorControl
    let physical: PhysicalDeviceProvider
    let processes: ProcessChecker
    let resources: ResourceProvider
    let slimmer: SlimControl
    let memory: MemoryProbe
    let clock: @Sendable () -> Date
    let configOverride: Config?

    /// How often a waiting `acquire` retries.
    public var pollInterval: TimeInterval = 2
    /// How often a waiting `acquire` calls `onWait`.
    public var reportInterval: TimeInterval = 15
    /// Sleeps outside the lock between retries. Tests replace it.
    public var sleeper: @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    /// Called while waiting for a slot: (snapshot, seconds waited so far).
    public var onWait: ((CapacitySnapshot, TimeInterval) -> Void)?
    /// Non-fatal problems (e.g. simslim failed, device used stock).
    public var onWarning: ((String) -> Void)?
    /// pid recorded for queue entries and gc's temporary leases (this process).
    public var selfPID: Int32 = getpid()
    /// Waiters that have not refreshed their heartbeat for this long are dropped.
    public var staleWaiterAfter: TimeInterval = 120
    /// Cached simslim state is refreshed at least this often.
    public var slimRescanAfter: TimeInterval = 300
    /// Environment used for `$SIMLEASE_IDLE_SHUTDOWN`. Tests replace it.
    public var environment: [String: String] = ProcessInfo.processInfo.environment
    /// Longest the idle reaper sleeps between checks; also bounds how late a clone released while the
    /// reaper sleeps is shut down, and how fast a lease whose owner died is noticed.
    public var reaperPollInterval: TimeInterval = 10
    /// Idle clones shut down by the most recent reap (for gc's report).
    public private(set) var lastIdleShutdowns: [(String, String)] = []

    public init(store: LeaseStore,
                sim: SimulatorControl = SimctlClient(),
                physical: PhysicalDeviceProvider = DevicectlClient(),
                processes: ProcessChecker = SystemProcessChecker(),
                resources: ResourceProvider = SystemResources(),
                slim: SlimControl = SimslimClient(),
                memory: MemoryProbe = ProcessTreeProbe(),
                clock: @escaping @Sendable () -> Date = { Date() },
                config: Config? = nil) {
        self.store = store
        self.history = HistoryLog(url: store.historyURL)
        self.sim = sim
        self.physical = physical
        self.processes = processes
        self.resources = resources
        self.slimmer = slim
        self.memory = memory
        self.clock = clock
        self.configOverride = config
    }

    /// Appends to the history log. Call while holding the lease lock. Failures are warnings.
    func record(_ events: [HistoryEvent]) {
        let events = events.filter { !Self.isInternal($0.agent) }
        guard !events.isEmpty else { return }
        do {
            try history.append(events, now: clock())
        } catch {
            onWarning?("lease history not recorded: \(error)")
        }
    }

    func record(_ action: HistoryEvent.Action, _ leases: [Lease], detail: String? = nil) {
        let now = clock()
        record(leases.map { HistoryEvent(action, $0, at: now, detail: detail) })
    }

    func loadConfig() throws -> Config {
        if let configOverride { return configOverride }
        return try Config.load(from: store.configURL)
    }

    // MARK: - Reaping

    /// Removes expired leases, leases whose owner process is gone, and dead/stale waiters.
    @discardableResult
    func reap(_ state: inout LeaseState) -> [Lease] {
        let now = clock()
        var removed: [Lease] = []
        var events: [HistoryEvent] = []
        state.leases.removeAll { lease in
            var why: String?
            if lease.expiresAt <= now {
                why = "expired"
            } else if let pid = lease.pid, !processes.isAlive(pid, startedAt: lease.pidStartedAt) {
                why = "process exited"
            }
            guard let why else { return false }
            removed.append(lease)
            events.append(HistoryEvent(.reclaimed, lease, at: now, detail: why))
            return true
        }
        record(events)
        for lease in removed where lease.restoreShutdown == true {
            shutdownIfBooted(lease.udid)
        }
        state.waiters.removeAll { w in
            now.timeIntervalSince(w.lastSeen) > staleWaiterAfter || !processes.isAlive(w.pid, startedAt: w.pidStartedAt)
        }
        if let r = state.idleReaper, !processes.isAlive(r.pid, startedAt: r.pidStartedAt) { state.idleReaper = nil }
        state.cooldownUntil = state.cooldownUntil.filter { $0.value > now }
        lastIdleShutdowns = reapIdle(&state, timeout: idleTimeout())
        return removed
    }

    // MARK: - Idle shutdown

    /// Effective `idleShutdown`; nil = never. A bad value is reported and treated as never.
    public func idleTimeout() -> TimeInterval? {
        do {
            return try loadConfig().idleShutdownInterval(environment: environment)
        } catch {
            onWarning?("idle shutdown disabled: \(error)")
            return nil
        }
    }

    /// Starts the idle clock for booted, unleased simlease clones and shuts down those idle longer than `timeout`.
    /// Only simlease's own clones (registered and carrying the prefix) are ever touched.
    func reapIdle(_ state: inout LeaseState, timeout: TimeInterval?) -> [(String, String)] {
        let leased = Set(state.leases.filter { $0.kind == .sim }.map(\.udid))
        let clones = Set(state.clones)
        state.idleSince = state.idleSince.filter { clones.contains($0.key) && !leased.contains($0.key) }
        guard let timeout else {
            state.idleSince = [:]
            return []
        }
        let idleClones = state.clones.filter { !leased.contains($0) }
        guard !idleClones.isEmpty, let devices = try? sim.listDevices() else { return [] }
        let byUDID = Dictionary(devices.map { ($0.udid, $0) }, uniquingKeysWith: { a, _ in a })
        let now = clock()
        var shut: [(String, String)] = []
        for udid in idleClones {
            guard let d = byUDID[udid], d.isBooted, d.name.hasPrefix(Self.clonePrefix) else {
                state.idleSince[udid] = nil
                continue
            }
            let since = state.idleSince[udid] ?? now
            state.idleSince[udid] = since
            if now.timeIntervalSince(since) >= timeout {
                // Re-checked under the lock: the device is not leased right now.
                if (try? sim.shutdown(udid)) != nil {
                    shut.append((udid, d.name))
                    state.idleSince[udid] = nil
                }
            }
        }
        return shut
    }

    /// When each idle clone will be shut down (empty when idle shutdown is off).
    func shutdownTimes(_ state: LeaseState, timeout: TimeInterval?) -> [String: Date] {
        guard let timeout else { return [:] }
        return state.idleSince.mapValues { $0.addingTimeInterval(timeout) }
    }

    /// Whether a background reaper should be started: idle shutdown is on, something needs watching
    /// (an idle clone counting down, or a leased clone whose lease may expire / owner may die),
    /// and no reaper is running.
    public func needsIdleReaper() throws -> Bool {
        try store.withLock { state in
            reap(&state)
            return idleTimeout() != nil && state.idleReaper == nil && hasIdleWork(state)
        }
    }

    /// Records a just-spawned reaper so concurrent commands don't start a second one.
    public func registerIdleReaper(pid: Int32) {
        _ = try? store.withLock { state in
            if state.idleReaper == nil {
                state.idleReaper = ProcessRef(pid: pid, pidStartedAt: processes.startTime(of: pid))
            }
        }
    }

    func hasIdleWork(_ state: LeaseState) -> Bool {
        let clones = Set(state.clones)
        return !state.idleSince.isEmpty || state.leases.contains { $0.kind == .sim && clones.contains($0.udid) }
    }

    /// Body of `simlease _idle-reaper`: reaps (which shuts down clones idle too long) until nothing is left
    /// to watch. Exits at once if another reaper is alive.
    public func runIdleReaper() throws {
        let me = ProcessRef(pid: selfPID, pidStartedAt: processes.startTime(of: selfPID))
        defer {
            _ = try? store.withLock { state in
                if state.idleReaper == me { state.idleReaper = nil }
            }
        }
        while true {
            let next: TimeInterval? = try store.withLock { state in
                reap(&state)
                if let other = state.idleReaper, other != me { return nil }
                guard let timeout = idleTimeout(), hasIdleWork(state) else { return nil }
                state.idleReaper = me
                let now = clock()
                var wait = min(reaperPollInterval, timeout)
                for since in state.idleSince.values {
                    wait = min(wait, since.addingTimeInterval(timeout).timeIntervalSince(now))
                }
                let clones = Set(state.clones)
                for l in state.leases where l.kind == .sim && clones.contains(l.udid) {
                    wait = min(wait, l.expiresAt.timeIntervalSince(now))
                }
                return max(1, wait + 0.5)
            }
            guard let next else { return }
            sleeper(next)
        }
    }

    // MARK: - Slim state

    /// Refreshes the cached simslim state when a booted simulator's state is unknown or the cache is old.
    func refreshSlim(_ state: inout LeaseState, _ devices: [SimDevice], force: Bool = false) {
        let existing = Set(devices.map(\.udid))
        state.slim = state.slim.filter { existing.contains($0.key) }
        guard slimmer.isAvailable else { return }
        let now = clock()
        let unknownBooted = devices.contains { $0.isBooted && state.slim[$0.udid] == nil }
        let stale = state.slimScannedAt.map { now.timeIntervalSince($0) > slimRescanAfter } ?? true
        guard force || unknownBooted || stale else { return }
        guard let infos = try? slimmer.list() else { return }
        for info in infos {
            if let s = info.isSlim { state.slim[info.udid] = s }
        }
        state.slimScannedAt = now
    }

    /// Known simslim state; without simslim every simulator is stock.
    func slimState(_ udid: String, _ state: LeaseState) -> Bool? {
        guard slimmer.isAvailable else { return false }
        return state.slim[udid]
    }

    func slimClonesEnabled(_ config: Config) -> Bool {
        slimmer.isAvailable && (config.slimClones ?? true)
    }

    // MARK: - Acquire

    public func acquire(_ req: AcquireRequest) throws -> Lease {
        guard !req.agent.isEmpty else { throw SimleaseError.usage("--agent is required") }
        guard req.ttl > 0 else { throw SimleaseError.usage("--ttl must be positive") }
        var pidStart: Double?
        if let pid = req.pid {
            guard let t = processes.startTime(of: pid) else { throw SimleaseError.pidNotRunning(pid) }
            pidStart = t
        }
        switch req.kind {
        case .device: return try acquirePhysical(req, pidStart: pidStart)
        case .sim: return try acquireSimulator(req, pidStart: pidStart)
        }
    }

    /// Leases `count` devices for one request, all or none: if one cannot be had, the others are released.
    public func acquire(_ req: AcquireRequest, count: Int) throws -> [Lease] {
        guard count >= 1 else { throw SimleaseError.usage("--count must be at least 1") }
        if count > 1, req.udid != nil { throw SimleaseError.usage("--count and --udid cannot be combined") }
        var got: [Lease] = []
        do {
            for _ in 0..<count { got.append(try acquire(req)) }
            return got
        } catch {
            for l in got { _ = try? release(udid: l.udid, detail: "rolled back: --count \(count) not met") }
            throw error
        }
    }

    private func makeLease(_ req: AcquireRequest, udid: String, name: String, kind: DeviceKind, pidStart: Double?) -> Lease {
        let now = clock()
        var lease = Lease(udid: udid, kind: kind, name: name, agent: req.agent, pid: req.pid, pidStartedAt: pidStart,
                          startedAt: now, expiresAt: now.addingTimeInterval(req.ttl), ttl: req.ttl)
        lease.purpose = req.purpose.flatMap { $0.isEmpty ? nil : $0 }
        return lease
    }

    /// What to do with a device after it is leased, outside the lock.
    enum Prepare: Equatable {
        /// Already booted; nothing to do.
        case none
        /// Plain boot.
        case boot
        /// `simslim on` (boots, slims, reboots), then make sure it is up.
        case slimAndBoot
        /// Boot, then slim if simslim reports it as stock.
        case bootThenSlimIfStock
    }

    private enum Attempt {
        case acquired(Lease, Prepare)
        case blocked(CapacitySnapshot)
    }

    /// Retries `attemptSimulator` until it gets a device, sleeping outside the lock while over budget.
    private func acquireSimulator(_ req: AcquireRequest, pidStart: Double?) throws -> Lease {
        let config = try loadConfig()
        let budget = Budget.compute(config: config, resources: resources)
        let waiterID = UUID().uuidString
        let queue = req.wait != .noWait
        var queued = false
        defer {
            if queued { try? store.withLock { state in state.waiters.removeAll { $0.id == waiterID } } }
        }
        let start = clock()
        var lastReport: Date?

        while true {
            switch try attemptSimulator(req, pidStart: pidStart, config: config, budget: budget,
                                        waiterID: waiterID, queueIfBlocked: queue) {
            case .acquired(let lease, let prepare):
                queued = false  // removed inside the same critical section
                do {
                    try self.prepare(lease.udid, prepare)
                } catch {
                    _ = try? release(udid: lease.udid, detail: "boot failed")
                    throw error
                }
                return lease
            case .blocked(let snapshot):
                guard case .wait(let timeout) = req.wait else {
                    throw SimleaseError.atCapacity(snapshot.describe())
                }
                queued = true
                let now = clock()
                let waited = now.timeIntervalSince(start)
                if let timeout, waited >= timeout {
                    throw SimleaseError.capacityTimeout("waited \(TimeSpan.formatElapsed(waited)); " + snapshot.describe())
                }
                if lastReport == nil || now.timeIntervalSince(lastReport!) >= reportInterval {
                    onWait?(snapshot, waited)
                    lastReport = now
                }
                var nap = pollInterval
                if let timeout { nap = min(nap, max(0.01, timeout - waited)) }
                sleeper(nap)
            }
        }
    }

    /// Boots and (if asked) slims a leased simulator. simslim failures are warnings: the device stays usable, stock.
    func prepare(_ udid: String, _ how: Prepare) throws {
        switch how {
        case .none:
            return
        case .boot:
            try sim.boot(udid)
        case .slimAndBoot:
            trySlim(udid, preserveBootState: false)
            // Waits for boot completion; also the stock fallback if simslim failed.
            try sim.boot(udid)
        case .bootThenSlimIfStock:
            try sim.boot(udid)
            let info = (try? slimmer.list())?.first { $0.udid == udid }
            if let s = info?.isSlim {
                recordSlim(udid, s)
                if !s, trySlim(udid, preserveBootState: false) != nil { try sim.boot(udid) }
            }
        }
    }

    /// Runs `simslim on`; records the result. Returns nil on failure (after warning).
    @discardableResult
    func trySlim(_ udid: String, preserveBootState: Bool) -> Bool? {
        do {
            try slimmer.slim(udid, preserveBootState: preserveBootState)
            recordSlim(udid, true)
            return true
        } catch {
            onWarning?("simslim on \(udid) failed, continuing with a stock simulator: \(error)")
            return nil
        }
    }

    func recordSlim(_ udid: String, _ slim: Bool) {
        _ = try? store.withLock { state in state.slim[udid] = slim }
    }

    private func attemptSimulator(_ req: AcquireRequest, pidStart: Double?, config: Config, budget: Budget,
                                  waiterID: String, queueIfBlocked: Bool) throws -> Attempt {
        try store.withLock { state -> Attempt in
            reap(&state)
            let devices = try sim.listDevices()
            forgetVanished(&state, devices)
            refreshSlim(&state, devices)
            let leasedBy = Dictionary(state.leases.map { ($0.udid, $0.agent) }, uniquingKeysWith: { a, _ in a })
            let clones = Set(state.clones)
            let slimClones = slimClonesEnabled(config)
            func isOurClone(_ d: SimDevice) -> Bool { clones.contains(d.udid) && d.name.hasPrefix(Self.clonePrefix) }
            func costOf(_ d: SimDevice) -> Cost { budget.cost(slim: slimState(d.udid, state) == true) }

            // Every booted simulator uses budget (simlease's or not), plus leased ones still booting.
            var booted = bootedOrPending(devices, state)
            var used = booted.reduce(Cost.zero) { $0 + costOf($1) }

            // FIFO: only waiters queued before us have priority.
            let myIndex = state.waiters.firstIndex { $0.id == waiterID }
            let ahead = myIndex ?? state.waiters.count
            let isHead = ahead == 0

            /// Room for `cost` for us, after leaving the same room for each waiter ahead.
            func mayBoot(_ cost: Cost) -> Bool {
                budget.fits(used: used, count: booted.count, adding: cost * (ahead + 1), extraCount: ahead + 1)
            }
            /// The head may reuse booted devices freely; others only if the waiters ahead could still boot.
            func mayReuseBooted(_ unit: Cost) -> Bool {
                isHead || budget.fits(used: used, count: booted.count, adding: unit * ahead, extraCount: ahead)
            }

            func snapshot() -> CapacitySnapshot {
                makeSnapshot(budget: budget, booted: booted, state: state, leasedBy: leasedBy, clones: clones,
                             ahead: ahead, measured: [:])
            }
            func blocked() -> Attempt {
                let now = clock()
                if let myIndex {
                    state.waiters[myIndex].lastSeen = now
                } else if queueIfBlocked {
                    state.waiters.append(Waiter(id: waiterID, agent: req.agent, pid: selfPID,
                                                pidStartedAt: processes.startTime(of: selfPID),
                                                since: now, lastSeen: now))
                }
                return .blocked(snapshot())
            }
            func take(_ udid: String, _ name: String, _ prepare: Prepare, restoreShutdown: Bool = false) -> Attempt {
                var l = makeLease(req, udid: udid, name: name, kind: .sim, pidStart: pidStart)
                if restoreShutdown { l.restoreShutdown = true }
                state.leases.append(l)
                record(.acquired, [l])
                state.idleSince[udid] = nil
                state.waiters.removeAll { $0.id == waiterID }
                return .acquired(l, prepare)
            }
            /// At the head of the queue and over budget: shut down idle booted simlease clones
            /// (stock ones first, they cost more) until `cost` fits.
            func makeRoom(for cost: Cost) -> Bool {
                guard isHead else { return false }
                while !mayBoot(cost) {
                    let idle = booted.filter { isOurClone($0) && leasedBy[$0.udid] == nil && $0.isBooted }
                        .sorted { (slimState($0.udid, state) == true ? 1 : 0) < (slimState($1.udid, state) == true ? 1 : 0) }
                    guard let victim = idle.first, (try? sim.shutdown(victim.udid)) != nil else { return false }
                    booted.removeAll { $0.udid == victim.udid }
                    used = booted.reduce(Cost.zero) { $0 + costOf($1) }
                }
                return true
            }
            /// How to prepare a shut-down device we are about to boot, and what it will cost.
            func plan(_ d: SimDevice) -> (Prepare, Cost) {
                let known = slimState(d.udid, state)
                if slimClones && isOurClone(d) {
                    switch known {
                    case true?: return (.boot, budget.cost(slim: true))
                    case false?: return (.slimAndBoot, budget.cost(slim: true))
                    case nil: return (.bootThenSlimIfStock, budget.cost(slim: true))
                    }
                }
                return (.boot, budget.cost(slim: known == true))
            }

            let template = Result { try resolveTemplate(config, devices) }
            let excluded = Set((config.exclude ?? []).map { $0.lowercased() })
            let templateUDID = (try? template.get())??.udid
            func isExcluded(_ d: SimDevice) -> Bool {
                excluded.contains(d.udid.lowercased()) || excluded.contains(d.name.lowercased())
            }

            // Explicit UDID: no matching, no cloning.
            if let udid = req.udid {
                guard let d = devices.first(where: { $0.udid.caseInsensitiveCompare(udid) == .orderedSame }) else {
                    throw SimleaseError.deviceNotFound(udid)
                }
                if let owner = leasedBy[d.udid] { throw SimleaseError.alreadyLeased(udid: d.udid, agent: owner) }
                let isTemplate = d.udid == templateUDID
                let protected = isTemplate || isExcluded(d)
                if protected && !req.force {
                    let why = isTemplate ? "is the clone template" : "is in the exclude list"
                    throw SimleaseError.protectedDevice(
                        "\(d.name) (\(d.udid)) \(why) in \(store.configURL.path); simlease will not hand it out. "
                        + "Pass --force to lease it anyway (it is shut down again on release if simlease booted it).")
                }
                if d.isBooted { return take(d.udid, d.name, .none) }
                let (prep, cost) = plan(d)
                let restore = isTemplate || !isOurClone(d)
                // Never shut down other clones to make room for a forced template / excluded device.
                if mayBoot(cost) || (!protected && makeRoom(for: cost)) {
                    return take(d.udid, d.name, prep, restoreShutdown: restore)
                }
                return blocked()
            }

            let criteria: Criteria
            if req.model != nil || req.runtime != nil {
                criteria = Criteria(model: req.model.map(normalize), runtime: req.runtime.map(normalizeRuntime))
            } else if config.template != nil, let t = try? template.get() {
                // Default to whatever the template is.
                criteria = Criteria(model: normalize(deviceTypeName(t.deviceTypeIdentifier)),
                                    runtime: normalizeRuntime(runtimeName(t.runtimeIdentifier)))
            } else {
                // No template, or it is gone: any free iPhone still serves; cloning fails below.
                criteria = Criteria(model: nil, runtime: nil, iPhoneOnly: true)
            }

            let wantedTag = req.tag?.lowercased()
            let candidates = devices.filter { d in
                d.isAvailable
                    && (wantedTag.map { config.tags(udid: d.udid, name: d.name).contains($0) } ?? true)
                    && leasedBy[d.udid] == nil
                    && d.udid != templateUDID
                    && !isExcluded(d)
                    && criteria.matches(d)
            }.sorted { a, b in
                // Booted before shut down, our clones before others, slim before stock.
                func key(_ d: SimDevice) -> (Int, Int, Int) {
                    (d.isBooted ? 0 : 1, clones.contains(d.udid) ? 0 : 1, slimState(d.udid, state) == true ? 0 : 1)
                }
                return key(a) < key(b)
            }

            // 1. Reuse something already booted (costs nothing extra).
            let newCloneCost = budget.cost(slim: slimClones)
            if let d = candidates.first(where: \.isBooted) {
                if mayReuseBooted(newCloneCost) { return take(d.udid, d.name, .none) }
                return blocked()
            }

            // 2. Boot an existing device, or 3. clone the template. Both need budget.
            if let d = candidates.first {
                let (prep, cost) = plan(d)
                guard mayBoot(cost) || makeRoom(for: cost) else { return blocked() }
                // Warm clones stay booted after release; anything else goes back to shut down.
                return take(d.udid, d.name, prep, restoreShutdown: !isOurClone(d))
            }

            // Clones carry no tags, so a tagged request never clones.
            if let tag = req.tag {
                throw SimleaseError.noDeviceAvailable("no unleased simulator has tag '\(tag)' (config tags)")
            }
            guard config.template != nil else { throw SimleaseError.noTemplate(configPath: store.configURL.path) }
            let t = try template.get()!
            guard criteria.matches(t) else {
                throw SimleaseError.templateMismatch(
                    "no free simulator matches the request, and the template '\(t.name)' "
                    + "(\(deviceTypeName(t.deviceTypeIdentifier)), \(runtimeName(t.runtimeIdentifier))) does not match it either")
            }
            guard mayBoot(newCloneCost) || makeRoom(for: newCloneCost) else { return blocked() }
            guard !t.isBooted else { throw SimleaseError.templateBooted("\(t.name) (\(t.udid))") }
            let suffix = UUID().uuidString.prefix(6)
            let name = "\(Self.clonePrefix)\(t.name)-\(suffix)"
            let newUDID = try sim.clone(t.udid, name: name)
            state.clones.append(newUDID)
            // Clones do not inherit simslim state, so slim every new clone.
            return take(newUDID, name, slimClones ? .slimAndBoot : .boot)
        }
    }

    func makeSnapshot(budget: Budget, booted: [SimDevice], state: LeaseState, leasedBy: [String: String],
                      clones: Set<String>, ahead: Int?, measured: [String: UInt64]) -> CapacitySnapshot {
        CapacitySnapshot(
            memoryBudgetGB: budget.memoryGB, cpuBudget: budget.cpu, maxBooted: budget.maxBooted,
            explanation: budget.explanation,
            booted: booted.map { d in
                let s = slimState(d.udid, state)
                return BootedSimulator(udid: d.udid, name: d.name, leasedBy: leasedBy[d.udid],
                                       isClone: clones.contains(d.udid), slim: s,
                                       cost: budget.cost(slim: s == true),
                                       measuredMB: measured[d.udid].map { Int($0 / 1_048_576) })
            },
            waiting: state.waiters.count, ahead: ahead, simslim: slimmer.isAvailable)
    }

    /// Leases a physical device. Devices resting after `release --cooldown` are skipped; naming one with
    /// `udid` waits for the rest to end, as long as `wait` allows. With `requireUnlocked`, a device whose
    /// screen is locked is let go again and the next one tried; the lock is read outside the lease lock.
    private func acquirePhysical(_ req: AcquireRequest, pidStart: Double?) throws -> Lease {
        let started = clock()
        var lastReport: Date?
        var lockedNames: [String] = []
        var skip: Set<String> = []
        while true {
            let picked: Result<Lease, SimleaseError> = try store.withLock { state in
                reap(&state)
                let devices = try physical.listDevices()
                let leasedBy = Dictionary(state.leases.map { ($0.udid, $0.agent) }, uniquingKeysWith: { a, _ in a })
                let now = clock()
                func resting(_ udid: String) -> Date? { state.cooldownUntil[udid].flatMap { $0 > now ? $0 : nil } }
                func take(_ d: PhysicalDevice) -> Result<Lease, SimleaseError> {
                    let l = makeLease(req, udid: d.udid, name: d.name, kind: .device, pidStart: pidStart)
                    state.leases.append(l)
                    record(.acquired, [l])
                    return .success(l)
                }

                if let udid = req.udid {
                    guard let d = devices.first(where: { $0.udid.caseInsensitiveCompare(udid) == .orderedSame }) else {
                        throw SimleaseError.deviceNotFound(udid)
                    }
                    if let owner = leasedBy[d.udid] { throw SimleaseError.alreadyLeased(udid: d.udid, agent: owner) }
                    if let until = resting(d.udid) {
                        let left = TimeSpan.formatElapsed(until.timeIntervalSince(now))
                        return .failure(.coolingDown("\(d.name) is cooling down for another \(left)"))
                    }
                    return take(d)
                }

                let model = req.model.map(normalize)
                let runtime = req.runtime.map(normalizeRuntime)
                let wantedTag = req.tag?.lowercased()
                let config = try loadConfig()
                let matching = devices.filter { d in
                    guard leasedBy[d.udid] == nil, d.isAvailable, !skip.contains(d.udid) else { return false }
                    if let model {
                        guard normalize(d.model) == model || normalize(d.name) == model else { return false }
                    } else {
                        guard d.platform == "iOS" || d.platform == "iPadOS" else { return false }
                    }
                    if let runtime {
                        guard normalizeRuntime("\(d.platform)-\(d.osVersion)") == runtime else { return false }
                    }
                    if let wantedTag, !config.tags(udid: d.udid, name: d.name).contains(wantedTag) { return false }
                    return true
                }
                let candidates = matching.filter { resting($0.udid) == nil }
                    .sorted { ($0.isConnected ? 0 : 1) < ($1.isConnected ? 0 : 1) }
                if let d = candidates.first { return take(d) }

                var why = "no unleased physical device matches"
                    + (req.model.map { " model '\($0)'" } ?? "") + (req.tag.map { " tag '\($0)'" } ?? "")
                let cooling = matching.compactMap { d in resting(d.udid).map { (d.name, $0) } }
                if !cooling.isEmpty {
                    why += "; cooling down: " + cooling.map {
                        "\($0.0) (\(TimeSpan.formatElapsed($0.1.timeIntervalSince(now))) left)"
                    }.joined(separator: ", ")
                }
                if !lockedNames.isEmpty {
                    why += "; locked: " + lockedNames.joined(separator: ", ")
                    if cooling.isEmpty { return .failure(.deviceLocked(why + ". Unlock one and retry.")) }
                }
                return .failure(.noDeviceAvailable(why))
            }
            switch picked {
            case .success(let lease):
                guard req.requireUnlocked, physical.isLocked(lease.udid) == true else { return lease }
                _ = try? release(udid: lease.udid, detail: "device locked")
                if req.udid != nil {
                    throw SimleaseError.deviceLocked("\(lease.name) is locked. Unlock it, keep it unlocked, and retry.")
                }
                lockedNames.append(lease.name)
                skip.insert(lease.udid)
            case .failure(.coolingDown(let message)):
                let waited = clock().timeIntervalSince(started)
                guard case .wait(let timeout) = req.wait, timeout.map({ waited < $0 }) ?? true else {
                    throw SimleaseError.coolingDown(message)
                }
                if lastReport.map({ clock().timeIntervalSince($0) >= reportInterval }) ?? true {
                    onWarning?("\(message); waiting")
                    lastReport = clock()
                }
                sleeper(pollInterval)
            case .failure(let error):
                throw error
            }
        }
    }

    // MARK: - Release / renew / list / gc

    /// Releases the lease on `udid`. Idempotent: returns nil if it was not leased.
    @discardableResult
    public func release(udid: String, shutdown: Bool = false, detail: String? = nil,
                        cooldown: TimeInterval? = nil) throws -> Lease? {
        try store.withLock { state in
            reap(&state)
            guard let idx = state.leases.firstIndex(where: { $0.udid.caseInsensitiveCompare(udid) == .orderedSame }) else {
                return nil
            }
            let lease = state.leases.remove(at: idx)
            if let cooldown, cooldown > 0 { state.cooldownUntil[lease.udid] = clock().addingTimeInterval(cooldown) }
            record(.released, [lease], detail: detail)
            afterRelease([lease], shutdown: shutdown, &state)
            return lease
        }
    }

    /// Releases every lease held by `agent`.
    @discardableResult
    public func release(agent: String, shutdown: Bool = false, cooldown: TimeInterval? = nil) throws -> [Lease] {
        try store.withLock { state in
            reap(&state)
            let mine = state.leases.filter { $0.agent == agent }
            if let cooldown, cooldown > 0 {
                for l in mine { state.cooldownUntil[l.udid] = clock().addingTimeInterval(cooldown) }
            }
            state.leases.removeAll { $0.agent == agent }
            record(.released, mine)
            afterRelease(mine, shutdown: shutdown, &state)
            return mine
        }
    }

    /// Shuts released simulators down when asked to (or when simlease booted a non-clone for the lease);
    /// otherwise a released clone starts its idle-shutdown clock.
    func afterRelease(_ leases: [Lease], shutdown: Bool, _ state: inout LeaseState) {
        for l in leases where l.kind == .sim {
            if shutdown || l.restoreShutdown == true {
                shutdownIfBooted(l.udid)
                state.idleSince[l.udid] = nil
            } else if state.clones.contains(l.udid), !state.leases.contains(where: { $0.udid == l.udid }) {
                state.idleSince[l.udid] = clock()
            }
        }
        lastIdleShutdowns += reapIdle(&state, timeout: idleTimeout())
    }

    private func shutdownIfBooted(_ udid: String) {
        if let d = try? sim.listDevices().first(where: { $0.udid == udid }), d.isBooted {
            try? sim.shutdown(udid)
        }
    }

    public func renew(udid: String, ttl: TimeInterval? = nil) throws -> Lease {
        if let ttl, ttl <= 0 { throw SimleaseError.usage("--ttl must be positive") }
        return try store.withLock { state in
            reap(&state)
            guard let idx = state.leases.firstIndex(where: { $0.udid.caseInsensitiveCompare(udid) == .orderedSame }) else {
                throw SimleaseError.notLeased(udid)
            }
            let newTTL = ttl ?? state.leases[idx].ttl
            state.leases[idx].ttl = newTTL
            state.leases[idx].expiresAt = clock().addingTimeInterval(newTTL)
            record(.renewed, [state.leases[idx]])
            return state.leases[idx]
        }
    }

    public func list() throws -> [Lease] {
        try store.withLock { state in
            reap(&state)
            guard state.leases.contains(where: { $0.kind == .sim }), let sims = try? sim.listDevices() else {
                return state.leases
            }
            return markMissing(state.leases, sims)
        }
    }

    /// Copies of `leases` with `deviceMissing` set for simulators not in `sims`.
    /// Physical devices are never marked: one that is unplugged or away is not deleted.
    func markMissing(_ leases: [Lease], _ sims: [SimDevice]) -> [Lease] {
        let live = Set(sims.map(\.udid))
        return leases.map { l in
            var l = l
            if l.kind == .sim && !live.contains(l.udid) { l.deviceMissing = true }
            return l
        }
    }

    /// Forgets clones, slim state and idle clocks of simulators that no longer exist.
    func forgetVanished(_ state: inout LeaseState, _ sims: [SimDevice]) {
        let live = Set(sims.map(\.udid))
        state.clones.removeAll { !live.contains($0) }
        state.slim = state.slim.filter { live.contains($0.key) }
        state.idleSince = state.idleSince.filter { live.contains($0.key) }
    }

    public struct GCReport: Sendable {
        public var reaped: [Lease] = []
        /// Leases reclaimed because their simulator was deleted.
        public var deletedDevices: [Lease] = []
        /// (udid, name) of deleted clones.
        public var deletedClones: [(String, String)] = []
        /// (udid, name) of idle clones that were shut down to free capacity.
        public var shutDownClones: [(String, String)] = []
        /// (udid, name) of idle stock clones that were slimmed.
        public var slimmedClones: [(String, String)] = []
        /// (udid, name) of clones shut down because they were idle longer than `idleShutdown`.
        public var idleShutDown: [(String, String)] = []
        public var errors: [String] = []
    }

    /// - pruneClones: delete idle simlease clones.
    /// - shutdownIdle: shut down idle booted simlease clones. Also done automatically while someone is waiting.
    /// - slim: run `simslim on` for idle simlease clones known to be stock (needs simslim; reboots them).
    public func gc(pruneClones: Bool = false, shutdownIdle: Bool = false, slim: Bool = true) throws -> GCReport {
        let config = try loadConfig()
        let budget = Budget.compute(config: config, resources: resources)
        var toSlim: [(SimDevice, Bool)] = []  // (device, was shut down)
        var report: GCReport = try store.withLock { state in
            var report = GCReport()
            report.reaped = reap(&state)
            report.idleShutDown = lastIdleShutdowns
            let devices = try sim.listDevices()
            let live = Set(devices.map(\.udid))
            report.deletedDevices = state.leases.filter { $0.kind == .sim && !live.contains($0.udid) }
            state.leases.removeAll { $0.kind == .sim && !live.contains($0.udid) }
            record(.reclaimed, report.deletedDevices, detail: "device deleted")
            forgetVanished(&state, devices)
            let wantShutdown = shutdownIdle || !state.waiters.isEmpty
            let wantSlim = slim && slimClonesEnabled(config)
            guard pruneClones || wantShutdown || wantSlim else { return report }
            refreshSlim(&state, devices, force: wantSlim)
            let byUDID = Dictionary(devices.map { ($0.udid, $0) }, uniquingKeysWith: { a, _ in a })
            let leased = Set(state.leases.map(\.udid))
            var keep: [String] = []
            for udid in state.clones {
                guard let d = byUDID[udid] else { continue }  // already gone
                // Double check: only devices we cloned AND that carry our prefix.
                guard !leased.contains(udid), d.name.hasPrefix(Self.clonePrefix) else {
                    keep.append(udid)
                    continue
                }
                do {
                    if pruneClones {
                        if d.isBooted { try sim.shutdown(udid) }
                        try sim.delete(udid)
                        report.deletedClones.append((udid, d.name))
                        continue
                    }
                    if wantShutdown && d.isBooted {
                        try sim.shutdown(udid)
                        report.shutDownClones.append((udid, d.name))
                    } else if wantSlim && state.slim[udid] == false {
                        toSlim.append((d, !d.isBooted))
                    }
                    keep.append(udid)
                } catch {
                    keep.append(udid)
                    report.errors.append("\(udid): \(error)")
                }
            }
            state.clones = keep

            // Slimming a shut-down clone boots it for a while: only if the budget has room for it.
            var booted = bootedOrPending(devices, state)
            var used = booted.reduce(Cost.zero) { $0 + budget.cost(slim: slimState($1.udid, state) == true) }
            toSlim = toSlim.filter { d, wasShutdown in
                guard wasShutdown else { return true }
                let full = budget.cost(slim: false)
                guard budget.fits(used: used, count: booted.count, adding: full) else { return false }
                booted.append(d)
                used = used + full
                return true
            }
            // Hold them with a short gc lease so nobody grabs a rebooting device.
            let now = clock()
            for (d, _) in toSlim {
                state.leases.append(Lease(udid: d.udid, kind: .sim, name: d.name, agent: Self.gcAgent, pid: selfPID,
                                          pidStartedAt: processes.startTime(of: selfPID), startedAt: now,
                                          expiresAt: now.addingTimeInterval(1800), ttl: 1800))
            }
            return report
        }

        for (d, wasShutdown) in toSlim {
            do {
                try slimmer.slim(d.udid, preserveBootState: wasShutdown)
                recordSlim(d.udid, true)
                report.slimmedClones.append((d.udid, d.name))
            } catch {
                report.errors.append("simslim on \(d.udid): \(error)")
            }
            _ = try? store.withLock { state in
                state.leases.removeAll { $0.udid == d.udid && $0.agent == Self.gcAgent }
            }
        }
        return report
    }

    /// Budget, booted simulators, leases and queue in one consistent read.
    public func status() throws -> StatusReport {
        let config = try loadConfig()
        let budget = Budget.compute(config: config, resources: resources)
        let measured = memory.measure()
        return try store.withLock { state in
            reap(&state)
            let devices = try sim.listDevices()
            forgetVanished(&state, devices)
            refreshSlim(&state, devices)
            let leasedBy = Dictionary(state.leases.map { ($0.udid, $0.agent) }, uniquingKeysWith: { a, _ in a })
            var snap = makeSnapshot(budget: budget, booted: bootedOrPending(devices, state), state: state,
                                    leasedBy: leasedBy, clones: Set(state.clones), ahead: nil, measured: measured)
            let timeout = idleTimeout()
            let times = shutdownTimes(state, timeout: timeout)
            for i in snap.booted.indices { snap.booted[i].shutdownAt = times[snap.booted[i].udid] }
            snap.idleShutdown = timeout
            return StatusReport(capacity: snap, leases: markMissing(state.leases, devices), waiters: state.waiters)
        }
    }

    /// Simulators that use capacity: booted or booting ones (simlease's or not),
    /// plus leased simulators that are about to boot.
    func bootedOrPending(_ devices: [SimDevice], _ state: LeaseState) -> [SimDevice] {
        let leasedSims = Set(state.leases.filter { $0.kind == .sim }.map(\.udid))
        return devices.filter { $0.isBooted || $0.state == "Booting" || leasedSims.contains($0.udid) }
    }

    // MARK: - Template

    func resolveTemplate(_ config: Config, _ devices: [SimDevice]) throws -> SimDevice? {
        guard let t = config.template, !t.isEmpty else { return nil }
        if let d = devices.first(where: { $0.udid.caseInsensitiveCompare(t) == .orderedSame }) { return d }
        let named = devices.filter { $0.name == t }
        if named.count > 1 { throw SimleaseError.templateAmbiguous(t) }
        guard let d = named.first else { throw SimleaseError.templateNotFound(t) }
        return d
    }
}

// MARK: - Matching helpers

struct Criteria {
    var model: String?
    var runtime: String?
    var iPhoneOnly = false

    func matches(_ d: SimDevice) -> Bool {
        if let model {
            guard normalize(deviceTypeName(d.deviceTypeIdentifier)) == model || normalize(d.name) == model else { return false }
        }
        if let runtime {
            guard normalizeRuntime(runtimeName(d.runtimeIdentifier)) == runtime else { return false }
        }
        if iPhoneOnly {
            guard d.deviceTypeIdentifier.contains("iPhone"), d.runtimeIdentifier.contains("iOS") else { return false }
        }
        return true
    }
}

/// "iPhone 18 Pro" / "iPhone-18-Pro" / "iphone_18_pro" -> "iphone-18-pro"
func normalize(_ s: String) -> String {
    var out = s.lowercased().trimmingCharacters(in: .whitespaces)
    for ch in [" ", ".", "_"] { out = out.replacingOccurrences(of: ch, with: "-") }
    return out
}

/// "iOS 27.3" / "iOS-27-3" / "com.apple...SimRuntime.iOS-27-3" -> "ios-27-3"
func normalizeRuntime(_ s: String) -> String {
    normalize(runtimeName(s))
}

/// "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro" -> "iPhone-18-Pro"
func deviceTypeName(_ id: String) -> String {
    if let r = id.range(of: "SimDeviceType.") { return String(id[r.upperBound...]) }
    return id
}

/// "com.apple.CoreSimulator.SimRuntime.iOS-27-3" -> "iOS-27-3"
func runtimeName(_ id: String) -> String {
    if let r = id.range(of: "SimRuntime.") { return String(id[r.upperBound...]) }
    return id
}

// MARK: - Durations

public enum TimeSpan {
    /// Parses "90", "90s", "30m", "2h", "1d", "1h30m".
    public static func parse(_ s: String) -> TimeInterval? {
        let text = s.trimmingCharacters(in: .whitespaces).lowercased()
        guard !text.isEmpty else { return nil }
        if let n = Double(text) { return n > 0 ? n : nil }
        var total: TimeInterval = 0
        var number = ""
        for ch in text {
            if ch.isNumber || ch == "." {
                number.append(ch)
                continue
            }
            guard let n = Double(number) else { return nil }
            switch ch {
            case "s": total += n
            case "m": total += n * 60
            case "h": total += n * 3600
            case "d": total += n * 86400
            default: return nil
            }
            number = ""
        }
        guard number.isEmpty, total > 0 else { return nil }
        return total
    }

    /// Elapsed time ("0s" instead of "expired").
    public static func formatElapsed(_ t: TimeInterval) -> String {
        t < 1 ? "0s" : format(t)
    }

    public static func format(_ t: TimeInterval) -> String {
        if t <= 0 { return "expired" }
        let s = Int(t.rounded())
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m\(s % 60 == 0 ? "" : "\(s % 60)s")" }
        let h = s / 3600, m = (s % 3600) / 60
        return m == 0 ? "\(h)h" : "\(h)h\(m)m"
    }
}
