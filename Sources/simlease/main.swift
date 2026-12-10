import Foundation
import SimleaseCore

let version = "0.2.0"

let usage = """
simlease \(version) — lease iOS simulators / devices so concurrent agents don't collide.

USAGE:
  simlease acquire --agent <name> [--model "iPhone 18 Pro"] [--runtime iOS-27-3]
                   [--device-kind sim|device] [--udid X] [--ttl 2h] [--pid N]
                   [--wait 10m | --no-wait] [--purpose TEXT] [--count N] [--tag T]
                   [--require-unlocked]
      Prints only the UDID on stdout (one per line with --count). Exit 3 when nothing matches / no template,
      exit 4 when the simulator budget is full and waiting timed out (or --no-wait).
      New clones are slimmed with `simslim on` when simslim is installed.
  simlease run --agent <name> [acquire options] -- <command> [args...]
      Leases a device, runs the command with SIMLEASE_UDID set, releases on exit (also on Ctrl-C).
      With --count N, SIMLEASE_UDIDS holds all of them (space-separated). --cooldown D rests the
      devices for D after the command exits.
  simlease release <udid> | --agent <name>  [--shutdown] [--cooldown 20m]
  simlease renew <udid> [--ttl 2h]
  simlease list [--json]
  simlease devices [--model M] [--runtime R] [--all] [--no-physical] [--json]
      Every available simulator / device: model, OS, state, slim, role, lease, idle shutdown.
  simlease status [--json]          Budget (and how it is derived), booted simulators (slim/stock, cost), queue.
  simlease gc [--prune-clones] [--shutdown-idle] [--no-slim]
      Reclaims dead leases; slims idle stock simlease clones when simslim is installed.
  simlease history [--agent X] [--since 24h] [--limit N] [--json]
      Recent lease events: acquired, released, renewed, reclaimed, force-released.
  simlease tui                      Interactive view of devices, leases and history (alias: top).

OPTIONS:
  --ttl      90s / 30m / 2h / 1d (default 2h; 12h for `run`)
  --pid      Lease is reclaimed as soon as this process exits (default: TTL only)
  --wait     Max time to wait when the simulator limit is reached (default: wait forever, FIFO)
  --no-wait  Exit 4 immediately when the limit is reached
  --force    Let --udid name the clone template / an excluded device (otherwise exit 5)
  --purpose  What the lease is for; shown in list, devices, history and the TUI
  --count    Lease N devices at once, all or none
  --tag      Only devices with this tag in config "tags"
  --require-unlocked  Physical devices: skip locked ones; with --udid, exit 6 if it is locked
  --color    auto|always|never (any command; default auto: only on a terminal, off with NO_COLOR,
             TERM=dumb or SIMLEASE_COLOR=never). acquire's UDID and --json are never colored.

Run `simlease <command> --help` for details on one command.

FILES:
  ~/Library/Application Support/simlease/leases.json   (override dir with $SIMLEASE_HOME)
  ~/Library/Application Support/simlease/history.jsonl  (last 30 days, at most 5000 events)
  ~/Library/Application Support/simlease/config.json
      {"template": "<UDID or name>", "exclude": [...], "maxBooted": 6, "reservedGB": 8, "cpuBudget": 2,
       "cost": {"slimGB": 1.2, "fullGB": 3, "slimCPU": 0.4, "fullCPU": 1}, "slimClones": true,
       "idleShutdown": "3m",      (idle clones shut down after this; "never" to keep them booted;
                                   $SIMLEASE_IDLE_SHUTDOWN overrides)
       "tags": {"<UDID or name>": ["long-eval"]}}
"""

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("simlease: \(err.red(message))\n".utf8))
    exit(code)
}

func note(_ message: String) {
    FileHandle.standardError.write(Data("simlease: \(message)\n".utf8))
}

func warn(_ message: String) {
    FileHandle.standardError.write(Data("simlease: \(err.yellow("warning:")) \(message)\n".utf8))
}

/// Minimal option parser: `--flag`, `--key value`, `--key=value`, positionals, and `--` terminator.
struct Args {
    var options: [String: String] = [:]
    var flags: Set<String> = []
    var positionals: [String] = []
    var rest: [String] = []

