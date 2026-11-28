import XCTest
@testable import SimleaseCore

final class SlimAndProtectionTests: XCTestCase {
    var dir: URL!
    var simctl: FakeSimctl!
    var slim: FakeSlim!
    var procs: FakeProcesses!
    var clock: FakeClock!
    var warnings: [String] = []
    let gb: UInt64 = 1 << 30

    override func setUp() {
        dir = tempDir()
        procs = FakeProcesses([getpid(): 1])
        clock = FakeClock()
        warnings = []
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    /// 16 GB / 4 performance cores: budget 8 GB, 2 cpu → 5 slim or 2 full simulators.
    func engine(_ devices: [SimDevice], slimmed: Set<String> = [], config: Config = Config(),
                resources: FakeResources? = nil) -> Simlease {
        simctl = FakeSimctl(devices)
        slim = FakeSlim(simctl: simctl, slim: slimmed)
        let clock = self.clock!
        let e = Simlease(store: LeaseStore(directory: dir), sim: simctl, physical: FakePhysical(devices: []),
                         processes: procs,
                         resources: resources ?? FakeResources(physicalMemoryBytes: 16 * gb, performanceCores: 4),
                         slim: slim, memory: NoMemory(), clock: { clock.now }, config: config)
        e.onWarning = { [weak self] in self?.warnings.append($0) }
        return e
    }

    func state() throws -> LeaseState { try LeaseStore(directory: dir).withLock { $0 } }

    // MARK: cost budget

    func testSlimSimulatorsCostLessThanStockOnes() throws {
        // Two stock simulators already fill the CPU budget (2 × 1.0).
        var e = engine([sim("S1", "a", state: "Booted"), sim("S2", "b", state: "Booted"), sim("NEW", "c")])
        XCTAssertThrowsError(try e.acquire(AcquireRequest(agent: "x", udid: "NEW", wait: .noWait))) { err in
            guard case .atCapacity = err as? SimleaseError else { return XCTFail("\(err)") }
        }
        // The same two, slimmed (2 × 0.4), leave room for more (fresh state, no cached slim scan).
        dir = tempDir()
        e = engine([sim("S1", "a", state: "Booted"), sim("S2", "b", state: "Booted"), sim("NEW", "c")],
                   slimmed: ["S1", "S2"])
        XCTAssertEqual(try e.acquire(AcquireRequest(agent: "x", udid: "NEW", wait: .noWait)).udid, "NEW")
    }

    func testDefaultBudgetFitsMoreThanTwoSlimSimulatorsOn16GB() throws {
        let e = engine([sim("T", "Tpl")], config: Config(template: "T"))
        var got: [String] = []
        for i in 0..<4 {
            got.append(try e.acquire(AcquireRequest(agent: "a\(i)", wait: .noWait)).udid)
        }
        XCTAssertEqual(Set(got).count, 4)
        XCTAssertEqual(slim.calls.count, 4, "every clone is slimmed")
        XCTAssertTrue(try state().slim.filter { $0.value }.count >= 4)
    }

    func testUnknownSlimStateCountsAsFull() throws {
        let e = engine([sim("S1", "a", state: "Booted"), sim("S2", "b", state: "Booted"), sim("NEW", "c")])
        let snap = try e.status().capacity
        XCTAssertEqual(snap.used.cpu, 2.0, accuracy: 1e-9)
        XCTAssertEqual(snap.booted.map(\.slim), [false, false])
    }

    // MARK: slimming clones

    func testNewCloneIsSlimmedBeforeHandOut() throws {
        let e = engine([sim("T", "Tpl")], slimmed: ["T"], config: Config(template: "T"))
        let l = try e.acquire(AcquireRequest(agent: "a"))
        XCTAssertEqual(slim.calls, [l.udid])
        XCTAssertEqual(try state().slim[l.udid], true)
        XCTAssertTrue(simctl.snapshot().first { $0.udid == l.udid }!.isBooted)
    }

    func testSlimClonesFalseSkipsSlimming() throws {
        let e = engine([sim("T", "Tpl")], config: Config(template: "T", slimClones: false))
        _ = try e.acquire(AcquireRequest(agent: "a"))
        XCTAssertEqual(slim.calls, [])
    }

    func testSlimFailureFallsBackToStockWithWarning() throws {
        let e = engine([sim("T", "Tpl")], config: Config(template: "T"))
        slim.failing = true
        let l = try e.acquire(AcquireRequest(agent: "a"))
        XCTAssertTrue(simctl.snapshot().first { $0.udid == l.udid }!.isBooted)
        XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(warnings[0].contains("simslim"))
    }

    func testSlimDevicePreferredAmongEqualCandidates() throws {
        let e = engine([sim("STOCK", "a", state: "Booted"), sim("SLIM", "b", state: "Booted")], slimmed: ["SLIM"])
        XCTAssertEqual(try e.acquire(AcquireRequest(agent: "x", model: "iPhone 18 Pro")).udid, "SLIM")
    }

    func testStockCloneIsSlimmedWhenBootedFromShutdown() throws {
        let e = engine([sim("C", "simlease-c")])
        try LeaseStore(directory: dir).withLock { s in s.clones = ["C"]; s.slim["C"] = false }
        _ = try e.acquire(AcquireRequest(agent: "x", model: "iPhone 18 Pro"))
        XCTAssertEqual(slim.calls, ["C"])
    }

    func testForeignDeviceIsNeverSlimmed() throws {
        let e = engine([sim("U", "user sim")])
        _ = try e.acquire(AcquireRequest(agent: "x", model: "iPhone 18 Pro"))
        XCTAssertEqual(slim.calls, [])
    }

    func testGCSlimsOnlyIdleStockClones() throws {
        let e = engine([
            sim("IDLE", "simlease-idle", state: "Booted"),
            sim("BUSY", "simlease-busy", state: "Booted"),
            sim("FOREIGN", "user", state: "Booted"),
        ])
        try LeaseStore(directory: dir).withLock { $0.clones = ["IDLE", "BUSY"] }
        _ = try e.acquire(AcquireRequest(agent: "x", udid: "BUSY"))
        let r = try e.gc()
        XCTAssertEqual(r.slimmedClones.map(\.0), ["IDLE"])
        XCTAssertEqual(slim.calls, ["IDLE"])
        XCTAssertEqual(try state().slim["IDLE"], true)
        XCTAssertFalse(try state().leases.contains { $0.agent == "simlease-gc" }, "temporary gc lease removed")
        XCTAssertEqual(try e.gc(slim: false).slimmedClones.count, 0)
    }

    func testSlimStateIsCachedBetweenCalls() throws {
        let e = engine([sim("A", "a", state: "Booted")], slimmed: ["A"])
        _ = try e.list()
        _ = try e.acquire(AcquireRequest(agent: "x", model: "iPhone 18 Pro"))
        let afterFirst = slim.listCalls
        _ = try e.release(udid: "A")
        _ = try e.acquire(AcquireRequest(agent: "y", model: "iPhone 18 Pro"))
        XCTAssertEqual(slim.listCalls, afterFirst, "no rescan while the cache is fresh")
        clock.advance(e.slimRescanAfter + 1)
        _ = try e.status()
        XCTAssertEqual(slim.listCalls, afterFirst + 1)
    }

    // MARK: --udid protection

    func testUDIDOfTemplateOrExcludedIsRefused() throws {
        let e = engine([sim("T", "Tpl"), sim("X", "Screenshots", state: "Booted")],
                       config: Config(template: "T", exclude: ["Screenshots"]))
        for udid in ["T", "X"] {
            XCTAssertThrowsError(try e.acquire(AcquireRequest(agent: "a", udid: udid, wait: .noWait))) { err in
                guard case .protectedDevice(let m) = err as? SimleaseError else { return XCTFail("\(err)") }
                XCTAssertEqual((err as? SimleaseError)?.exitCode, 5)
                XCTAssertTrue(m.contains("--force"), m)
            }
        }
        XCTAssertTrue(simctl.bootCalls.isEmpty)
        XCTAssertEqual(try e.list(), [])
    }

    func testForcedTemplateNeverEvictsClonesAndIsShutDownOnRelease() throws {
        // Budget full of idle slim clones; forcing the template must not shut them down.
        let clones = (0..<5).map { sim("C\($0)", "simlease-\($0)", state: "Booted") }
        let e = engine([sim("T", "Tpl")] + clones, slimmed: Set(clones.map(\.udid)), config: Config(template: "T"))
        try LeaseStore(directory: dir).withLock { $0.clones = clones.map(\.udid) }
        XCTAssertThrowsError(try e.acquire(AcquireRequest(agent: "a", udid: "T", wait: .noWait, force: true))) { err in
            guard case .atCapacity = err as? SimleaseError else { return XCTFail("\(err)") }
        }
        XCTAssertTrue(simctl.snapshot().filter { $0.name.hasPrefix("simlease-") }.allSatisfy(\.isBooted))

        // With room, --force works, and release puts the template back to shut down.
        let e2 = engine([sim("T", "Tpl")], config: Config(template: "T"))
        let l = try e2.acquire(AcquireRequest(agent: "a", udid: "T", force: true))
        XCTAssertEqual(l.restoreShutdown, true)
        XCTAssertTrue(simctl.snapshot()[0].isBooted)
        XCTAssertEqual(slim.calls, [], "the template is never slimmed")
        try e2.release(udid: "T")
        XCTAssertFalse(simctl.snapshot()[0].isBooted)
    }

    func testAlreadyBootedForcedDeviceStaysBootedOnRelease() throws {
        let e = engine([sim("X", "Screenshots", state: "Booted")], config: Config(exclude: ["Screenshots"]))
        _ = try e.acquire(AcquireRequest(agent: "a", udid: "X", force: true))
        try e.release(udid: "X")
        XCTAssertTrue(simctl.snapshot()[0].isBooted, "was booted before the lease")
    }

    func testNonCloneBootedForLeaseIsShutDownButClonesStayWarm() throws {
        let e = engine([sim("U", "user sim"), sim("C", "simlease-c")])
        try LeaseStore(directory: dir).withLock { s in s.clones = ["C"]; s.slim["C"] = true }
        let a = try e.acquire(AcquireRequest(agent: "a", model: "iPhone 18 Pro"))
        let b = try e.acquire(AcquireRequest(agent: "b", model: "iPhone 18 Pro"))
        XCTAssertEqual([a.udid, b.udid], ["C", "U"])
        try e.release(agent: "a")
        try e.release(agent: "b")
        let byID = Dictionary(uniqueKeysWithValues: simctl.snapshot().map { ($0.udid, $0) })
        XCTAssertTrue(byID["C"]!.isBooted, "warm clone kept")
        XCTAssertFalse(byID["U"]!.isBooted, "user simulator restored to shut down")
    }

    func testExpiredLeaseAlsoRestoresShutdown() throws {
        let e = engine([sim("U", "user sim")])
        _ = try e.acquire(AcquireRequest(agent: "a", model: "iPhone 18 Pro", ttl: 10))
        clock.advance(11)
        _ = try e.list()
        XCTAssertFalse(simctl.snapshot()[0].isBooted)
    }

    // MARK: parsing

    func testParseSimslimAndProcessTree() throws {
        let json = #"[{"udid":"A","state":"Booted","managedDisabled":173,"managedTotal":173},"#
            + #"{"udid":"B","state":"Booted","managedDisabled":0,"managedTotal":173},{"udid":"C","state":"Shutdown","managedTotal":173}]"#
        let infos = try SimslimClient.parse(Data(json.utf8))
        XCTAssertEqual(infos.map(\.isSlim), [true, false, nil])

        let udid = "0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0"
        let ps = """
          100     1  1000 launchd_sim /Users/x/Library/Developer/CoreSimulator/Devices/\(udid)/data/var/run/launchd_bootstrap.plist
          101   100  2000 /some/daemon
          102   101   500 /some/child
          200     1  9999 /unrelated
        """
        XCTAssertEqual(ProcessTreeProbe.parse(ps), [udid: 3500 * 1024])
    }
}
