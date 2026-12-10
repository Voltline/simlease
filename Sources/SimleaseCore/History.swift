import Foundation

/// One line of history.jsonl.
public struct HistoryEvent: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Sendable, CaseIterable {
        case acquired
        case released
        case renewed
        /// Expired, owner process exited, or simulator deleted (see `detail`).
        case reclaimed
        /// Released by someone other than the holder while the holder's process was alive.
        case forceReleased = "force-released"
    }

    public var time: Date
    public var event: Action
    public var agent: String
    public var udid: String
    public var name: String
    public var kind: DeviceKind
    public var ttl: TimeInterval?
    public var pid: Int32?
    /// How long the lease had been held (released / reclaimed / force-released).
    public var heldFor: TimeInterval?
    /// Reason or extra info, e.g. "expired", "process exited", "device deleted", "by tui".
    public var detail: String?
    /// The lease's purpose, if it gave one.
    public var purpose: String?

    public init(time: Date, event: Action, agent: String, udid: String, name: String, kind: DeviceKind,
                ttl: TimeInterval? = nil, pid: Int32? = nil, heldFor: TimeInterval? = nil, detail: String? = nil) {
        self.time = time
        self.event = event
        self.agent = agent
        self.udid = udid
        self.name = name
        self.kind = kind
        self.ttl = ttl
        self.pid = pid
        self.heldFor = heldFor
        self.detail = detail
    }

    init(_ event: Action, _ lease: Lease, at now: Date, detail: String? = nil) {
        let ends = event != .acquired && event != .renewed
        self.init(time: now, event: event, agent: lease.agent, udid: lease.udid, name: lease.name, kind: lease.kind,
                  ttl: ends ? nil : lease.ttl, pid: event == .acquired ? lease.pid : nil,
                  heldFor: ends ? max(0, now.timeIntervalSince(lease.startedAt)) : nil, detail: detail)
        purpose = lease.purpose
    }
}

/// Append-only lease history in `<state dir>/history.jsonl`.
///
/// Writers call `append` while holding the lease lock, so appends and trims never race each other.
/// Readers need no lock: a trim replaces the file atomically. Unparseable lines are skipped.
public final class HistoryLog: @unchecked Sendable {
    public let url: URL
    public var maxEvents: Int
    public var maxAge: TimeInterval
    /// Trim once the file is larger than this (5000 events are roughly 1.3 MB).
    public var trimAboveBytes: Int

    public init(url: URL, maxEvents: Int = 5000, maxAge: TimeInterval = 30 * 86400, trimAboveBytes: Int = 1_600_000) {
        self.url = url
        self.maxEvents = maxEvents
        self.maxAge = maxAge
        self.trimAboveBytes = trimAboveBytes
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    public func append(_ events: [HistoryEvent], now: Date) throws {
        guard !events.isEmpty else { return }
        var data = Data()
        for e in events {
            data.append(try Self.encoder.encode(e))
            data.append(0x0A)
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw SimleaseError.io("cannot open \(url.path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        let ok = data.withUnsafeBytes { buf in write(fd, buf.baseAddress, buf.count) == buf.count }
        guard ok else { throw SimleaseError.io("cannot write \(url.path): \(String(cString: strerror(errno)))") }
        if needsTrim(now: now) { try trim(now: now) }
    }

    /// Cheap check: the file is large, or its first event is older than `maxAge` (plus a day of slack).
    func needsTrim(now: Date) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int else { return false }
        if size > trimAboveBytes { return true }
        guard let h = FileHandle(forReadingAtPath: url.path) else { return false }
        defer { try? h.close() }
        let head = (try? h.read(upToCount: 4096)) ?? Data()
        guard let nl = head.firstIndex(of: 0x0A),
              let first = try? LeaseStore.decoder.decode(HistoryEvent.self, from: head[head.startIndex..<nl]) else {
            return false
        }
        return now.timeIntervalSince(first.time) > maxAge + 86400
    }

    /// Keeps the newest `maxEvents` events from the last `maxAge`.
    public func trim(now: Date) throws {
        let kept = readAll().filter { now.timeIntervalSince($0.time) <= maxAge }.suffix(maxEvents)
        var data = Data()
        for e in kept {
            data.append(try Self.encoder.encode(e))
            data.append(0x0A)
        }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw SimleaseError.io("cannot write \(url.path): \(error.localizedDescription)")
        }
    }

    /// Every parseable event, oldest first.
    public func readAll() -> [HistoryEvent] {
        guard let data = FileManager.default.contents(atPath: url.path) else { return [] }
        var out: [HistoryEvent] = []
        for line in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            if let e = try? LeaseStore.decoder.decode(HistoryEvent.self, from: Data(line)) { out.append(e) }
        }
        return out
    }

    /// Newest first, filtered.
    public func query(agent: String? = nil, since: Date? = nil, limit: Int? = nil) -> [HistoryEvent] {
        var events = readAll().reversed().filter { e in
            (agent == nil || e.agent == agent) && (since == nil || e.time >= since!)
        }
        if let limit, events.count > limit { events = Array(events.prefix(limit)) }
        return events
    }
}

/// Total time each agent held devices within a window (from history), largest first.
public struct HolderSummary: Equatable, Sendable {
    public var agent: String
    public var held: TimeInterval
    public var leases: Int
}

extension HistoryLog {
    /// Sums, per agent, the part of each lease that falls inside [now - window, now].
    /// Leases still active (`active`) count up to `now`.
    public static func topHolders(_ events: [HistoryEvent], active: [Lease], now: Date, window: TimeInterval) -> [HolderSummary] {
        let from = now.addingTimeInterval(-window)
        var held: [String: TimeInterval] = [:]
        var count: [String: Int] = [:]
        func add(_ agent: String, start: Date, end: Date) {
            let s = max(start, from), e = min(end, now)
            guard e > s else { return }
            held[agent, default: 0] += e.timeIntervalSince(s)
            count[agent, default: 0] += 1
        }
        let ends: Set<HistoryEvent.Action> = [.released, .reclaimed, .forceReleased]
        for e in events where ends.contains(e.event) {
            guard let h = e.heldFor else { continue }
            add(e.agent, start: e.time.addingTimeInterval(-h), end: e.time)
        }
        for l in active where !Simlease.isInternal(l.agent) {
            add(l.agent, start: l.startedAt, end: now)
        }
        return held.map { HolderSummary(agent: $0.key, held: $0.value, leases: count[$0.key] ?? 0) }
            .sorted { $0.held != $1.held ? $0.held > $1.held : $0.agent < $1.agent }
    }
}
