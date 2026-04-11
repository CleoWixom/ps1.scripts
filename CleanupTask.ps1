#Requires -Version 5.1
<#
.SYNOPSIS
    Automated cleanup of temporary files, caches, and the Downloads folder.
.DESCRIPTION
    Requires administrator privileges.
    Removes files older than N days from all configured target directories.
    Writes a detailed log. Supports self-installation as a scheduled task.

.PARAMETER Install
    Register the script as a scheduled task (every Sunday at 03:00).
.PARAMETER Uninstall
    Remove the scheduled task.
.PARAMETER DaysOld
    Age threshold for files in days. Range: 1-365. Default: 7.
.PARAMETER LogDir
    Directory for log files (default: %ProgramData%\CleanupTask\Logs).
.PARAMETER DryRun
    Simulation mode: shows what would be deleted without making any changes.

.PARAMETER SkipDownloads
    Skip the current user's Downloads folder.
.PARAMETER SkipUserTemp
    Skip user-level TEMP/TMP directories.
.PARAMETER SkipSystemTemp
    Skip system TEMP directories (Windows\Temp, Prefetch).
.PARAMETER SkipWindowsUpdate
    Skip the Windows Update cache (SoftwareDistribution\Download).
.PARAMETER SkipBrowserCache
    Skip browser caches (Chrome, Edge, Firefox, IE, Opera, Brave).
.PARAMETER SkipWER
    Skip Windows Error Reporting files (WER).
.PARAMETER SkipCrashDumps
    Skip crash dump files.
.PARAMETER SkipWindowsLogs
    Skip Windows system logs (%SystemRoot%\Logs).

.EXAMPLE
    # Register as a scheduled task:
    PowerShell.exe -ExecutionPolicy Bypass -File "CleanupTask.ps1" -Install

    # Dry-run - preview what would be deleted:
    PowerShell.exe -ExecutionPolicy Bypass -File "CleanupTask.ps1" -DryRun

    # Run everything except browser caches:
    PowerShell.exe -ExecutionPolicy Bypass -File "CleanupTask.ps1" -SkipBrowserCache

    # Run only TEMP cleanup (both user and system):
    PowerShell.exe -ExecutionPolicy Bypass -File "CleanupTask.ps1" `
        -SkipDownloads -SkipWindowsUpdate -SkipBrowserCache `
        -SkipWER -SkipCrashDumps -SkipWindowsLogs

    # Remove the scheduled task:
    PowerShell.exe -ExecutionPolicy Bypass -File "CleanupTask.ps1" -Uninstall
#>

[CmdletBinding()]
param(
    # -- Task installation control -------------------------------------------
    [switch]$Install,
    [switch]$Uninstall,

    # -- Cleanup parameters --------------------------------------------------
    [ValidateRange(1, 365)]
    [int]   $DaysOld = 7,
    [string]$LogDir  = (Join-Path $env:ProgramData 'CleanupTask\Logs'),
    [switch]$DryRun,

    # -- Optional group exclusions -------------------------------------------
    [switch]$SkipDownloads,
    [switch]$SkipUserTemp,
    [switch]$SkipSystemTemp,
    [switch]$SkipWindowsUpdate,
    [switch]$SkipBrowserCache,
    [switch]$SkipWER,
    [switch]$SkipCrashDumps,
    [switch]$SkipWindowsLogs
)

# Global policy: Stop so try/catch catches everything.
# Operations where errors are expected use explicit -ErrorAction SilentlyContinue.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# =============================================================================
#  ADMINISTRATOR PRIVILEGE CHECK
# =============================================================================
function Assert-Admin {
    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]$identity
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Write-Warning 'This script requires administrator privileges.'
        Write-Warning 'Please restart PowerShell as Administrator and try again.'
        exit 1
    }
}

Assert-Admin

# =============================================================================
#  CONSTANTS
# =============================================================================
$TASK_NAME     = 'CleanupTask_Weekly'
$TASK_DESCR    = "Weekly cleanup of TEMP, caches, and Downloads (files older than $DaysOld days)"
$SCRIPT_PATH   = $MyInvocation.MyCommand.Path
$LOG_KEEP_DAYS = 30

# =============================================================================
#  HELPER FUNCTIONS
# =============================================================================

