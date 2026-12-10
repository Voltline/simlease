# simlease

[English](README.md) · [给 agent 的文档（AGENTS.md）](AGENTS.md)

用租约给多个 AI agent（Claude Code、Gemini CLI、Codex 等）和脚本分配 iOS 模拟器和真机，避免几个进程同时操作同一台设备。

能不能做到不冲突，取决于大家是否都走 simlease：它只是一个约定，不会强制拦截 `xcodebuild` 或 `simctl`。

**不提供 MCP server：CLI 本身就是接口。** 所有命令都能直接在脚本里调用，支持 `--json` 输出，每种失败都有单独的退出码，详见 [AGENTS.md](AGENTS.md)。

要求：macOS 13+，Xcode（用到 `xcrun simctl`，真机需要 `xcrun devicectl`）。当前版本 v0.1.1，状态文件格式以后可能会变。

## 安装

**Homebrew**（从源码编译，需要 Xcode 16 或更高版本）：

```bash
brew install voltline/tap/simlease
```

每次发布正式版后，tap 会自动更新，用 `brew upgrade simlease` 即可升级。

**下载 release**（universal 二进制，Apple 芯片和 Intel 都能用）：

```bash
curl -LO https://github.com/Voltline/simlease/releases/download/v0.1.1/simlease-0.1.1-macos-universal.tar.gz
tar xzf simlease-0.1.1-macos-universal.tar.gz
mkdir -p ~/.local/bin && mv simlease ~/.local/bin/
```

二进制没有公证，如果被 macOS 拦截，执行 `xattr -d com.apple.quarantine ~/.local/bin/simlease`。release 里附带 `.sha256` 文件，可以用来校验。

**从源码编译**（Swift 6 工具链，无第三方依赖）：

```bash
git clone https://github.com/Voltline/simlease.git && cd simlease
swift build -c release
mkdir -p ~/.local/bin && ln -sf "$PWD/.build/release/simlease" ~/.local/bin/simlease
```

首次使用前配置克隆模板，所有匹配的模拟器都被占用时，就从模板克隆一台。模板本身不会被分配出去，`exclude` 里的设备也不会被分配（包括 `--udid` 指定的情况，见下文）：

```bash
cat > ~/Library/Application\ Support/simlease/config.json <<'EOF'
{
  "template": "<要克隆的模拟器的 UDID 或完整名称>",
  "exclude": ["My Screenshots iPhone"]
}
EOF
```

`template` 可以填 UDID，也可以填模拟器的完整名称。克隆出来的设备名称以 `simlease-` 开头。

其他可选字段：

| 字段 | 含义 | 默认 |
| --- | --- | --- |
| `reservedGB` | 给系统和其他程序预留的内存 | max(8 GB, 内存的 25%) |
| `cpuBudget` | CPU 预算（单位：大致一个性能核心） | 性能核心数 ÷ 2 |
| `cost` | 每台模拟器的估算开销：`{"slimGB":1.2,"slimCPU":0.4,"fullGB":3.0,"fullCPU":1.0}`，可只写一部分 | 括号里的值 |
| `maxBooted` | 同时启动的台数硬上限（在预算之外再加一道限制） | 不限 |
| `slimClones` | 克隆后是否自动用 simslim 裁剪 | `true` |
| `idleShutdown` | simlease 克隆空闲多久后自动关机：`"3m"`、`"90s"`、`600`（秒）；`"never"`、`"0"` 或 `null` 表示不关机。环境变量 `SIMLEASE_IDLE_SHUTDOWN` 优先于配置 | `"3m"` |

## 并发预算与裁剪

