import XCTest
@testable import SimleaseCore

final class HistoryTests: XCTestCase {
    var dir: URL!
    var clock: FakeClock!
    var procs: FakeProcesses!

    override func setUp() {
        dir = tempDir()
        clock = FakeClock()
        procs = FakeProcesses([getpid(): 1, 500: 5])
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    func engine(_ simctl: FakeSimctl, config: Config = Config(), physical: [PhysicalDevice] = []) -> Simlease {
        let clock = self.clock!
        let e = Simlease(store: LeaseStore(directory: dir), sim: simctl, physical: FakePhysical(devices: physical),
                         processes: procs, resources: FakeResources(), slim: NoSlim(),
                         memory: NoMemory(), clock: { clock.now }, config: config)
        e.environment = ["SIMLEASE_IDLE_SHUTDOWN": "never"]
        return e
    }

    func events(_ e: Simlease) -> [String] {
        e.history.readAll().map { "\($0.event.rawValue) \($0.agent) \($0.udid)" + ($0.detail.map { " \($0)" } ?? "") }
    }

    func testEveryLeaseChangeIsRecorded() throws {
        let simctl = FakeSimctl([sim("A", "a"), sim("B", "b"), sim("C", "c"), sim("D", "d")])
        let e = engine(simctl)
        _ = try e.acquire(AcquireRequest(agent: "alice", udid: "A", ttl: 600))
        clock.advance(60)
        _ = try e.renew(udid: "A", ttl: 1200)
        _ = try e.extend(udid: "A", by: 3600)
        clock.advance(60)
        try e.release(udid: "A")
        _ = try e.acquire(AcquireRequest(agent: "bob", udid: "B", ttl: 60))
        _ = try e.acquire(AcquireRequest(agent: "carol", udid: "C", ttl: 3600, pid: 500))
        _ = try e.acquire(AcquireRequest(agent: "dave", udid: "D", ttl: 3600))
        clock.advance(120)       // bob's lease expires
        procs.set(500, nil)      // carol's process exits
        _ = try e.list()
        try e.forceRelease(udid: "D", by: "tui")

        XCTAssertEqual(events(e), [
            "acquired alice A", "renewed alice A", "renewed alice A +1h", "released alice A",
            "acquired bob B", "acquired carol C", "acquired dave D",
            "reclaimed bob B expired", "reclaimed carol C process exited", "force-released dave D by tui",
        ])
        let all = e.history.readAll()
        XCTAssertEqual(all[0].ttl, 600)
        XCTAssertEqual(all[3].heldFor, 120, "released after 2 minutes")
        XCTAssertEqual(all[5].pid, 500)
        XCTAssertNil(all[3].ttl, "end events carry heldFor, not ttl")

        // Newest first, filters.
        XCTAssertEqual(e.history.query(limit: 2).map(\.event), [.forceReleased, .reclaimed])
        XCTAssertEqual(e.history.query(agent: "alice").count, 4)
        XCTAssertEqual(e.history.query(since: clock.now.addingTimeInterval(-10)).count, 3)
    }

    func testDeletedSimulatorAndAgentReleaseAndPhysical() throws {
        let simctl = FakeSimctl([sim("A", "a"), sim("B", "b")])
        let phone = PhysicalDevice(udid: "P", name: "phone", model: "iPhone", platform: "iOS", osVersion: "27.3",
                                   tunnelState: "connected")
        let e = engine(simctl, physical: [phone])
        _ = try e.acquire(AcquireRequest(agent: "x", udid: "A", ttl: 600))
        _ = try e.acquire(AcquireRequest(agent: "y", udid: "B", ttl: 600))
        _ = try e.acquire(AcquireRequest(agent: "y", kind: .device, ttl: 600))
        simctl.removeExternally("A")
        _ = try e.gc(slim: false)
        try e.release(agent: "y")
        XCTAssertEqual(events(e), ["acquired x A", "acquired y B", "acquired y P",
                                   "reclaimed x A device deleted", "released y B", "released y P"])
    }

    func testGCSlimLeasesAreNotRecorded() throws {
        let simctl = FakeSimctl([sim("A", "simlease-a", state: "Booted")])
        let slim = FakeSlim(simctl: simctl)
        let clock = self.clock!
        let e = Simlease(store: LeaseStore(directory: dir), sim: simctl, physical: FakePhysical(devices: []),
                         processes: procs, resources: FakeResources(), slim: slim, memory: NoMemory(),
                         clock: { clock.now }, config: Config())
        e.environment = ["SIMLEASE_IDLE_SHUTDOWN": "never"]
        try LeaseStore(directory: dir).withLock { $0.clones = ["A"] }
        let r = try e.gc()
        XCTAssertEqual(r.slimmedClones.count, 1)
        XCTAssertEqual(e.history.readAll(), [])
    }

    func testTrimKeepsNewestWithinAge() throws {
        let log = HistoryLog(url: dir.appendingPathComponent("history.jsonl"), maxEvents: 5, maxAge: 1000, trimAboveBytes: 1500)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        func ev(_ i: Int) -> HistoryEvent {
            HistoryEvent(time: t0.addingTimeInterval(Double(i) * 100), event: .acquired, agent: "a\(i)", udid: "U",
                         name: "n", kind: .sim, ttl: 60)
        }
        for i in 0..<20 { try log.append([ev(i)], now: t0.addingTimeInterval(Double(i) * 100)) }
        let kept = log.readAll()
        XCTAssertLessThanOrEqual(kept.count, 20)
        try log.trim(now: t0.addingTimeInterval(1900))
        XCTAssertEqual(log.readAll().map(\.agent), ["a15", "a16", "a17", "a18", "a19"], "max 5 events")
        try log.trim(now: t0.addingTimeInterval(2800))
        XCTAssertEqual(log.readAll().map(\.agent), ["a18", "a19"], "older than maxAge dropped")

        // A garbage line is skipped, not fatal.
        let h = try FileHandle(forWritingTo: log.url)
        h.seekToEndOfFile()
        h.write(Data("not json\n".utf8))
        try h.close()
        XCTAssertEqual(log.readAll().count, 2)
    }

    func testTrimTriggersBySizeAndAge() throws {
        let url = dir.appendingPathComponent("history.jsonl")
        let log = HistoryLog(url: url, maxEvents: 3, maxAge: 86400 * 30, trimAboveBytes: 600)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0..<10 {
            try log.append([HistoryEvent(time: t0, event: .released, agent: "a\(i)", udid: "U", name: "n", kind: .sim,
                                         heldFor: 5)], now: t0)
        }
        XCTAssertLessThanOrEqual(log.readAll().count, 5, "trimmed once over the size limit")
        XCTAssertEqual(log.readAll().last?.agent, "a9")
        // Age: the first event is old enough -> the next append trims it away.
        try log.append([HistoryEvent(time: t0.addingTimeInterval(86400 * 40), event: .acquired, agent: "new", udid: "U",
                                     name: "n", kind: .sim)], now: t0.addingTimeInterval(86400 * 40))
        XCTAssertEqual(log.readAll().map(\.agent), ["new"])
    }

    func testTopHolders() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let ev = [
            HistoryEvent(time: now.addingTimeInterval(-3600), event: .released, agent: "a", udid: "1", name: "n", kind: .sim,
                         heldFor: 1800),
            HistoryEvent(time: now.addingTimeInterval(-60), event: .reclaimed, agent: "b", udid: "2", name: "n", kind: .sim,
                         heldFor: 86400 * 2),  // only the last 24h count
            HistoryEvent(time: now.addingTimeInterval(-60), event: .acquired, agent: "c", udid: "3", name: "n", kind: .sim),
        ]
        let active = [Lease(udid: "4", kind: .sim, name: "n", agent: "a", pid: nil, pidStartedAt: nil,
                            startedAt: now.addingTimeInterval(-600), expiresAt: now.addingTimeInterval(600), ttl: 1200),
                      Lease(udid: "5", kind: .sim, name: "n", agent: Simlease.gcAgent, pid: nil, pidStartedAt: nil,
                            startedAt: now.addingTimeInterval(-600), expiresAt: now.addingTimeInterval(600), ttl: 1200)]
        let top = HistoryLog.topHolders(ev, active: active, now: now, window: 86400)
        XCTAssertEqual(top.map(\.agent), ["b", "a"])
        XCTAssertEqual(top[0].held, 86400 - 60, accuracy: 0.001)
        XCTAssertEqual(top[1].held, 2400)
        XCTAssertEqual(top[1].leases, 2)
    }
}