# Safe sum -- Measure-Object returns $null on an empty collection
function Get-Sum {
    param($Collection, [string]$Property)
    $m = $Collection | Measure-Object -Property $Property -Sum -ErrorAction SilentlyContinue
    return [long]$(if ($null -ne $m -and $null -ne $m.Sum) { $m.Sum } else { 0 })
}

function Format-Size {
    param([long]$Bytes)
    if ($Bytes -lt 0) { $Bytes = 0 }
    switch ($Bytes) {
        { $_ -ge 1GB } { return '{0:N2} GB' -f ($_ / 1GB) }
        { $_ -ge 1MB } { return '{0:N2} MB' -f ($_ / 1MB) }
        { $_ -ge 1KB } { return '{0:N2} KB' -f ($_ / 1KB) }
        default        { return '{0} B'     -f $_ }
    }
}

# $script:LogFile is initialised later; Write-Log must only be called after that point
function Write-Log {
    param(
        [string]$Message = '',
        [string]$Level   = 'INFO'   # INFO | WARN | ERROR | HEAD
    )
    $ts   = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "[$ts][$Level] $Message"
    try {
        Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 -ErrorAction Stop
    } catch {
        # If log write fails, skip silently to avoid interrupting the main workflow
        Write-Warning "Failed to write to log: $_"
    }
}

# =============================================================================
#  SCHEDULED TASK INSTALLATION / REMOVAL
# =============================================================================
function Install-CleanupTask {
    if ([string]::IsNullOrEmpty($SCRIPT_PATH)) {
        Write-Warning 'Could not determine the script path. Save the file before installing.'
        exit 1
    }
    if (-not (Test-Path -LiteralPath $SCRIPT_PATH)) {
        Write-Warning "Script file not found: $SCRIPT_PATH"
        exit 1
    }

    $action = New-ScheduledTaskAction `
        -Execute  'PowerShell.exe' `
        -Argument "-NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$SCRIPT_PATH`""

    # Every Sunday at 03:00
    $trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At '03:00'

    $settings = New-ScheduledTaskSettingsSet `
        -ExecutionTimeLimit (New-TimeSpan -Hours 2) `
        -StartWhenAvailable `
        -RunOnlyIfIdle:$false `
        -WakeToRun:$false `
        -MultipleInstances IgnoreNew `
        -DisallowStartIfOnBatteries:$false

    # SYSTEM: independent of user sessions, always has full privileges
    $principal = New-ScheduledTaskPrincipal `
        -UserId    'SYSTEM' `
        -LogonType ServiceAccount `
        -RunLevel  Highest

    $existing = Get-ScheduledTask -TaskName $TASK_NAME -ErrorAction SilentlyContinue
    if ($existing) {
        Unregister-ScheduledTask -TaskName $TASK_NAME -Confirm:$false
        Write-Host '[+] Existing task overwritten.'
    }

    try {
        Register-ScheduledTask `
            -TaskName    $TASK_NAME `
            -Action      $action `
            -Trigger     $trigger `
            -Settings    $settings `
            -Principal   $principal `
            -Description $TASK_DESCR `
            -ErrorAction Stop | Out-Null

        Write-Host "[+] Task '$TASK_NAME' registered successfully."
        Write-Host "    Schedule : every Sunday at 03:00"
        Write-Host "    Run as   : SYSTEM (elevated privileges)"
        Write-Host "    Script   : $SCRIPT_PATH"
    } catch {
        Write-Warning "Failed to register task: $_"
        exit 1
    }
    exit 0
}

function Uninstall-CleanupTask {
    $task = Get-ScheduledTask -TaskName $TASK_NAME -ErrorAction SilentlyContinue
    if ($task) {
        try {
            Unregister-ScheduledTask -TaskName $TASK_NAME -Confirm:$false -ErrorAction Stop
            Write-Host "[+] Task '$TASK_NAME' removed."
        } catch {
            Write-Warning "Failed to remove task: $_"
            exit 1
        }
    } else {
        Write-Host "[-] Task '$TASK_NAME' not found."
    }
    exit 0
}

