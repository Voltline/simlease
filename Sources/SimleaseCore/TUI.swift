import Foundation

/// `simlease tui`: a full-screen, zero-dependency view of devices, leases and history.
///
/// Everything goes through the engine (same lock, budget and protection rules as the CLI).
/// Engine calls run on background queues; their results are applied on the main loop via `inbox`.
/// The model (`handle`, `frame`) is independent of the terminal so tests can drive it.
public final class TUI {
    public enum View: Int, CaseIterable {
        case devices, leases, history
        var title: String { ["Devices", "Leases", "History"][rawValue] }
    }

    enum KindFilter: String, CaseIterable { case all, sim, device }
    enum StateFilter: String, CaseIterable { case any, leased, booted, idle, problem }

    enum Mode {
        case normal
        case search(previous: String)
        case confirm(String, () -> Void)
        case input(label: String, text: String, submit: (String) -> Void)
        case help
    }

    let engine: Simlease
    let version: String
    let colors: Bool
    var clock: () -> Date = { Date() }
    /// Tests: run engine calls inline instead of on background queues.
    var synchronous = false

    var view: View = .devices
    var overview: Overview?
    var overviewError: String?
    var history: [HistoryEvent] = []
    var physical: PhysicalListing?
    var selection: [View: Int] = [:]
    var selectionKey: [View: String] = [:]
    var scroll: [View: Int] = [:]
    var search = ""
    var kindFilter = KindFilter.all
    var stateFilter = StateFilter.any
    var agentFilter: String?
    var paused = false
    var showDetail = true
    var mode = Mode.normal
    var message: (text: String, error: Bool, at: Date)?
    var busy: String?
    var quit = false

    var refreshEvery: TimeInterval = 2
    var physicalEvery: TimeInterval = 10
    var lastRefresh: Date?
    var refreshing = false
    var refreshAgain = false
    var lastPhysical: Date?
    var physicalLoading = false
    /// Rows visible in the list (set by the last frame; used for paging).
    var listHeight = 10

    let inbox = Inbox()
    let refreshQueue = DispatchQueue(label: "simlease.tui.refresh")
    let actionQueue = DispatchQueue(label: "simlease.tui.action")
    let physicalQueue = DispatchQueue(label: "simlease.tui.devicectl")

    public init(engine: Simlease, version: String, colors: Bool) {
        self.engine = engine
        self.version = version
        self.colors = colors
    }

    // MARK: - Loop

    public func run() throws {
        let term = try Terminal()
        defer { term.restore() }
        var lastFrame: [String] = []
        var lastSecond = -1
        while !quit {
            tick()
            inbox.drain()
            let (w, h) = term.size()
            let second = Int(clock().timeIntervalSince1970)
            let lines = frame(width: w, height: h)
            if lines != lastFrame || second != lastSecond {
                term.draw(lines)
                lastFrame = lines
                lastSecond = second
            }
            for key in term.readKeys(timeoutMS: 100) {
                handle(key)
                if quit { break }
            }
        }
    }

    /// Starts refreshes that are due.
    func tick() {
        let now = clock()
        if !paused, lastRefresh.map({ now.timeIntervalSince($0) >= refreshEvery }) ?? true { refresh() }
        if !paused, lastPhysical.map({ now.timeIntervalSince($0) >= physicalEvery }) ?? true { refreshPhysical() }
    }

    func post(_ f: @escaping () -> Void) {
        if synchronous { f() } else { inbox.post(f) }
    }

    func refresh() {
        guard !refreshing else { refreshAgain = true; return }
        refreshing = true
        let phys = physical ?? PhysicalListing(devices: [], error: nil)
        let engine = self.engine
        let job = {
            let result = Result { try engine.overview(physical: phys) }
            let events = engine.history.query(limit: 1000)
            self.post {
                self.refreshing = false
                self.lastRefresh = self.clock()
                switch result {
                case .success(let o):
                    self.overview = o
                    self.overviewError = nil
                case .failure(let e):
                    self.overviewError = Self.describe(e)
                }
                self.history = events
                self.clampSelection()
                if self.refreshAgain {
                    self.refreshAgain = false
                    self.refresh()
                }
            }
        }
        if synchronous { job() } else { refreshQueue.async(execute: job) }
    }

    func refreshPhysical() {
        guard !physicalLoading else { return }
        physicalLoading = true
        let engine = self.engine
        let job = {
            let listing = engine.listPhysical()
            self.post {
                self.physicalLoading = false
                self.lastPhysical = self.clock()
                self.physical = listing
                self.refresh()
            }
        }
        if synchronous { job() } else { physicalQueue.async(execute: job) }
    }

    /// Runs an engine action in the background, then shows its message and refreshes.
    func perform(_ label: String, _ work: @escaping () throws -> String?) {
        busy = label
        let job = {
            let result = Result { try work() }
            self.post {
                self.busy = nil
                switch result {
                case .success(let m?): self.say(m)
                case .success(nil): break
                case .failure(let e): self.say(Self.describe(e), error: true)
                }
                self.refresh()
            }
        }
        if synchronous { job() } else { actionQueue.async(execute: job) }
    }

    func say(_ text: String, error: Bool = false) {
        message = (text, error, clock())
    }

    static func describe(_ e: Error) -> String {
        (e as? SimleaseError)?.description ?? "\(e)"
    }

    // MARK: - Rows

    var leaseByUDID: [String: LeaseDetail] {
        Dictionary((overview?.leases ?? []).map { ($0.lease.udid, $0) }, uniquingKeysWith: { a, _ in a })
    }

