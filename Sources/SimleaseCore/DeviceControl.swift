import Foundation

/// Everything simlease needs from `xcrun simctl`. Tests inject a fake.
public protocol SimulatorControl: Sendable {
    func listDevices() throws -> [SimDevice]
    /// Boot (if needed) and wait until the device has finished booting.
    func boot(_ udid: String) throws
    func shutdown(_ udid: String) throws
    /// Clone `udid` into a new device called `name`; returns the new UDID.
    func clone(_ udid: String, name: String) throws -> String
    func delete(_ udid: String) throws
}

/// Physical devices from `xcrun devicectl`. Tests inject a fake.
public protocol PhysicalDeviceProvider: Sendable {
    func listDevices() throws -> [PhysicalDevice]
    /// true when the screen is locked (a passcode is needed now), nil when it cannot be read.
    func isLocked(_ udid: String) -> Bool?
}

extension PhysicalDeviceProvider {
    public func isLocked(_ udid: String) -> Bool? { nil }
}

// MARK: - Real implementations

public struct SimctlClient: SimulatorControl {
    public init() {}

    public func listDevices() throws -> [SimDevice] {
        let out = try Shell.xcrun(["simctl", "list", "-j", "devices"])
        return try Self.parseList(out, onDisk: Self.deviceDirectoryExists)
    }

    /// Whether the device directory behind a `dataPath` (".../Devices/<UDID>/data") still exists.
    ///
    /// When a simulator's directory is removed behind CoreSimulator's back (cleanup tools, `rm -rf`),
    /// the running CoreSimulatorService keeps listing it as available until it restarts. Such a
    /// device cannot boot, so simlease treats it as deleted.
    public static func deviceDirectoryExists(dataPath: String) -> Bool {
        let dir = (dataPath as NSString).deletingLastPathComponent
        return FileManager.default.fileExists(atPath: (dir as NSString).appendingPathComponent("device.plist"))
    }

    public func boot(_ udid: String) throws {
        _ = try Shell.xcrun(["simctl", "bootstatus", udid, "-b"])
    }

    public func shutdown(_ udid: String) throws {
        _ = try Shell.xcrun(["simctl", "shutdown", udid])
    }

    public func clone(_ udid: String, name: String) throws -> String {
        let out = try Shell.xcrun(["simctl", "clone", udid, name])
        let text = String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let line = text.split(separator: "\n").last, !line.isEmpty else {
            throw SimleaseError.commandFailed("simctl clone printed no UDID")
        }
        return String(line).trimmingCharacters(in: .whitespaces)
    }

    public func delete(_ udid: String) throws {
        _ = try Shell.xcrun(["simctl", "delete", udid])
    }

    struct ListJSON: Decodable {
        struct Device: Decodable {
            var udid: String
            var name: String
            var state: String
            var isAvailable: Bool?
            var deviceTypeIdentifier: String?
            var dataPath: String?
        }
        var devices: [String: [Device]]
    }

    /// - onDisk: given a device's `dataPath`, whether its directory still exists; devices whose
    ///   directory is gone are dropped (see `deviceDirectoryExists`).
    public static func parseList(_ data: Data, onDisk: (String) -> Bool = { _ in true }) throws -> [SimDevice] {
        let list: ListJSON
        do {
            list = try JSONDecoder().decode(ListJSON.self, from: data)
        } catch {
            throw SimleaseError.commandFailed("cannot parse `simctl list -j`: \(error)")
        }
        var result: [SimDevice] = []
        for (runtime, devices) in list.devices {
            for d in devices {
                if let path = d.dataPath, !onDisk(path) { continue }
                result.append(SimDevice(udid: d.udid, name: d.name, state: d.state,
                                        isAvailable: d.isAvailable ?? false,
                                        deviceTypeIdentifier: d.deviceTypeIdentifier ?? "",
                                        runtimeIdentifier: runtime))
            }
        }
        return result.sorted { ($0.runtimeIdentifier, $0.name, $0.udid) < ($1.runtimeIdentifier, $1.name, $1.udid) }
    }
}