# =============================================================================
#  RESOLVE DOWNLOADS FOLDER PATH (locale-independent)
# =============================================================================
function Get-DownloadsPath {
    # Method 1: registry (most reliable, works on any locale)
    try {
        $regPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Shell Folders'
        $dl = (Get-ItemProperty -LiteralPath $regPath -ErrorAction Stop).'{374DE290-123F-4565-9164-39C4925E467B}'
        if (-not [string]::IsNullOrEmpty($dl) -and (Test-Path -LiteralPath $dl)) {
            return $dl
        }
    } catch { }

    # Method 2: User Shell Folders
    try {
        $regPath2 = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders'
        $dl2 = (Get-ItemProperty -LiteralPath $regPath2 -ErrorAction Stop).'{374DE290-123F-4565-9164-39C4925E467B}'
        if (-not [string]::IsNullOrEmpty($dl2)) {
            # May contain %USERPROFILE% -- expand it
            $dl2 = [System.Environment]::ExpandEnvironmentVariables($dl2)
            if (Test-Path -LiteralPath $dl2) { return $dl2 }
        }
    } catch { }

    # Method 3: well-known folder names
    # Note: 'Загрузки' is the actual on-disk folder name on Russian-locale Windows;
    # it is intentionally kept as a path string (not UI text) for locale compatibility.
    $profile = [System.Environment]::GetFolderPath('UserProfile')
    foreach ($name in @('Downloads', 'Загрузки')) {
        $p = Join-Path $profile $name
        if (Test-Path -LiteralPath $p) { return $p }
    }

    return $null
}

