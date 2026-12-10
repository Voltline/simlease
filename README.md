# simlease

**Lease iOS simulators and devices to concurrent AI agents and scripts, so they stop fighting over the same device.**

[中文说明](README.zh-CN.md) · [Agent guide (AGENTS.md)](AGENTS.md)

When several coding agents (Claude Code, Gemini CLI, Codex, …) and CI scripts share one Mac, they all reach for the same booted simulator, and one agent's `xcodebuild test` wipes another's app. Meanwhile ten booted simulators eat your RAM. simlease is a small CLI that hands out simulators under leases:

- **No collisions**: each simulator (or physical device) is leased to one owner at a time. Leases expire (TTL) or are reclaimed as soon as the owning process exits.
- **Clones on demand**: when every matching simulator is taken, simlease clones a template you choose. It only ever deletes or shuts down its own clones.
- **A resource budget**: simulators are admitted against a memory/CPU budget derived from your hardware. When the budget is full, callers queue first come, first served.
- **Slim simulators**: optionally integrates with [simslim](https://github.com/MobAI-App/simslim) to trim background daemons from clones, so more of them fit.
- **Idle shutdown**: released clones stay warm for quick reuse and are shut down after 3 minutes idle (configurable).

simlease is a convention, not an enforcement layer: it does not intercept `xcodebuild` or `simctl`. It works when everyone asks simlease for a device.

**There is no MCP server: the CLI is the interface.** Every command is scriptable, has `--json` output where it returns data, and uses distinct exit codes; see [AGENTS.md](AGENTS.md).

Requirements: macOS 13+, Xcode (`xcrun simctl`; `xcrun devicectl` for physical devices).

> Status: v0.1.1. The state file format may still change.

## Install

**With Homebrew** (builds from source; needs Xcode 16 or later):

```bash
brew install voltline/tap/simlease
```

The tap is updated automatically when a stable release is published; `brew upgrade simlease` picks it up.

**From a release** (universal binary for Apple silicon and Intel):

```bash
V=0.1.1
curl -LO https://github.com/Voltline/simlease/releases/download/v$V/simlease-$V-macos-universal.tar.gz
curl -LO https://github.com/Voltline/simlease/releases/download/v$V/simlease-$V-macos-universal.tar.gz.sha256
shasum -a 256 -c simlease-$V-macos-universal.tar.gz.sha256
tar xzf simlease-$V-macos-universal.tar.gz
mkdir -p ~/.local/bin && mv simlease ~/.local/bin/
```

The binary is not notarized. If macOS blocks it, run `xattr -d com.apple.quarantine ~/.local/bin/simlease`.

**From source** (Swift 6 toolchain, no dependencies):

```bash
git clone https://github.com/Voltline/simlease.git && cd simlease
swift build -c release
mkdir -p ~/.local/bin && ln -sf "$PWD/.build/release/simlease" ~/.local/bin/simlease
```

Make sure `~/.local/bin` is on your `PATH`.

## Quick start

```bash
# Recommended: lease, run, release automatically (also on Ctrl-C or crash)
simlease run --agent claude --model "iPhone 16 Pro" -- \
  sh -c 'xcodebuild test -scheme App -destination "id=$SIMLEASE_UDID"'

# Step by step
UDID=$(simlease acquire --agent claude --model "iPhone 16 Pro" --ttl 2h)
xcrun simctl install "$UDID" App.app
simlease release "$UDID"

simlease devices   # what is on this Mac, and who holds what
simlease status    # budget, booted simulators, queue
```

## Configuration

`~/Library/Application Support/simlease/config.json` is optional. Set `$SIMLEASE_HOME` to use another directory.

```json
{
  "template": "<UDID or exact name of the simulator to clone>",
  "exclude": ["My Screenshots iPhone"],
  "idleShutdown": "3m"
}
```

| Key | Meaning | Default |
| --- | --- | --- |
| `template` | Simulator to clone when every matching one is leased (UDID or exact name). It is never handed out itself. Without a template, simlease only hands out existing simulators. | none |
| `exclude` | UDIDs or names that are never handed out, e.g. a simulator you use by hand. | `[]` |
| `idleShutdown` | How long a released simlease clone stays booted: `"3m"`, `"90s"`, `600` (seconds). `"never"`, `"0"` or `null` keeps clones booted. `$SIMLEASE_IDLE_SHUTDOWN` overrides it. | `"3m"` |
| `reservedGB` | Memory kept free for macOS, Xcode and builds. | max(8 GB, 25% of RAM) |
| `cpuBudget` | CPU budget, in units of roughly one performance core. | performance cores ÷ 2 |
| `cost` | Estimated cost per booted simulator: `{"slimGB":1.2,"slimCPU":0.4,"fullGB":3.0,"fullCPU":1.0}`. Any field may be omitted. | the values shown |
| `maxBooted` | Optional hard cap on the number of booted simulators, on top of the budget. | none |
| `slimClones` | Slim new clones with simslim when it is installed. | `true` |
| `tags` | Labels per device (UDID or exact name), for `acquire --tag`: `{"<UDID>": ["long-eval"]}`. | none |

## How devices are chosen

1. `--udid X` picks exactly that device. The template and `exclude`d devices are refused (exit 5) unless you add `--force`. Even with `--force`, simlease never shuts down other clones to make room for them, and it shuts them back down on release if it booted them.
2. Otherwise simlease matches `--model` / `--runtime`. Without them it matches the template's model and OS, or any iPhone if there is no template.
3. Among matching unleased simulators it prefers ones already booted (clones first, slim ones first), since they add no cost. Next it boots an existing one, and last it clones the template.

Simulators deleted outside simlease (for example by a cleanup tool) disappear from every listing and are never handed out. When only the device folder is removed, CoreSimulator keeps reporting the simulator until it restarts; simlease checks the folder and treats such a simulator as deleted. A lease left on a deleted simulator shows as `deleted` in `simlease devices` and `(device deleted)` in `simlease list`; `simlease gc` reclaims it.

Physical devices: `--device-kind device` leases a device listed by `xcrun devicectl`. simlease only records the lease; nothing is installed or rebooted. A paired device counts as available whether it is cabled (`connected`) or reachable over Wi-Fi (`available (paired)`, the tunnel opens on demand); cabled devices are preferred. Unpaired or unreachable devices are skipped and only listed with `simlease devices --all`.

- `--require-unlocked` reads the device's lock state first (`devicectl device info lockState`). A locked device is skipped; with `--udid`, or when every match is locked, acquire exits 6. Use it before anything that launches an app, which fails on a locked phone.
- `release --cooldown 20m` (or `run --cooldown 20m`) rests a device after a long benchmark, so a hot phone is not handed straight to the next run. A resting device is skipped; naming it with `--udid` waits until the rest ends (bounded by `--wait`; `--no-wait` exits 3). `simlease devices` shows how long is left. Cooldown applies to physical devices.

## Purpose, several devices, tags

- `--purpose "eval smoke run-12"` says what a lease is for. It is shown next to the agent in `list`, `devices`, `history` and the TUI.
- `--count N` leases N devices at once, all or none: if one cannot be had, the others are released again. `acquire` prints one UDID per line; `run` sets `SIMLEASE_UDIDS` (space-separated) and `SIMLEASE_UDID` (the first).
- `--tag T` picks only devices tagged `T` in config, e.g. `"tags": {"<UDID or name>": ["long-eval"]}`. Matching is case-insensitive; a tagged request never clones a new simulator.

## Resource budget and queueing

Every booted simulator counts against the budget, including ones simlease did not start. A slim simulator costs about 1.2 GB / 0.4 CPU, a full one 3 GB / 1 CPU. On a 16 GB Mac with 4 performance cores the budget is 8 GB / 2 CPU, which fits about 5 slim or 2 full simulators. An idle machine always admits one. `simlease status` shows the numbers and how they were derived.

When a new simulator would exceed the budget:

- `acquire` and `run` wait in a FIFO queue by default and print progress to stderr every ~15 s. `--wait 10m` limits the wait; `--no-wait` fails at once. Both exit 4.
- The caller at the head of the queue shuts down idle simlease clones to make room, stock ones first. Simulators simlease did not clone are never shut down for this.
- A waiter that dies or is interrupted leaves the queue automatically.

## Slim simulators

[simslim](https://github.com/MobAI-App/simslim) is a third-party tool that disables non-essential background daemons inside a simulator, so it uses much less memory and CPU. It is an **optional** dependency: simlease works without it and then counts every simulator at full cost.

When simslim is installed (simlease looks in `$SIMLEASE_SIMSLIM`, `$PATH`, `/opt/homebrew/bin` and `/usr/local/bin`):

- Every new clone is slimmed (`simslim on`) before it is handed out, because clones do not inherit the template's slim state. If slimming fails, simlease warns and continues with a stock clone.
- `simlease gc` slims idle stock clones. This reboots them; `--no-slim` skips it. Simulators simlease did not clone are never slimmed.
- The budget charges slim simulators the slim cost and everything else the full cost. Slim state comes from `simslim list --json` and is only known for simulators that have been booted.

To turn it off, set `"slimClones": false` (clones stay stock; existing slim state is still detected), or set `SIMLEASE_SIMSLIM=` (empty) to ignore simslim entirely.

## Idle shutdown

A released clone stays booted so the next caller gets it instantly. After `idleShutdown` (default 3 minutes) without a lease it is shut down. Reusing it resets the clock.

- Only simlease's own clones are shut down: those registered in the state file and named `simlease-…`. The template, `exclude`d devices and simulators you opened yourself are never touched.
- Every simlease command reclaims what is due. In addition, while a clone is leased or counting down, commands start one detached background process, `simlease _idle-reaper`. It checks every min(10 s, idleShutdown) and exits when nothing is left to watch. Clones are therefore shut down on time even if no other command runs, and leases whose owner was killed are noticed quickly. No launchd agent is needed.
- `simlease status` and `simlease devices` show how long each idle clone has left.

## Commands

| Command | What it does |
| --- | --- |
| `simlease run --agent A [acquire options] -- CMD…` | Lease a device, run `CMD` with `SIMLEASE_UDID` set, and release when it exits. The exit code is `CMD`'s. |
| `simlease acquire --agent A [--model M] [--runtime R] [--udid X] [--device-kind sim\|device] [--ttl 2h] [--pid N] [--wait 10m\|--no-wait] [--force] [--purpose P] [--count N] [--tag T] [--require-unlocked]` | Lease a device; prints only the UDID (one per line with `--count`). `--pid` ties the lease to a process. |
| `simlease release <udid> \| --agent A [--shutdown] [--cooldown 20m]` | End a lease (idempotent). `--cooldown` rests the device. |
| `simlease renew <udid> [--ttl 2h]` | Extend a lease. |
| `simlease list [--json]` | Active leases. |
| `simlease devices [--model M] [--runtime R] [--all] [--no-physical] [--json]` | Every available simulator and device: model, OS, state, slim/cost, role, lease, idle countdown. |
| `simlease status [--json]` | Budget, booted simulators (slim state, estimated cost, measured memory), queue. |
| `simlease gc [--prune-clones] [--shutdown-idle] [--no-slim]` | Reclaim dead leases (expired, owner exited, simulator deleted) and slim idle clones; optionally delete or shut down idle clones. |
| `simlease history [--agent A] [--since 24h] [--limit N] [--json]` | Recent lease events, newest first. |
| `simlease tui` (alias `top`) | Interactive full-screen view of devices, leases and history. |

Every command accepts `--help` and `--color auto|always|never`. Output is colored only on a terminal; `NO_COLOR`, `TERM=dumb` and `SIMLEASE_COLOR=never` turn it off, and `acquire`'s UDID and `--json` output are never colored. Durations look like `90s`, `30m`, `2h`, `1d`.

Example `simlease devices` output:

```
NAME                       UDID      MODEL              OS        STATE      SLIM / COST           ROLE      LEASE
simlease-iPhone 16 Pro-3F  6C1D2B9A  iPhone 16 Pro      iOS 18.4  Booted     slim 1.2GB/0.4cpu     clone     'claude', expires in 1h52m
simlease-iPhone 16 Pro-A1  E04B7C11  iPhone 16 Pro      iOS 18.4  Booted     slim 1.2GB/0.4cpu     clone     idle, shuts down in 2m10s
My Screenshots iPhone      9A3E5F20  iPhone 16 Pro Max  iOS 18.4  Booted     stock 3.0GB/1.0cpu    excluded  -
iPhone 16 Pro              1B2C3D4E  iPhone 16 Pro      iOS 18.4  Shutdown   unknown 3.0GB/1.0cpu  template  -
My iPhone                  00008120  iPhone 15 Pro      iOS 18.3  connected  -                     device    -
```

## Interactive view: `simlease tui`

`simlease tui` (or `simlease top`) shows every device, lease and recent history event on one screen and refreshes every 2 seconds (physical devices every 10 seconds, in the background). It needs nothing beyond simlease itself and runs only in an interactive terminal; scripts keep using the commands above.

```
 simlease 0.1.2   booted 2 · est 2.4/8.0 GB · cpu 0.8/2.0 · queue 0 · idle-off 3m          14:02:31
 [1 Devices]  2 Leases   3 History  kind: all · state: any · agent: any
 ────────────────────────────────────────────────────────────────────────────────────────────────
   NAME                           OS        STATE               SLIM   ROLE      LEASE
 ▸ simlease-iPhone 18 Pro-7A04E1  iOS 27.3  Booted              slim   clone     claude · 1h52m left
   simlease-iPhone 18 Pro-199EE0  iOS 27.3  Booted              slim   clone     idle · off in 2m10s
   iPhone 18 Pro                  iOS 27.3  Shutdown            ?      template
   simlease-staletest             —         deleted             ?      normal    ghost · device deleted ⚠
   My iPhone                      iOS 27.2  available (paired)  —      device    gemini · 40m left
```

| Key | Action |
| --- | --- |
| ↑ ↓ / j k, PgUp PgDn, g G | Move |
| Tab, 1 2 3 | Devices / Leases / History |
| Enter | Show or hide the detail panel |
| r | Release the selected lease. If the holder may still be using it (its process is alive, or it gave no pid), asks first; recorded as `force-released`. |
| e / + | Renew with a new TTL (Enter keeps the old one) / extend by 1 hour |
| b / s | Boot / shut down the selected simulator. Only unleased simulators; the clone template is never booted, excluded devices ask first, booting respects the budget and the queue, and shutdown asks first. |
| c | Clean up dead leases (simulator deleted, holder exited, expired) after listing them. Does not slim or delete clones. |
| / | Search name, model, agent, UDID |
| f t a | Filter by kind, state (leased / booted / idle / problem), agent. Esc clears all filters. |
| p, Ctrl-L | Pause auto-refresh, refresh now |
| ?, q | Help, quit |

Everything goes through the same lock and rules as the CLI, so agents keep working while it is open.

## Lease history

Every lease change is appended to `history.jsonl` next to `leases.json`: `acquired`, `released`, `renewed`, `reclaimed` (expired, process exited, device deleted) and `force-released`. The last 30 days and at most 5000 events are kept. `simlease history` prints them; `--json` gives `[{time, event, agent, udid, name, kind, ttl, pid, heldFor, detail, purpose}]`, newest first. The TUI's History view also shows who held devices longest in the last 24 hours.

### Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Success |
| 1 | Other error (simctl failed, corrupt state, …) |
| 2 | Usage error |
| 3 | No matching device, no template configured, device already leased, template booted, or the device is cooling down |
| 4 | Budget full and the wait timed out, or `--no-wait` |
| 5 | `--udid` names the template or an excluded device (add `--force`) |
| 6 | `--require-unlocked` and the device is locked (or every match is) |

## Files

- `~/Library/Application Support/simlease/leases.json` holds leases, clones, the queue and the slim cache. It is guarded by `flock` on `leases.lock` and written atomically.
- `~/Library/Application Support/simlease/config.json` holds the configuration.
- `~/Library/Application Support/simlease/history.jsonl` holds the lease history (30 days, at most 5000 events).
- `$SIMLEASE_HOME` replaces that directory.

Leases are reclaimed when they expire or their owning process exits. The process start time is compared too, so a reused pid is not mistaken for the original.

## For agents

Point your agents at [AGENTS.md](AGENTS.md). It has the rules, the JSON formats, how to handle each exit code, and a snippet to paste into `CLAUDE.md`, `GEMINI.md` or `AGENTS.md`. The short version:

> Never pick a simulator yourself. Run `simlease run --agent <your-name> [--model …] -- <command>` and use `$SIMLEASE_UDID` inside the command. If you must work step by step, run `simlease acquire --agent <name>`, then `simlease release <udid>` when done.

## Development

```bash
swift build
swift test   # fake simctl / simslim / clock; never boots a real simulator
```

## License

[MIT](LICENSE)