    func matchesSearch(_ fields: [String?]) -> Bool {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return true }
        return fields.contains { $0?.lowercased().contains(q) == true }
    }

    func kindMatches(_ k: DeviceKind) -> Bool {
        switch kindFilter {
        case .all: return true
        case .sim: return k == .sim
        case .device: return k == .device
        }
    }

    static func isUp(_ d: DeviceInfo) -> Bool { d.state == "Booted" || d.state == "connected" }

    func isProblem(_ d: DeviceInfo, _ lease: LeaseDetail?) -> Bool {
        d.state == DeviceInfo.deletedState || !d.isAvailable || (lease.map { $0.health != .ok } ?? false)
    }

    var deviceRows: [DeviceInfo] {
        let leases = leaseByUDID
        return (overview?.devices ?? []).filter { d in
            guard kindMatches(d.kind) else { return false }
            if let a = agentFilter, d.leasedBy != a { return false }
            guard matchesSearch([d.name, d.model, d.leasedBy, d.leasePurpose, d.udid]) else { return false }
            switch stateFilter {
            case .any: return true
            case .leased: return d.leasedBy != nil
            case .booted: return Self.isUp(d)
            case .idle: return d.leasedBy == nil && d.isAvailable && (d.kind == .device || d.state == "Booted")
            case .problem: return isProblem(d, leases[d.udid])
            }
        }
    }

    var leaseRows: [LeaseDetail] {
        let devices = Dictionary((overview?.devices ?? []).map { ($0.udid, $0) }, uniquingKeysWith: { a, _ in a })
        return (overview?.leases ?? []).filter { l in
            guard kindMatches(l.lease.kind) else { return false }
            if let a = agentFilter, l.lease.agent != a { return false }
            guard matchesSearch([l.lease.agent, l.lease.name, l.lease.udid, devices[l.lease.udid]?.model]) else { return false }
            switch stateFilter {
            case .any, .leased: return true
            case .booted: return devices[l.lease.udid].map(Self.isUp) ?? false
            case .idle: return false
            case .problem: return l.health != .ok
            }
        }.sorted { $0.lease.startedAt > $1.lease.startedAt }
    }

    var historyRows: [HistoryEvent] {
        history.filter { e in
            guard kindMatches(e.kind) else { return false }
            if let a = agentFilter, e.agent != a { return false }
            return matchesSearch([e.agent, e.name, e.udid, e.event.rawValue, e.detail])
        }
    }

    func rowKeys(_ v: View) -> [String] {
        switch v {
        case .devices: return deviceRows.map(\.udid)
        case .leases: return leaseRows.map(\.lease.udid)
        case .history: return historyRows.map { "\($0.time.timeIntervalSince1970)|\($0.udid)|\($0.event.rawValue)" }
        }
    }

    /// Keeps the same item selected across refreshes (by key), else clamps the index.
    func clampSelection() {
        for v in View.allCases {
            let keys = rowKeys(v)
            var i = selection[v] ?? 0
            // History is newest first: staying on the top row follows new events.
            let pinnedToTop = v == .history && i == 0
            if !pinnedToTop, let k = selectionKey[v], let found = keys.firstIndex(of: k) { i = found }
            i = keys.isEmpty ? 0 : min(max(0, i), keys.count - 1)
            selection[v] = i
            selectionKey[v] = keys.isEmpty ? nil : keys[i]
        }
    }

    func move(_ delta: Int, to absolute: Int? = nil) {
        let keys = rowKeys(view)
        guard !keys.isEmpty else { return }
        var i = absolute ?? ((selection[view] ?? 0) + delta)
        i = min(max(0, i), keys.count - 1)
        selection[view] = i
        selectionKey[view] = keys[i]
    }

    var selectedDevice: DeviceInfo? {
        let rows = deviceRows
        let i = selection[.devices] ?? 0
        return rows.indices.contains(i) ? rows[i] : nil
    }

    var selectedLease: LeaseDetail? {
        switch view {
        case .devices:
            return selectedDevice.flatMap { leaseByUDID[$0.udid] }
        case .leases:
            let rows = leaseRows
            let i = selection[.leases] ?? 0
            return rows.indices.contains(i) ? rows[i] : nil
        case .history:
            return nil
        }
    }

    /// The simulator the selection refers to (a device row, or a lease's device).
    var selectedSimulator: DeviceInfo? {
        switch view {
        case .devices:
            return selectedDevice
        case .leases:
            guard let l = selectedLease else { return nil }
            return overview?.devices.first { $0.udid == l.lease.udid }
        case .history:
            return nil
        }
    }

    var knownAgents: [String] {
        var s = Set((overview?.leases ?? []).map(\.lease.agent))
        for e in history { s.insert(e.agent) }
        return s.filter { !Simlease.isInternal($0) }.sorted()
    }

    // MARK: - Keys

    public func handle(_ key: Key) {
        switch mode {
        case .help:
            mode = .normal
            if key == .char("q") || key == .ctrlC { quit = true }
            return
        case .confirm(_, let action):
            mode = .normal
            if key == .char("y") || key == .char("Y") { action() } else { say("cancelled") }
            return
        case .input(let label, var text, let submit):
            switch key {
            case .enter: mode = .normal; submit(text)
            case .escape, .ctrlC: mode = .normal; say("cancelled")
            case .backspace: if !text.isEmpty { text.removeLast() }; mode = .input(label: label, text: text, submit: submit)
            case .char(let c): text.append(c); mode = .input(label: label, text: text, submit: submit)
            default: break
            }
            return
        case .search(let previous):
            switch key {
            case .enter: mode = .normal
            case .escape: search = ""; mode = .normal
            case .ctrlC: search = previous; mode = .normal
            case .backspace: if !search.isEmpty { search.removeLast() }
            case .char(let c): search.append(c)
            case .up: move(-1)
            case .down: move(1)
            default: break
            }
            clampSelection()
            return
        case .normal:
            break
        }

        // Keys typed before anything is on screen must not act on a row the user has not seen.
        if overview == nil, [Key.char("r"), .char("e"), .char("+"), .char("b"), .char("s"), .char("c")].contains(key) {
            say("still loading; try again in a moment", error: true)
            return
        }
        switch key {
        case .char("q"), .ctrlC:
            if let busy {
                mode = .confirm("Still \(busy). Quit anyway? It finishes without the TUI. y/N") { self.quit = true }
            } else {
                quit = true
            }
        case .up, .char("k"): move(-1)
        case .down, .char("j"): move(1)
        case .pageUp: move(-max(1, listHeight - 1))
        case .pageDown, .char(" "): move(max(1, listHeight - 1))
        case .home, .char("g"): move(0, to: 0)
        case .end, .char("G"): move(0, to: Int.max / 2)
        case .tab, .right, .char("l"): switchView(View(rawValue: (view.rawValue + 1) % 3)!)
        case .backTab, .left, .char("h"): switchView(View(rawValue: (view.rawValue + 2) % 3)!)
        case .char("1"): switchView(.devices)
        case .char("2"): switchView(.leases)
        case .char("3"): switchView(.history)
        case .enter: showDetail.toggle()
        case .char("/"): mode = .search(previous: search)
        case .escape:
            if !search.isEmpty || agentFilter != nil || kindFilter != .all || stateFilter != .any {
                search = ""; agentFilter = nil; kindFilter = .all; stateFilter = .any
                say("filters cleared")
            }
        case .char("f"): kindFilter = Self.next(kindFilter)
        case .char("t"): stateFilter = Self.next(stateFilter)
        case .char("a"):
            let agents = knownAgents
            if let a = agentFilter, let i = agents.firstIndex(of: a) {
                agentFilter = i + 1 < agents.count ? agents[i + 1] : nil
            } else {
                agentFilter = agentFilter == nil ? agents.first : nil
            }
        case .char("p"):
            paused.toggle()
            say(paused ? "auto-refresh paused (Ctrl-L refreshes once)" : "auto-refresh resumed")
        case .ctrlL: refresh(); refreshPhysical()
        case .char("?"): mode = .help
        case .char("r"): releaseSelected()
        case .char("e"): renewSelected()
        case .char("+"): extendSelected()
        case .char("b"): bootSelected()
        case .char("s"): shutdownSelected()
        case .char("c"): cleanUp()
        default: break
        }
        clampSelection()
    }

    func switchView(_ v: View) {
        view = v
        clampSelection()
    }

    static func next<T: CaseIterable & Equatable>(_ v: T) -> T where T.AllCases == [T] {
        let all = T.allCases
        let i = all.firstIndex(of: v)!
        return all[(i + 1) % all.count]
    }

    var actionsNeedSelection: Bool {
        if view == .history {
            say("switch to Devices (1) or Leases (2) to act on a device", error: true)
            return true
        }
        return false
    }

    func releaseSelected() {
        guard !actionsNeedSelection else { return }
        guard let d = selectedLease else { say("not leased", error: true); return }
        let l = d.lease
        let engine = self.engine
        if d.health != .ok {
            perform("releasing \(l.name)") {
                _ = try engine.release(udid: l.udid, detail: "\(d.health.rawValue), by tui")
                return "released \(l.name) (was '\(l.agent)', \(d.health.rawValue))"
            }
            return
        }
        let holder: String
        switch d.pidAlive {
        case true?: holder = "its holder (pid \(l.pid!)) is still running"
        case false?: holder = "its holder (pid \(l.pid!)) has exited"
        case nil: holder = "the holder gave no pid, so simlease cannot tell whether it is still using it"
        }
        mode = .confirm("Force-release '\(l.agent)''s lease on \(l.name)? \(holder). y/N") {
            self.perform("releasing \(l.name)") {
                _ = try engine.forceRelease(udid: l.udid, by: "tui")
                return "force-released \(l.name) (was '\(l.agent)')"
            }
        }
    }

    func renewSelected() {
        guard !actionsNeedSelection else { return }
        guard let d = selectedLease else { say("not leased", error: true); return }
        let l = d.lease
        let engine = self.engine
        mode = .input(label: "Renew \(l.name) ('\(l.agent)') for [\(TimeSpan.format(l.ttl))]: ", text: "") { text in
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            var ttl: TimeInterval?
            if !trimmed.isEmpty {
                guard let t = TimeSpan.parse(trimmed) else {
                    self.say("bad duration '\(trimmed)' (use 30m, 2h, 1d)", error: true)
                    return
                }
                ttl = t
            }
            self.perform("renewing \(l.name)") {
                let n = try engine.renew(udid: l.udid, ttl: ttl)
                return "renewed \(n.name): expires in \(TimeSpan.format(n.expiresAt.timeIntervalSinceNow))"
            }
        }
    }

    func extendSelected() {
        guard !actionsNeedSelection else { return }
        guard let d = selectedLease else { say("not leased", error: true); return }
        let l = d.lease
        let engine = self.engine
        perform("extending \(l.name)") {
            let n = try engine.extend(udid: l.udid, by: 3600)
            return "extended \(n.name) by 1h: expires in \(TimeSpan.format(n.expiresAt.timeIntervalSinceNow))"
        }
    }

    func bootSelected() {
        guard !actionsNeedSelection else { return }
        guard let d = selectedSimulator else { say("nothing selected", error: true); return }
        guard d.kind == .sim else { say("\(d.name) is a physical device", error: true); return }
        if let a = d.leasedBy { say("\(d.name) is leased by '\(a)'; release it first", error: true); return }
        if d.state == "Booted" || d.state == "Booting" { say("\(d.name) is already \(d.state.lowercased())"); return }
        if d.role == .template {
            say("\(d.name) is the clone template; simlease cannot clone it while it is booted", error: true)
            return
        }
        let engine = self.engine
        let boot = { (allowExcluded: Bool) in
            self.perform("booting \(d.name)") {
                try engine.bootUnleased(udid: d.udid, allowExcluded: allowExcluded)
                return d.role == .clone
                    ? "booted \(d.name); idle shutdown applies to it as usual"
                    : "booted \(d.name) by hand (not a simlease clone: it stays booted until you shut it down)"
            }
        }
        if d.role == .excluded {
            mode = .confirm("\(d.name) is in the exclude list. Boot it anyway? y/N") { boot(true) }
        } else {
            boot(false)
        }
    }

    func shutdownSelected() {
        guard !actionsNeedSelection else { return }
        guard let d = selectedSimulator else { say("nothing selected", error: true); return }
        guard d.kind == .sim else { say("\(d.name) is a physical device", error: true); return }
        if let a = d.leasedBy { say("\(d.name) is leased by '\(a)'; release it first", error: true); return }
        guard d.state == "Booted" || d.state == "Booting" else { say("\(d.name) is not booted"); return }
        let engine = self.engine
        mode = .confirm("Shut down \(d.name)? y/N") {
            self.perform("shutting down \(d.name)") {
                try engine.shutdownUnleased(udid: d.udid)
                return "shut down \(d.name)"
            }
        }
    }

    func cleanUp() {
        let dead = (overview?.leases ?? []).filter { $0.health != .ok }
        guard !dead.isEmpty else { say("nothing to clean up: no lease is expired, orphaned or on a deleted simulator"); return }
        let list = dead.prefix(4).map { "'\($0.lease.agent)' on \($0.lease.name) (\($0.health.rawValue))" }.joined(separator: ", ")
            + (dead.count > 4 ? ", …" : "")
        let engine = self.engine
        mode = .confirm("Clean up \(dead.count) dead lease\(dead.count == 1 ? "" : "s"): \(list)? y/N") {
            self.perform("cleaning up") {
                let r = try engine.gc(pruneClones: false, shutdownIdle: false, slim: false)
                let n = r.reaped.count + r.deletedDevices.count
                return n == 0 ? "nothing left to clean up" : "reclaimed \(n) lease\(n == 1 ? "" : "s")"
            }
        }
    }

    // MARK: - Drawing

    func paint(_ s: String, _ code: String?) -> String {
        guard colors, let code, !s.isEmpty else { return s }
        return "\u{1B}[\(code)m\(s)\u{1B}[0m"
    }

    struct TCell {
        var text: String
        var color: String?
        init(_ text: String, _ color: String? = nil) {
            self.text = text
            self.color = color
        }
    }

    struct Column {
        var title: String
        var min: Int
        var cap: Int
        /// Higher drops first when the terminal is narrow; 0 never drops.
        var dropOrder = 0
        var flex = false
    }

    /// Column widths for `width` columns of terminal (nil = hidden).
    static func layout(_ cols: [Column], _ rows: [[TCell]], width: Int) -> [Int?] {
        var w: [Int?] = cols.enumerated().map { i, c in
            let content = rows.map { displayWidth($0[i].text) }.max() ?? 0
            return Swift.max(c.min, Swift.min(c.cap, Swift.max(displayWidth(c.title), content)))
        }
        func total() -> Int {
            let shown = w.compactMap { $0 }
            return 2 + shown.reduce(0, +) + 2 * Swift.max(0, shown.count - 1)
        }
        let drops = cols.indices.filter { cols[$0].dropOrder > 0 }.sorted { cols[$0].dropOrder > cols[$1].dropOrder }
        for i in drops where total() > width { w[i] = nil }
        for i in cols.indices.reversed() where cols[i].flex && w[i] != nil && total() > width {
            w[i] = Swift.max(cols[i].min, w[i]! - (total() - width))
        }
        return w
    }

    func renderRow(_ cells: [TCell], _ widths: [Int?], selected: Bool, width: Int) -> String {
        var plain = selected ? "▸ " : "  "
        var styled = plain
        let shown = cells.indices.filter { widths[$0] != nil }
        for (n, i) in shown.enumerated() {
            let isLast = n == shown.count - 1
            let colW = isLast ? Swift.max(0, width - displayWidth(plain)) : widths[i]!
            let text = fit(cells[i].text, colW)
            let sep = isLast ? "" : "  "
            plain += text + sep
            let core = truncate(cells[i].text, colW)
            styled += paint(core, cells[i].color) + String(repeating: " ", count: displayWidth(text) - displayWidth(core)) + sep
        }
        plain = fit(plain, width)
        if selected { return colors ? "\u{1B}[7m\(plain)\u{1B}[0m" : plain }
        return styled + String(repeating: " ", count: Swift.max(0, width - displayWidth(plain)))
    }

    static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
    static let shortTime: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
    static let dayTime: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    func when(_ d: Date) -> String {
        Calendar.current.isDate(d, inSameDayAs: clock()) ? Self.shortTime.string(from: d) : Self.dayTime.string(from: d)
    }

    /// The whole screen: exactly `height` lines of `width` columns.
    public func frame(width: Int, height: Int) -> [String] {
        let width = Swift.max(20, width)
        let height = Swift.max(8, height)
        if case .help = mode { return helpFrame(width: width, height: height) }
        let now = clock()
        var lines: [String] = []
        let rule = paint(String(repeating: "─", count: width), "2")

        // Header.
        var head = " simlease \(version)"
        if let c = overview?.capacity {
            var parts = [String(format: "booted %d · est %.1f/%.1f GB · cpu %.1f/%.1f", c.booted.count, c.used.gb,
                                c.memoryBudgetGB, c.used.cpu, c.cpuBudget)]
            if let m = c.maxBooted { parts.append("max \(m)") }
            parts.append("queue \(c.waiting)")
            parts.append("idle-off \(c.idleShutdown.map { TimeSpan.format($0) } ?? "never")")
            head += "   " + parts.joined(separator: " · ")
        }
        let clockText = "  " + (paused ? "PAUSED  " : "") + Self.timeFormatter.string(from: now) + " "
        lines.append(paint(fit(head, width - displayWidth(clockText)), "1") + paint(clockText, paused ? "1;33" : "2"))

        // Tabs and filters.
        var tabs = " "
        var tabsStyled = " "
        for v in View.allCases {
            let label = v == view ? "[\(v.rawValue + 1) \(v.title)]" : " \(v.rawValue + 1) \(v.title) "
            tabs += label + " "
            tabsStyled += paint(label, v == view ? "1;36" : "2") + " "
        }
        var filters = "kind: \(kindFilter.rawValue) · state: \(stateFilter.rawValue) · agent: \(agentFilter ?? "any")"
        if case .search = mode { filters += " · /\(search)▏" } else if !search.isEmpty { filters += " · /\(search)" }
        let room = width - displayWidth(tabs)
        let filterText = room > 4 ? fit(filters, room - 1) + " " : ""
        let filtered = agentFilter != nil || kindFilter != .all || stateFilter != .any || !search.isEmpty
        lines.append(tabsStyled + paint(filterText, filtered ? "33" : "2"))
        lines.append(rule)

        // Footer (computed first: it decides how much room the list gets).
        var footer: [String] = []
        switch mode {
        case .confirm(let q, _):
            footer.append(paint(fit(" " + q, width), "1;33"))
        case .input(let label, let text, _):
            footer.append(fit(" " + label + text + "▏", width))
        case .search:
            footer.append(paint(fit(" search: \(search)▏   Enter keep · Esc clear", width), "1"))
        default:
            if let busy {
                footer.append(paint(fit(" ⟳ \(busy)…", width), "33"))
            }
            if let m = message, now.timeIntervalSince(m.at) < 8 {
                footer.append(paint(fit(" " + m.text, width), m.error ? "31" : "32"))
            }
            let hints = view == .history
                ? " ↑↓ move  ⇥ view  / search  f t a filter  p pause  ? help  q quit"
                : " ↑↓ move  ⇥ view  r release  e renew  + 1h  b boot  s shutdown  c clean up  / search  f t a filter  ? help  q quit"
            footer.append(paint(fit(hints, width), "2"))
        }

        // Detail panel.
        var detail: [String] = []
        if showDetail { detail = detailLines(width: width) }

        let fixed = lines.count + 1 /* column header */ + (detail.isEmpty ? 0 : detail.count + 1) + 1 + footer.count
        var problems: [String] = []
        if let e = overviewError { problems.append(paint(fit(" simctl: \(e)", width), "31")) }
        if let e = physical?.error, view == .devices { problems.append(paint(fit(" physical devices not listed: \(e)", width), "33")) }
        var extra: [String] = []
        if view == .history { extra.append(topHoldersLine(width: width)) }
        listHeight = Swift.max(1, height - fixed - problems.count - extra.count)

        lines += problems
        lines += extra
        let (header, body) = listLines(width: width, height: listHeight)
        lines.append(header)
        lines += body
        while lines.count < height - footer.count - (detail.isEmpty ? 0 : detail.count + 1) - 1 {
            lines.append(String(repeating: " ", count: width))
        }
        if !detail.isEmpty {
            lines.append(rule)
            lines += detail
        }
        lines.append(rule)
        lines += footer
        if lines.count > height { lines = Array(lines.prefix(height)) }
        return lines
    }

    func listLines(width: Int, height: Int) -> (String, [String]) {
        let cols: [Column]
        let rows: [[TCell]]
        var emptyText = "nothing matches the filters"
        let now = clock()
        switch view {
        case .devices:
            cols = [Column(title: "NAME", min: 12, cap: 34, flex: true),
                    Column(title: "UDID", min: 36, cap: 36, dropOrder: 3),
                    Column(title: "OS", min: 6, cap: 11, dropOrder: 1),
                    Column(title: "STATE", min: 8, cap: 19, flex: true),
                    Column(title: "SLIM", min: 4, cap: 5, dropOrder: 2),
                    Column(title: "ROLE", min: 6, cap: 8),
                    Column(title: "LEASE", min: 10, cap: 40)]
            let leases = leaseByUDID
            rows = deviceRows.map { d in deviceCells(d, leases[d.udid], now: now) }
            if overview == nil { emptyText = "loading…" } else if overview!.devices.isEmpty { emptyText = "no simulators or devices" }
        case .leases:
            cols = [Column(title: "AGENT", min: 8, cap: 20, flex: true),
                    Column(title: "DEVICE", min: 12, cap: 34, flex: true),
                    Column(title: "KIND", min: 4, cap: 4, dropOrder: 2),
                    Column(title: "PID", min: 6, cap: 13, dropOrder: 1),
                    Column(title: "ACQUIRED", min: 8, cap: 20, dropOrder: 3),
                    Column(title: "LEFT", min: 6, cap: 8),
                    Column(title: "STATUS", min: 6, cap: 16)]
            rows = leaseRows.map { leaseCells($0, now: now) }
            if overview == nil { emptyText = "loading…" } else if overview!.leases.isEmpty { emptyText = "no active leases" }
        case .history:
            cols = [Column(title: "TIME", min: 8, cap: 14),
                    Column(title: "EVENT", min: 8, cap: 14),
                    Column(title: "AGENT", min: 8, cap: 20, flex: true),
                    Column(title: "DEVICE", min: 12, cap: 34, flex: true),
                    Column(title: "HELD", min: 5, cap: 8, dropOrder: 1),
                    Column(title: "DETAIL", min: 6, cap: 40)]
            rows = historyRows.map { historyCells($0, now: now) }
            if history.isEmpty { emptyText = "no lease history yet" }
        }
        let widths = Self.layout(cols, rows, width: width)
        let header = paint(renderRow(cols.map { TCell($0.title) }, widths, selected: false, width: width)
                            .replacingOccurrences(of: "\u{1B}[7m", with: ""), "1")
        guard !rows.isEmpty else {
            return (header, [paint(fit("   " + emptyText, width), "2")])
        }
        let sel = Swift.min(selection[view] ?? 0, rows.count - 1)
        var top = scroll[view] ?? 0
        if sel < top { top = sel }
        if sel >= top + height { top = sel - height + 1 }
        top = Swift.max(0, Swift.min(top, Swift.max(0, rows.count - height)))
        scroll[view] = top
        let body = rows[top..<Swift.min(rows.count, top + height)].enumerated().map { n, cells in
            renderRow(cells, widths, selected: top + n == sel, width: width)
        }
        return (header, body)
    }

    func deviceCells(_ d: DeviceInfo, _ lease: LeaseDetail?, now: Date) -> [TCell] {
        let deleted = d.state == DeviceInfo.deletedState
        let state: TCell
        if deleted { state = TCell("deleted", "31") }
        else if !d.isAvailable { state = TCell("\(d.state) (unavailable)", "31") }
        else if Self.isUp(d) { state = TCell(d.state, "32") }
        else if d.state == "Shutdown" { state = TCell(d.state, "2") }
        else { state = TCell(d.state, "33") }
        let slim: TCell = d.kind == .device ? TCell("—", "2") : TCell(d.slim == true ? "slim" : d.slim == false ? "stock" : "?",
                                                                     d.slim == true ? "32" : "2")
        let role: TCell
        switch (d.kind, d.role) {
        case (.device, .excluded): role = TCell("dev,excl", "35")
        case (.device, _): role = TCell("device")
        case (_, .template), (_, .excluded): role = TCell(d.role.rawValue, "35")
        case (_, .clone): role = TCell("clone")
        case (_, .normal): role = TCell("normal", "2")
        }
        var leaseCell = TCell("", nil)
        if d.leasedBy == Simlease.tuiAgent {
            leaseCell = TCell("booting (tui)", "33")
        } else if d.leasedBy == Simlease.gcAgent {
            leaseCell = TCell("slimming (gc)", "33")
        } else if let agent = d.leasedBy {
            if let h = lease?.health, h != .ok {
                leaseCell = TCell("\(agent) · \(h.rawValue) ⚠", "31")
            } else {
                let left = (d.leaseExpiresAt ?? now).timeIntervalSince(now)
                let what = d.leasePurpose.map { " · \($0)" } ?? ""
                leaseCell = TCell("\(agent)\(what) · \(TimeSpan.format(left)) left", left < 600 ? "1;33" : "36")
            }
        } else if let at = d.shutdownAt {
            let left = at.timeIntervalSince(now)
            leaseCell = TCell("idle · off in \(TimeSpan.formatElapsed(left))", left < 60 ? "1;33" : "33")
        } else if let until = d.cooldownUntil {
            leaseCell = TCell("cooling down · \(TimeSpan.formatElapsed(until.timeIntervalSince(now))) left", "33")
        }
        return [TCell(d.name, deleted ? "31" : nil), TCell(d.udid, "2"), TCell(d.runtime == "-" ? "—" : d.runtime, "2"),
                state, slim, role, leaseCell]
    }

    func leaseCells(_ d: LeaseDetail, now: Date) -> [TCell] {
        let l = d.lease
        let pid: TCell
        switch (l.pid, d.pidAlive) {
        case (let p?, true?): pid = TCell("\(p) alive", "2")
        case (let p?, _): pid = TCell("\(p) exited", "31")
        default: pid = TCell("—", "2")
        }
        let left = l.expiresAt.timeIntervalSince(now)
        let status: TCell = d.health == .ok ? TCell("ok", "32") : TCell(d.health.rawValue, "31")
        return [TCell(l.agent, Simlease.isInternal(l.agent) ? "2" : "36"),
                TCell(l.name, d.health == .deviceDeleted ? "31" : nil),
                TCell(l.kind == .sim ? "sim" : "dev", "2"), pid,
                TCell("\(when(l.startedAt)) (\(TimeSpan.formatElapsed(now.timeIntervalSince(l.startedAt))))", "2"),
                TCell(TimeSpan.format(left), left < 600 ? "1;33" : nil), status]
    }

    func historyCells(_ e: HistoryEvent, now: Date) -> [TCell] {
        let color: String?
        switch e.event {
        case .acquired: color = "32"
        case .released, .renewed: color = nil
        case .reclaimed: color = "33"
        case .forceReleased: color = "31"
        }
        var detail: [String] = []
        if let t = e.ttl, e.event == .acquired || e.event == .renewed { detail.append("ttl \(TimeSpan.format(t))") }
        if let p = e.pid { detail.append("pid \(p)") }
        if let d = e.detail { detail.append(d) }
        let time = Calendar.current.isDate(e.time, inSameDayAs: now)
            ? Self.timeFormatter.string(from: e.time) : Self.dayTime.string(from: e.time)
        return [TCell(time, "2"), TCell(e.event.rawValue, color), TCell(e.agent, "36"), TCell(e.name),
                TCell(e.heldFor.map { TimeSpan.formatElapsed($0) } ?? "", "2"), TCell(detail.joined(separator: " · "), "2")]
    }

    func topHoldersLine(width: Int) -> String {
        let top = HistoryLog.topHolders(history, active: (overview?.leases ?? []).map(\.lease), now: clock(), window: 86400)
        let text = top.isEmpty ? "nobody held a device in the last 24h"
            : top.prefix(6).map { "\($0.agent) \(TimeSpan.formatElapsed($0.held)) (\($0.leases))" }.joined(separator: " · ")
        return paint(fit(" top holders (24h): " + text, width), "2")
    }

    func detailLines(width: Int) -> [String] {
        let now = clock()
        func line(_ s: String, _ code: String? = nil) -> String { paint(fit("  " + s, width), code) }
        switch view {
        case .devices:
            guard let d = selectedDevice else { return [line(""), line("")] }
            var first = "\(d.name)   \(d.udid)"
            if d.model != "-" { first += "   \(d.model) · \(d.runtime)" }
            let second: String
            if let l = leaseByUDID[d.udid] {
                second = leaseSummary(l, now: now)
            } else if d.state == DeviceInfo.deletedState {
                second = "simulator was deleted outside simlease"
            } else {
                var parts: [String] = ["not leased"]
                switch d.role {
                case .template: parts.append("clone template: never handed out, b refused")
                case .excluded: parts.append("in the exclude list: never handed out automatically")
                case .clone: parts.append("simlease clone")
                case .normal: if d.kind == .sim { parts.append("not made by simlease: may be handed out, never deleted") }
                }
                if let c = d.cost { parts.append(String(format: "est. %.1f GB / %.2f cpu when booted", c.gb, c.cpu)) }
                if let at = d.shutdownAt { parts.append("idle, shuts down in \(TimeSpan.formatElapsed(at.timeIntervalSince(now)))") }
                if let until = d.cooldownUntil {
                    parts.append("cooling down, not handed out for \(TimeSpan.formatElapsed(until.timeIntervalSince(now)))")
                }
                if let tags = d.tags { parts.append("tags: \(tags.joined(separator: ", "))") }
                second = parts.joined(separator: " · ")
            }
            return [line(first, "1"), line(second)]
        case .leases:
            guard let l = selectedLease else { return [line(""), line("")] }
            return [line("\(l.lease.name)   \(l.lease.udid)", "1"), line(leaseSummary(l, now: now))]
        case .history:
            let rows = historyRows
            let i = selection[.history] ?? 0
            guard rows.indices.contains(i) else { return [line(""), line("")] }
            let e = rows[i]
            var parts = ["\(e.event.rawValue) by '\(e.agent)'", "\(e.kind == .sim ? "simulator" : "device") \(e.udid)"]
            if let h = e.heldFor { parts.append("held \(TimeSpan.formatElapsed(h))") }
            if let d = e.detail { parts.append(d) }
            return [line("\(e.name)   \(Self.dayTime.string(from: e.time))", "1"), line(parts.joined(separator: " · "))]
        }
    }

    func leaseSummary(_ d: LeaseDetail, now: Date) -> String {
        let l = d.lease
        var parts = ["leased by \(l.agent)" + (l.purpose.map { " for \($0)" } ?? "")]
        if let p = l.pid { parts.append("pid \(p) (\(d.pidAlive == true ? "alive" : "exited"))") } else { parts.append("no pid") }
        parts.append("since \(when(l.startedAt)) (\(TimeSpan.formatElapsed(now.timeIntervalSince(l.startedAt))) ago)")
        parts.append("expires \(when(l.expiresAt))")
        parts.append("TTL \(TimeSpan.format(l.ttl))")
        if d.health != .ok { parts.append(d.health.rawValue.uppercased() + ": press c to clean up") }
        return parts.joined(separator: " · ")
    }

    static let helpText = """
    simlease tui — keys

      ↑ ↓  j k        move                      PgUp PgDn  g G   page / first / last
      Tab  1 2 3      Devices / Leases / History   Enter           show or hide the detail panel
      r               release the selected lease (asks first if the holder may still be using it;
                      recorded as force-released)
      e               renew: new TTL counted from now (Enter keeps the lease's TTL)
      +               extend the lease by 1 hour
      b / s           boot / shut down the selected simulator (unleased simulators only;
                      the clone template is never booted; excluded ones ask first)
      c               clean up dead leases: simulator deleted, holder process exited, TTL passed
      /               search name, model, agent, UDID (Esc clears)
      f  t  a         filter by kind, state (leased/booted/idle/problem), agent;  Esc clears all
      p               pause or resume auto-refresh (every 2 s; physical devices every 10 s)
      Ctrl-L          refresh now
      q  Ctrl-C       quit

    Everything goes through the same lock and rules as the CLI, so agents keep working meanwhile.

    Press any key to go back.
    """

    func helpFrame(width: Int, height: Int) -> [String] {
        var lines = Self.helpText.components(separatedBy: "\n").map { fit(" " + $0, width) }
        if !lines.isEmpty { lines[0] = paint(lines[0], "1") }
        while lines.count < height { lines.append(String(repeating: " ", count: width)) }
        return Array(lines.prefix(height))
    }
}