    init(_ argv: ArraySlice<String>, valued: Set<String>, flags allowedFlags: Set<String>) throws {
        var it = argv.makeIterator()
        while let a = it.next() {
            if a == "--" {
                while let r = it.next() { rest.append(r) }
                break
            }
            if a.hasPrefix("--") {
                var key = String(a.dropFirst(2))
                var value: String?
                if let eq = key.firstIndex(of: "=") {
                    value = String(key[key.index(after: eq)...])
                    key = String(key[..<eq])
                }
                if valued.contains(key) {
                    guard let v = value ?? it.next() else { throw SimleaseError.usage("--\(key) needs a value") }
                    options[key] = v
                } else if allowedFlags.contains(key), value == nil {
                    flags.insert(key)
                } else {
                    throw SimleaseError.usage("unknown option --\(key)")
                }
            } else {
                positionals.append(a)
            }
        }
    }
}

let acquireOptions: Set<String> = ["agent", "model", "runtime", "device-kind", "udid", "ttl", "pid", "wait",
                                   "purpose", "count", "tag"]
let acquireFlags: Set<String> = ["no-wait", "force", "require-unlocked"]

let acquireOptionHelp = """
  --agent <name>         Who holds the lease (required)
  --model <name>         e.g. "iPhone 18 Pro" (default: the template's model)
  --runtime <id>         e.g. iOS-27-3 or "iOS 27.3"
  --device-kind sim|device
  --udid <udid>          A specific device. The clone template and excluded devices are refused
                         (exit 5) unless --force is given.
  --force                Allow --udid to name the template / an excluded device. Other clones are
                         never shut down to make room for it, and it is shut down again on release
                         if simlease booted it.
  --ttl <dur>            90s / 30m / 2h / 1d
  --pid <pid>            Reclaim the lease as soon as this process exits
  --wait <dur>           Max time to wait when the simulator budget is full (default: forever)
  --no-wait              Exit 4 immediately when the budget is full
  --purpose <text>       What the lease is for, e.g. "eval smoke run-12"; shown next to the agent
  --count <n>            Lease n devices at once, all or none (not with --udid)
  --tag <tag>            Only devices with this tag in config "tags" (never clones a new simulator)
  --require-unlocked     Physical devices: skip locked ones (exit 6 if all are locked);
                         with --udid, exit 6 if that one is locked
Physical devices resting after `release --cooldown` are skipped; with --udid, acquire waits for
the rest to end (bounded by --wait; exit 3 with --no-wait).
"""

