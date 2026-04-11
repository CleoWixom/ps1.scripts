# 🛠️ ps1.scripts

> A collection of production-ready PowerShell scripts for automated Windows software installation, configuration, and system maintenance.

[![PowerShell](https://img.shields.io/badge/PowerShell-5.1%2B-blue?logo=powershell&logoColor=white)](https://github.com/PowerShell/PowerShell)
[![Platform](https://img.shields.io/badge/platform-Windows%2011-0078D4?logo=windows&logoColor=white)](https://www.microsoft.com/windows)
[![License](https://img.shields.io/badge/license-MIT-green)](LICENSE)

---

## 📋 Table of Contents

- [Scripts Overview](#-scripts-overview)
- [autoAtlasOS.ps1](#-autoatlaosps1)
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
- [General Notes](#-general-notes)

---

## 📦 Scripts Overview

| Script | Purpose | Requires Admin | Requires Internet |
|---|---|:---:|:---:|
| [`autoAtlasOS.ps1`](#-autoatlaosps1) | Fully automated silent AtlasOS v0.5.x installation | ✅ | ✅ |
| [`CleanupTask.ps1`](#-cleanuptaskps1) | Scheduled cleanup of temp files, caches, and Downloads | ✅ | ❌ |

---

## 🚀 autoAtlasOS.ps1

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

## 📝 General Notes

- **All scripts require PowerShell 5.1 or later.** Run `$PSVersionTable.PSVersion` to check your version.
- **Always run as Administrator.** Both scripts check for admin rights on startup and exit immediately if the check fails.
- **`-ExecutionPolicy Bypass`** is recommended when running scripts that haven't been signed. Alternatively, set the policy permanently with `Set-ExecutionPolicy RemoteSigned -Scope CurrentUser`.
- **Test with `-DryRun`** before running `CleanupTask.ps1` in production for the first time.
- Script source can be inspected before running: both files are plain text PowerShell with no obfuscation.
