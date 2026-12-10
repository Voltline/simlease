# simlease: guide for AI agents

simlease hands out iOS simulators and physical devices under leases, so several agents and scripts on one Mac never drive the same device. This file is the complete reference an agent needs. There is no MCP server; call the CLI.

Install: `brew install voltline/tap/simlease` (or see the README). Check with `simlease --version`.

## Rules

1. **Never pick a simulator yourself.** Do not use `booted`, a hard-coded UDID, `simctl list | head`, or `-destination 'name=…'`. Always get a UDID from simlease.
2. **Prefer `simlease run`.** It leases, runs your command with `$SIMLEASE_UDID`, and releases even on Ctrl-C or crash.
3. **If you use `acquire`, always `release`.** Pass `--pid $$` (or your long-lived process id) so the lease is reclaimed if you die, and keep `--ttl` short.
4. **Use a stable `--agent` name** (e.g. `claude`, `gemini`, `codex-<task>`) so humans can see who holds what and `release --agent` can clean up.
5. **Only touch the device you leased.** Do not shut down, erase, delete or slim simulators you did not lease. Do not `--force` the template or an excluded device unless a human told you to.
6. **Do not boot extra simulators** outside simlease; they count against the shared memory/CPU budget.

## Commands

```bash
simlease run --agent NAME [--model "iPhone 16 Pro"] [--runtime iOS-18-4] [--ttl 12h] [--wait 10m|--no-wait] -- CMD ARGS…
simlease acquire --agent NAME [--model M] [--runtime R] [--udid X] [--device-kind sim|device]
                 [--purpose "what for"] [--count N] [--tag T] [--require-unlocked]
                 [--ttl 2h] [--pid N] [--wait 10m|--no-wait] [--force]     # stdout: the UDID only
simlease release UDID [--shutdown] [--cooldown 20m]   # idempotent; --cooldown rests the device
simlease release --agent NAME             # everything NAME holds
simlease renew UDID [--ttl 2h]
simlease list [--json]                    # active leases
simlease devices [--model M] [--runtime R] [--all] [--no-physical] [--json]
simlease status [--json]                  # budget, booted simulators, queue
simlease gc [--no-slim]                   # reclaim dead leases, incl. leases on deleted simulators
simlease history [--agent NAME] [--since 24h] [--limit N] [--json]   # lease events, newest first
simlease <command> --help
```

- `--model` matches the device type ("iPhone 16 Pro") or exact name. `--runtime` accepts `iOS-18-4` or `"iOS 18.4"`. Matching is case-insensitive, and spaces, dots, dashes and underscores are interchangeable.
- Without `--model`, simlease uses the configured template's model and OS (or any iPhone).
- Durations: `90s`, `30m`, `2h`, `1d`. Default TTL is 2h for `acquire` and 12h for `run`.
- Progress and diagnostics go to **stderr**. `acquire` prints only the UDID on **stdout**.
- **No color in pipes.** Human-readable output is colored only when that stream is a terminal (stdout and stderr are checked separately), so captured output (`$(…)`, pipes, files, agent tool calls) is plain text. `acquire`'s UDID and every `--json` output are never colored, even with `--color always`. To be explicit: `--color never`, `SIMLEASE_COLOR=never` or `NO_COLOR=1`.
- While waiting for budget, simlease prints a line to stderr about every 15 s; that is normal, not an error.

## Exit codes and what to do

| Code | Meaning | What to do |
| --- | --- | --- |
| 0 | Success | Continue. |
| 1 | Unexpected error (simctl failed, corrupt state) | Report stderr to the human; do not retry in a loop. |
| 2 | Usage error | Fix the arguments (`simlease <cmd> --help`). |
| 3 | No matching device, no template configured, or the `--udid` device is already leased / template booted / cooling down | Relax `--model`/`--runtime`, check `simlease devices`, or ask the human to configure a template. For an already-leased `--udid`, pick another device or wait; never take it over. |
| 4 | Budget full and `--wait` timed out (or `--no-wait`) | Retry later with a longer `--wait`, or wait without a limit (the default). Do not shut down other simulators to make room. |
| 5 | `--udid` named the template or an excluded device | Drop `--udid` and let simlease choose. Use `--force` only if a human explicitly asked. |
| 6 | `--require-unlocked` and the device is locked | Ask the human to unlock the phone (and keep it unlocked), then retry. Do not loop. |

- Always pass `--purpose` with what you are doing (e.g. `"unit tests FooTests"`), so humans can see it.
- Before launching an app on a physical device, lease it with `--require-unlocked`.
- `--count N` leases N devices all or none; `run --count N` sets `SIMLEASE_UDIDS`.

With `simlease run`, a code of 2–6 before your command starts comes from simlease (stderr starts with `simlease:`). Once the command has run, the exit code is the command's own (128+N if killed by signal N).

## JSON formats

Dates are ISO 8601 (UTC). Fields that are unknown or not applicable are omitted.

`simlease list --json`: an array of leases.

```json
[
  {
    "udid": "6C1D2B9A-…", "kind": "sim", "name": "simlease-iPhone 16 Pro-3F2A1B",
    "agent": "claude", "pid": 4242, "pidStartedAt": 1790000000.5,
    "startedAt": "2026-01-01T10:00:00Z", "expiresAt": "2026-01-01T12:00:00Z", "ttl": 7200,
    "restoreShutdown": true
  }
]
```

