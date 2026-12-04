<div align="center">

# `[h4xmon]`

`user@host:~# watch -n1 ./sysmon --leet`

**A conky-style live system monitor for the Windows desktop.**
Neon. Translucent. One PowerShell file. Nothing to install.

![platform](https://img.shields.io/badge/platform-Windows-0078D6?style=flat-square)
![powershell](https://img.shields.io/badge/PowerShell-5.1%2B-5391FE?style=flat-square)
![ui](https://img.shields.io/badge/UI-WPF-00FF9C?style=flat-square)
![deps](https://img.shields.io/badge/dependencies-none-FF4FD8?style=flat-square)

</div>

<p align="center"><img src="docs/screenshot.png" width="340" alt="h4xmon running on a Windows 11 desktop"></p>

---

## What it is

`h4xmon` puts a borderless, semi-transparent panel on your desktop that refreshes every second with CPU, memory, disk, network and top-process stats. It sits behind your windows like wallpaper, stays out of the taskbar and Alt+Tab, and draws everything in a green/cyan/pink terminal look with segmented LED bars, scrolling graphs, scanlines and a glow.

It's plain PowerShell plus WPF, both of which ship with Windows. There's no installer, no module to pull from the Gallery and no background service. Copy two files and double-click.

## Features

| Section | What you see |
|---|---|
| **Header** | Big clock, date, hostname, uptime, a fake `user@host:~#` prompt that types itself out, OS name and build |
| **CPU** | Total utilization, model name, cores/threads, live clock speed, process and thread counts, a 60-second graph, and a per-core bar grid (up to 16 columns) |
| **MEM** | Used / total / free, usage bar, commit charge vs. commit limit, a 60-second graph |
| **DISK** | Every fixed, removable and network drive with filesystem, label and a fill bar, plus total read/write throughput, disk activity %, and a dual-series I/O graph |
| **NET** | Live down/up rates, primary adapter name and IPv4, session rx/tx totals, and an auto-scaling graph |
| **TOP** | The busiest *N* processes by CPU or memory, with PID, name, CPU %, working set and an inline usage bar |

Colors follow load: green is normal, amber is warm, red is hot. Drives turn amber at 75% full and red at 90%.

## Quick start

1. Download or clone the repo. Keep `h4xmon.cmd` and `h4xmon.ps1` in the same folder.
2. Double-click **`h4xmon.cmd`**.

That's it. The launcher starts PowerShell hidden, in STA mode, with execution policy bypassed for this one process, so you won't get a console window or have to change any system policy.

> **Downloaded the ZIP?** Windows may tag the files as coming from the internet. If nothing happens when you launch, unblock them first:
> ```powershell
> Get-ChildItem .\h4xmon.* | Unblock-File
> ```

Only one copy runs at a time. Launching again while it's open does nothing.

## Controls

| Input | Action |
|---|---|
| **Left-drag** | Move the panel (position is saved) |
| **Mouse wheel** | Change opacity, 25%–100% |
| **Click the `TOP` header** | Switch process sort between CPU and memory |
| **Right-click** | Open the menu |

The right-click menu has:

- **pin on top**: keep it above other windows instead of behind them
- **sort by cpu / mem**
- **start with windows**: adds or removes a shortcut in your Startup folder
- **reset position**: snap back to the top-right corner of the primary screen
- **exit**

## Options

Pass these through the launcher or straight to the script:

```powershell
h4xmon.cmd -IntervalMs 2000 -TopN 12 -Glow lite
```

| Parameter | Default | Description |
|---|---|---|
| `-IntervalMs` | `1000` | Refresh interval in milliseconds |
| `-TopN` | `8` | Number of processes in the TOP table |
| `-Glow` | `auto` | `full`, `lite`, `off`, or `auto` (see below) |
| `-NoAnim` | off | Turn off bar easing. Values snap instead of sliding. The lightest option. |

### About `-Glow`

A glow effect over the whole panel is nearly free on a GPU, but under software rendering it can eat about a quarter of a CPU core. `auto` checks the WPF render tier and picks:

- **`full`** on hardware-accelerated machines: one glow over the whole panel
- **`lite`** under software rendering (RDP sessions, most VMs): glow on headings only

If you're running it in a VM or over Remote Desktop and it feels heavy, try `-Glow off -NoAnim`.

## Files it creates

Everything lives under `%APPDATA%\h4xmon\`:

| File | Purpose |
|---|---|
| `config.json` | Window position, opacity, pin-on-top and sort order |
| `error.log` | Anything that went wrong, such as a missing performance counter. Each distinct error is logged once per run. |

**Start with Windows** also writes `h4xmon.lnk` into your Startup folder.

To uninstall, untick *start with windows*, exit, and delete the repo folder and `%APPDATA%\h4xmon`.

## Requirements

- Windows 10 or 11 (Server with Desktop Experience should work too)
- Windows PowerShell 5.1, which is built in

No admin rights needed. Some protected system processes won't report CPU time to a standard user, so they show 0.0% in the TOP table. That's expected.

## Troubleshooting

**Nothing appears.** Check `%APPDATA%\h4xmon\error.log`. Then check whether it's already running (look for `powershell.exe` in Task Manager), since a second launch exits quietly. Also make sure the files aren't blocked (see Quick start).

**The panel is off-screen.** A saved position that no longer fits your monitor layout is ignored, and the panel goes back to the top-right corner. If it's still lost, delete `config.json`.

**CPU, disk or thread values stay at 0.** Windows performance counters may be damaged. From an elevated prompt, run `lodctr /R`, then relaunch.

**Network shows the wrong adapter or double counts.** h4xmon counts only adapters that have an IPv4 default gateway, which filters out Hyper-V and WSL virtual switches. Adapters are re-checked about every 10 refreshes, so a VPN or Wi-Fi change shows up within a few seconds.

**Moved the folder and autostart stopped working.** The Startup shortcut points to the script's old path. Untick and re-tick *start with windows*.

## How it works

- **UI.** A borderless, transparent WPF window built from XAML and code. It's marked as a tool window so it stays off Alt+Tab, and it's pushed to the bottom of the z-order whenever it activates, so it behaves like part of the desktop.
- **System stats.** Windows performance counters (`Processor Information`, `Memory`, `PhysicalDisk`, `System`), `Microsoft.VisualBasic.Devices.ComputerInfo` for physical memory, `System.IO.DriveInfo` for volumes, and `NetworkInterface` statistics for traffic.
- **Per-process CPU.** A small C# class, compiled at startup with `Add-Type`, samples `TotalProcessorTime` for every process and turns the deltas into percentages. A PowerShell loop over a few hundred processes every second would be too slow.
- **Resilience.** Each section updates inside its own error handler, so a failing counter blanks one value and leaves the rest of the panel alone.

## Contributing

Issues and pull requests are welcome. If you change how the panel looks, please include a screenshot.