/// Closures posted from background queues, run on the main loop.
final class Inbox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [() -> Void] = []

    func post(_ f: @escaping () -> Void) {
        lock.lock()
        items.append(f)
        lock.unlock()
    }

    func drain() {
        lock.lock()
        let batch = items
        items = []
        lock.unlock()
        batch.forEach { $0() }
    }
}

// MARK: - Terminal

nonisolated(unsafe) private var savedTermios = termios()
nonisolated(unsafe) private var terminalActive = false

private let leaveScreen = "\u{1B}[0m\u{1B}[?25h\u{1B}[?1049l"

/// Restores the terminal and exits when killed (SIGTERM, SIGHUP; SIGINT if it is ever delivered).
private let restoreAndExit: @convention(c) (Int32) -> Void = { sig in
    if terminalActive {
        var t = savedTermios
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &t)
        _ = leaveScreen.withCString { write(STDOUT_FILENO, $0, strlen($0)) }
    }
    _exit(128 + sig)
}

/// Raw mode + alternate screen; `restore()` undoes both.
final class Terminal {
    private var pending: [UInt8] = []

    init() throws {
        guard tcgetattr(STDIN_FILENO, &savedTermios) == 0 else {
            throw SimleaseError.usage("cannot read terminal settings: \(String(cString: strerror(errno)))")
        }
        var raw = savedTermios
        raw.c_lflag &= ~tcflag_t(ECHO | ICANON | ISIG | IEXTEN)
        raw.c_iflag &= ~tcflag_t(IXON | ICRNL | BRKINT | INPCK | ISTRIP)
        raw.c_oflag &= ~tcflag_t(OPOST)
        raw.c_cflag |= tcflag_t(CS8)
        withUnsafeMutableBytes(of: &raw.c_cc) { cc in
            cc[Int(VMIN)] = 0
            cc[Int(VTIME)] = 0
        }
        guard tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) == 0 else {
            throw SimleaseError.usage("cannot switch the terminal to raw mode: \(String(cString: strerror(errno)))")
        }
        terminalActive = true
        for s in [SIGTERM, SIGHUP, SIGINT, SIGQUIT] { signal(s, restoreAndExit) }
        signal(SIGPIPE, SIG_IGN)
        emit("\u{1B}[?1049h\u{1B}[?25l\u{1B}[H\u{1B}[2J")
    }

    func restore() {
        guard terminalActive else { return }
        emit(leaveScreen)
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &savedTermios)
        terminalActive = false
        for s in [SIGTERM, SIGHUP, SIGINT, SIGQUIT] { signal(s, SIG_DFL) }
    }


    func emit(_ s: String) {
        let data = Array(s.utf8)
        let count = data.count
        var off = 0
        while off < count {
            let n = data.withUnsafeBytes { write(STDOUT_FILENO, $0.baseAddress! + off, count - off) }
            if n < 0 { if errno == EINTR || errno == EAGAIN { continue }; return }
            off += n
        }
    }

    func size() -> (Int, Int) {
        var ws = winsize()
        if ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0, ws.ws_col > 0, ws.ws_row > 0 {
            return (Int(ws.ws_col), Int(ws.ws_row))
        }
        return (80, 24)
    }

    func draw(_ lines: [String]) {
        var s = "\u{1B}[H"
        for (i, l) in lines.enumerated() {
            s += l + "\u{1B}[0m\u{1B}[K"
            if i < lines.count - 1 { s += "\r\n" }
        }
        s += "\u{1B}[J"
        emit(s)
    }

    /// Waits up to `timeoutMS` for input and returns the keys read.
    func readKeys(timeoutMS: Int32) -> [Key] {
        guard waitReadable(timeoutMS) else { return [] }
        readAvailable()
        var (keys, tail) = KeyParser.parse(pending, final: false)
        if !tail.isEmpty {
            // An escape sequence may be split across reads; give it a moment, then decide.
            if waitReadable(30) { readAvailable() }
            (keys, tail) = KeyParser.parse(pending, final: true)
        }
        pending = tail
        return keys
    }

    private func waitReadable(_ ms: Int32) -> Bool {
        var p = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        return poll(&p, 1, ms) > 0
    }

    private func readAvailable() {
        var buf = [UInt8](repeating: 0, count: 1024)
        let n = read(STDIN_FILENO, &buf, buf.count)
        if n > 0 { pending += buf[0..<n] }
    }
}
