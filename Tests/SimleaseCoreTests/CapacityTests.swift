import XCTest
@testable import SimleaseCore

final class CapacityTests: XCTestCase {
    var dir: URL!
    var simctl: FakeSimctl!
    var procs: FakeProcesses!
    var clock: FakeClock!
    let me = getpid()

    override func setUp() {
        dir = tempDir()
        // The waiting process itself must look alive, or its queue entry is dropped.
        procs = FakeProcesses([getpid(): 1])
        clock = FakeClock()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    /// Engine whose sleeper advances the fake clock (and yields briefly for real).
    func engine(_ devices: [SimDevice]? = nil, config: Config) -> Simlease {
        if let devices { simctl = FakeSimctl(devices) }
        let clock = self.clock!
        let e = Simlease(store: LeaseStore(directory: dir), sim: simctl, physical: FakePhysical(devices: []),
                         processes: procs, resources: FakeResources(), slim: NoSlim(), memory: NoMemory(), clock: { clock.now }, config: config)
        e.pollInterval = 1
        e.sleeper = { s in clock.advance(s); usleep(2000) }
        return e
    }

    func waiters() throws -> [Waiter] {
        try LeaseStore(directory: dir).withLock { $0.waiters }
    }

    // MARK: limit computation

    func testDefaultBudgetFromHardware() {
        let gb: UInt64 = 1 << 30
        let b = Budget.compute(config: Config(), resources: FakeResources(physicalMemoryBytes: 16 * gb, performanceCores: 4))
        XCTAssertEqual(b.memoryGB, 8, accuracy: 0.01)   // 16 − max(8, 4)
        XCTAssertEqual(b.cpu, 2, accuracy: 0.01)        // 4 / 2
        // Several slim simulators fit; only two stock ones.
        XCTAssertTrue(b.fits(used: b.slimCost * 2, count: 2, adding: b.slimCost))
        XCTAssertFalse(b.fits(used: b.fullCost * 2, count: 2, adding: b.fullCost))
        let capped = Budget.compute(config: Config(maxBooted: 3), resources: FakeResources())
        XCTAssertFalse(capped.fits(used: .zero, count: 3, adding: capped.slimCost))
        XCTAssertTrue(capped.explanation.joined().contains("maxBooted=3"))
    }

    func testOldStateFileWithoutWaitersDecodes() throws {
        let json = #"{"version": 1, "leases": [], "clones": ["X"]}"#
        let s = try LeaseStore.decoder.decode(LeaseState.self, from: Data(json.utf8))
        XCTAssertEqual(s.clones, ["X"])
        XCTAssertEqual(s.waiters, [])
    }

    // MARK: counting

    func testUnmanagedBootedSimulatorCountsTowardLimit() throws {
        let e = engine([
            sim("SHOTS", "Screenshots", type: iPhone18ProMax, state: "Booted"),
            sim("A", "free"),
        ], config: Config(exclude: ["Screenshots"], maxBooted: 1))
        XCTAssertThrowsError(try e.acquire(AcquireRequest(agent: "a", model: "iPhone 18 Pro", wait: .noWait))) { err in
            guard case .atCapacity(let msg) = err as? SimleaseError else { return XCTFail("\(err)") }
            XCTAssertEqual((err as? SimleaseError)?.exitCode, 4)
            XCTAssertTrue(msg.contains("max 1"), msg)
            XCTAssertTrue(msg.contains("Screenshots"), msg)
        }
        XCTAssertTrue(simctl.bootCalls.isEmpty)
        XCTAssertEqual(simctl.snapshot().first { $0.udid == "SHOTS" }?.state, "Booted", "never shuts down foreign devices")
        XCTAssertEqual(try waiters(), [], "--no-wait does not queue")
    }

    func testLeasedButNotYetBootedSimulatorCounts() throws {
        // A lease on a shut-down device is about to boot: it takes a slot.
        let e = engine([sim("A", "1"), sim("B", "2")], config: Config(maxBooted: 1))
        try LeaseStore(directory: dir).withLock { s in
            s.leases.append(Lease(udid: "A", kind: .sim, name: "1", agent: "x", pid: nil, pidStartedAt: nil,
                                  startedAt: clock.now, expiresAt: clock.now.addingTimeInterval(600), ttl: 600))
        }
        XCTAssertThrowsError(try e.acquire(AcquireRequest(agent: "b", model: "iPhone 18 Pro", wait: .noWait)))
    }

    // MARK: reuse order

    func testBootedIdleDeviceIsReusedEvenAtLimit() throws {
        let e = engine([sim("A", "cold"), sim("B", "warm", state: "Booted")], config: Config(maxBooted: 1))
        let l = try e.acquire(AcquireRequest(agent: "a", model: "iPhone 18 Pro", wait: .noWait))
        XCTAssertEqual(l.udid, "B")
        XCTAssertTrue(simctl.bootCalls.isEmpty)
    }

    func testBootedCloneIsPreferredOverBootedOther() throws {
        let e = engine([sim("OTHER", "other", state: "Booted"), sim("CLONE", "simlease-x", state: "Booted")],
                       config: Config(maxBooted: 5))
        try LeaseStore(directory: dir).withLock { $0.clones = ["CLONE"] }
        XCTAssertEqual(try e.acquire(AcquireRequest(agent: "a", model: "iPhone 18 Pro")).udid, "CLONE")
        XCTAssertEqual(try e.acquire(AcquireRequest(agent: "b", model: "iPhone 18 Pro")).udid, "OTHER")
    }

    func testIdleCloneOfOtherModelIsShutDownToFreeSlot() throws {
        let e = engine([
            sim("CLONE", "simlease-iPhone 18 Pro-abc", state: "Booted"),
            sim("MAX", "Max", type: iPhone18ProMax),
        ], config: Config(maxBooted: 1))
        try LeaseStore(directory: dir).withLock { $0.clones = ["CLONE"] }
        let l = try e.acquire(AcquireRequest(agent: "a", model: "iPhone 18 Pro Max", wait: .noWait))
        XCTAssertEqual(l.udid, "MAX")
        XCTAssertEqual(simctl.snapshot().first { $0.udid == "CLONE" }?.state, "Shutdown")
        XCTAssertEqual(simctl.bootCalls, ["MAX"])
    }

    func testIdleNonCloneIsNeverShutDown() throws {
        let e = engine([
            sim("MINE", "simlease-looks-like-ours", state: "Booted"),  // prefix only, not registered
            sim("MAX", "Max", type: iPhone18ProMax),
        ], config: Config(maxBooted: 1))
        XCTAssertThrowsError(try e.acquire(AcquireRequest(agent: "a", model: "iPhone 18 Pro Max", wait: .noWait)))
        XCTAssertEqual(simctl.snapshot().first { $0.udid == "MINE" }?.state, "Booted")
    }

    // MARK: waiting

    func testWaitTimesOutWithExitCode4AndLeavesQueue() throws {
        let e = engine([sim("A", "1", state: "Booted"), sim("B", "2")], config: Config(maxBooted: 1))
        _ = try e.acquire(AcquireRequest(agent: "holder", udid: "A"))
        var reports: [(CapacitySnapshot, TimeInterval)] = []
        e.reportInterval = 5
        e.onWait = { reports.append(($0, $1)) }
        let start = clock.now
        XCTAssertThrowsError(try e.acquire(AcquireRequest(agent: "w", model: "iPhone 18 Pro", wait: .wait(timeout: 12)))) { err in
            guard case .capacityTimeout(let msg) = err as? SimleaseError else { return XCTFail("\(err)") }
            XCTAssertEqual((err as? SimleaseError)?.exitCode, 4)
            XCTAssertTrue(msg.contains("leased by 'holder'"), msg)
        }
        XCTAssertGreaterThanOrEqual(clock.now.timeIntervalSince(start), 12)
        XCTAssertEqual(reports.count, 3, "reports at 0s, 5s, 10s")
        XCTAssertEqual(reports.first?.0.booted.count, 1)
        XCTAssertEqual(reports.first?.0.maxBooted, 1)
        XCTAssertEqual(try waiters(), [], "queue entry removed after giving up")
        XCTAssertTrue(simctl.bootCalls.isEmpty)
    }

    func testWaiterGetsDeviceAfterRelease() throws {
        let e = engine([sim("A", "simlease-1"), sim("B", "simlease-2")], config: Config(maxBooted: 1))
        // Clones stay warm after release (a non-clone would be shut back down).
        try LeaseStore(directory: dir).withLock { $0.clones = ["A", "B"] }
        let holder = try e.acquire(AcquireRequest(agent: "holder", model: "iPhone 18 Pro"))
        let waiterEngine = engine(config: Config(maxBooted: 1))
        let got = expectation(description: "waiter acquired")
        var result: Result<Lease, Error>?
        Thread {
            result = Result { try waiterEngine.acquire(AcquireRequest(agent: "waiter", model: "iPhone 18 Pro")) }
            got.fulfill()
        }.start()

        // Wait (in real time) until the waiter is queued, then free the slot.
        let deadline = Date().addingTimeInterval(10)
        while try waiters().isEmpty, Date() < deadline { usleep(5000) }
        XCTAssertEqual(try waiters().map(\.agent), ["waiter"])
        try e.release(udid: holder.udid)

        wait(for: [got], timeout: 10)
        let lease = try XCTUnwrap(result).get()
        XCTAssertEqual(lease.udid, holder.udid, "reuses the released, still-booted device instead of booting another")
        XCTAssertEqual(simctl.bootCalls, [holder.udid])
        XCTAssertEqual(try waiters(), [])
    }

    func testQueueIsFirstComeFirstServed() throws {
        let e = engine([sim("A", "warm", state: "Booted")], config: Config(maxBooted: 1))
        // Someone has been waiting already.
        try LeaseStore(directory: dir).withLock { s in
            s.waiters.append(Waiter(id: "early", agent: "early", pid: me, pidStartedAt: 1,
                                    since: clock.now, lastSeen: clock.now))
        }
        // A newcomer may not jump the queue, even for an idle booted device.
        XCTAssertThrowsError(try e.acquire(AcquireRequest(agent: "late", model: "iPhone 18 Pro", wait: .noWait))) { err in
            guard case .atCapacity(let msg) = err as? SimleaseError else { return XCTFail("\(err)") }
            XCTAssertTrue(msg.contains("1 waiting ahead"), msg)
        }
        // Once the early waiter is gone (its process died), the newcomer gets it.
        procs.set(me, nil)
        let other = engine(config: Config(maxBooted: 1))
        other.selfPID = 77
        procs.set(77, 5)
        XCTAssertEqual(try other.acquire(AcquireRequest(agent: "late", model: "iPhone 18 Pro", wait: .noWait)).udid, "A")
    }

    func testStaleWaiterIsDropped() throws {
        let e = engine([sim("A", "warm", state: "Booted")], config: Config(maxBooted: 1))
        try LeaseStore(directory: dir).withLock { s in
            s.waiters.append(Waiter(id: "ghost", agent: "ghost", pid: me, pidStartedAt: 1,
                                    since: clock.now, lastSeen: clock.now))
        }
        clock.advance(e.staleWaiterAfter + 1)
        XCTAssertEqual(try e.acquire(AcquireRequest(agent: "a", model: "iPhone 18 Pro", wait: .noWait)).udid, "A")
    }

    func testGCShutsDownIdleClonesOnlyWhenSomeoneWaits() throws {
        let e = engine([
            sim("CLONE", "simlease-x", state: "Booted"),
            sim("FOREIGN", "Screenshots", state: "Booted"),
        ], config: Config(maxBooted: 2))
        try LeaseStore(directory: dir).withLock { $0.clones = ["CLONE"] }
        XCTAssertTrue(try e.gc().shutDownClones.isEmpty, "nobody waiting: keep warm clones")
        try LeaseStore(directory: dir).withLock { s in
            s.waiters.append(Waiter(id: "w", agent: "w", pid: me, pidStartedAt: 1, since: clock.now, lastSeen: clock.now))
        }
        XCTAssertEqual(try e.gc().shutDownClones.map(\.0), ["CLONE"])
        XCTAssertEqual(simctl.snapshot().first { $0.udid == "FOREIGN" }?.state, "Booted")
        XCTAssertEqual(try LeaseStore(directory: dir).withLock { $0.clones }, ["CLONE"], "shut down, not deleted")
    }

    func testStatusReportsLimitAndBootedDevices() throws {
        let e = engine([sim("A", "1", state: "Booted"), sim("B", "2")], config: Config(maxBooted: 3))
        _ = try e.acquire(AcquireRequest(agent: "claude", udid: "B"))
        let s = try e.status()
        XCTAssertEqual(s.capacity.maxBooted, 3)
        XCTAssertEqual(Set(s.capacity.booted.map(\.udid)), ["A", "B"])
        XCTAssertEqual(s.capacity.booted.first { $0.udid == "B" }?.leasedBy, "claude")
        XCTAssertNil(s.capacity.booted.first { $0.udid == "A" }?.leasedBy)
    }
}
