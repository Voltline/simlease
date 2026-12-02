import Foundation

/// leases.json plus an exclusive `flock` around every read-modify-write.
///
/// The lock is taken on a separate `leases.lock` file because leases.json is
/// replaced atomically (write + rename) and a lock on a replaced inode is useless.
public final class LeaseStore: @unchecked Sendable {
    public let directory: URL
    public var stateURL: URL { directory.appendingPathComponent("leases.json") }
    public var lockURL: URL { directory.appendingPathComponent("leases.lock") }
    public var configURL: URL { directory.appendingPathComponent("config.json") }
    public var historyURL: URL { directory.appendingPathComponent("history.jsonl") }

    public init(directory: URL) {
        self.directory = directory
    }

    /// `$SIMLEASE_HOME`, or `~/Library/Application Support/simlease`.
    public static func defaultDirectory() -> URL {
        if let home = ProcessInfo.processInfo.environment["SIMLEASE_HOME"], !home.isEmpty {
            return URL(fileURLWithPath: (home as NSString).expandingTildeInPath, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("simlease", isDirectory: true)
    }

    /// Runs `body` while holding the exclusive lock. State changes are saved only if `body` returns normally.
    public func withLock<T>(_ body: (inout LeaseState) throws -> T) throws -> T {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw SimleaseError.io("cannot create \(directory.path): \(error.localizedDescription)")
        }
        // O_CLOEXEC: never leak the lock into child processes (simctl may spawn long-lived helpers).
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            throw SimleaseError.io("cannot open \(lockURL.path): \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw SimleaseError.io("flock failed: \(String(cString: strerror(errno)))")
        }
        defer { flock(fd, LOCK_UN) }

        var state = try load()
        let original = state
        let result = try body(&state)
        if state != original {
            try save(state)
        }
        return result
    }

    private func load() throws -> LeaseState {
        guard let data = FileManager.default.contents(atPath: stateURL.path), !data.isEmpty else {
            return LeaseState()
        }
        do {
            return try Self.decoder.decode(LeaseState.self, from: data)
        } catch {
            throw SimleaseError.corruptFile(stateURL.path, "\(error)")
        }
    }

    private func save(_ state: LeaseState) throws {
        do {
            let data = try Self.encoder.encode(state)
            try data.write(to: stateURL, options: .atomic)
        } catch {
            throw SimleaseError.io("cannot write \(stateURL.path): \(error.localizedDescription)")
        }
    }

    public static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    public static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
