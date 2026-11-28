import XCTest
@testable import SimleaseCore

final class IdleShutdownTests: XCTestCase {
    var dir: URL!
    var simctl: FakeSimctl!
    var procs: FakeProcesses!
    var clock: FakeClock!
    let me = getpid()

    override func setUp() {
        dir = tempDir()
        procs = FakeProcesses([getpid(): 1])
        clock = FakeClock()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    func engine(_ devices: [SimDevice], config: Config = Config(), clones: [String] = ["C"]) throws -> Simlease {
        simctl = FakeSimctl(devices)
        let clock = self.clock!
        let e = Simlease(store: LeaseStore(directory: dir), sim: simctl, physical: FakePhysical(devices: []),
                         processes: procs, resources: FakeResources(), slim: NoSlim(), memory: NoMemory(),
                         clock: { clock.now }, config: config)
        e.environment = [:]
        e.sleeper = { clock.advance($0) }
        try LeaseStore(directory: dir).withLock { $0.clones = clones }
        return e
    }

    func booted(_ udid: String) -> Bool { simctl.snapshot().first { $0.udid == udid }!.isBooted }
    func state() throws -> LeaseState { try LeaseStore(directory: dir).withLock { $0 } }

    // MARK: config

    func testIdleShutdownConfigParsing() throws {
        func decode(_ json: String) throws -> TimeInterval? {
            try JSONDecoder().decode(Config.self, from: Data(json.utf8)).idleShutdownInterval(environment: [:])
        }
        XCTAssertEqual(try decode("{}"), 180, "default 3 minutes")
        XCTAssertEqual(try decode(#"{"idleShutdown":"90s"}"#), 90)
        XCTAssertEqual(try decode(#"{"idleShutdown":"10m"}"#), 600)
        XCTAssertEqual(try decode(#"{"idleShutdown":45}"#), 45)
        XCTAssertNil(try decode(#"{"idleShutdown":null}"#))
        XCTAssertNil(try decode(#"{"idleShutdown":"never"}"#))
        XCTAssertNil(try decode(#"{"idleShutdown":"0"}"#))
        XCTAssertNil(try decode(#"{"idleShutdown":0}"#))
        XCTAssertThrowsError(try decode(#"{"idleShutdown":"soon"}"#))
        // Environment overrides config.
        let c = Config(idleShutdown: "never")
        XCTAssertEqual(try c.idleShutdownInterval(environment: ["SIMLEASE_IDLE_SHUTDOWN": "2m"]), 120)
        XCTAssertNil(try Config().idleShutdownInterval(environment: ["SIMLEASE_IDLE_SHUTDOWN": "never"]))
    }

    // MARK: shutdown after release

    func testReleasedCloneShutsDownAfterTimeout() throws {
        let e = try engine([sim("C", "simlease-c")])
        let l = try e.acquire(AcquireRequest(agent: "a", model: "iPhone 18 Pro"))
        XCTAssertEqual(l.udid, "C")
        try e.release(udid: "C")
        XCTAssertTrue(booted("C"), "stays warm right after release")
        XCTAssertEqual(try state().idleSince["C"], clock.now)

        clock.advance(179)
        _ = try e.list()
        XCTAssertTrue(booted("C"))
        let shutdownAt = try e.status().capacity.booted.first { $0.udid == "C" }?.shutdownAt
        XCTAssertEqual(shutdownAt?.timeIntervalSince(clock.now) ?? -1, 1, accuracy: 1e-6)

        clock.advance(1)
        _ = try e.list()
        XCTAssertFalse(booted("C"))
        XCTAssertNil(try state().idleSince["C"])
    }

    func testCustomTimeoutAndNever() throws {
        var e = try engine([sim("C", "simlease-c", state: "Booted")], config: Config(idleShutdown: "10m"))
        _ = try e.list()
        clock.advance(300)
        _ = try e.list()
        XCTAssertTrue(booted("C"))
        clock.advance(300)
        _ = try e.list()
        XCTAssertFalse(booted("C"))

        dir = tempDir()
        e = try engine([sim("C", "simlease-c", state: "Booted")], config: Config(idleShutdown: "never"))
        _ = try e.list()
        clock.advance(86400)
        _ = try e.list()
        XCTAssertTrue(booted("C"))
        XCTAssertTrue(try state().idleSince.isEmpty)
        XCTAssertNil(try e.status().capacity.booted[0].shutdownAt)
        XCTAssertFalse(try e.needsIdleReaper())
    }

    func testReleaseWithShutdownClearsIdleClock() throws {
        let e = try engine([sim("C", "simlease-c")])
        _ = try e.acquire(AcquireRequest(agent: "a", model: "iPhone 18 Pro"))
        try e.release(udid: "C", shutdown: true)
        XCTAssertFalse(booted("C"))
        XCTAssertNil(try state().idleSince["C"])
    }

    func testReleasingBeforeTimeoutResetsClock() throws {
        let e = try engine([sim("C", "simlease-c")])
        _ = try e.acquire(AcquireRequest(agent: "a", model: "iPhone 18 Pro"))
        try e.release(udid: "C")
        clock.advance(170)
        // Reused just before the deadline: the clock stops while leased …
        _ = try e.acquire(AcquireRequest(agent: "b", model: "iPhone 18 Pro"))
        XCTAssertNil(try state().idleSince["C"])
        clock.advance(600)
        _ = try e.list()
        XCTAssertTrue(booted("C"), "never shut down while leased")
        // … and starts from zero after the next release.
        try e.release(udid: "C")
        clock.advance(170)
        _ = try e.list()
        XCTAssertTrue(booted("C"))
        clock.advance(10)
        _ = try e.list()
        XCTAssertFalse(booted("C"))
    }

    func testExpiredAndDeadOwnerLeasesStartTheIdleClock() throws {
        let e = try engine([sim("C", "simlease-c"), sim("D", "simlease-d")], clones: ["C", "D"])
        _ = try e.acquire(AcquireRequest(agent: "ttl", udid: "C", ttl: 60))
        procs.set(4242, 7)
        _ = try e.acquire(AcquireRequest(agent: "pid", udid: "D", pid: 4242))
        clock.advance(61)
        procs.set(4242, nil)
        _ = try e.list()
        XCTAssertEqual(try e.list(), [])
        XCTAssertEqual(Set(try state().idleSince.keys), ["C", "D"])
        clock.advance(180)
        _ = try e.list()
        XCTAssertFalse(booted("C"))
        XCTAssertFalse(booted("D"))
    }

    func testOnlySimleaseClonesAreShutDown() throws {
        let e = try engine([
            sim("C", "simlease-c", state: "Booted"),
            sim("T", "Tpl", state: "Booted"),
            sim("X", "Screenshots", state: "Booted"),
            sim("U", "user sim", state: "Booted"),
            sim("R", "renamed clone", state: "Booted"),  // registered, but without our prefix
        ], config: Config(template: "T", exclude: ["Screenshots"]), clones: ["C", "R"])
        _ = try e.list()
        clock.advance(3600)
        _ = try e.list()
        XCTAssertFalse(booted("C"))
        for u in ["T", "X", "U", "R"] { XCTAssertTrue(booted(u), u) }
    }

    func testGCReportsIdleShutdowns() throws {
        let e = try engine([sim("C", "simlease-c", state: "Booted")])
        _ = try e.list()
        clock.advance(200)
        let r = try e.gc(slim: false)
        XCTAssertEqual(r.idleShutDown.map(\.0), ["C"])
    }

    // MARK: background reaper

    func testReaperShutsDownAtDeadlineAndExits() throws {
        let e = try engine([sim("C", "simlease-c")])
        e.selfPID = me
        _ = try e.acquire(AcquireRequest(agent: "a", model: "iPhone 18 Pro"))
        try e.release(udid: "C")
        XCTAssertTrue(try e.needsIdleReaper())
        e.registerIdleReaper(pid: me)  // as the spawning command does; the reaper recognises itself
        XCTAssertFalse(try e.needsIdleReaper())
        let start = clock.now
        try e.runIdleReaper()  // sleeps on the fake clock
        XCTAssertFalse(booted("C"))
        XCTAssertLessThan(clock.now.timeIntervalSince(start), 185, "woke near the deadline")
        XCTAssertNil(try state().idleReaper, "unregistered on exit")
        XCTAssertFalse(try e.needsIdleReaper(), "nothing left to watch")
    }

    func testReaperNoticesDeadOwnerOfLeasedClone() throws {
        let e = try engine([sim("C", "simlease-c")])
        procs.set(4242, 7)
        _ = try e.acquire(AcquireRequest(agent: "a", model: "iPhone 18 Pro", pid: 4242))
        XCTAssertTrue(try e.needsIdleReaper(), "watches leased clones too")
        var sleeps = 0
        e.sleeper = { [clock, procs] t in
            sleeps += 1
            if sleeps == 2 { procs!.set(4242, nil) }  // owner killed without releasing
            clock!.advance(t)
        }
        try e.runIdleReaper()
        XCTAssertFalse(booted("C"))
    }

    func testReaperDefersToALiveReaper() throws {
        let e = try engine([sim("C", "simlease-c", state: "Booted")])
        procs.set(777, 3)
        try LeaseStore(directory: dir).withLock { $0.idleReaper = ProcessRef(pid: 777, pidStartedAt: 3) }
        XCTAssertFalse(try e.needsIdleReaper())
        var slept = false
        e.sleeper = { _ in slept = true }
        try e.runIdleReaper()
        XCTAssertFalse(slept, "second reaper exits immediately")
        XCTAssertEqual(try state().idleReaper?.pid, 777)
        // registerIdleReaper keeps an existing live reaper.
        e.registerIdleReaper(pid: 999)
        XCTAssertEqual(try state().idleReaper?.pid, 777)
        // A dead reaper is forgotten and replaced.
        procs.set(777, nil)
        XCTAssertTrue(try e.needsIdleReaper())
    }
}
