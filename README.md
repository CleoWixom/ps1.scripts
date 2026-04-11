# 🛠️ ps1.scripts

> A collection of production-ready PowerShell scripts for automated Windows software installation, configuration, and system maintenance.

[![PowerShell](https://img.shields.io/badge/PowerShell-5.1%2B-blue?logo=powershell&logoColor=white)](https://github.com/PowerShell/PowerShell)
[![Platform](https://img.shields.io/badge/platform-Windows%2011-0078D4?logo=windows&logoColor=white)](https://www.microsoft.com/windows)
[![License](https://img.shields.io/badge/license-MIT-green)](LICENSE)

---

## 📋 Table of Contents

- [Scripts Overview](#-scripts-overview)
- [Install-AtlasOS.ps1](#-autoatlaosps1)
  - [How It Works](#how-it-works)
  - [Requirements](#requirements)
  - [Usage](#usage)
  - [Configuration](#configuration)
  - [Execution Flow](#execution-flow)
- [CleanupTask.ps1](#-cleanuptaskps1)
  - [Cleanup Groups](#cleanup-groups)
  - [Requirements](#requirements-1)
  - [Parameters](#parameters)
  - [Usage Examples](#usage-examples)
- [Install-AmdDriver.ps1](#-install-amddriverps1)
  - [How It Works](#how-it-works-1)
  - [Requirements](#requirements-2)
  - [Parameters](#parameters-1)
  - [Usage Examples](#usage-examples-1)
  - [What Cannot Be Automated](#what-cannot-be-automated)
- [Install-NvidiaDriver.ps1](#-install-nvidiadriverps1)
  - [How It Works](#how-it-works-2)
  - [Requirements](#requirements-3)
  - [Parameters](#parameters-2)
  - [Usage Examples](#usage-examples-2)
  - [What Cannot Be Automated](#what-cannot-be-automated-1)
- [General Notes](#-general-notes)

---

## 📦 Scripts Overview

| Script | Purpose | Requires Admin | Requires Internet |
|---|---|:---:|:---:|
| [`autoAtlasOS.ps1`](#-autoatlaosps1) | Fully automated silent AtlasOS v0.5.x installation | ✅ | ✅ |
| [`CleanupTask.ps1`](#-cleanuptaskps1) | Scheduled cleanup of temp files, caches, and Downloads | ✅ | ❌ |
| [`Install-AmdDriver.ps1`](#-install-amddriverps1) | Silent AMD driver installation and post-install configuration | ✅ | ✅ |
| [`Install-NvidiaDriver.ps1`](#-install-nvidiadriverps1) | Silent NVIDIA driver installation and post-install configuration | ✅ | ✅ |

---

## 🚀 Install-AtlasOS.ps1

A zero-touch installer for [AtlasOS](https://atlasos.net/) v0.5.x. It automatically satisfies all 6 playbook `<Requirements>` — including disabling Tamper Protection via UI Automation — then silently runs `TrustedUninstaller.CLI.exe` with no manual steps.

### How It Works

All components are downloaded from their official GitHub releases:

| Component | Source |
|---|---|
| AtlasOS playbook (`.apbx`) | `Atlas-OS/Atlas` |
| `TrustedUninstaller.CLI.exe` | `Ameliorated-LLC/trusted-uninstaller-cli` |
| `WinDefCtl.exe` | `wesmar/WinDefCtl` |
| `7za.exe` (if needed) | `7-zip.org` |

All files are stored in `C:\AtlasInstall\`. A full log is written to `C:\AtlasInstall\atlas-install.log`.

### Requirements

> ⚠️ **Read carefully before running.** AtlasOS modifies core Windows components. Ensure you meet all requirements.

- Windows 11 **Build 26100** (24H2) or **Build 26200** (25H2)
- Run PowerShell **as Administrator**
- Active internet connection
- An active **interactive user session** (required for UI Automation to toggle Tamper Protection)
- PC plugged into **AC power** (not running on battery)
- **No third-party antivirus** installed
- Windows **fully updated** (no pending updates)

### Usage

Open PowerShell **as Administrator** and run:

```powershell
# Standard run — fully automated, no prompts
PowerShell.exe -ExecutionPolicy Bypass -File "autoAtlasOS.ps1"
```

That's it. The script handles everything else automatically:

```
[*] Checking Windows build
 [OK] Windows build 26100 is supported.

[*] Requirement [Internet] — connectivity check
 [OK] Internet reachable via: api.github.com

[*] Requirement [PluggedIn] — AC power check
 [OK] AC power confirmed (BatteryStatus=2).

[*] Downloading AtlasOS playbook (.apbx)
 [...] Latest AtlasOS release: v0.5.2
 [...] Downloading: Atlas-v0.5.2.apbx
 [OK] Saved (42.3 KB): Atlas-v0.5.2.apbx

[*] Requirement [DefenderToggled] Step A — Tamper Protection via UI Automation
 [OK] Tamper Protection successfully disabled (WMI confirmed).

[*] Requirement [DefenderToggled] Step B — Real-Time Protection
 [OK] Real-Time Protection disabled via Set-MpPreference.

[*] Requirement [NoAntivirus] — checking for third-party AV
 [OK] No third-party antivirus detected.

[*] Requirement [NoPendingUpdates] — checking and installing Windows Updates
 [OK] No pending Windows Updates.

[*] Requirement [UCPDDisabled] — disabling UCPD
 [OK] UCPD service set to Disabled.

[*] Starting AtlasOS silent installation
 [...] This process will take several minutes and may reboot the system.
```

### Configuration

The script's behaviour is controlled by the `$Script:Config` hashtable at the top of the file. Edit these values if needed before running:

| Key | Default | Description |
|---|---|---|
| `WorkDir` | `C:\AtlasInstall` | Directory for downloads and logs |
| `AtlasOwner` / `AtlasRepo` | `Atlas-OS` / `Atlas` | GitHub source for the playbook |
| `CLIOwner` / `CLIRepo` | `Ameliorated-LLC` / `trusted-uninstaller-cli` | GitHub source for the CLI |
| `WinDefCtlOwner` / `WinDefCtlRepo` | `wesmar` / `WinDefCtl` | GitHub source for WinDefCtl |
| `PlaybookPassword` | `malte` | Password for `.apbx` extraction |
| `SupportedBuilds` | `26100, 26200` | Allowed Windows builds |
| `TaskWaitSec` | `45` | Max seconds to wait for the scheduled task |
| `DownloadRetries` | `3` | Number of download retry attempts |

### Execution Flow

```
Step 0  →  Windows build check (26100 / 26200 only)
Step 1  →  [Internet]          connectivity check
Step 2  →  [PluggedIn]         AC power check
Step 3  →  Download all        WinDefCtl · CLI · playbook.apbx · 7-Zip
Step 4  →  [DefenderToggled A] Tamper Protection OFF via UI Automation (WinDefCtl)
Step 5  →  [DefenderToggled B] Real-Time Protection OFF
Step 6  →  [NoAntivirus]       no third-party AV present
Step 7  →  [NoPendingUpdates]  install pending Windows Updates
Step 8  →  [UCPDDisabled]      disable UCPD service
Step 9  →  Extract             playbook.apbx (password: malte)
Step 10 →  Run                 TrustedUninstaller.CLI.exe
```

> 💡 **Tip:** If Tamper Protection cannot be disabled automatically, the script will print manual instructions and attempt to continue. You can also disable it manually via **Windows Security → Virus & threat protection → Manage settings → Tamper Protection → Off** before running.

---

## 🧹 CleanupTask.ps1

Automates the removal of temporary files, browser caches, crash dumps, and more. Supports dry-run previews, per-group skip flags, detailed logging, and optional installation as a weekly scheduled task.

### Cleanup Groups

| # | Group | What Gets Cleaned |
|---|---|---|
| 1 | **Downloads** | User's Downloads folder (locale-independent detection) |
| 2 | **UserTemp** | `%TEMP%`, `%TMP%` (user scope), `%LOCALAPPDATA%\Temp` |
| 3 | **SystemTemp** | `%TEMP%`/`%TMP%` (machine scope), `Windows\Temp`, `Windows\Prefetch` |
| 4 | **WindowsUpdate** | `SoftwareDistribution\Download` |
| 5 | **BrowserCache** | Chrome, Edge, Firefox (all profiles), Opera, Brave, IE/Legacy Edge |
| 6 | **WER** | Windows Error Reporting queues and archives |
| 7 | **CrashDumps** | `Minidump\`, user `CrashDumps\`, `MEMORY.DMP` |
| 8 | **WindowsLogs** | `%SystemRoot%\Logs` |

All files **older than the configured age threshold** are removed. After file deletion, empty subdirectories are pruned automatically. Logs are kept for 30 days, then rotated.

### Requirements

- Run PowerShell **as Administrator**
- Windows PowerShell 5.1 or later

### Parameters

| Parameter | Type | Default | Description |
|---|---|---|---|
| `-Install` | switch | — | Register as a scheduled task (every Sunday at 03:00, runs as SYSTEM) |
| `-Uninstall` | switch | — | Remove the scheduled task |
| `-DaysOld` | int | `7` | Delete files older than this many days (range: 1–365) |
| `-LogDir` | string | `%ProgramData%\CleanupTask\Logs` | Directory for log files |
| `-DryRun` | switch | — | Preview mode — shows what would be deleted, nothing is removed |
| `-SkipDownloads` | switch | — | Skip the Downloads folder |
| `-SkipUserTemp` | switch | — | Skip user TEMP directories |
| `-SkipSystemTemp` | switch | — | Skip system TEMP directories |
| `-SkipWindowsUpdate` | switch | — | Skip Windows Update cache |
| `-SkipBrowserCache` | switch | — | Skip all browser caches |
| `-SkipWER` | switch | — | Skip Windows Error Reporting |
| `-SkipCrashDumps` | switch | — | Skip crash dumps |
| `-SkipWindowsLogs` | switch | — | Skip Windows system logs |

### Usage Examples

**Dry run** — preview everything that would be deleted without touching anything:

```powershell
PowerShell.exe -ExecutionPolicy Bypass -File "CleanupTask.ps1" -DryRun
```

**Standard run** — delete files older than 7 days across all groups:

```powershell
PowerShell.exe -ExecutionPolicy Bypass -File "CleanupTask.ps1"
```

**Custom age threshold** — only delete files older than 30 days:

```powershell
PowerShell.exe -ExecutionPolicy Bypass -File "CleanupTask.ps1" -DaysOld 30
```

**Skip browser caches** — clean everything except browsers:

```powershell
PowerShell.exe -ExecutionPolicy Bypass -File "CleanupTask.ps1" -SkipBrowserCache
```

**TEMP only** — clean just the temp directories, skip everything else:

```powershell
PowerShell.exe -ExecutionPolicy Bypass -File "CleanupTask.ps1" `
    -SkipDownloads -SkipWindowsUpdate -SkipBrowserCache `
    -SkipWER -SkipCrashDumps -SkipWindowsLogs
```

**Install as a weekly scheduled task** (runs every Sunday at 03:00 as SYSTEM):

```powershell
PowerShell.exe -ExecutionPolicy Bypass -File "CleanupTask.ps1" -Install
```

**Remove the scheduled task:**

```powershell
PowerShell.exe -ExecutionPolicy Bypass -File "CleanupTask.ps1" -Uninstall
```

**Custom log directory:**

```powershell
PowerShell.exe -ExecutionPolicy Bypass -File "CleanupTask.ps1" `
    -LogDir "D:\Logs\Cleanup" -DaysOld 14
```

**Sample log output:**

```
[2026-04-07 03:00:01][HEAD] ========================================================================
[2026-04-07 03:00:01][HEAD]  CLEANUP STARTED  |  Files older than 7 days
[2026-04-07 03:00:01][HEAD] ========================================================================
[2026-04-07 03:00:01][INFO]  User        : SYSTEM
[2026-04-07 03:00:01][INFO]  Computer    : DESKTOP-ABC123

[2026-04-07 03:00:02][HEAD] >>> Downloads
[2026-04-07 03:00:02][INFO]     Path: C:\Users\Bot\Downloads
[2026-04-07 03:00:02][INFO]   [-] C:\Users\Bot\Downloads\old-installer.exe          142.50 MB

[2026-04-07 03:00:05][HEAD] ========================================================================
[2026-04-07 03:00:05][HEAD]  OVERALL SUMMARY
[2026-04-07 03:00:05][HEAD] ========================================================================
[2026-04-07 03:00:05][INFO]   Total files           :    847  (2.31 GB)
[2026-04-07 03:00:05][INFO]   Deleted               :    612  (1.87 GB)
[2026-04-07 03:00:05][INFO]   Space freed           :  1.87 GB
[2026-04-07 03:00:05][INFO]   Elapsed time          : 00:00:04
```

---

## 🎮 Install-AmdDriver.ps1

Atlas-recommended silent AMD driver installation and post-install configuration. Automates the full workflow described in the [AtlasOS AMD driver docs](https://docs.atlasos.net/post-install/drivers/amd/), from GPU detection to registry hardening.

### How It Works

| Step | Action |
|---|---|
| 1 | Detect installed AMD GPU via WMI — name, VRAM, current driver version, laptop/desktop detection |
| 2 | Scrape the [AMD release-notes page](https://www.amd.com/en/support/kb/release-notes/) for the latest WHQL `.exe` URL (fallback: Guru3D RSS) |
| 3 | Download the driver package with caching and retry logic (skipped if a valid copy already exists) |
| 4 | Extract with 7-Zip (auto-downloaded as `7za.exe` standalone if not installed) |
| 5 | Strip bloat from `Packages\` — keep `AMD Display Driver` and `AMD Settings` only; optionally retain audio components |
| 6 | Overwrite Scheduled Task manifests with valid empty stubs to prevent AMD installer XML/JSON parse errors |
| 7 | Silently install via `Setup.exe -INSTALL` |
| 8 | Write Radeon Software settings to the **interactive user's registry hive** (`HKU\<SID>\Software\AMD\CN`) — not to the SYSTEM hive |
| 9 | Disable Multiplane Overlay (MPO) — fixes stutter and black screen on alt-tab |
| 10 | Disable residual AMD background services (`AMDCrashDefenderService`, `amdlog`) and scheduled tasks |
| 11 | *(Optional)* Force P-State 0 — keep GPU at maximum clocks at all times |

Registry settings applied via Radeon Software hive:

| Setting | Value |
|---|---|
| Wait for Vertical Refresh | Always Off |
| Texture Filtering Quality | Performance |
| Tessellation Mode | Override application settings |
| Maximum Tessellation Level | Off |
| GPU Scaling | Off |
| Telemetry (anonymous data) | Disabled |
| Auto-update prompts | Disabled |

All files are stored in `C:\AmdInstall\`. A full log is written to `C:\AmdInstall\amd-install.log`.

### Requirements

- Run PowerShell **as Administrator**
- Windows PowerShell 5.1 or later
- Active internet connection (unless `-DriverUrl` points to a local file)
- AMD GPU installed and visible in Device Manager
- For cleanest results: run [AMD Cleanup Utility](https://www.amd.com/en/resources/support-articles/faqs/gpu-601.html) or DDU in Safe Mode before this script

### Parameters

| Parameter | Type | Default | Description |
|---|---|---|---|
| `-DriverUrl` | string | — | Full URL or local path to an AMD Adrenalin `.exe`. Skips auto-detection. |
| `-WorkDir` | string | `C:\AmdInstall` | Directory for downloads, extraction, and logs |
| `-IncludeAudio` | switch | — | Retain AMD audio packages (HDMI Audio, Audio CoProcessor, Streaming Audio). Required when your monitor outputs sound over HDMI or DisplayPort. |
| `-KeepHdaBus` | switch | — | Keep the HDA Bus display-driver component. Implied automatically by `-IncludeAudio`. |
| `-KeepVrr` | switch | — | Do not disable AMD External Events Utility. Required for FreeSync / Adaptive Sync / VRR. |
| `-ForcePState0` | switch | — | Force GPU to stay at P-State 0 (max clocks at all times). Not recommended for laptops or systems with poor cooling. |
| `-DryRun` | switch | — | Preview mode — shows what would happen without downloading or installing anything. GPU detection still runs. |

### Usage Examples

**Standard desktop install:**

```powershell
.\Install-AmdDriver.ps1
```

**With HDMI audio output and FreeSync:**

```powershell
.\Install-AmdDriver.ps1 -IncludeAudio -KeepVrr
```

**Force P-State 0 (desktop only, good cooling required):**

```powershell
.\Install-AmdDriver.ps1 -ForcePState0
```

**Dry run — preview only, nothing downloaded or installed:**

```powershell
.\Install-AmdDriver.ps1 -DryRun
```

**Manually specified installer (URL or local path):**

```powershell
.\Install-AmdDriver.ps1 -DriverUrl "C:\Downloads\whql-amd-software-adrenalin-edition-26.3.1-win11-a.exe"
.\Install-AmdDriver.ps1 -DriverUrl "https://drivers.amd.com/drivers/whql-amd-software-adrenalin-edition-26.3.1-win11-a.exe"
```

### What Cannot Be Automated

- Monitor resolution and refresh rate (hardware-specific)
- Digital vibrance / colour depth (monitor-dependent)
- FreeSync enable/disable (user preference)
- DDU clean uninstall in Safe Mode (requires a manual reboot cycle — run before this script for cleanest results)

> 💡 **Tip:** After rebooting, open Radeon Software and verify: **Settings → Display** (colour depth, FreeSync), **Settings → Graphics → Advanced** (Texture Filtering Quality = Performance), **Settings → Hotkeys** (disable all), **Settings → Preferences** (disable all). Set resolution and refresh rate via `Win+R` → `rundll32 display.dll,ShowAdapterSettings 0`.

---

## ⚡ Install-NvidiaDriver.ps1

Atlas-recommended silent NVIDIA driver installation and post-install configuration. Mirrors the behaviour of [NVCleanstall](https://www.techpowerup.com/nvcleanstall/) (component stripping + `setup.cfg` patching) and automates the full workflow described in the [AtlasOS NVIDIA driver docs](https://docs.atlasos.net/post-install/drivers/nvidia/).

### How It Works

| Step | Action |
|---|---|
| 1 | Detect installed NVIDIA GPU via WMI — name, VRAM, PCI Device ID |
| 2 | Resolve GPU product family ID (`pfid`) from [ZenitH-AT/nvidia-data](https://github.com/ZenitH-AT/nvidia-data) JSON mapping |
| 3 | Query NVIDIA `AjaxDriverService` API for the latest WHQL DCH Game Ready Driver (Win10/11 64-bit) |
| 4 | Download the driver package with caching and retry logic |
| 5 | Extract with 7-Zip (auto-downloaded as `7za.exe` standalone if not installed) and strip all bloat — keep only `Display.Driver` and `NVI2` (+ `Optimus` for laptops) |
| 6 | Patch `setup.cfg` to remove EULA, telemetry, and privacy policy file entries |
| 7 | Silently install with `-s -noreboot -noeula -clean` |
| 8 | Disable Multiplane Overlay (MPO) — fixes stutter and black screen issues |
| 9 | Apply NVIDIA Control Panel settings via registry (PowerMizer → Prefer Maximum Performance; Output Dynamic Range → Full) |
| 10 | Download [NVIDIA Profile Inspector](https://github.com/Orbmu2k/nvidiaProfileInspector) and import a `.nip` profile with 3D settings |
| 11 | *(Optional)* Force P-State 0 (`DisableDynamicPstate = 1`) — required step also disables `CUDA - Force P2 State` |

3D profile settings applied via NVIDIA Profile Inspector:

| Setting | Value |
|---|---|
| Anisotropic Filtering | Off |
| Antialiasing Gamma Correction | Off |
| Low Latency Mode | On (1 pre-rendered frame) |
| Power Management Mode | Prefer Maximum Performance |
| Shader Cache Size | Unlimited |
| Texture Filtering Quality | High Performance |
| Threaded Optimization | Off |
| Vertical Sync | Force Off |
| CUDA - Force P2 State | Off *(only when `-ForcePState0` is set)* |

All files are stored in `C:\NvidiaInstall\`. A full log is written to `C:\NvidiaInstall\nvidia-install.log`.

### Requirements

- Run PowerShell **as Administrator**
- Windows PowerShell 5.1 or later
- Active internet connection (unless `-DriverUrl` is specified)
- NVIDIA GPU installed and visible in Device Manager
- For cleanest results: run [DDU](https://www.wagnardsoft.com/) in Safe Mode before this script

### Parameters

| Parameter | Type | Default | Description |
|---|---|---|---|
| `-DriverUrl` | string | — | Full URL to a driver `.exe` package. Skips auto-detection via NVIDIA API. |
| `-WorkDir` | string | `C:\NvidiaInstall` | Directory for downloads, extraction, and logs |
| `-IsLaptop` | switch | — | Add the `Optimus` component to the install. Required for laptops with hybrid graphics. |
| `-SkipNvcp` | switch | — | Skip applying NVIDIA Control Panel settings via registry. |
| `-ForcePState0` | switch | — | Force GPU P-State 0 at all times. Not recommended for laptops or poorly cooled systems. Also disables `CUDA - Force P2 State` via Profile Inspector. |
| `-DryRun` | switch | — | Preview mode — shows what would happen without downloading or installing anything. |

### Usage Examples

**Standard desktop install:**

```powershell
PowerShell.exe -ExecutionPolicy Bypass -File "Install-NvidiaDriver.ps1"
```

**Laptop with Optimus / hybrid graphics:**

```powershell
PowerShell.exe -ExecutionPolicy Bypass -File "Install-NvidiaDriver.ps1" -IsLaptop
```

**Force P-State 0 (desktop only, good cooling required):**

```powershell
PowerShell.exe -ExecutionPolicy Bypass -File "Install-NvidiaDriver.ps1" -ForcePState0
```

**Dry run — preview only, nothing downloaded or installed:**

```powershell
PowerShell.exe -ExecutionPolicy Bypass -File "Install-NvidiaDriver.ps1" -DryRun
```

**Manually specified driver:**

```powershell
PowerShell.exe -ExecutionPolicy Bypass -File "Install-NvidiaDriver.ps1" `
    -DriverUrl "https://international.download.nvidia.com/Windows/572.60/572.60-desktop-win10-win11-64bit-international-dch-whql.exe"
```

### What Cannot Be Automated

- Monitor resolution and refresh rate (hardware-specific)
- Digital vibrance (personal preference)
- DDU clean uninstall in Safe Mode (requires a manual reboot cycle — run before this script for cleanest results)

> 💡 **Tip:** After rebooting, open NVIDIA Control Panel and complete manually: **Display → Change resolution** (resolution, refresh rate, colour depth), **Display → Adjust desktop color settings** (digital vibrance), **Display → Adjust desktop size and position** (scaling mode).

---

## 📝 General Notes

- **All scripts require PowerShell 5.1 or later.** Run `$PSVersionTable.PSVersion` to check your version.
- **Always run as Administrator.** All scripts check for admin rights on startup and exit immediately if the check fails.
- **`-ExecutionPolicy Bypass`** is recommended when running scripts that haven't been signed. Alternatively, set the policy permanently with `Set-ExecutionPolicy RemoteSigned -Scope CurrentUser`.
- **Test with `-DryRun`** before running any script in production for the first time.
- Script source can be inspected before running: all files are plain text PowerShell with no obfuscation.
