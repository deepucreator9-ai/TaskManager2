# Task Manager 2.0

A zero-dependency, 30–60 FPS terminal system & network watchdog for Windows, written in PowerShell 7 with an inline-compiled C# Win32 engine.

Windows Task Manager shows you surface-level CPU and RAM numbers while hiding the things that actually matter: which `.exe` is talking to which remote server right now, how many KB/s each PID is pushing, what quietly registered itself to survive a reboot, and how to freeze or cut off a process without digging through four different Control Panel windows. This replaces that with one keyboard-driven terminal dashboard.

No NuGet packages. No precompiled third-party `.dll` blobs. Just readable `.cs` and `.ps1` files compiled in memory on launch.

---

## Features

- **Per-Core CPU & RAM Deck:** Live per-core sparklines and physical memory bar.
- **Disk & Network Sparklines:** Raw physical drive Read/Write MB/s and total live RX/TX KB/s.
- **Process Explorer (`1`):** Per-PID CPU%, RAM, Disk R/s & W/s, ETW Network RX/TX, thread count, and suspended state.
- **Live Socket Map (`2`):** Every active IPv4 TCP socket mapped to its owning PID, `.exe` name, remote `IP:Port`, async reverse-DNS hostname, connection state, and PID bandwidth.
- **Persistence Watcher (`3`):** Continuously diffs Registry `Run`/`RunOnce`/`WOW64` keys, User & All-Users Startup folders, non-Microsoft Scheduled Tasks, and WMI Permanent Event Consumers (`root\subscription`). Flags `NEW`, `MOD`, and `DEL` changes live.
- **Process Inspector (`I` or `Enter`):** Bottom drawer showing the full `.exe` path and active outbound endpoints for the selected PID.
- **One-Key Enforcement:** Suspend (`S`), Resume (`R`), Force Kill (`X`), Reveal `.exe` in Explorer (`E`), or add an immediate Windows Defender Firewall outbound block rule (`B`).

---

## How It Works Fundamentally

If you try to build a 60 FPS monitor using normal PowerShell cmdlets (`Get-CimInstance`, `Get-NetTCPConnection`, `Get-Process`), it will crawl at 3–5 FPS and stutter on every keypress. WMI/CIM calls routinely take 50–150ms each, and PowerShell cannot safely receive raw high-frequency Win32 callbacks on arbitrary OS threads.

To avoid that, Task Manager 2.0 splits the work across three decoupled layers:

### 1. Native Win32 Engine (`Native/*.cs`)
On startup, `TaskManager2.ps1` compiles four C# files into memory once via `Add-Type` and starts three background systems:

- **Direct Win32 Telemetry Loop (`TelemetryEngine.cs`):** Runs on a background `.NET` `Task` (default every 500ms, or 250ms with `-PollMs 250`). It bypasses WMI completely and calls OS APIs directly:
  - `ntdll.dll!NtQuerySystemInformation` (Info Class 8) for per-core CPU times (~0.05ms).
  - `kernel32.dll!GlobalMemoryStatusEx` for RAM usage.
  - `kernel32.dll!DeviceIoControl` (`IOCTL_DISK_PERFORMANCE`) on `\\.\PhysicalDrive0..3` for raw disk throughput, automatically falling back to summing `GetProcessIoCounters` if drive handles are blocked.
  - `iphlpapi.dll!GetExtendedTcpTable` for the live IPv4 PID-to-socket table (<1ms).
  - `ntdll.dll!NtSuspendProcess` and `NtResumeProcess` for true process freezing (something PowerShell has no built-in cmdlet for).
  - Swaps a single `volatile TelemetrySnapshot` object reference atomically so the UI thread never locks or waits on collection.

- **Zero-Dependency Kernel ETW Monitor (`EtwNetworkMonitor.cs`):** `GetExtendedTcpTable` only tells you *who* has a socket open, not *how much data* they are sending. Rather than pulling in external libraries, this module P/Invokes `advapi32.dll` (`StartTraceW`, `OpenTraceW`, `ProcessTrace`) to open a private real-time session (`TaskManager2_NetETW`) with `EVENT_TRACE_SYSTEM_LOGGER_MODE` and `EVENT_TRACE_FLAG_NETWORK_TCPIP`.
  - It aggregates TCP/UDP Send and Receive byte counts per PID into `ConcurrentDictionary<int, long>` buckets on a dedicated long-running thread.
  - Because Windows network kernel events often fire inside DPCs where the standard event header `ProcessId` is `-1`, it reads the true owning PID straight from `UserData` offset `0` and payload size from offset `4`.

- **Async Reverse-DNS Worker Pool (`DnsResolver.cs`):** Calling DNS lookup synchronously freezes any UI for seconds whenever an IP has no PTR record. Unseen remote IPs are pushed into a `ConcurrentQueue<string>` drained by 3 background async workers with a hard `1200ms` timeout. Loopback (`127.0.0.1`) and private/LAN ranges (`10.x`, `172.16-31.x`, `192.168.x`) are resolved immediately from memory without touching the network.

