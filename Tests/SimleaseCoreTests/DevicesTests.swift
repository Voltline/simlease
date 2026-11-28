import XCTest
@testable import SimleaseCore

final class DevicesTests: XCTestCase {
    var dir: URL!
    var clock: FakeClock!

    override func setUp() {
        dir = tempDir()
        clock = FakeClock()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    func engine(_ sims: [SimDevice], physical: [PhysicalDevice] = [], config: Config,
                slim: SlimControl = NoSlim()) -> (Simlease, FakeSimctl) {
        let simctl = FakeSimctl(sims)
        let clock = self.clock!
        let e = Simlease(store: LeaseStore(directory: dir), sim: simctl, physical: FakePhysical(devices: physical),
                         processes: FakeProcesses([getpid(): 1]), resources: FakeResources(), slim: slim,
                         memory: NoMemory(), clock: { clock.now }, config: config)
        e.environment = [:]
        return (e, simctl)
    }

    func testRolesLeasesAndIdleCountdown() throws {
        var unavailable = sim("OLD", "old sim")
        unavailable.isAvailable = false
        let (e, simctl) = engine([
            sim("T", "Tpl"),
            sim("X", "Screenshots", state: "Booted"),
            sim("C", "simlease-c", state: "Booted"),
            sim("L", "simlease-l"),
            sim("U", "user sim"),
            unavailable,
        ], physical: [
            PhysicalDevice(udid: "P1", name: "Phone", model: "iPhone 16 Pro Max", platform: "iOS",
                           osVersion: "27.3", tunnelState: "connected"),
            PhysicalDevice(udid: "P2", name: "Wi-Fi phone", model: "iPhone 13 Pro", platform: "iOS",
                           osVersion: "27.2", tunnelState: "disconnected", ddiServicesAvailable: false),
            PhysicalDevice(udid: "P3", name: "Away phone", model: "iPhone 12", platform: "iOS",
                           osVersion: "26.0", tunnelState: "unavailable"),
            PhysicalDevice(udid: "P4", name: "Stranger", model: "iPhone 15", platform: "iOS",
                           osVersion: "27.0", tunnelState: "disconnected", pairingState: "unpaired"),
        ], config: Config(template: "T", exclude: ["Screenshots"]))
        try LeaseStore(directory: dir).withLock { $0.clones = ["C", "L"] }
        _ = try e.acquire(AcquireRequest(agent: "bob", udid: "L", ttl: 3600))
        _ = try e.list()  // starts C's idle clock
        clock.advance(60)

        let rows = try e.devices().devices
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.udid, $0) })
        XCTAssertEqual(Set(byID.keys), ["T", "X", "C", "L", "U", "P1", "P2"],
                       "unavailable sim, unreachable and unpaired phones hidden; Wi-Fi phone listed")
        XCTAssertEqual(byID["T"]?.role, .template)
        XCTAssertEqual(byID["X"]?.role, .excluded)
        XCTAssertEqual(byID["C"]?.role, .clone)
        XCTAssertEqual(byID["U"]?.role, .normal)
        XCTAssertEqual(byID["L"]?.leasedBy, "bob")
        XCTAssertEqual(byID["L"]?.leaseExpiresAt, clock.now.addingTimeInterval(3540))
        XCTAssertNil(byID["L"]?.shutdownAt)
        XCTAssertEqual(byID["C"]?.shutdownAt, clock.now.addingTimeInterval(120))
        XCTAssertEqual(byID["C"]?.model, "iPhone 18 Pro")
        XCTAssertEqual(byID["C"]?.runtime, "iOS 27.3")
        XCTAssertEqual(byID["P1"]?.kind, .device)
        XCTAssertNil(byID["P1"]?.cost)
        XCTAssertEqual(byID["P1"]?.state, "connected")
        XCTAssertEqual(byID["P1"]?.isAvailable, true)
        XCTAssertEqual(byID["P2"]?.state, "available (paired)")
        XCTAssertEqual(byID["P2"]?.isAvailable, true)
        XCTAssertEqual(rows.last?.kind, .device, "physical devices last")
        XCTAssertEqual(simctl.bootCalls, ["L"], "listing touches nothing")

        let all = try e.devices(DevicesQuery(includeUnavailable: true)).devices
        XCTAssertTrue(all.contains { $0.udid == "OLD" && !$0.isAvailable })
        XCTAssertTrue(all.contains { $0.udid == "P3" && !$0.isAvailable && $0.state == "unavailable" })
        XCTAssertTrue(all.contains { $0.udid == "P4" && !$0.isAvailable && $0.state == "available (unpaired)" })
    }

    func testFiltersAndSlimCost() throws {
        var pro = sim("A", "a", state: "Booted")
        pro.deviceTypeIdentifier = "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro-Max"
        var old = sim("B", "b")
        old.runtimeIdentifier = "com.apple.CoreSimulator.SimRuntime.iOS-26-0"
        let simctl = FakeSimctl([pro, old, sim("C", "c", state: "Booted")])
        let (e, _) = engine([], config: Config())
        let e2 = Simlease(store: e.store, sim: simctl, physical: FakePhysical(devices: [
            PhysicalDevice(udid: "P", name: "Phone", model: "iPhone 16 Pro Max", platform: "iOS",
                           osVersion: "27.3", tunnelState: "connected"),
        ]), processes: FakeProcesses(), resources: FakeResources(),
                          slim: FakeSlim(simctl: simctl, slim: ["A"]), memory: NoMemory(), config: Config())
        e2.environment = [:]

        XCTAssertEqual(try e2.devices(DevicesQuery(model: "iPhone 18 Pro Max")).devices.map(\.udid), ["A"])
        XCTAssertEqual(Set(try e2.devices(DevicesQuery(runtime: "iOS-27-3", includePhysical: false)).devices.map(\.udid)), ["A", "C"])
        XCTAssertEqual(try e2.devices(DevicesQuery(runtime: "iOS 26.0")).devices.map(\.udid), ["B"])
        XCTAssertEqual(try e2.devices(DevicesQuery(model: "iphone 16 pro max")).devices.map(\.udid), ["P"])

        let rows = Dictionary(uniqueKeysWithValues: try e2.devices().devices.map { ($0.udid, $0) })
        XCTAssertEqual(rows["A"]?.slim, true)
        XCTAssertEqual(rows["A"]?.cost, Budget.defaultSlim)
        XCTAssertEqual(rows["C"]?.slim, false)
        XCTAssertEqual(rows["C"]?.cost, Budget.defaultFull)
        XCTAssertNil(rows["B"]?.slim, "never seen booted")
    }

    func testDisplayNames() {
        XCTAssertEqual(modelName("com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro-Max"), "iPhone 18 Pro Max")
        XCTAssertEqual(runtimeDisplayName("com.apple.CoreSimulator.SimRuntime.iOS-27-3"), "iOS 27.3")
        XCTAssertEqual(runtimeDisplayName("com.apple.CoreSimulator.SimRuntime.watchOS-27-2-1"), "watchOS 27.2.1")
    }

    func testPhysicalErrorIsReportedNotFatal() throws {
        struct Broken: PhysicalDeviceProvider {
            func listDevices() throws -> [PhysicalDevice] { throw SimleaseError.commandFailed("devicectl missing") }
        }
        let simctl = FakeSimctl([sim("A", "a")])
        let e = Simlease(store: LeaseStore(directory: dir), sim: simctl, physical: Broken(),
                         processes: FakeProcesses(), resources: FakeResources(), slim: NoSlim(), memory: NoMemory(),
                         config: Config())
        let r = try e.devices()
        XCTAssertEqual(r.devices.map(\.udid), ["A"])
        XCTAssertNotNil(r.physicalError)
    }
}