let commandHelp: [String: String] = [
    "acquire": """
    USAGE: simlease acquire --agent <name> [options]

    Leases a simulator (boots or clones one if needed) or a physical device and prints only its UDID.
    Exit codes: 2 usage, 3 nothing matches / no template / cooling down, 4 budget full (timeout or
    --no-wait), 5 --udid names a protected device, 6 the device is locked (--require-unlocked).

    \(acquireOptionHelp)
    """,
    "run": """
    USAGE: simlease run --agent <name> [acquire options] -- <command> [args...]

    Leases a device, runs the command with SIMLEASE_UDID set, and releases the lease when the
    command exits (also on Ctrl-C). Exits with the command's status. Default --ttl is 12h.

    \(acquireOptionHelp)
    """,
    "release": """
    USAGE: simlease release <udid> [--shutdown] [--cooldown 20m]
           simlease release --agent <name> [--shutdown] [--cooldown 20m]

    --cooldown rests the device: nothing gets it until the time is up (e.g. a phone that ran
    a long benchmark and is hot).

    Ends a lease (idempotent). --shutdown also shuts the simulator down. Devices simlease booted
    for the lease that are not simlease clones (e.g. the template) are always shut down again.
    A released simlease clone stays booted for reuse and is shut down after `idleShutdown`
    (config, default 3m, "never" to keep it; $SIMLEASE_IDLE_SHUTDOWN overrides). A detached
    `simlease _idle-reaper` process does that when no other simlease command runs in time.
    """,
    "devices": """
    USAGE: simlease devices [--model "iPhone 18 Pro"] [--runtime iOS-27-3] [--all] [--no-physical] [--json]

    Lists the simulators on this Mac (and connected physical devices) with what simlease knows
    about them: model, OS, state, slim/stock and estimated cost, role, current lease, and for
    idle simlease clones how long until idleShutdown shuts them down.

    Roles: template (clone source, never handed out), excluded (config exclude, never handed out),
    clone (made by simlease), normal (may be handed out, never deleted).
    Slim state is only known for simulators that were booted at least once while simslim ran.

      --model      Only this device type, e.g. "iPhone 18 Pro"
      --runtime    Only this OS, e.g. iOS-27-3 or "iOS 27.3"
      --all        Also list unavailable simulators/devices (missing runtime; unpaired or unreachable devices)
      --no-physical  Skip devicectl (faster)
      --json       {"devices": [{kind, udid, name, model, runtime, state, isAvailable, slim, cost,
                    role, leasedBy, leaseExpiresAt, shutdownAt}], "physicalError": …}
    """,
    "renew": """
    USAGE: simlease renew <udid> [--ttl 2h]

    Extends a lease by --ttl (default: its original TTL), counted from now.
    """,
    "list": """
    USAGE: simlease list [--json]

    Lists active leases (after reclaiming expired ones and ones whose --pid exited).
    """,
    "status": """
    USAGE: simlease status [--json]

    Shows the simulator budget and how it is derived, every booted simulator with its slim state,
    estimated cost and measured memory, the wait queue, and the active leases.
    """,
    "gc": """
    USAGE: simlease gc [--prune-clones] [--shutdown-idle] [--no-slim]

    Reclaims dead leases: expired, owner process exited, or simulator deleted outside simlease
    (for example by a cleanup tool). Forgets simulators that no longer exist. By default also slims idle stock simlease clones when simslim is
    installed (this reboots them; --no-slim skips it).
      --prune-clones   Delete idle simlease clones
      --shutdown-idle  Shut down idle booted simlease clones (also done while someone is waiting)
    """,
    "history": """
    USAGE: simlease history [--agent <name>] [--since 24h] [--limit 50] [--json]

    Lease events, newest first: acquired, released, renewed, reclaimed (expired, process exited,
    device deleted) and force-released (released by someone else, e.g. from `simlease tui`).
    Kept in history.jsonl next to leases.json: the last 30 days, at most 5000 events.
      --agent    Only this agent
      --since    Only events newer than this (90s / 30m / 24h / 7d)
      --limit    At most this many events (default 50 without --json, all with --json)
      --json     [{time, event, agent, udid, name, kind, ttl, pid, heldFor, detail}], newest first
    """,
    "tui": """
    USAGE: simlease tui      (alias: simlease top)

    Full-screen view of devices, leases and history that refreshes every 2 seconds.
    Needs an interactive terminal. Press ? inside for the keys:
      1 2 3 / Tab  switch view       r  release (asks before taking a live holder's lease)
      e / +        renew             b s  boot / shut down an unleased simulator
      c            clean up dead leases (deleted device, process exited, expired)
      / f t a      search, kind / state / agent filters      p pause     q quit
    """,
]

func parseAcquire(_ args: Args, defaultTTL: TimeInterval, pid: Int32?) throws -> AcquireRequest {
    guard let agent = args.options["agent"], !agent.isEmpty else { throw SimleaseError.usage("--agent <name> is required") }
    var kind = DeviceKind.sim
    if let k = args.options["device-kind"] {
        guard let parsed = DeviceKind(rawValue: k) else { throw SimleaseError.usage("--device-kind must be sim or device") }
        kind = parsed
    }
    var ttl = defaultTTL
    if let t = args.options["ttl"] {
        guard let parsed = TimeSpan.parse(t) else { throw SimleaseError.usage("bad --ttl '\(t)' (use 90s, 30m, 2h, 1d)") }
        ttl = parsed
    }
    var leasePID = pid
    if let p = args.options["pid"] {
        guard let parsed = Int32(p), parsed > 0 else { throw SimleaseError.usage("bad --pid '\(p)'") }
        leasePID = parsed
    }
    var wait = WaitPolicy.wait(timeout: nil)
    if args.flags.contains("no-wait") {
        guard args.options["wait"] == nil else { throw SimleaseError.usage("use either --wait or --no-wait") }
        wait = .noWait
    } else if let w = args.options["wait"] {
        if w == "0" {
            wait = .noWait
        } else {
            guard let parsed = TimeSpan.parse(w) else { throw SimleaseError.usage("bad --wait '\(w)' (use 90s, 30m, 2h)") }
            wait = .wait(timeout: parsed)
        }
    }
    return AcquireRequest(agent: agent, model: args.options["model"], runtime: args.options["runtime"],
                          kind: kind, udid: args.options["udid"], ttl: ttl, pid: leasePID, wait: wait,
                          force: args.flags.contains("force"), purpose: args.options["purpose"],
                          tag: args.options["tag"], requireUnlocked: args.flags.contains("require-unlocked"))
}

func parseCount(_ args: Args) throws -> Int {
    guard let c = args.options["count"] else { return 1 }
    guard let n = Int(c), n >= 1 else { throw SimleaseError.usage("bad --count '\(c)'") }
    return n
}