### 2. Isolated Persistence Runspace (`Modules/Persistence.psm1`)
Querying Scheduled Tasks and WMI `root\subscription` is slow. Putting that inside the render loop would tank the framerate every few seconds. Instead, `Persistence.psm1` spawns a separate background PowerShell Runspace communicating through a `[hashtable]::Synchronized` store. It baselines all four persistence surfaces on boot, rescans every 10 seconds (or immediately when you press `U`), and pushes diffs to the UI without dropping a frame.

### 3. Double-Buffered ANSI Render Loop (`TaskManager2.ps1` + `Modules/UiRenderer.psm1`)
The main thread only does three things: reads the latest immutable snapshot, drains `[Console]::KeyAvailable` without blocking, and builds the entire screen inside one `[System.Text.StringBuilder]` using 24-bit ANSI escape codes and box-drawing characters inside the terminal's alternate screen buffer (`\e[?1049h`). Flushing the whole frame in a single `[Console]::Write()` eliminates flicker and holds 30–60 FPS cleanly.

---

## Project Structure

```text
TaskManager2/
├── TaskManager2.ps1              # Entry point, C# compilation, main render/input loop
├── Native/
│   ├── Models.cs                 # TelemetrySnapshot, ProcessEntry, TcpEntry
│   ├── DnsResolver.cs            # Non-blocking rDNS worker pool + LAN cache
│   ├── EtwNetworkMonitor.cs      # Raw Win32 ETW TCP/UDP per-PID byte tracker
│   └── TelemetryEngine.cs        # Win32 CPU, RAM, Disk IOCTL, Sockets, Suspend/Resume
└── Modules/
    ├── Theme.psm1                # 24-bit ANSI palette, sparklines, ANSI-safe padding
    ├── Persistence.psm1          # Background Runspace persistence differ
    ├── Actions.psm1              # Keybinds, live search, sort, process & firewall actions
    └── UiRenderer.psm1           # Framed TUI layout + Inspector drawer
```

---

## Bugs We Hit & Fixed While Building This

Real problems that actually broke the app during development and how they were patched:

1. **PowerShell Pipeline Unrolling `Queue<double>` (`InvalidOperation: [System.Double] does not contain a method named 'Dequeue'`)**
   - *Cause:* `System.Collections.Generic.Queue<double>` implements `IEnumerable`. When `New-ZeroQueue` ended with `return $q`, PowerShell automatically unrolled the queue into an array of 40 raw `[double]` values. On frame 1, calling `.Dequeue()` crashed because the object was no longer a `Queue`.
   - *Fix:* Used `Write-Output -NoEnumerate $q`, allocated `$coreHist` as a strongly typed `[Queue[double][]]`, and wrapped `Get-VisibleRows` in `@(...)` so 0- or 1-row tables don't collapse into `$null` or a bare object.

2. **3-Argument `[Math]::Max()` Crash + Slow Pipeline in Render Loop**
   - *Cause:* `UiRenderer.psm1` originally calculated sparkline auto-scaling using `[Math]::Max(50.0, ($rx | Measure-Object ...), ($tx | Measure-Object ...))`. .NET's `Math.Max` only accepts 2 arguments, and running `Measure-Object` 60 times a second wastes CPU.
   - *Fix:* Replaced both with plain `foreach` max-scans directly over the history queues.

3. **Unapproved Verb Warnings on Module Load**
   - *Cause:* Helper functions like `Clamp-Plain`, `Pad-AnsiRight`, and `Render-TM2Frame` don't use PowerShell's official verb list, spamming yellow warnings before the TUI loaded.
   - *Fix:* Loaded modules with `Import-Module ... -Force -DisableNameChecking`.

4. **Bottom-Row Terminal Auto-Scroll Jitter**
   - *Cause:* Writing characters all the way to the final column (`$W`) of the final row (`$H`) triggers Windows Terminal's line-wrap scroll, shifting the top border off-screen every frame.
   - *Fix:* Clamped the footer hotkey bar to `$W - 1` columns and omitted the trailing newline.

5. **ANSI Color Codes Breaking Box Alignment**
   - *Cause:* Standard `.PadRight()` counts invisible `\e[38;2;...m` escape characters as visible text, making right-hand box borders (`│`) shift randomly left whenever colors change.
   - *Fix:* Added `Get-VisibleLength` and `Pad-AnsiRight` in `Theme.psm1` using a compiled regex to measure and truncate strictly by visible glyphs while preserving escape codes.

---

## How to Use It

### Requirements
- Windows 10 or 11
- **PowerShell 7+** (`pwsh`) — Windows PowerShell 5.1 will not work.
- **Windows Terminal** (recommended, minimum **100 columns wide** so the split telemetry deck and 10-column process table fit cleanly).
- **Administrator privileges** (optional to launch, **required** for live ETW per-PID network speed, WMI persistence inspection, protected process paths, and Firewall blocking).

### Launch

Open Windows Terminal (as Administrator for full features) inside the `TaskManager2` folder:

```powershell
# Default: 30 FPS, 500ms telemetry polling, 10s persistence scan
pwsh -File .\TaskManager2.ps1

# High-refresh mode: 60 FPS, 250ms telemetry polling
pwsh -File .\TaskManager2.ps1 -TargetFps 60 -PollMs 250

# Custom persistence interval (e.g., every 30 seconds)
pwsh -File .\TaskManager2.ps1 -PersistIntervalSec 30
```

*Note: The very first launch pauses 1–2 seconds while Roslyn compiles the four `.cs` files into memory. Subsequent launches in the same shell session start instantly.*

### Controls

| Key | Action |
|---|---|
| `1` / `2` / `3` or `Tab` | Switch views: **Processes**, **Sockets**, **Persistence** |
| `↑` / `↓` / `PgUp` / `PgDn` | Navigate rows |
| `/` | Live search filter (type to match process name, PID, IP, hostname, or registry key; `Enter` locks filter, `Esc` clears) |
| `O` | Cycle sort order on Processes tab (`CPU` → `MEM` → `NET` → `DISK` → `PID`) |
| `F` | Toggle filter (`ESTAB` vs `ALL` on Sockets; `ALERTS ONLY` vs `ALL` on Persistence) |
| `I` or `Enter` | Toggle bottom **Inspector Drawer** (shows full `.exe` path & active remote endpoints) |
| `S` | **Suspend** (freeze) selected PID via `NtSuspendProcess` |
| `R` | **Resume** selected PID via `NtResumeProcess` |
| `X` | Force **Kill** selected PID |
| `B` | **Firewall Block** — adds an outbound Windows Firewall block rule for the selected `.exe` *(Admin)* |
| `E` | Open File Explorer pointing directly at the selected process's `.exe` |
| `U` | Force immediate Persistence rescan |
| `Q` | Clean shutdown (stops ETW session, background Runspace, and restores terminal buffer) |

### Undoing Firewall Blocks
Pressing `B` creates outbound Defender Firewall rules prefixed with `TM2_Block_`. To view or remove them later from an elevated PowerShell prompt:

```powershell
# List all rules created by Task Manager 2.0
Get-NetFirewallRule -DisplayName 'TM2_Block_*'

# Remove all of them
Get-NetFirewallRule -DisplayName 'TM2_Block_*' | Remove-NetFirewallRule
```

### Non-Admin Mode
If you launch without Admin, it will not crash. You still get per-core CPU, RAM, per-PID disk I/O, TCP socket maps, async reverse-DNS, Registry/Startup/Task persistence, and control over your own user processes. The header will simply display `USER` and `ADMIN REQUIRED` on ETW and WMI.

---

## Privacy, Access & Control: What This Actually Means

Running a tool like this changes your relationship with your own operating system in four concrete ways:

### 1. Visibility Over Blind Trust
Modern Windows and everyday desktop software are noisy by default—background updaters, telemetry agents, electron wrappers, launcher services, and OEM utilities constantly open outbound connections and register startup hooks. Built-in Task Manager intentionally smooths this over so the OS looks quiet. Mapping `PID → .exe → Remote IP → Hostname → Live KB/s` in real time turns opaque background activity into verifiable facts. If an idle app suddenly pushes 200 KB/s to an unfamiliar endpoint, you see it immediately.

### 2. Catching Silent Persistence
Most users only check the Startup tab in Task Manager, which misses half the places software hides. Watching `Run`/`RunOnce`/`WOW64`, Startup folders, non-Microsoft Scheduled Tasks, and WMI `CommandLineEventConsumer` entries simultaneously exposes software that tries to quietly re-arm itself after installation or updates.

### 3. Unilateral Control Without Friction
Normally, investigating and stopping a suspicious or misbehaving process requires bouncing between Task Manager, Resource Monitor, File Explorer, and Windows Defender Firewall with Advanced Security. Having **Suspend (`S`) → Inspect (`I`) → Block Outbound (`B`) → Kill (`X`)** bound to single keys lets you freeze a process mid-action before it can respawn or finish exfiltrating data, check where its binary actually lives on disk, and cut its network access permanently.

### 4. Local-Only Footprint vs. The Cost of Admin Access
- **Zero external leakage:** Everything runs strictly on your machine. There are no cloud analytics, no GeoIP API calls leaking the IPs your PC connects to, and no opaque compiled binaries. The only network traffic this tool ever generates is standard reverse-DNS PTR lookups to your own configured DNS resolver for public remote IPs already present in your TCP table.
- **Respect the privilege level:** Because the elevated mode uses the same low-level Win32 primitives as EDRs and sysadmin tools (system-wide ETW tracing, `NtSuspendProcess`, WMI `root\subscription`, `netsh advfirewall`), treat the folder like an admin utility—keep it in a user-controlled directory, inspect the source before running elevated, and don't randomly suspend or kill critical Windows system processes (`csrss`, `wininit`, `lsass`, `smss`) unless you want an instant BSOD.
