import XCTest
@testable import SimleaseCore

final class SimleaseTests: XCTestCase {
    var dir: URL!
    var simctl: FakeSimctl!
    var procs: FakeProcesses!
    var clock: FakeClock!

    override func setUp() {
        dir = tempDir()
        procs = FakeProcesses()
        clock = FakeClock()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    func engine(_ devices: [SimDevice]? = nil, config: Config = Config(),
                physical: [PhysicalDevice] = []) -> Simlease {
        if let devices { simctl = FakeSimctl(devices) }
        let clock = self.clock!
        return Simlease(store: LeaseStore(directory: dir), sim: simctl, physical: FakePhysical(devices: physical),
                        processes: procs, resources: FakeResources(), slim: NoSlim(), memory: NoMemory(), clock: { clock.now }, config: config)
    }

    // MARK: allocation

    func testAcquireBootsFreeDeviceAndRecordsLease() throws {
        let e = engine([sim("A", "iPhone 18 Pro")])
        let l = try e.acquire(AcquireRequest(agent: "claude", model: "iPhone 18 Pro"))
        XCTAssertEqual(l.udid, "A")
        XCTAssertEqual(l.agent, "claude")
        XCTAssertEqual(l.expiresAt.timeIntervalSince(l.startedAt), 7200)
        XCTAssertEqual(simctl.bootCalls, ["A"])
        XCTAssertEqual(try e.list().map(\.udid), ["A"])
    }

    func testAlreadyBootedDeviceIsNotBootedAgainAndIsPreferred() throws {
        let e = engine([sim("A", "x"), sim("B", "y", state: "Booted")])
        let l = try e.acquire(AcquireRequest(agent: "a", model: "iPhone 18 Pro"))
        XCTAssertEqual(l.udid, "B")
        XCTAssertEqual(simctl.bootCalls, [])
    }

    func testTwoAgentsGetDifferentDevices() throws {
        let e = engine([sim("A", "1"), sim("B", "2")])
        let a = try e.acquire(AcquireRequest(agent: "claude", model: "iPhone 18 Pro"))
        let b = try e.acquire(AcquireRequest(agent: "gemini", model: "iPhone 18 Pro"))
        XCTAssertNotEqual(a.udid, b.udid)
    }

    func testModelAndRuntimeMatching() throws {
        let e = engine([
            sim("MAX", "Shots", type: iPhone18ProMax),
            sim("OLD", "Old", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-26-0"),
            sim("OK", "Good"),
            sim("GONE", "Unavailable", available: false),
        ])
        let l = try e.acquire(AcquireRequest(agent: "a", model: "iPhone 18 Pro", runtime: "iOS 27.3"))
        XCTAssertEqual(l.udid, "OK")
        XCTAssertThrowsError(try e.acquire(AcquireRequest(agent: "b", model: "iPhone 18 Pro", runtime: "iOS-27-3")))
        let max = try e.acquire(AcquireRequest(agent: "c", model: "iphone-18-pro-max"))
        XCTAssertEqual(max.udid, "MAX")
    }

    func testExplicitUDIDAndAlreadyLeased() throws {
        let e = engine([sim("A", "1"), sim("B", "2")])
        _ = try e.acquire(AcquireRequest(agent: "claude", udid: "B"))
        XCTAssertThrowsError(try e.acquire(AcquireRequest(agent: "gemini", udid: "B"))) { err in
            XCTAssertEqual(err as? SimleaseError, .alreadyLeased(udid: "B", agent: "claude"))
        }
        XCTAssertThrowsError(try e.acquire(AcquireRequest(agent: "gemini", udid: "nope"))) { err in
            XCTAssertEqual(err as? SimleaseError, .deviceNotFound("nope"))
        }
    }

    func testNoTemplateConfiguredGivesHelpfulError() throws {
        let e = engine([sim("A", "1")])
        _ = try e.acquire(AcquireRequest(agent: "a", model: "iPhone 18 Pro"))
        XCTAssertThrowsError(try e.acquire(AcquireRequest(agent: "b", model: "iPhone 18 Pro"))) { err in
            guard case .noTemplate = err as? SimleaseError else { return XCTFail("\(err)") }
            XCTAssertTrue("\(err)".contains("config.json"))
        }
    }

    func testClonesTemplateWhenAllBusyAndNeverHandsOutTemplate() throws {
        let e = engine([sim("T", "iPhone 18 Pro"), sim("A", "Other")], config: Config(template: "iPhone 18 Pro"))
        let a = try e.acquire(AcquireRequest(agent: "a"))
        XCTAssertEqual(a.udid, "A", "template itself must not be allocated")
        let b = try e.acquire(AcquireRequest(agent: "b"))
        XCTAssertEqual(simctl.cloneCalls, [b.udid])
        XCTAssertTrue(b.name.hasPrefix("simlease-iPhone 18 Pro-"))
        XCTAssertTrue(simctl.bootCalls.contains(b.udid))
    }

    func testCloneRefusedWhenTemplateBootedOrMismatched() throws {
        let e = engine([sim("T", "Tpl", state: "Booted")], config: Config(template: "T"))
        XCTAssertThrowsError(try e.acquire(AcquireRequest(agent: "a"))) { err in
            guard case .templateBooted = err as? SimleaseError else { return XCTFail("\(err)") }
        }
        XCTAssertThrowsError(try e.acquire(AcquireRequest(agent: "a", model: "iPhone 18 Pro Max"))) { err in
            guard case .templateMismatch = err as? SimleaseError else { return XCTFail("\(err)") }
        }
    }

    func testExcludedDevicesAreSkipped() throws {
        let e = engine([sim("A", "Screenshots"), sim("B", "free")], config: Config(exclude: ["Screenshots"]))
        XCTAssertEqual(try e.acquire(AcquireRequest(agent: "a", model: "iPhone 18 Pro")).udid, "B")
    }

    func testBootFailureRollsBackLease() throws {
        let e = engine([sim("A", "1")])
        simctl.bootError = SimleaseError.commandFailed("boom")
        XCTAssertThrowsError(try e.acquire(AcquireRequest(agent: "a", model: "iPhone 18 Pro")))
        XCTAssertEqual(try e.list(), [])
    }

    // MARK: expiry and pid

    func testExpiredLeaseIsReclaimed() throws {
        let e = engine([sim("A", "1")])
        _ = try e.acquire(AcquireRequest(agent: "a", model: "iPhone 18 Pro", ttl: 60))
        clock.advance(59)
        XCTAssertEqual(try e.list().count, 1)
        clock.advance(2)
        XCTAssertEqual(try e.list().count, 0)
        XCTAssertEqual(try e.acquire(AcquireRequest(agent: "b", model: "iPhone 18 Pro")).udid, "A")
    }

    func testRenewExtendsExpiry() throws {
        let e = engine([sim("A", "1")])
        _ = try e.acquire(AcquireRequest(agent: "a", model: "iPhone 18 Pro", ttl: 60))
        clock.advance(50)
        let r = try e.renew(udid: "A")
        XCTAssertEqual(r.expiresAt, clock.now.addingTimeInterval(60))
        clock.advance(50)
        XCTAssertEqual(try e.list().count, 1)
        _ = try e.renew(udid: "A", ttl: 3600)
        clock.advance(3000)
        XCTAssertEqual(try e.list().count, 1)
        XCTAssertThrowsError(try e.renew(udid: "nope"))
    }

    func testDeadPidLeaseIsReclaimed() throws {
        procs.set(4242, 100)
        let e = engine([sim("A", "1")])
        _ = try e.acquire(AcquireRequest(agent: "a", model: "iPhone 18 Pro", pid: 4242))
        XCTAssertEqual(try e.list().count, 1)
        procs.set(4242, nil)  // process exited
        XCTAssertEqual(try e.list().count, 0)
    }

    func testReusedPidIsTreatedAsDead() throws {
        procs.set(4242, 100)
        let e = engine([sim("A", "1")])
        _ = try e.acquire(AcquireRequest(agent: "a", model: "iPhone 18 Pro", pid: 4242))
        procs.set(4242, 200)  // same pid, different process
        XCTAssertEqual(try e.list().count, 0)
    }

    func testAcquireWithDeadPidFails() throws {
        let e = engine([sim("A", "1")])
        XCTAssertThrowsError(try e.acquire(AcquireRequest(agent: "a", pid: 999))) { err in
            XCTAssertEqual(err as? SimleaseError, .pidNotRunning(999))
        }
    }

    func testRealProcessCheckerSeesSelfAndNotBogusPid() {
        let c = SystemProcessChecker()
        let me = getpid()
        let start = c.startTime(of: me)
        XCTAssertNotNil(start)
        XCTAssertTrue(c.isAlive(me, startedAt: start))
        XCTAssertFalse(c.isAlive(me, startedAt: (start ?? 0) + 5))
        XCTAssertNil(c.startTime(of: 99_999_999))
    }

    // MARK: release / gc

    func testReleaseByUDIDAndAgent() throws {
        let e = engine([sim("A", "1"), sim("B", "2"), sim("C", "3")])
        _ = try e.acquire(AcquireRequest(agent: "claude", udid: "A"))
        _ = try e.acquire(AcquireRequest(agent: "claude", udid: "B"))
        _ = try e.acquire(AcquireRequest(agent: "gemini", udid: "C"))
        XCTAssertEqual(try e.release(udid: "C")?.agent, "gemini")
        XCTAssertNil(try e.release(udid: "C"), "release is idempotent")
        XCTAssertEqual(try e.release(agent: "claude").map(\.udid).sorted(), ["A", "B"])
        XCTAssertEqual(try e.list(), [])
    }

    func testReleaseWithShutdown() throws {
        let e = engine([sim("A", "1")])
        _ = try e.acquire(AcquireRequest(agent: "a", udid: "A"))
        XCTAssertTrue(simctl.snapshot()[0].isBooted)
        try e.release(udid: "A", shutdown: true)
        XCTAssertFalse(simctl.snapshot()[0].isBooted)
    }

    func testGCPrunesOnlyIdleSimleaseClones() throws {
        let e = engine([
            sim("T", "Tpl"),
            sim("A", "busy"),
            sim("IMPOSTOR", "simlease-not-ours"),  // has the prefix but simlease did not create it
        ], config: Config(template: "T"))
        _ = try e.acquire(AcquireRequest(agent: "a", udid: "A"))
        _ = try e.acquire(AcquireRequest(agent: "a", udid: "IMPOSTOR"))
        let c1 = try e.acquire(AcquireRequest(agent: "b"))   // clone
        let c2 = try e.acquire(AcquireRequest(agent: "c"))   // clone
        XCTAssertEqual(simctl.cloneCalls.count, 2)
        try e.release(udid: c1.udid)
        try e.release(udid: "IMPOSTOR")

        let report = try e.gc(pruneClones: true)
        XCTAssertEqual(report.deletedClones.map(\.0), [c1.udid])
        XCTAssertEqual(simctl.deleteCalls, [c1.udid])
        let remaining = Set(simctl.snapshot().map(\.udid))
        XCTAssertTrue(remaining.isSuperset(of: ["T", "A", "IMPOSTOR", c2.udid]))

        // A free clone is reused before cloning again.
        try e.release(udid: c2.udid)
        let again = try e.acquire(AcquireRequest(agent: "d"))
        XCTAssertEqual(again.udid, c2.udid)
        XCTAssertEqual(simctl.cloneCalls.count, 2)
    }

    func testGCWithoutPruneOnlyReaps() throws {
        let e = engine([sim("A", "1")])
        _ = try e.acquire(AcquireRequest(agent: "a", udid: "A", ttl: 10))
        clock.advance(11)
        let r = try e.gc()
        XCTAssertEqual(r.reaped.map(\.udid), ["A"])
        XCTAssertTrue(simctl.deleteCalls.isEmpty)
    }

    // MARK: physical devices

    func testPhysicalDeviceLeaseDoesNotBoot() throws {
        let phone = PhysicalDevice(udid: "00008000-X", name: "My iPhone", model: "iPhone 16 Pro Max",
                                   platform: "iOS", osVersion: "27.3", tunnelState: "connected")
        let watch = PhysicalDevice(udid: "W", name: "Watch", model: "Apple Watch", platform: "watchOS",
                                   osVersion: "13.0", tunnelState: "connected")
        let e = engine([], physical: [watch, phone])
        let l = try e.acquire(AcquireRequest(agent: "a", kind: .device))
        XCTAssertEqual(l.udid, "00008000-X")
        XCTAssertEqual(l.kind, .device)
        XCTAssertTrue(simctl.bootCalls.isEmpty)
        XCTAssertThrowsError(try e.acquire(AcquireRequest(agent: "b", model: "iPhone 16 Pro Max", kind: .device))) { err in
            guard case .noDeviceAvailable = err as? SimleaseError else { return XCTFail("\(err)") }
        }
    }

    func testWiFiDeviceCanBeLeasedAndConnectedIsPreferred() throws {
        let wifi = PhysicalDevice(udid: "WIFI", name: "Wi-Fi phone", model: "iPhone 13 Pro", platform: "iOS",
                                  osVersion: "27.2", tunnelState: "disconnected")
        let usb = PhysicalDevice(udid: "USB", name: "Cabled phone", model: "iPhone 16 Pro Max", platform: "iOS",
                                 osVersion: "27.3", tunnelState: "connected")
        let away = PhysicalDevice(udid: "AWAY", name: "Away phone", model: "iPhone 12", platform: "iOS",
                                  osVersion: "26.0", tunnelState: "unavailable")
        let unpaired = PhysicalDevice(udid: "NEW", name: "New phone", model: "iPhone 15", platform: "iOS",
                                      osVersion: "27.0", tunnelState: "disconnected", pairingState: "unpaired")
        let e = engine([], physical: [wifi, away, unpaired, usb])
        XCTAssertEqual(try e.acquire(AcquireRequest(agent: "a", kind: .device)).udid, "USB", "connected first")
        XCTAssertEqual(try e.acquire(AcquireRequest(agent: "b", kind: .device)).udid, "WIFI", "then Wi-Fi")
        XCTAssertThrowsError(try e.acquire(AcquireRequest(agent: "c", kind: .device))) { err in
            guard case .noDeviceAvailable = err as? SimleaseError else { return XCTFail("\(err)") }
        }
        XCTAssertThrowsError(try e.acquire(AcquireRequest(agent: "c", model: "iPhone 12", kind: .device)))
    }

    func testPhysicalDeviceStates() {
        func dev(_ tunnel: String, _ pairing: String = "paired") -> PhysicalDevice {
            PhysicalDevice(udid: "U", name: "n", model: "m", platform: "iOS", osVersion: "1",
                           tunnelState: tunnel, pairingState: pairing)
        }
        XCTAssertEqual(dev("connected").displayState, "connected")
        XCTAssertTrue(dev("connected").isAvailable)
        XCTAssertEqual(dev("disconnected").displayState, "available (paired)")
        XCTAssertTrue(dev("disconnected").isAvailable)
        XCTAssertFalse(dev("disconnected").isConnected)
        XCTAssertEqual(dev("unavailable").displayState, "unavailable")
        XCTAssertFalse(dev("unavailable").isAvailable)
        XCTAssertEqual(dev("disconnected", "unpaired").displayState, "available (unpaired)")
        XCTAssertFalse(dev("disconnected", "unpaired").isAvailable)
        XCTAssertFalse(dev("").isAvailable)
    }

    // MARK: concurrency

    /// Many threads, each with its own LeaseStore (its own fd, so flock contends), race for 4 devices.
    func testConcurrentAcquireIsMutuallyExclusive() throws {
        let fake = FakeSimctl((0..<4).map { sim("D\($0)", "dev\($0)") })
        let dir = self.dir!
        let procs = self.procs!
        let n = 12
        let results = NSMutableArray()
        let group = DispatchGroup()
        for i in 0..<n {
            group.enter()
            Thread {
                let e = Simlease(store: LeaseStore(directory: dir), sim: fake, physical: FakePhysical(devices: []),
                                 processes: procs, resources: FakeResources(), slim: NoSlim(), memory: NoMemory(), config: Config())
                let r: Result<String, Error> = Result { try e.acquire(AcquireRequest(agent: "agent\(i)", model: "iPhone 18 Pro")).udid }
                results.add(r)
                group.leave()
            }.start()
        }
        XCTAssertEqual(group.wait(timeout: .now() + 30), .success)
        let all = results.compactMap { $0 as? Result<String, Error> }
        let udids = all.compactMap { try? $0.get() }
        XCTAssertEqual(udids.count, 4)
        XCTAssertEqual(Set(udids).count, 4, "a device was handed out twice: \(udids)")
        XCTAssertEqual(all.count - udids.count, n - 4)
        let store = Simlease(store: LeaseStore(directory: dir), sim: fake, physical: FakePhysical(devices: []),
                             processes: procs, config: Config())
        XCTAssertEqual(Set(try store.list().map(\.udid)), Set(udids))
    }

    /// While one holder is inside withLock, a second store on the same directory must wait.
    func testLockBlocksSecondHolder() throws {
        let a = LeaseStore(directory: dir)
        let b = LeaseStore(directory: dir)
        let entered = DispatchSemaphore(value: 0)
        let events = NSMutableArray()
        let done = DispatchSemaphore(value: 0)
        Thread {
            try? a.withLock { _ in
                events.add("a-in")
                entered.signal()
                Thread.sleep(forTimeInterval: 0.3)
                events.add("a-out")
            }
            done.signal()
        }.start()
        entered.wait()
        try b.withLock { _ in events.add("b-in") }
        done.wait()
        XCTAssertEqual(events as? [String], ["a-in", "a-out", "b-in"])
    }

    // MARK: parsing

    func testTimeSpanParse() {
        XCTAssertEqual(TimeSpan.parse("90"), 90)
        XCTAssertEqual(TimeSpan.parse("90s"), 90)
        XCTAssertEqual(TimeSpan.parse("30m"), 1800)
        XCTAssertEqual(TimeSpan.parse("2h"), 7200)
        XCTAssertEqual(TimeSpan.parse("1d"), 86400)
        XCTAssertEqual(TimeSpan.parse("1h30m"), 5400)
        XCTAssertNil(TimeSpan.parse("abc"))
        XCTAssertNil(TimeSpan.parse("0"))
        XCTAssertNil(TimeSpan.parse("5x"))
        XCTAssertNil(TimeSpan.parse("5h3"))
    }

    func testParseSimctlList() throws {
        let json = """
        {"devices": {
          "com.apple.CoreSimulator.SimRuntime.iOS-27-3": [
            {"udid": "A", "name": "iPhone 18 Pro", "state": "Shutdown", "isAvailable": true,
             "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro"}
          ],
          "com.apple.CoreSimulator.SimRuntime.iOS-27-2": []
        }}
        """
        let d = try SimctlClient.parseList(Data(json.utf8))
        XCTAssertEqual(d, [sim("A", "iPhone 18 Pro")])
    }

    /// Trimmed from real `devicectl list devices --json-output` (Xcode 27): one Wi-Fi phone shown as
    /// "available (paired)", one cabled phone, one simulator.
    func testParseDevicectl() throws {
        let json = """
        {"info": {"outcome": "success"}, "result": {"devices": [
          {"identifier": "SIMID", "visibilityClass": "simulators",
           "connectionProperties": {"pairingState": "paired", "transportType": "sameMachine", "tunnelState": "connected"},
           "deviceProperties": {"name": "Some Sim", "osVersionNumber": "27.3"},
           "hardwareProperties": {"reality": "simulated", "udid": "SIM", "platform": "iOS"},
           "properties": {"hardware": {"fidelity": "simulated", "udid": "SIM"}}},
          {"identifier": "F1D10695", "visibilityClass": "default",
           "connectionProperties": {"authenticationType": "manualPairing", "pairingState": "paired",
                                    "transportType": "localNetwork", "tunnelState": "disconnected"},
           "deviceProperties": {"bootState": "booted", "ddiServicesAvailable": false, "name": "Wi-Fi Phone",
                                "osVersionNumber": "27.2"},
           "hardwareProperties": {"marketingName": "iPhone 16 Pro Max", "platform": "iOS", "reality": "physical",
                                  "udid": "00008140-0001"},
           "properties": {"connection": {"pairingState": "paired", "state": "disconnected"},
                          "hardware": {"fidelity": "physical", "udid": "00008140-0001"}}},
          {"identifier": "A2", "visibilityClass": "default",
           "connectionProperties": {"pairingState": "paired", "transportType": "wired", "tunnelState": "connected"},
           "deviceProperties": {"ddiServicesAvailable": true, "name": "Cabled Phone", "osVersionNumber": "27.3"},
           "hardwareProperties": {"marketingName": "iPhone 13 Pro", "platform": "iOS", "reality": "physical",
                                  "udid": "00008110-0002"}}
        ]}}
        """
        let d = try DevicectlClient.parse(Data(json.utf8))
        XCTAssertEqual(d, [
            PhysicalDevice(udid: "00008140-0001", name: "Wi-Fi Phone", model: "iPhone 16 Pro Max", platform: "iOS",
                           osVersion: "27.2", tunnelState: "disconnected", pairingState: "paired",
                           ddiServicesAvailable: false),
            PhysicalDevice(udid: "00008110-0002", name: "Cabled Phone", model: "iPhone 13 Pro", platform: "iOS",
                           osVersion: "27.3", tunnelState: "connected", pairingState: "paired",
                           ddiServicesAvailable: true),
        ])
        XCTAssertEqual(d.map(\.displayState), ["available (paired)", "connected"])
        XCTAssertEqual(d.map(\.isAvailable), [true, true])
    }

    /// Older devicectl output with only the `properties` block.
    func testParseDevicectlLegacyProperties() throws {
        let json = """
        {"info": {}, "result": {"devices": [
          {"identifier": "X", "properties": {"hardware": {"fidelity": "simulated", "udid": "SIM"}}},
          {"identifier": "Y", "properties": {
            "hardware": {"fidelity": "physical", "udid": "00008000-0005", "marketingName": "iPhone 16 Pro Max", "osPlatform": "iOS"},
            "software": {"osVersionNumber": {"stringValue": "27.3"}},
            "state": {"name": "My Phone"},
            "connection": {"state": "disconnected", "pairingState": "paired"}}}
        ]}}
        """
        let d = try DevicectlClient.parse(Data(json.utf8))
        XCTAssertEqual(d, [PhysicalDevice(udid: "00008000-0005", name: "My Phone", model: "iPhone 16 Pro Max",
                                          platform: "iOS", osVersion: "27.3", tunnelState: "disconnected")])
        XCTAssertTrue(d[0].isAvailable)
    }
}