func parseCooldown(_ args: Args) throws -> TimeInterval? {
    guard let c = args.options["cooldown"] else { return nil }
    guard let t = TimeSpan.parse(c) else { throw SimleaseError.usage("bad --cooldown '\(c)' (use 10m, 1h)") }
    return t
}

/// "'agent'" or "'agent' (purpose)".
func holder(_ agent: String, _ purpose: String?) -> String {
    "'\(agent)'" + (purpose.map { " (\($0))" } ?? "")
}

/// Color for stdout / stderr, each decided for its own stream (see Style.resolve).
nonisolated(unsafe) var out = Style.plain
nonisolated(unsafe) var err = Style.plain

let soon: TimeInterval = 600

func printTable(_ leases: [Lease]) {
    if leases.isEmpty {
        print(out.dim("no active leases"))
        return
    }
    let now = Date()
    var rows: [[Cell]] = [["UDID", "KIND", "AGENT", "PID", "EXPIRES IN", "NAME"].map { Cell($0, out.bold) }]
    for l in leases {
        let left = l.expiresAt.timeIntervalSince(now)
        rows.append([Cell(l.udid, out.dim), Cell(l.kind.rawValue, out.dim),
                     Cell(l.agent + (l.purpose.map { " (\($0))" } ?? ""), out.cyan),
                     Cell(l.pid.map(String.init) ?? "-", out.dim),
                     Cell(TimeSpan.format(left), left < soon ? out.boldYellow : { $0 }),
                     l.deviceMissing == true ? Cell("\(l.name) (device deleted)", out.red) : Cell(l.name)])
    }
    print(renderTable(rows))
    hintDeleted(leases.filter { $0.deviceMissing == true }.count)
}

/// Points at `simlease gc` when leases are left on simulators that no longer exist.
func hintDeleted(_ count: Int) {
    guard count > 0 else { return }
    warn("\(count) lease\(count == 1 ? "" : "s") on deleted simulator\(count == 1 ? "" : "s"); "
         + "run `simlease gc` to reclaim \(count == 1 ? "it" : "them")")
}

func printDevices(_ r: DevicesReport) {
    if r.devices.isEmpty {
        print(out.dim("no matching devices"))
    } else {
        let now = Date()
        var rows: [[Cell]] = [["NAME", "UDID", "MODEL", "OS", "STATE", "SLIM / COST", "ROLE", "LEASE"].map { Cell($0, out.bold) }]
        for d in r.devices {
            var slim = Cell("-", out.dim)
            if let cost = d.cost {
                slim = Cell(String(format: "%@ %.1fGB/%.1fcpu", slimLabel(d.slim), cost.gb, cost.cpu),
                            d.slim == true ? out.green : out.dim)
            }
            var lease = Cell("-", out.dim)
            if let agent = d.leasedBy {
                let left = d.leaseExpiresAt?.timeIntervalSince(now)
                let text = holder(agent, d.leasePurpose) + (left.map { ", expires in \(TimeSpan.format($0))" } ?? "")
                lease = Cell(text, (left ?? .infinity) < soon ? out.boldYellow : out.cyan)
            } else if let at = d.shutdownAt {
                let left = at.timeIntervalSince(now)
                lease = Cell("idle, shuts down in \(TimeSpan.formatElapsed(left))", left < 60 ? out.boldYellow : out.yellow)
            } else if let until = d.cooldownUntil {
                lease = Cell("cooling down, \(TimeSpan.formatElapsed(until.timeIntervalSince(now))) left", out.yellow)
            }
            let state: Cell
            if d.state == DeviceInfo.deletedState {
                state = Cell("deleted", out.red)
            } else if !d.isAvailable {
                state = Cell("\(d.state) (unavailable)", out.red)
            } else if d.state == "Booted" || d.state == "connected" {
                state = Cell(d.state, out.green)
            } else if d.state == "Shutdown" {
                state = Cell(d.state, out.dim)
            } else {
                state = Cell(d.state, out.yellow)
            }
            let role: Cell
            switch (d.kind, d.role) {
            case (.device, .excluded): role = Cell("device, excluded", out.magenta)
            case (.device, _): role = Cell("device" + (d.tags.map { " [\($0.joined(separator: ","))]" } ?? ""))
            case (_, .template), (_, .excluded): role = Cell(d.role.rawValue, out.magenta)
            case (_, .clone): role = Cell("clone")
            case (_, .normal): role = Cell("normal", out.dim)
            }
            rows.append([Cell(d.name), Cell(String(d.udid.prefix(8)), out.dim), Cell(d.model),
                         Cell(d.runtime, out.dim), state, slim, role, lease])
        }
        print(renderTable(rows))
        hintDeleted(r.devices.filter { $0.state == DeviceInfo.deletedState }.count)
    }
    if let e = r.physicalError { warn("physical devices not listed: \(e)") }
}