`kind` is `sim` or `device`. `restoreShutdown` means simlease will shut the device back down on release. `deviceMissing: true` (also in `status --json`) means the simulator was deleted outside simlease; `simlease gc` reclaims the lease. Deleted simulators are never handed out; `acquire --udid` of one exits 3.

`simlease devices --json`:

```json
{
  "devices": [
    {
      "kind": "sim", "udid": "6C1D2B9A-…", "name": "simlease-iPhone 16 Pro-3F2A1B",
      "model": "iPhone 16 Pro", "runtime": "iOS 18.4", "state": "Booted", "isAvailable": true,
      "slim": true, "cost": {"gb": 1.2, "cpu": 0.4},
      "role": "clone", "leasedBy": "claude", "leaseExpiresAt": "2026-01-01T12:00:00Z",
      "shutdownAt": "2026-01-01T10:05:00Z"
    }
  ],
  "physicalError": "…only present if devicectl failed…"
}
```

- `role`: `template` and `excluded` are never handed out automatically; `clone` was made by simlease; `normal` is any other simulator.
- `slim`: true = slimmed with simslim, false = stock, absent = unknown (counted as full cost).
- `shutdownAt`: for an idle clone, when it will be shut down automatically.
- `state: "Deleted"` (with `isAvailable: false`): a lease is still held on a simulator that no longer exists. Deleted simulators without a lease are not listed.
- For physical devices (`kind: "device"`), `cost`/`slim` are absent and `state` is the state `devicectl list devices` shows: `connected` (tunnel up, e.g. cabled), `available (paired)` (paired, reachable over Wi-Fi, tunnel opens on demand), or `unavailable` / `available (unpaired)` (`isAvailable: false`, only with `--all`).

`simlease status --json`:

```json
{
  "capacity": {
    "memoryBudgetGB": 8, "cpuBudget": 2, "maxBooted": 4, "simslim": true, "idleShutdown": 180,
    "explanation": ["memory: 16 GB RAM − 8.0 GB reserved … = 8.0 GB", "…"],
    "booted": [
      {"udid": "…", "name": "…", "leasedBy": "claude", "isClone": true, "slim": true,
       "cost": {"gb": 1.2, "cpu": 0.4}, "measuredMB": 1650, "shutdownAt": "…"}
    ],
    "waiting": 0
  },
  "leases": [ /* same as list --json */ ],
  "waiters": [{"id": "…", "agent": "gemini", "pid": 4343, "since": "…", "lastSeen": "…"}]
}
```

Capacity used = sum of `booted[].cost`. `maxBooted` and `idleShutdown` (seconds) are absent when not set or disabled.

`simlease history --json`: an array of events, newest first.

```json
[
  {"time": "2026-01-01T12:00:00Z", "event": "released", "agent": "claude", "udid": "6C1D2B9A-…",
   "name": "simlease-iPhone 16 Pro-3F2A1B", "kind": "sim", "heldFor": 7200}
]
```

`event` is `acquired`, `released`, `renewed`, `reclaimed` (`detail`: `expired`, `process exited` or `device deleted`) or `force-released` (someone else released it, e.g. a human in `simlease tui`; `detail`: `by tui`). `acquired`/`renewed` carry `ttl` (and `pid` for acquired); the others carry `heldFor` in seconds.

`simlease tui` is an interactive view for humans; never run it from an agent (it exits 2 without a terminal).

## Recipes

Run tests on a leased simulator:

```bash
simlease run --agent claude --model "iPhone 16 Pro" -- \
  sh -c 'xcodebuild test -scheme App -destination "id=$SIMLEASE_UDID"'
```

Several steps on one device:

```bash
UDID=$(simlease acquire --agent claude --model "iPhone 16 Pro" --ttl 1h --pid $$) || exit $?
trap 'simlease release "$UDID"' EXIT
xcodebuild build -scheme App -destination "id=$UDID" -derivedDataPath build
xcrun simctl install "$UDID" build/Build/Products/Debug-iphonesimulator/App.app
xcrun simctl launch "$UDID" com.example.App
```

Do not block forever when the machine is busy:

```bash
UDID=$(simlease acquire --agent claude --wait 15m) || {
  rc=$?
  [ $rc -eq 4 ] && echo "simulators busy, try again later" >&2
  exit $rc
}
```

Long job: renew before the TTL runs out with `simlease renew "$UDID" --ttl 1h`.

Physical device (lease registration only; you still install with `devicectl`/`xcodebuild`). Paired devices on Wi-Fi can be leased too; cabled (`connected`) ones are picked first:

```bash
UDID=$(simlease acquire --agent claude --device-kind device --model "iPhone 15 Pro" --pid $$)
```

See what is available before choosing a model: `simlease devices --json`.

## Snippet for CLAUDE.md / GEMINI.md / AGENTS.md

```markdown
## iOS simulators and devices
This Mac is shared by several agents. Always get simulators/devices through `simlease`:
- Run device work as `simlease run --agent <your-name> [--model "<device type>"] -- <command>`; use `$SIMLEASE_UDID` inside the command.
- For multi-step work: `UDID=$(simlease acquire --agent <your-name> --pid $$ --ttl 1h)`, then `simlease release "$UDID"` when done.
- Never use `booted`, a hard-coded UDID, or boot/shut down/erase simulators you did not lease.
- Exit 4 = machine busy (retry later or wait longer); exit 5 = you asked for a protected device (drop `--udid`); exit 3 = no match (check `simlease devices`).
- `simlease <command> --help` and `simlease devices` describe everything else.
```