# =============================================================================
#  BUILD TARGET PATH LIST
# =============================================================================
function Get-TargetPaths {
    # Returns a list of: @{ Path; Group; Label; IsFile }
    # IsFile = $true -- delete the file directly (not recursively)
    $list = [System.Collections.Generic.List[hashtable]]::new()

    # Track already-added paths globally (case-insensitive)
    $globalSeen = [System.Collections.Generic.HashSet[string]]::new(
        [StringComparer]::OrdinalIgnoreCase
    )

    function Add-Dir {
        param([string]$Path, [string]$Group, [string]$Label)
        if ([string]::IsNullOrWhiteSpace($Path)) { return }

        # Wildcard support (e.g. Firefox profiles: ...Profiles\*\cache2).
        # FIX: the original code used Split-Path + -LiteralPath, which failed for
        # mid-path wildcards because -LiteralPath never expands '*' or '?'.
        # Solution: pass the full wildcard pattern directly to Get-ChildItem -Path,
        # which correctly resolves wildcards at any position in the path.
        if ($Path.IndexOfAny([char[]]@('*', '?')) -ge 0) {
            Get-ChildItem -Path $Path -Directory -ErrorAction SilentlyContinue |
            ForEach-Object {
                if ($globalSeen.Add($_.FullName)) {
                    $list.Add(@{ Path = $_.FullName; Group = $Group
                                 Label = "$Label [$($_.Name)]"; IsFile = $false })
                }
            }
        } elseif ((Test-Path -LiteralPath $Path -PathType Container -ErrorAction SilentlyContinue) `
                  -and $globalSeen.Add($Path)) {
            $list.Add(@{ Path = $Path; Group = $Group; Label = $Label; IsFile = $false })
        }
    }

    function Add-File {
        param([string]$Path, [string]$Group, [string]$Label)
        if ([string]::IsNullOrWhiteSpace($Path)) { return }
        if ((Test-Path -LiteralPath $Path -PathType Leaf -ErrorAction SilentlyContinue) `
            -and $globalSeen.Add($Path)) {
            $list.Add(@{ Path = $Path; Group = $Group; Label = $Label; IsFile = $true })
        }
    }

    # -- 1. Downloads --------------------------------------------------------
    if (-not $SkipDownloads) {
        $dl = Get-DownloadsPath
        if ($dl) { Add-Dir $dl 'Downloads' 'Downloads' }
    }

    # -- 2. User TEMP --------------------------------------------------------
    if (-not $SkipUserTemp) {
        $userSeen = [System.Collections.Generic.HashSet[string]]::new(
            [StringComparer]::OrdinalIgnoreCase)

        foreach ($var in @('TEMP', 'TMP')) {
            $p = [System.Environment]::GetEnvironmentVariable($var, 'User')
            if (-not [string]::IsNullOrEmpty($p) -and $userSeen.Add($p)) {
                Add-Dir $p 'UserTemp' "User $var"
            }
        }
        # %LOCALAPPDATA%\Temp often differs from %TEMP%
        $localTemp = Join-Path $env:LOCALAPPDATA 'Temp'
        if ($userSeen.Add($localTemp)) { Add-Dir $localTemp 'UserTemp' 'LocalAppData\Temp' }
    }

    # -- 3. System TEMP ------------------------------------------------------
    if (-not $SkipSystemTemp) {
        $sysSeen = [System.Collections.Generic.HashSet[string]]::new(
            [StringComparer]::OrdinalIgnoreCase)

        foreach ($var in @('TEMP', 'TMP')) {
            $p = [System.Environment]::GetEnvironmentVariable($var, 'Machine')
            if (-not [string]::IsNullOrEmpty($p) -and $sysSeen.Add($p)) {
                Add-Dir $p 'SystemTemp' "System $var"
            }
        }
        $winTemp = Join-Path $env:SystemRoot 'Temp'
        if ($sysSeen.Add($winTemp)) { Add-Dir $winTemp 'SystemTemp' 'Windows\Temp' }

        Add-Dir (Join-Path $env:SystemRoot 'Prefetch') 'SystemTemp' 'Windows\Prefetch'
    }

    # -- 4. Windows Update cache ---------------------------------------------
    if (-not $SkipWindowsUpdate) {
        Add-Dir (Join-Path $env:SystemRoot 'SoftwareDistribution\Download') `
            'WindowsUpdate' 'SoftwareDistribution\Download'
    }

    # -- 5. Browser caches ---------------------------------------------------
    if (-not $SkipBrowserCache) {
        $lad = $env:LOCALAPPDATA
        $app = $env:APPDATA

        # IE / Legacy Edge
        Add-Dir (Join-Path $lad 'Microsoft\Windows\INetCache')   'BrowserCache' 'IE INetCache'
        Add-Dir (Join-Path $lad 'Microsoft\Windows\WebCache')    'BrowserCache' 'IE WebCache'

        # Microsoft Edge (Chromium)
        Add-Dir (Join-Path $lad 'Microsoft\Edge\User Data\Default\Cache')      'BrowserCache' 'Edge Cache'
        Add-Dir (Join-Path $lad 'Microsoft\Edge\User Data\Default\Code Cache') 'BrowserCache' 'Edge Code Cache'

        # Google Chrome
        Add-Dir (Join-Path $lad 'Google\Chrome\User Data\Default\Cache')      'BrowserCache' 'Chrome Cache'
        Add-Dir (Join-Path $lad 'Google\Chrome\User Data\Default\Code Cache') 'BrowserCache' 'Chrome Code Cache'

        # Mozilla Firefox (all profiles via wildcard)
        Add-Dir (Join-Path $app 'Mozilla\Firefox\Profiles\*\cache2')       'BrowserCache' 'Firefox cache2'
        Add-Dir (Join-Path $app 'Mozilla\Firefox\Profiles\*\startupCache') 'BrowserCache' 'Firefox startupCache'

        # Opera
        Add-Dir (Join-Path $app 'Opera Software\Opera Stable\Cache') 'BrowserCache' 'Opera Cache'

        # Brave
        Add-Dir (Join-Path $lad 'BraveSoftware\Brave-Browser\User Data\Default\Cache') `
            'BrowserCache' 'Brave Cache'
    }

    # -- 6. Windows Error Reporting (WER) ------------------------------------
    if (-not $SkipWER) {
        $werBase = Join-Path $env:ProgramData   'Microsoft\Windows\WER'
        $werUser = Join-Path $env:LOCALAPPDATA  'Microsoft\Windows\WER'

        Add-Dir (Join-Path $werBase 'ReportQueue')   'WER' 'WER ReportQueue'
        Add-Dir (Join-Path $werBase 'ReportArchive') 'WER' 'WER ReportArchive'
        Add-Dir (Join-Path $werBase 'Temp')          'WER' 'WER Temp'
        Add-Dir (Join-Path $werUser 'ReportQueue')   'WER' 'WER User ReportQueue'
    }

    # -- 7. Crash dumps ------------------------------------------------------
    if (-not $SkipCrashDumps) {
        Add-Dir  (Join-Path $env:LOCALAPPDATA 'CrashDumps') 'CrashDumps' 'User CrashDumps'
        Add-Dir  (Join-Path $env:SystemRoot   'Minidump')   'CrashDumps' 'Windows Minidump'
        # MEMORY.DMP is a single file, not a directory
        Add-File (Join-Path $env:SystemRoot   'MEMORY.DMP') 'CrashDumps' 'Windows MEMORY.DMP'
    }

    # -- 8. Windows system logs ----------------------------------------------
    if (-not $SkipWindowsLogs) {
        Add-Dir (Join-Path $env:SystemRoot 'Logs') 'WinLogs' 'Windows\Logs'
    }

    return $list
}