func printHistory(_ events: [HistoryEvent]) {
    if events.isEmpty {
        print(out.dim("no lease history"))
        return
    }
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    var rows: [[Cell]] = [["TIME", "EVENT", "AGENT", "DEVICE", "HELD", "DETAIL"].map { Cell($0, out.bold) }]
    for e in events {
        let style: (String) -> String
        switch e.event {
        case .acquired: style = out.green
        case .released, .renewed: style = { $0 }
        case .reclaimed: style = out.yellow
        case .forceReleased: style = out.red
        }
        var detail: [String] = []
        if let t = e.ttl { detail.append("ttl \(TimeSpan.format(t))") }
        if let p = e.pid { detail.append("pid \(p)") }
        if let p = e.purpose { detail.append(p) }
        if let d = e.detail { detail.append(d) }
        rows.append([Cell(f.string(from: e.time), out.dim), Cell(e.event.rawValue, style), Cell(e.agent, out.cyan),
                     Cell(e.name), Cell(e.heldFor.map { TimeSpan.formatElapsed($0) } ?? "-", out.dim),
                     Cell(detail.joined(separator: ", "), out.dim)])
    }
    print(renderTable(rows))
}

func printStatus(_ r: StatusReport) {
    let c = r.capacity
    print("\(out.bold("simulators:")) \(c.usageLine)")
    print(out.bold("budget:"))
    for line in c.explanation { print(out.dim("  \(line)")) }
    print(out.dim("  simslim: \(c.simslim ? "installed" : "not installed (every simulator counts as full)")"))
    print(out.dim("  idle shutdown: \(c.idleShutdown.map { "released simlease clones shut down after \(TimeSpan.format($0)) idle" } ?? "never")"))
    let now = Date()
    if !c.booted.isEmpty {
        print(out.bold("booted") + out.dim(" (measured = RSS sum of the process tree, overcounts shared pages):"))
        for b in c.booted {
            let owner: String
            if let agent = b.leasedBy {
                owner = out.cyan("leased by '\(agent)'")
            } else if b.isClone {
                owner = out.dim("idle simlease clone")
            } else {
                owner = out.dim("not leased (not managed by simlease)")
            }
            let measured = b.measuredMB.map { String(format: ", measured %.1f GB", Double($0) / 1024) } ?? ""
            var idle = ""
            if let at = b.shutdownAt {
                let left = at.timeIntervalSince(now)
                idle = ", " + (left < 60 ? out.boldYellow : out.yellow)("shuts down in \(TimeSpan.formatElapsed(left))")
            }
            let slim = b.slim == true ? out.green("slim") : out.yellow(slimLabel(b.slim))
            print("  \(out.dim(b.udid))  \(b.name)  \(slim)" + out.dim(String(format: ", est. %.1f GB / %.2f cpu", b.cost.gb, b.cost.cpu) + measured)
                  + " — \(owner)\(idle)")
        }
    }
    if r.waiters.isEmpty {
        print("\(out.bold("queue:")) \(out.dim("empty"))")
    } else {
        print(out.bold("queue") + " (\(out.yellow("\(r.waiters.count) waiting")), first come first served):")
        for (i, w) in r.waiters.enumerated() {
            print("  \(i + 1). \(out.cyan("'\(w.agent)'")) \(out.dim("pid \(w.pid)")), waiting \(TimeSpan.formatElapsed(now.timeIntervalSince(w.since)))")
        }
    }
    print("")
    printTable(r.leases)
}

// MARK: - run

nonisolated(unsafe) var childPID: pid_t = 0

/// Forward signals sent by another process (si_pid != 0) to the child.
/// Terminal-generated SIGINT already reaches the child via the process group, so it is not forwarded twice.
let forwardHandler: @convention(c) (Int32, UnsafeMutablePointer<__siginfo>?, UnsafeMutableRawPointer?) -> Void = { sig, info, _ in
    let sender = info?.pointee.si_pid ?? 0
    if childPID > 0, sender != 0 {
        kill(childPID, sig)
    }
}