final class ManageTests: XCTestCase {
    var dir: URL!
    var clock: FakeClock!
    var procs: FakeProcesses!

    override func setUp() {
        dir = tempDir()
        clock = FakeClock()
        procs = FakeProcesses([getpid(): 1, 500: 5])
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    func engine(_ simctl: FakeSimctl, config: Config = Config(), resources: FakeResources = FakeResources()) -> Simlease {
        let clock = self.clock!
        let e = Simlease(store: LeaseStore(directory: dir), sim: simctl, physical: FakePhysical(devices: []),
                         processes: procs, resources: resources, slim: NoSlim(),
                         memory: NoMemory(), clock: { clock.now }, config: config)
        e.environment = ["SIMLEASE_IDLE_SHUTDOWN": "never"]
        return e
    }

    func testBootAndShutdownOnlyUnleasedNonTemplate() throws {
        let simctl = FakeSimctl([sim("T", "template"), sim("X", "excluded"), sim("A", "a"), sim("L", "leased")])
        let e = engine(simctl, config: Config(template: "T", exclude: ["X"]))
        _ = try e.acquire(AcquireRequest(agent: "bob", udid: "L", ttl: 600))

        XCTAssertThrowsError(try e.bootUnleased(udid: "T")) { XCTAssertEqual(($0 as? SimleaseError)?.exitCode, 5) }
        XCTAssertThrowsError(try e.bootUnleased(udid: "X")) { XCTAssertEqual(($0 as? SimleaseError)?.exitCode, 5) }
        XCTAssertThrowsError(try e.bootUnleased(udid: "L")) {
            guard case .alreadyLeased(_, "bob") = $0 as? SimleaseError else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try e.bootUnleased(udid: "nope")) {
            guard case .deviceNotFound = $0 as? SimleaseError else { return XCTFail("\($0)") }
        }
        try e.bootUnleased(udid: "A")
        try e.bootUnleased(udid: "X", allowExcluded: true)
        XCTAssertTrue(simctl.bootCalls.contains("A") && simctl.bootCalls.contains("X"))
        XCTAssertFalse(simctl.bootCalls.contains("T"))
        let leases = try e.list()
        XCTAssertEqual(leases.map(\.agent), ["bob"], "the internal boot hold is gone")

        XCTAssertThrowsError(try e.shutdownUnleased(udid: "L"))
        XCTAssertTrue(simctl.snapshot().first { $0.udid == "L" }!.isBooted, "leased device left alone")
        try e.shutdownUnleased(udid: "A")
        XCTAssertFalse(simctl.snapshot().first { $0.udid == "A" }!.isBooted)
        XCTAssertEqual(e.history.readAll().map(\.agent), ["bob"], "boot/shutdown add no lease events")
    }

    func testBootRespectsBudgetAndQueue() throws {
        let simctl = FakeSimctl([sim("A", "a", state: "Booted"), sim("B", "b")])
        let e = engine(simctl, config: Config(maxBooted: 1))
        XCTAssertThrowsError(try e.bootUnleased(udid: "B")) { XCTAssertEqual(($0 as? SimleaseError)?.exitCode, 4) }
        XCTAssertFalse(simctl.bootCalls.contains("B"))
        // Already booted: nothing to do, no error.
        try e.bootUnleased(udid: "A")
    }

    func testOverviewHealth() throws {
        let simctl = FakeSimctl([sim("A", "a"), sim("B", "b")])
        let e = engine(simctl)
        _ = try e.acquire(AcquireRequest(agent: "x", udid: "A", ttl: 600, pid: 500))
        _ = try e.acquire(AcquireRequest(agent: "y", udid: "B", ttl: 600))
        simctl.removeExternally("B")
        let o = try e.overview(physical: PhysicalListing(devices: [], error: nil))
        let byAgent = Dictionary(uniqueKeysWithValues: o.leases.map { ($0.lease.agent, $0) })
        XCTAssertEqual(byAgent["x"]?.health, .ok)
        XCTAssertEqual(byAgent["x"]?.pidAlive, true)
        XCTAssertEqual(byAgent["y"]?.health, .deviceDeleted)
        XCTAssertNil(byAgent["y"]?.pidAlive)
        XCTAssertTrue(o.devices.contains { $0.udid == "B" && $0.state == DeviceInfo.deletedState })
    }
}

final class TUITests: XCTestCase {
    var dir: URL!
    var clock: FakeClock!
    var procs: FakeProcesses!