# =============================================================================
#  PROCESS A SINGLE DIRECTORY
# =============================================================================
function Invoke-CleanDirectory {
    param(
        [string]  $DirPath,
        [string]  $Group,
        [string]  $Label,
        [datetime]$Threshold,
        [bool]    $WhatIf
    )

    $result = [PSCustomObject]@{
        Group       = $Group
        Label       = $Label
        Path        = $DirPath
        TotalFiles  = 0
        TotalSize   = [long]0
        Deleted     = 0
        DeletedSize = [long]0
        Remaining   = 0
        RemainSize  = [long]0
        Errors      = 0
    }

    Write-Log ''
    Write-Log ">>> $Label" 'HEAD'
    Write-Log "    Path: $DirPath"

    $allFiles = Get-ChildItem -LiteralPath $DirPath -Recurse -Force -File `
                    -ErrorAction SilentlyContinue

    foreach ($file in $allFiles) {
        $result.TotalFiles++
        $result.TotalSize += $file.Length

        if ($file.LastWriteTime -lt $Threshold) {
            if ($WhatIf) {
                $result.Deleted++
                $result.DeletedSize += $file.Length
                Write-Log ("  [~] DRY RUN: {0,-70} {1}" -f $file.FullName, (Format-Size $file.Length))
            } else {
                try {
                    Remove-Item -LiteralPath $file.FullName -Force -ErrorAction Stop
                    $result.Deleted++
                    $result.DeletedSize += $file.Length
                    Write-Log ("  [-] {0,-70} {1}" -f $file.FullName, (Format-Size $file.Length))
                } catch {
                    $result.Errors++
                    Write-Log ("  [!] {0} -- {1}" -f $file.FullName, $_.Exception.Message) 'WARN'
                }
            }
        }
    }

    # Remove empty subdirectories (sorted descending = deepest first)
    if (-not $WhatIf) {
        Get-ChildItem -LiteralPath $DirPath -Recurse -Force -Directory `
            -ErrorAction SilentlyContinue |
        Sort-Object -Property FullName -Descending |
        ForEach-Object {
            # Quick check: does the directory contain any items?
            $hasChildren = [bool](Get-ChildItem -LiteralPath $_.FullName -Force `
                                      -ErrorAction SilentlyContinue | Select-Object -First 1)
            if (-not $hasChildren) {
                try {
                    Remove-Item -LiteralPath $_.FullName -Force -ErrorAction Stop
                    Write-Log ("  [D] Empty directory removed: {0}" -f $_.FullName)
                } catch { }
            }
        }
    }

    $result.Remaining  = $result.TotalFiles - $result.Deleted
    $result.RemainSize = $result.TotalSize  - $result.DeletedSize
    return $result
}

# =============================================================================
#  PROCESS A SINGLE FILE
# =============================================================================
function Invoke-CleanFile {
    param(
        [string]  $FilePath,
        [string]  $Group,
        [string]  $Label,
        [datetime]$Threshold,
        [bool]    $WhatIf
    )

    $result = [PSCustomObject]@{
        Group       = $Group
        Label       = $Label
        Path        = $FilePath
        TotalFiles  = 1
        TotalSize   = [long]0
        Deleted     = 0
        DeletedSize = [long]0
        Remaining   = 1
        RemainSize  = [long]0
        Errors      = 0
    }

    Write-Log ''
    Write-Log ">>> $Label" 'HEAD'
    Write-Log "    File: $FilePath"

    try {
        $fi = Get-Item -LiteralPath $FilePath -Force -ErrorAction Stop
        $result.TotalSize  = $fi.Length
        $result.RemainSize = $fi.Length

        if ($fi.LastWriteTime -lt $Threshold) {
            if ($WhatIf) {
                $result.Deleted     = 1
                $result.DeletedSize = $fi.Length
                $result.Remaining   = 0
                $result.RemainSize  = 0
                Write-Log ("  [~] DRY RUN: {0}  ({1})" -f $fi.FullName, (Format-Size $fi.Length))
            } else {
                try {
                    Remove-Item -LiteralPath $fi.FullName -Force -ErrorAction Stop
                    $result.Deleted     = 1
                    $result.DeletedSize = $fi.Length
                    $result.Remaining   = 0
                    $result.RemainSize  = 0
                    Write-Log ("  [-] {0}  ({1})" -f $fi.FullName, (Format-Size $fi.Length))
                } catch {
                    $result.Errors = 1
                    Write-Log ("  [!] {0} -- {1}" -f $fi.FullName, $_.Exception.Message) 'WARN'
                }
            }
        } else {
            Write-Log ("  [=] File is newer than threshold, skipped: {0}" -f $fi.FullName)
        }
    } catch {
        Write-Log ("  [!] Could not retrieve file info: {0} -- {1}" -f $FilePath, $_.Exception.Message) 'WARN'
    }

    return $result
}

# =============================================================================
#  ENTRY POINT
# =============================================================================
if ($Install)   { Install-CleanupTask }
if ($Uninstall) { Uninstall-CleanupTask }

# -- Log initialisation ------------------------------------------------------
try {
    if (-not (Test-Path -LiteralPath $LogDir -ErrorAction SilentlyContinue)) {
        New-Item -ItemType Directory -Path $LogDir -Force -ErrorAction Stop | Out-Null
    }
} catch {
    Write-Warning "Failed to create log directory '$LogDir': $_"
    exit 1
}

# Rotate old log files
Get-ChildItem -LiteralPath $LogDir -Filter '*.log' -ErrorAction SilentlyContinue |
    Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-$LOG_KEEP_DAYS) } |
    ForEach-Object {
        Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
    }

$script:LogFile = Join-Path $LogDir ("cleanup_{0}.log" -f (Get-Date -Format 'yyyy-MM-dd_HH-mm-ss'))
$startTime      = Get-Date

# -- Log header --------------------------------------------------------------
$dryTag = if ($DryRun) { '  *** DRY RUN - nothing will be deleted ***' } else { '' }

Write-Log ('=' * 72) 'HEAD'
Write-Log " CLEANUP STARTED  |  Files older than $DaysOld days$dryTag" 'HEAD'
Write-Log ('=' * 72) 'HEAD'
Write-Log " User        : $env:USERDOMAIN\$env:USERNAME"
Write-Log " Computer    : $env:COMPUTERNAME"
Write-Log " OS          : $([System.Environment]::OSVersion.VersionString)"
Write-Log " Start time  : $($startTime.ToString('yyyy-MM-dd HH:mm:ss'))"
Write-Log ''
Write-Log " Cleanup groups:"
Write-Log ("  [1] Downloads     : {0}" -f $(if ($SkipDownloads)    { 'SKIP' } else { 'YES' }))
Write-Log ("  [2] UserTemp      : {0}" -f $(if ($SkipUserTemp)      { 'SKIP' } else { 'YES' }))
Write-Log ("  [3] SystemTemp    : {0}" -f $(if ($SkipSystemTemp)    { 'SKIP' } else { 'YES' }))
Write-Log ("  [4] WindowsUpdate : {0}" -f $(if ($SkipWindowsUpdate) { 'SKIP' } else { 'YES' }))
Write-Log ("  [5] BrowserCache  : {0}" -f $(if ($SkipBrowserCache)  { 'SKIP' } else { 'YES' }))
Write-Log ("  [6] WER           : {0}" -f $(if ($SkipWER)           { 'SKIP' } else { 'YES' }))
Write-Log ("  [7] CrashDumps    : {0}" -f $(if ($SkipCrashDumps)    { 'SKIP' } else { 'YES' }))
Write-Log ("  [8] WindowsLogs   : {0}" -f $(if ($SkipWindowsLogs)   { 'SKIP' } else { 'YES' }))
Write-Log ('=' * 72) 'HEAD'

$threshold = (Get-Date).AddDays(-$DaysOld)
$targets   = Get-TargetPaths
$results   = [System.Collections.Generic.List[object]]::new()
$isDryRun  = [bool]$DryRun

foreach ($target in $targets) {
    if ($target.IsFile) {
        $r = Invoke-CleanFile `
            -FilePath  $target.Path  `
            -Group     $target.Group `
            -Label     $target.Label `
            -Threshold $threshold    `
            -WhatIf    $isDryRun
    } else {
        $r = Invoke-CleanDirectory `
            -DirPath   $target.Path  `
            -Group     $target.Group `
            -Label     $target.Label `
            -Threshold $threshold    `
            -WhatIf    $isDryRun
    }
    $results.Add($r)
}

# -- Group summary -----------------------------------------------------------
$groups = $results | Select-Object -ExpandProperty Group -Unique

Write-Log ''
Write-Log ('-' * 72) 'HEAD'
Write-Log ' SUMMARY BY GROUP' 'HEAD'
Write-Log ('-' * 72) 'HEAD'

foreach ($group in $groups) {
    $grp = @($results | Where-Object { $_.Group -eq $group })

    $gTotal   = Get-Sum $grp 'TotalFiles'
    $gTotSize = Get-Sum $grp 'TotalSize'
    $gDeleted = Get-Sum $grp 'Deleted'
    $gDelSize = Get-Sum $grp 'DeletedSize'
    $gRemain  = Get-Sum $grp 'Remaining'
    $gRemSize = Get-Sum $grp 'RemainSize'
    $gErrors  = Get-Sum $grp 'Errors'

    Write-Log ''
    Write-Log ("  +-- {0}" -f $group) 'HEAD'
    Write-Log ("  |   Total files   : {0,6}  ({1})" -f $gTotal,   (Format-Size $gTotSize))
    Write-Log ("  |   Deleted       : {0,6}  ({1})" -f $gDeleted, (Format-Size $gDelSize))
    Write-Log ("  |   Remaining     : {0,6}  ({1})" -f $gRemain,  (Format-Size $gRemSize))
    if ($gErrors -gt 0) {
        Write-Log ("  |   Errors        : {0,6}"    -f $gErrors) 'WARN'
    }
    foreach ($r in $grp) {
        Write-Log ("  |     . {0,-40}  deleted: {1,5}  ({2})" -f `
            $r.Label, $r.Deleted, (Format-Size $r.DeletedSize))
    }
    Write-Log '  +--'
}