func runCommand(_ engine: Simlease, _ args: Args) throws -> Int32 {
    guard !args.rest.isEmpty else { throw SimleaseError.usage("run needs a command after --") }
    let req = try parseAcquire(args, defaultTTL: 12 * 3600, pid: getpid())
    let cooldown = try parseCooldown(args)

    // Signals keep their default action while waiting/booting, so Ctrl-C aborts the wait.
    // If we die before releasing, the lease is bound to our pid and gets reclaimed.
    let leases = try engine.acquire(req, count: try parseCount(args))
    let lease = leases[0]
    for l in leases { note("\(err.green("leased")) \(l.udid) (\(l.name)) for '\(l.agent)'") }
    spawnIdleReaperIfNeeded(engine)  // shuts the clone down later even if this process is killed

    var sa = sigaction()
    sa.__sigaction_u = __sigaction_u(__sa_sigaction: forwardHandler)
    sa.sa_flags = SA_SIGINFO
    sigemptyset(&sa.sa_mask)
    for s in [SIGINT, SIGTERM, SIGHUP, SIGQUIT] { sigaction(s, &sa, nil) }

    var env = ProcessInfo.processInfo.environment
    env["SIMLEASE_UDID"] = lease.udid
    env["SIMLEASE_UDIDS"] = leases.map(\.udid).joined(separator: " ")
    let argv: [UnsafeMutablePointer<CChar>?] = args.rest.map { strdup($0) } + [nil]
    let envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer {
        argv.forEach { free($0) }
        envp.forEach { free($0) }
    }

    var pid = pid_t()
    let rc = posix_spawnp(&pid, args.rest[0], nil, nil, argv, envp)
    guard rc == 0 else {
        for l in leases { _ = try? engine.release(udid: l.udid) }
        throw SimleaseError.commandFailed("cannot run \(args.rest[0]): \(String(cString: strerror(rc)))")
    }
    childPID = pid

    var status: Int32 = 0
    while waitpid(pid, &status, 0) < 0 {
        if errno != EINTR { break }
    }
    childPID = 0

    for l in leases {
        do {
            try engine.release(udid: l.udid, cooldown: cooldown)
            note("released \(l.udid)" + (cooldown.map { ", cooling down for \(TimeSpan.format($0))" } ?? ""))
        } catch {
            note("failed to release \(l.udid): \(error)")
        }
    }
    spawnIdleReaperIfNeeded(engine)

    // Decode wait status (WIFEXITED / WTERMSIG macros are not imported into Swift).
    let termSig = status & 0x7f
    if termSig == 0 { return (status >> 8) & 0xff }
    return 128 + termSig
}

// MARK: - idle reaper

/// Starts `simlease _idle-reaper` as a detached process (own session, stdio to /dev/null) when idle clones
/// need to be shut down later and no reaper is running. It exits by itself once nothing is left to watch.
func spawnIdleReaperIfNeeded(_ engine: Simlease) {
    guard (try? engine.needsIdleReaper()) == true,
          let exe = Bundle.main.executablePath else { return }
    var attr = posix_spawnattr_t(nil as OpaquePointer?)
    posix_spawnattr_init(&attr)
    defer { posix_spawnattr_destroy(&attr) }
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
    var none = sigset_t()
    sigemptyset(&none)
    posix_spawnattr_setsigmask(&attr, &none)
    var all = sigset_t()
    sigfillset(&all)
    posix_spawnattr_setsigdefault(&attr, &all)
    var actions = posix_spawn_file_actions_t(nil as OpaquePointer?)
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    for fd: Int32 in [0, 1, 2] {
        posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0)
    }
    let argv: [UnsafeMutablePointer<CChar>?] = [strdup(exe), strdup("_idle-reaper"), nil]
    defer { argv.forEach { free($0) } }
    var pid = pid_t()
    if posix_spawn(&pid, exe, &actions, &attr, argv, environ) == 0 {
        engine.registerIdleReaper(pid: pid)
    }
}

// MARK: - main

/// Removes `--color X` / `--color=X` (anywhere before `--`) from the arguments.
func extractColorFlag(_ args: [String]) throws -> (ColorMode?, [String]) {
    var result: [String] = []
    var mode: ColorMode?
    var i = 0
    while i < args.count {
        let a = args[i]
        if a == "--" {
            result.append(contentsOf: args[i...])
            break
        }
        var value: String?
        if a == "--color" {
            guard i + 1 < args.count else { throw SimleaseError.usage("--color needs auto, always or never") }
            value = args[i + 1]
            i += 1
        } else if a.hasPrefix("--color=") {
            value = String(a.dropFirst("--color=".count))
        }
        if let value {
            guard let m = ColorMode(rawValue: value.lowercased()) else {
                throw SimleaseError.usage("bad --color '\(value)' (use auto, always or never)")
            }
            mode = m
        } else {
            result.append(a)
        }
        i += 1
    }
    return (mode, result)
}