simlease 不按台数，而是按估算开销限制同时启动的模拟器：所有已启动模拟器（包括不归 simlease 管的）的开销之和不能超过内存预算（物理内存 − `reservedGB`）和 CPU 预算。用 [simslim](https://github.com/MobAI-App/simslim) 裁剪过的模拟器（禁用了一半以上的后台 daemon）按 slim 开销算，其余（未裁剪、或状态未知）按 full 开销算。16 GB 内存、4 个性能核心的机器预算是 8 GB / 2 CPU，大约能同时跑 5 台裁剪过的或 2 台未裁剪的。机器空闲时总是允许启动一台。

- simslim 是第三方工具，属于**可选**依赖：它会禁用模拟器里不必要的后台 daemon，显著降低内存和 CPU 占用。没装 simslim 时 simlease 照常工作，只是所有模拟器都按 full 开销算。不想自动裁剪克隆，就在配置里设 `"slimClones": false`；想完全忽略 simslim，设环境变量 `SIMLEASE_SIMSLIM=` 为空。
- 裁剪状态来自 `simslim list --json`（找 `$SIMLEASE_SIMSLIM`、`$PATH`、`/opt/homebrew/bin`、`/usr/local/bin`；设 `SIMLEASE_SIMSLIM=` 为空可禁用）。结果缓存在状态文件里，5 分钟或遇到状态未知的已启动设备时重新扫描。
- 新克隆出来的设备会立即 `simslim on`（克隆不会继承裁剪状态），失败时打印警告，按未裁剪的设备继续分配。
- `simlease gc` 会裁剪空闲、未裁剪的 simlease 克隆（会重启它们；裁剪期间用 `simlease-gc` 租约占住），`--no-slim` 跳过。不是 simlease 克隆出来的设备永远不会被裁剪。
- `simlease status` 显示预算怎么算出来的、每台已启动模拟器的裁剪状态、估算开销、实测内存（进程树 RSS 之和，共享页会重复计算，只供参考）和占用者，以及排队情况。

分配设备的顺序：先复用已启动、没被租用的设备（克隆优先、裁剪过的优先，不占新预算），然后启动已有设备或克隆新设备。

预算不够时：

- `acquire` 和 `run` 默认会排队等待，先到先得。等待时不占用锁，每隔约 15 秒在 stderr 打印一行，说明当前用量/预算、各台被谁占用、已经等了多久。
- `--wait 10m` 设置最长等待时间，超时以退出码 4 退出；`--no-wait` 立即以退出码 4 返回。
- 排在队首的等待者会把空闲的已启动 simlease 克隆关机来腾出预算（未裁剪的先关）；有人在排队时 `gc --shutdown-idle` 也会这样做。不是 simlease 克隆出来的设备永远不会为此被关机。
- 等待中的进程退出后（包括被 Ctrl-C 中断），它的排队位置会自动清除。

## 空闲克隆自动关机

simlease 克隆的模拟器在租约结束后（release、租约过期、持有进程退出）继续开机，方便马上复用；空闲超过 `idleShutdown`（默认 3 分钟）就自动关机，减少资源占用。期间被重新租出去的，计时清零，下次释放时重新开始。

- 只关 simlease 自己克隆的设备（登记在 `leases.json` 里、名称以 `simlease-` 开头）。模板、`exclude` 里的设备、手动打开的模拟器一律不碰。关机前在锁内再确认一次没有被租出去。
- 没登记空闲开始时间、但已经开着且没被租用的克隆，从 simlease 第一次看到它的时刻开始计时。
- 触发机制：每条 simlease 命令开头的清理步骤都会关掉超时的空闲克隆。另外，只要有被租用的克隆或正在倒计时的空闲克隆，`acquire` / `release` / `run` 等命令结束时会拉起一个分离的后台进程 `simlease _idle-reaper`（独立会话，stdio 指向 /dev/null，状态文件里登记 pid，同一时间只有一个）。它每隔 min(10 秒, idleShutdown) 醒来清理一次：关掉到期的克隆，也能发现持有进程已退出的租约。没东西可看时自己退出。所以即使之后没有任何 simlease 命令运行，到期后最多晚约 10 秒也会关机。不需要 launchd。
- `simlease status` 显示当前生效的 `idleShutdown`，以及每台空闲克隆还剩多久关机。`simlease gc` 会列出因空闲超时被关机的克隆。
- 设为 `"never"` 时恢复以前的行为：克隆一直开着，直到预算不够、有人排队时被关掉。

## 受保护设备与 `--force`

`acquire --udid`（以及 `run --udid`）指定的是模板或 `exclude` 里的设备时，simlease 拒绝分配，以退出码 **5** 退出，不会启动它。确实需要时加 `--force`：

- 即使加了 `--force`，也不会为了给受保护设备腾预算去关别的克隆；预算不够就照常排队或返回 4。
- 租约会记下租借前设备是否开着。模板、或者 simlease 为这个租约启动的非克隆设备，在 release（以及租约过期、所属进程退出被回收）时会关回原来的关机状态；本来就开着的设备不会被关。simlease 自己的克隆释放后保持开机，方便下次复用。

## 命令

```bash
# 租一台模拟器，stdout 只输出 UDID。
# 退出码：用法错误 2；没有匹配设备、没配模板或设备已被租用 3；
#         预算不够且等待超时（或 --no-wait）4；--udid 指定了模板或排除设备（未加 --force）5；
#         --require-unlocked 时设备锁屏 6。冷却中的设备也返回 3
UDID=$(simlease acquire --agent claude --model "iPhone 16 Pro" --runtime iOS-18-4 --ttl 2h)

# 指定 UDID，或者租真机（真机只登记租约，不会启动设备）
simlease acquire --agent gemini --udid 1234ABCD-...      # 模板/排除设备需要 --force
simlease acquire --agent claude --device-kind device --model "iPhone 16 Pro Max"
# 已配对的真机插线（connected）或只连 Wi-Fi（available (paired)，用到时自动建立连接）都能租，优先插线的；
# 未配对或不在线的真机不会分配，只在 simlease devices --all 里显示

# 写明用途（list、devices、history、tui 里显示在 agent 旁边）；一次租多台（要么全租到，要么一台都不租）
simlease acquire --agent eval --purpose "eval smoke run-12" --device-kind device --count 2
# 按配置里的标签挑设备："tags": {"<UDID 或名称>": ["long-eval"]}；带标签的请求不会克隆新模拟器
simlease acquire --agent eval --device-kind device --tag long-eval
# 真机：先检查锁屏，锁着就跳过（指定 --udid 或全部锁着时退出码 6）
simlease acquire --agent eval --device-kind device --udid 0000…-… --require-unlocked
# 冷却：长时间测评后让手机休息，期间不分配；指定 --udid 会等到冷却结束（受 --wait 限制，--no-wait 返回 3）
simlease release 0000…-… --cooldown 20m

# 绑定进程：该进程退出后，租约自动回收
simlease acquire --agent ci --pid $$

simlease renew "$UDID" --ttl 1h
simlease release "$UDID"            # 加 --shutdown 会同时关机
simlease release --agent claude     # 释放这个 agent 名下的全部租约
simlease list                       # 当前租约，加 --json 输出 JSON
simlease devices                    # 本机所有可用模拟器和真机（插线或 Wi-Fi）：机型、系统、状态、裁剪/成本、角色、租约、空闲关机倒计时
simlease devices --model "iPhone 16 Pro" --runtime iOS-18-4 --json   # 过滤；--all 包含不可用的；--no-physical 跳过真机
simlease status                     # 预算、已启动的模拟器、裁剪状态、排队情况（--json）
simlease gc                         # 回收过期、进程已退出、模拟器已被删除的租约，并裁剪空闲克隆
simlease gc --no-slim               # 只回收，不裁剪
simlease gc --prune-clones          # 删除空闲的 simlease 克隆
simlease gc --shutdown-idle         # 把空闲的已启动克隆关机（不删除）
simlease history --since 24h        # 租约历史，最新的在前（--agent 过滤，--limit N，--json）
simlease tui                        # 交互界面：设备、租约、历史一屏看全（别名 simlease top）
# 被外部工具删掉的模拟器（比如清理工具直接删了设备目录，CoreSimulator 在重启前仍会列出它）
# 不会出现在列表里，也不会被分配；挂在上面的租约显示为 deleted / (device deleted)，用 simlease gc 清理

# 预算不够时：默认一直等；最多等 10 分钟；或者立刻返回（退出码 4）
simlease acquire --agent claude --wait 10m
simlease acquire --agent claude --no-wait

# 推荐用法：先租设备，再运行命令，命令结束（包括被 Ctrl-C 中断）后自动释放
simlease run --agent claude --model "iPhone 16 Pro" -- \
  sh -c 'xcodebuild test -scheme App -destination "id=$SIMLEASE_UDID"'
```

- `simlease release` 后克隆保持开机，空闲超过 `idleShutdown` 自动关机；加 `--shutdown` 立即关机。
- 每个子命令都支持 `--help` / `-h`，例如 `simlease acquire --help`。
- 输出只在终端里上色（stdout 和 stderr 分别判断），管道和文件里是纯文本。`--color auto|always|never` 可以指定；`NO_COLOR`、`TERM=dumb`、`SIMLEASE_COLOR=never` 都会关掉颜色。`acquire` 输出的 UDID 和所有 `--json` 输出永远不带颜色。
- 不加 `--model` 时：如果配置了模板，就按模板的机型和系统版本匹配；没有配置模板，任何空闲的 iPhone 模拟器都可能被分到。
- 过期的租约、所属进程已退出的租约（会比对进程启动时间，避免 pid 被复用后误判），在每条命令执行前都会自动清理。
- `run` 的租约绑定在 simlease 自己的进程上，默认 TTL 是 12 小时。
- 状态保存在 `~/Library/Application Support/simlease/leases.json`，读写时持有 `leases.lock` 上的 `flock`。设置 `$SIMLEASE_HOME` 可以换成别的目录。
- simlease 只会删除它自己克隆、名称以 `simlease-` 开头并且已登记在 `leases.json` 里的模拟器，其他模拟器一律不动。

## 交互界面 `simlease tui`

`simlease tui`（或 `simlease top`）在一个屏幕里显示所有设备、租约和最近的历史，每 2 秒刷新一次（真机每 10 秒在后台刷新）。不需要额外安装任何东西，只能在交互终端里运行；脚本照常用上面的命令。

| 键 | 作用 |
| --- | --- |
| ↑↓ / j k，PgUp PgDn，g G | 移动选择 |
| Tab，1 2 3 | 切换 Devices / Leases / History |
| Enter | 展开或收起详情面板 |
| r | 释放选中的租约。持有者可能还在用（进程还活着，或者没登记 pid）时先确认，历史里记为 `force-released` |
| e / + | 续期（输入新的 TTL，直接回车沿用原来的）/ 延长 1 小时 |
| b / s | boot / shutdown 选中的模拟器。只能操作未被租用的模拟器；模板不允许 boot，exclude 设备要二次确认，boot 会检查预算和排队，shutdown 需要确认 |
| c | 列出失效租约（模拟器已删除、持有进程已退出、已过期）并确认后清理。不做裁剪，也不删除克隆 |
| / | 搜索名称、机型、agent、UDID |
| f t a | 按类型、状态（已租用 / 已启动 / 空闲 / 有问题）、agent 过滤；Esc 清空所有过滤 |
| p，Ctrl-L | 暂停自动刷新，立即刷新 |
| ?，q | 帮助，退出 |

所有操作都走和 CLI 一样的锁和规则，打开 TUI 时 agent 可以照常工作。

## 租约历史

每次租约变化都会追加写入 `leases.json` 旁边的 `history.jsonl`：`acquired`、`released`、`renewed`、`reclaimed`（过期、进程已退出、设备已删除）和 `force-released`。只保留最近 30 天，最多 5000 条。`simlease history` 查看；`--json` 输出 `[{time, event, agent, udid, name, kind, ttl, pid, heldFor, detail}]`，最新的在前。TUI 的 History 页还会显示最近 24 小时谁占用设备最久。

## 给 agent 的一句话

完整的规则、JSON 格式、退出码处理和可以直接贴进 `CLAUDE.md` / `GEMINI.md` 的说明见 [AGENTS.md](AGENTS.md)。简单说：

> 需要模拟器或真机时，不要直接选设备，用 `simlease run --agent <你的名字> [--model …] -- <命令>`，在命令里通过 `$SIMLEASE_UDID` 取得设备 UDID；如果必须分步操作，就先 `simlease acquire --agent <名字>`，用完再 `simlease release <UDID>`。

## 开发

```bash
swift build
swift test   # 测试用假的 simctl、simslim 和时钟，不会启动真实模拟器
```

## 许可证

[MIT](LICENSE)
