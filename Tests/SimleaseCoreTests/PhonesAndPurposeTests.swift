import XCTest
@testable import SimleaseCore

/// --purpose, --count, --tag, --require-unlocked and release --cooldown.
final class PhonesAndPurposeTests: XCTestCase {
    var dir: URL!
    var clock: FakeClock!

    override func setUp() {
        dir = tempDir()
        clock = FakeClock()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    let phones = [
        PhysicalDevice(udid: "P16", name: "16 Pro Max", model: "iPhone 16 Pro Max", platform: "iOS",
                       osVersion: "27.3", tunnelState: "connected"),
        PhysicalDevice(udid: "P13", name: "13 Pro", model: "iPhone 13 Pro", platform: "iOS",
                       osVersion: "27.3", tunnelState: "disconnected"),
    ]

    func engine(sims: [SimDevice] = [], locked: Set<String> = [], config: Config = Config()) -> Simlease {
        let clock = self.clock!
        let e = Simlease(store: LeaseStore(directory: dir), sim: FakeSimctl(sims),
                         physical: FakePhysical(devices: phones, locked: locked),
                         processes: FakeProcesses([getpid(): 1]), resources: FakeResources(), slim: NoSlim(),
                         memory: NoMemory(), clock: { clock.now }, config: config)
        e.environment = [:]
        e.sleeper = { clock.advance($0) }
        return e
    }

    func phone(_ udid: String? = nil, tag: String? = nil, unlocked: Bool = false,
               wait: WaitPolicy = .noWait, purpose: String? = nil) -> AcquireRequest {
        AcquireRequest(agent: "eval", kind: .device, udid: udid, wait: wait, purpose: purpose, tag: tag,
                       requireUnlocked: unlocked)
    }

    func testPurposeIsStoredListedAndInHistory() throws {
        let e = engine()
        let l = try e.acquire(phone("P16", purpose: "eval smoke run-1"))
        XCTAssertEqual(l.purpose, "eval smoke run-1")
        XCTAssertEqual(try e.list().first?.purpose, "eval smoke run-1")
        let row = try e.devices(DevicesQuery()).devices.first { $0.udid == "P16" }
        XCTAssertEqual(row?.leasePurpose, "eval smoke run-1")
        try e.release(udid: "P16")
        let events = e.history.query()
        XCTAssertEqual(events.map(\.purpose), ["eval smoke run-1", "eval smoke run-1"])
    }

    func testCountLeasesAllOrNone() throws {
        let e = engine()
        let two = try e.acquire(phone(), count: 2)
        XCTAssertEqual(Set(two.map(\.udid)), ["P16", "P13"])
        for l in two { try e.release(udid: l.udid) }

        _ = try e.acquire(phone("P13"))
        XCTAssertThrowsError(try e.acquire(phone(), count: 2)) { error in
            XCTAssertEqual((error as? SimleaseError)?.exitCode, 3)
        }
        // The one that was free is not left leased.
        XCTAssertEqual(try e.list().map(\.udid), ["P13"])
        XCTAssertEqual(e.history.query().first?.detail, "rolled back: --count 2 not met")
        XCTAssertThrowsError(try e.acquire(phone("P16"), count: 2))
    }

    func testTagPicksPhonesAndSimulators() throws {
        let config = Config(tags: ["P13": ["long-eval"], "13 Pro": ["thermal"], "S2": ["keyboard"]])
        let e = engine(sims: [sim("S1", "plain"), sim("S2", "keyboard sim")], config: config)
        XCTAssertEqual(try e.acquire(phone(tag: "long-eval")).udid, "P13")
        XCTAssertThrowsError(try e.acquire(phone(tag: "long-eval"))) { error in
            XCTAssertEqual((error as? SimleaseError)?.exitCode, 3)
        }
        XCTAssertEqual(try e.acquire(AcquireRequest(agent: "t", model: "iPhone 18 Pro", tag: "KEYBOARD")).udid, "S2")
        // Tagged requests never clone.
        XCTAssertThrowsError(try e.acquire(AcquireRequest(agent: "t", model: "iPhone 18 Pro", tag: "keyboard")))
        let row = try e.devices(DevicesQuery()).devices.first { $0.udid == "P13" }
        XCTAssertEqual(row?.tags, ["long-eval", "thermal"])
    }

    func testRequireUnlockedSkipsLockedPhones() throws {
        let e = engine(locked: ["P16"])
        XCTAssertEqual(try e.acquire(phone(unlocked: true)).udid, "P13")
        XCTAssertThrowsError(try e.acquire(phone(unlocked: true))) { error in
            XCTAssertEqual((error as? SimleaseError)?.exitCode, 6)
            XCTAssertTrue("\(error)".contains("locked: 16 Pro Max"), "\(error)")
        }
        XCTAssertThrowsError(try e.acquire(phone("P16", unlocked: true))) { error in
            XCTAssertEqual((error as? SimleaseError)?.exitCode, 6)
        }
        XCTAssertEqual(try e.list().map(\.udid), ["P13"])
        // Without the flag a locked phone is still handed out.
        XCTAssertEqual(try e.acquire(phone("P16")).udid, "P16")
    }

    func testCooldownRestsThePhone() throws {
        let e = engine()
        _ = try e.acquire(phone("P13"))
        try e.release(udid: "P13", cooldown: 600)
        // Picked automatically: the resting phone is skipped.
        XCTAssertEqual(try e.acquire(phone()).udid, "P16")
        XCTAssertThrowsError(try e.acquire(phone())) { error in
            XCTAssertTrue("\(error)".contains("cooling down: 13 Pro"), "\(error)")
        }
        // Named, without waiting: exit 3.
        XCTAssertThrowsError(try e.acquire(phone("P13"))) { error in
            XCTAssertEqual((error as? SimleaseError)?.exitCode, 3)
        }
        let row = try e.devices(DevicesQuery()).devices.first { $0.udid == "P13" }
        XCTAssertNotNil(row?.cooldownUntil)
        // Named, with a long enough wait: waits out the rest.
        let start = clock.now
        let l = try e.acquire(phone("P13", wait: .wait(timeout: 3600)))
        XCTAssertEqual(l.udid, "P13")
        XCTAssertGreaterThanOrEqual(clock.now.timeIntervalSince(start), 599)
        // A short wait gives up.
        try e.release(udid: "P13", cooldown: 600)
        XCTAssertThrowsError(try e.acquire(phone("P13", wait: .wait(timeout: 60))))
    }

    func testCooldownSurvivesInStateAndExpires() throws {
        let e = engine()
        _ = try e.acquire(phone("P13"))
        try e.release(udid: "P13", cooldown: 60)
        XCTAssertNotNil(try LeaseStore(directory: dir).withLock { $0.cooldownUntil["P13"] })
        clock.advance(61)
        XCTAssertEqual(try e.acquire(phone("P13")).udid, "P13")
        XCTAssertNil(try LeaseStore(directory: dir).withLock { $0.cooldownUntil["P13"] })
    }

    func testParseLockState() {
        let locked = Data(#"{"result":{"passcodeRequired":true,"unlockedSinceBoot":true}}"#.utf8)
        let open = Data(#"{"result":{"passcodeRequired":false,"unlockedSinceBoot":true}}"#.utf8)
        XCTAssertEqual(DevicectlClient.parseLockState(locked), true)
        XCTAssertEqual(DevicectlClient.parseLockState(open), false)
        XCTAssertNil(DevicectlClient.parseLockState(Data("{}".utf8)))
    }
}

final class MissingTemplateTests: XCTestCase {
    func testMissingTemplateStillHandsOutFreeSimulators() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let e = Simlease(store: LeaseStore(directory: dir), sim: FakeSimctl([sim("A", "iPhone 18 Pro")]),
                         physical: FakePhysical(devices: []), processes: FakeProcesses([getpid(): 1]),
                         resources: FakeResources(), slim: NoSlim(), memory: NoMemory(),
                         config: Config(template: "GONE"))
        e.environment = [:]
        XCTAssertEqual(try e.acquire(AcquireRequest(agent: "t", wait: .noWait)).udid, "A")
        // Only when it would have to clone does the missing template matter.
        XCTAssertThrowsError(try e.acquire(AcquireRequest(agent: "t", wait: .noWait))) { error in
            XCTAssertEqual(error as? SimleaseError, .templateNotFound("GONE"))
        }
    }
}
