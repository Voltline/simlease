import XCTest
@testable import SimleaseCore

/// Simulators deleted outside simlease (cleanup tools, `rm -rf` of the device directory).
final class DeletedDeviceTests: XCTestCase {
    var dir: URL!
    var clock: FakeClock!

    override func setUp() {
        dir = tempDir()
        clock = FakeClock()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    func engine(_ simctl: FakeSimctl, config: Config = Config()) -> Simlease {
        let clock = self.clock!
        let e = Simlease(store: LeaseStore(directory: dir), sim: simctl, physical: FakePhysical(devices: []),
                         processes: FakeProcesses([getpid(): 1]), resources: FakeResources(), slim: NoSlim(),
                         memory: NoMemory(), clock: { clock.now }, config: config)
        e.environment = ["SIMLEASE_IDLE_SHUTDOWN": "never"]
        return e
    }

    /// `simctl list` keeps reporting a device whose directory was removed; it must be dropped.
    func testParseListDropsDevicesWhoseDirectoryIsGone() throws {
        let json = """
        {"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-27-3": [
          {"udid": "KEEP", "name": "kept", "state": "Shutdown", "isAvailable": true,
           "dataPath": "/Devices/KEEP/data", "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro"},
          {"udid": "GONE", "name": "gone", "state": "Shutdown", "isAvailable": true,
           "dataPath": "/Devices/GONE/data", "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro"},
          {"udid": "NOPATH", "name": "no data path", "state": "Shutdown", "isAvailable": true,
           "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro"}
        ]}}
        """
        let d = try SimctlClient.parseList(Data(json.utf8), onDisk: { !$0.contains("GONE") })
        XCTAssertEqual(d.map(\.udid), ["KEEP", "NOPATH"])
    }

    func testDeviceDirectoryCheck() throws {
        let dev = dir.appendingPathComponent("Devices/ABC")
        try FileManager.default.createDirectory(at: dev.appendingPathComponent("data"), withIntermediateDirectories: true)
        let dataPath = dev.appendingPathComponent("data").path
        XCTAssertFalse(SimctlClient.deviceDirectoryExists(dataPath: dataPath), "no device.plist")
        try Data().write(to: dev.appendingPathComponent("device.plist"))
        XCTAssertTrue(SimctlClient.deviceDirectoryExists(dataPath: dataPath))
        try FileManager.default.removeItem(at: dev)
        XCTAssertFalse(SimctlClient.deviceDirectoryExists(dataPath: dataPath))
    }

    func testUnleasedDeletedSimulatorDisappearsAndIsNeverHandedOut() throws {
        let simctl = FakeSimctl([sim("A", "a"), sim("B", "b")])
        let e = engine(simctl)
        XCTAssertEqual(Set(try e.devices().devices.map(\.udid)), ["A", "B"])
        try LeaseStore(directory: dir).withLock { $0.slim["B"] = true; $0.clones = ["B"] }

        simctl.removeExternally("B")
        XCTAssertEqual(try e.devices().devices.map(\.udid), ["A"], "deleted simulator no longer listed")
        let state = try LeaseStore(directory: dir).withLock { $0 }
        XCTAssertFalse(state.clones.contains("B"), "registry forgets it")
        XCTAssertNil(state.slim["B"])

        XCTAssertThrowsError(try e.acquire(AcquireRequest(agent: "x", udid: "B", ttl: 60))) { err in
            guard case .deviceNotFound = err as? SimleaseError else { return XCTFail("\(err)") }
            XCTAssertEqual((err as? SimleaseError)?.exitCode, 3, "no matching device")
        }
        XCTAssertEqual(try e.acquire(AcquireRequest(agent: "x", ttl: 60)).udid, "A")
        XCTAssertThrowsError(try e.acquire(AcquireRequest(agent: "y", ttl: 60, wait: .noWait)), "B is not offered") { err in
            guard case .noTemplate = err as? SimleaseError else { return XCTFail("\(err)") }
        }
        XCTAssertFalse(simctl.bootCalls.contains("B"))
    }

    func testLeaseOnDeletedSimulatorIsMarkedAndReclaimedByGC() throws {
        let simctl = FakeSimctl([sim("A", "a"), sim("B", "b")])
        let e = engine(simctl)
        _ = try e.acquire(AcquireRequest(agent: "bob", udid: "A", ttl: 3600))
        _ = try e.acquire(AcquireRequest(agent: "eve", udid: "B", ttl: 3600))

        simctl.removeExternally("A")

        let leases = try e.list()
        XCTAssertEqual(leases.count, 2, "listing does not drop leases by itself")
        XCTAssertEqual(leases.first { $0.udid == "A" }?.deviceMissing, true)
        XCTAssertNil(leases.first { $0.udid == "B" }?.deviceMissing)
        let stored = try LeaseStore(directory: dir).withLock { $0.leases }
        XCTAssertTrue(stored.allSatisfy { $0.deviceMissing == nil }, "the flag is never persisted")

        let rows = Dictionary(uniqueKeysWithValues: try e.devices().devices.map { ($0.udid, $0) })
        XCTAssertEqual(rows["A"]?.state, DeviceInfo.deletedState)
        XCTAssertEqual(rows["A"]?.isAvailable, false)
        XCTAssertEqual(rows["A"]?.leasedBy, "bob")
        XCTAssertEqual(rows["B"]?.state, "Booted")

        XCTAssertEqual(try e.status().leases.first { $0.udid == "A" }?.deviceMissing, true)

        let report = try e.gc(slim: false)
        XCTAssertEqual(report.deletedDevices.map(\.udid), ["A"])
        XCTAssertEqual(report.deletedDevices.first?.agent, "bob")
        XCTAssertTrue(report.reaped.isEmpty)
        XCTAssertEqual(try e.list().map(\.udid), ["B"], "the live lease is kept")
        XCTAssertEqual(try e.devices().devices.map(\.udid), ["B"])
    }

    func testPhysicalDeviceThatIsAwayIsNotTreatedAsDeleted() throws {
        let phone = PhysicalDevice(udid: "P", name: "Phone", model: "iPhone 16 Pro Max", platform: "iOS",
                                   osVersion: "27.3", tunnelState: "connected")
        let physical = FakePhysical(devices: [phone])
        let clock = self.clock!
        let e = Simlease(store: LeaseStore(directory: dir), sim: FakeSimctl([]), physical: physical,
                         processes: FakeProcesses([getpid(): 1]), resources: FakeResources(), slim: NoSlim(),
                         memory: NoMemory(), clock: { clock.now }, config: Config())
        e.environment = ["SIMLEASE_IDLE_SHUTDOWN": "never"]
        _ = try e.acquire(AcquireRequest(agent: "a", kind: .device, ttl: 60))
        XCTAssertNil(try e.list().first?.deviceMissing)
        XCTAssertTrue(try e.gc(slim: false).deletedDevices.isEmpty)
        XCTAssertEqual(try e.list().count, 1)
    }
}