# -- Overall summary ---------------------------------------------------------
$elapsed = (Get-Date) - $startTime

$totals = [PSCustomObject]@{
    TotalFiles  = Get-Sum $results 'TotalFiles'
    TotalSize   = Get-Sum $results 'TotalSize'
    Deleted     = Get-Sum $results 'Deleted'
    DeletedSize = Get-Sum $results 'DeletedSize'
    Remaining   = Get-Sum $results 'Remaining'
    RemainSize  = Get-Sum $results 'RemainSize'
    Errors      = Get-Sum $results 'Errors'
}

Write-Log ''
Write-Log ('=' * 72) 'HEAD'
Write-Log $(if ($DryRun) { ' OVERALL SUMMARY  [DRY RUN]' } else { ' OVERALL SUMMARY' }) 'HEAD'
Write-Log ('=' * 72) 'HEAD'
Write-Log ("  Targets processed     : {0}"          -f $results.Count)
Write-Log ("  Total files           : {0,6}  ({1})" -f $totals.TotalFiles,  (Format-Size $totals.TotalSize))
Write-Log ("  Deleted               : {0,6}  ({1})" -f $totals.Deleted,     (Format-Size $totals.DeletedSize))
Write-Log ("  Remaining             : {0,6}  ({1})" -f $totals.Remaining,   (Format-Size $totals.RemainSize))
Write-Log ("  Space freed           : {0}"          -f (Format-Size $totals.DeletedSize))
if ($totals.Errors -gt 0) {
    Write-Log ("  Access errors         : {0}"      -f $totals.Errors) 'WARN'
}
Write-Log ("  Elapsed time          : {0:hh\:mm\:ss}" -f $elapsed)
Write-Log ("  Log saved to          : {0}"          -f $script:LogFile)
Write-Log ('=' * 72) 'HEAD'
Write-Log " FINISHED: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" 'HEAD'
Write-Log ('=' * 72) 'HEAD'