    override func setUp() {
        dir = tempDir()
        clock = FakeClock()
        procs = FakeProcesses([getpid(): 1, 500: 5])
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    func make(_ simctl: FakeSimctl, config: Config = Config()) -> (Simlease, TUI) {
        let clock = self.clock!
        let e = Simlease(store: LeaseStore(directory: dir), sim: simctl,
                         physical: FakePhysical(devices: [PhysicalDevice(udid: "P", name: "Phone 一号", model: "iPhone 16",
                                                                         platform: "iOS", osVersion: "27.3",
                                                                         tunnelState: "connected")]),
                         processes: procs, resources: FakeResources(), slim: NoSlim(),
                         memory: NoMemory(), clock: { clock.now }, config: config)
        e.environment = ["SIMLEASE_IDLE_SHUTDOWN": "never"]
        let t = TUI(engine: e, version: "test", colors: false)
        t.synchronous = true
        t.clock = { clock.now }
        return (e, t)
    }

    func text(_ t: TUI, _ w: Int = 140, _ h: Int = 30) -> String {
        let lines = t.frame(width: w, height: h)
        XCTAssertEqual(lines.count, h)
        for l in lines { XCTAssertEqual(displayWidth(l), w, "line width: \(l)") }
        return lines.joined(separator: "\n")
    }

    func testDevicesViewAndForceRelease() throws {
        let simctl = FakeSimctl([sim("A", "alpha"), sim("B", "beta", state: "Booted")])
        let (e, t) = make(simctl)
        _ = try e.acquire(AcquireRequest(agent: "claude", udid: "B", ttl: 3600, pid: 500))
        t.tick()
        var s = text(t)
        XCTAssertTrue(s.contains("[1 Devices]"))
        XCTAssertTrue(s.contains("claude · 1h left"), s)
        XCTAssertTrue(s.contains("Phone 一号"))

        // Select beta (booted first), release -> confirm -> force-released.
        t.handle(.char("/"))
        for c in "beta" { t.handle(.char(c)) }
        t.handle(.enter)
        XCTAssertEqual(t.selectedDevice?.udid, "B")
        t.handle(.char("r"))
        s = text(t)
        XCTAssertTrue(s.contains("Force-release 'claude''s lease on beta?"), s)
        XCTAssertTrue(s.contains("pid 500"))
        t.handle(.char("n"))
        XCTAssertEqual(try e.list().count, 1, "N keeps the lease")
        t.handle(.char("r"))
        t.handle(.char("y"))
        XCTAssertEqual(try e.list().count, 0)
        XCTAssertEqual(e.history.readAll().last?.event, .forceReleased)
        XCTAssertTrue(text(t).contains("force-released beta"))
    }

    func testRenewExtendBootShutdownAndCleanup() throws {
        let simctl = FakeSimctl([sim("A", "alpha"), sim("B", "beta"), sim("T", "template")])
        let (e, t) = make(simctl, config: Config(template: "T"))
        _ = try e.acquire(AcquireRequest(agent: "claude", udid: "B", ttl: 600))
        t.tick()
        t.handle(.char("2"))
        XCTAssertEqual(t.selectedLease?.lease.udid, "B")
        t.handle(.char("e"))
        for c in "3h" { t.handle(.char(c)) }
        t.handle(.enter)
        XCTAssertEqual(try e.list().first?.ttl, 3 * 3600)
        t.handle(.char("+"))
        XCTAssertEqual(try e.list().first?.expiresAt, clock.now.addingTimeInterval(4 * 3600))

        // Boot is refused for leased / template devices, allowed for a free one.
        t.handle(.char("b"))
        XCTAssertTrue(text(t).contains("leased by 'claude'; release it first"))
        t.handle(.char("1"))
        t.handle(.char("/")); for c in "template" { t.handle(.char(c)) }; t.handle(.enter)
        t.handle(.char("b"))
        XCTAssertTrue(text(t).contains("clone template"))
        XCTAssertFalse(simctl.bootCalls.contains("T"))
        t.handle(.escape)
        t.handle(.char("/")); for c in "alpha" { t.handle(.char(c)) }; t.handle(.enter)
        t.handle(.char("b"))
        XCTAssertTrue(simctl.bootCalls.contains("A"))
        t.handle(.char("s"))
        XCTAssertTrue(text(t).contains("Shut down alpha? y/N"))
        t.handle(.char("y"))
        XCTAssertFalse(simctl.snapshot().first { $0.udid == "A" }!.isBooted)

        // Clean up: a lease on a deleted simulator.
        clock.advance(1800)
        simctl.removeExternally("B")
        t.refresh()
        t.handle(.escape)
        t.handle(.char("t")); t.handle(.char("t")); t.handle(.char("t")); t.handle(.char("t"))
        XCTAssertEqual(t.stateFilter, .problem)
        XCTAssertTrue(text(t).contains("claude · device deleted ⚠"))
        t.handle(.char("c"))
        XCTAssertTrue(text(t).contains("Clean up 1 dead lease: 'claude' on beta (device deleted)? y/N"))
        t.handle(.char("y"))
        XCTAssertEqual(try e.list().count, 0)
        t.handle(.char("3"))
        let s = text(t)
        XCTAssertTrue(s.contains("reclaimed"))
        XCTAssertTrue(s.contains("device deleted"))
        XCTAssertTrue(s.contains("top holders (24h): claude"))
    }

    func testNarrowTerminalAndFilters() throws {
        let simctl = FakeSimctl([sim("A", "alpha"), sim("B", "beta")])
        let (e, t) = make(simctl)
        _ = try e.acquire(AcquireRequest(agent: "x", udid: "A", ttl: 600))
        t.tick()
        let narrow = text(t, 60, 14)
        XCTAssertFalse(narrow.contains("UDID"), "UDID column dropped when narrow:\n\(narrow)")
        XCTAssertTrue(text(t, 200, 20).contains("UDID"))
        t.handle(.char("f"))  // sim only
        XCTAssertFalse(text(t).contains("Phone 一号"))
        t.handle(.char("a"))  // agent x
        XCTAssertEqual(t.agentFilter, "x")
        XCTAssertEqual(t.deviceRows.map(\.udid), ["A"])
        t.handle(.escape)
        XCTAssertNil(t.agentFilter)
        t.handle(.char("?"))
        XCTAssertTrue(text(t).contains("simlease tui — keys"))
        t.handle(.char("x"))
        t.handle(.char("q"))
        XCTAssertTrue(t.quit)
    }

    func testActionKeysIgnoredUntilLoaded() throws {
        let simctl = FakeSimctl([sim("A", "alpha", state: "Booted")])
        let (_, t) = make(simctl)
        t.handle(.char("s"))
        t.handle(.char("y"))
        XCTAssertTrue(simctl.snapshot()[0].isBooted, "nothing happens before the first refresh")
        XCTAssertTrue(text(t).contains("still loading"))
        t.tick()
        t.handle(.char("s"))
        XCTAssertTrue(text(t).contains("Shut down alpha? y/N"))
    }

    func testKeyParserAndWidth() {
        let (keys, tail) = KeyParser.parse(Array("\u{1B}[A\u{1B}[6~j\r\u{1B}".utf8), final: false)
        XCTAssertEqual(keys, [.up, .pageDown, .char("j"), .enter])
        XCTAssertEqual(tail, [0x1B], "a lone ESC may start a sequence")
        XCTAssertEqual(KeyParser.parse(tail, final: true).0, [.escape])
        let (k2, t2) = KeyParser.parse([0x61, 0xE4, 0xB8], final: false)
        XCTAssertEqual(k2, [.char("a")])
        XCTAssertEqual(t2, [0xE4, 0xB8], "incomplete UTF-8 waits for the rest")
        XCTAssertEqual(KeyParser.parse(Array("一".utf8), final: false).0, [.char("一")])
        XCTAssertEqual(displayWidth("Phone 一号"), 10)
        XCTAssertEqual(truncate("一二三四", 5), "一二…")
        XCTAssertEqual(displayWidth(fit("一二三四", 5)), 5)
    }
}