func main() -> Int32 {
    let env = ProcessInfo.processInfo.environment
    let colorFlag: ColorMode?
    let args: [String]
    do {
        (colorFlag, args) = try extractColorFlag(Array(CommandLine.arguments.dropFirst()))
    } catch {
        fail("\(error)", code: 2)
    }
    out = Style.resolve(flag: colorFlag, environment: env, isTTY: isatty(STDOUT_FILENO) == 1)
    err = Style.resolve(flag: colorFlag, environment: env, isTTY: isatty(STDERR_FILENO) == 1)

    let argv = args[...]
    guard let command = argv.first else {
        print(out.help(usage))
        return 2
    }
    let rest = argv.dropFirst()

    // Per-command help: `simlease <command> --help` (only before `--` for run).
    let beforeTerminator = rest.prefix { $0 != "--" }
    if beforeTerminator.contains("--help") || beforeTerminator.contains("-h") {
        let name = command == "ls" ? "list" : command
        if let help = commandHelp[name] {
            print(out.help(help))
            return 0
        }
    }
    // help and version never touch the state directory.
    switch command {
    case "help", "--help", "-h":
        print(out.help(usage))
        return 0
    case "version", "--version":
        print(version)
        return 0
    default:
        break
    }
    let engine = Simlease(store: LeaseStore(directory: LeaseStore.defaultDirectory()))
    engine.onWarning = { warn($0) }
    engine.onWait = { snapshot, waited in
        note("\(err.yellow("waiting for a simulator slot")) (\(TimeSpan.formatElapsed(waited)) so far): \(snapshot.describe())")
    }

    do {
        switch command {
        case "acquire":
            let args = try Args(rest, valued: acquireOptions, flags: acquireFlags)
            guard args.positionals.isEmpty, args.rest.isEmpty else { throw SimleaseError.usage("unexpected arguments") }
            let leases = try engine.acquire(try parseAcquire(args, defaultTTL: 2 * 3600, pid: nil), count: try parseCount(args))
            for lease in leases { print(lease.udid) }

        case "run":
            let args = try Args(rest, valued: acquireOptions.union(["cooldown"]), flags: acquireFlags)
            guard args.positionals.isEmpty else {
                throw SimleaseError.usage("put the command after --, e.g. simlease run --agent x -- xcodebuild ...")
            }
            return try runCommand(engine, args)

        case "release":
            let args = try Args(rest, valued: ["agent", "cooldown"], flags: ["shutdown"])
            let shutdown = args.flags.contains("shutdown")
            let cooldown = try parseCooldown(args)
            if let agent = args.options["agent"] {
                guard args.positionals.isEmpty else { throw SimleaseError.usage("give either <udid> or --agent, not both") }
                let released = try engine.release(agent: agent, shutdown: shutdown, cooldown: cooldown)
                if released.isEmpty { note("'\(agent)' holds no leases") }
                for l in released { note("released \(l.udid) (\(l.name))") }
            } else {
                guard args.positionals.count == 1 else { throw SimleaseError.usage("usage: simlease release <udid> | --agent <name>") }
                let udid = args.positionals[0]
                if let l = try engine.release(udid: udid, shutdown: shutdown, cooldown: cooldown) {
                    note("released \(l.udid) (\(l.name), was '\(l.agent)')")
                } else {
                    note("\(udid) was not leased")
                }
            }

        case "renew":
            let args = try Args(rest, valued: ["ttl"], flags: [])
            guard args.positionals.count == 1 else { throw SimleaseError.usage("usage: simlease renew <udid> [--ttl 2h]") }
            var ttl: TimeInterval?
            if let t = args.options["ttl"] {
                guard let parsed = TimeSpan.parse(t) else { throw SimleaseError.usage("bad --ttl '\(t)'") }
                ttl = parsed
            }
            let l = try engine.renew(udid: args.positionals[0], ttl: ttl)
            note("\(l.udid) renewed, expires in \(TimeSpan.format(l.expiresAt.timeIntervalSinceNow))")

        case "list", "ls":
            let args = try Args(rest, valued: [], flags: ["json"])
            let leases = try engine.list()
            if args.flags.contains("json") {
                let data = try LeaseStore.encoder.encode(leases)
                print(String(decoding: data, as: UTF8.self))
            } else {
                printTable(leases)
            }

        case "devices":
            let args = try Args(rest, valued: ["model", "runtime"], flags: ["json", "all", "no-physical"])
            guard args.positionals.isEmpty, args.rest.isEmpty else { throw SimleaseError.usage("unexpected arguments") }
            let report = try engine.devices(DevicesQuery(model: args.options["model"], runtime: args.options["runtime"],
                                                         includeUnavailable: args.flags.contains("all"),
                                                         includePhysical: !args.flags.contains("no-physical")))
            if args.flags.contains("json") {
                print(String(decoding: try LeaseStore.encoder.encode(report), as: UTF8.self))
            } else {
                printDevices(report)
            }

        case "status":
            let args = try Args(rest, valued: [], flags: ["json"])
            let report = try engine.status()
            if args.flags.contains("json") {
                let data = try LeaseStore.encoder.encode(report)
                print(String(decoding: data, as: UTF8.self))
            } else {
                printStatus(report)
            }

        case "gc":
            let args = try Args(rest, valued: [], flags: ["prune-clones", "shutdown-idle", "no-slim"])
            let report = try engine.gc(pruneClones: args.flags.contains("prune-clones"),
                                       shutdownIdle: args.flags.contains("shutdown-idle"),
                                       slim: !args.flags.contains("no-slim"))
            for l in report.reaped { print("reclaimed lease \(l.udid) ('\(l.agent)')") }
            for l in report.deletedDevices { print("reclaimed lease \(l.udid) ('\(l.agent)'): simulator was deleted") }
            for (u, n) in report.deletedClones { print("deleted clone \(u) (\(n))") }
            for (u, n) in report.shutDownClones { print("shut down idle clone \(u) (\(n))") }
            for (u, n) in report.slimmedClones { print("slimmed idle clone \(u) (\(n))") }
            for (u, n) in report.idleShutDown { print("shut down clone \(u) (\(n)), idle longer than idleShutdown") }
            for e in report.errors { warn(e) }
            if report.reaped.isEmpty && report.deletedDevices.isEmpty && report.deletedClones.isEmpty && report.shutDownClones.isEmpty
                && report.slimmedClones.isEmpty && report.idleShutDown.isEmpty {
                print("nothing to clean")
            }
            if !report.errors.isEmpty { return 1 }

        case "history":
            let args = try Args(rest, valued: ["agent", "since", "limit"], flags: ["json"])
            guard args.positionals.isEmpty, args.rest.isEmpty else { throw SimleaseError.usage("unexpected arguments") }
            var since: Date?
            if let s = args.options["since"] {
                guard let t = TimeSpan.parse(s) else { throw SimleaseError.usage("bad --since '\(s)' (use 30m, 24h, 7d)") }
                since = Date().addingTimeInterval(-t)
            }
            let json = args.flags.contains("json")
            var limit: Int? = json ? nil : 50
            if let l = args.options["limit"] {
                guard let n = Int(l), n > 0 else { throw SimleaseError.usage("bad --limit '\(l)'") }
                limit = n
            }
            _ = try engine.list()  // reclaims dead leases first, so they show up as events
            let events = engine.history.query(agent: args.options["agent"], since: since, limit: limit)
            if json {
                print(String(decoding: try LeaseStore.encoder.encode(events), as: UTF8.self))
            } else {
                printHistory(events)
            }

        case "tui", "top":
            let args = try Args(rest, valued: [], flags: [])
            guard args.positionals.isEmpty, args.rest.isEmpty else { throw SimleaseError.usage("unexpected arguments") }
            guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1 else {
                throw SimleaseError.usage("simlease tui needs an interactive terminal; use list / devices / status / history in scripts")
            }
            engine.onWarning = nil
            try TUI(engine: engine, version: version, colors: !(env["NO_COLOR"].map { !$0.isEmpty } ?? false)
                        && colorFlag != .never).run()

        case "_idle-reaper":  // internal: started detached by other commands
            try engine.runIdleReaper()
            return 0

        default:
            throw SimleaseError.usage("unknown command '\(command)'\n\n\(usage)")
        }
    } catch let e as SimleaseError {
        fail(e.description, code: e.exitCode)
    } catch {
        fail("\(error)")
    }
    spawnIdleReaperIfNeeded(engine)
    return 0
}

exit(main())