public struct DevicectlClient: PhysicalDeviceProvider {
    public init() {}

    public func listDevices() throws -> [PhysicalDevice] {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("simlease-devicectl-\(getpid())-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        _ = try Shell.xcrun(["devicectl", "list", "devices", "--quiet", "--json-output", tmp.path])
        let data = try Data(contentsOf: tmp)
        return try Self.parse(data)
    }

    public func isLocked(_ udid: String) -> Bool? {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("simlease-lock-\(getpid())-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard (try? Shell.xcrun(["devicectl", "device", "info", "lockState", "--device", udid,
                                 "--quiet", "--json-output", tmp.path])) != nil,
              let data = try? Data(contentsOf: tmp) else { return nil }
        return Self.parseLockState(data)
    }

    /// `devicectl device info lockState --json-output`: `result.passcodeRequired` is true while locked.
    public static func parseLockState(_ data: Data) -> Bool? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any] else { return nil }
        return result["passcodeRequired"] as? Bool
    }

    /// Parses `devicectl list devices --json-output`; keeps only physical devices.
    ///
    /// Reads the structured `hardwareProperties` / `deviceProperties` / `connectionProperties`
    /// and falls back to the older (deprecated) `properties` block.
    public static func parse(_ data: Data) throws -> [PhysicalDevice] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let devices = result["devices"] as? [[String: Any]] else {
            throw SimleaseError.commandFailed("unexpected devicectl JSON")
        }
        var out: [PhysicalDevice] = []
        for d in devices {
            let legacy = d["properties"] as? [String: Any] ?? [:]
            let oldHW = legacy["hardware"] as? [String: Any] ?? [:]
            let oldConn = legacy["connection"] as? [String: Any] ?? [:]
            let oldState = legacy["state"] as? [String: Any] ?? [:]
            let oldSW = legacy["software"] as? [String: Any] ?? [:]
            let hw = d["hardwareProperties"] as? [String: Any] ?? [:]
            let dev = d["deviceProperties"] as? [String: Any] ?? [:]
            let conn = d["connectionProperties"] as? [String: Any] ?? [:]

            let reality = hw["reality"] as? String ?? oldHW["fidelity"] as? String
            guard reality == "physical", let udid = hw["udid"] as? String ?? oldHW["udid"] as? String else { continue }
            let version = dev["osVersionNumber"] as? String
                ?? (oldSW["osVersionNumber"] as? [String: Any])?["stringValue"] as? String ?? ""
            out.append(PhysicalDevice(
                udid: udid,
                name: dev["name"] as? String ?? oldState["name"] as? String ?? udid,
                model: hw["marketingName"] as? String ?? oldHW["marketingName"] as? String ?? "",
                platform: hw["platform"] as? String ?? oldHW["osPlatform"] as? String ?? "",
                osVersion: version,
                tunnelState: conn["tunnelState"] as? String ?? oldConn["state"] as? String ?? "",
                pairingState: conn["pairingState"] as? String ?? oldConn["pairingState"] as? String ?? "",
                ddiServicesAvailable: dev["ddiServicesAvailable"] as? Bool))
        }
        return out
    }
}

enum Shell {
    /// Runs `xcrun <args>`; returns stdout, throws with stderr on non-zero exit.
    static func xcrun(_ args: [String]) throws -> Data {
        try run("/usr/bin/xcrun", args)
    }

    /// Runs an executable; returns stdout, throws with stderr on non-zero exit.
    static func run(_ executable: String, _ args: [String]) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        p.standardInput = FileHandle.nullDevice
        do {
            try p.run()
        } catch {
            throw SimleaseError.commandFailed("cannot run \(executable) \(args.joined(separator: " ")): \(error.localizedDescription)")
        }
        var errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            let msg = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let tool = (executable as NSString).lastPathComponent
            throw SimleaseError.commandFailed("\(tool) \(args.joined(separator: " ")) failed (\(p.terminationStatus)): \(msg)")
        }
        return outData
    }
}
