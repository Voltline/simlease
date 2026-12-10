import Foundation
@testable import SimleaseCore

/// In-memory simctl. Thread-safe so concurrency tests can share one instance.
final class FakeSimctl: SimulatorControl, @unchecked Sendable {
    private let lock = NSLock()
    private var devices: [SimDevice]
    private(set) var booted: [String] = []
    private(set) var cloned: [String] = []
    private(set) var deleted: [String] = []
    var bootError: Error?

    init(_ devices: [SimDevice]) { self.devices = devices }

    func snapshot() -> [SimDevice] { lock.withLock { devices } }
    var bootCalls: [String] { lock.withLock { booted } }
    var cloneCalls: [String] { lock.withLock { cloned } }
    var deleteCalls: [String] { lock.withLock { deleted } }

    /// The device disappears without `delete` (a cleanup tool removed it behind simlease's back).
    func removeExternally(_ udid: String) {
        lock.withLock { devices.removeAll { $0.udid == udid } }
    }

    func listDevices() throws -> [SimDevice] {
        // Give other threads a chance to interleave inside the critical section.
        usleep(2000)
        return lock.withLock { devices }
    }

    func boot(_ udid: String) throws {
        try lock.withLock {
            if let bootError { throw bootError }
            booted.append(udid)
            if let i = devices.firstIndex(where: { $0.udid == udid }) { devices[i].state = "Booted" }
        }
    }

    func shutdown(_ udid: String) throws {
        lock.withLock {
            if let i = devices.firstIndex(where: { $0.udid == udid }) { devices[i].state = "Shutdown" }
        }
    }

    func clone(_ udid: String, name: String) throws -> String {
        try lock.withLock {
            guard let src = devices.first(where: { $0.udid == udid }) else {
                throw SimleaseError.commandFailed("no such device")
            }
            let new = UUID().uuidString
            var copy = src
            copy.udid = new
            copy.name = name
            copy.state = "Shutdown"
            devices.append(copy)
            cloned.append(new)
            return new
        }
    }

    func delete(_ udid: String) throws {
        lock.withLock {
            devices.removeAll { $0.udid == udid }
            deleted.append(udid)
        }
    }
}

struct FakePhysical: PhysicalDeviceProvider {
    var devices: [PhysicalDevice]
    var locked: Set<String> = []
    func listDevices() throws -> [PhysicalDevice] { devices }
    func isLocked(_ udid: String) -> Bool? { locked.contains(udid) }
}

/// Processes are "alive" when present in the map; value is the start time.
final class FakeProcesses: ProcessChecker, @unchecked Sendable {
    private let lock = NSLock()
    private var alive: [Int32: Double]
    init(_ alive: [Int32: Double] = [:]) { self.alive = alive }
    func startTime(of pid: Int32) -> Double? { lock.withLock { alive[pid] } }
    func set(_ pid: Int32, _ start: Double?) { lock.withLock { alive[pid] = start } }
}

final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { t } }
    func advance(_ s: TimeInterval) { lock.withLock { t = t.addingTimeInterval(s) } }
}

let iOS27 = "com.apple.CoreSimulator.SimRuntime.iOS-27-3"
let iPhone18Pro = "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro"
let iPhone18ProMax = "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro-Max"

func sim(_ udid: String, _ name: String, type: String = iPhone18Pro, runtime: String = iOS27,
         state: String = "Shutdown", available: Bool = true) -> SimDevice {
    SimDevice(udid: udid, name: name, state: state, isAvailable: available,
              deviceTypeIdentifier: type, runtimeIdentifier: runtime)
}

func tempDir() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("simlease-tests-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

struct FakeResources: ResourceProvider {
    var physicalMemoryBytes: UInt64 = 1 << 40
    var performanceCores: Int = 256
}

struct NoSlim: SlimControl {
    var isAvailable: Bool { false }
    func list() throws -> [SlimInfo] { [] }
    func slim(_ udid: String, preserveBootState: Bool) throws {}
}

struct NoMemory: MemoryProbe {
    func measure() -> [String: UInt64] { [:] }
}

/// simslim fake: devices start stock unless listed in `slim`; `slim(_:)` flips them and boots.
final class FakeSlim: SlimControl, @unchecked Sendable {
    private let lock = NSLock()
    private var slimSet: Set<String>
    private let simctl: FakeSimctl
    private(set) var slimCalls: [String] = []
    var failing = false
    var listCalls = 0

    init(simctl: FakeSimctl, slim: Set<String> = []) {
        self.simctl = simctl
        self.slimSet = slim
    }

    var isAvailable: Bool { true }
    var calls: [String] { lock.withLock { slimCalls } }

    func list() throws -> [SlimInfo] {
        let devices = simctl.snapshot()
        return lock.withLock {
            listCalls += 1
            return devices.map { d in
                d.isBooted ? SlimInfo(udid: d.udid, disabled: slimSet.contains(d.udid) ? 173 : 0, total: 173)
                           : SlimInfo(udid: d.udid, disabled: nil, total: 173)
            }
        }
    }

    func slim(_ udid: String, preserveBootState: Bool) throws {
        try lock.withLock {
            if failing { throw SimleaseError.commandFailed("simslim exploded") }
            slimCalls.append(udid)
            slimSet.insert(udid)
        }
        if !preserveBootState { try simctl.boot(udid) }
    }
}
